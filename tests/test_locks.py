import asyncio
from datetime import date, datetime, timedelta, timezone
from zoneinfo import ZoneInfo

import pytest
from fastapi.testclient import TestClient

from aide.agent import Agent
from aide.agents import AGENTS, connectors
from aide.channels.api import create_app
from aide.db import Database
from aide.locks import LockStore
from aide.reminders import ReminderStore
from aide.tools import ToolRegistry
from aide.tools.locks import lock_tools
from test_agents import AUTH, ROME, FakeClient


def at(text: str) -> datetime:
    """A Rome wall-clock time, as UTC."""
    return datetime.fromisoformat(text).replace(tzinfo=ROME).astimezone(timezone.utc)


@pytest.fixture
def store():
    db = Database(":memory:")
    yield LockStore(db.conn, ROME)
    db.close()


def test_overnight_schedule_on_its_days(store):
    # 2026-10-27 is a Tuesday. Bedtime starts on weeknights (Sun–Thu) and ends the next morning.
    lock = store.schedule("Bedtime", "23:00", "07:00", [7, 1, 2, 3, 4], now=at("2026-10-27T12:00"))
    assert store.locked_until(lock, at("2026-10-27T22:59")) is None
    assert store.locked_until(lock, at("2026-10-27T23:30")) == at("2026-10-28T07:00")
    assert store.locked_until(lock, at("2026-10-28T06:59")) == at("2026-10-28T07:00")  # Tuesday night's, on Wednesday
    assert store.locked_until(lock, at("2026-10-28T07:00")) is None
    # Friday night isn't one of them, but Thursday night still runs into Friday morning.
    assert store.locked_until(lock, at("2026-10-30T06:00")) == at("2026-10-30T07:00")
    assert store.locked_until(lock, at("2026-10-30T23:30")) is None
    assert store.next_start(lock, at("2026-10-30T12:00")) == at("2026-11-01T23:00")  # Sunday


def test_one_off_lengths(store):
    now = at("2026-10-27T15:00")
    with pytest.raises(ValueError, match="15 minutes"):
        store.lock_for("Focus", minutes=10, now=now)
    with pytest.raises(ValueError, match="14 days"):
        store.lock_for("Focus", until=now + timedelta(days=14, minutes=1), now=now)
    with pytest.raises(ValueError, match="15 minutes"):
        store.schedule("Nap", "14:00", "14:10")
    with pytest.raises(ValueError, match="same time"):
        store.schedule("Always", "14:00", "14:00")
    lock = store.lock_for("Focus", minutes=60, now=now)
    assert store.locked_until(lock, now) == at("2026-10-27T16:00")
    assert store.as_json(lock, now)["locked"] is True
    assert store.all(at("2026-10-27T16:00")) == []  # gone once over


def test_unlock_needs_a_reason_and_opens_until_the_end(store):
    lock = store.schedule("Bedtime", "23:00", "07:00", [])
    night = at("2026-10-27T23:30")
    with pytest.raises(ValueError, match="reason"):
        store.unlock(lock["id"], "  ", now=night)
    with pytest.raises(ValueError, match="isn't on"):
        store.unlock(lock["id"], "call", now=at("2026-10-27T20:00"))
    opened = store.unlock(lock["id"], "a call with my sister", now=night)
    assert store.locked_until(opened, night) is None
    assert store.as_json(opened, night)["open_until"] == "2026-10-28T07:00:00+01:00"
    assert store.locked_until(opened, at("2026-10-28T23:30")) is not None  # back the next night
    assert [u["reason"] for u in store.unlocks(night - timedelta(days=1))] == ["a call with my sister"]

    once = store.lock_for("Focus", minutes=60, now=night)
    assert store.unlock(once["id"], "done early", now=night) is None
    assert [lock["title"] for lock in store.all(night)] == ["Bedtime"]


def test_a_lock_on_now_cant_be_moved_or_turned_off(store):
    lock = store.schedule("Bedtime", "23:00", "07:00", [])
    night = at("2026-10-27T23:30")
    with pytest.raises(ValueError, match="on now"):
        store.update(lock["id"], now=night, enabled=False)
    with pytest.raises(ValueError, match="on now"):
        store.update(lock["id"], now=night, start_time="01:00")
    assert store.update(lock["id"], now=night, title="Sleep")["title"] == "Sleep"
    assert store.update(lock["id"], now=at("2026-10-27T12:00"), start_time="22:30")["start_time"] == "22:30"


def test_changes_ask_for_a_sync(store):
    synced = []
    store.on_change.append(lambda: synced.append(1))
    lock = store.schedule("Bedtime", "23:00", "07:00", [])
    store.update(lock["id"], title="Sleep")
    store.delete(lock["id"])
    assert len(synced) == 3


def test_tools_queue_ending_and_deleting(store):
    tools = {t.name: t for t in lock_tools(store, ROME)}
    assert tools["end_lock"].confirm and tools["delete_lock"].confirm
    assert not tools["lock_now"].confirm
    assert set(tools) <= set(AGENTS["coach"].tools)
    screen = next(c for c in connectors(list(AGENTS["coach"].tools)) if c["id"] == "screen_time")
    assert not screen["read_only"]

    text = asyncio.run(tools["lock_now"].handler(title="Focus", minutes=45))
    assert text.startswith("Locked: [1] Focus") and "on now" in text and "set by Aide" in text
    listed = asyncio.run(tools["list_locks"].handler())
    assert "hasn't allowed Screen Time" in listed
    summary = asyncio.run(tools["end_lock"].describe(lock_id=1, reason="done"))
    assert "End 'Focus' early" in summary and "Reason: done" in summary


