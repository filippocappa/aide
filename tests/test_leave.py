from datetime import datetime, timedelta, timezone

import pytest
from fastapi.testclient import TestClient

from aide.agent import Agent
from aide.channels.api import create_app
from aide.db import utcnow
from aide.digest import Travel
from aide.icloud import CalEvent, Events
from aide.leave import LeaveWatcher
from aide.reminders import ReminderStore
from aide.tools import ToolRegistry
from aide.transit import AlertWatcher, Transit, Walks
from test_api import AUTH, ROME, TOKEN, FakeClient
from test_transit import FakeLive, at, env, timetable  # noqa: F401 (fixtures)

UNI = (45.1200, 7.7100)  # out at Falchera, the 4's last stop
HOME = (45.0650, 7.6756)  # about 270 m north of Porta Nuova (stop 252)


class FakeCal:
    def __init__(self, *events: CalEvent):
        self.list = list(events)
        self.reads = 0

    def events(self, start, end):
        self.reads += 1
        return [e for e in self.list if start <= e.start <= end]


class FakeMaps:
    def __init__(self, *rides: dict | None):
        self.rides, self.bodies = rides or (None,), []

    async def locate(self, query, near=None):
        return {"name": query, "lat": UNI[0], "lon": UNI[1]} if query == "Politecnico" else None

    async def routes(self, body):
        self.bodies.append(body)
        return [{"duration": "1800s", "legs": [{"steps": [{"transitDetails": r} if r else {}]}]} for r in self.rides]


def ride(line="4", departs=at(8, 15), stop=(45.06254, 7.67561), headsign="Falchera") -> dict:
    """Maps' transit step: the 4 from Porta Nuova at 08:15."""
    return {"stopDetails": {"departureStop": {"name": "Porta Nuova",
                                              "location": {"latLng": {"latitude": stop[0], "longitude": stop[1]}}},
                            "departureTime": departs.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                            "arrivalStop": {"name": "Falchera",
                                            "location": {"latLng": {"latitude": UNI[0], "longitude": UNI[1]}}}},
            "headsign": headsign, "transitLine": {"nameShort": line, "vehicle": {"type": "TRAM"}}}


def lecture(start=at(9, 0), place="Politecnico", uid="lec") -> CalEvent:
    return CalEvent(uid, "Timetable", "Macroeconomics", start, start + timedelta(hours=2), place)


def utc(dt: datetime) -> datetime:
    return dt.astimezone(timezone.utc)


@pytest.fixture
def leave(env):  # noqa: F811
    db, timetable, location, alerts, push = env

    def make(cal: FakeCal, maps: FakeMaps, mode: str | None = None, place: str | None = None,
             lines: tuple[str, ...] = ()) -> LeaveWatcher:
        async def travel_plan(event):
            return Travel(None, mode, place, lines)
        return LeaveWatcher(db.conn, ROME, cal, maps, alerts, location, Walks(), travel_plan, "Timetable")
    return make, env


async def test_an_event_with_a_tram_ride_becomes_a_tram_alert_that_says_leave_now(leave):
    make, (db, timetable, location, alerts, push) = leave
    maps = FakeMaps(ride())
    w = make(FakeCal(lecture()), maps)
    location.save(*HOME, 10, at(7, 15))
    await w.tick(utc(at(7, 17)))  # the alert would come at about 08:05: still 48 min away
    assert alerts.all() == [] and len(maps.bodies) == 1
    assert maps.bodies[0]["arrivalTime"] == "2026-10-22T06:50:00Z"  # there 10 min early
    await w.tick(utc(at(7, 19)))  # the way is looked up again only after 10 minutes
    assert alerts.all() == [] and len(maps.bodies) == 1
    await w.tick(utc(at(7, 27)))  # the alert in 38 min
    (a,) = alerts.all()
    assert len(maps.bodies) == 2
    assert (a["stop"], a["line"], a["time"], a["days"], a["event"]) == ("1", "4", "08:15", None, "Macroeconomics at 09:00")
    assert a["to_stop"] == "4"  # Falchera, where the ride gets off
    assert alerts.describe(a).endswith("when it's time to leave, for Macroeconomics at 09:00")
    await w.tick(utc(at(7, 40)))
    assert len(alerts.all()) == 1 and len(maps.bodies) == 2  # one alert per event, and no more lookups

    watcher = AlertWatcher(alerts, Transit(timetable, FakeLive()), location, Walks(), push)
    location.save(*HOME, 10, at(8, 5))
    await watcher.tick(utc(at(8, 8, 40)))  # T2 at 08:15 (T5 at 08:07 is before it)
    (_, title, body), = push.alerts
    assert title == "Tram 4 in 6 min: leave now"
    assert body.endswith("For Macroeconomics at 09:00.")


