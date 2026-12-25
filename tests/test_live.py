import asyncio
import json
import time
from datetime import datetime, timedelta, timezone

import httpx
import pytest
from fastapi.testclient import TestClient

from aide import live as live_mod
from aide.agent import Agent
from aide.channels.api import create_app
from aide.db import Database
from aide.live import LiveActivities
from aide.push import Push
from aide.reminders import ReminderStore
from aide.tools import ToolRegistry
from aide.transit import AlertStore, AlertWatcher, Boards, Location, Transit, Walks
from test_api import AUTH, ROME, TOKEN, FakeClient, done
from test_push import APNs, key  # noqa: F401: the key fixture
from test_transit import (CROCETTA, DAY, SABOTINO, FakeLive, FakePush, at, live_feed, timetable,  # noqa: F401
                          vehicle)

START = "c3" * 32
ACTIVITY = "d4" * 32


@pytest.fixture
def env(key):  # noqa: F811
    db = Database(":memory:")
    apns = APNs()
    push = Push(db.conn, key[0], "KEY123", "TEAM456", "com.filippocappa.aide", httpx.MockTransport(apns.handle))
    yield db, push, LiveActivities(db.conn, push), apns
    db.close()


def aps(apns: APNs) -> list[dict]:
    return [p["aps"] for p in apns.payloads()]


async def settle() -> None:
    while live_mod._running:
        await asyncio.gather(*list(live_mod._running))


# -- tokens and the sender ----------------------------------------------------------------


def test_tokens(env):
    db, _, live, _ = env
    live.set_start_token("tram", START, "sandbox")
    live.set_start_token("tram", "e5" * 32, "production")  # replaces
    assert (live.start_token("tram")["token"], live.start_token("tram")["environment"]) == ("e5" * 32, "production")
    live.register("agent:main", ACTIVITY, "sandbox")
    assert live.token("agent:main")["token"] == ACTIVITY
    live.remove("agent:main")
    live.remove_start_token("tram")
    assert live.token("agent:main") is None and live.start_token("tram") is None
    with pytest.raises(ValueError):
        live.set_start_token("bus", START, "sandbox")
    with pytest.raises(ValueError):
        live.register("agent:main", "zz", "sandbox")
    with pytest.raises(ValueError):
        live.register("agent:main", ACTIVITY, "staging")
    # Activity tokens go after 12 hours, start tokens stay.
    live.set_start_token("agent", START, "sandbox")
    live.register("agent:old", ACTIVITY, "sandbox")
    db.conn.execute("UPDATE live_tokens SET created_at = ?",
                    ((datetime.now(timezone.utc) - timedelta(hours=13)).isoformat(),))
    assert live.token("agent:old") is None and live.start_token("agent")


async def test_headers_timestamps_and_a_token_apns_refuses(env):
    _, _, live, apns = env
    live.register("agent:main", ACTIVITY, "sandbox")
    state = {"status": "working", "detail": "", "text": "", "since": 1}
    assert await live.update("agent:main", state)
    assert await live.update("agent:main", state, alert={"title": "Aide", "body": "Hi"})
    first, second = apns.requests
    assert str(first.url) == f"https://api.sandbox.push.apple.com/3/device/{ACTIVITY}"
    assert (first.headers["apns-topic"], first.headers["apns-push-type"], first.headers["apns-priority"]) == (
        "com.filippocappa.aide.push-type.liveactivity", "liveactivity", "5")
    assert second.headers["apns-priority"] == "10"
    one, two = aps(apns)
    assert one == {"timestamp": one["timestamp"], "event": "update", "content-state": state}
    assert two["timestamp"] > one["timestamp"]  # each newer than the last, even within a second
    apns.replies[ACTIVITY] = (410, "Unregistered")
    assert not await live.update("agent:main", state)
    assert live.token("agent:main") is None
    assert not await live.update("agent:main", state) and len(apns.requests) == 3  # no token: nothing sent


async def test_a_start_token_of_the_other_host_is_sent_there_and_kept_so(env):
    _, _, live, apns = env
    live.set_start_token("agent", START, "production")  # a Release build signed for development (Dec 2026)
    apns.replies[("api.push.apple.com", START)] = (400, "BadDeviceToken")
    assert await live.start("agent", {"key": "agent:main"}, {}, {"title": "t", "body": "b"})
    assert [r.url.host for r in apns.requests] == ["api.push.apple.com", "api.sandbox.push.apple.com"]
    assert live.start_token("agent")["environment"] == "sandbox"


async def test_nothing_is_sent_without_a_key():
    db = Database(":memory:")
    live = LiveActivities(db.conn, Push(db.conn))
    live.set_start_token("tram", START, "sandbox")
    assert not await live.start("tram", {"key": "tram:1"}, {}, {"title": "t", "body": "b"})


# -- tram ---------------------------------------------------------------------------------------


async def test_a_tram_alert_starts_follows_and_ends_its_live_activity(env, timetable):  # noqa: F811
    db, push, live, apns = env
    fake = FakePush()
    location = Location(db.conn, fake)
    alerts = AlertStore(db.conn, ROME, timetable)
    a = alerts.create("1", "4", now=at(7, 50).astimezone(timezone.utc))
    feed = FakeLive(live_feed(("T1", [(2, 120)]), ("T5", None)))
    watcher = AlertWatcher(alerts, Transit(timetable, feed), location, Walks(), fake, live)
    location.save(45.0650, 7.6756, 10, at(7, 57))  # good for the start, from before it for following: no re-pick
    live.set_start_token("tram", START, "sandbox")

    await watcher.tick(at(8, 0, 20))
    assert fake.alerts == []  # the Live Activity instead of the plain push
    [start] = aps(apns)
    key = f"tram:{a['id']}:T1:20261022"
    tram = int(at(8, 7).timestamp())
    walk = start["content-state"]["walk"]
    assert 200 < walk < 400
    assert start == {
        "timestamp": start["timestamp"], "event": "start", "attributes-type": "TramActivityAttributes",
        "attributes": {"key": key, "line": "4", "vehicle": "Tram", "stop": "Porta Nuova", "code": "252",
                       "towards": "Falchera", "alert": a["id"], "event": None},
        "content-state": {"at": tram, "leave": tram - walk - 180, "walk": walk, "live": True, "delay": 120,
                          "next": int(at(8, 15).timestamp()), "gone": False, "stops": 0,
                          "near": "Vittorio Emanuele II Cap", "starts": None, "feed_down": False, "at_stop": False,
                          "riding": False, "to": None, "seen": None, "here": False, "missed": None},
        "stale-date": tram + 120, "input-push-token": 1,
        "alert": {"title": "Tram 4 in 7 min: leave now", "body": start["alert"]["body"], "sound": "default"}}
    assert apns.requests[0].headers["apns-priority"] == "10"
    assert str(apns.requests[0].url).endswith(START)

    await watcher.tick(at(8, 1))  # nothing moved
    feed.data = live_feed(("T1", [(2, 240)]))
    await watcher.tick(at(8, 1, 30))  # moved, but the app hasn't sent the activity's token yet
    assert len(apns.requests) == 1
    live.register(key, ACTIVITY, "sandbox")
    await watcher.tick(at(8, 2))
    update = aps(apns)[1]
    assert update["event"] == "update" and update["content-state"]["at"] == tram + 120
    assert update["content-state"]["delay"] == 240 and update["stale-date"] == tram + 240
    assert apns.requests[1].headers["apns-priority"] == "10"  # a tram's: shown at once, even with the phone asleep

    await watcher.tick(at(8, 9, 40))  # 08:09 was its time, but nobody sees it: it may just be late
    assert len(apns.requests) == 2 and key in watcher.following
    await watcher.tick(at(8, 12, 10))  # long gone, and no fix says the user is on it
    end = aps(apns)[2]
    assert end["event"] == "end" and end["content-state"]["gone"] is True
    assert end["dismissal-date"] == int(at(8, 14, 10).timestamp())
    assert watcher.following == {} and live.token(key) is None