def test_a_strict_lock_ends_only_with_a_pass(store):
    now = at("2026-10-27T23:30")
    bed = store.schedule("Bedtime", "23:00", "07:00", [], strict=True)
    assert store.as_json(bed, now)["strict"] and "strict" in store.line(bed, now)
    with pytest.raises(ValueError, match="only an emergency pass"):
        store.unlock(bed["id"], "bored", now=now)
    with pytest.raises(ValueError, match="is on now"):
        store.update(bed["id"], now=now, strict=False)  # loosening it is unlocking
    with pytest.raises(ValueError, match="strict and on now"):
        store.delete(bed["id"], now=now)

    # Three a month: the fourth is refused, and they come back on the 1st.
    for day in (27, 28, 29):
        night = at(f"2026-10-{day}T23:30")
        store.unlock(bed["id"], "my sister called", use_pass=True, now=night)
    passes = store.passes(at("2026-10-30T23:30"))
    assert passes["left"] == 0 and len(passes["used"]) == 3 and passes["renews"] == "2026-11-01"
    with pytest.raises(ValueError, match="no emergency passes left"):
        store.unlock(bed["id"], "again", use_pass=True, now=at("2026-10-30T23:30"))
    assert store.passes(at("2026-11-01T23:30"))["left"] == 3

    # A pass isn't spent on a lock that isn't strict; making one strict while it's on is fine.
    focus = store.lock_for("Focus", minutes=60, now=at("2026-11-02T15:00"))
    focus = store.update(focus["id"], now=at("2026-11-02T15:10"), strict=True)
    assert focus["strict"]
    other = store.lock_for("Study", minutes=60, now=at("2026-11-02T15:00"))
    store.unlock(other["id"], "done", use_pass=True, now=at("2026-11-02T15:20"))
    assert store.passes(at("2026-11-02T15:30"))["left"] == 3


def test_strict_locks_cant_be_ended_from_chat(store):
    tools = {t.name: t for t in lock_tools(store, ROME)}
    text = asyncio.run(tools["lock_now"].handler(title="Exam prep", minutes=60, strict=True))
    assert "strict" in text
    with pytest.raises(ValueError, match="can't be ended from chat"):
        asyncio.run(tools["end_lock"].describe(lock_id=1, reason="please"))
    with pytest.raises(ValueError, match="strict and on now"):
        asyncio.run(tools["delete_lock"].describe(lock_id=1))
    assert "3 of 3 left" in asyncio.run(tools["list_locks"].handler())


@pytest.fixture
def client():
    db = Database(":memory:")
    agent = Agent(FakeClient([]), db, ToolRegistry([]), model="m", tz=ROME, delegate=False)
    yield TestClient(create_app(agent, ReminderStore(db.conn), None, ROME, "t"))
    db.close()


def test_api(client):
    made = client.post("/v1/locks", json={"title": "Focus", "minutes": 30}, headers=AUTH).json()
    assert made["once"] and made["locked"] and made["until"]
    # Two hours from now, so it's never on while this runs (a lock that's on can't be edited).
    start = (datetime.now(ROME) + timedelta(hours=2)).strftime("%H:00")
    end = (datetime.now(ROME) + timedelta(hours=3)).strftime("%H:00")
    bed = client.post("/v1/locks", json={"title": "Bedtime", "start": start, "end": end, "days": []},
                      headers=AUTH).json()
    assert bed["summary"] == f"Every day {start}–{end}" and bed["start"] == start and not bed["once"]
    assert client.post("/v1/locks", json={"title": "x"}, headers=AUTH).status_code == 400

    assert client.patch(f"/v1/locks/{bed['id']}", json={"days": [1, 2, 3, 4, 5]},
                        headers=AUTH).json()["summary"] == f"Mon–Fri {start}–{end}"
    assert client.post(f"/v1/locks/{made['id']}/unlock", json={"reason": "finished"},
                       headers=AUTH).json() == {"lock": None}

    client.put("/v1/locks/device", json={"authorized": True, "allowed_apps": 3}, headers=AUTH)
    got = client.get("/v1/locks", headers=AUTH).json()
    assert [lock["title"] for lock in got["locks"]] == ["Bedtime"]
    assert got["device"]["authorized"] and got["device"]["allowed_apps"] == 3
    feed = client.get("/v1/activity", headers=AUTH).json()
    assert any(item["title"] == "You unlocked 'Focus' early" for item in feed["items"])

    assert client.delete(f"/v1/locks/{bed['id']}", headers=AUTH).json() == {"ok": True}
    assert client.delete(f"/v1/locks/{bed['id']}", headers=AUTH).status_code == 404


def test_api_strict_and_passes(client):
    made = client.post("/v1/locks", json={"title": "Exam prep", "minutes": 30, "strict": True}, headers=AUTH).json()
    assert made["strict"] and made["locked"]
    assert client.post(f"/v1/locks/{made['id']}/unlock", json={"reason": "x"}, headers=AUTH).status_code == 400
    assert client.get("/v1/locks", headers=AUTH).json()["passes"]["left"] == 3
    assert client.post(f"/v1/locks/{made['id']}/unlock", json={"reason": "an emergency", "pass": True},
                       headers=AUTH).json() == {"lock": None}
    passes = client.get("/v1/locks", headers=AUTH).json()["passes"]
    assert passes["left"] == 2 and passes["used"][0]["reason"] == "an emergency"
    feed = client.get("/v1/activity", headers=AUTH).json()
    assert any(item["title"] == "You unlocked 'Exam prep' early with an emergency pass" for item in feed["items"])


def test_a_sealed_lock_holds_to_its_end(store):
    now = at("2026-11-29T22:00")
    lock = store.lock_for("Exams", until=at("2026-12-04T18:00"), sealed=True, now=now)
    assert lock["strict"] and lock["sealed"]
    assert store.locked_until(lock, at("2026-12-02T12:00")) == at("2026-12-04T18:00")
    with pytest.raises(ValueError, match="sealed"):
        store.unlock(lock["id"], "an emergency", use_pass=True, now=at("2026-11-30T10:00"))
    with pytest.raises(ValueError, match="strict"):
        store.delete(lock["id"], now=at("2026-11-30T10:00"))
    assert store.passes(at("2026-11-30T10:00"))["left"] == 3
    assert "sealed" in store.line(lock, now)


