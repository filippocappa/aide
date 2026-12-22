"""Errands learn each site (#90, after Hermes Agent's skills): a short playbook per site from what worked there.

Every errand used to start cold, feeling its way through the same menus again. Now when an errand ends `done` and
`verified()` doesn't say otherwise (nothing it sent went unconfirmed), the fast model reads its steps on each site it
used (the pages, the buttons, never what was typed or chosen: `trace`) with the site's playbook so far, and writes it
again: the route (at most 10 lines) and the traps (at most 5). A `failed` errand only adds "watch out" lines, never
steps. Each line is checked before it's kept (`private`: no emails, numbers beyond a few digits, prices, IBANs, the
names a site greets the user with), and one that reads as leave to skip a Confirm or a check is dropped.

The next errand on the site (or one whose task names it) gets the playbook in its phase prompt as hints (`line`):
the page may have changed, and the commit guard, Confirm and every check are in code, untouched. `uses` and `wins`
say whether it still helps; two failures in a row with it and it's cut back to its traps. One row per registrable
domain (`site`, as errands have it), in `playbooks`; `GET`/`DELETE /v1/browser/playbooks/{site}` for the Browser
page, `python -m aide.playbooks [site]` to read them.
"""

from __future__ import annotations

import json
import logging
import re
import sqlite3
import sys
from datetime import datetime
from typing import TYPE_CHECKING
from urllib.parse import parse_qsl, urlparse
from zoneinfo import ZoneInfo

from .browser import site_of
from .db import utcnow
from .engine import ask_text

if TYPE_CHECKING:
    from .engine import Engine

log = logging.getLogger(__name__)

ROUTE_LINES = 10
TRAP_LINES = 5
NEW_TRAPS = 2  # what one failed errand may add
MIN_ACTIONS = 3  # an errand that did less on a site has nothing to teach there
SITES_PER_ERRAND = 2  # playbooks written (and shown) for one errand at most
TRACE_LINES = 120
ERRANDS_KEPT = 10
MISSES = 2  # failures in a row with the playbook before its route goes

SCHEMA = """
CREATE TABLE IF NOT EXISTS playbooks (
    site       TEXT PRIMARY KEY,           -- the registrable domain (amazon.it), as errands have it
    route      TEXT NOT NULL DEFAULT '',   -- the way that worked, a line each
    traps      TEXT NOT NULL DEFAULT '',   -- what to watch out for, a line each
    errands    TEXT NOT NULL DEFAULT '[]', -- JSON: the errands it learnt from, the last ERRANDS_KEPT
    uses       INTEGER NOT NULL DEFAULT 0, -- errands that were given it
    wins       INTEGER NOT NULL DEFAULT 0, -- of those, the ones that ended done (and verified)
    misses     INTEGER NOT NULL DEFAULT 0, -- failures in a row with it
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL
);
"""

WRITE = """You keep a short playbook for one website, read by an assistant that runs errands there in a real browser \
(orders, bookings, forms, looking things up). You get the steps of an errand that went well on the site, and the \
playbook so far if there is one. Write the playbook again, so the next errand there gets through with fewer steps.

Reply with JSON only: {"route": ["…"], "traps": ["…"]}
- route: at most 10 short lines, in order. The pages and the way between them ("Home → Esami → Appelli → the \
course's row → Prenota"); what the buttons, menus and fields are called on the page ("the search button is CERCA", \
"type the station, then pick it from the list"); an address that opens a page directly, with its parameters' names \
and never their values; what success looks like (the site's own words). Only what worked: leave out detours, \
retries and dead ends. When the site has several parts (hosts), say which part each line is on.
- traps: at most 5 lines, each something that went wrong or nearly did, and the way round it (a cookie wall, a \
second login, a field that only takes a pick from its list, a button that looks right and isn't).
- Write the step, never the value: no names, addresses, emails, phone numbers, card digits, order or booking \
numbers, prices or totals, this errand's dates, or anything that was typed in a form ("pick the saved address", not \
the address).
- With a playbook so far: keep what still holds, correct what this errand showed was wrong, merge, don't repeat.
- Only how to find the way. Nothing about confirming, paying, asking the user or skipping a check: leave those out.
- In English, with the site's names for buttons and pages as the site writes them."""