async def test_no_alert_when_there_is_no_tram_to_take(leave):
    make, (db, timetable, location, alerts, push) = leave
    location.save(*HOME, 10, at(7, 25))
    alerts.create("2", "4", "08:10", [1, 2, 3, 4, 5])  # the user's own commute, the other side of the road
    for uid, place, maps, mode, state in [
        ("walks", "Politecnico", FakeMaps(ride()), "walk", "walks"),  # "I walk to uni"
        ("train", "Politecnico", FakeMaps(ride(line="SFM1")), None, "not_gtt"),  # not a GTT line
        ("near", "Politecnico", FakeMaps(None), None, "no_ride"),  # Maps says walk
        ("online", "Zoom", FakeMaps(ride()), None, "no_place"),
        ("commute", "Politecnico", FakeMaps(ride()), None, "covered"),
    ]:
        await make(FakeCal(lecture(uid=uid, place=place)), maps, mode).tick(utc(at(7, 30)))
        assert db.conn.execute("SELECT state FROM leave_plans WHERE event = ?", (uid,)).fetchone()[0] == state
    assert [a["event"] for a in alerts.all()] == [None]


async def test_an_event_with_no_place_takes_it_from_memory(leave):
    make, (db, timetable, location, alerts, push) = leave
    location.save(*HOME, 10, at(7, 25))
    maps = FakeMaps(ride())
    await make(FakeCal(lecture(place="")), maps, place="Politecnico").tick(utc(at(7, 30)))
    assert [a["event"] for a in alerts.all()] == ["Macroeconomics at 09:00"]
    assert maps.bodies[0]["destination"] == {"address": "Politecnico"}
    await make(FakeCal(lecture(uid="none", place="")), maps).tick(utc(at(7, 30)))  # memory doesn't know
    assert db.conn.execute("SELECT state FROM leave_plans WHERE event = 'none'").fetchone()[0] == "no_place"


async def test_the_latest_frequent_line_wins_over_a_rare_one(leave, monkeypatch):
    make, (db, timetable, location, alerts, push) = leave
    location.save(*HOME, 10, at(7, 25))
    # The 4 stops at 252 four times within half an hour of 08:05, the 33 once. Maps lists the 33 first.
    maps = FakeMaps(None, ride(line="33", departs=at(8, 9)), ride(departs=at(8, 5)), ride(departs=at(7, 58)))
    await make(FakeCal(lecture()), maps).tick(utc(at(7, 30)))
    (a,) = alerts.all()
    assert (a["line"], a["time"]) == ("4", "08:05")
    assert maps.bodies[0]["computeAlternativeRoutes"] is True
    await make(FakeCal(lecture(uid="mine")), maps, lines=("33", "4")).tick(utc(at(7, 30)))  # "the 33, else the 4"
    a = alerts.all()[-1]
    assert (a["line"], a["time"]) == ("33", "08:09")
    monkeypatch.setattr("aide.leave.FREQUENT", 6)  # nothing is frequent: the latest
    await make(FakeCal(lecture(uid="rare")), FakeMaps(ride(departs=at(7, 58)), ride(departs=at(8, 5)))).tick(utc(at(7, 30)))
    a = alerts.all()[-1]
    assert (a["line"], a["time"]) == ("4", "08:05")


async def test_a_run_of_events_at_one_place_is_one_trip_there(leave):
    make, (db, timetable, location, alerts, push) = leave
    location.save(*HOME, 10, at(7, 25))

    def talk(uid, start, minutes=30, place="Politecnico"):
        return CalEvent(uid, "Timetable", uid, start, start + timedelta(minutes=minutes), place)
    cal = FakeCal(talk("drive", at(8, 0), 60), talk("kickoff", at(9, 0)), talk("panel", at(9, 0)),
                  talk("late", at(12, 0)), talk("elsewhere", at(9, 40), place="Zoom"))
    await make(cal, FakeMaps(ride())).tick(utc(at(7, 30)))
    states = dict(db.conn.execute("SELECT event, state FROM leave_plans").fetchall())
    # the drive before them and the first talk cover the talks right after; one 2.5 h later is a trip of its own
    assert states == {"drive": "alert", "kickoff": "same_trip", "panel": "same_trip", "elsewhere": "no_place"}
    assert len(alerts.all()) == 1


