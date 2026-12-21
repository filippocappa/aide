"""Trenitalia's trains and fares through lefrecce.it's own JSON API, the one trenitalia.com's search runs on (public,
no login): every train in a time window in one tool call, with its lowest fare.

Why (2026-12-21): an errand on trenitalia.com fills in the form and reads only the first screen of results, so it
missed later trains (the race's rerun read up to 09:10 of a 07:00–11:00 window) and took two minutes. Buying stays
an errand's job: this only reads.
"""

from __future__ import annotations

import logging
from datetime import date, datetime, time, timedelta
from zoneinfo import ZoneInfo

import httpx

from . import Tool

log = logging.getLogger(__name__)

BASE = "https://www.lefrecce.it/Channels.Website.BFF.WEB/website"
PAGE = 10  # the site's own page size
PAGES = 8  # at most 80 trains a search
HEADERS = {"User-Agent": "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131 Safari/537.36",
           "Accept": "application/json", "Content-Type": "application/json"}


class TrainError(Exception):
    pass


class Trenitalia:
    def __init__(self, tz: ZoneInfo, http: httpx.AsyncClient | None = None):
        self.tz = tz
        self._http = http or httpx.AsyncClient(timeout=20, headers=HEADERS)

    async def station(self, name: str) -> dict:
        """The station (or a city's "all stations") that best fits `name`: an exact name first, else the site's first
        that isn't a bus stop."""
        try:
            r = await self._http.get(f"{BASE}/locations/search", params={"name": name.strip(), "limit": 8},
                                     headers=HEADERS)
            r.raise_for_status()
            found = r.json() or []
        except (httpx.HTTPError, ValueError) as e:
            raise TrainError(f"Trenitalia's station search didn't answer ({e})") from None
        found = [s for s in found if "BUS" not in s["name"].upper()] or found
        if not found:
            raise TrainError(f"Trenitalia has no station called {name!r}")
        exact = [s for s in found if s["name"].lower() == name.strip().lower()]
        return (exact or found)[0]

    async def trains(self, origin: int, destination: int, start: datetime, until: datetime,
                     adults: int = 1) -> list[dict]:
        """Every solution leaving from `start` to `until`, in departure order, a page of the site's at a time."""
        out: list[dict] = []
        seen: set[tuple] = set()
        for page in range(PAGES):
            body = {"departureLocationId": origin, "arrivalLocationId": destination,
                    "departureTime": start.strftime("%Y-%m-%dT%H:%M:00.000"), "adults": adults, "children": 0,
                    "criteria": {"frecceOnly": False, "regionalOnly": False, "noChanges": False,
                                 "order": "DEPARTURE_DATE", "limit": PAGE, "offset": page * PAGE},
                    "advancedSearchRequest": {"bestFare": False}}
            try:
                r = await self._http.post(f"{BASE}/ticket/solutions", json=body, headers=HEADERS)
                r.raise_for_status()
                rows = [s["solution"] for s in (r.json().get("solutions") or [])]
            except (httpx.HTTPError, ValueError, KeyError, TypeError) as e:
                if out:
                    log.warning("Trenitalia's page %d failed (%s): keeping the first %d trains", page, e, len(out))
                    break
                raise TrainError(f"Trenitalia's search didn't answer ({e})") from None
            for s in rows:
                leaves = datetime.fromisoformat(s["departureTime"]).astimezone(self.tz)
                if leaves > until:
                    return out
                key = (s["departureTime"], s["arrivalTime"], tuple(t.get("name") for t in s.get("trains") or []))
                if key in seen:  # the site lists a train twice when two fares differ in name only
                    continue
                seen.add(key)
                out.append(s)
            if len(rows) < PAGE:
                break
        return out


def _line(s: dict, tz: ZoneInfo) -> str:
    leaves = datetime.fromisoformat(s["departureTime"]).astimezone(tz)
    arrives = datetime.fromisoformat(s["arrivalTime"]).astimezone(tz)
    trains = ", ".join(f"{t.get('trainCategory') or t.get('acronym') or ''} {t.get('name') or ''}".strip()
                       for t in s.get("trains") or [])
    changes = max(0, len(s.get("nodes") or []) - 1)
    price = s.get("price") or {}
    fare = f"€{price['amount']:.2f}" if price.get("amount") is not None else "no price shown"
    sale = "" if s.get("status") == "SALEABLE" else f" ({str(s.get('status') or 'not on sale').lower()})"
    return (f"{leaves:%H:%M}–{arrives:%H:%M} ({s.get('duration') or '?'}) {trains}, {s['origin']} → "
            f"{s['destination']}, {'direct' if not changes else f'{changes} change' + ('s' if changes > 1 else '')}"
            f": {fare}{sale}")