def test_api_lock_until(client):
    until = (datetime.now(ROME) + timedelta(days=3)).replace(second=0, microsecond=0)
    made = client.post("/v1/locks", json={"title": "Exams", "until": until.isoformat(), "sealed": True},
                       headers=AUTH).json()
    assert made["once"] and made["locked"] and made["sealed"] and made["strict"]
    assert datetime.fromisoformat(made["ends_at"]) == until
    assert client.post(f"/v1/locks/{made['id']}/unlock", json={"reason": "x", "pass": True},
                       headers=AUTH).status_code == 400
    too_long = (datetime.now(ROME) + timedelta(days=15)).isoformat()
    assert client.post("/v1/locks", json={"title": "Long", "until": too_long}, headers=AUTH).status_code == 400


def test_api_lock_colour(client):
    made = client.post("/v1/locks", json={"title": "Mornings", "windows": [{"day": 1, "start": "07:00", "end": "09:00"}],
                                          "color": "#3d7db0"}, headers=AUTH).json()
    assert made["color"] == "#3D7DB0"
    sealed = client.post("/v1/locks", json={"title": "Now", "minutes": 60, "sealed": True}, headers=AUTH).json()
    got = client.patch(f"/v1/locks/{sealed['id']}", json={"color": "#FF0000"}, headers=AUTH)
    assert got.status_code == 200 and got.json()["color"] == "#FF0000"  # even while it holds: it's only the look
    assert client.patch(f"/v1/locks/{made['id']}", json={"color": ""}, headers=AUTH).json()["color"] is None
    assert client.patch(f"/v1/locks/{made['id']}", json={"color": "red"}, headers=AUTH).status_code == 400


def test_limits_reached_unlocked_and_strict(store):
    now = at("2026-11-02T15:00")  # a Monday
    with pytest.raises(ValueError, match="5 minutes"):
        store.add_limit("Social", 2)
    social = store.add_limit("Social", 30, [], now=now)
    assert store.limit_summary(social) == "30 min a day"
    assert store.limit_summary(store.add_limit("Games", 90, [1, 2, 3, 4, 5])) == "1 h 30 min on Mon–Fri"
    assert not store.reached(social, now)
    with pytest.raises(ValueError, match="isn't reached"):
        store.unlock_limit(social["id"], "a call", now=now)

    store.limit_reached(social["id"], "2026-11-02", at("2026-11-02T14:20"))
    social = store.get_limit(social["id"])
    assert store.reached(social, now)
    j = store.limit_json(social, now)
    assert j["reached_today"] and j["reached"].startswith("2026-11-02T14:20") and not j["open_today"]
    assert "reached at 14:20, locked until midnight" in store.limit_line(social, now)
    assert not store.reached(social, at("2026-11-03T09:00"))  # a new day

    store.unlock_limit(social["id"], "sending a photo", now=now)
    assert not store.reached(store.get_limit(social["id"]), now)
    assert store.limit_json(store.get_limit(social["id"]), now)["open_today"]
    assert store.passes(now)["left"] == 3  # not strict: no pass

    exam = store.add_limit("Exam week", 20, [], strict=True, now=now)
    store.limit_reached(exam["id"], "2026-11-02", None)
    for change in ({"minutes": 40}, {"enabled": False}, {"strict": False}, {"days": [2]}):
        with pytest.raises(ValueError, match="strict and reached"):
            store.update_limit(exam["id"], now=now, **change)
    with pytest.raises(ValueError, match="strict and reached"):
        store.delete_limit(exam["id"], now=now)
    assert store.update_limit(exam["id"], now=now, minutes=15, title="Exams")["minutes"] == 15  # tighter is fine
    with pytest.raises(ValueError, match="strict"):
        store.unlock_limit(exam["id"], "please", now=now)
    store.unlock_limit(exam["id"], "an emergency", use_pass=True, now=now)
    assert store.passes(now)["left"] == 2
    assert store.update_limit(exam["id"], now=at("2026-11-03T09:00"), minutes=60)["minutes"] == 60  # next day


def test_usage_only_goes_up(store):
    now = at("2026-11-02T21:00")
    assert "No screen time" in store.usage_text(now)
    store.record_usage([("2026-10-31", 200), ("2026-11-01", 165), ("2026-11-02", 90)], now=now)
    store.record_usage([("2026-11-02", 60), ("2026-11-01", 180)], now=now)  # an older count doesn't lower it
    assert [d["minutes"] for d in store.usage(date(2026, 10, 31))] == [200, 180, 90]
    text = store.usage_text(now)
    assert "Usual (average of 2 days): 3 h 10 min" in text and "Mon 02 Nov: 1 h 30 min so far" in text
    with pytest.raises(ValueError, match="out of range"):
        store.record_usage([("2026-11-05", 10)], now=now)


def test_api_limits_and_usage(client):
    social = client.post("/v1/limits", json={"title": "Social", "minutes": 30}, headers=AUTH).json()
    assert social["summary"] == "30 min a day" and not social["reached_today"]
    today = datetime.now(ROME).date().isoformat()
    assert client.post(f"/v1/limits/{social['id']}/unlock", json={"reason": "x"}, headers=AUTH).status_code == 400
    assert client.put("/v1/screen/usage", json={
        "days": [{"date": today, "minutes": 75}],
        "limits": [{"id": social["id"], "date": today, "at": datetime.now(ROME).isoformat()}, {"id": 999, "date": today}],
    }, headers=AUTH).json() == {"ok": True}
    got = client.get("/v1/locks", headers=AUTH).json()["limits"][0]
    assert got["reached_today"] and got["reached"]
    assert client.get("/v1/screen/usage", headers=AUTH).json()["days"][-1]["minutes"] == 75
    after = client.post(f"/v1/limits/{social['id']}/unlock", json={"reason": "a message"}, headers=AUTH).json()
    assert after["open_today"]
    assert client.patch(f"/v1/limits/{social['id']}", json={"minutes": 45}, headers=AUTH).json()["minutes"] == 45
    assert client.delete(f"/v1/limits/{social['id']}", headers=AUTH).json() == {"ok": True}
    assert client.patch(f"/v1/limits/{social['id']}", json={"minutes": 45}, headers=AUTH).status_code == 404


