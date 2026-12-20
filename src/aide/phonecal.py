"""The calendars only the iPhone has (#95): Birthdays (built from Contacts), subscribed and holiday calendars, a
Google account added on the phone. They aren't on iCloud CalDAV, so the app uploads their events (`PUT
/v1/calendar/phone`) and every calendar read merges them in (`PhoneMerged`). Read-only: Aide never writes there."""

import sqlite3
from datetime import date, datetime, time, timedelta, timezone
from zoneinfo import ZoneInfo

from .icloud import CalEvent, Events, unread

PREFIX = "phone:"
KINDS = ("birthdays", "subscribed", "account", "local")
NOTES_LIMIT = 500
MAX_EVENTS = 5000

SCHEMA = """
CREATE TABLE IF NOT EXISTS phone_calendars (
    id         TEXT PRIMARY KEY,
    title      TEXT NOT NULL,
    kind       TEXT NOT NULL,
    account    TEXT NOT NULL DEFAULT '',
    color      TEXT NOT NULL DEFAULT '',
    updated_at TEXT NOT NULL
);
-- lo and hi are UTC (an all-day event from its first local midnight to the one after its last day), so one
-- comparison finds what overlaps a window; start and end are as the phone gave them.
CREATE TABLE IF NOT EXISTS phone_events (
    uid         TEXT PRIMARY KEY,
    calendar_id TEXT NOT NULL,
    title       TEXT NOT NULL,
    start       TEXT NOT NULL,
    end         TEXT NOT NULL,
    all_day     INTEGER NOT NULL,
    location    TEXT,
    notes       TEXT,
    url         TEXT,
    lo          TEXT NOT NULL,
    hi          TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS phone_events_span ON phone_events(lo, hi);
"""


class PhoneEventError(ValueError):
    """A change to an event that lives on the phone only."""


def _utc(d: datetime) -> str:
    return d.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S")


def _day(value: str) -> date:
    return date.fromisoformat(value[:10])


def _one_holiday_each(events: list[CalEvent], foldable: set[str]) -> list[CalEvent]:
    """Two holiday calendars on the phone give Christmas twice ("Natale", "Natale di Gesù"): an all-day event, not a
    birthday, whose title starts with another's on the same day is left out, the shorter title kept."""
    def key(ev: CalEvent) -> str:
        return " ".join(ev.title.casefold().split())
    kept: list[CalEvent] = []
    for ev in sorted(events, key=lambda e: len(e.title)):
        if ev.uid in foldable and ev.all_day and any(
                k.uid in foldable and k.all_day and k.start == ev.start and key(ev).startswith(key(k)) for k in kept):
            continue
        kept.append(ev)
    order = {id(e): i for i, e in enumerate(events)}
    return sorted(kept, key=lambda e: order[id(e)])


