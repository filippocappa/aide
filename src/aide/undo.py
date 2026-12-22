"""Small changes an agent makes at once, each kept with what it was before, so the user can put it back (#61).

What isn't destructive or outward-facing (a habit's target, a daily limit, the food targets, a reminder's time) runs
at once, as before; now the rows it changed are kept as they were before and after, and the reply gets one line,
"Set the coffee limit to 3 a day (was 5) · Undo" (an `undos` attachment, docs/API.md "Undo"). Undo writes the rows
back as they were, only if nothing changed them since; kept 7 days. Deleting, sending, buying and the like stay
queued for Confirm: this changes nothing there.

A tool takes part by naming the rows it may change (`Target`s in `TARGETS`, by tool name): a table and how to find
the row's key from the call's arguments. Whatever the tool does beyond those rows (a push, a sync) is done again for
the old values by its `after` hook, if it has one.
"""

import json
import logging
import sqlite3
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from typing import Callable

log = logging.getLogger(__name__)

KEEP = timedelta(days=7)
# Columns that change by themselves or say when: not what the user changed, never compared or shown.
QUIET = ("updated_at", "updated", "modified_at", "synced_at", "changed_at", "pushed_at", "seen_at")
SHOWN = 60  # characters of a value shown in "(was …)"

SCHEMA = """
CREATE TABLE IF NOT EXISTS undos (
    id           INTEGER PRIMARY KEY,
    created_at   TEXT NOT NULL,  -- UTC
    agent        TEXT NOT NULL,
    conversation TEXT,           -- the chat it happened in (a public id or "main")
    tool         TEXT NOT NULL,
    text         TEXT NOT NULL,  -- the line under the reply
    rows         TEXT NOT NULL,  -- JSON: [{"table", "key": {col: value}, "before": {...}, "after": {...}}]
    undone_at    TEXT            -- UTC, once put back
);
"""


@dataclass(frozen=True)
class Target:
    """Rows a tool may change: `table`, and `key(conn, args)` giving the row's key ({column: value}), or None when
    the arguments don't name one (then nothing is kept and the change has no Undo). `columns`: what the user can
    change there, compared and put back (None: every column but the key and `QUIET`), so a counter the server
    moves by itself (a routine's last run) never counts as a change. `restore(key, before)` puts a row back
    through its store when a plain UPDATE would skip what the store does (the reminders' sync order)."""
    table: str
    key: Callable[[sqlite3.Connection, dict], dict | None]
    columns: tuple[str, ...] | None = None
    restore: Callable[[dict, dict], None] | None = None


def by_arg(table: str, arg: str, column: str = "id", columns: tuple[str, ...] | None = None,
           restore: Callable[[dict, dict], None] | None = None) -> Target:
    """The row whose `column` is the call's `arg`."""
    return Target(table, lambda _conn, args: {column: args[arg]} if args.get(arg) is not None else None,
                  columns, restore)


def fixed(table: str, columns: tuple[str, ...] | None = None, **key) -> Target:
    """Always the same row (one setting)."""
    return Target(table, lambda _conn, _args: dict(key), columns)


def _now() -> datetime:
    return datetime.now(timezone.utc)


def _row(conn: sqlite3.Connection, target: Target, key: dict) -> dict | None:
    """The row's `columns` (all but the key and `QUIET` when None), or None when there's no such row."""
    where = " AND ".join(f"{c} = ?" for c in key)
    row = conn.execute(f"SELECT * FROM {target.table} WHERE {where}", tuple(key.values())).fetchone()
    if row is None:
        return None
    return {c: row[c] for c in (target.columns or row.keys()) if c not in key and c not in QUIET}


def _same(a: dict | None, b: dict | None) -> bool:
    return a == b


def _shown(value: object) -> str:
    if value is None or value == "":
        return "none"
    text = str(value)
    if text.startswith(("[", "{")):
        try:
            parsed = json.loads(text)
            if isinstance(parsed, list):
                text = ", ".join(str(v) for v in parsed) or "none"
            elif isinstance(parsed, dict):
                return ""  # a whole setting: the tool's own line says what changed
        except ValueError:
            pass
    return text if len(text) <= SHOWN else text[:SHOWN - 1] + "…"


def was(rows: list[dict]) -> str | None:
    """"(was 5)" when one value changed in one row, else None: more than that is said by the tool's own line."""
    changed = [(k, r["before"][k]) for r in rows for k in r["before"]
               if r["before"][k] != (r["after"] or {}).get(k)]
    if len(changed) != 1 or not (shown := _shown(changed[0][1])):
        return None
    return f"(was {shown})"