def test_coachs_screen_line_says_what_holds_or_comes_next(store):
    now = at("2026-11-02T15:00")  # a Monday
    assert store.coach_line(now).startswith("No locks or limits yet.")
    bedtime = store.schedule("Bedtime", "23:00", "07:00", [])
    assert store.coach_line(now) == "Bedtime starts at 23:00."
    assert store.coach_line(at("2026-11-02T23:30")) == "Bedtime is on until 07:00 tomorrow."
    store.update(bedtime["id"], enabled=False, now=now)
    assert store.coach_line(now) == "Bedtime is switched off, so nothing locks for now."
    social = store.add_limit("Social", 30, now=now)
    assert store.coach_line(now) == "Today's limits: Social, 30 min."
    store.limit_reached(social["id"], "2026-11-02", now)
    assert store.coach_line(now) == "Social is used up for today; it opens again at midnight."
    store.set_device(False, 0, now)
    assert store.coach_line(now).startswith("Screen Time isn't allowed on the phone")
    store.set_device(True, 3, now)
    # The week before at 2 h a day, the last one at 3 h: an hour more.
    store.record_usage([((date(2026, 11, 2) - timedelta(days=n)).isoformat(), 120 if n > 7 else 180)
                        for n in range(1, 15)], now)
    assert store.coach_line(now).endswith(" This week's about 1h00 a day more than the week before.")


def test_lists_seeded_and_used_by_locks_and_limits(store):
    assert [x["name"] for x in store.lists()] == ["Work", "Sleep"]
    assert LockStore(store.conn, ROME).lists() == store.lists()  # seeded once, not again on the next start
    sonno = store.lists()[1]
    sonno = store.update_list(sonno["id"], mac=["com.valvesoftware.steam", " site:youtube.com ", "com.valvesoftware.steam"])
    assert sonno["mac"] == ["com.valvesoftware.steam", "site:youtube.com"]

    bed = store.schedule("Bedtime", "23:00", "07:00", [], list_id=sonno["id"], now=at("2026-10-27T12:00"))
    assert store.as_json(bed, at("2026-10-27T12:00"))["list"] == sonno["id"]
    with pytest.raises(ValueError, match="no list"):
        store.schedule("Nap", "14:00", "15:00", [], list_id=99)
    # On now: apps can be added to its list, and taken out while it isn't strict; strict, only added. The list
    # can't go, nor the lock change list.
    night = at("2026-10-27T23:30")
    store.update_list(sonno["id"], mac=["com.valvesoftware.steam", "site:youtube.com", "site:reddit.com"], now=night)
    store.update_list(sonno["id"], mac=["com.valvesoftware.steam", "site:youtube.com"], now=night)
    store.update(bed["id"], strict=True, now=night)
    store.update_list(sonno["id"], mac=["com.valvesoftware.steam", "site:youtube.com", "site:reddit.com"], now=night)
    with pytest.raises(ValueError, match="is strict.*holds now"):
        store.update_list(sonno["id"], mac=["site:reddit.com"], now=night)
    with pytest.raises(ValueError, match="holds now"):
        store.delete_list(sonno["id"], now=night)
    with pytest.raises(ValueError, match="is on now"):
        store.update(bed["id"], list_id=0, now=night)
    assert store.update(bed["id"], list_id=0, strict=False, now=at("2026-10-28T12:00"))["list_id"] is None

    limit = store.add_limit("Social", 30, list_id=sonno["id"])
    assert store.limit_json(limit)["list"] == sonno["id"]
    store.delete_list(sonno["id"], now=at("2026-10-28T12:00"))
    assert store.get_limit(limit["id"])["list_id"] is None
    assert [x["name"] for x in store.lists()] == ["Work"]


def test_rations_count_the_days_opens(store):
    telegram = store.add_ration("Telegram", 3)
    assert telegram["gap"] == 3
    morning = at("2026-10-27T09:00")
    for n in range(3):
        store.open_ration(telegram["id"], f"k{n}", "phone", now=morning + timedelta(minutes=n))
    store.open_ration(telegram["id"], "k0", "phone", now=morning + timedelta(hours=1))  # sent again: the same open
    j = store.ration_json(telegram, morning + timedelta(hours=1))
    assert j["used_today"] == 3 and j["left_today"] == 0 and j["summary"] == "3 opens a day"
    with pytest.raises(ValueError, match="no opens"):
        store.open_ration(telegram["id"], "mac-1", "mac", now=morning + timedelta(hours=2))
    # The phone already let it open (offline, from what it last knew): kept anyway.
    store.open_ration(telegram["id"], "k3", "phone", granted=True, now=morning + timedelta(hours=2))
    assert store.ration_json(telegram, morning + timedelta(hours=2))["used_today"] == 4
    # A new day.
    assert store.ration_json(telegram, at("2026-10-28T08:00"))["left_today"] == 3
    # Sent late, it counts on the day it happened.
    store.open_ration(telegram["id"], "late", "phone", at=at("2026-10-27T23:50"), granted=True,
                      now=at("2026-10-28T08:00"))
    assert store.ration_json(telegram, at("2026-10-28T08:00"))["used_today"] == 0
    with pytest.raises(ValueError, match="1 to"):
        store.update_ration(telegram["id"], opens=0)
    with pytest.raises(ValueError, match="minutes after"):
        store.update_ration(telegram["id"], gap=1)
    assert store.update_ration(telegram["id"], enabled=False)["enabled"] is False
    with pytest.raises(ValueError, match="is off"):
        store.open_ration(telegram["id"], "k9", "mac", now=at("2026-10-28T08:00"))
    store.delete_ration(telegram["id"])
    assert store.rations() == []


