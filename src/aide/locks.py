"""Screen Time locks: the phone's apps shielded on a schedule or for a while. The contract is docs/API.md, "Screen Time".

The server keeps the locks; the phone sets them itself (Apple's DeviceActivity and ManagedSettings), so they start
and end on time with the app closed. A change here sends a sync push and the app picks up the list. What gets
shielded is chosen on the phone: Apple doesn't let it leave there.

A strict lock can't be ended early with a reason, from the app or through Coach: only with an emergency pass, of
which there are PASSES a month. While one is on, the app locks its Screen Time page too.

Lists ("Work", "Sleep") name a set of apps once, for any lock, limit or ration to use: the server keeps the name
and the Mac's apps (bundle IDs and "site:" entries, which aren't secret); the phone keeps its own pick of the list.
A ration lets its apps open only so many times a day: each open lasts while they're used and ends once they've been
closed `gap` minutes; the phone and the Mac spend the same day's opens.
A list can be the other way round (`only`): what's on it stays open and everything else is locked.

Harder ways out (`unlock_rule`), each lock's own: typing out a long random text or restarting the device first (both
asked on the device), a friend's password or set hours (both checked here, and standing between the lock and every
way out: ending it early, turning it off, changing or deleting it). An allowance gives a lock so many minutes each
time it holds: free time, its apps open on each device until that much of them has been used (the device counts and
says so, `spend`), or taken as breaks; `warn` asks the devices for a heads-up so many minutes before it starts.
"""

import hashlib
import hmac
import json
import re
import secrets
import sqlite3
from datetime import date, datetime, time, timedelta, timezone
from typing import Any, Callable
from zoneinfo import ZoneInfo

from .agents import AGENTS, shown
from .db import utcnow
from .routines import DAY_NAMES, check_days, check_time, days_text

SHORTEST = timedelta(minutes=15)  # DeviceActivity won't watch a shorter interval
LONGEST = timedelta(days=14)  # a one-off
AHEAD = timedelta(days=7)  # how far ahead a one-off can start
UNLOCKS_SHOWN = timedelta(days=7)  # unlocks the agents see with the list
PASSES = 3  # emergency passes a month (local calendar month), the only way to end a strict lock early

SCHEMA = """
CREATE TABLE IF NOT EXISTS screen_locks (
    id         INTEGER PRIMARY KEY,
    title      TEXT NOT NULL,
    start_time TEXT,              -- HH:MM local, a schedule's
    end_time   TEXT,              -- HH:MM local; before start_time: the next day
    days       TEXT,              -- JSON ISO weekdays it starts on, [] every day; NULL: a one-off
    starts_at  TEXT,              -- UTC, a one-off's
    ends_at    TEXT,              -- UTC, a one-off's
    enabled    INTEGER NOT NULL DEFAULT 1,
    strict     INTEGER NOT NULL DEFAULT 0, -- ends early only with an emergency pass
    sealed     INTEGER NOT NULL DEFAULT 0, -- strict, and no pass ends it: it holds to its end
    open_until TEXT,              -- UTC: unlocked early, open until the end of that time
    agent      TEXT,              -- who set it; NULL: the user, in the app
    created_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS screen_unlocks (
    id      INTEGER PRIMARY KEY,
    lock_id INTEGER NOT NULL,
    title   TEXT NOT NULL,
    reason  TEXT NOT NULL,
    at      TEXT NOT NULL,        -- UTC
    pass    INTEGER NOT NULL DEFAULT 0 -- an emergency pass was used
);
CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS screen_limits (
    id         INTEGER PRIMARY KEY,
    title      TEXT NOT NULL,     -- typed by the user: the phone can't tell the server which apps
    minutes    INTEGER NOT NULL,  -- a day, then the apps lock until midnight
    days       TEXT NOT NULL,     -- JSON ISO weekdays it counts on, [] every day
    enabled    INTEGER NOT NULL DEFAULT 1,
    strict     INTEGER NOT NULL DEFAULT 0, -- ends early only with an emergency pass, and can't be loosened once reached
    reached_on TEXT,              -- local date it was last reached (the phone says so)
    reached_at TEXT,              -- UTC, when
    open_on    TEXT,              -- local date it was ended early, open until midnight
    created_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS screen_lists (
    id         INTEGER PRIMARY KEY,
    name       TEXT NOT NULL,
    mac        TEXT NOT NULL DEFAULT '[]', -- JSON: the Mac's bundle IDs and "site:youtube.com" entries
    created_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS screen_rations (
    id         INTEGER PRIMARY KEY,
    title      TEXT NOT NULL,
    opens      INTEGER NOT NULL,  -- a day
    gap        INTEGER NOT NULL DEFAULT 3, -- minutes closed that end an open
    list_id    INTEGER,           -- the apps; NULL: each device's own pick
    enabled    INTEGER NOT NULL DEFAULT 1,
    created_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS screen_opens (
    id        INTEGER PRIMARY KEY,
    ration_id INTEGER NOT NULL,
    key       TEXT NOT NULL UNIQUE, -- the device's, so a retry isn't a second open
    device    TEXT NOT NULL,      -- phone, mac
    date      TEXT NOT NULL,      -- local
    at        TEXT NOT NULL       -- UTC
);
CREATE TABLE IF NOT EXISTS screen_breaks (
    id           INTEGER PRIMARY KEY,
    lock_id      INTEGER NOT NULL,
    window_start TEXT NOT NULL,   -- UTC: the time the lock held, whose allowance it spent
    minutes      INTEGER NOT NULL,
    at           TEXT NOT NULL,   -- UTC
    reason       TEXT             -- a break that asked why (a lock with `break_minutes`); NULL: free time, or none asked
);
CREATE TABLE IF NOT EXISTS screen_days (
    date       TEXT PRIMARY KEY,  -- local
    minutes    INTEGER NOT NULL,  -- at least this much screen time (the phone's last 15-minute step reached)
    updated_at TEXT NOT NULL
);
"""

LIMIT_SHORTEST, LIMIT_LONGEST = 5, 12 * 60  # minutes a day
UNLOCK_HOWS = ("text", "restart", "password", "hours")  # harder ways out than a reason
TEXT_SHORTEST, TEXT_LONGEST, TEXT_USUAL = 50, 2000, 300  # characters of random text to type out
PASSWORD_SHORTEST = 4
WARN_LONGEST = 60  # minutes of heads-up before a lock starts
ALLOWANCE_LONGEST = 120  # minutes of breaks each time a lock holds
BREAK_LONGEST = 60  # minutes of one break, for a lock whose allowance comes only as breaks of that length
DEVICES = ("mac", "phone")  # a lock's parts
PART_NAMES = {"mac": "Mac", "phone": "iPhone"}
SHARED = ("title", "start_time", "end_time", "days", "windows", "enabled", "list_id", "warn")  # the same in both parts
LIST_SEEDS = ("Work", "Sleep")  # made once, empty: the user picks their apps
LIST_MOST = 300  # Mac entries in a list
OPENS_MOST = 20  # a ration's opens a day
GAP_SHORTEST, GAP_LONGEST, GAP_USUAL = 2, 30, 3  # minutes closed that end an open (the phone checks each minute)
USAGE_KEPT = timedelta(days=400)


def _title(value: str | None) -> str:
    value = (value or "").strip()
    if not value:
        raise ValueError("a lock needs a title, like Bedtime or Focus")
    return value[:60]


def _minutes(start: str, end: str) -> int:
    """A schedule's length in minutes, overnight when the end is before the start."""
    (sh, sm), (eh, em) = (map(int, start.split(":")), map(int, end.split(":")))
    return (eh * 60 + em - sh * 60 - sm) % (24 * 60)


def _check_length(start: str, end: str) -> None:
    if start == end:
        raise ValueError("the start and the end are the same time")
    if _minutes(start, end) < SHORTEST.total_seconds() / 60:
        raise ValueError("a lock lasts at least 15 minutes (Screen Time won't watch a shorter one)")


# -- a schedule's windows --------------------------------------------------------
#
# A schedule holds in pieces of the week: each a day (ISO, 1 = Monday) from a start to an end within it ("24:00" is
# midnight at its end). Pieces that touch, across midnight too, are one stretch: Sunday 23:00–24:00 and Monday
# 00:00–07:00 hold as one, until 07:00. A schedule made with a start, an end and days is the same pieces worked out.

WEEK = 7 * 24 * 60
WINDOWS_MOST = 70


def _clock(value) -> int:
    """'HH:MM' (or '24:00') as minutes after midnight."""
    if not isinstance(value, str) or not re.fullmatch(r"([01]\d|2[0-3]):[0-5]\d|24:00", value.strip()):
        raise ValueError(f"time must be HH:MM (24-hour, or 24:00 for midnight), not {value!r}")
    hours, minutes = value.strip().split(":")
    return int(hours) * 60 + int(minutes)


def _hhmm(minutes: int) -> str:
    return f"{minutes // 60:02d}:{minutes % 60:02d}"


def _stretches(pieces: list[tuple[int, str, str]]) -> list[tuple[int, int]]:
    """The pieces as stretches of the week: (start, length) in minutes from Monday 00:00, touching ones joined (Sunday
    into Monday too), in order of start."""
    spans = sorted(((day - 1) * 1440 + _clock(a), (day - 1) * 1440 + _clock(b)) for day, a, b in pieces)
    joined: list[list[int]] = []
    for a, b in spans:
        if joined and a <= joined[-1][1]:
            joined[-1][1] = max(joined[-1][1], b)
        else:
            joined.append([a, b])
    if len(joined) > 1 and joined[0][0] == 0 and joined[-1][1] == WEEK:  # Sunday night into Monday morning
        first = joined.pop(0)
        joined[-1][1] = WEEK + first[1]
    return [(a, b - a) for a, b in joined]


