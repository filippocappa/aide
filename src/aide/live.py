"""Live Activities (docs/API.md, "Live Activities"): the tokens the app hands over, and the pushes that start,
update and end them. Four kinds: `tram` (a tram alert's countdown, kept by transit.AlertWatcher), `agent` (an
agent at work: a chat turn the app started, a scheduled routine or a notes job the server starts), `event` (the
next calendar event's countdown, kept by upcoming.EventWatcher) and `lock` (a Screen Time lock's countdown, kept by
lockwatch.LockWatcher), `bedtime` (bedtime.py) and `focus` (a focus session's phases, focus.FocusWatcher).

Push-to-start tokens are kept per kind until the app deletes one or APNs refuses it. An activity's update token is
kept under the key in its attributes, for TOKEN_AGE at most. A start asks iOS for that token (`input-push-token`):
without it iOS hands the app one only now and then, and the activity stays as it started.

One notification per moment: an activity shows the work while it goes on, quietly; when the work needs the user (an
errand's login, question or Confirm) the activity says so with the alert, in place of a push; when it's over, the
activity goes at once and a plain push (which stays in Notification Center) is the notification.
"""

import asyncio
import json
import logging
import sqlite3
import time
from datetime import datetime, timedelta, timezone
from typing import Callable

from .agents import AGENTS, ORCHESTRATOR, looking, shown
from .push import HOSTS, Push, check_token
from .routines import first_line

log = logging.getLogger(__name__)

KINDS = {"tram": "TramActivityAttributes", "agent": "AgentActivityAttributes", "event": "EventActivityAttributes",
         "lock": "LockActivityAttributes", "bedtime": "BedtimeActivityAttributes",
         "focus": "FocusActivityAttributes"}
TOKEN_AGE = timedelta(hours=12)
THROTTLE = 2.0  # seconds between an agent activity's updates
SETTLE = 3.0  # seconds after a turn before its last update: the app, if open, ends the activity itself first
WAITING_FOR = timedelta(minutes=30)  # an errand waiting for the user keeps its activity this long
TEXT_MAX = 140
DONE_FOR = 15 * 60.0  # seconds a finished reply stays in the Dynamic Island, to be tapped, unless the app opens first
ENDED_FOR = timedelta(hours=1)  # an end that went out before the token came is sent when it comes, this long
_running: set[asyncio.Task] = set()  # the background pushes, held until they're done

SCHEMA = """
CREATE TABLE IF NOT EXISTS live_tokens (
    key         TEXT PRIMARY KEY,  -- 'start:<kind>' for a push-to-start token, else the activity's key
    token       TEXT NOT NULL,     -- hex
    environment TEXT NOT NULL,     -- sandbox or production
    created_at  TEXT NOT NULL      -- UTC
);
CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS live_done (  -- agent activities showing a finished reply, ended after DONE_FOR
    key   TEXT PRIMARY KEY,
    state TEXT NOT NULL                 -- the done content-state, JSON
);
"""
SETTINGS = {"events": True, "locks": True, "bedtime": True, "focus": True}


def unix(dt: datetime) -> int:
    return int(dt.timestamp())


def clip(text: str, limit: int = TEXT_MAX) -> str:
    line = first_line(text)
    return line if len(line) <= limit else line[:limit - 1].rstrip() + "…"


