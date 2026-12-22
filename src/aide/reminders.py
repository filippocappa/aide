"""Reminders: the server's master list, kept in sync with Apple Reminders by the iOS app.

Sync rules are in docs/API.md. Every write bumps a global `seq`, and a sync cursor is
simply the highest seq the app has seen.
"""

import json
import math
import sqlite3
import uuid
from dataclasses import dataclass, replace
from datetime import datetime, timezone
from typing import Callable

SCHEMA = """
CREATE TABLE IF NOT EXISTS reminders (
    id          TEXT PRIMARY KEY,
    title       TEXT NOT NULL,
    notes       TEXT NOT NULL DEFAULT '',
    due_at      TEXT,                       -- UTC ISO-8601, or NULL
    completed   INTEGER NOT NULL DEFAULT 0,
    apple_id    TEXT UNIQUE,                -- set once the reminder is on the phone
    modified_at TEXT NOT NULL,              -- last content change, either side (UTC)
    deleted     INTEGER NOT NULL DEFAULT 0, -- tombstone
    notified    INTEGER NOT NULL DEFAULT 0, -- the fallback push was already tried
    seq         INTEGER NOT NULL,           -- server change counter, for sync cursors
    list        TEXT,                       -- the Apple Reminders list it's in, by name; NULL: the default one
    location    TEXT                        -- JSON, a Place: alert on arriving at or leaving it (#56); NULL: none
);
-- The phone's Apple Reminders lists, as of its last sync.
CREATE TABLE IF NOT EXISTS reminder_lists (
    name       TEXT PRIMARY KEY,
    is_default INTEGER NOT NULL DEFAULT 0,
    position   INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS reminders_seq ON reminders(seq);
CREATE INDEX IF NOT EXISTS reminders_due ON reminders(due_at) WHERE completed = 0 AND deleted = 0;
"""


def utcnow() -> datetime:
    return datetime.now(timezone.utc)


def parse_time(value: str | None) -> datetime | None:
    if value is None:
        return None
    dt = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if dt.tzinfo is None:
        raise ValueError(f"time without a UTC offset: {value!r}")
    return dt.astimezone(timezone.utc)


def _utc(dt: datetime | None) -> str | None:
    return dt.astimezone(timezone.utc).isoformat() if dt else None


PROXIMITIES = ("arrive", "leave")


@dataclass(frozen=True)
class Place:
    """Where a location reminder alerts: on arriving at it or leaving it (#56). The phone writes it to Apple
    Reminders as an EKAlarm with an EKStructuredLocation, so Apple fires it. `radius_m` None: the system's own."""
    name: str
    lat: float
    lon: float
    radius_m: float | None = None
    proximity: str = "arrive"

    def __post_init__(self):
        if not self.name.strip():
            raise ValueError("a place needs a name")
        if not (math.isfinite(self.lat) and math.isfinite(self.lon) and -90 <= self.lat <= 90
                and -180 <= self.lon <= 180):
            raise ValueError("the place's lat and lon are out of range")
        if self.radius_m is not None and not (math.isfinite(self.radius_m) and 0 <= self.radius_m <= 100_000):
            raise ValueError("radius_m must be between 0 and 100000 metres")
        if self.proximity not in PROXIMITIES:
            raise ValueError("proximity must be arrive or leave")

    @classmethod
    def from_dict(cls, d: dict | None) -> "Place | None":
        if not d:
            return None
        radius = d.get("radius_m")
        return cls(str(d.get("name") or ""), float(d["lat"]), float(d["lon"]),
                   float(radius) if radius else None,  # 0 is the system's radius too, as in EventKit
                   d.get("proximity") or "arrive")

    @classmethod
    def from_text(cls, text: str | None) -> "Place | None":
        return cls.from_dict(json.loads(text)) if text else None

    def to_dict(self) -> dict:
        return {"name": self.name, "lat": self.lat, "lon": self.lon, "radius_m": self.radius_m,
                "proximity": self.proximity}

    def to_text(self) -> str:
        return json.dumps(self.to_dict())

    def describe(self) -> str:
        return f"when arriving at {self.name}" if self.proximity == "arrive" else f"when leaving {self.name}"


@dataclass(frozen=True)
class Reminder:
    id: str
    title: str
    notes: str
    due_at: datetime | None
    completed: bool
    apple_id: str | None
    modified_at: datetime
    deleted: bool = False
    list: str | None = None
    location: Place | None = None