STOP_252 = (45.06254, 7.67561)
FALCHERA = (45.1200, 7.7100)


async def test_near_the_stop_it_follows_the_earlier_tram_then_the_ride_to_where_you_get_off(env, timetable):  # noqa: F811
    db, push, live, apns = env
    fake = FakePush()
    location = Location(db.conn, fake)
    alerts = AlertStore(db.conn, ROME, timetable)
    a = alerts.create("1", "4", "08:15", now=at(7, 40).astimezone(timezone.utc), to_stop="4")
    watcher = AlertWatcher(alerts, Transit(timetable, FakeLive()), location, Walks(), fake, live)
    live.set_start_token("tram", START, "sandbox")
    location.save(45.0716, 7.6756, 10, at(7, 50))  # about 1 km north: a 17 min walk
    await watcher.tick(at(7, 53))
    [start] = aps(apns)
    key = start["attributes"]["key"]
    assert key.endswith(":T2:20261022") and start["content-state"]["at"] == int(at(8, 15).timestamp())
    live.register(key, ACTIVITY, "sandbox")

    location.save(*STOP_252, 15, at(8, 2))  # left early: already at the stop, and the 08:05 is coming
    await watcher.tick(at(8, 2, 30))
    switch = aps(apns)[1]
    assert switch["content-state"]["at"] == int(at(8, 5).timestamp()) and switch["content-state"]["at_stop"] is True
    assert switch["alert"]["title"] == "Tram 4 in 2 min" and "You're at the stop." in switch["alert"]["body"]
    assert watcher.following[key]["trip"] == "T1"

    location.save(*STOP_252, 15, at(8, 5, 20))
    await watcher.tick(at(8, 5, 30))  # it's here, and so is the phone: on it or not, a fix will say
    assert len(apns.requests) == 2 and key in watcher.following

    location.save(FALCHERA[0] - 0.002, FALCHERA[1], 20, at(8, 7))  # along its line, away from the stop: on board
    await watcher.tick(at(8, 7, 10))
    ride = aps(apns)[2]
    assert ride["content-state"] | {} == {
        "at": int(at(8, 30).timestamp()), "leave": None, "walk": None, "live": False, "delay": None, "next": None,
        "gone": False, "stops": 0, "near": "Falchera", "starts": None, "feed_down": False, "at_stop": False,
        "riding": True, "to": "Falchera", "seen": None, "here": False, "missed": None}
    assert ride["alert"]["title"] == "Falchera is next"
    await watcher.tick(at(8, 20))
    assert len(apns.requests) == 3  # nothing new, and the heads-up only once

    await watcher.tick(at(8, 31, 10))  # there
    end = aps(apns)[3]
    assert end["event"] == "end" and end["content-state"]["gone"] is True and end["content-state"]["riding"] is True
    assert end["content-state"]["to"] == "Falchera" and watcher.following == {}


async def test_still_at_the_stop_once_it_has_gone_it_follows_the_next(env, timetable):  # noqa: F811
    db, push, live, apns = env
    fake = FakePush()
    location = Location(db.conn, fake)
    alerts = AlertStore(db.conn, ROME, timetable)
    alerts.create("1", "4", now=at(8, 0).astimezone(timezone.utc))
    watcher = AlertWatcher(alerts, Transit(timetable, FakeLive()), location, Walks(), fake, live)
    live.set_start_token("tram", START, "sandbox")
    location.save(*STOP_252, 15, at(8, 3))
    await watcher.tick(at(8, 3, 30))
    [start] = aps(apns)
    key = start["attributes"]["key"]
    live.register(key, ACTIVITY, "sandbox")
    location.save(*STOP_252, 15, at(8, 6, 30))
    await watcher.tick(at(8, 6, 40))  # the 08:05 is late, as far as anyone can tell
    assert len(apns.requests) == 1
    location.save(*STOP_252, 15, at(8, 8, 10))
    await watcher.tick(at(8, 8, 20))  # nobody saw it, but it's long past its time: it went without them
    switch = aps(apns)[1]
    assert switch["event"] == "update" and switch["content-state"]["at"] == int(at(8, 15).timestamp())
    assert switch["content-state"]["missed"] == int(at(8, 5).timestamp())
    assert switch["alert"]["title"] == "You missed the 08:05 tram 4"
    assert switch["alert"]["body"].startswith("Next: 08:15.") and watcher.following[key]["trip"] == "T2"

    location.save(45.1000, 7.6756, 15, at(8, 18, 20))  # 4 km off, nowhere along its line: not waiting for it
    await watcher.tick(at(8, 18, 30))
    assert aps(apns)[2]["event"] == "end" and watcher.following == {}


async def test_a_phone_standing_at_the_stop_sends_nothing_new_and_has_missed_it(env, timetable):  # noqa: F811
    db, push, live, apns = env
    fake = FakePush()
    location = Location(db.conn, fake)
    alerts = AlertStore(db.conn, ROME, timetable)
    alerts.create("1", "4", now=at(8, 0).astimezone(timezone.utc))
    watcher = AlertWatcher(alerts, Transit(timetable, FakeLive()), location, Walks(), fake, live)
    live.set_start_token("tram", START, "sandbox")
    location.save(*STOP_252, 15, at(8, 3))  # the only fix: the phone doesn't move again
    await watcher.tick(at(8, 3, 30))
    key = aps(apns)[0]["attributes"]["key"]
    live.register(key, ACTIVITY, "sandbox")
    await watcher.tick(at(8, 6, 40))
    await watcher.tick(at(8, 8, 20))  # gone, unseen: could they be on it? nothing says yet
    assert len(apns.requests) == 1 and key in watcher.following
    await watcher.tick(at(8, 10, 10))  # 4 min on, still nothing new from the phone: it's where it was, at the stop
    switch = aps(apns)[1]
    assert switch["event"] == "update" and switch["alert"]["title"] == "You missed the 08:05 tram 4"
    assert switch["content-state"]["at"] == int(at(8, 15).timestamp()) and switch["content-state"]["at_stop"] is True


