"""The standing turn (#91): a few times a day Aide looks at everything together and picks up what nobody asked for.

Every other proactive job is written for one thing (a digest, the mail finds, never miss twice…), so anything between
them goes unnoticed: an Esse3 session that clashes with a booked train, a mail that moves a deadline, "I'll do it
tomorrow" said in a chat and then forgotten. Here one turn on the Claude plan (Sonnet, Aide's read-only tools
in-process) gets a snapshot built in code (the calendar, reminders, new mail, Esse3, last night, the last two days of
chats, open errands and watches, what waits for the user) and its own ledger (`considered`), and decides about each
thing: nothing, look again later (`watch`, with `until`), `prepared` (a mail draft, waiting in Approvals and the
evening digest), or `tell` (what it would write in the home chat).

Its mode is a setting (`standing`, Settings → Standing look in the app, `PUT /v1/standing`):
- `shadow` (the default; step 1, the trial week from 2026-12-22): it notes and may prepare a draft, but posts and
  pushes nothing; `tell` is only written in the ledger, read together after a week (`python -m aide.standing`);
- `on` (step 2): a look's tells go to Aide's home chat as one message, at most POSTS_A_DAY looks a day, and one a day
  may be a notification, when the model marks a tell `push`;
- `off`: no looks.
The confirm queue is out of reach: no tool that changes anything is offered, but for `draft_reply`, which sends
nothing. AIDE_STANDING=off leaves it out of the server altogether. Event triggers wait for the ledger's review.
"""

import asyncio
import json
import logging
import re
import sqlite3
import sys
import time as clock
from datetime import date, datetime, time, timedelta, timezone
from typing import TYPE_CHECKING, Awaitable, Callable
from zoneinfo import ZoneInfo

from . import activity, usage
from .agents import READS, WATCH_REFUSED
from .db import utcnow
from .tools import Tool, ToolRegistry

if TYPE_CHECKING:
    from .digest import DigestService
    from .engine import Engine

log = logging.getLogger(__name__)

SCHEMA = """
CREATE TABLE IF NOT EXISTS considered (
    id          INTEGER PRIMARY KEY,
    key         TEXT NOT NULL UNIQUE,  -- what it's about: mail:<id>, event:<uid>, esse3:<key>, promise:<words>, …
    about       TEXT NOT NULL,         -- one line a person reads
    decision    TEXT NOT NULL,         -- see DECISIONS
    why         TEXT,
    would       TEXT,                  -- what it prepared, or would write to the user
    until       TEXT,                  -- UTC: look again from then (a watch, a promise's day)
    first_seen  TEXT NOT NULL,
    seen_at     TEXT NOT NULL,
    times       INTEGER NOT NULL DEFAULT 1,
    turn        INTEGER,               -- the standing_turns row that last noted it
    told_at     TEXT                   -- a tell posted in the home chat (mode on)
);
CREATE TABLE IF NOT EXISTS standing_turns (
    id        INTEGER PRIMARY KEY,
    slot      TEXT NOT NULL UNIQUE,  -- the local slot it ran for, "2026-12-22 09:00"
    at        TEXT NOT NULL,
    ms        INTEGER,
    snapshot  TEXT,
    reply     TEXT,
    outcome   TEXT NOT NULL,         -- ran, nothing, failed, skipped
    posted    INTEGER NOT NULL DEFAULT 0,  -- its tells went to the home chat
    pushed    INTEGER NOT NULL DEFAULT 0   -- and as a notification
);
CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
"""

SLOTS = (time(9), time(13), time(17), time(20))  # local; a slot runs from its time until the next one, quiet hours aside
TICK = 60
DECISIONS = ("nothing", "watch", "prepared", "tell")
ACTED = ("prepared", "tell")  # what reaches the user: never twice for the same thing
LEDGER_DAYS = 7  # ledger rows the snapshot shows: seen in this many days, or with an `until` still ahead
LEDGER_ROWS = 40
CHAT_HOURS = 48
CHAT_CHARS = 5000  # the chats' part of the snapshot, newest kept
MAIL_ITEMS = 25
MAX_TURNS = 16
KEEP_TURNS = timedelta(days=60)
ALLOWED_WRITES = frozenset({"draft_reply"})  # prepares only: the user sends it with a tap
MODES = ("shadow", "on", "off")
POSTS_A_DAY = 2  # looks a day that may write in the home chat (each look's tells in one message)
PUSHES_A_DAY = 1

