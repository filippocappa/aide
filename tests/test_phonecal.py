import asyncio
from datetime import date, datetime, timezone

import pytest
from fastapi.testclient import TestClient

from aide.agent import Agent
from aide.agenda import Agenda, WatchedCalendar
from aide.channels.api import create_app
from aide.db import Database
from aide.icloud import CalEvent
from aide.phonecal import PhoneCalendarStore, PhoneEventError, PhoneMerged
from aide.reminders import ReminderStore
from aide.tools import ToolRegistry
from aide.tools.calendar import calendar_tools
from aide.tools.reminders import reminder_tools
from test_api import AUTH, TOKEN, FakeClient
from test_calendar import ROME, FakeCalendar

BIRTHDAYS = {"id": "b", "title": "Birthdays", "kind": "birthdays", "account": "Default", "color": "#FF2D55"}
HOLIDAYS = {"id": "h", "title": "Holidays", "kind": "subscribed", "account": "Subscribed", "color": "#34C759"}
DOME = {"id": "e1", "calendar_id": "b", "title": "Dome’s 19th Birthday", "start": "2026-12-21", "end": "2026-12-22",
        "all_day": True, "location": None, "notes": None, "url": None}
XMAS = {"id": "e2", "calendar_id": "h", "title": "Christmas", "start": "2026-12-25", "end": "2026-12-26",
        "all_day": True}
CALL = {"id": "e3", "calendar_id": "h", "title": "Call", "start": "2026-12-21T10:00:00+01:00",
        "end": "2026-12-21T11:00:00+01:00", "all_day": False, "location": "Zoom"}
START, END = "2026-12-14T00:00:00Z", "2027-02-18T00:00:00Z"


@pytest.fixture
def parts():
    db = Database(":memory:")
    store = PhoneCalendarStore(db.conn, ROME)
    ice = FakeCalendar([CalEvent("d1", "Home", "Dentist", datetime(2026, 12, 21, 15, tzinfo=ROME),
                                 datetime(2026, 12, 21, 16, tzinfo=ROME))])
    yield store, PhoneMerged(ice, store), db
    db.close()


def put(store, calendars, events, start=START, end=END):
    return store.replace(datetime.fromisoformat(start.replace("Z", "+00:00")),
                         datetime.fromisoformat(end.replace("Z", "+00:00")), calendars, events)


def day(d):
    return datetime(2026, 12, d, tzinfo=ROME)


def run(coro):
    return asyncio.run(coro)


def tools(merged):
    return {t.name: t for t in calendar_tools(merged, ROME, "Home")}


def test_merged_events_carry_calendar_colour_and_all_day(parts):
    store, merged, _ = parts
    assert put(store, [BIRTHDAYS, HOLIDAYS], [DOME, XMAS, CALL]) == 3
    found = merged.events(day(21), day(22))
    by = {e.title: e for e in found}
    assert set(by) == {"Dentist", "Dome’s 19th Birthday", "Call"}
    dome = by["Dome’s 19th Birthday"]
    assert dome.all_day and dome.start == date(2026, 12, 21) and dome.end == date(2026, 12, 22)
    assert dome.calendar == "Birthdays" and dome.color == "#FF2D55"
    assert by["Call"].start == datetime(2026, 12, 21, 9, tzinfo=timezone.utc) and by["Call"].location == "Zoom"
    assert merged.get(dome.uid).title == dome.title
    assert [e.title for e in merged.events(day(20), day(21))] == []  # the 21st starts at local midnight


def test_upload_replaces_the_window_and_keeps_outside(parts):
    store, merged, _ = parts
    put(store, [BIRTHDAYS, HOLIDAYS], [DOME, XMAS])
    # a later read of just the 20th-23rd: the birthday is gone from the phone, Christmas is outside the window
    put(store, [BIRTHDAYS, HOLIDAYS], [], "2026-12-20T23:00:00Z", "2026-12-23T00:00:00Z")
    titles = {e.title for e in merged.events(day(1), day(31))}
    assert titles == {"Christmas", "Dentist"}


def test_dropped_calendar_loses_its_events(parts):
    store, merged, _ = parts
    put(store, [BIRTHDAYS, HOLIDAYS], [DOME, XMAS])
    put(store, [HOLIDAYS], [XMAS])
    assert {e.title for e in merged.events(day(1), day(31))} == {"Christmas", "Dentist"}
    assert merged.phone_calendars() == ["Holidays"]
    assert merged.get("phone:e1") is None