async def test_not_while_there_or_far_away_and_not_without_a_fix(leave):
    make, (db, timetable, location, alerts, push) = leave
    maps = FakeMaps(ride())
    w = make(FakeCal(lecture()), maps)
    await w.tick(utc(at(7, 30)))  # no fix: asks the phone for one
    assert push.location_requests == 1 and maps.bodies == []
    location.save(UNI[0] + 0.001, UNI[1], 10, at(7, 31))  # already at uni
    await w.tick(utc(at(7, 32)))
    location.save(45.4642, 9.19, 10, at(7, 33))  # in Milan: not going
    await w.tick(utc(at(7, 34)))
    assert maps.bodies == [] and alerts.all() == []
    location.save(*HOME, 10, at(7, 35))  # home after all: it's still looked at
    await w.tick(utc(at(7, 36)))
    assert len(alerts.all()) == 1


async def test_an_event_that_moves_takes_its_alert_along_and_the_setting_turns_it_off(leave):
    make, (db, timetable, location, alerts, push) = leave
    cal = FakeCal(lecture())
    w = make(cal, FakeMaps(ride()))
    location.save(*HOME, 10, at(7, 25))
    await w.tick(utc(at(7, 30)))
    assert len(alerts.all()) == 1
    cal.list = [lecture(start=at(11, 0))]
    await w.tick(utc(at(7, 40)))  # the calendar is read again: the 09:00 alert goes
    assert alerts.all() == []
    w.update_settings(False)
    await w.tick(utc(at(7, 50)))
    assert cal.reads == 2 and w.settings() == {"calendar": False}


def test_settings_endpoint(leave):
    make, (db, *_) = leave
    agent = Agent(FakeClient([]), db, ToolRegistry([]), model="m", tz=ROME, delegate=False)
    c = TestClient(create_app(agent, ReminderStore(db.conn), None, ROME, TOKEN, leave=make(FakeCal(), FakeMaps(None))))
    assert c.get("/v1/transit/settings", headers=AUTH).json() == {"calendar": True}
    assert c.patch("/v1/transit/settings", json={"calendar": False}, headers=AUTH).json() == {"calendar": False}
    c = TestClient(create_app(agent, ReminderStore(db.conn), None, ROME, TOKEN))
    assert c.get("/v1/transit/settings", headers=AUTH).status_code == 404


async def test_asked_to_be_somewhere_by_a_time_it_picks_the_tram_and_sets_the_alert(leave, monkeypatch):
    make, (db, timetable, location, alerts, push) = leave
    location.save(*HOME, 10, at(7, 25))
    maps = FakeMaps(ride(departs=at(8, 5)), ride(departs=at(8, 15)))
    w = make(FakeCal(), maps, lines=("4",))
    t = await w.trip("Politecnico", utc(at(9, 0)), utc(at(7, 30)))
    assert maps.bodies[0]["arrivalTime"] == "2026-10-22T07:00:00Z"  # by the time asked, not 10 min before
    assert maps.bodies[0]["origin"]["location"]["latLng"]["latitude"] == HOME[0]
    assert (t["line"], t["departs"], t["late"], t["from"]) == ("4", utc(at(8, 15)), False, "here")
    assert t["leave"] == t["departs"] - timedelta(seconds=t["walk"] + 180)
    (a,) = alerts.all()
    assert (a["line"], a["time"], a["event"]) == ("4", "08:15", "getting to Politecnico by 09:00")
    again = await w.trip("Politecnico", utc(at(9, 0)), utc(at(7, 31)))  # asked twice: one alert
    assert again["covered"] and again["alert"] is None and len(alerts.all()) == 1

    # Too late for the 8:15: the first way from now instead.
    late = await w.trip("Politecnico", utc(at(9, 0)), utc(at(8, 13)))
    assert late["late"] and "departureTime" in maps.bodies[-1] and "arrivalTime" not in maps.bodies[-1]
    with pytest.raises(ValueError, match="train"):
        await make(FakeCal(), FakeMaps(ride(line="SFM1"))).trip("Politecnico", utc(at(9, 0)), utc(at(7, 30)))
    location.save(*UNI, 10, at(7, 29))
    assert (await w.trip("Politecnico", utc(at(9, 0)), utc(at(7, 30))))["there"]


