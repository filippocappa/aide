from datetime import datetime, timedelta, timezone
from zoneinfo import ZoneInfo

import pytest

from aide.agents import READS, WRITES
from aide.db import Database, utcnow
from aide.standing import Ledger, Standing, review, slot_for
from aide.tools import Tool, ToolRegistry

ROME = ZoneInfo("Europe/Rome")
NOON = datetime(2026, 12, 22, 11, 0, tzinfo=timezone.utc)  # 12:00 in Rome
SCHEMA = {"type": "object", "properties": {}, "required": [], "additionalProperties": False}


@pytest.fixture
def db():
    d = Database(":memory:")
    yield d
    d.close()


def tool(name, calls, confirm=False):
    async def handler(**args):
        calls.append(name)
        return f"{name} ran"
    return Tool(name, name, SCHEMA, handler, confirm=confirm)


class Engine:
    """Stands in for the plan: runs the scripted tool calls through Aide's `call`, then answers."""

    def __init__(self, script, available=True):
        self.script, self.available, self.results, self.seen = script, available, [], None

    def plan_for_background(self):
        return self.available

    async def run(self, system, prompt, tools, call, **kw):
        self.seen = {"prompt": prompt, "tools": [t.name for t in tools]}
        for name, args in self.script:
            self.results.append((name, *await call(name, args)))
        return "done"


def standing(db, engine, calls, quiet=False, posts=None, pushes=None):
    tools = ToolRegistry([tool("list_events", calls), tool("create_event", calls), tool("draft_reply", calls),
                          tool("fetch_page", calls), tool("a_new_tool", calls), tool("get_current_time", calls),
                          tool("send_mail", calls, confirm=True)])

    async def is_quiet(now):
        return quiet

    async def post(note, text):
        posts.append((note, text))

    async def notify(text):
        pushes.append(text)
        return True

    return Standing(db.conn, ROME, engine, tools, pending=lambda: db.pending_actions("main", timedelta(minutes=30)),
                    quiet=is_quiet, post=post if posts is not None else None,
                    notify=notify if pushes is not None else None)


# -- the ledger -----------------------------------------------------------------------------------------------------


def test_the_same_thing_is_not_told_twice_until_its_time_comes(db):
    ledger = Ledger(db.conn, ROME)
    assert "Noted" in ledger.note("mail:1", "Rossi moved the exam", "tell", would="The exam moved", now=NOON)
    again = ledger.note("mail:1", "Rossi moved the exam", "tell", would="The exam moved", now=NOON + timedelta(hours=4))
    assert again.startswith("Already tell")
    assert ledger.get("mail:1")["times"] == 2
    # prepared counts as reaching the user too
    assert ledger.note("mail:1", "x", "prepared", now=NOON + timedelta(hours=5)).startswith("Already")
    # with an `until` that has come, it may be raised again
    ledger.note("errand:3", "Parcel late", "tell", would="Late", until=NOON + timedelta(days=1),
                now=NOON - timedelta(days=1))
    assert "Noted" in ledger.note("errand:3", "Parcel still late", "tell", would="Still late",
                                  now=NOON + timedelta(days=1, hours=1))
    # nothing and watch are only notes: they can always be written again
    assert "Noted" in ledger.note("mail:2", "A newsletter", "nothing", now=NOON)
    assert "Noted" in ledger.note("mail:2", "A newsletter", "nothing", now=NOON + timedelta(hours=1))


def test_a_note_needs_a_known_decision_and_a_watch_its_time(db):
    ledger = Ledger(db.conn, ROME)
    with pytest.raises(ValueError):
        ledger.note("mail:1", "x", "post")
    with pytest.raises(ValueError):
        ledger.note("mail:1", "x", "tell")  # a tell needs its message
    with pytest.raises(ValueError):
        ledger.note("promise:call mum", "Said they'd call", "watch")
    with pytest.raises(ValueError):
        ledger.note("", "x", "nothing")