class LiveActivities:
    def __init__(self, conn: sqlite3.Connection, push: Push | None):
        self.conn, self.push = conn, push
        self.conn.executescript(SCHEMA)
        self._stamps: dict[str, int] = {}  # key -> last timestamp sent: each push must be newer than the last
        # key -> (end state, dismissal, when): ended before the app handed over the token (a short job the server
        # started); the end goes out when the token comes, so the activity doesn't stay on "working".
        self._ended: dict[str, tuple[dict, datetime, datetime]] = {}
        self._dismissed: set[str] = set()  # keys of activities the user swiped away
        self._untold: set[str] = set()  # tram keys whose updates wait for a token, logged once
        self._handed: set[str] = set()  # conversations whose turn started an errand: its activity takes over

    @property
    def enabled(self) -> bool:
        return bool(getattr(self.push, "enabled", False)) and hasattr(self.push, "send_live")

    # -- the settings ----------------------------------------------------------

    def settings(self) -> dict:
        row = self.conn.execute("SELECT value FROM settings WHERE key = 'live'").fetchone()
        return {**SETTINGS, **(json.loads(row["value"]) if row else {})}

    def update_settings(self, **changes) -> dict:
        value = {**self.settings(), **{k: v for k, v in changes.items() if k in SETTINGS and v is not None}}
        self.conn.execute("INSERT INTO settings (key, value) VALUES ('live', ?) "
                          "ON CONFLICT(key) DO UPDATE SET value = excluded.value", (json.dumps(value),))
        return self.settings()

    # -- tokens --------------------------------------------------------------

    def _put(self, key: str, token: str, environment: str) -> None:
        if environment not in HOSTS:
            raise ValueError("environment must be sandbox or production")
        self.conn.execute("INSERT INTO live_tokens (key, token, environment, created_at) VALUES (?, ?, ?, ?) "
                          "ON CONFLICT(key) DO UPDATE SET token = excluded.token, environment = excluded.environment, "
                          "created_at = excluded.created_at",
                          (key, check_token(token), environment, datetime.now(timezone.utc).isoformat()))

    def set_start_token(self, kind: str, token: str, environment: str) -> None:
        if kind not in KINDS:
            raise ValueError(f"kind must be one of {', '.join(KINDS)}")
        self._put(f"start:{kind}", token, environment)

    def remove_start_token(self, kind: str) -> None:
        self.conn.execute("DELETE FROM live_tokens WHERE key = ?", (f"start:{kind}",))

    def start_token(self, kind: str) -> dict | None:
        row = self.conn.execute("SELECT * FROM live_tokens WHERE key = ?", (f"start:{kind}",)).fetchone()
        return dict(row) if row else None

    def register(self, key: str, token: str, environment: str) -> None:
        if not key or key.startswith("start:"):
            raise ValueError("key must be the activity's key")
        self._put(key, token, environment)
        self._dismissed.discard(key)
        self._untold.discard(key)
        if key.startswith("tram:"):
            log.info("%s: the phone handed over its Live Activity token", key)

    def remove(self, key: str) -> None:
        self.conn.execute("DELETE FROM live_tokens WHERE key = ?", (key,))

    def dismiss(self, key: str) -> None:
        """The app says the user swiped the activity away: no more pushes for it."""
        self.remove(key)
        self._dismissed.add(key)

    def dismissed(self, key: str) -> bool:
        return key in self._dismissed

    def token(self, key: str) -> dict | None:
        cutoff = (datetime.now(timezone.utc) - TOKEN_AGE).isoformat()
        self.conn.execute("DELETE FROM live_tokens WHERE key NOT LIKE 'start:%' AND created_at < ?", (cutoff,))
        row = self.conn.execute("SELECT * FROM live_tokens WHERE key = ?", (key,)).fetchone()
        return dict(row) if row else None

    # -- pushes --------------------------------------------------------------

    def _stamp(self, key: str) -> int:
        now = max(int(time.time()), self._stamps.get(key, 0) + 1)
        self._stamps[key] = now
        return now

    async def _send(self, key: str, row: dict, aps: dict, priority: int) -> bool:
        def moved(environment: str) -> None:  # the token is the other APNs host's: kept so, for the next push
            self.conn.execute("UPDATE live_tokens SET environment = ? WHERE token = ?", (environment, row["token"]))

        status, reason = await self.push.send_live(row["token"], row["environment"],
                                                   {"aps": {"timestamp": self._stamp(key), **aps}}, priority, moved)
        if status == 200:
            return True
        if Push.gone(status, reason):
            log.info("APNs says Live Activity token %s… is gone (%s): removing it", row["token"][:8],
                     reason or status)
            self.conn.execute("DELETE FROM live_tokens WHERE key = ?", (row["key"],))
        elif status:
            log.warning("APNs refused a Live Activity push for %s: %s %s", key, status, reason)
        return False

    async def start(self, kind: str, attributes: dict, state: dict, alert: dict,
                    stale: datetime | None = None) -> bool:
        """Push-to-start. False when there's no start token for the kind (or push is off): nothing went out."""
        row = self.start_token(kind)
        if not (self.enabled and row):
            return False
        aps = {"event": "start", "attributes-type": KINDS[kind], "attributes": attributes,
               "content-state": state, "alert": alert, "input-push-token": 1}
        if stale:
            aps["stale-date"] = unix(stale)
        return await self._send(attributes["key"], row, aps, 10)

    async def update(self, key: str, state: dict, alert: dict | None = None, stale: datetime | None = None) -> bool:
        """False when the app hasn't handed over the activity's token (or it's gone)."""
        row = self.token(key)
        if not (self.enabled and row):
            if self.enabled and key.startswith("tram:") and key not in self._untold:
                self._untold.add(key)  # once a key, till the token comes
                log.info("%s: no token from the phone yet, the update waits", key)
            return False
        if key.startswith("tram:"):
            seen = state.get("seen")
            log.info("%s: update at %s, %s stops, near %s%s%s", key,
                     datetime.fromtimestamp(state["at"], timezone.utc).strftime("%H:%M:%S") if state.get("at") else "-",
                     state.get("stops"), state.get("near"),
                     f", seen {int(time.time()) - seen} s ago" if seen else "", " + alert" if alert else "")
        aps = {"event": "update", "content-state": state}
        if alert:
            aps["alert"] = alert
        if stale:
            aps["stale-date"] = unix(stale)
        # A tram's countdown is watched as it moves: at priority 5 iOS holds the update while the phone sleeps (seen
        # 2026-11-02: minutes stale on the Lock Screen). 10 is shown at once; the app asks for the larger budget.
        return await self._send(key, row, aps, 10 if alert or key.startswith("tram:") else 5)

    async def end(self, key: str, state: dict, dismiss: datetime) -> bool:
        """The last push; the key is forgotten either way. Without a token yet, it's sent when the token comes."""
        row = self.token(key)
        sent = False
        if self.enabled and row:
            sent = await self._send(key, row, {"event": "end", "content-state": state,
                                               "dismissal-date": unix(dismiss)}, 10)
        elif self.enabled:
            now = datetime.now(timezone.utc)
            self._ended = {k: v for k, v in self._ended.items() if now - v[2] < ENDED_FOR}
            self._ended[key] = (state, dismiss, now)
        self.remove(key)
        self._stamps.pop(key, None)
        return sent

    async def sweep(self) -> int:
        """At startup: the activities of jobs the restart cut off (chat turns, notes jobs, errands) are ended now, so
        none stays on "working" for hours. Trams, events and locks are picked up again from their own tables."""
        keys = [r["key"] for r in self.conn.execute(
            "SELECT key FROM live_tokens WHERE key NOT LIKE 'start:%' AND key NOT LIKE 'tram:%' "
            "AND key NOT LIKE 'event:%' AND key NOT LIKE 'lock:%' AND key NOT LIKE 'bedtime:%' "
            "AND key NOT LIKE 'focus:%'")]
        interrupted = {"status": "failed", "detail": "Interrupted", "text": "", "since": int(time.time())}
        done = {r["key"]: json.loads(r["state"]) for r in self.conn.execute("SELECT * FROM live_done")}
        self.conn.execute("DELETE FROM live_done")
        for key in keys:
            try:
                # A finished reply waiting in the island ends as it was (its quiet push is in Notification Center).
                await self.end(key, done.get(key, interrupted), datetime.now(timezone.utc))
            except Exception:
                log.exception("%s: Live Activity didn't end", key)
        if keys:
            log.info("ended %d Live Activities left from before the restart", len(keys))
        return len(keys)

    async def linger(self, key: str, state: dict) -> None:
        """A finished reply stays in the island for DONE_FOR, then ends; sooner when the app opens and ends it (the
        token goes) or another turn in the same chat takes the key (its `since` differs)."""
        self.conn.execute("INSERT OR REPLACE INTO live_done (key, state) VALUES (?, ?)", (key, json.dumps(state)))
        try:
            await asyncio.sleep(DONE_FOR)
        finally:
            row = self.conn.execute("SELECT state FROM live_done WHERE key = ?", (key,)).fetchone()
            if row and json.loads(row["state"]).get("since") == state.get("since"):
                self.conn.execute("DELETE FROM live_done WHERE key = ?", (key,))
                if self.token(key):
                    await self.end(key, state, datetime.now(timezone.utc))

    async def registered(self, key: str) -> None:
        """The app handed over an activity's token: one that has ended meanwhile is ended now."""
        ended = self._ended.pop(key, None)
        if ended and datetime.now(timezone.utc) - ended[2] < ENDED_FOR:
            state, dismiss, _ = ended
            await self.end(key, state, max(dismiss, datetime.now(timezone.utc)))

    # -- agents ----------------------------------------------------------------

    def turn(self, conversation: str, agent: str | None = None) -> "AgentTurn":
        return AgentTurn(self, f"agent:{conversation}", agent, conversation)

    def handed_over(self, conversation: str) -> None:
        """The chat's turn started an errand, whose own activity comes next: the turn's ends quietly, no push."""
        if self.enabled and self.start_token("agent"):
            self._handed.add(conversation)

    def took_over(self, conversation: str | None) -> bool:
        if conversation in self._handed:
            self._handed.discard(conversation)
            return True
        return False

    def notes(self, key: str, conversation: str, title: str, total: int | None = None) -> "NotesRun":
        return NotesRun(self, key, conversation, title, total)

    def errand(self, errand_id: int, conversation: str, title: str, site: str | None = None) -> "ErrandRun":
        return ErrandRun(self, f"errand:{errand_id}", conversation, title, None, site=site)