PROMPT = """You are Aide, the user's personal assistant, taking your standing look: a few times a day you look over \
everything together and pick up what nobody asked for. The user isn't here and won't read your reply.

{mode}

What to look for: what only shows when two sources are put together, or when time has passed. For example:
- a calendar event and a mail, an Esse3 session, a train or another event that clash or change each other;
- a mail that moves a date, asks for something by a date, or cancels or confirms something in the calendar;
- something the user said in a chat they'd do ("I'll send it tomorrow", "remind me to call"), now due or past;
- a parcel, an errand or a price watch stuck or late;
- an exam or a sign-up window coming up with nothing done about it;
- last night's sleep or recovery against a heavy day.

Other jobs already cover these, so leave them alone unless something about them is wrong: the evening digest (today's \
mail, reminders, calendar, habits), the wake-up briefing, the mail finds (tickets, bookings and parcels proposed from \
mail), the reply drafts made before the evening digest, never miss twice (habits), tomorrow's plan question at 21:00, \
Esse3's sign-up reminders, and the user's own routines and watches.

For each thing you consider, call `note` once with a `key` that names it (mail:<id>, event:<uid or title and day>, \
esse3:<key>, errand:<id>, promise:<a few words>, …) and a decision:
- nothing: seen, and it needs nothing;
- watch: come back to it at `until` (a promise's day, a deadline, when a parcel should have arrived);
- prepared: you made something ready the user finds without being told: only a reply draft (`draft_reply`) for now;
- tell: worth telling the user today; `would` is the message for the home chat (short, as Aide, in English, \
standing on its own: it may be read hours later), `why` why it matters now, and `push` true only if they'd want to \
know within the hour (a clash today, a deadline that closes before they'd open the app).
Don't note the ordinary (each lecture, each newsletter): only what you actually weighed. A thing in the ledger already \
needs no new note unless something changed or its `until` has come. Most looks find nothing, and that's the expected \
result. Never tell the user what they already know, what's on the screen anyway, or what another job will say.

You only read: the tools you have look things up (a mail's whole text, the calendar further out, the study plan…). \
Use a few, only to check something before you note it. Nothing can be sent, booked, bought or changed, and the \
Screen Time locks and Bedtime are never yours to touch.

End with one line per note (its decision and key), or the single word NOTHING when you noted nothing."""


SHADOW = """This week is a trial: nothing you decide reaches the user. Every thing you consider goes in your ledger with \
the `note` tool, and the user reads the ledger with you at the end of the week to see what was useful and what was \
noise."""

ON = """Every thing you consider goes in your ledger with the `note` tool. What you note as `tell` in this look is posted \
in the user's home chat as one message, right after the look: each tell's `would` a paragraph of it. You may post in \
{posts} look(s) a day and {pushes} of those as a notification; the snapshot says what's left today. A message they \
didn't need costs their trust in every later one, so tell only what they'd thank you for."""