async def test_the_countdown_follows_the_tram_gtt_sees_and_boarding_is_next_to_it(env, timetable):  # noqa: F811
    db, push, live, apns = env
    fake = FakePush()
    location = Location(db.conn, fake)
    alerts = AlertStore(db.conn, ROME, timetable)
    alerts.create("6", "16", now=at(9, 55).astimezone(timezone.utc), right_away=True)
    feed = FakeLive(seen=vehicle("V1", *SABOTINO, at(9, 58, 50)))
    watcher = AlertWatcher(alerts, Transit(timetable, feed), location, Walks(), fake, live)
    live.set_start_token("tram", START, "sandbox")
    location.save(*CROCETTA, 10, at(9, 59))
    await watcher.tick(at(9, 59, 10))
    [start] = aps(apns)
    key = start["attributes"]["key"]
    state = start["content-state"]
    assert key.endswith(":V1:20261022") and state["at"] == int(at(10, 3).timestamp())  # waiting to leave Sabotino
    assert state["seen"] == int(at(9, 58, 50).timestamp()) and state["starts"] == int(at(10, 0).timestamp())
    live.register(key, ACTIVITY, "sandbox")

    # Held up halfway, past its time: the countdown waits for it instead of sitting at zero.
    feed.seen = vehicle("V1", 45.09, 7.645, at(10, 3))
    location.save(*CROCETTA, 10, at(10, 3))
    await watcher.tick(at(10, 3, 10))
    state = aps(apns)[1]["content-state"]
    assert abs(state["at"] - at(10, 4, 30).timestamp()) <= 1 and state["seen"] == int(at(10, 3).timestamp())
    assert state["stops"] == 0 and state["near"] == "Sabotino" and not state["gone"] and not state["here"]

    feed.seen = vehicle("V1", 45.09, 7.65005, at(10, 4, 40))  # at the stop
    location.save(*CROCETTA, 10, at(10, 4, 40))
    await watcher.tick(at(10, 4, 50))
    state = aps(apns)[2]["content-state"]
    assert state["here"] is True and state["near"] == "Crocetta" and state["stops"] == 0

    feed.seen = vehicle("V1", 45.09, 7.656, at(10, 5, 30))  # gone on, and the phone with it
    location.save(45.09, 7.6562, 15, at(10, 5, 35))
    await watcher.tick(at(10, 5, 40))
    ride = aps(apns)[3]["content-state"]
    assert ride["riding"] is True and ride["seen"] == int(at(10, 5, 30).timestamp())
    assert watcher.following[key]["riding"]


async def test_too_far_to_make_it_it_says_so_and_follows_the_next(env, timetable):  # noqa: F811
    db, push, live, apns = env
    fake = FakePush()
    location = Location(db.conn, fake)
    alerts = AlertStore(db.conn, ROME, timetable)
    alerts.create("6", "16", now=at(9, 55).astimezone(timezone.utc), right_away=True)
    watcher = AlertWatcher(alerts, Transit(timetable, FakeLive()), location, Walks(), fake, live)
    live.set_start_token("tram", START, "sandbox")
    location.save(*CROCETTA, 10, at(9, 58))
    await watcher.tick(at(9, 58, 10))
    [start] = aps(apns)
    key = start["attributes"]["key"]
    live.register(key, ACTIVITY, "sandbox")
    location.save(45.0942, 7.6500, 10, at(10, 0))  # went the other way: minutes from the stop, the 10:03 is 3 away
    await watcher.tick(at(10, 0, 10))
    switch = aps(apns)[1]
    assert switch["alert"]["title"] == "You won’t make the 10:03 tram 16"
    assert "min walk, it's 3 min away. Next: 10:13, leave by 10:" in switch["alert"]["body"]
    assert switch["content-state"]["missed"] == int(at(10, 3).timestamp())
    assert switch["content-state"]["at"] == int(at(10, 13).timestamp()) and watcher.following[key]["trip"] == "V2"


async def test_one_countdown_per_tram_kept_across_a_restart(env, timetable):  # noqa: F811
    db, push, live, apns = env
    fake = FakePush()
    location = Location(db.conn, fake)
    alerts = AlertStore(db.conn, ROME, timetable)
    alerts.create("1", "4", now=at(7, 50).astimezone(timezone.utc))
    alerts.create("1", "4", "08:05", now=at(7, 50).astimezone(timezone.utc), event="Macroeconomics at 09:00")
    transit = Transit(timetable, FakeLive())
    watcher = AlertWatcher(alerts, transit, location, Walks(), fake, live)
    location.save(*STOP_252, 15, at(8, 0))
    live.set_start_token("tram", START, "sandbox")
    await watcher.tick(at(8, 0, 20))
    assert [a["event"] for a in aps(apns)] == ["start"] and alerts.all() == []  # both alerts, one countdown
    [key] = watcher.following

    again = AlertWatcher(alerts, transit, location, Walks(), fake, live)  # a restart
    assert again.following == watcher.following
    # No token from the app yet: a silent push wakes it, at most once a minute.
    asked = fake.location_requests
    await again.tick(at(8, 0, 50))
    await again.tick(at(8, 1, 20))
    assert fake.location_requests == asked + 1
    live.register(key, ACTIVITY, "sandbox")
    live.dismiss(key)  # swiped away
    await again.tick(at(8, 1, 50))
    assert again.following == {} and fake.location_requests == asked + 1
    assert [a["event"] for a in aps(apns)] == ["start"]  # swiped away: nothing more goes


async def test_a_tram_followed_too_long_ends(env, timetable):  # noqa: F811
    db, push, live, apns = env
    fake = FakePush()
    location = Location(db.conn, fake)
    alerts = AlertStore(db.conn, ROME, timetable)
    alerts.create("1", "4", now=at(7, 50).astimezone(timezone.utc))
    watcher = AlertWatcher(alerts, Transit(timetable, FakeLive()), location, Walks(), fake, live)
    location.save(*STOP_252, 15, at(8, 0))
    live.set_start_token("tram", START, "sandbox")
    await watcher.tick(at(8, 0, 20))
    [key] = watcher.following
    live.register(key, ACTIVITY, "sandbox")
    await watcher.tick(at(10, 1))
    assert watcher.following == {}
    end = aps(apns)[-1]
    assert end["event"] == "end" and end["content-state"]["gone"] is True