def check_windows(windows) -> list[tuple[int, str, str]]:
    """Windows as sent ([{"day", "start", "end"}] or [[day, start, end]]), checked and tidied: overlapping or
    touching pieces on a day joined, in order. Each stretch lasts at least 15 minutes, and not the whole week."""
    if not isinstance(windows, list) or not windows:
        raise ValueError("a schedule needs at least one window: a day, a start and an end")
    spans: dict[int, list[list[int]]] = {}
    for w in windows:
        day, start, end = (w.get("day"), w.get("start"), w.get("end")) if isinstance(w, dict) else (tuple(w) + (None,) * 3)[:3]
        if not isinstance(day, int) or isinstance(day, bool) or not 1 <= day <= 7:
            raise ValueError("a window's day is an ISO weekday, 1 = Monday … 7 = Sunday")
        a, b = _clock(start), _clock(end)
        if a == 24 * 60 or b <= a:
            raise ValueError(f"a window ends after it starts, on the same day ({start}–{end}); for a night, give "
                             "the evening and the morning as two")
        spans.setdefault(day, []).append([a, b])
    pieces: list[tuple[int, str, str]] = []
    for day in sorted(spans):
        joined: list[list[int]] = []
        for a, b in sorted(spans[day]):
            if joined and a <= joined[-1][1]:
                joined[-1][1] = max(joined[-1][1], b)
            else:
                joined.append([a, b])
        pieces += [(day, _hhmm(a), _hhmm(b)) for a, b in joined]
    if len(pieces) > WINDOWS_MOST:
        raise ValueError(f"at most {WINDOWS_MOST} windows in a schedule")
    stretches = _stretches(pieces)
    if sum(length for _, length in stretches) >= WEEK:
        raise ValueError("a lock can't hold the whole week")
    if any(length < SHORTEST.total_seconds() / 60 for _, length in stretches):
        raise ValueError("a lock lasts at least 15 minutes (Screen Time won't watch a shorter one)")
    return pieces


def _legacy(start: str, end: str, days: list[int]) -> list[tuple[int, str, str]]:
    """A start, an end and the days it starts on ([] every day) as pieces; overnight runs into the next day."""
    a, b = _clock(start), _clock(end)
    pieces = []
    for day in days or range(1, 8):
        if b > a:
            pieces.append((day, start, end))
        else:
            pieces.append((day, start, "24:00"))
            if b:
                pieces.append((day % 7 + 1, "00:00", end))
    return pieces


