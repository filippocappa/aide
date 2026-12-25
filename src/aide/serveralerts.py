"""Push alerts from the usage dashboard (#70, docs/API.md "Payloads", `server`).

The usage dashboard (`~/Developer/token`, FastAPI on 127.0.0.1:8765, next to Aide on cappa) already works out the
Claude plan's limits and the machine's health; this tells the phone when something needs attention. Every 5 minutes
it reads `GET /api/limits` and `GET /api/system`, with no model call, and pushes only on a change:

- the weekly limit crossing 80% and 95% (once per week: the window is the reset), the 5-hour window crossing 90%
  with more than 30 minutes still to go, and the week's pace running out more than 12 hours before the reset (at
  most once a day, between 9:00 and 22:00);
- each of the dashboard's own `alerts` (disk, temperatures, memory, the sampler), again when it gets worse, or when
  it clears and comes back after 6 hours;
- the dashboard not answering for 15 minutes, once.

Temperatures and memory only when two looks in a row see them (they come and go with the load). Nothing between
bedtime and the wake-up time (tonight's bedtime plan, else 23:30 to 7:30) but the weekly limit at 95% and a disk
nearly full: what still holds then goes out after. `AIDE_SERVER_ALERTS`: on (default), limits, system or off.
"""

import asyncio
import logging
import re
import socket
import sqlite3
from dataclasses import dataclass
from datetime import datetime, time, timedelta, timezone
from urllib.parse import urlparse
from zoneinfo import ZoneInfo

import httpx

from .db import utcnow

log = logging.getLogger(__name__)

EVERY = 300  # seconds between looks
DOWN_AFTER = timedelta(minutes=15)
AGAIN_AFTER = timedelta(hours=6)  # an alert that cleared and came back sooner isn't pushed again at the same level
FIVE_LEFT = timedelta(minutes=30)  # the 5-hour alert only with more than this to go
FORECAST_MARGIN = timedelta(hours=12)
FORECAST_HOURS = (9, 22)  # local hours the weekly forecast may go out
QUIET = (time(23, 30), time(7, 30))  # without a bedtime plan
RANK = {"warning": 1, "critical": 2}
SUSTAINED = ("system:temp:", "system:memory")  # these come and go with the load: pushed only on a second look in a row
NIGHT = ("week_95", "system:disk:")  # what a critical level may wake the user for

SCHEMA = """
CREATE TABLE IF NOT EXISTS server_alerts (
    key       TEXT PRIMARY KEY,  -- week_80, week_95, week_forecast, five_90, dashboard_down, system:<shape>
    level     TEXT NOT NULL,     -- warning or critical, as last pushed
    text      TEXT NOT NULL,
    window    TEXT NOT NULL,     -- the limit's reset, the day (forecast), or "-": a new window starts clean
    pushed_at TEXT NOT NULL,     -- UTC
    active    INTEGER NOT NULL   -- 1 while it holds, 0 once cleared
);
"""


@dataclass(frozen=True)
class Alert:
    key: str
    alert: str  # the payload's `alert`: week_80, week_95, week_forecast, five_90, system, dashboard_down
    level: str
    title: str
    text: str
    window: str = "-"


def _when(value: str | None, tz=timezone.utc) -> datetime | None:
    if not value:
        return None
    try:
        dt = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    return dt if dt.tzinfo else dt.replace(tzinfo=tz)


def shape(text: str) -> str:
    """The same alert whatever its numbers: "Disk / is 81% full (44 GB left)" → "disk:/"."""
    if m := re.match(r"Disk (\S+)", text):
        return f"disk:{m.group(1)}"
    if m := re.match(r"(\w+) is at [\d.]+ °C", text):
        return f"temp:{m.group(1).lower()}"
    if text.startswith("Memory"):
        return "memory"
    if "hasn't reported" in text or text.startswith("No system samples"):
        return "sampler"
    return re.sub(r"[\d.]+", "#", text)[:60]