def test_the_ledger_shows_what_has_come_due_first(db):
    ledger = Ledger(db.conn, ROME)
    ledger.note("mail:1", "A newsletter", "nothing", now=NOON - timedelta(hours=1))
    ledger.note("promise:send the report", "Said they'd send it today", "watch",
                until=NOON - timedelta(minutes=5), now=NOON - timedelta(days=1))
    ledger.note("mail:old", "Old", "nothing", now=NOON - timedelta(days=9))
    text = ledger.text(NOON)
    lines = text.splitlines()
    assert lines[0].startswith("- promise:send the report (watch DUE NOW")
    assert "mail:1" in lines[1]
    assert "mail:old" not in text


# -- when it runs ---------------------------------------------------------------------------------------------------


def test_slots_run_from_their_time_until_the_next():
    rome = lambda h, m=0: datetime(2026, 12, 22, h, m, tzinfo=ROME)  # noqa: E731
    assert slot_for(rome(8, 59), ROME) is None
    assert slot_for(rome(9), ROME) == "2026-12-22 09:00"
    assert slot_for(rome(12, 59), ROME) == "2026-12-22 09:00"
    assert slot_for(rome(17, 30), ROME) == "2026-12-22 17:00"
    assert slot_for(rome(23, 50), ROME) == "2026-12-22 20:00"


async def test_a_slot_runs_once_and_never_in_quiet_hours(db):
    calls = []
    s = standing(db, Engine([]), calls)
    assert await s.due(NOON) == "2026-12-22 09:00"
    await s.run("2026-12-22 09:00", NOON)
    assert await s.due(NOON) is None
    assert await standing(db, Engine([]), calls, quiet=True).due(NOON + timedelta(hours=2)) is None


async def test_without_the_plan_the_slot_is_skipped(db):
    s = standing(db, Engine([], available=False), [])
    assert await s.run("2026-12-22 09:00", NOON) == "skipped"
    assert await s.due(NOON) is None  # not tried again in the same slot


# -- the turn -------------------------------------------------------------------------------------------------------


def test_it_is_offered_only_tools_known_to_read_the_draft_and_note(db):
    s = standing(db, Engine([]), [])
    names = {t.name for t in s.offered()}
    assert names == {"list_events", "draft_reply", "get_current_time", "note"}


def test_reads_hold_no_write():
    assert not READS & WRITES
    assert "list_events" in READS and "create_event" not in READS


async def test_a_turn_reads_notes_and_drafts_but_changes_and_posts_nothing(db):
    calls = []
    engine = Engine([
        ("list_events", {}),
        ("create_event", {}),
        ("send_mail", {}),
        ("fetch_page", {}),
        ("draft_reply", {}),
        ("note", {"key": "mail:9", "about": "Rossi asks for the slides", "decision": "prepared",
                  "would": "A reply draft with the slides' link"}),
        ("note", {"key": "promise:call the bank", "about": "Said they'd call the bank today", "decision": "watch",
                  "until": "2026-12-22T18:00"}),
        ("note", {"key": "x", "about": "y", "decision": "post"}),
    ])
    s = standing(db, engine, calls)
    messages = db.conn.execute("SELECT COUNT(*) FROM messages").fetchone()[0]
    assert await s.run("2026-12-22 09:00", NOON) == "ran"
    assert calls == ["list_events", "draft_reply"]  # the refused ones never ran
    refused = [name for name, _, err in engine.results if err]
    assert refused == ["create_event", "send_mail", "fetch_page", "note"]
    assert db.conn.execute("SELECT COUNT(*) FROM messages").fetchone()[0] == messages  # nothing posted
    assert db.pending_actions("main", timedelta(minutes=30)) == []  # nothing queued
    watch = s.ledger.get("promise:call the bank")
    assert watch["until"] == "2026-12-22T17:00:00+00:00"  # 18:00 in Rome
    line = db.conn.execute("SELECT kind, detail FROM activity").fetchone()
    assert line["kind"] == "standing" and "Rossi asks for the slides" in line["detail"]
    assert "promise:call the bank" in review(db.conn, ROME, 3650)


async def test_a_turn_that_notes_nothing_leaves_no_activity(db):
    s = standing(db, Engine([("note", {"key": "mail:1", "about": "A newsletter", "decision": "nothing"})]), [])
    assert await s.run("2026-12-22 13:00", NOON) == "nothing"
    assert db.conn.execute("SELECT COUNT(*) FROM activity").fetchone()[0] == 0