class ReminderStore:
    def __init__(self, conn: sqlite3.Connection):
        self.conn = conn
        if self.conn.execute("SELECT 1 FROM sqlite_master WHERE name = 'reminders'").fetchone():
            columns = {c["name"] for c in self.conn.execute("PRAGMA table_info(reminders)")}
            if "list" not in columns:
                self.conn.execute("ALTER TABLE reminders ADD COLUMN list TEXT")  # before reminder lists
            if "location" not in columns:
                self.conn.execute("ALTER TABLE reminders ADD COLUMN location TEXT")  # before location reminders
        self.conn.executescript(SCHEMA)
        # Called after a server-side change (not the phone's own sync), e.g. to send a silent sync push.
        self.on_change: list[Callable[[], None]] = []
        # Times are compared as strings, so they must all be UTC. Rows written before _save normalised them:
        for r in self.conn.execute("SELECT id, due_at, modified_at FROM reminders WHERE due_at NOT LIKE '%+00:00' "
                                   "OR modified_at NOT LIKE '%+00:00'").fetchall():
            self.conn.execute("UPDATE reminders SET due_at = ?, modified_at = ? WHERE id = ?",
                              (_utc(parse_time(r["due_at"])), _utc(parse_time(r["modified_at"])), r["id"]))

    # -- reading -----------------------------------------------------------

    @staticmethod
    def _row(r) -> Reminder:
        return Reminder(
            id=r["id"], title=r["title"], notes=r["notes"],
            due_at=parse_time(r["due_at"]), completed=bool(r["completed"]),
            apple_id=r["apple_id"], modified_at=parse_time(r["modified_at"]), deleted=bool(r["deleted"]),
            list=r["list"], location=Place.from_text(r["location"]),
        )

    def get(self, reminder_id: str) -> Reminder | None:
        r = self.conn.execute("SELECT * FROM reminders WHERE id = ?", (reminder_id,)).fetchone()
        return self._row(r) if r else None

    def by_apple_id(self, apple_id: str) -> Reminder | None:
        r = self.conn.execute("SELECT * FROM reminders WHERE apple_id = ?", (apple_id,)).fetchone()
        return self._row(r) if r else None

    def open(self, list: str | None = None) -> list[Reminder]:
        """Not completed, not deleted, in every list or just `list`; ordered by due time, undated last."""
        rows = self.conn.execute(
            "SELECT * FROM reminders WHERE completed = 0 AND deleted = 0 "
            "AND (:list IS NULL OR list = :list OR (list IS NULL AND :list = :default)) "
            "ORDER BY due_at IS NULL, due_at, title", {"list": list, "default": self.default_list()}
        ).fetchall()
        return [self._row(r) for r in rows]

    # -- lists -------------------------------------------------------------

    def lists(self) -> list[str]:
        """The phone's lists, in its order. Empty until an app that knows about lists has synced."""
        return [r["name"] for r in self.conn.execute("SELECT name FROM reminder_lists ORDER BY position")]

    def default_list(self) -> str | None:
        r = self.conn.execute("SELECT name FROM reminder_lists WHERE is_default = 1").fetchone()
        return r["name"] if r else None

    def set_lists(self, names: list[str], default: str | None) -> None:
        with self.conn:
            self.conn.execute("DELETE FROM reminder_lists")
            self.conn.executemany("INSERT OR IGNORE INTO reminder_lists (name, is_default, position) VALUES (?, ?, ?)",
                                  [(n, int(n == default), i) for i, n in enumerate(names)])

    def resolve_list(self, name: str) -> str:
        """A list the phone has, by name (any case). ValueError naming the lists for anything else."""
        known = self.lists()
        if not known:
            raise ValueError("The phone hasn't shared its Reminders lists yet: leave out the list.")
        found = next((k for k in known if k.casefold() == name.strip().casefold()), None)
        if found is None:
            raise ValueError(f"No Reminders list called {name!r}. The lists are: {', '.join(known)}.")
        return found

    def due_before(self, end: datetime) -> list[Reminder]:
        """Open reminders due before `end` (overdue included)."""
        rows = self.conn.execute(
            "SELECT * FROM reminders WHERE completed = 0 AND deleted = 0 AND due_at < ? ORDER BY due_at",
            (end.astimezone(timezone.utc).isoformat(),),
        ).fetchall()
        return [self._row(r) for r in rows]

    def due_between(self, start: datetime, end: datetime) -> list[Reminder]:
        """Open reminders due in [start, end)."""
        rows = self.conn.execute(
            "SELECT * FROM reminders WHERE completed = 0 AND deleted = 0 AND due_at >= ? AND due_at < ? ORDER BY due_at",
            (_utc(start), _utc(end)),
        ).fetchall()
        return [self._row(r) for r in rows]

    def changed_since(self, cursor: int) -> list[Reminder]:
        rows = self.conn.execute("SELECT * FROM reminders WHERE seq > ? ORDER BY seq", (cursor,)).fetchall()
        return [self._row(r) for r in rows]

    def cursor(self) -> int:
        return self.conn.execute("SELECT COALESCE(MAX(seq), 0) FROM reminders").fetchone()[0]

    # -- writing -----------------------------------------------------------

    def _save(self, rem: Reminder) -> Reminder:
        """Insert or replace, bumping seq. Clears the fallback-tried flag if the due time moved."""
        old = self.get(rem.id)
        renotify = old is None or old.due_at != rem.due_at
        self.conn.execute(
            """INSERT INTO reminders (id, title, notes, due_at, completed, apple_id, modified_at, deleted, notified, seq,
                                      list, location)
               VALUES (:id, :title, :notes, :due_at, :completed, :apple_id, :modified_at, :deleted, 0,
                       (SELECT COALESCE(MAX(seq), 0) + 1 FROM reminders), :list, :location)
               ON CONFLICT(id) DO UPDATE SET
                 title = excluded.title, notes = excluded.notes, due_at = excluded.due_at,
                 completed = excluded.completed, apple_id = excluded.apple_id,
                 modified_at = excluded.modified_at, deleted = excluded.deleted, list = excluded.list,
                 location = excluded.location,
                 notified = CASE WHEN :renotify THEN 0 ELSE notified END, seq = excluded.seq""",
            {
                "id": rem.id, "title": rem.title, "notes": rem.notes,
                "due_at": _utc(rem.due_at),
                "completed": int(rem.completed), "apple_id": rem.apple_id,
                "modified_at": _utc(rem.modified_at), "deleted": int(rem.deleted),
                "renotify": int(renotify), "list": rem.list,
                "location": rem.location.to_text() if rem.location else None,
            },
        )
        return rem

    def create(self, title: str, due_at: datetime | None = None, notes: str = "", list: str | None = None,
               location: Place | None = None) -> Reminder:
        rem = Reminder(str(uuid.uuid4()), title, notes, due_at, False, None, utcnow(), list=list, location=location)
        with self.conn:
            self.conn.execute("BEGIN")
            self._save(rem)
        self._changed()
        return rem

    def update(self, reminder_id: str, **changes) -> Reminder:
        with self.conn:
            self.conn.execute("BEGIN")
            rem = self.get(reminder_id)
            if rem is None or rem.deleted:
                raise KeyError(f"no reminder with id {reminder_id}")
            rem = self._save(replace(rem, **changes, modified_at=utcnow()))
        self._changed()
        return rem

    def _changed(self) -> None:
        for callback in self.on_change:
            callback()

    def delete(self, reminder_id: str) -> Reminder:
        return self.update(reminder_id, deleted=True)

    # -- sync --------------------------------------------------------------

    def sync(self, cursor: int | None, changes: list[dict], lists: list[str] | None = None,
             default_list: str | None = None) -> tuple[int, list[Reminder]]:
        """Apply the phone's changes, then return (new cursor, reminders the phone must apply).
        `lists`: the phone's Apple Reminders lists, when it sends them."""
        if lists is not None:
            self.set_lists(lists, default_list)
        start = cursor or 0
        touched: dict[str, Reminder] = {}
        with self.conn:
            self.conn.execute("BEGIN")
            for change in changes:
                final = self._apply(change)
                touched[final.id] = final
            out = {r.id: r for r in self.changed_since(start)}
            out.update({rid: self.get(rid) for rid in touched})
            return self.cursor(), list(out.values())

    def _apply(self, c: dict) -> Reminder:
        incoming = Reminder(
            id=c.get("id") or "",
            title=c["title"],
            notes=c.get("notes") or "",
            due_at=parse_time(c.get("due_at")),
            completed=bool(c.get("completed")),
            apple_id=c.get("apple_id"),
            modified_at=parse_time(c["modified_at"]),
            deleted=bool(c.get("deleted")),
            list=c.get("list"),
            location=Place.from_dict(c.get("location")),
        )
        current = self.get(incoming.id) if incoming.id else None
        if current is None and incoming.apple_id:
            current = self.by_apple_id(incoming.apple_id)  # a retry of a sync whose reply was lost
        if "list" not in c and current is not None:
            incoming = replace(incoming, list=current.list)  # an app from before lists: the list stays
        if "location" not in c and current is not None:
            incoming = replace(incoming, location=current.location)  # nor places (#56): the place stays
        if current is None:
            return self._save(replace(incoming, id=incoming.id or str(uuid.uuid4())))

        apple_id = incoming.apple_id or current.apple_id  # the phone owns apple_id
        if current.deleted or incoming.deleted:  # deletion beats edits
            winner = replace(current if current.deleted else incoming, deleted=True)
        elif incoming.modified_at > current.modified_at:
            winner = incoming
        else:
            winner = current
        final = replace(winner, id=current.id, apple_id=apple_id)
        if final.list is None and incoming.list is not None:
            final = replace(final, list=incoming.list)  # synced before lists: the phone says which one it's in
        return self._save(final) if final != current else current

    # -- fallback push, for reminders not on the phone ----------------------

    def unsynced_due(self, now: datetime) -> list[Reminder]:
        """Due, open, never reached the phone, and no fallback push tried yet."""
        rows = self.conn.execute(
            "SELECT * FROM reminders WHERE completed = 0 AND deleted = 0 AND notified = 0 "
            "AND apple_id IS NULL AND due_at <= ? ORDER BY due_at",
            (now.astimezone(timezone.utc).isoformat(),),
        ).fetchall()
        return [self._row(r) for r in rows]

    def mark_notified(self, reminder_id: str) -> None:
        self.conn.execute("UPDATE reminders SET notified = 1 WHERE id = ?", (reminder_id,))