def test_api_lists_and_rations(client):
    got = client.get("/v1/locks", headers=AUTH).json()
    lavoro = got["lists"][0]
    assert lavoro == {"id": lavoro["id"], "name": "Work", "mac": [], "only": False, "phone": None} and got["rations"] == []
    made = client.post("/v1/lists", json={"name": "Games", "mac": ["com.valvesoftware.steam"]}, headers=AUTH).json()
    assert made["mac"] == ["com.valvesoftware.steam"]
    assert client.patch(f"/v1/lists/{made['id']}", json={"name": "Giochi"}, headers=AUTH).json()["name"] == "Giochi"
    limit = client.post("/v1/limits", json={"title": "Games", "minutes": 30, "list": made["id"]}, headers=AUTH).json()
    assert limit["list"] == made["id"]
    assert client.patch(f"/v1/limits/{limit['id']}", json={"list": 0}, headers=AUTH).json()["list"] is None
    lock = client.post("/v1/locks", json={"title": "Focus", "minutes": 30, "list": lavoro["id"]}, headers=AUTH).json()
    assert lock["list"] == lavoro["id"]
    assert client.delete(f"/v1/lists/{lavoro['id']}", headers=AUTH).status_code == 400  # Focus holds now
    assert client.delete(f"/v1/lists/{made['id']}", headers=AUTH).json() == {"ok": True}

    ration = client.post("/v1/rations", json={"title": "Telegram", "opens": 2, "gap": 5}, headers=AUTH).json()
    assert ration["left_today"] == 2 and ration["gap"] == 5 and ration["list"] is None
    body = {"key": "mac-a", "device": "mac"}
    assert client.post(f"/v1/rations/{ration['id']}/open", json=body, headers=AUTH).json()["left_today"] == 1
    assert client.post(f"/v1/rations/{ration['id']}/open", json=body, headers=AUTH).json()["left_today"] == 1
    opened = client.post(f"/v1/rations/{ration['id']}/open", json={"key": "p1", "at": datetime.now(ROME).isoformat()},
                         headers=AUTH).json()
    assert opened["left_today"] == 0 and [o["device"] for o in opened["opened"]] == ["mac", "phone"]
    assert client.post(f"/v1/rations/{ration['id']}/open", json={"key": "p2"}, headers=AUTH).status_code == 400
    assert client.post(f"/v1/rations/{ration['id']}/open", json={"key": "p3", "at": "2026-10-27T09:00"},
                       headers=AUTH).status_code == 400  # no offset
    assert client.patch(f"/v1/rations/{ration['id']}", json={"opens": 4}, headers=AUTH).json()["left_today"] == 2
    assert client.get("/v1/locks", headers=AUTH).json()["rations"][0]["title"] == "Telegram"
    assert client.delete(f"/v1/rations/{ration['id']}", headers=AUTH).json() == {"ok": True}
    assert client.post(f"/v1/rations/{ration['id']}/open", json=body, headers=AUTH).status_code == 404


def test_windows_painted_on_the_week(store):
    # 2026-10-26 is a Monday. Mornings Mon–Fri, an afternoon on Tuesday, and Sunday night into Monday.
    windows = [{"day": d, "start": "09:00", "end": "12:00"} for d in range(1, 6)]
    windows += [{"day": 2, "start": "14:00", "end": "18:00"}, {"day": 2, "start": "17:00", "end": "18:30"},
                {"day": 7, "start": "23:00", "end": "24:00"}, {"day": 1, "start": "00:00", "end": "07:00"}]
    lock = store.schedule("Work", windows=windows, now=at("2026-10-26T08:00"))
    assert store.locked_until(lock, at("2026-10-26T08:59")) is None
    assert store.locked_until(lock, at("2026-10-26T09:00")) == at("2026-10-26T12:00")
    assert store.locked_until(lock, at("2026-10-27T15:00")) == at("2026-10-27T18:30")  # overlapping pieces joined
    assert store.locked_until(lock, at("2026-10-26T15:00")) is None  # only Tuesday afternoons
    # Sunday 23:00 runs into Monday 07:00 as one, across the week's end.
    assert store.locked_until(lock, at("2026-11-01T23:30")) == at("2026-11-02T07:00")
    assert store.locked_until(lock, at("2026-10-26T06:00")) == at("2026-10-26T07:00")
    assert store.next_start(lock, at("2026-10-27T12:30")) == at("2026-10-27T14:00")
    assert store.next_start(lock, at("2026-10-30T13:00")) == at("2026-11-01T23:00")
    data = store.as_json(lock, at("2026-10-26T10:00"))
    assert data["locked"] and data["until"] == "2026-10-26T12:00:00+01:00"
    assert {"day": 2, "start": "14:00", "end": "18:30"} in data["windows"] and len(data["windows"]) == 8
    assert data["summary"] == "Mon–Fri 09:00–12:00, Tue 14:00–18:30, Sun 23:00–07:00"
    # Older apps get the commonest stretch.
    assert (data["start"], data["end"], data["days"]) == ("09:00", "12:00", [1, 2, 3, 4, 5])


def test_windows_checks_and_switching_back(store):
    with pytest.raises(ValueError, match="15 minutes"):
        store.schedule("Short", windows=[{"day": 1, "start": "09:00", "end": "09:10"}])
    with pytest.raises(ValueError, match="after it starts"):
        store.schedule("Night", windows=[{"day": 1, "start": "23:00", "end": "07:00"}])
    with pytest.raises(ValueError, match="whole week"):
        store.schedule("Always", windows=[{"day": d, "start": "00:00", "end": "24:00"} for d in range(1, 8)])
    # 10 minutes on Sunday night is fine when it runs on into Monday.
    lock = store.schedule("Late", windows=[[7, "23:50", "24:00"], [1, "00:00", "01:00"]])
    assert store.locked_until(lock, at("2026-11-01T23:55")) == at("2026-11-02T01:00")
    # A plain start and end again drops the windows.
    lock = store.update(lock["id"], now=at("2026-10-28T12:00"), start_time="22:00", end_time="06:00", days=[])
    assert lock["windows"] is None and store.summary(lock, at("2026-10-28T12:00")) == "Every day 22:00–06:00"
    assert len(store.as_json(lock)["windows"]) == 14  # every evening and every morning


