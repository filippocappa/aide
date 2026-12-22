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


def standing(db, engine, calls, quiet=False):
    tools = ToolRegistry([tool("list_events", calls), tool("create_event", calls), tool("draft_reply", calls),
                          tool("fetch_page", calls), tool("a_new_tool", calls), tool("get_current_time", calls),
                          tool("send_mail", calls, confirm=True)])

    async def is_quiet(now):
        return quiet

    return Standing(db.conn, ROME, engine, tools, pending=lambda: db.pending_actions("main", timedelta(minutes=30)),
                    quiet=is_quiet)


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
    ledger.note("errand:3", "Parcel late", "tell", until=NOON + timedelta(days=1), now=NOON - timedelta(days=1))
    assert "Noted" in ledger.note("errand:3", "Parcel still late", "tell", now=NOON + timedelta(days=1, hours=1))
    # nothing and watch are only notes: they can always be written again
    assert "Noted" in ledger.note("mail:2", "A newsletter", "nothing", now=NOON)
    assert "Noted" in ledger.note("mail:2", "A newsletter", "nothing", now=NOON + timedelta(hours=1))


def test_a_note_needs_a_known_decision_and_a_watch_its_time(db):
    ledger = Ledger(db.conn, ROME)
    with pytest.raises(ValueError):
        ledger.note("mail:1", "x", "post")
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