class Ledger:
    """What the standing turn has considered, so the same thing is never proposed twice."""

    def __init__(self, conn: sqlite3.Connection, tz: ZoneInfo):
        self.conn, self.tz = conn, tz
        conn.executescript(SCHEMA)
        for table, column, kind in (("considered", "told_at", "TEXT"),
                                    ("standing_turns", "posted", "INTEGER NOT NULL DEFAULT 0"),
                                    ("standing_turns", "pushed", "INTEGER NOT NULL DEFAULT 0")):
            if column not in {r[1] for r in conn.execute(f"PRAGMA table_info({table})")}:
                conn.execute(f"ALTER TABLE {table} ADD COLUMN {column} {kind}")
        conn.execute("DELETE FROM standing_turns WHERE at < ?", ((utcnow() - KEEP_TURNS).isoformat(),))
        conn.commit()

    def get(self, key: str) -> dict | None:
        row = self.conn.execute("SELECT * FROM considered WHERE key = ?", (key,)).fetchone()
        return dict(row) if row else None

    def note(self, key: str, about: str, decision: str, why: str | None = None, would: str | None = None,
             until: datetime | None = None, turn: int | None = None, now: datetime | None = None,
             posting: bool = False) -> str:
        """Note one thing; the model reads what's returned. A thing already prepared or told isn't again until its
        `until` has come: the answer says so, and the row is only seen again. `posting` (mode on): a tell that was
        never posted (noted in the shadow week, or its post failed) doesn't stop a new one."""
        now = now or utcnow()
        key, about = key.strip()[:200], about.strip()[:300]
        if not key or not about:
            raise ValueError("key and about are needed")
        if decision not in DECISIONS:
            raise ValueError(f"decision must be one of {', '.join(DECISIONS)}")
        if decision == "watch" and until is None:
            raise ValueError("a watch needs `until`: when to look again")
        if decision == "tell" and not (would or "").strip():
            raise ValueError("a tell needs `would`: the message for the user")
        old = self.get(key)
        due = bool(old) and self._due(old, now)
        unsent = bool(old) and posting and decision == "tell" and old["decision"] == "tell" and not old["told_at"]
        if old and decision in ACTED and old["decision"] in ACTED and not due and not unsent:
            self.conn.execute("UPDATE considered SET seen_at = ?, times = times + 1 WHERE id = ?",
                              (now.isoformat(), old["id"]))
            self.conn.commit()
            when = datetime.fromisoformat(old["seen_at"]).astimezone(self.tz)
            return (f"Already {old['decision']} on {when:%a %d %b %H:%M}: {old['would'] or old['about']}. Not again; "
                    "note something new under its own key.")
        fields = (about, decision, why, would, until.isoformat() if until else None, now.isoformat(), turn)
        if old:
            self.conn.execute("UPDATE considered SET about = ?, decision = ?, why = ?, would = ?, until = ?, "
                              "seen_at = ?, turn = ?, times = times + 1 WHERE id = ?", (*fields, old["id"]))
            if decision == "tell" and due:  # raised again: this one is still to be posted
                self.conn.execute("UPDATE considered SET told_at = NULL WHERE id = ?", (old["id"],))
        else:
            self.conn.execute("INSERT INTO considered (about, decision, why, would, until, seen_at, turn, key, "
                              "first_seen) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", (*fields, key, now.isoformat()))
        self.conn.commit()
        return f"Noted {key}: {decision}."

    @staticmethod
    def _due(row: dict, now: datetime) -> bool:
        return bool(row["until"]) and datetime.fromisoformat(row["until"]) <= now

    def recent(self, now: datetime | None = None) -> list[dict]:
        """What the snapshot shows: rows seen in the last LEDGER_DAYS days or with an `until` still ahead, the due
        ones first."""
        now = now or utcnow()
        rows = [dict(r) for r in self.conn.execute(
            "SELECT * FROM considered WHERE seen_at >= ? OR until >= ? ORDER BY seen_at DESC LIMIT ?",
            ((now - timedelta(days=LEDGER_DAYS)).isoformat(), now.isoformat(), LEDGER_ROWS))]
        return sorted(rows, key=lambda r: not self._due(r, now))

    def text(self, now: datetime | None = None) -> str:
        now = now or utcnow()
        lines = []
        for r in self.recent(now):
            seen = datetime.fromisoformat(r["seen_at"]).astimezone(self.tz)
            until = datetime.fromisoformat(r["until"]).astimezone(self.tz) if r["until"] else None
            due = " DUE NOW" if self._due(r, now) else ""
            due += ", posted" if r.get("told_at") else ""
            lines.append(f"- {r['key']} ({r['decision']}{due}, last {seen:%a %d %H:%M}"
                         + (f", until {until:%a %d %b %H:%M}" if until else "") + f"): {r['about']}"
                         + (f" — {r['would']}" if r["would"] else ""))
        return "\n".join(lines) or "(empty)"

    # -- the turns ---------------------------------------------------------------------------------------------------

    def ran(self, slot: str) -> bool:
        return self.conn.execute("SELECT 1 FROM standing_turns WHERE slot = ?", (slot,)).fetchone() is not None

    def start_turn(self, slot: str, snapshot: str | None, now: datetime | None = None) -> int:
        cur = self.conn.execute("INSERT INTO standing_turns (slot, at, snapshot, outcome) VALUES (?, ?, ?, 'running')",
                                (slot, (now or utcnow()).isoformat(), snapshot))
        self.conn.commit()
        return int(cur.lastrowid or 0)

    def end_turn(self, turn: int, outcome: str, reply: str | None = None, ms: int | None = None) -> None:
        self.conn.execute("UPDATE standing_turns SET outcome = ?, reply = ?, ms = ? WHERE id = ?",
                          (outcome, reply, ms, turn))
        self.conn.commit()

    def last_turn_at(self) -> datetime | None:
        row = self.conn.execute("SELECT at FROM standing_turns WHERE outcome IN ('ran', 'nothing') "
                                "ORDER BY id DESC LIMIT 1").fetchone()
        return datetime.fromisoformat(row[0]) if row else None

    def posted(self, turn: int, rows: list[dict], pushed: bool, now: datetime | None = None) -> None:
        at = (now or utcnow()).isoformat()
        self.conn.executemany("UPDATE considered SET told_at = ? WHERE id = ?", [(at, r["id"]) for r in rows])
        self.conn.execute("UPDATE standing_turns SET posted = 1, pushed = ? WHERE id = ?", (int(pushed), turn))
        self.conn.commit()

    def failed(self, rows: list[dict], now: datetime) -> None:
        """A post that didn't go: its tells are due again, so the next look sees them and may tell them."""
        self.conn.executemany("UPDATE considered SET until = ? WHERE id = ?", [(now.isoformat(), r["id"]) for r in rows])
        self.conn.commit()

    def sent_since(self, since: datetime) -> tuple[int, int]:
        """Looks that posted, and that pushed, since `since`."""
        row = self.conn.execute("SELECT COALESCE(SUM(posted), 0), COALESCE(SUM(pushed), 0) FROM standing_turns "
                                "WHERE at >= ?", (since.isoformat(),)).fetchone()
        return int(row[0]), int(row[1])

    def noted_in(self, turn: int) -> list[dict]:
        return [dict(r) for r in self.conn.execute("SELECT * FROM considered WHERE turn = ? ORDER BY id", (turn,))]