async def test_a_one_off_asked_again_is_kept_once_and_right_away_starts_now(env, timetable):  # noqa: F811
    db, _, _, _ = env
    fake = FakePush()
    location = Location(db.conn, fake)
    alerts = AlertStore(db.conn, ROME, timetable)
    a = alerts.create("1", "4", now=at(7, 40).astimezone(timezone.utc))
    b = alerts.create("1", "4", now=at(7, 45).astimezone(timezone.utc), right_away=True)
    assert b["id"] == a["id"] and b["right_away"] and len(alerts.all()) == 1
    assert datetime.fromisoformat(b["starts_at"]) == at(7, 45)
    assert alerts.create("1", "4", "08:10", now=at(7, 45).astimezone(timezone.utc))["id"] != a["id"]
    location.save(*STOP_252, 15, at(7, 50))
    watcher = AlertWatcher(alerts, Transit(timetable, FakeLive()), location, Walks(), fake)
    await watcher.tick(at(7, 50, 10))  # 15 min before the tram, but it was asked for now
    [(_, title, body)] = fake.alerts
    assert title == "Tram 4 in 8 min" and "You're at the stop." in body


async def test_without_a_start_token_the_plain_push_goes(env, timetable):  # noqa: F811
    db, _, live, apns = env
    fake = FakePush()
    location = Location(db.conn, fake)
    alerts = AlertStore(db.conn, ROME, timetable)
    alerts.create("1", "4", "08:10", [4], minutes=10)
    watcher = AlertWatcher(alerts, Transit(timetable, FakeLive()), location, Walks(), fake, live)
    await watcher.tick(at(7, 56))
    assert [t for _, t, _ in fake.alerts] == ["Tram 4 in 9 min"] and apns.requests == []


# -- agents ---------------------------------------------------------------------------------------


@pytest.fixture
def quick(monkeypatch):
    monkeypatch.setattr(live_mod, "SETTLE", 0)
    monkeypatch.setattr(live_mod, "THROTTLE", 0)
    monkeypatch.setattr(live_mod, "DONE_FOR", 0)


async def test_an_agent_turn_asks_writes_and_finishes(env, quick):
    _, push, live, apns = env
    push.register("e5" * 32, "sandbox")
    live.register("agent:c1", ACTIVITY, "sandbox")
    turn = live.turn("c1", "aide")
    turn.team({"from": "aide", "to": "coach", "text": "How did I sleep?"})
    await settle()
    turn.team({"from": "coach", "to": "aide", "text": "Well."})  # an answer isn't an ask
    turn.text("He", True)
    turn.text("llo")
    await settle()
    turn.finished("You slept well.\n\nMore below.")
    await settle()
    asking, writing, popped, message, end = apns.payloads()
    assert asking["aps"]["content-state"] == {"status": "asking", "detail": "Looking at your health", "text": "",
                                              "since": turn.since}
    assert writing["aps"]["content-state"]["status"] == "writing"
    # Over: the island pops open with the reply (an update with an alert), the push that goes with it is quiet...
    done = {"status": "done", "detail": "", "text": "You slept well.", "since": turn.since}
    assert popped["aps"]["event"] == "update" and popped["aps"]["content-state"] == done
    assert popped["aps"]["alert"] == {"title": "Aide", "body": "You slept well."}
    assert message["aps"]["alert"] == {"title": "Aide", "body": "You slept well."}
    assert message["aps"]["interruption-level"] == "passive" and "sound" not in message["aps"]
    assert message["aide"] == {"kind": "message", "conversation_id": "c1"}
    # ...and after a while, untapped, it ends.
    assert end["aps"]["event"] == "end" and end["aps"]["content-state"] == done and "alert" not in end["aps"]
    assert end["aps"]["dismissal-date"] <= int(time.time())
    assert live.token("agent:c1") is None


async def test_a_finished_reply_stays_until_the_app_opens(env, quick, monkeypatch):
    db, _, live, apns = env
    monkeypatch.setattr(live_mod, "DONE_FOR", 0.3)
    live.register("agent:c1", ACTIVITY, "sandbox")
    live.turn("c1", "coach").finished("Done.")
    await asyncio.sleep(0.1)
    assert [a["event"] for a in aps(apns)] == ["update"]
    live.remove("agent:c1")  # the app opened and ended it itself
    await settle()
    assert [a["event"] for a in aps(apns)] == ["update"]
    assert db.conn.execute("SELECT COUNT(*) FROM live_done").fetchone()[0] == 0
    # A restart in the meantime ends it as it was, not "Interrupted".
    done = {"status": "done", "detail": "", "text": "All set.", "since": 1}
    live.register("agent:c2", ACTIVITY, "sandbox")
    db.conn.execute("INSERT INTO live_done (key, state) VALUES (?, ?)", ("agent:c2", json.dumps(done)))
    assert await live.sweep() == 1
    assert aps(apns)[-1]["event"] == "end" and aps(apns)[-1]["content-state"] == done
    task = asyncio.create_task(live.turn("c2", "coach")._finish("All set.", "coach"))
    await settle()
    task.cancel()
    db.conn.execute("INSERT OR REPLACE INTO live_done (key, state) SELECT key, state FROM live_done")
    live.register("agent:c2", ACTIVITY, "sandbox")


async def test_updates_are_throttled_to_the_latest(env, quick, monkeypatch):
    _, _, live, apns = env
    monkeypatch.setattr(live_mod, "THROTTLE", 0.2)
    live.register("agent:c1", ACTIVITY, "sandbox")
    turn = live.turn("c1", "aide")
    turn.team({"from": "aide", "to": "coach", "text": "?"})
    await asyncio.sleep(0)  # the first goes out at once
    turn.team({"from": "aide", "to": "professor", "text": "?"})
    turn.team({"from": "aide", "to": "finance", "text": "?"})
    await settle()
    assert [p["content-state"]["detail"] for p in aps(apns)] == ["Looking at your health", "Looking at your money"]


async def test_the_app_ended_it_so_nothing_more_goes(env, quick):
    _, _, live, apns = env
    turn = live.turn("c1", "aide")
    turn.finished("Done.")
    turn.failed()
    await settle()
    assert apns.requests == []