class UndoStore:
    def __init__(self, conn: sqlite3.Connection, targets: dict[str, list[Target]] | None = None):
        self.conn = conn
        conn.executescript(SCHEMA)
        self.targets: dict[str, list[Target]] = dict(targets or {})
        # tool → what to do again after its rows are put back (a push to the devices, the reminders sync)
        self.after: dict[str, Callable[[list[dict]], None]] = {}

    # -- around a tool call ----------------------------------------------------------------

    def before(self, tool: str, args: dict) -> list[dict] | None:
        """The rows the call may change, as they are now; None for a tool that takes no part."""
        if tool not in self.targets:
            return None
        out = []
        for n, target in enumerate(self.targets[tool]):
            try:
                key = target.key(self.conn, args)
                if key and (row := _row(self.conn, target, key)) is not None:
                    out.append({"table": target.table, "target": n, "key": key, "before": row})
            except Exception:
                log.warning("undo: reading %s before %s failed", target.table, tool, exc_info=True)
        return out

    def kept(self, tool: str, agent: str, conversation: str | None, said: str, rows: list[dict] | None) -> dict | None:
        """After the call: the rows as they are now; when any changed, kept with the line under the reply, and the
        `undo` attachment returned. `said` is the tool's result (its first line becomes the line)."""
        if not rows:
            return None
        changed = []
        for r in rows:
            after = _row(self.conn, self.targets[tool][r["target"]], r["key"])
            if not _same(r["before"], after):
                changed.append({**r, "after": after})
        if not changed:
            return None
        line = next((l.strip() for l in str(said).splitlines() if l.strip()), tool.replace("_", " "))
        line = line if len(line) <= 140 else line[:139] + "…"
        if (note := was(changed)) and note.lower() not in line.lower():
            line = f"{line.rstrip('.')} {note}"
        cur = self.conn.execute(
            "INSERT INTO undos (created_at, agent, conversation, tool, text, rows) VALUES (?, ?, ?, ?, ?, ?)",
            (_now().isoformat(), agent, conversation, tool, line, json.dumps(changed, default=str)))
        return {"type": "undos", "undos": [self.json(int(cur.lastrowid or 0))]}

    # -- the app ---------------------------------------------------------------------------

    def get(self, undo_id: int) -> dict | None:
        row = self.conn.execute("SELECT * FROM undos WHERE id = ?", (undo_id,)).fetchone()
        return dict(row) if row is not None else None

    def json(self, undo_id: int) -> dict | None:
        """{"id", "text", "state": "can" | "undone" | "expired"} (docs/API.md, "Undo")."""
        u = self.get(undo_id)
        if u is None:
            return None
        state = ("undone" if u["undone_at"] else
                 "expired" if datetime.fromisoformat(u["created_at"]) < _now() - KEEP else "can")
        return {"id": u["id"], "text": u["text"], "state": state}

    def undo(self, undo_id: int) -> tuple[bool, str]:
        """Put the rows back as they were. (False, why) when it can't: gone, done already, too old, or changed
        since (then nothing is written)."""
        u = self.get(undo_id)
        if u is None:
            return False, "There's nothing to undo."
        if u["undone_at"]:
            return False, "Already undone."
        if datetime.fromisoformat(u["created_at"]) < _now() - KEEP:
            return False, "Too long ago to undo: change it back in a message."
        rows = json.loads(u["rows"])
        targets = self.targets.get(u["tool"])
        if not targets:
            return False, "This can't be undone any more: change it back in a message."
        for r in rows:
            if not _same(_row(self.conn, targets[r["target"]], r["key"]), r["after"]):
                return False, "It has changed since, so it was left as it is."
        plain = [r for r in rows if not targets[r["target"]].restore]
        self.conn.execute("BEGIN")
        try:
            for r in plain:
                cols = list(r["before"])
                if not cols:
                    continue
                sets = ", ".join(f"{c} = ?" for c in cols)
                where = " AND ".join(f"{c} = ?" for c in r["key"])
                self.conn.execute(f"UPDATE {r['table']} SET {sets} WHERE {where}",
                                  (*(r["before"][c] for c in cols), *r["key"].values()))
            self.conn.execute("UPDATE undos SET undone_at = ? WHERE id = ?", (_now().isoformat(), undo_id))
            self.conn.execute("COMMIT")
        except BaseException:
            self.conn.execute("ROLLBACK")
            raise
        for r in rows:  # through the store, after the plain ones (it opens its own transaction)
            if restore := targets[r["target"]].restore:
                restore(r["key"], r["before"])
        if hook := self.after.get(u["tool"]):
            try:
                hook(rows)
            except Exception:
                log.warning("undo: after %s failed", u["tool"], exc_info=True)
        return True, f"Undone: {u['text']}"


def targets(reminders=None) -> dict[str, list[Target]]:
    """The tools that take part, by name, with the rows each may change. `reminders` is the ReminderStore: a
    reminder goes back through it, so the phone's sync sees the change."""

    def reminder_back(key: dict, before: dict) -> None:
        from .reminders import Place, parse_time
        reminders.update(key["id"], title=before["title"], notes=before["notes"],
                         due_at=parse_time(before["due_at"]) if before["due_at"] else None,
                         completed=bool(before["completed"]), list=before["list"],
                         location=Place.from_text(before.get("location")))

    out = {
        "update_habit": [by_arg("habits", "habit_id", columns=(
            "name", "per_week", "workouts", "max_count", "since", "food", "health", "minimum"))],
        "update_routine": [by_arg("routines", "routine_id", columns=(
            "title", "prompt", "time", "days", "enabled", "watch", "since"))],
        "update_food": [by_arg("foods", "food_id", columns=(
            "name", "brand", "kcal_", "protein_", "carbs_", "fat_", "sugars_", "sat_fat_", "fibre_", "salt_",
            "fvl_pct", "kind", "water_pct", "serving_g", "aliases"))],
        "update_transit_alert": [by_arg("transit_alerts", "alert_id", columns=(
            "stop", "line", "time", "days", "minutes", "enabled", "starts_at", "ends_at", "to_stop", "right_away"))],
        "update_objective": [by_arg("objectives", "objective_id", "public_id", columns=(
            "title", "target", "status", "done_at", "steps", "due"))],
        "update_price_watch": [by_arg("price_watches", "watch", columns=("below", "stock", "every_hours", "status"))],
        "set_food_goals": [fixed("settings", ("value",), key="food_goals")],
        "food_targets": [fixed("settings", ("value",), key="food_targets")],
    }
    if reminders is not None:
        reminder = by_arg("reminders", "reminder_id",
                          columns=("title", "notes", "due_at", "completed", "list", "location"), restore=reminder_back)
        out["update_reminder"] = [reminder]
        out["complete_reminder"] = [reminder]
    return out