async def test_the_snapshot_has_the_chats_without_stamps_and_not_the_routines(db):
    chat = db.new_app_conversation("aide")
    conv_id = chat["id"]
    db.append_turn(conv_id, "app", [
        {"role": "user", "content": "[Tue 22 Dec 2026 10:00, at home] I'll send the report tomorrow"
                                    "\n[Queued, waiting for the user's OK:\n#1 Delete x\n(On the user's screen)]"},
        {"role": "assistant", "content": [{"type": "text", "text": "Fine, I'll keep it in mind."}]}])
    db.append_turn(conv_id, "app", [{"role": "user", "content": "[Errand #4: finished] the report"},
                                    {"role": "assistant", "content": "Found it."}])
    routine_chat = db.new_app_conversation("aide")
    db.conn.execute("INSERT INTO routines (agent, title, prompt, time, days, conversation_id, since) "
                    "VALUES ('aide', 'Morning', 'p', '08:00', '[1]', ?, ?)",
                    (routine_chat["id"], utcnow().isoformat()))
    db.append_turn(routine_chat["id"], "app", [{"role": "user", "content": "[Scheduled routine] check"},
                                               {"role": "assistant", "content": "A routine's note"}])
    Ledger(db.conn, ROME).note("mail:1", "A newsletter", "nothing")
    text = await standing(db, Engine([]), []).snapshot()
    assert "User: I'll send the report tomorrow" in text
    assert "Queued" not in text and "at home" not in text
    assert "Aide: Fine, I'll keep it in mind." in text
    assert "A routine's note" not in text
    assert "Note: [Errand #4: finished]" in text and "User: [Errand" not in text
    assert "## Your ledger" in text and "mail:1" in text


# -- the modes: shadow, on, off ---------------------------------------------------------------------------------------


def tell(key, would, push=False):
    return ("note", {"key": key, "about": key, "decision": "tell", "would": would, **({"push": True} if push else {})})


async def test_in_the_shadow_week_a_tell_is_only_noted(db):
    posts, pushes = [], []
    engine = Engine([tell("mail:1", "The exam moved to Friday.", push=True)])
    s = standing(db, engine, [], posts=posts, pushes=pushes)
    assert s.mode == "shadow"
    assert await s.run("2026-12-22 09:00", NOON) == "ran"
    assert posts == [] and pushes == [] and s.ledger.get("mail:1")["told_at"] is None
    assert "trial" in s.prompt()


async def test_on_a_looks_tells_are_one_message_within_the_days_budget(db):
    posts, pushes = [], []
    s = standing(db, None, [], posts=posts, pushes=pushes)
    s.set_mode("on")
    assert "trial" not in s.prompt() and "2 look(s) a day" in s.prompt()

    s.engine = Engine([tell("mail:1", "The exam moved to Friday.", push=True),
                       tell("errand:4", "The parcel is three days late."),
                       ("note", {"key": "mail:2", "about": "A newsletter", "decision": "nothing"})])
    await s.run("2026-12-22 09:00", NOON)
    assert len(posts) == 1
    note, text = posts[0]
    assert note.startswith("[Your standing look at 09:00")
    assert text == "The exam moved to Friday.\n\nThe parcel is three days late."
    assert pushes == ["The exam moved to Friday. The parcel is three days late."]
    assert s.ledger.get("mail:1")["told_at"] and s.ledger.get("mail:2")["told_at"] is None
    assert s.left_today(NOON) == (1, 0)
    assert "1 of 2 posts, 0 of 1 notifications" in await s.snapshot(NOON)

    # the second post of the day: no notification left, so it only goes to the chat
    s.engine = Engine([tell("event:x", "Your train leaves before the lecture ends.", push=True)])
    await s.run("2026-12-22 13:00", NOON + timedelta(hours=2))
    assert len(posts) == 2 and len(pushes) == 1

    # the budget is spent: a third look can't tell, only watch
    s.engine = Engine([tell("mail:3", "Something else."),
                       ("note", {"key": "mail:3", "about": "x", "decision": "watch", "until": "2026-12-23T09:00"})])
    assert "Nothing can be told today" in await s.snapshot(NOON + timedelta(hours=6))
    await s.run("2026-12-22 17:00", NOON + timedelta(hours=6))
    assert [err for name, _, err in s.engine.results] == [True, False]
    assert len(posts) == 2 and s.ledger.get("mail:3")["decision"] == "watch"
    # what was told isn't told again
    s.engine = Engine([tell("mail:1", "The exam moved to Friday.")])
    await s.run("2026-12-23 09:00", NOON + timedelta(days=1))
    assert len(posts) == 2 and s.engine.results[0][1].startswith("Already tell")
    assert s.left_today(NOON + timedelta(days=1)) == (2, 1)  # a new day
    assert "pushed" in review(db.conn, ROME, 3650)