async def test_a_reply_after_the_app_hung_up_comes_as_a_push(env, quick):
    _, push, live, apns = env
    push.register("e5" * 32, "sandbox")
    turn = live.turn("c1", "professor")
    turn.finished("Still connected: the stream had it.")
    await settle()
    assert apns.requests == []
    turn = live.turn("c1", "professor")
    turn.listening = False  # hung up, and no activity left to update
    turn.finished("Here's the plan.\n\nMon: …")
    await settle()
    [p] = apns.payloads()
    assert p["aps"]["alert"] == {"title": "Aide", "body": "Here's the plan."}
    assert p["aide"] == {"kind": "message", "conversation_id": "c1"}
    # With the activity still there, it pops open with the reply and the push is quiet.
    live.register("agent:c1", ACTIVITY, "sandbox")
    turn = live.turn("c1", "professor")
    turn.listening = False
    turn.finished("Done.")
    await settle()
    assert [r.url.path for r in apns.requests[1:]] == [f"/3/device/{ACTIVITY}", f"/3/device/{'e5' * 32}",
                                                       f"/3/device/{ACTIVITY}"]
    assert apns.payloads()[1]["aps"]["alert"] == {"title": "Aide", "body": "Done."}
    assert apns.payloads()[2]["aps"]["interruption-level"] == "passive"


async def test_a_turn_that_started_an_errand_hands_over_quietly(env, quick):
    _, push, live, apns = env
    push.register("e5" * 32, "sandbox")
    live.handed_over("c1")  # no agent start token: the errand gets no activity, so the reply is pushed
    live.register("agent:c1", ACTIVITY, "sandbox")
    live.turn("c1", "aide").finished("On it.")
    await settle()
    assert [r.url.path for r in apns.requests] == [f"/3/device/{ACTIVITY}", f"/3/device/{'e5' * 32}",
                                                   f"/3/device/{ACTIVITY}"]
    live.set_start_token("agent", START, "sandbox")
    live.handed_over("c1")
    live.register("agent:c1", ACTIVITY, "sandbox")
    live.turn("c1", "aide").finished("On it: I'm opening Glovo.")
    await settle()
    assert [a["event"] for a in aps(apns)[3:]] == ["end"]  # the errand's activity is what comes next, no pop
    assert "alert" not in aps(apns)[-1]
    live.register("agent:c1", ACTIVITY, "sandbox")
    live.turn("c1", "aide").finished("Anything else?")  # once
    await settle()
    assert len(apns.requests) == 7  # once more: pop, quiet push, end


async def test_a_failed_turn_ends_without_an_alert(env, quick):
    _, _, live, apns = env
    live.register("agent:team", ACTIVITY, "sandbox")
    live.turn("team").failed()
    await settle()
    [end] = aps(apns)
    assert end["event"] == "end" and end["content-state"]["status"] == "failed" and "alert" not in end


def test_chat_and_team_chat_push_to_the_registered_key(env, quick):
    db, push, live, apns = env
    agent = Agent(FakeClient([done("Here's your day."), done("All good from me.")]), db, ToolRegistry([]),
                  model="m", delegate=False, tz=ROME)
    app = create_app(agent, ReminderStore(db.conn), None, ROME, TOKEN, push=push, live=live)
    with TestClient(app) as c:
        assert c.post("/v1/live/activities", json={"key": "agent:main", "token": ACTIVITY,
                                                    "environment": "sandbox"}, headers=AUTH).json() == {"ok": True}
        assert c.post("/v1/chat", json={"text": "my day?"}, headers=AUTH).status_code == 200
        wait_for(apns, 2)
        assert [p["event"] for p in aps(apns)] == ["update", "end"]  # popped open with the reply, then gone
        assert aps(apns)[0]["content-state"]["text"] == "Here's your day."
        c.post("/v1/live/activities", json={"key": "agent:team", "token": ACTIVITY, "environment": "sandbox"},
               headers=AUTH)
        assert c.post("/v1/team", json={"text": "@coach status?"}, headers=AUTH).status_code == 200
        wait_for(apns, 4)
        assert aps(apns)[2]["content-state"]["text"] == "All good from me."
        # With the app open, it deletes the key first: nothing goes.
        c.post("/v1/live/activities", json={"key": "agent:main", "token": ACTIVITY, "environment": "sandbox"},
               headers=AUTH)
        assert c.delete("/v1/live/activities/agent:main", headers=AUTH).json() == {"ok": True}
        assert live.token("agent:main") is None


def wait_for(apns: APNs, count: int) -> None:
    deadline = time.monotonic() + 3
    while len(apns.requests) < count and time.monotonic() < deadline:
        time.sleep(0.02)
    assert len(apns.requests) == count


def test_token_endpoints(env):
    db, push, live, _ = env
    agent = Agent(FakeClient([]), db, ToolRegistry([]), model="m", delegate=False, tz=ROME)
    c = TestClient(create_app(agent, ReminderStore(db.conn), None, ROME, TOKEN, push=push, live=live))
    body = {"kind": "tram", "token": START.upper(), "environment": "production"}
    assert c.post("/v1/live/tokens", json=body, headers=AUTH).json() == {"ok": True}
    assert live.start_token("tram")["token"] == START
    assert c.post("/v1/live/tokens", json={**body, "kind": "bus"}, headers=AUTH).status_code == 400
    assert c.delete("/v1/live/tokens/tram", headers=AUTH).json() == {"ok": True}
    assert c.delete("/v1/live/tokens/bus", headers=AUTH).status_code == 404
    assert live.start_token("tram") is None
    assert c.post("/v1/live/activities", json={"key": "", "token": ACTIVITY, "environment": "sandbox"},
                  headers=AUTH).status_code == 400


async def test_a_restart_ends_the_activities_of_cut_off_jobs(env):
    _, _, live, apns = env
    live.set_start_token("agent", START, "sandbox")
    for key in ("agent:c1", "errand:4", "notes:p_1", "tram:1:t:20261030", "event:abc:1"):
        live.register(key, ACTIVITY, "sandbox")
    assert await live.sweep() == 3
    ends = aps(apns)
    assert [a["event"] for a in ends] == ["end"] * 3
    assert ends[0]["content-state"]["status"] == "failed" and ends[0]["dismissal-date"] <= int(time.time())
    # trams and events are followed again from their own tables
    assert live.token("tram:1:t:20261030") and live.token("event:abc:1") and live.start_token("agent")
    assert await live.sweep() == 0


async def test_an_errand_that_needs_you_says_it_on_its_activity(env, monkeypatch):
    _, _, live, apns = env
    monkeypatch.setattr(live_mod, "THROTTLE", 0)
    run = live.errand(4, "c1", "Pizza")
    assert await run.needs_you("Log in to Glovo") is False  # never started: the errand pushes instead
    live.set_start_token("agent", START, "sandbox")
    run = live.errand(4, "c1", "Pizza")
    run.start("Opening Glovo")
    assert await run.needs_you("Log in to Glovo") is False  # no update token yet
    live.register("errand:4", ACTIVITY, "sandbox")
    assert await run.needs_you("Log in to Glovo") is True
    update = aps(apns)[-1]
    assert update["content-state"]["status"] == "needs_you" and update["content-state"]["errand"] == 4
    assert update["alert"] == {"title": "Aide · Pizza", "body": "Log in to Glovo", "sound": "default"}
    assert update["stale-date"] > int(time.time()) + 29 * 60
    run.put_away()  # the user didn't come: it goes, still saying what it needs
    await settle()
    end = aps(apns)[-1]
    assert end["event"] == "end" and end["content-state"]["status"] == "needs_you"
    assert end["dismissal-date"] <= int(time.time())