def test_painted_lock_on_now_cant_move(store):
    lock = store.schedule("Work", windows=[{"day": 1, "start": "09:00", "end": "12:00"}])
    with pytest.raises(ValueError, match="on now"):
        store.update(lock["id"], now=at("2026-10-26T10:00"), windows=[{"day": 1, "start": "10:30", "end": "12:00"}])
    lock = store.update(lock["id"], now=at("2026-10-26T13:00"), windows=[{"day": 3, "start": "10:00", "end": "11:00"}])
    assert store.summary(lock, at("2026-10-26T13:00")) == "Wed 10:00–11:00"


def test_windows_through_the_api(client):
    # Days that aren't today: a window on now holds the lock, and a holding lock can't change (a Monday morning
    # failed this on 2026-12-21).
    names = {1: "Mon", 3: "Wed", 5: "Fri"}
    a, b = [d for d in names if d != datetime.now(ZoneInfo("Europe/Rome")).isoweekday()][:2]
    body = {"title": "Work", "windows": [{"day": a, "start": "09:00", "end": "12:00"},
                                         {"day": b, "start": "14:00", "end": "16:00"}]}
    lock = client.post("/v1/locks", json=body, headers=AUTH).json()
    assert lock["once"] is False and lock["summary"] == f"{names[a]} 09:00–12:00, {names[b]} 14:00–16:00"
    assert lock["windows"] == body["windows"]
    windows = [{"day": 2, "start": "08:00", "end": "10:00"}]
    lock = client.patch(f"/v1/locks/{lock['id']}", json={"windows": windows}, headers=AUTH).json()
    assert lock["windows"] == windows and lock["summary"] == "Tue 08:00–10:00"
    bad = client.patch(f"/v1/locks/{lock['id']}", json={"windows": [{"day": 9, "start": "08:00", "end": "10:00"}]},
                       headers=AUTH)
    assert bad.status_code == 400


def test_harder_ways_out(store):
    now = at("2026-11-30T12:00")  # a Monday
    lock = store.schedule("Evenings", "20:00", "23:00", [], now=now)
    with pytest.raises(ValueError, match="at least 4"):
        store.set_unlock(lock["id"], "password", password="abc", now=now)
    store.set_unlock(lock["id"], "password", password="tulip", now=now)
    assert store.as_json(store.get(lock["id"]), now)["unlock"] == {"how": "password"}  # never the hash
    # Every way out takes it: turning it off, moving it, deleting it, changing the rule, ending it early.
    with pytest.raises(ValueError, match="password your friend set"):
        store.update(lock["id"], now=now, enabled=False)
    with pytest.raises(ValueError, match="isn't the password"):
        store.update(lock["id"], now=now, start_time="21:00", password="rose")
    with pytest.raises(ValueError, match="password your friend set"):
        store.delete(lock["id"], now=now)
    with pytest.raises(ValueError, match="password your friend set"):
        store.set_unlock(lock["id"], None, now=now)
    evening = at("2026-11-30T21:00")
    with pytest.raises(ValueError, match="password your friend set"):
        store.unlock(lock["id"], "a call", now=evening)
    # The name, the colour, a heads-up and a stricter lock are free.
    assert store.update(lock["id"], now=now, title="Nights", warn=5, strict=True)["warn"] == 5
    store.update(lock["id"], now=now, strict=False, password="tulip")
    assert store.unlock(lock["id"], "a call", now=evening, password="tulip")["open_until"]

    hours = store.schedule("Mornings", "07:00", "09:00", [], now=now)
    store.set_unlock(hours["id"], "hours", start="18:00", end="19:00", now=now)
    with pytest.raises(ValueError, match="only between 18:00 and 19:00"):
        store.update(hours["id"], now=now, enabled=False)
    assert not store.update(hours["id"], now=at("2026-11-30T18:30"), enabled=False)["enabled"]
    assert store.as_json(store.get(hours["id"]), at("2026-11-30T18:30"))["unlock"]["open"] is True

    text = store.schedule("Study", "14:00", "18:00", [], now=now)
    store.set_unlock(text["id"], "text", now=now)
    assert store.get(text["id"])["unlock_rule"] == {"how": "text", "length": 300}
    with pytest.raises(ValueError, match="on now"):  # can't be eased while it holds
        store.set_unlock(text["id"], None, now=at("2026-11-30T15:00"))
    store.set_unlock(text["id"], "restart", now=now)  # free when it isn't on: asked on the device
    assert "after a restart" in store.line(store.get(text["id"]), now)


def test_allowance_breaks(store):
    now = at("2026-11-30T15:00")
    lock = store.schedule("Study", "14:00", "18:00", [], now=now)
    with pytest.raises(ValueError, match="no allowance"):
        store.take_break(lock["id"], 5, now=now)
    store.update(lock["id"], now=at("2026-11-30T12:00"), allowance=15)
    with pytest.raises(ValueError, match="on now"):  # more breaks is a way out while it holds
        store.update(lock["id"], now=now, allowance=30)
    lock = store.take_break(lock["id"], 10, now=now)
    j = store.as_json(lock, now + timedelta(minutes=1))
    assert not j["locked"] and j["break_until"].startswith("2026-11-30T15:10") and j["allowance_left"] == 5
    assert store.locked_until(lock, now + timedelta(minutes=10)) == at("2026-11-30T18:00")  # back after it
    with pytest.raises(ValueError, match="5 min"):
        store.take_break(lock["id"], 6, now=now + timedelta(minutes=11))
    lock = store.take_break(lock["id"], 5, now=now + timedelta(minutes=11))
    lock = store.take_break(lock["id"], 0, now=now + timedelta(minutes=12))  # ended early: 4 whole minutes back
    assert store.locked_until(lock, now + timedelta(minutes=12)) and store.allowance_left(lock, now) == 4
    assert store.allowance_left(lock, at("2026-12-01T15:00")) == 15  # a new time, a new allowance
    assert store.update(lock["id"], now=now, allowance=10)["allowance"] == 10  # less is fine any time