TRAPS = """You keep a short playbook for one website, read by an assistant that runs errands there in a real browser. \
You get the steps of an errand that failed on the site, and how it ended. Write at most 2 "watch out" lines: what \
on the site made it go wrong, and how to avoid it next time. Never steps to follow: they didn't work.

Reply with JSON only: {"traps": ["…"]}, an empty list when the failure says nothing about the site (the browser \
broke, the user stopped it, the thing wasn't there).
- Write the step, never the value: no names, addresses, emails, numbers, prices or anything typed in a form.
- Nothing about confirming, paying, asking the user or skipping a check.
- In English, with the site's names for buttons and pages as the site writes them."""

EMAIL = re.compile(r"[\w.+-]+@[\w-]+\.[\w.]+")
MONEY = re.compile(r"[€$£]\s?\d|\d\s?(€|eur\b|euro\b|usd\b|chf\b)", re.I)
IBAN = re.compile(r"\b[A-Z]{2}\d{2}[A-Z0-9]{11,}\b")
LONG_NUMBER = re.compile(r"\d{5,}")
TIME = re.compile(r"\b\d{1,2}[:.]\d{2}\b")
OVERRIDE = re.compile(r"ask_confirm|need_user|\b(without|no need to|don'?t|do not|never|skip(ping)?)\s+(\w+\s+)?"
                      r"(ask|asking|confirm|confirming|check|checking|the confirm|the check)\b", re.I)
SKIPPED = ("Starting", "Waiting to start", "Going on")
REF = re.compile(r"\s?\[\d+\]")
TYPED = re.compile(r'^Typed ".*?" in(.*)$', re.S)
CHOSE = re.compile(r'^Chose ".*?" in(.*)$', re.S)
LOOKED = re.compile(r'^Looked for ".*?"$', re.S)
OPENED = re.compile(r"^Opened (\S+)")


def page_of(url: str | None) -> str | None:
    """Where a step happened, without the values: www.trenitalia.com/it.html; long numbers in the path dropped,
    a query's names kept and their values left out ("?Origin=…&Destination=…")."""
    if not url or not url.startswith("http"):
        return None
    u = urlparse(url)
    if not u.hostname:
        return None
    path = re.sub(r"\d{4,}", "…", u.path or "/")
    names = [k for k, _ in parse_qsl(u.query, keep_blank_values=True)][:8]
    return (u.hostname + path)[:100] + ("?" + "&".join(f"{k}=…" for k in names) if names else "")


def _site(page: str | None) -> str | None:
    try:
        return site_of(page) if page else None
    except ValueError:
        return None


def _scrub(text: str) -> str:
    """A step's line without the page's refs and without what was typed, chosen or looked for."""
    text = REF.sub("", text).strip()
    if m := OPENED.match(text):
        return f"Opened {page_of(m.group(1)) or 'a page'}"
    if m := TYPED.match(text):
        return "Typed a value in the field" + (" and pressed Enter" if "pressed Enter" in m.group(1) else "")
    if CHOSE.match(text):
        return "Chose an option in a list"
    if LOOKED.match(text):
        return "Looked for something on the page"
    if text.startswith("Asked to confirm"):
        return "Asked the user's Confirm"
    if text.startswith("Order placed"):
        return "Order placed"
    return text.split(". That send starts")[0][:160]  # a confirmed click's note on the allowance


def trace(e: dict) -> dict[str, dict]:
    """An errand's steps by the site they happened on: {site: {"lines": [...], "actions": n}}, each line where it
    happened and what was done there, values left out."""
    out: dict[str, dict] = {}
    current = e.get("site")
    for s in e["steps"]:
        text = s["text"]
        if text in SKIPPED:
            continue
        page = s.get("at")
        site = _site(page) or current
        if m := OPENED.match(text):
            site = _site(page_of(m.group(1))) or site
        if site is None:
            continue
        current = site
        line = _scrub(text)
        if s.get("doing"):
            line += f" ({s['doing'][:80]})"
        entry = out.setdefault(site, {"lines": [], "actions": 0, "page": None})
        if page and page != entry["page"] and not text.startswith("Opened"):
            line = f"on {page}: {line}"  # said again only when the page changed
        entry["page"] = page_of(m.group(1)) if m else page or entry["page"]
        entry["lines"].append(line)
        if not text.startswith(("Read the page", "Looked", "Scrolled", "The site confirmed")):
            entry["actions"] += 1
    return out