async def test_leave_for_answers_with_the_line_the_stop_and_when_to_leave(leave, monkeypatch):
    from aide.tools.transit import leave_tools
    make, (db, timetable, location, alerts, push) = leave
    location.save(*HOME, 10, at(7, 25))
    monkeypatch.setattr("aide.tools.transit.utcnow", lambda: utc(at(7, 30)))
    (tool,) = leave_tools(make(FakeCal(), FakeMaps(ride())), ROME)
    text = await tool.handler(destination="Politecnico", arrive_by="2026-10-22T09:00")
    assert "to Porta Nuova (stop 252), there 3 min before line 4 at" in text
    assert "Tram alert [1] set" in text


async def test_only_uni_gets_an_alert_anywhere_else_is_by_car(leave):
    make, (db, timetable, location, alerts, push) = leave
    talk = CalEvent("talk", "Personal", "Club-owned stadiums", at(9, 0), at(10, 0), "Politecnico")
    location.save(*HOME, 10, at(7, 25))
    await make(FakeCal(talk), FakeMaps(ride())).tick(utc(at(7, 27)))
    assert alerts.all() == []
    assert db.conn.execute("SELECT state FROM leave_plans").fetchone()["state"] == "car"
    # Memory says the user takes the tram there: it counts as uni.
    db.conn.execute("DELETE FROM leave_plans")
    await make(FakeCal(talk), FakeMaps(ride()), mode="transit").tick(utc(at(7, 27)))
    assert len(alerts.all()) == 1


async def test_not_going_ends_the_alert_and_the_days_others_there(leave):
    make, (db, timetable, location, alerts, push) = leave
    day = timedelta(days=1)
    cal = FakeCal(lecture(uid="am"), lecture(start=at(14, 0), uid="pm"), lecture(start=at(9, 0) + day, uid="tue"))
    w = make(cal, FakeMaps(ride()))
    agent = Agent(FakeClient([]), db, ToolRegistry([]), model="m", tz=ROME, delegate=False)
    c = TestClient(create_app(agent, ReminderStore(db.conn), None, ROME, TOKEN, leave=w, transit_alerts=alerts))
    location.save(*HOME, 10, at(7, 25))
    await w.tick(utc(at(7, 27)))
    (a,) = alerts.all()
    assert c.post(f"/v1/transit/alerts/{a['id']}/not-going", headers=AUTH).json() == {"ok": True, "today": True}
    assert alerts.all() == [] and a["id"] in alerts.dropped  # gone, and its countdown ends at the next tick
    # The afternoon's lecture there: none.
    location.save(*HOME, 10, at(12, 25))
    w._events, w.maps = None, FakeMaps(ride(departs=at(13, 15)))
    await w.tick(utc(at(12, 27)))
    assert alerts.all() == []
    assert dict(db.conn.execute("SELECT event, state FROM leave_plans").fetchall())["pm"] == "not_going"
    # The next day's: as usual.
    location.save(*HOME, 10, at(7, 25) + day)
    w._events, w.maps = None, FakeMaps(ride(departs=at(8, 15) + day))
    await w.tick(utc(at(7, 27) + day))
    assert len(alerts.all()) == 1
    # A tram alert that isn't leave-now's: gone, nothing else skipped.
    own = alerts.create("1", "4", "08:15", now=utcnow())
    assert c.post(f"/v1/transit/alerts/{own['id']}/not-going", headers=AUTH).json() == {"ok": True, "today": False}
    assert c.post("/v1/transit/alerts/999/not-going", headers=AUTH).status_code == 404


async def test_an_unread_calendar_takes_no_alert_away(leave):
    make, (db, timetable, location, alerts, push) = leave
    cal = FakeCal(lecture())
    w = make(cal, FakeMaps(ride()))
    location.save(*HOME, 10, at(7, 25))
    await w.tick(utc(at(7, 30)))
    assert len(alerts.all()) == 1
    cal.events = lambda start, end: Events([], unread={"Work"})
    await w.tick(utc(at(7, 40)))
    assert len(alerts.all()) == 1 and db.conn.execute("SELECT COUNT(*) FROM leave_plans").fetchone()[0] == 1


async def test_a_newer_alert_with_a_fired_ones_id_is_left_alone(leave):
    make, (db, timetable, location, alerts, push) = leave
    cal = FakeCal(lecture())
    w = make(cal, FakeMaps(ride()))
    location.save(*HOME, 10, at(7, 25))
    await w.tick(utc(at(7, 30)))
    (old,) = alerts.all()
    alerts.delete(old["id"])  # fired
    mine = alerts.create(old["stop"], old["line"], "18:00", now=utc(at(7, 35)))
    assert mine["id"] == old["id"]
    cal.list = []
    await w.tick(utc(at(7, 40)))
    assert [a["id"] for a in alerts.all()] == [mine["id"]]
