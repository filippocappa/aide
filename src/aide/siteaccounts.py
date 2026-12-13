"""Whether Aide's own browser is still logged in on each site (2026-12-13, errands that can be trusted).

An errand on a shop found out it was logged out only half-way through, and then waited for the user in the live view.
Now each site with a profile in the browser (`Browser.sites()`) is looked at once a day, and after a login: its home
page opened in a page of its own (`check:{site}`), its text read by the fast model ("in", "out" or "unknown", and the
name it greets the user with), the page closed again. The Browser page shows it, an errand's first phase is told
(`line`: log in first, with need_user, before the rest), and a site that was logged in and isn't any more gets one
line in Aide's home chat, no push.
"""

from __future__ import annotations

import asyncio
import json
import logging
import re
import sqlite3
from datetime import datetime, timedelta
from typing import TYPE_CHECKING, Callable
from zoneinfo import ZoneInfo

from .browser import Browser, BrowserError
from .db import utcnow
from .engine import ask_text

if TYPE_CHECKING:
    from .agent import Agent
    from .engine import Engine

log = logging.getLogger(__name__)

EVERY = timedelta(hours=24)  # a site's next look
TICK = 30 * 60  # how often the loop wakes
STATES = ("in", "out", "unknown")

SCHEMA = """
CREATE TABLE IF NOT EXISTS site_accounts (
    site TEXT PRIMARY KEY,
    state TEXT NOT NULL,
    who TEXT,
    checked_at TEXT NOT NULL,
    changed_at TEXT NOT NULL
);
"""

PROMPT = """You look at a website's page, as text, opened in a browser that may be logged in to the user's account.
Say whether it is: "in" when the page shows the account (a greeting with a name, "Il mio account", "Esci", "Logout", \
"Account e liste" with a name, orders; a menu's link with the user's name), "out" when it offers to log in or sign up instead ("Accedi", "Sign in", \
"Log in", "Registrati", "Ciao, accedi"), "unknown" when the page doesn't say (an error, a bot check, a page with \
neither).
Reply with JSON only: {"state": "in" | "out" | "unknown", "who": the name the page greets the user with, or null}"""

SIGNED_IN = re.compile(r"\b(esci|logout|log out|sign out|disconnetti|il mio account|my account|i miei ordini|"
                       r"your orders)\b", re.I)
SIGNED_OUT = re.compile(r"\b(accedi|sign in|log ?in|registrati|create account|crea (il tuo )?account)\b", re.I)


def guess(text: str) -> str:
    """The state from the words alone, when the model can't say."""
    inside, outside = bool(SIGNED_IN.search(text)), bool(SIGNED_OUT.search(text))
    return "in" if inside and not outside else "out" if outside and not inside else "unknown"