def test_free_time_spent_on_a_device(store):
    now = at("2026-11-30T15:00")
    lock = store.schedule("Study", "14:00", "18:00", [], now=at("2026-11-30T12:00"))
    with pytest.raises(ValueError, match="no allowance"):
        store.spend(lock["id"], 1, now=now)
    store.update(lock["id"], now=at("2026-11-30T12:00"), allowance=60)
    store.spend(lock["id"], 10, now=now)
    lock = store.spend(lock["id"], 1, now=now + timedelta(minutes=11))
    j = store.as_json(lock, now + timedelta(minutes=12))
    assert j["locked"] and j["allowance_left"] == 49 and j["break_until"] is None  # nothing opens on the server
    assert store.allowance_left(store.spend(lock["id"], 90, now=now), now) == 0  # at most what's left
    with pytest.raises(ValueError, match="on now"):
        store.spend(lock["id"], 1, now=at("2026-11-30T19:00"))
    assert store.allowance_left(lock, at("2026-12-01T15:00")) == 60


def test_breaks_of_a_set_length_with_a_reason(store):
    now = at("2026-11-30T15:00")
    lock = store.lock_for("Exams", minutes=360, strict=True, now=at("2026-11-30T12:00"))
    store.set_extras(lock["id"], allowance=60)
    store.spend(lock["id"], 20, now=now)  # free time so far
    # While it's on: less allowance and breaks with a reason are stricter, so they're fine.
    lock = store.update(lock["id"], now=now, allowance=15, break_minutes=5)
    store.conn.execute("DELETE FROM screen_breaks WHERE lock_id = ?", (lock["id"],))  # starting from now
    j = store.as_json(lock, now)
    assert j["break_minutes"] == 5 and j["breaks_left"] == 3 and "3 breaks of 5 min" in store.line(lock, now)
    with pytest.raises(ValueError, match="not free time"):
        store.spend(lock["id"], 1, now=now)
    with pytest.raises(ValueError, match="breaks of 5 min"):
        store.take_break(lock["id"], 10, reason="a video", now=now)
    with pytest.raises(ValueError, match="needs a reason"):
        store.take_break(lock["id"], 5, reason="  ", now=now)
    lock = store.take_break(lock["id"], 5, reason="the lecture's recording", now=now)
    assert store.as_json(lock, now + timedelta(minutes=1))["breaks_left"] == 2
    assert store.conn.execute("SELECT reason FROM screen_breaks WHERE lock_id = ?",
                              (lock["id"],)).fetchone()[0] == "the lecture's recording"
    lock = store.take_break(lock["id"], 0, now=now + timedelta(minutes=1))  # ended early: still one of the three
    assert store.breaks_left(lock, now) == 2
    store.take_break(lock["id"], 5, reason="b", now=now + timedelta(minutes=10))
    store.take_break(lock["id"], 5, reason="c", now=now + timedelta(minutes=20))
    with pytest.raises(ValueError, match="no allowance left"):
        store.take_break(lock["id"], 5, reason="d", now=now + timedelta(minutes=30))
    with pytest.raises(ValueError, match="on now"):  # back to free time is looser
        store.update(lock["id"], now=now + timedelta(minutes=30), break_minutes=0)


def test_a_list_the_phone_has_nothing_for(store):
    mac = store.add_list("Exams · Mac", ["site:youtube.com"])
    assert mac["phone"] is None
    lock = store.lock_for("Exams", minutes=30, list_id=mac["id"])
    assert store.on_phone(lock) and store.on_phone(store.lock_for("Plain", minutes=30))
    changed = []
    store.on_change.append(lambda: changed.append(1))
    assert store.update_list(mac["id"], phone=False)["phone"] is False and changed == [1]
    assert not store.on_phone(lock)
    store.update_list(mac["id"], phone=False)
    assert changed == [1]  # the same again: nothing
    assert store.update_list(mac["id"], phone=True)["phone"] is True and store.on_phone(lock)


def test_a_break_is_no_way_round_the_rules(store):
    now = at("2026-11-30T15:00")
    lock = store.schedule("Study", "14:00", "18:00", [], strict=True, now=at("2026-11-30T12:00"))
    store.update(lock["id"], now=at("2026-11-30T12:00"), allowance=15)
    store.set_unlock(lock["id"], "password", password="tulip", now=at("2026-11-30T12:00"))
    store.take_break(lock["id"], 10, now=now)
    during = now + timedelta(minutes=2)
    with pytest.raises(ValueError, match="on now"):  # still on for what may change: the break is a pause
        store.update(lock["id"], now=during, password="tulip", end="15:30")
    with pytest.raises(ValueError, match="strict"):
        store.delete(lock["id"], now=during, password="tulip")
    with pytest.raises(ValueError, match="on now"):
        store.set_unlock(lock["id"], None, current="tulip", now=during)


def test_only_lists_loosen_the_other_way(store):
    now = at("2026-11-30T15:00")
    work = store.add_list("Work only", ["com.apple.Notes", "site:wikipedia.org"], only=True)
    assert work["only"]
    store.lock_for("Deep work", minutes=60, strict=True, list_id=work["id"], now=now)
    with pytest.raises(ValueError, match="nothing more can stay open"):
        store.update_list(work["id"], mac=work["mac"] + ["com.apple.Safari"], now=now)
    with pytest.raises(ValueError, match="nothing more can stay open"):
        store.update_list(work["id"], only=False, now=now)
    assert store.update_list(work["id"], mac=["com.apple.Notes"], now=now)["mac"] == ["com.apple.Notes"]  # tighter