def _short(s: dict, tz: ZoneInfo) -> str:
    leaves = datetime.fromisoformat(s["departureTime"]).astimezone(tz)
    arrives = datetime.fromisoformat(s["arrivalTime"]).astimezone(tz)
    trains = ", ".join(f"{t.get('acronym') or ''} {t.get('name') or ''}".strip() for t in s.get("trains") or [])
    return f"{leaves:%H:%M}–{arrives:%H:%M} {trains} from {s['origin']}"


def train_tools(rail: Trenitalia, tz: ZoneInfo) -> list[Tool]:
    async def trenitalia_trains(origin: str, destination: str, day: str, from_time: str | None = None,
                                until_time: str | None = None, adults: int | None = None) -> str:
        d = date.fromisoformat(day.strip())
        start = datetime.combine(d, time.fromisoformat(from_time) if from_time else time(0), tz)
        until = (datetime.combine(d, time.fromisoformat(until_time), tz) if until_time
                 else datetime.combine(d, time(23, 59), tz))
        if until <= start:
            until += timedelta(days=1)
        a, b = await rail.station(origin), await rail.station(destination)
        rows = await rail.trains(a["id"], b["id"], start, until, max(1, adults or 1))
        head = (f"Trenitalia, {d:%a %d %b %Y}, {a['name']} → {b['name']}, leaving {start:%H:%M}–{until:%H:%M}"
                f"{f', {adults} adults' if adults and adults > 1 else ''}")
        if not rows:
            return head + ": no trains on sale in that window."
        priced = [s for s in rows if (s.get("price") or {}).get("amount") is not None and s.get("status") == "SALEABLE"]
        lines = [f"{head}: {len(rows)} trains, all of them (the site's lowest fare each, for the whole party):",
                 *(f"- {_line(s, tz)}" for s in rows)]
        if priced:
            low = min(s["price"]["amount"] for s in priced)
            cheapest = [s for s in priced if s["price"]["amount"] == low]
            fast = min(priced, key=lambda s: datetime.fromisoformat(s["arrivalTime"])
                       - datetime.fromisoformat(s["departureTime"]))
            more = f" and {len(cheapest) - 4} more" if len(cheapest) > 4 else ""
            lines.append(f"Cheapest €{low:.2f}: " + "; ".join(_short(s, tz) for s in cheapest[:4]) + more + ".")
            lines.append(f"Fastest: {_line(fast, tz)}.")
        lines.append("From lefrecce.it, Trenitalia's own search, just now; fares change. Booking is an errand on "
                     "trenitalia.com. Italo isn't in this: it's its own company (italotreno.com).")
        return "\n".join(lines)

    return [Tool(
        "trenitalia_trains",
        "Every Trenitalia train (Frecciarossa, Intercity, Regionale) between two stations on a day, in a time "
        "window, with each one's lowest fare: from Trenitalia's own search, in one call, read-only. Use it for "
        "Trenitalia times and fares instead of opening trenitalia.com; a city's name means all its stations "
        "(\"Torino\", \"Milano\"). Not Italo or coaches.",
        {"type": "object", "additionalProperties": False, "required": ["origin", "destination", "day"],
         "properties": {
             "origin": {"type": "string", "description": "a station or city, e.g. \"Torino\", \"Torino Porta Susa\""},
             "destination": {"type": "string"},
             "day": {"type": "string", "description": "YYYY-MM-DD"},
             "from_time": {"type": ["string", "null"], "description": "leaving from, HH:MM (local); default 00:00"},
             "until_time": {"type": ["string", "null"], "description": "leaving until, HH:MM; default the day's end"},
             "adults": {"type": ["integer", "null"]}}},
        trenitalia_trains,
        step=lambda a: f"Looking up trains to {a.get('destination') or '…'}")]