def slot_for(now: datetime, tz: ZoneInfo) -> str | None:
    """The slot `now` falls in ("2026-12-22 13:00"): from a slot's time until the next one's, the last until midnight.
    None before the first."""
    local = now.astimezone(tz)
    current = [s for s in SLOTS if local.time() >= s]
    return f"{local:%Y-%m-%d} {current[-1]:%H:%M}" if current else None


class Standing:
    """The snapshot and the turn. Each source is optional: one that's missing or fails just leaves its part out."""

    def __init__(self, conn: sqlite3.Connection, tz: ZoneInfo, engine: "Engine | None", tools: ToolRegistry,
                 digest: "DigestService | None" = None, reminders=None, health=None, esse3=None, errands=None,
                 watches=None, drafts=None, pending: Callable[[], list[dict]] | None = None,
                 quiet: Callable[[datetime], Awaitable[bool]] | None = None,
                 post: Callable[[str, str], Awaitable[None]] | None = None,
                 notify: Callable[[str], Awaitable[bool]] | None = None):
        """`post(note, text)` writes in Aide's home chat; `notify(text)` pushes it (False: it didn't go out)."""
        self.conn, self.tz, self.engine, self.tools = conn, tz, engine, tools
        self.post, self.notify = post, notify
        self.digest, self.reminders, self.health, self.esse3 = digest, reminders, health, esse3
        self.errands, self.watches, self.drafts, self.pending, self.quiet = errands, watches, drafts, pending, quiet
        self.ledger = Ledger(conn, tz)

    # -- the mode and the day's budget ------------------------------------------------------------------------------

    @property
    def mode(self) -> str:
        row = self.conn.execute("SELECT value FROM settings WHERE key = 'standing'").fetchone()
        return row[0] if row and row[0] in MODES else "shadow"

    def set_mode(self, mode: str) -> None:
        if mode not in MODES:
            raise ValueError(f"mode must be one of {', '.join(MODES)}")
        self.conn.execute("INSERT INTO settings (key, value) VALUES ('standing', ?) "
                          "ON CONFLICT(key) DO UPDATE SET value = excluded.value", (mode,))
        self.conn.commit()

    def left_today(self, now: datetime | None = None) -> tuple[int, int]:
        """Posts and pushes still allowed today (local day)."""
        local = (now or utcnow()).astimezone(self.tz)
        posts, pushes = self.ledger.sent_since(datetime.combine(local.date(), time.min, self.tz))
        return max(0, POSTS_A_DAY - posts), max(0, PUSHES_A_DAY - pushes)

    def as_json(self, now: datetime | None = None) -> dict:
        posts, pushes = self.left_today(now)
        last = self.ledger.last_turn_at()
        return {"mode": self.mode, "enabled": self.mode != "off", "times": [f"{s:%H:%M}" for s in SLOTS],
                "posts_left": posts, "pushes_left": pushes,
                "last_look": last.isoformat().replace("+00:00", "Z") if last else None}

    def prompt(self, now: datetime | None = None) -> str:
        if self.mode != "on":
            return PROMPT.replace("{mode}", SHADOW)
        return PROMPT.replace("{mode}", ON.format(posts=POSTS_A_DAY, pushes=PUSHES_A_DAY))

    # -- the snapshot ------------------------------------------------------------------------------------------------

    async def snapshot(self, now: datetime | None = None) -> str:
        now = now or utcnow()
        local = now.astimezone(self.tz)
        last = self.ledger.last_turn_at()
        parts = [f"Now: {local:%A %d %B %Y, %H:%M} ({self.tz.key})."
                 + (f" Your last look: {last.astimezone(self.tz):%a %d %b %H:%M}." if last else " Your first look.")]
        if self.mode == "on":
            posts, pushes = self.left_today(now)
            parts[0] += (f" Left today: {posts} of {POSTS_A_DAY} posts, {pushes} of {PUSHES_A_DAY} notifications."
                         + (" Nothing can be told today: note what can wait as a watch until tomorrow." if not posts
                            else ""))
        for title, part in (("Calendar, today and tomorrow", self._calendar(local)),
                            ("Mail since your last look", self._mail(now, last)),
                            ("Reminders due or overdue", self._reminders(local)),
                            ("Last night", self._night(local)),
                            ("Esse3 exam sessions", self._esse3(local)),
                            ("Waiting for the user", self._waiting()),
                            ("Errands and price watches", self._errands()),
                            ("Chats, the last two days (oldest first)", self._chats(now))):
            try:
                text = await part if asyncio.iscoroutine(part) else part
            except Exception:
                log.warning("standing: %s couldn't be read", title, exc_info=True)
                text = "(couldn't be read)"
            if text:
                parts.append(f"## {title}\n{text}")
        parts.append(f"## Your ledger (the last {LEDGER_DAYS} days, due ones first)\n{self.ledger.text(now)}")
        return "\n\n".join(parts)

    async def _calendar(self, local: datetime) -> str | None:
        if self.digest is None:
            return None
        start = datetime.combine(local.date(), time.min, self.tz)
        events = await self.digest._events(start, start + timedelta(days=2))
        if events is None:
            return "(the calendar couldn't be read)"
        from .shapes import event_json
        from .digest import _event_line
        lines = []
        for e in events:
            j = event_json(e, self.tz)
            lines.append(_event_line(j, self.tz) + (f" [uid {j['id']}]" if j.get("id") else "")
                         + (f" — {j['notes'][:160]}" if j.get("notes") else ""))
        return "\n".join(lines) or "Nothing."

    async def _mail(self, now: datetime, last: datetime | None) -> str | None:
        if self.digest is None or self.digest.gmail is None:
            return None
        since = max(last or now - timedelta(days=1), now - timedelta(days=2))
        found = await self.digest._mail(since)
        if found is None:
            return "(mail couldn't be read)"
        return "\n".join(f"- [{m['id']}] {m['from']}: {m['subject']}" + (" (unread)" if m["unread"] else "")
                         + (f" — {_squash(m['preview'])[:200]}" if m["preview"] else "")
                         for m in found[:MAIL_ITEMS]) or "None."

    def _reminders(self, local: datetime) -> str | None:
        if self.reminders is None:
            return None
        start = datetime.combine(local.date() - timedelta(days=7), time.min, self.tz)
        due = self.reminders.due_between(start, datetime.combine(local.date() + timedelta(days=2), time.min, self.tz))
        return "\n".join(f"- {r.due_at.astimezone(self.tz):%a %d %b %H:%M} {r.title}"
                         + (" (overdue)" if r.due_at < local else "") + (f" [{r.list}]" if r.list else "")
                         for r in due) or "None."

    def _night(self, local: datetime) -> str | None:
        if self.health is None:
            return None
        from .digest import to_text
        sections = [s for s in (self.health.sleep_section(local.date()), self.health.recovery_section(local.date())) if s]
        return to_text(None, sections, self.tz).replace("**", "") if sections else None

    def _esse3(self, local: datetime) -> str | None:
        if self.esse3 is None:
            return None
        today = local.date().isoformat()
        lines = []
        for e in self.esse3.exams():
            if e["day"] < today:
                continue
            state = ("booked" if e["booked"] else
                     f"sign-up open until {e['closes']}" if e["open"] else
                     f"sign-up {e['opens']}–{e['closes']}" if e["opens"] else "not booked")
            lines.append(f"- [{e['key']}] {e['day']} {e['time'] or ''} {e['course']}: {state}")
        return "\n".join(lines) or None

    def _waiting(self) -> str | None:
        lines = [f"- queued for Confirm: {a['summary']}" for a in (self.pending() if self.pending else [])]
        if self.drafts is not None:
            lines += [f"- reply draft {d['id']} to {d['from']}: {d['subject']}" for d in self.drafts.waiting()]
        return "\n".join(lines) or None

    def _errands(self) -> str | None:
        lines = []
        if self.errands is not None:
            for e in self.errands.store.recent(10, open_only=True):
                lines.append(f"- errand {e['id']} ({e['status']}): {e['title']}"
                             + (f" — {e['reason'][:160]}" if e.get("reason") else ""))
        if self.watches is not None:
            for w in self.watches.all("active")[:10]:
                lines.append(f"- price watch {w['id']}: {w['title']} at {w['price']}"
                             + (f", below {w['below']}" if w["below"] is not None else "")
                             + (f", error: {w['error']}" if w["error"] else ""))
        return "\n".join(lines) or None

    def _chats(self, now: datetime) -> str | None:
        since = (now - timedelta(hours=CHAT_HOURS)).isoformat()
        rows = self.conn.execute(
            "SELECT m.role, m.content, m.ts, c.title, c.home FROM messages m JOIN conversations c ON c.id = m.conversation_id "
            "LEFT JOIN routines r ON r.conversation_id = c.id "
            "WHERE m.ts >= ? AND c.public_id IS NOT NULL AND r.id IS NULL ORDER BY m.ts", (since,)).fetchall()
        lines = []
        for r in rows:
            text = _text(json.loads(r["content"]))
            if r["role"] == "user":
                text = _unstamp(text)
            if not text:
                continue
            chat = "home" if r["home"] else (r["title"] or "a chat")
            when = datetime.fromisoformat(r["ts"]).astimezone(self.tz)
            # A user turn that's a note in brackets (an errand's report, a specialist's post, the digest) isn't the
            # user's own words: it would read as a promise they made.
            who, size = (("Note", 160) if text.startswith("[") else ("User", 400)) if r["role"] == "user" \
                else ("Aide", 200)
            lines.append(f"[{when:%a %H:%M}, {chat}] {who}: {_squash(text)[:size]}")
        out, size = [], 0
        for line in reversed(lines):  # the newest kept
            if size + len(line) > CHAT_CHARS:
                break
            out.append(line)
            size += len(line) + 1
        return "\n".join(reversed(out)) or None

    # -- the turn ----------------------------------------------------------------------------------------------------

    def offered(self) -> list[Tool]:
        """The tools it may call: those that only read (none that open a page it picked), the draft, and `note`."""
        reads = [t for t in self.tools if (t.name in READS and t.name not in WATCH_REFUSED and not t.confirm)
                 or t.name in ALLOWED_WRITES]
        return reads + [self._note_tool()]

    def _note_tool(self) -> Tool:
        async def note(**_):  # run by `call`, which knows the turn
            raise RuntimeError("note runs through the standing turn")
        return Tool(
            "note", "Note one thing you considered in your ledger, with what you decided about it.",
            {"type": "object", "additionalProperties": False, "required": ["key", "about", "decision"], "properties": {
                "key": {"type": "string", "description": "What it's about: mail:<id>, event:<uid>, esse3:<key>, "
                                                         "errand:<id>, promise:<a few words>…"},
                "about": {"type": "string", "description": "One line on what it is"},
                "decision": {"type": "string", "enum": list(DECISIONS)},
                "why": {"type": "string"},
                "would": {"type": "string", "description": "prepared: what you made; tell: the message you'd write"},
                "until": {"type": "string", "description": "Local date and time to look again (2026-12-23T18:00): "
                                                           "needed for watch"},
                "push": {"type": "boolean", "description": "tell only: worth a notification, not just the chat"}}},
            note)

    async def run(self, slot: str, now: datetime | None = None) -> str:
        """One standing turn for `slot`; returns its outcome (ran, nothing, failed, skipped)."""
        now = now or utcnow()
        mode = self.mode
        if self.engine is None or not self.engine.plan_for_background():
            self.ledger.end_turn(self.ledger.start_turn(slot, None, now), "skipped", "The Claude plan isn't available.")
            log.info("standing %s: skipped, the plan isn't available", slot)
            return "skipped"
        snapshot = await self.snapshot(now)
        turn = self.ledger.start_turn(slot, snapshot, now)
        offered = self.offered()
        allowed = {t.name for t in offered}
        started = clock.monotonic()
        can_tell = mode != "on" or self.left_today(now)[0] > 0
        wants_push: set[str] = set()

        async def call(name: str, args: dict) -> tuple[str, bool]:
            if name == "note":
                if args.get("decision") == "tell" and not can_tell:
                    return ("Nothing more can be told today: note it as a watch until tomorrow if it can wait, "
                            "else as nothing."), True
                try:
                    until = _local(args.get("until"), self.tz)
                    said = self.ledger.note(args.get("key", ""), args.get("about", ""), args.get("decision", ""),
                                            args.get("why"), args.get("would"), until, turn, now=now, posting=mode == "on")
                except ValueError as e:
                    return str(e), True
                if args.get("decision") == "tell" and args.get("push") and said.startswith("Noted"):
                    wants_push.add(args["key"].strip()[:200])
                return said, False
            if name not in allowed:
                return "Not in a standing look: it only reads.", True
            try:
                return await self.tools.call(name, args), False
            except Exception as e:
                log.warning("standing: %s failed", name, exc_info=True)
                return f"{name} failed: {e}", True

        try:
            with usage.labels(purpose="standing", agent="aide"):
                reply = await self.engine.run(self.prompt(now), snapshot, offered, call, fast=False, max_turns=MAX_TURNS,
                                              parallel=allowed - ALLOWED_WRITES - {"note"})
        except Exception as e:
            log.warning("standing %s failed: %s", slot, e)
            self.ledger.end_turn(turn, "failed", str(e)[:500], _ms(started))
            return "failed"
        noted = [r for r in self.ledger.noted_in(turn) if r["decision"] != "nothing"]
        outcome = "ran" if noted else "nothing"
        self.ledger.end_turn(turn, outcome, reply, _ms(started))
        if mode == "on" and (tells := [r for r in noted if r["decision"] == "tell" and not r["told_at"]]):
            await self._send(slot, turn, tells, wants_push, now)
        if noted:
            detail = "; ".join(f"{r['decision']}: {r['about']}" for r in noted)
            activity.record(self.conn, "aide", "standing", "Looked over the day", detail)
        log.info("standing %s: %s (%d noted)", slot, outcome, len(noted))
        return outcome

    async def _send(self, slot: str, turn: int, tells: list[dict], wants_push: set[str], now: datetime) -> None:
        """A look's tells in Aide's home chat as one message, and as a notification if one asked and today allows."""
        if self.post is None:
            return
        text = "\n\n".join(r["would"].strip() for r in tells)
        try:
            await self.post(f"[Your standing look at {slot[-5:]}: you noticed this yourself and wrote it; the user "
                            "didn't ask.]", text)
        except Exception:
            log.warning("standing %s: the post failed", slot, exc_info=True)
            self.ledger.failed(tells, now)
            return
        pushed = False
        if self.notify is not None and self.left_today(now)[1] > 0 and any(r["key"] in wants_push for r in tells):
            try:
                pushed = await self.notify(_squash(text)[:180])
            except Exception:
                log.warning("standing %s: the push failed", slot, exc_info=True)
        self.ledger.posted(turn, tells, pushed, now)
        log.info("standing %s: posted %d tell(s)%s", slot, len(tells), ", pushed" if pushed else "")

    async def due(self, now: datetime | None = None) -> str | None:
        """The slot to run now, if any: one not run yet, outside quiet hours."""
        now = now or utcnow()
        slot = slot_for(now, self.tz)
        if slot is None or self.mode == "off" or self.ledger.ran(slot):
            return None
        if self.quiet is not None and await self.quiet(now):
            return None
        return slot

    async def schedule(self) -> None:
        while True:
            await asyncio.sleep(TICK)
            try:
                if slot := await self.due():
                    await self.run(slot)
            except Exception:
                log.exception("standing tick failed")