def test_api_ways_out_and_breaks(client):
    made = client.post("/v1/locks", json={"title": "Now", "minutes": 60, "allowance": 10,
                                          "unlock": {"how": "password", "password": "tulip"}}, headers=AUTH).json()
    assert made["unlock"] == {"how": "password"} and made["allowance_left"] == 10
    lid = made["id"]
    assert client.post(f"/v1/locks/{lid}/unlock", json={"reason": "x"}, headers=AUTH).status_code == 400
    got = client.post(f"/v1/locks/{lid}/break", json={"minutes": 4}, headers=AUTH).json()
    assert got["break_until"] and got["allowance_left"] == 6 and not got["locked"]
    back = client.post(f"/v1/locks/{lid}/break", json={"minutes": 0}, headers=AUTH).json()
    assert back["locked"]
    spent = client.post(f"/v1/locks/{lid}/spent", json={"minutes": 3}, headers=AUTH).json()
    assert spent["locked"] and spent["allowance_left"] == back["allowance_left"] - 3
    assert client.request("DELETE", f"/v1/locks/{lid}", headers=AUTH).status_code == 400
    assert client.request("DELETE", f"/v1/locks/{lid}", json={"password": "tulip"}, headers=AUTH).status_code == 200
    listed = client.post("/v1/lists", json={"name": "Only work", "only": True}, headers=AUTH).json()
    assert listed["only"] and client.patch(f"/v1/lists/{listed['id']}", json={"only": False},
                                           headers=AUTH).json()["only"] is False
    assert client.patch(f"/v1/lists/{listed['id']}", json={"phone": False}, headers=AUTH).json()["phone"] is False


def test_a_lock_in_two_parts(store):
    """Macro: strict with 30 min of free time on the Mac, plain and always on on the phone."""
    noon = at("2026-12-15T12:00")  # a Tuesday
    lock = store.schedule("Macro", "14:00", "20:00", [2, 3, 4], now=noon, list_id=1)
    phone = store.split(lock["id"], "phone", now=noon)
    mac = store.get(phone["twin"])
    assert (phone["device"], mac["device"], mac["twin"]) == ("phone", "mac", phone["id"])
    assert store.on_phone(phone) and not store.on_phone(mac)
    with pytest.raises(ValueError, match="already"):
        store.split(mac["id"], "mac", now=noon)
    # Each part its own strict and free time; what they share follows.
    store.update(mac["id"], now=noon, strict=True, allowance=30)
    store.update(phone["id"], now=noon, title="Exams", start_time="15:00", list_id=2)
    mac, phone = store.get(mac["id"]), store.get(phone["id"])
    assert (mac["title"], mac["start_time"], mac["list_id"]) == ("Exams", "15:00", 2)
    assert mac["strict"] and mac["allowance"] == 30 and not phone["strict"] and not phone["allowance"]
    store.set_color(phone["id"], "#112233")
    assert store.get(mac["id"])["color"] == "#112233"
    assert "Mac part only" in store.line(mac, noon) and store.as_json(mac, noon)["twin"] == phone["id"]
    assert store.coach_line(at("2026-12-15T16:00")).startswith("Exams is on until 20:00. It's strict on the Mac")

    # On: the phone's part ends early alone; moving the hours is refused for both, since the Mac's still holds.
    on = at("2026-12-15T16:00")
    store.unlock(phone["id"], "a call", now=on)
    assert store.locked_until(store.get(phone["id"]), on) is None and store.locked_until(store.get(mac["id"]), on)
    with pytest.raises(ValueError, match="on now"):
        store.update(phone["id"], now=on, end_time="19:00")
    assert store.get(phone["id"])["end_time"] == "20:00"
    with pytest.raises(ValueError, match="strict and on"):
        store.delete(phone["id"], now=on)
    assert len(store.all(on)) == 2
    with pytest.raises(ValueError, match="strict and on"):
        store.join(phone["id"], now=on)

    # Over: one lock again, the part kept.
    joined = store.join(phone["id"], now=at("2026-12-15T21:00"))
    assert joined["device"] is None and joined["twin"] is None and [x["id"] for x in store.all()] == [phone["id"]]
    store.split(joined["id"], "mac", now=noon)
    store.delete(joined["id"], now=noon)
    assert store.all(noon) == []


def test_a_lock_split_while_on_keeps_its_free_time_used(store):
    noon = at("2026-12-15T15:00")
    lock = store.schedule("Macro", "14:00", "20:00", [], now=noon)
    store.update(lock["id"], now=at("2026-12-15T10:00"), allowance=30)
    store.spend(lock["id"], 10, now=noon)
    part = store.split(lock["id"], "mac", now=noon)
    twin = store.get(part["twin"])
    assert store.locked_until(twin, noon) and store.allowance_left(twin, noon) == 20


def test_api_split_and_join(client):
    start = (datetime.now(ROME) + timedelta(hours=2)).strftime("%H:00")
    end = (datetime.now(ROME) + timedelta(hours=3)).strftime("%H:00")
    lock = client.post("/v1/locks", json={"title": "Macro", "start": start, "end": end, "days": []},
                       headers=AUTH).json()
    got = client.post(f"/v1/locks/{lock['id']}/split", json={"device": "phone"}, headers=AUTH).json()
    assert got["lock"]["device"] == "phone" and got["twin"]["device"] == "mac"
    assert client.patch(f"/v1/locks/{got['twin']['id']}", json={"strict": True, "allowance": 30},
                        headers=AUTH).json()["strict"]
    assert client.post(f"/v1/locks/{lock['id']}/split", json={"device": "tv"}, headers=AUTH).status_code == 400
    joined = client.request("DELETE", f"/v1/locks/{lock['id']}/split", headers=AUTH).json()
    assert joined["device"] is None and len(client.get("/v1/locks", headers=AUTH).json()["locks"]) == 1