class AgentTurn:
    """One chat or Team chat turn's activity, under the key the app registered: an update for each ask and when the
    reply starts (at most one per THROTTLE), then the reply's first line with an alert, and the end. Callbacks are
    plain functions (the turn's emit hooks); the pushes go out in background tasks, so the turn never waits."""

    def __init__(self, live: LiveActivities, key: str, agent: str | None, conversation: str | None = None):
        self.live, self.key, self.agent, self.conversation = live, key, agent, conversation
        self.listening = True  # False once the app hung up on the stream: the reply then comes as a push
        self.since = int(time.time())
        self._state: dict | None = None  # the latest wanted, not yet sent
        self._last = 0.0
        self._writing = False
        self._task: asyncio.Task | None = None

    def _state_of(self, status: str, detail: str = "", text: str = "") -> dict:
        return {"status": status, "detail": detail, "text": text, "since": self.since}

    def _spawn(self, coro) -> asyncio.Task:
        task = asyncio.get_running_loop().create_task(coro)
        _running.add(task)
        task.add_done_callback(_running.discard)
        return task

    def _want(self, state: dict) -> None:
        if not self.live.enabled:
            return
        self._state = state
        if self._task is None or self._task.done():
            self._task = self._spawn(self._flush())

    async def _flush(self) -> None:
        while self._state is not None:
            wait = self._last + THROTTLE - time.monotonic()
            if wait > 0:
                await asyncio.sleep(wait)
            state, self._state = self._state, None
            self._last = time.monotonic()
            try:
                await self.live.update(self.key, state)
            except Exception:
                log.exception("%s: Live Activity update failed", self.key)

    def team(self, message: dict) -> None:
        """A team message of the turn: Aide asking someone is `asking`."""
        if message.get("from") == ORCHESTRATOR and message.get("to") in AGENTS:
            self._want(self._state_of("asking", looking(message["to"])))

    def working(self, agent: str) -> None:
        """Team chat: an agent starts on its answer."""
        if self.agent is None:
            self.agent = agent
        if agent != self.agent:
            self._want(self._state_of("asking", looking(agent)))

    def text(self, delta: str = "", restart: bool = False) -> None:
        if not self._writing:
            self._writing = True
            self._want(self._state_of("writing"))

    def finished(self, reply: str, agent: str | None = None) -> None:
        if self.live.enabled or self._pushable():
            self._spawn(self._finish(reply, agent or self.agent))

    def _pushable(self) -> bool:
        return self.conversation is not None and bool(getattr(self.live.push, "enabled", False))

    def failed(self) -> None:
        if self.live.enabled:
            self._spawn(self._fail())

    async def _settle(self) -> bool:
        if self._task and not self._task.done():
            await self._task
        await asyncio.sleep(SETTLE)
        return self.live.token(self.key) is not None

    async def _finish(self, reply: str, agent: str | None) -> None:
        """The reply is in. With the app open it has ended the activity itself (and read the reply). Otherwise the
        island pops open with the reply (an update with an alert: the sound and the buzz) and stays on Done for
        DONE_FOR, to be tapped; the push that goes with it is quiet, for Notification Center. When an errand the
        turn started took over, the activity ends at once with no push."""
        try:
            done = self._state_of("done", text=clip(reply))
            name = shown(agent).name
            handed = self.live.took_over(self.conversation)
            if not await self._settle() or not self.live.enabled:
                # The app ended it itself, or never had one. If it hung up before the reply, say so with a push.
                if not self.listening and self._pushable() and not handed:
                    await self.live.push.send_message(self.conversation, name, done["text"])
                return
            if handed:
                await self.live.end(self.key, done, datetime.now(timezone.utc))
                return
            popped = await self.live.update(self.key, done, alert={"title": name, "body": done["text"]},
                                            stale=datetime.now(timezone.utc) + timedelta(seconds=DONE_FOR + 60))
            if not popped:
                await self.live.end(self.key, done, datetime.now(timezone.utc))
            if self._pushable():
                await self.live.push.send_message(self.conversation, name, done["text"], quiet=popped)
            if popped:
                await self.live.linger(self.key, done)
        except Exception:
            log.exception("%s: Live Activity didn't finish", self.key)

    async def _fail(self) -> None:
        try:
            if await self._settle():
                await self.live.end(self.key, self._state_of("failed", "Something went wrong"),
                                    datetime.now(timezone.utc))
        except Exception:
            log.exception("%s: Live Activity didn't end", self.key)