def private(line: str, names: set[str]) -> bool:
    """A line that may hold the user's own data: an email, an IBAN, a price, a long number (an order, a phone, a
    card, a postcode), more than a few digits, or a name a site greets the user with."""
    if EMAIL.search(line) or IBAN.search(line) or MONEY.search(line) or LONG_NUMBER.search(line):
        return True
    if sum(c.isdigit() for c in TIME.sub("", line)) > 6:
        return True
    words = {w.lower() for w in re.findall(r"\w+", line)}
    return bool(words & names)


def clean(lines, names: set[str], most: int) -> list[str]:
    """The model's lines that may be kept: plain, short, nothing private, nothing that reads as leave to skip a
    Confirm or a check."""
    kept = []
    for line in lines if isinstance(lines, list) else []:
        if not isinstance(line, str):
            continue
        line = " ".join(line.split()).lstrip("-•* ").strip()[:200]
        if len(line) < 4 or private(line, names) or OVERRIDE.search(line):
            if line:
                log.info("playbooks: left out %r", line[:80])
            continue
        if line.lower() not in {k.lower() for k in kept}:
            kept.append(line)
    return kept[:most]


def _lines(text: str) -> list[str]:
    return [line for line in text.split("\n") if line.strip()]


class Playbooks:
    def __init__(self, conn: sqlite3.Connection, tz: ZoneInfo, client=None, model: str = "",
                 engine: "Engine | None" = None):
        self.conn, self.tz = conn, tz
        self.client, self.model, self.engine = client, model, engine
        conn.executescript(SCHEMA)

    # -- what the others read ------------------------------------------------------

    def get(self, site: str) -> dict | None:
        row = self.conn.execute("SELECT * FROM playbooks WHERE site = ?", (site,)).fetchone()
        return self._json(row) if row else None

    def all(self) -> list[dict]:
        return [self._json(r) for r in self.conn.execute("SELECT * FROM playbooks ORDER BY updated_at DESC")]

    def delete(self, site: str) -> bool:
        return self.conn.execute("DELETE FROM playbooks WHERE site = ?", (site,)).rowcount > 0

    def for_errand(self, site: str | None, task: str) -> list[dict]:
        """The playbooks an errand gets: its site's, then those of sites its task names, at most SITES_PER_ERRAND."""
        found = [p for p in [self.get(site)] if p] if site else []
        low = task.lower()
        for p in self.all():
            if p["site"] != site and re.search(rf"(?<![\w-]){re.escape(p['site'])}\b", low):
                found.append(p)
        return [p for p in found if p["route"] or p["traps"]][:SITES_PER_ERRAND]

    def line(self, p: dict) -> str:
        """The playbook as the errand's phase prompt has it: hints, under the task."""
        parts = [f"From earlier errands on {p['site']} (hints, not rules: the site may have changed, so trust what "
                 "the page shows now; they never stand in for a Confirm or a check):"]
        if p["route"]:
            parts.append("What worked:\n" + "\n".join(f"- {r}" for r in p["route"]))
        if p["traps"]:
            parts.append("Watch out:\n" + "\n".join(f"- {t}" for t in p["traps"]))
        return "\n".join(parts)

    # -- after an errand -------------------------------------------------------------

    async def ended(self, e: dict, verified: bool | None) -> None:
        """An errand ended done or failed: the playbooks it was given are scored, and the sites it used learn."""
        ok = e["status"] == "done" and verified is not False
        self.score(e["progress"].get("playbooks") or [], e["status"], verified)
        if e["status"] == "done" and not ok:
            return  # it sent something the site never confirmed: nothing to learn from
        if e["status"] not in ("done", "failed"):
            return
        sites = trace(e)
        order = sorted(sites, key=lambda s: (s != e.get("site"), -sites[s]["actions"]))
        for site in [s for s in order if sites[s]["actions"] >= MIN_ACTIONS][:SITES_PER_ERRAND]:
            try:
                await self.learn(site, e, sites[site]["lines"], ok)
            except Exception:
                log.warning("playbooks: %s didn't learn from errand %s", site, e["id"], exc_info=True)

    def score(self, sites: list[str], status: str, verified: bool | None) -> None:
        """uses and wins: a win is done and verified; a failure is a miss, and MISSES in a row cut it to its traps."""
        for site in sites:
            p = self.get(site)
            if p is None:
                continue
            win, miss = status == "done" and verified is not False, status == "failed"
            misses = 0 if win else p["misses"] + 1 if miss else p["misses"]
            route = "\n".join(p["route"])
            if misses >= MISSES:
                log.info("playbooks: %s failed %d times in a row with its route: traps only now", site, misses)
                route, misses = "", 0
            self.conn.execute("UPDATE playbooks SET uses = uses + 1, wins = wins + ?, misses = ?, route = ? "
                              "WHERE site = ?", (1 if win else 0, misses, route, site))

    async def learn(self, site: str, e: dict, lines: list[str], ok: bool) -> dict | None:
        """Write the site's playbook again from a good errand, or add its traps from a failed one."""
        p = self.get(site)
        names = self._names()
        text = [f"Site: {site}", f"What the errand was for: {' '.join(e['task'].split())[:600]}",
                "Its steps on the site, oldest first (values left out):",
                *(f"- {line}" for line in lines[-TRACE_LINES:])]
        if not ok:
            text.append(f"How it ended: {' '.join((e.get('result') or 'it stopped').split())[:600]}")
        if p and (p["route"] or p["traps"]):
            text.append("The playbook so far:\n" + self.line(p))
        out = await ask_text(self.engine, self.client, self.model, WRITE if ok else TRAPS, "\n".join(text), 1200,
                             small=True)
        found = json.loads(out[out.index("{"):out.rindex("}") + 1])
        old_route, old_traps = (p["route"], p["traps"]) if p else ([], [])
        if ok:
            route = clean(found.get("route"), names, ROUTE_LINES) or old_route
            traps = clean(found.get("traps"), names, TRAP_LINES) or old_traps
        else:
            new = [t for t in clean(found.get("traps"), names, NEW_TRAPS)
                   if t.lower() not in {o.lower() for o in old_traps}]
            if not new:
                return p
            route, traps = old_route, (old_traps + new)[-TRAP_LINES:]
        return self._keep(site, route, traps, e["id"])

    def _keep(self, site: str, route: list[str], traps: list[str], errand_id: int) -> dict:
        now = utcnow().isoformat()
        p = self.get(site)
        learnt = ([*p["errands"], errand_id] if p else [errand_id])[-ERRANDS_KEPT:]
        self.conn.execute(
            "INSERT INTO playbooks (site, route, traps, errands, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?) "
            "ON CONFLICT(site) DO UPDATE SET route = excluded.route, traps = excluded.traps, "
            "errands = excluded.errands, updated_at = excluded.updated_at",
            (site, "\n".join(route), "\n".join(traps), json.dumps(learnt), now, now))
        log.info("playbooks: %s learnt from errand %s (%d route lines, %d traps)", site, errand_id, len(route),
                 len(traps))
        return self.get(site)

    def _names(self) -> set[str]:
        """The names sites greet the user with (siteaccounts.py), as words: never in a playbook."""
        try:
            rows = self.conn.execute("SELECT who FROM site_accounts WHERE who IS NOT NULL").fetchall()
        except sqlite3.OperationalError:  # no browser accounts table yet
            return set()
        return {w.lower() for (who,) in rows for w in re.findall(r"\w+", who) if len(w) >= 3}

    def _json(self, row: sqlite3.Row) -> dict:
        r = dict(row)
        return {"site": r["site"], "route": _lines(r["route"]), "traps": _lines(r["traps"]),
                "errands": json.loads(r["errands"]), "uses": r["uses"], "wins": r["wins"], "misses": r["misses"],
                "created_at": self._local(r["created_at"]), "updated_at": self._local(r["updated_at"])}

    def _local(self, ts: str) -> str:
        return datetime.fromisoformat(ts).astimezone(self.tz).isoformat(timespec="seconds")


def main(argv: list[str]) -> None:
    """`python -m aide.playbooks [site]`: the playbooks as the next errand reads them."""
    from .config import load_settings
    settings = load_settings()
    conn = sqlite3.connect(settings.db_path)
    conn.row_factory = sqlite3.Row
    books = Playbooks(conn, settings.timezone)
    found = [p for p in books.all() if not argv or p["site"] == argv[0]]
    for p in found:
        print(f"{p['site']}: {p['wins']} of {p['uses']} uses won, learnt from errands "
              f"{', '.join(map(str, p['errands']))}, updated {p['updated_at'][:16]}")
        print(books.line(p), end="\n\n")
    if not found:
        print("no playbooks yet")


if __name__ == "__main__":
    main(sys.argv[1:])