def test_list_events_and_calendars_show_birthday(parts):
    store, merged, _ = parts
    put(store, [BIRTHDAYS], [DOME])
    t = tools(merged)
    out = run(t["list_events"].handler(start_date="2026-12-21", end_date="2026-12-21"))
    assert "Dome’s 19th Birthday" in out and "(Birthdays)" in out and "(all day)" in out
    assert "Dentist" in out
    cals = run(t["list_calendars"].handler())
    assert "Birthdays (on the iPhone, read-only)" in cals and "Home (default)" in cals
    assert merged.calendars() == ["Home", "Work"]  # nothing is created on the phone's calendars


def test_free_time_ignores_all_day_phone_events(parts, monkeypatch):
    store, merged, _ = parts

    class Before(datetime):  # the days asked about still ahead, whenever the test runs (today's free time starts now)
        @classmethod
        def now(cls, tz=None):
            return datetime(2026, 12, 20, 9, tzinfo=tz)
    monkeypatch.setattr("aide.tools.calendar.datetime", Before)
    put(store, [BIRTHDAYS], [DOME])
    free = run(tools(merged)["free_time"].handler(start_date="2026-12-22", end_date="2026-12-22"))
    assert "08:30–21:00" in free
    free = run(tools(merged)["free_time"].handler(start_date="2026-12-21", end_date="2026-12-21"))
    assert "08:30–14:45" in free  # only the dentist counts


def test_edit_and_delete_refuse(parts):
    store, merged, _ = parts
    put(store, [BIRTHDAYS], [DOME])
    t = tools(merged)
    with pytest.raises(ValueError, match="iPhone's Birthdays calendar"):
        run(t["edit_event"].describe(event_id="phone:e1", title="x"))
    with pytest.raises(ValueError, match="iPhone's Birthdays calendar"):
        run(t["delete_event"].describe(event_id="phone:e1"))
    with pytest.raises(PhoneEventError):
        merged.delete("phone:e1")
    with pytest.raises(PhoneEventError):
        merged.update("phone:e1", title="x")
    assert merged.get("phone:e1") is not None


def test_agenda_line_has_the_birthday(parts):
    store, merged, _ = parts
    put(store, [BIRTHDAYS], [DOME])
    agenda = Agenda(merged, ROME, "Home", now=lambda: datetime(2026, 12, 20, 12, tzinfo=ROME))
    assert "all day Dome’s 19th Birthday (Birthdays)" in agenda._build(agenda._now())


def test_api_put_and_today(parts):
    store, merged, db = parts
    cal = WatchedCalendar(merged, lambda: None)
    reminders = ReminderStore(db.conn)
    agent = Agent(FakeClient([]), db, ToolRegistry(reminder_tools(reminders, ROME)), model="m", delegate=False, tz=ROME)
    client = TestClient(create_app(agent, reminders, cal, ROME, TOKEN))
    body = {"from": START, "to": END, "calendars": [BIRTHDAYS], "events": [DOME]}
    assert client.put("/v1/calendar/phone", json=body).status_code == 401
    r = client.put("/v1/calendar/phone", json=body, headers=AUTH)
    assert r.status_code == 200 and r.json() == {"ok": True, "events": 1}
    today = client.get("/v1/today", params={"date": "2026-12-21"}, headers=AUTH).json()
    assert {e["title"] for e in today["events"]} == {"Dome’s 19th Birthday", "Dentist"}
    assert client.delete("/v1/events/phone:e1", headers=AUTH).status_code == 409
    bad = dict(body, events=[dict(DOME, start="nope")])
    assert client.put("/v1/calendar/phone", json=bad, headers=AUTH).status_code == 400
    r = client.put("/v1/calendar/phone", json=dict(body, calendars=[], events=[]), headers=AUTH)
    assert r.json()["events"] == 0
    assert client.get("/v1/today", params={"date": "2026-12-21"}, headers=AUTH).json()["events"][0]["title"] == "Dentist"


def test_the_same_holiday_from_two_calendars_shows_once(parts):
    store, merged, _ = parts
    other = {**HOLIDAYS, "id": "h2", "title": "Festività italiane"}
    gesu = {**XMAS, "id": "e9", "calendar_id": "h2", "title": "Christmas Day"}
    twin = {**DOME, "id": "e8", "title": "Dome’s 19th Birthday party"}
    put(store, [BIRTHDAYS, HOLIDAYS, other], [DOME, twin, XMAS, gesu])
    titles = [e.title for e in merged.events(day(20), day(27))]
    assert titles.count("Christmas") == 1 and "Christmas Day" not in titles
    assert "Dome’s 19th Birthday party" in titles  # birthdays are never folded