class SiteAccounts:
    def __init__(self, conn: sqlite3.Connection, tz: ZoneInfo, browser: Browser, client=None, model: str = "",
                 engine: "Engine | None" = None):
        self.conn, self.tz, self.browser = conn, tz, browser
        self.client, self.model, self.engine = client, model, engine
        self.agent: "Agent | None" = None
        self.busy: Callable[[str], bool] = lambda site: False  # an errand is on this site now: not checked meanwhile
        self._later: set[str] = set()
        conn.executescript(SCHEMA)

    # -- what the others read ------------------------------------------------------

    def get(self, site: str) -> dict | None:
        row = self.conn.execute("SELECT * FROM site_accounts WHERE site = ?", (site,)).fetchone()
        if row is None:
            return None
        r = dict(row)
        return {"state": r["state"], "who": r["who"], "checked_at": self._local(r["checked_at"]),
                "changed_at": self._local(r["changed_at"])}

    def line(self, site: str) -> str | None:
        """What an errand's first phase is told about its site's login, else None."""
        a = self.get(site)
        if a is None or a["state"] == "unknown":
            return None
        when = datetime.fromisoformat(a["checked_at"]).strftime("%a %d %b %H:%M")
        if a["state"] == "in":
            return (f"Aide's browser was logged in on {site} at its last look ({when})"
                    + (f", as {a['who']}" if a["who"] else "") + ".")
        return (f"Aide's browser was NOT logged in on {site} at its last look ({when}). If this errand needs the "
                "user's account there (an order, a booking, their data), open the site and call need_user with why "
                "login first, before searching or filling anything in, so the user logs in once at the start.")

    def forget(self, site: str) -> None:
        self.conn.execute("DELETE FROM site_accounts WHERE site = ?", (site,))

    def later(self, site: str) -> None:
        """Look again soon (the user just logged in, or closed the live view): at the loop's next turn."""
        self._later.add(site)
        if self._wake is not None:
            self._wake.set()

    _wake: asyncio.Event | None = None

    # -- the looks -----------------------------------------------------------------

    async def run(self) -> None:
        self._wake = asyncio.Event()
        await asyncio.sleep(120)  # after the start's own work
        while True:
            try:
                await self.sweep()
            except Exception:
                log.warning("site accounts: the sweep failed", exc_info=True)
            try:
                await asyncio.wait_for(self._wake.wait(), TICK)
                await asyncio.sleep(20)  # a login's redirects settle first
            except asyncio.TimeoutError:
                pass
            self._wake.clear()

    async def sweep(self) -> list[str]:
        """Each site with a profile whose last look is a day old, or that asked for one (`later`)."""
        now, done = utcnow(), []
        for s in self.browser.sites():
            site = s["site"]
            last = self.conn.execute("SELECT checked_at FROM site_accounts WHERE site = ?", (site,)).fetchone()
            due = site in self._later or last is None or now - datetime.fromisoformat(last[0]) >= EVERY
            if not due or self.busy(site) or s["open"] and site not in self._later:
                continue  # an open profile is in use: looked at another time
            self._later.discard(site)
            await self.check(site)
            done.append(site)
        return done

    async def check(self, site: str) -> dict:
        """Open the site's home page in its own page, read whether it's logged in, close it, keep the answer."""
        owner, text = f"check:{site}", ""
        try:
            for url in (f"https://www.{site}/", f"https://{site}/"):  # edumeter.it answers only on www
                try:
                    await self.browser.open(owner, url)
                    break
                except BrowserError as ex:
                    log.info("site accounts: %s didn't open (%s)", url, ex)
            else:
                url = None
            if url:
                await asyncio.sleep(3)  # a greeting drawn after the load
                # The listing too: on a phone-sized page the account link sits in a closed menu, out of the text.
                text = await self.browser.text(owner) + "\n\n" + await self.browser.read(owner)
        except BrowserError as ex:
            log.info("site accounts: %s couldn't be read (%s)", site, ex)
        finally:
            try:
                await self.browser.close(owner)
            except Exception:
                pass
        state, who = await self._read(site, text) if text.strip() else ("unknown", None)
        return await self._keep(site, state, who)

    async def _read(self, site: str, text: str) -> tuple[str, str | None]:
        page = " ".join(text.split())[:12000]
        try:
            out = await ask_text(self.engine, self.client, self.model, PROMPT, f"Site: {site}\n\n{page}", 800,
                                 small=True)
            found = json.loads(out[out.index("{"):out.rindex("}") + 1])
            state = found.get("state") if found.get("state") in STATES else "unknown"
            who = (found.get("who") or "").strip()[:40] or None
            return state, who if state == "in" else None
        except Exception:
            log.info("site accounts: the model didn't read %s, guessing from the words", site, exc_info=True)
            return guess(page), None

    async def _keep(self, site: str, state: str, who: str | None) -> dict:
        before = self.get(site)
        now = utcnow().isoformat()
        if state == "unknown" and before is not None:
            # A page that doesn't say keeps what was known: only the time of the look moves.
            self.conn.execute("UPDATE site_accounts SET checked_at = ? WHERE site = ?", (now, site))
            return self.get(site)
        changed = before is None or before["state"] != state
        self.conn.execute(
            "INSERT INTO site_accounts (site, state, who, checked_at, changed_at) VALUES (?, ?, ?, ?, ?) "
            "ON CONFLICT(site) DO UPDATE SET state = excluded.state, who = excluded.who, "
            "checked_at = excluded.checked_at, changed_at = CASE WHEN site_accounts.state = excluded.state "
            "THEN site_accounts.changed_at ELSE excluded.changed_at END",
            (site, state, who, now, now))
        if changed:
            log.info("site accounts: %s is %s", site, state)
        if before is not None and before["state"] == "in" and state == "out" and self.agent is not None:
            try:  # one line, no push: it matters at the next errand there, not now
                await self.agent.post(self.agent.home_chat(), f"[Aide's browser is logged out of {site}]",
                                      f"My browser isn't logged in on {site} any more. Before the next errand there, "
                                      "log in again from Settings → Browser.")
            except Exception:
                log.warning("site accounts: couldn't say %s logged out", site, exc_info=True)
        return self.get(site)

    def _local(self, ts: str) -> str:
        return datetime.fromisoformat(ts).astimezone(self.tz).isoformat(timespec="seconds")