async def test_an_errands_activity_shows_its_site_and_last_steps(env, monkeypatch):
    _, _, live, apns = env
    monkeypatch.setattr(live_mod, "THROTTLE", 0)
    live.set_start_token("agent", START, "sandbox")
    run = live.errand(5, "c1", "Coros HR band", site="amazon.it")
    run.start("Working")
    live.register("errand:5", ACTIVITY, "sandbox")
    for step in ("Searching for the Coros band", "Checking the variants", "Reading the reviews",
                 "Reading the reviews"):
        run.step(step)
        await settle()
    state = aps(apns)[-1]["content-state"]
    assert state["site"] == "amazon.it" and state["detail"] == "Reading the reviews"
    assert state["steps"] == ["Searching for the Coros band", "Checking the variants"]  # "Working" isn't a step


# -- widgets -------------------------------------------------------------------------------------


def test_completing_a_reminder_from_the_widget(env):
    db, *_ = env
    store = ReminderStore(db.conn)
    synced = []
    store.on_change.append(lambda: synced.append(1))
    rem = store.create("Bins")
    synced.clear()
    agent = Agent(FakeClient([]), db, ToolRegistry([]), model="m", delegate=False, tz=ROME)
    c = TestClient(create_app(agent, store, None, ROME, TOKEN))
    r = c.post(f"/v1/reminders/{rem.id}/complete", json={"completed": True}, headers=AUTH).json()
    assert r["id"] == rem.id and r["completed"] is True
    assert store.get(rem.id).completed and store.get(rem.id).modified_at >= rem.modified_at and synced == [1]
    assert c.post(f"/v1/reminders/{rem.id}/complete", json={"completed": False}, headers=AUTH).json()["completed"] is False
    assert c.post("/v1/reminders/nope/complete", json={}, headers=AUTH).status_code == 404


def test_nearby_boards(env, timetable, monkeypatch):  # noqa: F811
    db, *_ = env
    location = Location(db.conn, FakePush())
    boards = Boards(Transit(timetable, FakeLive()), location, Walks())
    agent = Agent(FakeClient([]), db, ToolRegistry([]), model="m", delegate=False, tz=ROME)
    c = TestClient(create_app(agent, ReminderStore(db.conn), None, ROME, TOKEN, location=location, boards=boards))
    monkeypatch.setattr("aide.transit.utcnow", lambda: at(8, 0).astimezone(timezone.utc))
    assert c.get("/v1/transit/nearby", headers=AUTH).json() == {"boards": [], "fix_at": None}
    location.save(45.0625, 7.6758, 10, at(7, 59))  # beside 252, 150 m from 253 across the road
    got = c.get("/v1/transit/nearby", headers=AUTH).json()
    assert got["fix_at"] == "2026-10-22T07:59:00+02:00"
    assert [b["stop"]["code"] for b in got["boards"]] == ["252", "253"]
    assert got["boards"][0]["walk"] is not None
    monkeypatch.setattr("aide.transit.utcnow", lambda: at(10, 30).astimezone(timezone.utc))
    assert c.get("/v1/transit/nearby", headers=AUTH).json() == {"boards": [], "fix_at": "2026-10-22T07:59:00+02:00"}
    off = TestClient(create_app(agent, ReminderStore(db.conn), None, ROME, TOKEN))
    assert off.get("/v1/transit/nearby", headers=AUTH).status_code == 404


# -- notes jobs ------------------------------------------------------------------------------------


async def test_a_notes_run_shows_progress_and_ends_at_once(env, monkeypatch):
    _, _, live, apns = env
    monkeypatch.setattr(live_mod, "THROTTLE", 0)
    run = live.notes("notes:p_1", "c_9", "Macroeconomics", total=3)
    run.start("Writing 3 topics")
    await settle()
    assert apns.requests == []  # no start token: nothing
    live.set_start_token("agent", START, "sandbox")
    run = live.notes("notes:p_1", "c_9", "Macroeconomics", total=3)
    run.start("Writing 3 topics")
    await settle()
    [start] = aps(apns)
    assert start["attributes"]["key"] == "notes:p_1" and start["attributes"]["agent"] == "aide"
    assert start["attributes"]["conversation"] == "c_9" and start["attributes"]["title"] == "Macroeconomics"
    assert start["alert"] == {"title": "Aide · Macroeconomics", "body": "Writing 3 topics"}
    assert (start["content-state"]["done"], start["content-state"]["total"]) == (0, 3)
    live.register("notes:p_1", ACTIVITY, "sandbox")
    run.step("Writing The IS-LM model")
    await settle()
    run.progress()
    await settle()
    update = aps(apns)[-1]
    assert update["event"] == "update" and update["content-state"]["detail"] == "Writing The IS-LM model"
    assert update["content-state"]["done"] == 1
    run.finished("Wrote The IS-LM model.")
    await settle()
    end = aps(apns)[-1]
    assert end["event"] == "end" and end["content-state"]["status"] == "done"
    assert end["content-state"]["text"] == "Wrote The IS-LM model." and end["dismissal-date"] <= int(time.time())


async def test_an_end_before_the_token_goes_when_it_comes(env):
    _, _, live, apns = env
    live.set_start_token("agent", START, "sandbox")
    run = live.notes("notes:l_1", "c_9", "Macroeconomics")
    run.start("Writing the notes")
    run.finished("Notes ready")
    await settle()
    assert [a["event"] for a in aps(apns)] == ["start"]  # no update token yet
    assert aps(apns)[0]["content-state"]["total"] is None
    live.register("notes:l_1", ACTIVITY, "sandbox")
    await live.registered("notes:l_1")
    assert [a["event"] for a in aps(apns)] == ["start", "end"]
    assert live.token("notes:l_1") is None
    await live.registered("notes:l_1")  # once
    assert len(apns.requests) == 2