async def test_off_means_no_looks(db):
    s = standing(db, Engine([]), [])
    s.set_mode("off")
    assert await s.due(NOON) is None
    with pytest.raises(ValueError):
        s.set_mode("loud")


def test_the_settings_endpoint(db):
    from fastapi.testclient import TestClient

    from aide.agent import Agent
    from aide.channels.api import create_app
    from aide.reminders import ReminderStore

    token = "t"
    auth = {"Authorization": f"Bearer {token}"}
    agent = Agent(None, db, ToolRegistry([]), model="m", delegate=False, tz=ROME)
    store = ReminderStore(db.conn)
    off = TestClient(create_app(agent, store, None, ROME, token))
    assert off.get("/v1/standing", headers=auth).status_code == 404
    client = TestClient(create_app(agent, store, None, ROME, token, standing=standing(db, Engine([]), [])))
    got = client.get("/v1/standing", headers=auth).json()
    assert got["mode"] == "shadow" and got["enabled"] is True and got["times"] == ["09:00", "13:00", "17:00", "20:00"]
    assert client.put("/v1/standing", json={"enabled": False}, headers=auth).json()["mode"] == "off"
    assert client.put("/v1/standing", json={"enabled": True}, headers=auth).json()["mode"] == "on"
    assert client.put("/v1/standing", json={"mode": "shadow"}, headers=auth).json()["mode"] == "shadow"
    assert client.put("/v1/standing", json={"mode": "loud"}, headers=auth).status_code == 400
    assert client.put("/v1/standing", json={}, headers=auth).status_code == 400


async def test_a_tell_that_was_never_posted_can_be_told_again(db):
    posts = []
    s = standing(db, Engine([tell("mail:1", "The exam moved.")]), [], posts=posts)
    await s.run("2026-12-22 09:00", NOON)  # the shadow week
    s.set_mode("on")
    s.engine = Engine([])
    await s.run("2026-12-22 13:00", NOON + timedelta(hours=1))
    assert posts == []  # nothing from the trial week is posted after it

    async def down(note, text):
        raise RuntimeError("no chat")

    post, s.post = s.post, down
    s.engine = Engine([tell("mail:1", "The exam moved.")])
    await s.run("2026-12-22 17:00", NOON + timedelta(hours=2))
    assert s.ledger.get("mail:1")["told_at"] is None and "DUE NOW" in s.ledger.text(NOON + timedelta(hours=3))
    s.post = post
    s.engine = Engine([tell("mail:1", "The exam moved.")])
    await s.run("2026-12-22 20:00", NOON + timedelta(hours=3))
    assert len(posts) == 1 and s.ledger.get("mail:1")["told_at"]


async def test_a_tell_raised_again_when_due_is_posted_again(db):
    posts = []
    watch = ("note", {"key": "mail:1", "about": "x", "decision": "tell", "would": "The parcel is late.",
                      "until": "2026-12-23T09:00"})
    s = standing(db, Engine([watch]), [], posts=posts)
    s.set_mode("on")
    await s.run("2026-12-22 09:00", NOON)
    s.engine = Engine([tell("mail:1", "Still not here.")])
    await s.run("2026-12-24 09:00", NOON + timedelta(days=2))
    assert [text for _, text in posts] == ["The parcel is late.", "Still not here."]