class NotesRun(AgentTurn):
    """A notes job's activity (Professor writing a lecture's notes, or a notebook's topics), push-started under its
    own key, so it never meets a chat turn's: the step and the topics done so far, at most one update per THROTTLE,
    then the end with the result, dismissed at once (the `message` or `lecture` push that follows is the
    notification). Like AgentTurn, the calls return at once and the pushes go out in the background."""

    AGENT = "professor"

    def __init__(self, live: LiveActivities, key: str, conversation: str, title: str, total: int | None):
        super().__init__(live, key, self.AGENT)
        self.conversation, self.title, self.total = conversation, title, total
        self.done, self.detail = 0, ""
        self._started: asyncio.Task | None = None

    def _state_of(self, status: str, detail: str = "", text: str = "") -> dict:
        return {"status": status, "detail": detail, "text": text, "since": self.since,
                "done": self.done if self.total else None, "total": self.total}

    def start(self, detail: str) -> None:
        if not self.live.enabled:
            return
        self.detail = detail
        a = shown(self.AGENT)
        attributes = {"key": self.key, "agent": a.id, "name": a.name, "color": a.color,
                      "conversation": self.conversation, "title": self.title}
        alert = {"title": f"{a.name} · {self.title}", "body": detail}
        self._started = self._spawn(self.live.start("agent", attributes, self._state_of("writing", detail), alert,
                                                    stale=datetime.now(timezone.utc) + timedelta(minutes=30)))

    def step(self, detail: str) -> None:
        if detail and detail != self.detail:
            self.detail = detail
            self._want(self._state_of("writing", detail))

    def progress(self) -> None:
        self.done += 1
        self._want(self._state_of("writing", self.detail))

    def finished(self, result: str, agent: str | None = None) -> None:
        if self.live.enabled and self._started:
            self._spawn(self._close(self._state_of("done", text=clip(result))))

    def failed(self, error: str = "") -> None:
        if self.live.enabled and self._started:
            self._spawn(self._close(self._state_of("failed", clip(error) or "Something went wrong")))

    async def _close(self, state: dict) -> None:
        try:
            await self._started
            if self._task and not self._task.done():
                await self._task
            await self.live.end(self.key, state, datetime.now(timezone.utc))
        except Exception:
            log.exception("%s: Live Activity didn't end", self.key)