def test_live_settings(env):
    db, push, live, _ = env
    agent = Agent(FakeClient([]), db, ToolRegistry([]), model="m", delegate=False, tz=ROME)
    c = TestClient(create_app(agent, ReminderStore(db.conn), None, ROME, TOKEN, push=push, live=live))
    assert c.get("/v1/live/settings", headers=AUTH).json() == {"events": True, "locks": True, "bedtime": True,
                                                                "focus": True}
    assert c.patch("/v1/live/settings", json={"events": False}, headers=AUTH).json() == \
        {"events": False, "locks": True, "bedtime": True, "focus": True}
    assert c.patch("/v1/live/settings", json={}, headers=AUTH).json() == {"events": False, "locks": True,
                                                                          "bedtime": True, "focus": True}
    assert c.patch("/v1/live/settings", json={"locks": False}, headers=AUTH).json()["locks"] is False
    assert c.patch("/v1/live/settings", json={"bedtime": False}, headers=AUTH).json()["bedtime"] is False
    assert c.patch("/v1/live/settings", json={"focus": False}, headers=AUTH).json()["focus"] is False
    assert live.settings() == {"events": False, "locks": False, "bedtime": False, "focus": False}


# -- the next event ----------------------------------------------------------------------------------


class Cal:
    def __init__(self, *events):
        self.list = list(events)

    def events(self, start, end):
        return [e for e in self.list if start <= e.start <= end]


def event(start, place="Aula 5", uid="lec", title="Macroeconomics", notes="", calendar="Work"):
    from aide.icloud import CalEvent
    return CalEvent(uid, calendar, title, start, start + timedelta(hours=2), place, notes)


async def test_the_next_event_counts_down(env):
    from aide.upcoming import EventWatcher
    db, _, live, apns = env
    nine = datetime(2026, 10, 27, 9, 0, tzinfo=ROME)
    gym = event(nine + timedelta(hours=3), place="", uid="gym", title="Gym", calendar="Health")
    # Not on Work: no countdown of its own, but it's what comes next.
    lunch = event(nine + timedelta(minutes=5), uid="lunch", title="Lunch with Ale", calendar="Friends")
    cal = Cal(event(nine, notes="Bring the problem set\nRoom changed"), gym, lunch)
    watcher = EventWatcher(db.conn, ROME, cal, live)
    live.set_start_token("event", START, "sandbox")
    await watcher.tick(utc(nine - timedelta(minutes=30)))
    assert apns.requests == []  # not yet
    watcher._events = None
    await watcher.tick(utc(nine - timedelta(minutes=10)))
    [start] = aps(apns)
    assert start["attributes-type"] == "EventActivityAttributes" and start["input-push-token"] == 1
    assert start["attributes"]["title"] == "Macroeconomics" and start["attributes"]["key"].startswith("event:")
    since = int((nine - timedelta(minutes=10)).timestamp())
    assert start["content-state"] == {"start": int(nine.timestamp()), "end": int((nine + timedelta(hours=2)).timestamp()),
                                      "place": "Aula 5", "started": False, "since": since,
                                      "notes": "Bring the problem set",
                                      "then": {"title": "Lunch with Ale", "start": int((nine + timedelta(minutes=5)).timestamp())}}
    assert start["alert"] == {"title": "Macroeconomics in 10 min", "body": "Aula 5"}
    key = start["attributes"]["key"]
    live.register(key, ACTIVITY, "sandbox")
    await watcher.tick(utc(nine - timedelta(minutes=9)))
    assert len(apns.requests) == 1  # nothing changed, nothing sent, no second start
    cal.list = [event(nine, place="Aula 7"), gym, lunch]
    watcher._events = None
    await watcher.tick(utc(nine - timedelta(minutes=5)))
    assert aps(apns)[-1]["event"] == "update" and aps(apns)[-1]["content-state"]["place"] == "Aula 7"
    assert aps(apns)[-1]["content-state"]["since"] == since
    assert [a["attributes"]["title"] for a in aps(apns) if a["event"] == "start"] == ["Macroeconomics"]  # not lunch
    watcher._events = None
    await watcher.tick(utc(nine + timedelta(minutes=1)))
    end = aps(apns)[-1]
    assert end["event"] == "end" and end["content-state"]["started"] is True
    assert end["dismissal-date"] == int((nine + timedelta(minutes=10)).timestamp())
    watcher._events = None
    await watcher.tick(utc(nine + timedelta(minutes=2)))
    assert len(apns.requests) == 3  # over


async def test_no_event_countdown_with_a_tram_or_turned_off(env):
    from aide.upcoming import EventWatcher
    db, _, live, apns = env
    nine = datetime(2026, 10, 27, 9, 0, tzinfo=ROME)
    cal = Cal(event(nine), event(nine + timedelta(minutes=5), uid="gym", title="Gym"))
    db.conn.execute("CREATE TABLE IF NOT EXISTS leave_plans (event TEXT, starts TEXT, state TEXT, alert INTEGER, "
                    "at TEXT)")
    db.conn.execute("INSERT INTO leave_plans VALUES ('lec', ?, 'alert', 1, '')", (utc(nine).isoformat(),))
    live.set_start_token("event", START, "sandbox")
    live.update_settings(events=False)
    watcher = EventWatcher(db.conn, ROME, cal, live)
    await watcher.tick(utc(nine - timedelta(minutes=4)))
    assert apns.requests == []
    live.update_settings(events=True)
    await watcher.tick(utc(nine - timedelta(minutes=3)))
    assert [a["attributes"]["title"] for a in aps(apns)] == ["Gym"]  # the lecture has its tram
    # A tram alert set for the gym too: its countdown ends at once.
    live.register(aps(apns)[0]["attributes"]["key"], ACTIVITY, "sandbox")
    db.conn.execute("INSERT INTO leave_plans VALUES ('gym', ?, 'alert', 2, '')",
                    (utc(nine + timedelta(minutes=5)).isoformat(),))
    await watcher.tick(utc(nine - timedelta(minutes=2)))
    assert aps(apns)[-1]["event"] == "end"
    await watcher.tick(utc(nine - timedelta(minutes=1)))
    assert len(apns.requests) == 2


def utc(dt: datetime) -> datetime:
    return dt.astimezone(timezone.utc)


# -- Screen Time locks ---------------------------------------------------------------------------