def _local(value: str | None, tz: ZoneInfo) -> datetime | None:
    if not value:
        return None
    try:
        when = datetime.fromisoformat(value)
    except ValueError:
        try:
            when = datetime.combine(date.fromisoformat(value), time(9))
        except ValueError:
            raise ValueError(f"until must be a date and time like 2026-12-23T18:00, not {value!r}") from None
    return (when if when.tzinfo else when.replace(tzinfo=tz)).astimezone(timezone.utc)


def _text(content) -> str:
    if isinstance(content, str):
        return content.strip()
    return " ".join(b.get("text", "") for b in content if isinstance(b, dict) and b.get("type") == "text").strip()


_STAMP = re.compile(r"^\[\w{3} \d{1,2} \w{3} \d{4} \d{2}:\d{2}[^\]]*\]\s*")  # [Tue 22 Dec 2026 10:00, …]


def _unstamp(text: str) -> str:
    """A user message without the stamp in front and the queue behind (agent.py's _stamp)."""
    text = text.split("\n[Queued, waiting for the user's OK:")[0]
    return _STAMP.sub("", text).strip()


_BLANK = re.compile(r"[\s\u034f\u200b-\u200f\u2060\ufeff\u00ad]+")


def _squash(text: str) -> str:
    """One line: newlines, runs of spaces and the invisible padding mail previews carry, each one space."""
    return _BLANK.sub(" ", text).strip()