class ErrandRun(NotesRun):
    """A browser errand's activity: Aide `browsing` with the step it's on, `needs_you` (with an alert, in place of the
    errand's push) when it waits for the user (a login, a choice, a Confirm), then done or failed. Push-started once,
    kept across the errand's phases; put away when the user hasn't come for WAITING_FOR."""

    AGENT = "aide"
    TRAIL = 2  # earlier steps shown above the current one
    PLAIN = {"Working", "Starting", "Going on", "Waiting to start"}

    def __init__(self, live: LiveActivities, key: str, conversation: str, title: str, total: int | None,
                 site: str | None = None):
        super().__init__(live, key, conversation, title, total)
        self.errand = int(key.split(":")[1])
        self.site = site
        self.trail: list[str] = []

    def _state_of(self, status: str, detail: str = "", text: str = "") -> dict:
        status = "browsing" if status == "writing" else status
        return {**super()._state_of(status, detail, text), "errand": self.errand, "site": self.site,
                "steps": list(self.trail)}

    def start(self, detail: str) -> None:
        if self._started is None:
            super().start(detail)
        else:
            self.browsing(detail)

    def browsing(self, detail: str) -> None:
        if self.detail and self.detail != detail and self.detail not in self.PLAIN:
            self.trail = [*self.trail, clip(self.detail, 80)][-self.TRAIL:]
        self.detail = detail
        self._want(self._state_of("browsing", detail))

    def step(self, detail: str) -> None:
        if detail and detail != self.detail:
            self.browsing(detail)

    async def needs_you(self, detail: str) -> bool:
        """True when the activity got it (with its alert): then the errand sends no push of its own."""
        if not (self.live.enabled and self._started):
            return False
        self.detail = detail
        try:
            if not await self._started:
                return False
            if self._task and not self._task.done():
                await self._task  # a browsing update still going out must not come after this one
            return await self.live.update(self.key, self._state_of("needs_you", clip(detail)),
                                          alert={"title": f"Aide · {self.title}", "body": clip(detail),
                                                 "sound": "default"},
                                          stale=datetime.now(timezone.utc) + WAITING_FOR)
        except Exception:
            log.exception("%s: Live Activity update failed", self.key)
            return False

    def put_away(self) -> None:
        """The user hasn't come: the activity goes, the errand still waits in its chat and in Waiting for you."""
        if self.live.enabled and self._started:
            self._spawn(self._close(self._state_of("needs_you", clip(self.detail))))


def hooks(*callbacks: Callable | None) -> Callable:
    """Several callbacks as one, skipping the missing ones."""
    present = [c for c in callbacks if c is not None]

    def call(*args):
        for c in present:
            c(*args)
    return call