async def test_a_lock_counts_down_to_when_it_opens(env):
    from aide.lockwatch import LockWatcher
    from aide.locks import LockStore
    db, _, live, apns = env
    locks = LockStore(db.conn, ROME)
    watcher = LockWatcher(db.conn, ROME, locks, live)
    live.set_start_token("lock", START, "sandbox")
    eleven = datetime(2026, 10, 27, 23, 0, tzinfo=ROME)  # a Tuesday
    bedtime = locks.schedule("Bedtime", "23:00", "07:00", [], strict=True, now=utc(eleven - timedelta(hours=1)))
    await watcher.tick(utc(eleven - timedelta(minutes=1)))
    assert apns.requests == []  # not yet
    await watcher.tick(utc(eleven + timedelta(seconds=20)))
    [start] = aps(apns)
    seven = int((eleven + timedelta(hours=8)).timestamp())
    assert start["attributes-type"] == "LockActivityAttributes" and start["input-push-token"] == 1
    assert start["attributes"] == {"key": f"lock:{bedtime['id']}:{int(eleven.timestamp())}", "title": "Bedtime"}
    assert start["content-state"] == {"until": seven, "since": int(eleven.timestamp()), "strict": True, "over": False}
    assert start["alert"] == {"title": "Bedtime", "body": "Locked until 07:00, strict"}
    assert start["stale-date"] == seven
    key = start["attributes"]["key"]
    live.register(key, ACTIVITY, "sandbox")
    await watcher.tick(utc(eleven + timedelta(minutes=5)))
    assert len(apns.requests) == 1  # nothing changed, no second start
    locks.update(bedtime["id"], end_time="07:30", now=utc(eleven - timedelta(hours=1)))  # (refused while on)
    await watcher.tick(utc(eleven + timedelta(minutes=6)))
    assert aps(apns)[-1]["event"] == "update" and aps(apns)[-1]["content-state"]["until"] == seven + 1800
    await watcher.tick(utc(eleven + timedelta(hours=8, minutes=31)))
    end = aps(apns)[-1]
    assert end["event"] == "end" and end["content-state"]["over"] is True
    assert end["dismissal-date"] == int((eleven + timedelta(hours=8, minutes=33)).timestamp())  # open, a moment longer
    await watcher.tick(utc(eleven + timedelta(hours=8, minutes=32)))
    assert len(apns.requests) == 3


async def test_lock_now_shows_at_once_and_unlocking_ends_it(env):
    from aide.lockwatch import LockWatcher
    from aide.locks import LockStore
    db, _, live, apns = env
    locks = LockStore(db.conn, ROME)
    watcher = LockWatcher(db.conn, ROME, locks, live)
    locks.on_change.append(watcher.poke)
    live.set_start_token("lock", START, "sandbox")
    task = asyncio.create_task(watcher.run())
    await asyncio.sleep(0)
    lock = locks.lock_for("Focus", minutes=45)
    for _ in range(50):
        await asyncio.sleep(0.01)
        if apns.requests:
            break
    task.cancel()
    [start] = aps(apns)
    assert start["alert"]["body"].startswith("Locked until ") and start["content-state"]["strict"] is False
    live.register(start["attributes"]["key"], ACTIVITY, "sandbox")
    locks.unlock(lock["id"], "Need the maps")
    await watcher.tick(datetime.now(timezone.utc))
    end = aps(apns)[-1]
    assert end["event"] == "end" and end["content-state"]["over"] is True
    assert end["dismissal-date"] <= int(time.time()) + 1  # unlocked early: gone at once


async def test_no_countdown_on_the_phone_for_the_macs_lock(env):
    from aide.lockwatch import LockWatcher
    from aide.locks import LockStore
    db, _, live, apns = env
    locks = LockStore(db.conn, ROME)
    watcher = LockWatcher(db.conn, ROME, locks, live)
    live.set_start_token("lock", START, "sandbox")
    mac = locks.add_list("Exams · Mac", ["site:youtube.com"])
    now = datetime.now(timezone.utc)
    lock = locks.lock_for("Exams · Mac", minutes=60, list_id=mac["id"], now=now)
    await watcher.tick(now)
    [start] = aps(apns)  # not said yet: shown
    live.register(start["attributes"]["key"], ACTIVITY, "sandbox")
    assert locks.update_list(mac["id"], phone=False)["phone"] is False
    await watcher.tick(now + timedelta(minutes=1))
    end = aps(apns)[-1]
    assert end["event"] == "end" and len(apns.requests) == 2  # the phone has nothing picked: gone
    await watcher.tick(now + timedelta(minutes=2))
    assert len(apns.requests) == 2 and locks.on_phone(locks.get(lock["id"])) is False


async def test_no_lock_countdown_when_turned_off_or_nearly_over(env):
    from aide.lockwatch import LockWatcher
    from aide.locks import LockStore
    db, _, live, apns = env
    locks = LockStore(db.conn, ROME)
    watcher = LockWatcher(db.conn, ROME, locks, live)
    live.set_start_token("lock", START, "sandbox")
    eleven = datetime(2026, 10, 27, 23, 0, tzinfo=ROME)
    locks.schedule("Bedtime", "23:00", "07:00", [], now=utc(eleven - timedelta(hours=1)))
    live.update_settings(locks=False)
    await watcher.tick(utc(eleven + timedelta(minutes=1)))
    assert apns.requests == []
    live.update_settings(locks=True)
    await watcher.tick(utc(eleven + timedelta(hours=7, minutes=59)))
    assert apns.requests == []  # a minute left
    await watcher.tick(utc(eleven + timedelta(minutes=2)))
    assert len(apns.requests) == 1


async def test_an_unread_calendar_leaves_the_event_countdown(env):
    from aide.icloud import Events
    from aide.upcoming import EventWatcher
    db, _, live, apns = env
    nine = datetime(2026, 10, 27, 9, 0, tzinfo=ROME)
    cal = Cal(event(nine))
    live.set_start_token("event", START, "sandbox")
    watcher = EventWatcher(db.conn, ROME, cal, live)
    await watcher.tick(utc(nine - timedelta(minutes=10)))
    live.register(aps(apns)[0]["attributes"]["key"], ACTIVITY, "sandbox")
    cal.events = lambda start, end: Events([], unread={"Work"})
    watcher._events = None
    await watcher.tick(utc(nine - timedelta(minutes=5)))
    assert [a["event"] for a in aps(apns)] == ["start"]


async def test_a_break_keeps_the_locks_countdown(env):
    from aide.lockwatch import LockWatcher
    from aide.locks import LockStore
    db, _, live, apns = env
    locks = LockStore(db.conn, ROME)
    watcher = LockWatcher(db.conn, ROME, locks, live)
    live.set_start_token("lock", START, "sandbox")
    nine = datetime(2026, 10, 27, 9, 0, tzinfo=ROME)
    lock = locks.schedule("Study", "09:00", "13:00", [], now=utc(nine - timedelta(hours=1)))
    locks.update(lock["id"], allowance=15, now=utc(nine - timedelta(hours=1)))
    await watcher.tick(utc(nine + timedelta(minutes=1)))
    live.register(aps(apns)[0]["attributes"]["key"], ACTIVITY, "sandbox")
    locks.take_break(lock["id"], 5, now=utc(nine + timedelta(minutes=10)))
    for minutes in (11, 16):  # on the break, then after it
        await watcher.tick(utc(nine + timedelta(minutes=minutes)))
        assert len(apns.requests) == 1