class PhoneCalendarStore:
    def __init__(self, conn: sqlite3.Connection, tz: ZoneInfo):
        self.conn, self.tz = conn, tz
        conn.executescript(SCHEMA)

    def _midnight(self, d: date) -> datetime:
        return datetime.combine(d, time.min, self.tz)

    def replace(self, start: datetime, end: datetime, calendars: list[dict], events: list[dict]) -> int:
        """What the phone read between `start` and `end`: the phone events overlapping that window are replaced,
        and a calendar missing from `calendars` has gone from the phone (its events go)."""
        known = {c["id"]: c for c in calendars}
        now = _utc(datetime.now(timezone.utc))
        rows = []
        for e in events[:MAX_EVENTS]:
            if e["calendar_id"] not in known:
                continue
            if e.get("all_day"):
                s, x = _day(e["start"]), _day(e["end"])
                x = max(x, s + timedelta(days=1))
                lo, hi = _utc(self._midnight(s)), _utc(self._midnight(x))
                s_text, e_text = s.isoformat(), x.isoformat()
            else:
                s_dt, e_dt = datetime.fromisoformat(e["start"]), datetime.fromisoformat(e["end"])
                if s_dt.tzinfo is None:
                    s_dt = s_dt.replace(tzinfo=self.tz)
                if e_dt.tzinfo is None:
                    e_dt = e_dt.replace(tzinfo=self.tz)
                e_dt = max(e_dt, s_dt)
                lo, hi, s_text, e_text = _utc(s_dt), _utc(e_dt), s_dt.astimezone(timezone.utc).isoformat(), \
                    e_dt.astimezone(timezone.utc).isoformat()
            rows.append((PREFIX + e["id"], e["calendar_id"], (e.get("title") or "").strip() or "(no title)", s_text,
                         e_text, int(bool(e.get("all_day"))), (e.get("location") or "").strip() or None,
                         (e.get("notes") or "")[:NOTES_LIMIT] or None, e.get("url") or None, lo, hi))
        lo_w, hi_w = _utc(start), _utc(end)
        with self.conn:
            self.conn.execute("BEGIN")
            self.conn.execute("DELETE FROM phone_calendars WHERE id NOT IN (%s)" % ",".join("?" * len(known)),
                              list(known))
            self.conn.execute("DELETE FROM phone_events WHERE calendar_id NOT IN (%s)" % ",".join("?" * len(known)),
                              list(known))
            self.conn.execute("DELETE FROM phone_events WHERE lo < ? AND (hi > ? OR lo >= ?)", (hi_w, lo_w, lo_w))
            for c in known.values():
                self.conn.execute(
                    "INSERT INTO phone_calendars (id, title, kind, account, color, updated_at) VALUES (?,?,?,?,?,?) "
                    "ON CONFLICT(id) DO UPDATE SET title=excluded.title, kind=excluded.kind, "
                    "account=excluded.account, color=excluded.color, updated_at=excluded.updated_at",
                    (c["id"], c["title"], c.get("kind") or "local", c.get("account") or "", c.get("color") or "",
                     now))
            self.conn.executemany("INSERT OR REPLACE INTO phone_events VALUES (?,?,?,?,?,?,?,?,?,?,?)", rows)
        return len(rows)

    def calendars(self) -> list[dict]:
        return [dict(r) for r in self.conn.execute("SELECT * FROM phone_calendars ORDER BY title")]

    def _event(self, r: sqlite3.Row) -> CalEvent:
        if r["all_day"]:
            s, e = date.fromisoformat(r["start"]), date.fromisoformat(r["end"])
        else:
            s, e = datetime.fromisoformat(r["start"]), datetime.fromisoformat(r["end"])
        notes = r["notes"] or ""
        if r["url"]:
            notes = f"{notes}\n{r['url']}".strip()
        return CalEvent(r["uid"], r["title_cal"], r["title"], s, e, r["location"] or "", notes, False,
                        r["color"] or "")

    _SELECT = ("SELECT e.*, c.title AS title_cal, c.color AS color, c.kind AS kind FROM phone_events e "
               "JOIN phone_calendars c ON c.id = e.calendar_id ")

    def events(self, start: datetime, end: datetime) -> list[CalEvent]:
        lo, hi = _utc(start), _utc(end)
        rows = self.conn.execute(self._SELECT + "WHERE e.lo < ? AND (e.hi > ? OR e.lo >= ?) ORDER BY e.lo",
                                 (hi, lo, lo)).fetchall()
        return _one_holiday_each([self._event(r) for r in rows], {r["uid"] for r in rows if r["kind"] != "birthdays"})

    def get(self, uid: str) -> CalEvent | None:
        r = self.conn.execute(self._SELECT + "WHERE e.uid = ?", (uid,)).fetchone()
        return self._event(r) if r else None


class PhoneMerged:
    """The iCloud backend with the phone's calendars merged into reads. Writes go to iCloud only: a phone event
    can't be changed or deleted, and `calendars()` lists the writable ones so nothing is created there."""

    def __init__(self, cal, store: PhoneCalendarStore):
        self._cal, self.phone = cal, store

    def __getattr__(self, name):
        return getattr(self._cal, name)

    def phone_calendars(self) -> list[str]:
        return [c["title"] for c in self.phone.calendars()]

    def is_phone(self, uid: str) -> bool:
        return uid.startswith(PREFIX)

    def events(self, start, end):
        base = self._cal.events(start, end)
        try:
            extra = self.phone.events(start, end)
        except Exception:
            import logging
            logging.getLogger(__name__).exception("phone calendars unreadable")
            extra = []
        return Events([*base, *extra], unread(base))

    def get(self, uid):
        if uid.startswith(PREFIX):
            return self.phone.get(uid)
        return self._cal.get(uid)

    def _refuse(self, uid: str):
        ev = self.phone.get(uid)
        where = ev.calendar if ev else "the iPhone's calendars"
        raise PhoneEventError(f"that's in the iPhone's {where} calendar: change it on the phone "
                              "(birthdays: in Contacts)")

    def update(self, uid, *args, **kwargs):
        if uid.startswith(PREFIX):
            self._refuse(uid)
        return self._cal.update(uid, *args, **kwargs)

    def delete(self, uid, *args, **kwargs):
        if uid.startswith(PREFIX):
            self._refuse(uid)
        return self._cal.delete(uid, *args, **kwargs)
