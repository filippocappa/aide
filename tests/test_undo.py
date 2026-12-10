import json
from datetime import datetime, timedelta, timezone

import pytest

from aide.agent import Agent
from aide.db import Database
from aide.reminders import ReminderStore
from aide.tools import Tool, ToolRegistry
from aide.undo import UndoStore, by_arg, fixed, targets

from test_agent import FakeClient, text, tool_use


@pytest.fixture
def db():
    d = Database(":memory:")
    d.conn.execute("CREATE TABLE IF NOT EXISTS limits_t (id INTEGER PRIMARY KEY, name TEXT, per_day INTEGER, "
                   "last_seen TEXT)")
    d.conn.execute("INSERT INTO limits_t VALUES (1, 'coffee', 5, 'mon')")
    yield d
    d.close()


def store(db):
    return UndoStore(db.conn, {"set_limit": [by_arg("limits_t", "limit_id", columns=("name", "per_day"))]})


def set_limit(db, n):
    db.conn.execute("UPDATE limits_t SET per_day = ? WHERE id = 1", (n,))


def test_a_change_is_kept_and_put_back(db):
    undos = store(db)
    rows = undos.before("set_limit", {"limit_id": 1})
    set_limit(db, 3)
    card = undos.kept("set_limit", "coach", "c_1", "Coffee limit set to 3 a day.", rows)
    assert card == {"type": "undos", "undos": [{"id": 1, "text": "Coffee limit set to 3 a day (was 5)",
                                                 "state": "can"}]}
    db.conn.execute("UPDATE limits_t SET last_seen = 'tue'")  # the server's own column: not a change
    assert undos.undo(1) == (True, "Undone: Coffee limit set to 3 a day (was 5)")
    assert db.conn.execute("SELECT per_day FROM limits_t").fetchone()[0] == 5
    assert undos.json(1)["state"] == "undone"
    assert undos.undo(1) == (False, "Already undone.")


def test_nothing_changed_means_no_undo(db):
    undos = store(db)
    rows = undos.before("set_limit", {"limit_id": 1})
    assert undos.kept("set_limit", "coach", None, "Nothing to change.", rows) is None
    assert undos.before("other_tool", {}) is None


def test_changed_since_is_left_alone(db):
    undos = store(db)
    rows = undos.before("set_limit", {"limit_id": 1})
    set_limit(db, 3)
    undos.kept("set_limit", "coach", None, "Set to 3.", rows)
    set_limit(db, 4)
    ok, why = undos.undo(1)
    assert not ok and "changed since" in why
    assert db.conn.execute("SELECT per_day FROM limits_t").fetchone()[0] == 4


def test_too_old_to_undo(db):
    undos = store(db)
    rows = undos.before("set_limit", {"limit_id": 1})
    set_limit(db, 3)
    undos.kept("set_limit", "coach", None, "Set to 3.", rows)
    old = (datetime.now(timezone.utc) - timedelta(days=8)).isoformat()
    db.conn.execute("UPDATE undos SET created_at = ?", (old,))
    assert undos.json(1)["state"] == "expired"
    assert undos.undo(1)[0] is False


def test_a_whole_setting_says_no_was(db):
    db.conn.execute("CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
    db.conn.execute("INSERT INTO settings (key, value) VALUES ('food_targets', ?)", (json.dumps({"kcal": 2200}),))
    undos = UndoStore(db.conn, {"food_targets": [fixed("settings", ("value",), key="food_targets")]})
    rows = undos.before("food_targets", {})
    db.conn.execute("UPDATE settings SET value = ? WHERE key = 'food_targets'", (json.dumps({"kcal": 2400}),))
    card = undos.kept("food_targets", "coach", None, "Targets: 2400 kcal.", rows)
    assert card["undos"][0]["text"] == "Targets: 2400 kcal."
    assert undos.undo(1)[0]
    assert json.loads(db.conn.execute("SELECT value FROM settings WHERE key = 'food_targets'").fetchone()[0]) == \
        {"kcal": 2200}


def test_a_reminder_goes_back_through_its_store(db):
    reminders = ReminderStore(db.conn)
    pushed = []
    reminders.on_change.append(lambda: pushed.append(1))
    r = reminders.create("Call the bank", due_at=datetime(2026, 12, 11, 9, tzinfo=timezone.utc))
    undos = UndoStore(db.conn, targets(reminders))
    rows = undos.before("update_reminder", {"reminder_id": r.id})
    seq = db.conn.execute("SELECT seq FROM reminders WHERE id = ?", (r.id,)).fetchone()[0]
    reminders.update(r.id, due_at=datetime(2026, 12, 11, 15, tzinfo=timezone.utc))
    undos.kept("update_reminder", "secretary", None, "Moved to 16:00.", rows)
    assert undos.undo(1)[0]
    back = reminders.get(r.id)
    assert back.due_at == datetime(2026, 12, 11, 9, tzinfo=timezone.utc)
    # through the store: a new seq for the phone's sync, and a push
    assert db.conn.execute("SELECT seq FROM reminders WHERE id = ?", (r.id,)).fetchone()[0] > seq
    assert len(pushed) == 3


async def test_the_agent_puts_an_undo_line_under_the_reply(db):
    async def change(limit_id: int, per_day: int) -> str:
        set_limit(db, per_day)
        return f"Coffee limit set to {per_day} a day."

    tools = ToolRegistry([Tool("set_limit", "Set", {"type": "object", "properties": {
        "limit_id": {"type": "integer"}, "per_day": {"type": "integer"}}, "required": ["limit_id", "per_day"],
        "additionalProperties": False}, change)])
    client = FakeClient([("tool_use", [tool_use("t1", "set_limit", {"limit_id": 1, "per_day": 3})]),
                         ("end_turn", [text("Done.")])])
    agent = Agent(client, db, tools, model="fast-model", delegate=False, smart_model="smart-model")
    agent.undos = store(db)
    turn = await agent.respond("discord", "coffee limit 3")
    assert {"type": "undos", "undos": [{"id": 1, "text": "Coffee limit set to 3 a day (was 5)", "state": "can"}]} \
        in turn.attachments