def _as_old(stretches: list[tuple[int, int]]) -> tuple[str, str, list[int]]:
    """The nearest start, end and days for apps that know only those: the commonest start and length under a day."""
    groups: dict[tuple[int, int], list[int]] = {}
    for start, length in stretches:
        groups.setdefault((start % 1440, min(length, 1439)), []).append(start // 1440 + 1)
    (start, length), days = max(groups.items(), key=lambda g: (len(g[1]), -g[0][0]))
    days = sorted(set(days))
    return _hhmm(start), _hhmm((start + length) % 1440), [] if len(days) == 7 else days


class LockStore:
    def __init__(self, conn: sqlite3.Connection, tz: ZoneInfo):
        self.conn, self.tz = conn, tz
        self.conn.executescript(SCHEMA)
        if "strict" not in {r[1] for r in self.conn.execute("PRAGMA table_info(screen_locks)")}:
            self.conn.execute("ALTER TABLE screen_locks ADD COLUMN strict INTEGER NOT NULL DEFAULT 0")
        if "pass" not in {r[1] for r in self.conn.execute("PRAGMA table_info(screen_unlocks)")}:
            self.conn.execute("ALTER TABLE screen_unlocks ADD COLUMN pass INTEGER NOT NULL DEFAULT 0")
        if "limit_id" not in {r[1] for r in self.conn.execute("PRAGMA table_info(screen_unlocks)")}:
            self.conn.execute("ALTER TABLE screen_unlocks ADD COLUMN limit_id INTEGER")  # lock_id 0 then
        if "sealed" not in {r[1] for r in self.conn.execute("PRAGMA table_info(screen_locks)")}:
            self.conn.execute("ALTER TABLE screen_locks ADD COLUMN sealed INTEGER NOT NULL DEFAULT 0")
        if "color" not in {r[1] for r in self.conn.execute("PRAGMA table_info(screen_locks)")}:
            self.conn.execute("ALTER TABLE screen_locks ADD COLUMN color TEXT")  # "#RRGGBB" the user picked
        if "focus" not in {r[1] for r in self.conn.execute("PRAGMA table_info(screen_locks)")}:
            self.conn.execute("ALTER TABLE screen_locks ADD COLUMN focus TEXT")  # a focus session's round (focus.py)
        if "windows" not in {r[1] for r in self.conn.execute("PRAGMA table_info(screen_locks)")}:
            # A schedule painted on the week: JSON [[day, "HH:MM", "HH:MM"], …]; NULL: start_time to end_time on days
            self.conn.execute("ALTER TABLE screen_locks ADD COLUMN windows TEXT")
        lock_columns = {r[1] for r in self.conn.execute("PRAGMA table_info(screen_locks)")}
        for column in ("unlock_rule TEXT", "warn INTEGER", "allowance INTEGER", "break_until TEXT",
                       "break_minutes INTEGER"):
            if column.split()[0] not in lock_columns:  # unlock_rule: JSON; break_until: UTC, a break from it
                self.conn.execute(f"ALTER TABLE screen_locks ADD COLUMN {column}")
        for column in ("device TEXT", "twin INTEGER"):
            # A lock in two parts, one per device (device "mac" or "phone", twin the other part's id): they share
            # the name, the hours, the list and the colour (SHARED), each has its own strict, free time and way
            # out, and each device holds only its own. NULL: one lock on every device.
            if column.split()[0] not in lock_columns:
                self.conn.execute(f"ALTER TABLE screen_locks ADD COLUMN {column}")
        if "reason" not in {r[1] for r in self.conn.execute("PRAGMA table_info(screen_breaks)")}:
            self.conn.execute("ALTER TABLE screen_breaks ADD COLUMN reason TEXT")
        if "only" not in {r[1] for r in self.conn.execute("PRAGMA table_info(screen_lists)")}:
            # Only what's listed stays open; everything else is locked.
            self.conn.execute("ALTER TABLE screen_lists ADD COLUMN only INTEGER NOT NULL DEFAULT 0")
        if "phone" not in {r[1] for r in self.conn.execute("PRAGMA table_info(screen_lists)")}:
            # Whether the phone picked apps for it (the phone says): 0 is a Mac-only list. NULL: not said yet.
            self.conn.execute("ALTER TABLE screen_lists ADD COLUMN phone INTEGER")
        for table in ("screen_locks", "screen_limits"):
            if "list_id" not in {r[1] for r in self.conn.execute(f"PRAGMA table_info({table})")}:
                self.conn.execute(f"ALTER TABLE {table} ADD COLUMN list_id INTEGER")  # a list's apps
        if not self.conn.execute("SELECT 1 FROM settings WHERE key = 'screen_lists_seeded'").fetchone():
            for name in LIST_SEEDS:
                self.conn.execute("INSERT INTO screen_lists (name, created_at) VALUES (?, ?)", (name, utcnow().isoformat()))
            self.conn.execute("INSERT INTO settings (key, value) VALUES ('screen_lists_seeded', '1')")
        self.on_change: list[Callable[[], None]] = []  # the sync push, so the phone picks the change up
        self.focus = None  # focus.FocusStore, which sets itself here: its sessions go with the screen time

    def _changed(self) -> None:
        for hook in self.on_change:
            hook()

    def _row(self, row) -> dict:
        lock = dict(row)
        lock["days"] = json.loads(lock["days"]) if lock["days"] is not None else None
        lock["windows"] = [tuple(w) for w in json.loads(lock["windows"])] if lock.get("windows") else None
        lock["enabled"] = bool(lock["enabled"])
        lock["strict"] = bool(lock["strict"])
        lock["sealed"] = bool(lock.get("sealed"))
        lock["unlock_rule"] = json.loads(lock["unlock_rule"]) if lock.get("unlock_rule") else None
        return lock

    # -- the locks -----------------------------------------------------------

    def all(self, now: datetime | None = None) -> list[dict]:
        """Every lock; one-offs that have ended are dropped."""
        now = now or utcnow()
        self.conn.execute("DELETE FROM screen_locks WHERE days IS NULL AND ends_at <= ?", (now.isoformat(),))
        return [self._row(r) for r in self.conn.execute("SELECT * FROM screen_locks ORDER BY id")]

    def get(self, lock_id: int) -> dict:
        row = self.conn.execute("SELECT * FROM screen_locks WHERE id = ?", (lock_id,)).fetchone()
        if row is None:
            raise ValueError(f"no lock {lock_id}")
        return self._row(row)

    def lock_for(self, title: str, minutes: int | None = None, until: datetime | None = None,
                 start: datetime | None = None, agent: str | None = None, strict: bool = False,
                 now: datetime | None = None, focus: str | None = None, quiet: bool = False,
                 list_id: int | None = None, sealed: bool = False) -> dict:
        """A one-off: from `start` (default now) for `minutes`, or until `until`. `focus`: a focus session's round
        (focus.py). `quiet`: no change hooks (the caller makes several and calls them once). `list_id`: a list's
        apps, else each device's usual ones. `sealed`: strict with no pass either (the user's, in the app)."""
        now = (now or utcnow()).replace(microsecond=0)
        start = max(start or now, now)
        if (minutes is None) == (until is None):
            raise ValueError("give the minutes or the end, not both")
        end = start + timedelta(minutes=minutes) if minutes is not None else until
        if end - start < SHORTEST:
            raise ValueError("a lock lasts at least 15 minutes (Screen Time won't watch a shorter one)")
        if end - start > LONGEST:
            raise ValueError("a one-off lasts at most 14 days; for every night, make a schedule")
        if start - now > AHEAD:
            raise ValueError("a one-off starts within the next 7 days")
        cur = self.conn.execute(
            "INSERT INTO screen_locks (title, starts_at, ends_at, agent, strict, sealed, focus, list_id, created_at) "
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (_title(title), start.astimezone(timezone.utc).isoformat(), end.astimezone(timezone.utc).isoformat(),
             agent, int(strict or sealed), int(sealed), focus, self._list_id(list_id), now.isoformat()))
        if not quiet:
            self._changed()
        return self.get(cur.lastrowid)

    def schedule(self, title: str, start: str | None = None, end: str | None = None, days: list[int] | None = None,
                 agent: str | None = None, strict: bool = False, now: datetime | None = None,
                 list_id: int | None = None, windows: list | None = None) -> dict:
        """Every week: from `start` to `end` (the next morning when it's earlier) on `days` ([] every day), or in
        `windows` painted on the week (see check_windows)."""
        if windows is not None:
            pieces = check_windows(windows)
            start, end, days = _as_old(_stretches(pieces))
            stored = json.dumps(pieces)
        else:
            if start is None or end is None:
                raise ValueError("a schedule needs a start and an end, or windows")
            start, end, days = check_time(start), check_time(end), check_days(days or [])
            _check_length(start, end)
            stored = None
        cur = self.conn.execute(
            "INSERT INTO screen_locks (title, start_time, end_time, days, windows, agent, strict, list_id, created_at) "
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (_title(title), start, end, json.dumps(days), stored, agent, int(strict), self._list_id(list_id),
             (now or utcnow()).isoformat()))
        self._changed()
        return self.get(cur.lastrowid)

    def set_color(self, lock_id: int, color: str | None) -> dict:
        """The lock's colour on the week ("#RRGGBB"); None or "" goes back to the one from its name. Any time, even
        while it's on: it changes nothing it holds."""
        lock = self.get(lock_id)
        color = (color or "").strip().upper() or None
        if color is not None and not re.fullmatch(r"#[0-9A-F]{6}", color):
            raise ValueError("a colour is #RRGGBB")
        if color != lock.get("color"):
            self.conn.execute("UPDATE screen_locks SET color = ? WHERE id IN (?, ?)", (color, lock_id, lock.get("twin")))
            self._changed()
        return self.get(lock_id)

    def update(self, lock_id: int, now: datetime | None = None, password: str | None = None, _alone: bool = False,
               **changes) -> dict:
        """A schedule's title, start, end, days, windows, enabled, strict or list (new windows replace the start, end
        and days, and a new start, end or days the windows); a one-off's title or strict. Turning off,
        moving or loosening a lock that's on now is refused: that's unlocking early (`unlock`), which takes a reason.
        Making it strict is fine any time. `list_id` 0 takes the list off (the usual apps again). `warn` (minutes,
        0 none) is free; `allowance` (minutes, 0 none) is free to shrink. A friend's password or set hours guard
        everything else (`password`). A lock in two parts changes the other part too in what they share (SHARED),
        checked against that part's own rules: both change, or neither."""
        now = now or utcnow()
        lock = self.get(lock_id)
        changes = {k: v for k, v in changes.items() if v is not None}
        if not _alone and lock.get("twin"):
            shared = {k: v for k, v in changes.items() if k in SHARED}
            return self._together(lambda: (
                self.update(lock["twin"], now, password, _alone=True, **shared) if shared else None,
                self.update(lock_id, now, password, _alone=True, **changes))[1])
        if "list_id" in changes:
            changes["list_id"] = self._list_id(changes["list_id"] or None)
            if changes["list_id"] == lock["list_id"]:
                del changes["list_id"]
        if changes.get("strict") == lock["strict"]:
            del changes["strict"]
        if "windows" in changes:
            changes["windows"] = check_windows(changes["windows"]) if lock["days"] is not None else changes["windows"]
            if changes["windows"] == lock["windows"]:
                del changes["windows"]
        elif lock["windows"] and {"start_time", "end_time", "days"} & set(changes):
            changes["windows"] = None  # a plain start and end again
            for key in ("start_time", "end_time", "days"):  # what's missing from the painted week's nearest
                changes.setdefault(key, lock[key])
        for key, longest in (("warn", WARN_LONGEST), ("allowance", ALLOWANCE_LONGEST),
                             ("break_minutes", BREAK_LONGEST)):
            if key in changes:
                changes[key] = int(changes[key]) or None
                if changes[key] is not None and not 1 <= changes[key] <= longest:
                    raise ValueError(f"{key} is 1 to {longest} minutes, or 0 for none")
                if changes[key] == lock.get(key):
                    del changes[key]
        free = {"title", "warn"} | ({"strict"} if changes.get("strict") else set())  # stricter is never a way out
        if "allowance" in changes and (changes["allowance"] or 0) <= (lock.get("allowance") or 0):
            free.add("allowance")
        if changes.get("break_minutes") and not lock.get("break_minutes"):
            free.add("break_minutes")  # breaks with a reason where there was free time: stricter
        if set(changes) - free - ({"enabled"} if changes.get("enabled") is True else set()):
            self.guard(lock, now, password)
        if lock["days"] is None and set(changes) - free - {"allowance", "break_minutes"}:
            raise ValueError("only a one-off's title can change, or it can be made strict; end it and set a new one "
                             "instead")
        if set(changes) - free and self.locked_until(lock, now, breaks=False):
            raise ValueError(f"'{lock['title']}' is on now; it can change once it's over, or be ended early with a "
                             "reason")
        lock.update(changes)
        title = _title(lock["title"])
        if lock["days"] is not None:
            if lock["windows"]:
                start, end, days = _as_old(_stretches(lock["windows"]))
            else:
                start, end, days = check_time(lock["start_time"]), check_time(lock["end_time"]), check_days(lock["days"])
                _check_length(start, end)
            self.conn.execute(
                "UPDATE screen_locks SET title = ?, start_time = ?, end_time = ?, days = ?, windows = ?, enabled = ?, "
                "strict = ?, list_id = ? WHERE id = ?",
                (title, start, end, json.dumps(days), json.dumps(lock["windows"]) if lock["windows"] else None,
                 int(bool(lock["enabled"])), int(bool(lock["strict"])), lock["list_id"], lock_id))
        else:
            self.conn.execute("UPDATE screen_locks SET title = ?, strict = ? WHERE id = ?",
                              (title, int(bool(lock["strict"])), lock_id))
        self.conn.execute("UPDATE screen_locks SET warn = ?, allowance = ?, break_minutes = ? WHERE id = ?",
                          (lock.get("warn"), lock.get("allowance"), lock.get("break_minutes"), lock_id))
        self._changed()
        return self.get(lock_id)

    def delete(self, lock_id: int, now: datetime | None = None, password: str | None = None,
               _alone: bool = False) -> None:
        """The lock, both its parts when it has two (each by its own rules: both go, or neither)."""
        lock = self.get(lock_id)
        if not _alone and lock.get("twin"):
            self._together(lambda: (self.delete(lock["twin"], now, password, _alone=True),
                                    self.delete(lock_id, now, password, _alone=True)))
            return
        self.guard(lock, now or utcnow(), password)
        if lock["strict"] and self.locked_until(lock, now or utcnow(), breaks=False):
            raise ValueError(f"'{lock['title']}' is strict and on now: it can't be deleted until it's over, only "
                             "ended with an emergency pass in the app")
        self.conn.execute("DELETE FROM screen_locks WHERE id = ?", (lock_id,))
        self._changed()

    def _together(self, work: Callable[[], Any]) -> Any:
        """Changes to both parts of a lock: all of them, or none."""
        self.conn.execute("SAVEPOINT lock_parts")
        try:
            out = work()
        except BaseException:
            self.conn.execute("ROLLBACK TO lock_parts")
            self.conn.execute("RELEASE lock_parts")
            raise
        self.conn.execute("RELEASE lock_parts")
        return out

    def split(self, lock_id: int, device: str = "phone", now: datetime | None = None) -> dict:
        """A schedule in two parts: this one holds only on `device`, a copy of it only on the other, each then with
        its own strict, free time and way out (`update` on either). Any time, even while it's on: the copy holds
        just as this did, so nothing opens. Returns this part."""
        now = now or utcnow()
        lock = self.get(lock_id)
        if device not in DEVICES:
            raise ValueError(f"a part is on one of {', '.join(DEVICES)}")
        if lock.get("twin"):
            raise ValueError(f"'{lock['title']}' is already in two parts")
        if lock["days"] is None or lock.get("focus"):
            raise ValueError("only a weekly lock can be in two parts")
        other = DEVICES[1 - DEVICES.index(device)]
        columns = [r[1] for r in self.conn.execute("PRAGMA table_info(screen_locks)") if r[1] not in ("id", "twin")]

        def work() -> dict:
            cur = self.conn.execute(f"INSERT INTO screen_locks ({', '.join(columns)}) SELECT "
                                    f"{', '.join(columns)} FROM screen_locks WHERE id = ?", (lock_id,))
            self.conn.execute("UPDATE screen_locks SET device = ?, twin = ?, created_at = ? WHERE id = ?",
                              (other, lock_id, now.isoformat(), cur.lastrowid))
            self.conn.execute("UPDATE screen_locks SET device = ?, twin = ? WHERE id = ?",
                              (device, cur.lastrowid, lock_id))
            # The time it holds now is the same time for the copy: free time already used stays used.
            self.conn.execute("INSERT INTO screen_breaks (lock_id, window_start, minutes, at, reason) SELECT ?, "
                              "window_start, minutes, at, reason FROM screen_breaks WHERE lock_id = ?",
                              (cur.lastrowid, lock_id))
            return self.get(lock_id)

        lock = self._together(work)
        self._changed()
        return lock

    def join(self, lock_id: int, now: datetime | None = None, password: str | None = None) -> dict:
        """One lock again: this part holds on every device and the other goes, by the rules for deleting it (a
        strict part that's on stays until it's over)."""
        lock = self.get(lock_id)
        if not lock.get("twin"):
            return lock

        def work() -> dict:
            self.delete(lock["twin"], now, password, _alone=True)
            self.conn.execute("UPDATE screen_locks SET device = NULL, twin = NULL WHERE id = ?", (lock_id,))
            return self.get(lock_id)

        lock = self._together(work)
        self._changed()
        return lock

    def unlock(self, lock_id: int, reason: str, use_pass: bool = False, now: datetime | None = None,
               password: str | None = None) -> dict | None:
        """Ends a lock that's on now, early, with the user's reason: a one-off is gone, a schedule opens until this
        time's end and comes back next time. A strict lock takes an emergency pass too (`use_pass`); a pass offered
        for another lock isn't spent. Returns the schedule, or None for a one-off."""
        now = now or utcnow()
        lock = self.get(lock_id)
        reason = (reason or "").strip()
        if not reason:
            raise ValueError("unlocking early needs a reason")
        until = self.locked_until(lock, now)
        if until is None:
            raise ValueError(f"'{lock['title']}' isn't on now")
        if lock["sealed"]:
            raise ValueError(f"'{lock['title']}' is sealed: no pass ends it; it opens at {self._when(until, now)}")
        if lock["strict"]:
            if not use_pass:
                raise ValueError(f"'{lock['title']}' is strict: only an emergency pass, used in the app, ends it early")
            if self.passes(now)["left"] <= 0:
                raise ValueError(f"no emergency passes left this month ({PASSES} a month); '{lock['title']}' opens "
                                 f"at {self._when(until, now)}")
        self.guard(lock, now, password)
        self.conn.execute("INSERT INTO screen_unlocks (lock_id, title, reason, at, pass) VALUES (?, ?, ?, ?, ?)",
                          (lock_id, lock["title"], reason[:280], now.isoformat(), int(lock["strict"])))
        if lock["days"] is None:
            self.conn.execute("DELETE FROM screen_locks WHERE id = ?", (lock_id,))
            self._changed()
            return None
        self.conn.execute("UPDATE screen_locks SET open_until = ?, break_until = NULL WHERE id = ?",
                          (until.isoformat(), lock_id))
        self._changed()
        return self.get(lock_id)

    def unlocks(self, since: datetime) -> list[dict]:
        rows = self.conn.execute("SELECT * FROM screen_unlocks WHERE at >= ? ORDER BY id", (since.isoformat(),))
        return [{**dict(r), "pass": bool(r["pass"])} for r in rows]

    def passes(self, now: datetime | None = None) -> dict:
        """This month's emergency passes: how many are left, and the ones used (title, reason, when)."""
        now = now or utcnow()
        local = now.astimezone(self.tz)
        month = local.replace(day=1, hour=0, minute=0, second=0, microsecond=0)
        following = (month + timedelta(days=32)).replace(day=1)
        used = [u for u in self.unlocks(month.astimezone(timezone.utc)) if u["pass"]]
        return {"left": max(PASSES - len(used), 0), "month": PASSES,
                "renews": following.date().isoformat(),
                "used": [{"title": u["title"], "reason": u["reason"],
                          "at": self._local(datetime.fromisoformat(u["at"]))} for u in used]}

    # -- when ----------------------------------------------------------------

    @staticmethod
    def pieces(lock: dict) -> list[tuple[int, str, str]]:
        """A schedule's windows: painted, or worked out from its start, end and days."""
        if lock["days"] is None:
            return []
        return list(lock["windows"] or _legacy(lock["start_time"], lock["end_time"], lock["days"]))

    def _times(self, lock: dict, now: datetime, weeks: range) -> list[tuple[datetime, datetime]]:
        """The schedule's stretches in the weeks `weeks` away from now's (local wall-clock times, so a DST change
        keeps them where they are), in order."""
        today = now.astimezone(self.tz).date()
        monday = today - timedelta(days=today.weekday())

        def wall(week: int, minute: int) -> datetime:
            day = monday + timedelta(days=7 * week + minute // 1440)
            return datetime.combine(day, time(minute % 1440 // 60, minute % 60), self.tz)

        stretches = _stretches(self.pieces(lock))
        return sorted((wall(w, a), wall(w, a + length)) for w in weeks for a, length in stretches)

    def window(self, lock: dict, now: datetime) -> tuple[datetime, datetime] | None:
        """The time the lock covers now (UTC), whether or not it's on or was unlocked early; None outside it."""
        if lock["days"] is None:
            start, end = datetime.fromisoformat(lock["starts_at"]), datetime.fromisoformat(lock["ends_at"])
            return (start, end) if start <= now < end else None
        for start, end in self._times(lock, now, range(-1, 1)):
            if start <= now < end:
                return start.astimezone(timezone.utc), end.astimezone(timezone.utc)
        return None

    def locked_until(self, lock: dict, now: datetime, breaks: bool = True) -> datetime | None:
        """When the lock opens, if it's on now (UTC). A break out of its allowance opens it meanwhile, unless
        `breaks` is False: for what may change while it's on, a break still counts as on."""
        if not lock["enabled"] or (window := self.window(lock, now)) is None:
            return None
        if lock["open_until"] and datetime.fromisoformat(lock["open_until"]) >= window[1]:
            return None  # unlocked early this time
        if breaks and self.on_break(lock, now):
            return None
        return window[1]

    @staticmethod
    def on_break(lock: dict, now: datetime) -> datetime | None:
        """When the break from it ends, if one's going."""
        end = datetime.fromisoformat(lock["break_until"]) if lock.get("break_until") else None
        return end if end and now < end else None

    def next_start(self, lock: dict, now: datetime) -> datetime | None:
        """The next time it starts, after now (UTC); None for a one-off that has started or a schedule that's off."""
        if lock["days"] is None:
            start = datetime.fromisoformat(lock["starts_at"])
            return start if start > now else None
        if not lock["enabled"]:
            return None
        return next((start.astimezone(timezone.utc) for start, _ in self._times(lock, now, range(0, 2))
                     if start > now), None)

    # -- harder ways out, allowances ----------------------------------------------

    @staticmethod
    def _hash(password: str, salt: str) -> str:
        return hashlib.pbkdf2_hmac("sha256", password.encode(), bytes.fromhex(salt), 200_000).hex()

    def in_hours(self, rule: dict, now: datetime) -> bool:
        """Now is inside the rule's hours (the end before the start: overnight)."""
        local = now.astimezone(self.tz)
        minute, start, end = local.hour * 60 + local.minute, _clock(rule["start"]), _clock(rule["end"])
        return start <= minute < end if start < end else minute >= start or minute < end

    def guard(self, lock: dict, now: datetime | None = None, password: str | None = None) -> None:
        """A friend's password or set hours stand between the lock and any way out (ending it, turning it off,
        changing or deleting it); the other rules are asked on the device."""
        rule, now = lock.get("unlock_rule"), now or utcnow()
        if not rule:
            return
        if rule["how"] == "password":
            if not password:
                raise ValueError(f"'{lock['title']}' takes the password your friend set")
            if not hmac.compare_digest(self._hash(password, rule["salt"]), rule["hash"]):
                raise ValueError(f"That isn't the password for '{lock['title']}'")
        elif rule["how"] == "hours" and not self.in_hours(rule, now):
            raise ValueError(f"'{lock['title']}' can be ended or changed only between {rule['start']} and "
                             f"{rule['end']}")

    def set_unlock(self, lock_id: int, how: str | None, length: int | None = None, password: str | None = None,
                   start: str | None = None, end: str | None = None, current: str | None = None,
                   now: datetime | None = None) -> dict:
        """The lock's way out besides a reason (None: a reason is enough): "text" (type out `length` random
        characters), "restart" (the device restarted first), "password" (a friend's, typed by them), "hours" (only
        from `start` to `end`). Changing it goes through the old one's guard (`current`: the old password); while the
        lock holds, a rule can only be added where there was none."""
        now = now or utcnow()
        lock = self.get(lock_id)
        old = lock.get("unlock_rule")
        how = (how or "").strip() or None
        if how == "reason":
            how = None
        if how is not None and how not in UNLOCK_HOWS:
            raise ValueError(f"the way out is one of {', '.join(UNLOCK_HOWS)}, or none")
        rule: dict | None = None
        if how == "text":
            length = int(length or TEXT_USUAL)
            if not TEXT_SHORTEST <= length <= TEXT_LONGEST:
                raise ValueError(f"the text is {TEXT_SHORTEST} to {TEXT_LONGEST} characters")
            rule = {"how": how, "length": length}
        elif how == "restart":
            rule = {"how": how}
        elif how == "password":
            if password is None and old and old["how"] == "password":
                rule = old  # unchanged
            elif not password or len(password) < PASSWORD_SHORTEST:
                raise ValueError(f"a password has at least {PASSWORD_SHORTEST} characters")
            else:
                salt = secrets.token_hex(16)
                rule = {"how": how, "salt": salt, "hash": self._hash(password, salt)}
        elif how == "hours":
            start, end = check_time(start or ""), check_time(end or "")
            if start == end:
                raise ValueError("the hours start and end at different times")
            rule = {"how": how, "start": start, "end": end}
        if rule == old:
            return lock
        if old:
            if self.locked_until(lock, now, breaks=False):
                raise ValueError(f"'{lock['title']}' is on now: its way out can change once it's over")
            self.guard(lock, now, current)
        self.conn.execute("UPDATE screen_locks SET unlock_rule = ? WHERE id = ?",
                          (json.dumps(rule) if rule else None, lock_id))
        self._changed()
        return self.get(lock_id)

    def set_extras(self, lock_id: int, warn: int | None = None, allowance: int | None = None,
                   break_minutes: int | None = None) -> dict:
        """A new lock's heads-up, allowance and break length (minutes, 0 or None: none), as it's made (later:
        `update`)."""
        values = []
        for key, value, longest in (("warn", warn, WARN_LONGEST), ("allowance", allowance, ALLOWANCE_LONGEST),
                                    ("break_minutes", break_minutes, BREAK_LONGEST)):
            value = int(value or 0) or None
            if value is not None and not 1 <= value <= longest:
                raise ValueError(f"{key} is 1 to {longest} minutes, or 0 for none")
            values.append(value)
        self.conn.execute("UPDATE screen_locks SET warn = ?, allowance = ?, break_minutes = ? WHERE id = ?",
                          (*values, lock_id))
        self._changed()
        return self.get(lock_id)

    def unlock_json(self, lock: dict, now: datetime) -> dict | None:
        """The way out as the devices see it (never the password's hash)."""
        rule = lock.get("unlock_rule")
        if not rule:
            return None
        if rule["how"] == "password":
            return {"how": "password"}
        if rule["how"] == "hours":
            return {**rule, "open": self.in_hours(rule, now)}
        return dict(rule)

    def allowance_left(self, lock: dict, now: datetime) -> int | None:
        """Minutes of breaks left this time it holds (the next time, when it isn't on); None without an allowance."""
        if not lock.get("allowance"):
            return None
        window = self.window(lock, now)
        if window is None:
            return lock["allowance"]
        used = self.conn.execute("SELECT COALESCE(SUM(minutes), 0) FROM screen_breaks WHERE lock_id = ? AND "
                                 "window_start = ?", (lock["id"], window[0].isoformat())).fetchone()[0]
        return max(lock["allowance"] - used, 0)

    def breaks_left(self, lock: dict, now: datetime) -> int | None:
        """Breaks left this time, for a lock whose allowance comes as breaks of `break_minutes`; else None."""
        size = lock.get("break_minutes")
        left = self.allowance_left(lock, now)
        return None if not size or left is None else left // size

    def take_break(self, lock_id: int, minutes: int, now: datetime | None = None, reason: str | None = None) -> dict:
        """A break from a lock that's on, out of its allowance: open for `minutes` (to its end at most). 0 ends the
        break going, and gives back the whole minutes it didn't use. A lock with `break_minutes` takes only breaks of
        that length, each with a `reason`, and a break ended early gives nothing back (it was one of so many)."""
        now = (now or utcnow()).replace(microsecond=0)
        lock = self.get(lock_id)
        minutes = int(minutes)
        if minutes == 0:
            end = self.on_break(lock, now)
            if end is None:
                return lock
            unused = 0 if lock.get("break_minutes") else int((end - now).total_seconds() // 60)
            row = self.conn.execute("SELECT id, minutes FROM screen_breaks WHERE lock_id = ? ORDER BY id DESC LIMIT 1",
                                    (lock_id,)).fetchone()
            if row and unused:
                self.conn.execute("UPDATE screen_breaks SET minutes = ? WHERE id = ?",
                                  (max(row["minutes"] - unused, 0), row["id"]))
            self.conn.execute("UPDATE screen_locks SET break_until = NULL WHERE id = ?", (lock_id,))
            self._changed()
            return self.get(lock_id)
        if not lock.get("allowance"):
            raise ValueError(f"'{lock['title']}' has no allowance")
        if self.on_break(lock, now):
            raise ValueError(f"'{lock['title']}' is already open for a break")
        until = self.locked_until(lock, now)
        if until is None:
            raise ValueError(f"'{lock['title']}' isn't on now")
        reason = (reason or "").strip() or None
        if size := lock.get("break_minutes"):
            if minutes != size:
                raise ValueError(f"'{lock['title']}' takes breaks of {size} min")
            if not reason:
                raise ValueError(f"a break from '{lock['title']}' needs a reason")
        left = self.allowance_left(lock, now) or 0
        if not 1 <= minutes <= left:
            raise ValueError(f"{left} min of '{lock['title']}' allowance left this time" if left
                             else f"'{lock['title']}' has no allowance left this time")
        window = self.window(lock, now)
        end = min(now + timedelta(minutes=minutes), until)
        self.conn.execute("INSERT INTO screen_breaks (lock_id, window_start, minutes, at, reason) VALUES "
                          "(?, ?, ?, ?, ?)", (lock_id, window[0].isoformat(), minutes, now.isoformat(), reason))
        self.conn.execute("UPDATE screen_locks SET break_until = ? WHERE id = ?", (end.isoformat(), lock_id))
        self._changed()
        return self.get(lock_id)

    def spend(self, lock_id: int, minutes: int, now: datetime | None = None) -> dict:
        """Free time used: a device let the lock's apps and sites open while its allowance lasted, and this many
        minutes of them were used (at most what's left). Nothing opens or closes here: each device counts its own
        and holds the lock once it's used up; this keeps `allowance_left` right for the others and for Coach."""
        now = (now or utcnow()).replace(microsecond=0)
        lock = self.get(lock_id)
        if not lock.get("allowance"):
            raise ValueError(f"'{lock['title']}' has no allowance")
        if lock.get("break_minutes"):
            raise ValueError(f"'{lock['title']}' gives breaks with a reason, not free time")
        if self.locked_until(lock, now, breaks=False) is None:
            raise ValueError(f"'{lock['title']}' isn't on now")
        minutes = min(int(minutes), self.allowance_left(lock, now) or 0)
        if minutes > 0:
            self.conn.execute("INSERT INTO screen_breaks (lock_id, window_start, minutes, at) VALUES (?, ?, ?, ?)",
                              (lock_id, self.window(lock, now)[0].isoformat(), minutes, now.isoformat()))
        return self.get(lock_id)

    def on_phone(self, lock: dict) -> bool:
        """Whether the lock holds anything on the phone: not the Mac's part of a lock in two, nor one whose list is
        one the phone said it has nothing picked for (the Mac's)."""
        if lock.get("device") == "mac":
            return False
        if not lock.get("list_id"):
            return True
        row = self.conn.execute("SELECT phone FROM screen_lists WHERE id = ?", (lock["list_id"],)).fetchone()
        return row is None or row["phone"] is None or bool(row["phone"])

    # -- limits ----------------------------------------------------------------

    def _limit_row(self, row) -> dict:
        limit = dict(row)
        limit["days"] = json.loads(limit["days"])
        limit["enabled"], limit["strict"] = bool(limit["enabled"]), bool(limit["strict"])
        return limit

    def _today(self, now: datetime) -> str:
        return now.astimezone(self.tz).date().isoformat()

    def limits(self) -> list[dict]:
        return [self._limit_row(r) for r in self.conn.execute("SELECT * FROM screen_limits ORDER BY id")]

    def get_limit(self, limit_id: int) -> dict:
        row = self.conn.execute("SELECT * FROM screen_limits WHERE id = ?", (limit_id,)).fetchone()
        if row is None:
            raise ValueError(f"no limit {limit_id}")
        return self._limit_row(row)

    @staticmethod
    def _limit_minutes(minutes) -> int:
        minutes = int(minutes)
        if not LIMIT_SHORTEST <= minutes <= LIMIT_LONGEST:
            raise ValueError(f"a limit is {LIMIT_SHORTEST} minutes to {LIMIT_LONGEST // 60} hours a day")
        return minutes

    def counts_today(self, limit: dict, now: datetime) -> bool:
        return limit["enabled"] and (not limit["days"] or now.astimezone(self.tz).isoweekday() in limit["days"])

    def reached(self, limit: dict, now: datetime) -> bool:
        """Reached today and holding: its apps are locked until midnight."""
        today = self._today(now)
        return self.counts_today(limit, now) and limit["reached_on"] == today and limit["open_on"] != today

    def add_limit(self, title: str, minutes: int, days: list[int] | None = None, strict: bool = False,
                  now: datetime | None = None, list_id: int | None = None) -> dict:
        cur = self.conn.execute(
            "INSERT INTO screen_limits (title, minutes, days, strict, list_id, created_at) VALUES (?, ?, ?, ?, ?, ?)",
            (_title(title), self._limit_minutes(minutes), json.dumps(check_days(days or [])), int(strict),
             self._list_id(list_id), (now or utcnow()).isoformat()))
        self._changed()
        return self.get_limit(cur.lastrowid)

    def update_limit(self, limit_id: int, now: datetime | None = None, reached_needs_reason: bool = False,
                     **changes) -> dict:
        """Its title, minutes, days, enabled or strict. A strict limit reached today can't be loosened (more minutes,
        off, not today, not strict) until tomorrow: that's ending it early, with an emergency pass. With
        `reached_needs_reason` (an agent's change) no limit reached today can be loosened: that's `end_limit`, with
        the user's reason."""
        now = now or utcnow()
        limit = self.get_limit(limit_id)
        changes = {k: v for k, v in changes.items() if v is not None}
        if "minutes" in changes:
            changes["minutes"] = self._limit_minutes(changes["minutes"])
        if "days" in changes:
            changes["days"] = check_days(changes["days"])
        if "list_id" in changes:
            changes["list_id"] = self._list_id(changes["list_id"] or None)
        after = {**limit, **changes}
        looser = (after["minutes"] > limit["minutes"] or not after["enabled"]
                  or (limit["strict"] and not after["strict"]) or not self.counts_today(after, now)
                  or after["list_id"] != limit["list_id"])
        if limit["strict"] and self.reached(limit, now) and looser:
            raise ValueError(f"'{limit['title']}' is strict and reached today: it can be loosened from tomorrow, or "
                             "ended for today with an emergency pass")
        if reached_needs_reason and self.reached(limit, now) and looser:
            raise ValueError(f"'{limit['title']}' is reached today: loosening it now would open its apps. Use "
                             "end_limit, with the user's reason, or change it from tomorrow")
        self.conn.execute(
            "UPDATE screen_limits SET title = ?, minutes = ?, days = ?, enabled = ?, strict = ?, list_id = ? "
            "WHERE id = ?",
            (_title(after["title"]), after["minutes"], json.dumps(after["days"]), int(bool(after["enabled"])),
             int(bool(after["strict"])), after["list_id"], limit_id))
        self._changed()
        return self.get_limit(limit_id)

    def delete_limit(self, limit_id: int, now: datetime | None = None) -> None:
        limit = self.get_limit(limit_id)
        if limit["strict"] and self.reached(limit, now or utcnow()):
            raise ValueError(f"'{limit['title']}' is strict and reached today: it can be deleted tomorrow")
        self.conn.execute("DELETE FROM screen_limits WHERE id = ?", (limit_id,))
        self._changed()

    def limit_reached(self, limit_id: int, day: str, at: datetime | None) -> None:
        """The phone says the limit was reached on `day` (local), at `at`."""
        limit = self.get_limit(limit_id)
        if limit["reached_on"] and limit["reached_on"] >= day:
            return
        self.conn.execute("UPDATE screen_limits SET reached_on = ?, reached_at = ? WHERE id = ?",
                          (day, at.astimezone(timezone.utc).isoformat() if at else None, limit_id))

    def unlock_limit(self, limit_id: int, reason: str, use_pass: bool = False, now: datetime | None = None) -> dict:
        """Ends a limit reached today, until midnight, with the user's reason (and a pass if it's strict)."""
        now = now or utcnow()
        limit = self.get_limit(limit_id)
        reason = (reason or "").strip()
        if not reason:
            raise ValueError("ending a limit early needs a reason")
        if not self.reached(limit, now):
            raise ValueError(f"'{limit['title']}' isn't reached today")
        if limit["strict"]:
            if not use_pass:
                raise ValueError(f"'{limit['title']}' is strict: only an emergency pass, used in the app, ends it early")
            if self.passes(now)["left"] <= 0:
                raise ValueError(f"no emergency passes left this month ({PASSES} a month); '{limit['title']}' opens "
                                 "at midnight")
        self.conn.execute(
            "INSERT INTO screen_unlocks (lock_id, limit_id, title, reason, at, pass) VALUES (0, ?, ?, ?, ?, ?)",
            (limit_id, limit["title"], reason[:280], now.isoformat(), int(limit["strict"])))
        self.conn.execute("UPDATE screen_limits SET open_on = ? WHERE id = ?", (self._today(now), limit_id))
        self._changed()
        return self.get_limit(limit_id)

    def limit_summary(self, limit: dict) -> str:
        """'30 min a day', '1 h 30 min on Mon–Fri'."""
        h, m = divmod(limit["minutes"], 60)
        amount = " ".join(p for p in (f"{h} h" if h else "", f"{m} min" if m else "") if p)
        return f"{amount} a day" if not limit["days"] else f"{amount} on {days_text(limit['days'])}"

    def limit_json(self, limit: dict, now: datetime | None = None) -> dict:
        now = now or utcnow()
        today = self._today(now)
        reached_today = limit["reached_on"] == today and self.counts_today(limit, now)
        return {"id": limit["id"], "title": limit["title"], "minutes": limit["minutes"], "days": limit["days"],
                "enabled": limit["enabled"], "strict": limit["strict"],
                "reached": self._local(datetime.fromisoformat(limit["reached_at"]))
                if reached_today and limit["reached_at"] else None,
                "reached_today": reached_today, "open_today": limit["open_on"] == today,
                "summary": self.limit_summary(limit), "list": limit["list_id"]}

    def limit_line(self, limit: dict, now: datetime) -> str:
        """'[2] Social · 30 min a day · strict · reached at 14:20, locked until midnight', for the agents."""
        text = f"[{limit['id']}] {limit['title']} · {self.limit_summary(limit)}" + (" · strict" if limit["strict"] else "")
        j = self.limit_json(limit, now)
        if not limit["enabled"]:
            text += " · off"
        elif j["reached_today"]:
            at = f" at {datetime.fromisoformat(limit['reached_at']).astimezone(self.tz):%H:%M}" if limit["reached_at"] else ""
            text += f" · reached{at}" + (", ended early for today" if j["open_today"] else ", locked until midnight")
        elif not self.counts_today(limit, now):
            text += " · not today"
        return text

    # -- lists ---------------------------------------------------------------

    def _list_row(self, row) -> dict:
        return {"id": row["id"], "name": row["name"], "mac": json.loads(row["mac"]), "only": bool(row["only"]),
                "phone": None if row["phone"] is None else bool(row["phone"])}

    def lists(self) -> list[dict]:
        return [self._list_row(r) for r in self.conn.execute("SELECT * FROM screen_lists ORDER BY id")]

    def get_list(self, list_id: int) -> dict:
        row = self.conn.execute("SELECT * FROM screen_lists WHERE id = ?", (list_id,)).fetchone()
        if row is None:
            raise ValueError(f"no list {list_id}")
        return self._list_row(row)

    def _list_id(self, list_id: int | None) -> int | None:
        """A list that exists, or None."""
        if list_id is None:
            return None
        return self.get_list(int(list_id))["id"]

    @staticmethod
    def _mac(entries: list[str] | None) -> list[str]:
        """The Mac's bundle IDs and "site:" entries: trimmed, each once, in order."""
        out: list[str] = []
        for entry in entries or []:
            entry = str(entry).strip()[:200]
            if entry and entry not in out:
                out.append(entry)
        if len(out) > LIST_MOST:
            raise ValueError(f"a list holds at most {LIST_MOST} Mac apps and sites")
        return out

    def _list_holding(self, list_id: int, now: datetime, strict: bool = False) -> str | None:
        """The lock or limit using the list that holds now (with strict, only a strict one: its apps can't loosen
        until it's over)."""
        for lock in self.all(now):
            if lock["list_id"] == list_id and (lock["strict"] or not strict) and self.locked_until(lock, now, breaks=False):
                return lock["title"]
        for limit in self.limits():
            if limit["list_id"] == list_id and (limit["strict"] or not strict) and self.reached(limit, now):
                return limit["title"]
        return None

    def add_list(self, name: str, mac: list[str] | None = None, now: datetime | None = None,
                 only: bool = False) -> dict:
        cur = self.conn.execute("INSERT INTO screen_lists (name, mac, only, created_at) VALUES (?, ?, ?, ?)",
                                (_title(name), json.dumps(self._mac(mac)), int(only), (now or utcnow()).isoformat()))
        self._changed()
        return self.get_list(cur.lastrowid)

    def update_list(self, list_id: int, name: str | None = None, mac: list[str] | None = None,
                    now: datetime | None = None, only: bool | None = None, phone: bool | None = None) -> dict:
        """Its name, or its Mac apps. Taking apps out while a strict lock or limit using it holds is refused: that
        would be unlocking it early, which takes a pass. Any other lock can be unlocked with a reason, so its list
        can change while it's on (2026-11-23). Adding is fine any time. An `only` list is the other way round: what's
        on it stays open, so adding to it (or turning `only` off) is what loosens it. `phone`: whether the phone
        picked apps for it, which only the phone knows (a lock on a list without is the Mac's: no Live Activity)."""
        now = now or utcnow()
        current = self.get_list(list_id)
        if phone is not None and bool(phone) != current["phone"]:
            self.conn.execute("UPDATE screen_lists SET phone = ? WHERE id = ?", (int(phone), list_id))
            if name is None and mac is None and only is None:
                self._changed()  # the Live Activities look again
                return self.get_list(list_id)
        elif name is None and mac is None and only is None:
            return current
        entries = current["mac"] if mac is None else self._mac(mac)
        only = current["only"] if only is None else bool(only)
        added, taken = set(entries) - set(current["mac"]), set(current["mac"]) - set(entries)
        loosens = (current["only"] and not only) or (added if only else taken)
        if loosens and (holding := self._list_holding(list_id, now, strict=True)):
            raise ValueError(f"'{holding}' is strict, uses {current['name']} and holds now: " +
                             ("nothing more can stay open until it's over" if current["only"] or only
                              else "apps can be added to it, and taken out once it's over"))
        self.conn.execute("UPDATE screen_lists SET name = ?, mac = ?, only = ? WHERE id = ?",
                          (_title(name if name is not None else current["name"]), json.dumps(entries), int(only),
                           list_id))
        self._changed()
        return self.get_list(list_id)

    def delete_list(self, list_id: int, now: datetime | None = None) -> None:
        """Gone; the locks, limits and rations that used it go back to each device's own pick."""
        current = self.get_list(list_id)
        if holding := self._list_holding(list_id, now or utcnow()):
            raise ValueError(f"'{holding}' uses {current['name']} and holds now: delete it once that's over")
        for table in ("screen_locks", "screen_limits", "screen_rations"):
            self.conn.execute(f"UPDATE {table} SET list_id = NULL WHERE list_id = ?", (list_id,))
        self.conn.execute("DELETE FROM screen_lists WHERE id = ?", (list_id,))
        self._changed()

    # -- rations: so many opens a day ---------------------------------------------

    def _ration_row(self, row) -> dict:
        ration = dict(row)
        ration["enabled"] = bool(ration["enabled"])
        return ration

    def rations(self) -> list[dict]:
        return [self._ration_row(r) for r in self.conn.execute("SELECT * FROM screen_rations ORDER BY id")]

    def get_ration(self, ration_id: int) -> dict:
        row = self.conn.execute("SELECT * FROM screen_rations WHERE id = ?", (ration_id,)).fetchone()
        if row is None:
            raise ValueError(f"no ration {ration_id}")
        return self._ration_row(row)

    @staticmethod
    def _opens(opens) -> int:
        opens = int(opens)
        if not 1 <= opens <= OPENS_MOST:
            raise ValueError(f"a ration is 1 to {OPENS_MOST} opens a day")
        return opens

    @staticmethod
    def _gap(gap) -> int:
        gap = int(gap)
        if not GAP_SHORTEST <= gap <= GAP_LONGEST:
            raise ValueError(f"an open ends {GAP_SHORTEST} to {GAP_LONGEST} minutes after the app is closed")
        return gap

    def add_ration(self, title: str, opens: int, gap: int = GAP_USUAL, list_id: int | None = None,
                   now: datetime | None = None) -> dict:
        cur = self.conn.execute(
            "INSERT INTO screen_rations (title, opens, gap, list_id, created_at) VALUES (?, ?, ?, ?, ?)",
            (_title(title), self._opens(opens), self._gap(gap), self._list_id(list_id), (now or utcnow()).isoformat()))
        self._changed()
        return self.get_ration(cur.lastrowid)

    def update_ration(self, ration_id: int, **changes) -> dict:
        """Its title, opens a day, gap, list (0: none) or enabled."""
        ration = self.get_ration(ration_id)
        changes = {k: v for k, v in changes.items() if v is not None}
        if "opens" in changes:
            changes["opens"] = self._opens(changes["opens"])
        if "gap" in changes:
            changes["gap"] = self._gap(changes["gap"])
        if "list_id" in changes:
            changes["list_id"] = self._list_id(changes["list_id"] or None)
        after = {**ration, **changes}
        self.conn.execute(
            "UPDATE screen_rations SET title = ?, opens = ?, gap = ?, list_id = ?, enabled = ? WHERE id = ?",
            (_title(after["title"]), after["opens"], after["gap"], after["list_id"], int(bool(after["enabled"])),
             ration_id))
        self._changed()
        return self.get_ration(ration_id)

    def delete_ration(self, ration_id: int) -> None:
        self.get_ration(ration_id)
        self.conn.execute("DELETE FROM screen_rations WHERE id = ?", (ration_id,))
        self.conn.execute("DELETE FROM screen_opens WHERE ration_id = ?", (ration_id,))
        self._changed()

    def opens_on(self, ration_id: int, day: str) -> list[dict]:
        rows = self.conn.execute("SELECT * FROM screen_opens WHERE ration_id = ? AND date = ? ORDER BY at",
                                 (ration_id, day))
        return [dict(r) for r in rows]

    def open_ration(self, ration_id: int, key: str, device: str, at: datetime | None = None, granted: bool = False,
                    now: datetime | None = None) -> dict:
        """One of today's opens, spent on `device`. `key` is the device's, so sending it again changes nothing.
        `granted`: the device already let it open (the phone counts offline, from what it last knew), so it's kept
        even past the day's opens; otherwise none left is refused."""
        now = now or utcnow()
        ration = self.get_ration(ration_id)
        key = (key or "").strip()[:80]
        if not key:
            raise ValueError("an open needs the device's key")
        if self.conn.execute("SELECT 1 FROM screen_opens WHERE key = ?", (key,)).fetchone():
            return ration
        at = min(at or now, now)
        day = at.astimezone(self.tz).date().isoformat()
        if not granted:
            if not ration["enabled"]:
                raise ValueError(f"'{ration['title']}' is off: its apps are open anyway")
            if len(self.opens_on(ration_id, day)) >= ration["opens"]:
                raise ValueError(f"no opens of '{ration['title']}' left today; they come back at midnight")
        self.conn.execute("INSERT INTO screen_opens (ration_id, key, device, date, at) VALUES (?, ?, ?, ?, ?)",
                          (ration_id, key, (device or "phone")[:20], day, at.astimezone(timezone.utc).isoformat()))
        self.conn.execute("DELETE FROM screen_opens WHERE date < ?",
                          ((now - timedelta(days=30)).astimezone(self.tz).date().isoformat(),))
        self._changed()
        return ration

    def ration_summary(self, ration: dict) -> str:
        """'3 opens a day'."""
        return f"{ration['opens']} open{'' if ration['opens'] == 1 else 's'} a day"

    def ration_json(self, ration: dict, now: datetime | None = None) -> dict:
        now = now or utcnow()
        opened = self.opens_on(ration["id"], self._today(now))
        return {"id": ration["id"], "title": ration["title"], "opens": ration["opens"], "gap": ration["gap"],
                "list": ration["list_id"], "enabled": ration["enabled"], "used_today": len(opened),
                "left_today": max(ration["opens"] - len(opened), 0),
                "opened": [{"at": self._local(datetime.fromisoformat(o["at"])), "device": o["device"]} for o in opened],
                "summary": self.ration_summary(ration)}

    def ration_line(self, ration: dict, now: datetime) -> str:
        """'[1] Telegram · 3 opens a day · 1 left today', for the agents."""
        j = self.ration_json(ration, now)
        text = f"[{ration['id']}] {ration['title']} · {j['summary']}"
        return text + (" · off" if not ration["enabled"] else f" · {j['left_today']} left today")

    # -- usage: estimates from the phone -------------------------------------

    def record_usage(self, days: list[tuple[str, int]], now: datetime | None = None) -> None:
        """At least `minutes` of screen time on each local date; a day only goes up (the phone counts in steps)."""
        now = now or utcnow()
        today = now.astimezone(self.tz).date()
        for day, minutes in days:
            d = date.fromisoformat(day)
            if not today - USAGE_KEPT <= d <= today + timedelta(days=1):
                raise ValueError(f"{day} is out of range")
            self.conn.execute(
                "INSERT INTO screen_days (date, minutes, updated_at) VALUES (?, ?, ?) ON CONFLICT(date) DO UPDATE "
                "SET minutes = MAX(minutes, excluded.minutes), updated_at = excluded.updated_at",
                (d.isoformat(), max(0, min(int(minutes), 24 * 60)), now.isoformat()))

    def usage(self, since: date, until: date | None = None) -> list[dict]:
        rows = self.conn.execute("SELECT * FROM screen_days WHERE date >= ? AND date <= ? ORDER BY date",
                                 (since.isoformat(), (until or date.max).isoformat()))
        return [{"date": r["date"], "minutes": r["minutes"], "updated_at": self._local(datetime.fromisoformat(r["updated_at"]))}
                for r in rows]

    def usage_text(self, now: datetime, days: int = 14) -> str:
        """The last `days` days of screen time, for the agents: at least so much a day, the usual and today so far."""
        today = now.astimezone(self.tz).date()
        rows = self.usage(today - timedelta(days=days), today)
        if not rows:
            return ("No screen time from the phone yet (it sends it once Screen Time is allowed and the Screen tab "
                    "has been opened).")
        past = [r for r in rows if r["date"] < today.isoformat()]

        def hm(m: int) -> str:
            return f"{m // 60} h {m % 60:02d} min" if m >= 60 else f"{m} min"

        lines = ["Screen time from the phone, at least (counted in 15-minute steps, so the real time is up to 15 "
                 "minutes more):"]
        if past:
            lines.append(f"- Usual (average of {len(past)} days): {hm(round(sum(r['minutes'] for r in past) / len(past)))}")
        lines += [f"- {date.fromisoformat(r['date']):%a %d %b}: {hm(r['minutes'])}"
                  + (" so far" if r["date"] == today.isoformat() else "") for r in rows[::-1]]
        return "\n".join(lines)

    # -- the phone -----------------------------------------------------------

    def device(self) -> dict:
        """What the phone last said: whether Aide may use Screen Time, and how many apps stay open in a lock."""
        row = self.conn.execute("SELECT value FROM settings WHERE key = 'screen_time'").fetchone()
        return json.loads(row["value"]) if row else {"authorized": False, "allowed_apps": 0, "at": None}

    def set_device(self, authorized: bool, allowed_apps: int, now: datetime | None = None) -> dict:
        value = {"authorized": authorized, "allowed_apps": allowed_apps, "at": (now or utcnow()).isoformat()}
        self.conn.execute("INSERT INTO settings (key, value) VALUES ('screen_time', ?) "
                          "ON CONFLICT(key) DO UPDATE SET value = excluded.value", (json.dumps(value),))
        return value

    # -- shapes --------------------------------------------------------------

    def _local(self, dt: datetime | None) -> str | None:
        return dt.astimezone(self.tz).replace(microsecond=0).isoformat() if dt else None

    def _when(self, dt: datetime, now: datetime) -> str:
        local, today = dt.astimezone(self.tz), now.astimezone(self.tz).date()
        if local.date() == today:
            return f"{local:%H:%M}"
        if local.date() == today + timedelta(days=1):
            return f"{local:%H:%M} tomorrow"
        return f"{local:%a %d %b %H:%M}"

    def summary(self, lock: dict, now: datetime) -> str:
        """'Every day 22:30–07:00', or 'From 15:10 to 16:10'."""
        if lock["days"] is not None and lock["windows"]:
            return self._windows_text(lock)
        if lock["days"] is not None:
            days = days_text(lock["days"])
            return f"{days[:1].upper()}{days[1:]} {lock['start_time']}–{lock['end_time']}"
        start, end = datetime.fromisoformat(lock["starts_at"]), datetime.fromisoformat(lock["ends_at"])
        return f"From {self._when(start, now)} to {self._when(end, now)}"

    @staticmethod
    def _windows_text(lock: dict) -> str:
        """'Mon–Fri 09:00–12:00, Tue 14:00–18:00': the painted stretches, same times together."""
        groups: dict[tuple[int, int], list[int]] = {}
        for start, length in _stretches(lock["windows"]):
            groups.setdefault((start % 1440, length), []).append(start // 1440 + 1)
        parts = []
        for (start, length), days in sorted(groups.items(), key=lambda g: (min(g[1]), g[0][0])):
            if length < 1440:
                days = days_text(sorted(set(days)) if len(set(days)) < 7 else [])
                parts.append(f"{days} {_hhmm(start)}–{_hhmm((start + length) % 1440)}")
            else:
                for day in days:
                    end = (day - 1) * 1440 + start + length
                    parts.append(f"{DAY_NAMES[day - 1]} {_hhmm(start)} – {DAY_NAMES[end // 1440 % 7]} "
                                 f"{_hhmm(end % 1440)}")
        text = ", ".join(parts)
        return text[:1].upper() + text[1:]

    def as_json(self, lock: dict, now: datetime | None = None) -> dict:
        now = now or utcnow()
        until = self.locked_until(lock, now)
        window = self.window(lock, now)
        opened = window is not None and until is None and lock["enabled"]
        on_break = self.on_break(lock, now) if opened else None
        return {"id": lock["id"], "title": lock["title"], "once": lock["days"] is None,
                "start": lock["start_time"], "end": lock["end_time"], "days": lock["days"],
                "windows": [{"day": d, "start": a, "end": b} for d, a, b in self.pieces(lock)]
                if lock["days"] is not None else None,
                "starts_at": self._local(datetime.fromisoformat(lock["starts_at"])) if lock["starts_at"] else None,
                "ends_at": self._local(datetime.fromisoformat(lock["ends_at"])) if lock["ends_at"] else None,
                "enabled": lock["enabled"], "strict": lock["strict"], "sealed": lock["sealed"],
                "agent": lock["agent"],
                "locked": until is not None, "until": self._local(until),
                "open_until": self._local(on_break or window[1]) if opened else None,
                "next": self._local(self.next_start(lock, now)), "summary": self.summary(lock, now),
                "focus": lock.get("focus"), "list": lock.get("list_id"), "color": lock.get("color"),
                "unlock": self.unlock_json(lock, now), "warn": lock.get("warn"),
                "allowance": lock.get("allowance"), "allowance_left": self.allowance_left(lock, now),
                "break_minutes": lock.get("break_minutes"), "breaks_left": self.breaks_left(lock, now),
                "break_until": self._local(on_break),
                "device": lock.get("device"), "twin": lock.get("twin")}

    def line(self, lock: dict, now: datetime) -> str:
        """'[3] Bedtime · every day 22:30–07:00 · on now, until 07:00 · set by Coach', for the agents."""
        text = f"[{lock['id']}] {lock['title']} · {self.summary(lock, now)}"
        if device := lock.get("device"):
            text += f" · {PART_NAMES[device]} part only (the {PART_NAMES[DEVICES[1 - DEVICES.index(device)]]}'s is " \
                    f"[{lock['twin']}])"
        text += " · sealed" if lock["sealed"] else " · strict" if lock["strict"] else ""
        if rule := lock.get("unlock_rule"):
            text += {"text": " · ends early only by typing out a long text", "restart": " · ends early only after a "
                     "restart", "password": " · ends early only with a friend's password",
                     "hours": f" · ends early or changes only {rule.get('start')}–{rule.get('end')}"}[rule["how"]]
        if (size := lock.get("break_minutes")) and lock.get("allowance"):
            text += (f" · {lock['allowance'] // size} breaks of {size} min each time, each with a reason "
                     f"({self.breaks_left(lock, now)} left)")
        elif lock.get("allowance"):
            text += f" · {lock['allowance']} min of free time each time (its apps stay open until it's used)"
        if until := self.locked_until(lock, now):
            text += f" · on now, until {self._when(until, now)}"
        elif not lock["enabled"]:
            text += " · off"
        elif self.window(lock, now):
            text += " · unlocked early this time"
        elif start := self.next_start(lock, now):
            text += f" · next {self._when(start, now)}"
        who = shown(lock["agent"]).name if lock["agent"] in AGENTS else "the user"
        return text + f" · set by {who}"

    def coach_line(self, now: datetime | None = None) -> str:
        """Coach's line over the phone's Screen half (no model call): what holds now or comes next (a lock on, limits
        used up, a lock starting within 12 hours, today's limits), then the week's screen time against the week
        before when the phone's estimates show a clear change. The report under it has the day's numbers."""
        now = now or utcnow()
        every, every_limit = self.all(now), self.limits()
        locks = [lock for lock in every if lock["enabled"]]
        limits = [limit for limit in every_limit if limit["enabled"]]
        device = self.device()
        if (locks or limits) and device["at"] and not device["authorized"]:
            return "Screen Time isn't allowed on the phone, so locks and limits can't hold. Allow it in Locks and limits."
        if not every and not every_limit:
            out = "No locks or limits yet. Ask me for a bedtime lock, or give the apps that eat your time a daily limit."
        elif not locks and not limits:
            off = list(dict.fromkeys(x["title"] for x in every + every_limit))  # a lock in two parts, once
            names = " and ".join(off) if len(off) <= 2 else ", ".join(off[:-1]) + f" and {off[-1]}"
            out = f"{names} {'is' if len(off) == 1 else 'are'} switched off, so nothing locks for now."
        elif on := next(((lock, until) for lock in locks if (until := self.locked_until(lock, now))), None):
            lock, until = on
            parts = [x for x in locks if x["id"] in (lock["id"], lock.get("twin")) and self.locked_until(x, now)]
            strict = [x for x in parts if x["strict"]]
            if len(parts) == 1 and lock.get("device"):  # a lock in two parts, only this one on
                out = f"{lock['title']} holds on the {PART_NAMES[lock['device']]} until {self._when(until, now)}."
            else:
                out = f"{lock['title']} is on until {self._when(until, now)}."
            if len(strict) == 1 and len(parts) == 2:
                out += f" It's strict on the {PART_NAMES[strict[0]['device']]}: only an emergency pass ends it early there."
            elif strict:
                out += " It's strict: only an emergency pass ends it early."
        elif used := [limit["title"] for limit in limits if self.reached(limit, now)]:
            names = " and ".join(used) if len(used) <= 2 else ", ".join(used[:-1]) + f" and {used[-1]}"
            out = f"{names} {'is' if len(used) == 1 else 'are'} used up for today; " + \
                f"{'it opens' if len(used) == 1 else 'they open'} again at midnight."
        elif soon := min(((start, lock) for lock in locks if (start := self.next_start(lock, now))
                          and start - now <= timedelta(hours=12)), key=lambda p: p[0], default=None):
            start, lock = soon
            out = f"{lock['title']} starts at {self._when(start, now)}."
        elif today := [limit for limit in limits if self.counts_today(limit, now)]:
            out = "Today's limits: " + "; ".join(f"{limit['title']}, {self.limit_summary(limit).removesuffix(' a day')}"
                                                 for limit in today) + "."
        else:
            out = "No lock or limit today."
        return out + self._week_change(now)

    def _week_change(self, now: datetime) -> str:
        """' This week's about 40 min a day more than the week before.', from the last 7 full days against the 7
        before (each with at least 4 days sent), when they differ by 15 minutes a day or more; else ''."""
        today = now.astimezone(self.tz).date()
        rows = {r["date"]: r["minutes"] for r in self.usage(today - timedelta(days=14), today - timedelta(days=1))}
        weeks = [[m for d, m in rows.items() if (today - date.fromisoformat(d)).days <= 7],
                 [m for d, m in rows.items() if (today - date.fromisoformat(d)).days > 7]]
        if any(len(w) < 4 for w in weeks):
            return ""
        diff = round(sum(weeks[0]) / len(weeks[0]) - sum(weeks[1]) / len(weeks[1]))
        if abs(diff) < 15:
            return ""
        h, m = divmod(abs(diff), 60)
        amount = f"{h}h{m:02d}" if h else f"{m} min"
        return f" This week's about {amount} a day {'more' if diff > 0 else 'less'} than the week before."