class ServerAlerts:
    def __init__(self, conn: sqlite3.Connection, tz: ZoneInfo, push, url: str = "http://127.0.0.1:8765",
                 link: str | None = None, groups: str = "on", bedtime=None):
        self.conn, self.tz, self.push, self.url = conn, tz, push, url.rstrip("/")
        port = urlparse(self.url).port or 8765
        # The page the tap opens: the dashboard by the machine's name on the tailnet (it answers tailnet addresses).
        self.link = link or f"http://{socket.gethostname()}:{port}"
        self.groups = groups
        self.bedtime = bedtime  # BedtimeService: its plan says when not to push
        self.down_since: datetime | None = None
        self.seen: set[str] = set()  # what the last look found
        conn.executescript(SCHEMA)

    @property
    def enabled(self) -> bool:
        return self.groups != "off"

    async def run(self) -> None:
        if not self.enabled:
            return
        await asyncio.sleep(60)
        while True:
            try:
                await self.tick()
            except Exception:
                log.warning("server alerts: the look failed", exc_info=True)
            await asyncio.sleep(EVERY)

    async def fetch(self) -> tuple[dict, dict]:
        async with httpx.AsyncClient(timeout=10) as http:
            limits, system = await asyncio.gather(http.get(f"{self.url}/api/limits", params={"days": 1}),
                                                  http.get(f"{self.url}/api/system", params={"hours": 1}))
        limits.raise_for_status()
        system.raise_for_status()
        return limits.json(), system.json()

    async def tick(self, now: datetime | None = None) -> list[Alert]:
        """One look. Returns the alerts pushed."""
        now = now or utcnow()
        try:
            limits, system = await self.fetch()
        except Exception as e:
            log.info("server alerts: the dashboard didn't answer: %s", e)
            self.down_since = self.down_since or now
            if now - self.down_since < DOWN_AFTER:
                return []
            found = [Alert("dashboard_down", "dashboard_down", "warning", "Server",
                           "The usage dashboard isn't answering.")]
            return await self._settle(found, now, keys={"dashboard_down"})
        self.down_since = None
        found = []
        if self.groups in ("on", "limits"):
            found += self.limit_alerts(limits, now)
        if self.groups in ("on", "system"):
            found += [Alert(f"system:{shape(a['text'])}", "system", a.get("level") or "warning", "Server", a["text"])
                      for a in system.get("alerts") or [] if isinstance(a, dict) and a.get("text")]
        return await self._settle(found, now)

    def limit_alerts(self, limits: dict, now: datetime) -> list[Alert]:
        out = []
        latest = limits.get("latest") or {}
        week, five = latest.get("week") or {}, latest.get("five") or {}
        if (pct := week.get("live_pct", week.get("pct"))) is not None and (resets := _when(week.get("resets_at"))):
            when = self._local(resets)
            for at, level in ((95, "critical"), (80, "warning")):
                if pct >= at:
                    out.append(Alert(f"week_{at}", f"week_{at}", level, "Claude limits",
                                     f"The weekly limit is at {pct:.0f}%. It resets {when}.", resets.isoformat()))
        if ((pct := five.get("live_pct", five.get("pct"))) is not None and pct >= 90
                and (resets := _when(five.get("resets_at"))) and resets - now > FIVE_LEFT):
            out.append(Alert("five_90", "five_90", "warning", "Claude limits",
                             f"The 5-hour window is at {pct:.0f}%, until {resets.astimezone(self.tz):%H:%M}.",
                             resets.isoformat()))
        forecast = (limits.get("forecast") or {}).get("week") or {}
        hits, resets = _when(forecast.get("hits_at")), _when(forecast.get("resets_at"))
        local = now.astimezone(self.tz)
        if (hits and resets and now < hits < resets - FORECAST_MARGIN
                and FORECAST_HOURS[0] <= local.hour < FORECAST_HOURS[1]):
            out.append(Alert("week_forecast", "week_forecast", "warning", "Claude limits",
                             f"At this pace you run out {self._local(hits)}; the reset is {self._local(resets)}.",
                             local.date().isoformat()))
        return out

    def _local(self, dt: datetime) -> str:
        local = dt.astimezone(self.tz)
        return f"{local:%a} {local:%H:%M}"

    async def _settle(self, found: list[Alert], now: datetime, keys: set[str] | None = None) -> list[Alert]:
        """Push what's new or worse; keep the rest; mark what's gone as cleared. `keys`: the only ones looked at
        (when the dashboard is down, the others stay as they were)."""
        state = {r["key"]: dict(r) for r in self.conn.execute("SELECT * FROM server_alerts")}
        quiet = await self.quiet(now)
        pushed: list[Alert] = []
        held = {a.key for a in found}
        # The weekly 95% says 80% too: never both.
        if "week_95" in held:
            found = [a for a in found if a.key != "week_80"] + [a for a in found if a.key == "week_80"]
        seen, self.seen = self.seen, held if keys is None else self.seen
        for a in found:
            row = state.get(a.key)
            # A limit's window is its reset: once in it, even if the number dipped for a look and came back.
            if (row is not None and row["window"] == a.window and RANK.get(a.level, 1) <= RANK.get(row["level"], 1)
                    and (row["active"] or a.window != "-" or now - datetime.fromisoformat(row["pushed_at"]) < AGAIN_AFTER)):
                self.conn.execute("UPDATE server_alerts SET active = 1 WHERE key = ?", (a.key,))
                continue
            over = state.get("week_95")
            if a.key == "week_80" and (any(p.key == "week_95" for p in pushed)
                                       or (over is not None and over["window"] == a.window)):
                self._keep(a, now)  # said by the 95% one
                continue
            if a.key.startswith(SUSTAINED) and a.key not in seen:
                continue  # a spike: wait for the next look
            if quiet and not (a.level == "critical" and a.key.startswith(NIGHT)):
                continue  # not kept: it goes out after the night if it still holds
            if await self._push(a):
                self._keep(a, now)
                pushed.append(a)
        for key, row in state.items():
            if row["active"] and key not in held and (keys is None or key in keys):
                self.conn.execute("UPDATE server_alerts SET active = 0 WHERE key = ?", (key,))
        if "dashboard_down" not in held and keys is None:
            self.conn.execute("DELETE FROM server_alerts WHERE key = 'dashboard_down'")
        return pushed

    def _keep(self, a: Alert, now: datetime) -> None:
        self.conn.execute("INSERT OR REPLACE INTO server_alerts (key, level, text, window, pushed_at, active) "
                          "VALUES (?, ?, ?, ?, ?, 1)", (a.key, a.level, a.text, a.window, now.isoformat()))

    async def _push(self, a: Alert) -> bool:
        if self.push is None:
            return False
        try:
            return await self.push.send_server(a.key, a.alert, a.level, a.title, a.text, self.link)
        except Exception:
            log.warning("server alerts: the push failed", exc_info=True)
            return False

    async def quiet(self, now: datetime) -> bool:
        """Between bedtime and the wake-up time: tonight's bedtime plan, else 23:30 to 7:30."""
        local = now.astimezone(self.tz)
        plan = None
        if self.bedtime is not None:
            try:
                plan = self.bedtime.stored(self.bedtime.morning(local))
            except Exception:
                plan = None
        if plan and (bed := _when(plan.get("bedtime"), self.tz)) and (wake := _when(plan.get("wake"), self.tz)):
            return bed <= now < wake
        start, end = QUIET
        return local.time() >= start or local.time() < end