def _ms(started: float) -> int:
    return round((clock.monotonic() - started) * 1000)


# -- the review: python -m aide.standing [days] ----------------------------------------------------------------------


def review(conn: sqlite3.Connection, tz: ZoneInfo, days: int = 7) -> str:
    since = (utcnow() - timedelta(days=days)).isoformat()
    out = [f"Standing turns, the last {days} days:"]
    for t in conn.execute("SELECT * FROM standing_turns WHERE at >= ? ORDER BY id", (since,)):
        at = datetime.fromisoformat(t["at"]).astimezone(tz)
        sent = ", pushed" if t["pushed"] else ", posted" if t["posted"] else ""
        out.append(f"\n{t['slot']} ({at:%H:%M}, {t['outcome']}{sent}, {(t['ms'] or 0) / 1000:.0f} s)")
        for r in conn.execute("SELECT * FROM considered WHERE turn = ? ORDER BY id", (t["id"],)):
            out.append(f"  {r['decision']:8} {r['key']}: {r['about']}" + (f"\n           why: {r['why']}" if r["why"] else "")
                       + (f"\n           would: {r['would']}" if r["would"] else "")
                       + (f"\n           until: {r['until']}" if r["until"] else ""))
        if t["outcome"] in ("failed", "skipped"):
            out.append(f"  {t['reply']}")
    return "\n".join(out)


if __name__ == "__main__":
    from .config import load_settings

    settings = load_settings()
    conn = sqlite3.connect(settings.db_path)
    conn.row_factory = sqlite3.Row
    Ledger(conn, settings.timezone)
    print(review(conn, settings.timezone, int(sys.argv[1]) if len(sys.argv) > 1 else 7))
