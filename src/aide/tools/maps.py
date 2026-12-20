"""Google Maps: places (Places API (New) Text Search) and travel times (Routes API). Read-only.

Plain HTTP with an API key. Field masks keep each request to the fields shown, which is what Google bills.
"""

import hashlib
import logging
import math
import re
import time
from collections.abc import Awaitable, Callable
from datetime import datetime, timedelta
from pathlib import Path
from urllib.parse import urlencode
from zoneinfo import ZoneInfo

import httpx

from .. import usage
from . import Tool, ToolOutput

log = logging.getLogger(__name__)

PLACES_URL = "https://places.googleapis.com/v1/places:searchText"
NEARBY_URL = "https://places.googleapis.com/v1/places:searchNearby"
ROUTES_URL = "https://routes.googleapis.com/directions/v2:computeRoutes"
PLACE_FIELDS = ("places.id,places.displayName,places.formattedAddress,places.rating,places.userRatingCount,"
                "places.currentOpeningHours.openNow,places.currentOpeningHours.weekdayDescriptions,"
                "places.currentOpeningHours.periods,"
                "places.googleMapsUri,places.location,places.priceLevel,places.primaryTypeDisplayName,"
                "places.photos.name,places.nationalPhoneNumber,places.websiteUri")
PHOTO_URL = "https://places.googleapis.com/v1/{name}/media"
PHOTO_NAME = re.compile(r"places/[A-Za-z0-9_-]+/photos/[A-Za-z0-9_-]+")
PRICES = {"PRICE_LEVEL_FREE": "Free", "PRICE_LEVEL_INEXPENSIVE": "€", "PRICE_LEVEL_MODERATE": "€€",
          "PRICE_LEVEL_EXPENSIVE": "€€€", "PRICE_LEVEL_VERY_EXPENSIVE": "€€€€"}
ROUTE_FIELDS = ("routes.duration,routes.staticDuration,routes.distanceMeters,"
                "routes.legs.steps.transitDetails")
MAX_PLACES = 5
MODES = {"drive": ("DRIVE", "driving"), "walk": ("WALK", "walking"),
         "transit": ("TRANSIT", "transit"), "bicycle": ("BICYCLE", "bicycling")}

# Routes API vehicle types, as the app's line badges name them (Tram, Metro, Train, Bus).
VEHICLES = {"TRAM": "Tram", "LIGHT_RAIL": "Tram", "MONORAIL": "Tram", "SUBWAY": "Metro", "METRO_RAIL": "Metro",
            "RAIL": "Train", "HEAVY_RAIL": "Train", "COMMUTER_TRAIN": "Train", "HIGH_SPEED_TRAIN": "Train",
            "LONG_DISTANCE_TRAIN": "Train"}

TIME_HELP = "Local time as YYYY-MM-DDTHH:MM, or HH:MM for today."
HERE = "here"  # origin or near: where the user's phone is
NEARBY = 1500  # metres: the circle a search "here" is biased to


def _obj(properties: dict, required: list[str]) -> dict:
    return {"type": "object", "properties": properties, "required": required, "additionalProperties": False}


class GoogleMaps:
    def __init__(self, api_key: str, http: httpx.AsyncClient | None = None, photos: Path | None = None):
        self._key = api_key
        self._http = http or httpx.AsyncClient(timeout=30)
        self._photos = photos  # where place photos are kept once fetched (a place card's picture)

    async def photo(self, name: str) -> bytes | None:
        """A place's photo (`places/…/photos/…`, from a place card), 640 px wide, JPEG; fetched once, then kept.
        None for a name that isn't one, or when Google has none."""
        if not PHOTO_NAME.fullmatch(name):
            return None
        kept = self._photos / (hashlib.sha256(name.encode()).hexdigest()[:32] + ".jpg") if self._photos else None
        if kept and kept.exists():
            return kept.read_bytes()
        started = time.monotonic()
        r = await self._http.get(PHOTO_URL.format(name=name), params={"maxWidthPx": 640},
                                 headers={"X-Goog-Api-Key": self._key}, follow_redirects=True)
        usage.record("google_maps", "photo", ms=round((time.monotonic() - started) * 1000), ok=r.status_code < 400)
        if r.status_code >= 400 or not r.content:
            return None
        if kept:
            kept.parent.mkdir(parents=True, exist_ok=True)
            kept.write_bytes(r.content)
        return r.content

    async def _post(self, url: str, fields: str, body: dict) -> dict:
        started = time.monotonic()
        r = await self._http.post(url, json=body, headers={"X-Goog-Api-Key": self._key, "X-Goog-FieldMask": fields})
        usage.record("google_maps", url.rsplit("/", 1)[-1], ms=round((time.monotonic() - started) * 1000),
                     ok=r.status_code < 400)
        if r.status_code >= 400:
            try:
                message = r.json()["error"]["message"]
            except (ValueError, KeyError, TypeError):
                message = r.text[:200]
            raise RuntimeError(f"Google Maps error {r.status_code}: {message}")
        return r.json()

    async def search_places(self, query: str, open_now: bool, center: tuple[float, float] | None = None) -> list[dict]:
        body: dict = {"textQuery": query, "pageSize": MAX_PLACES, "languageCode": "en-GB"}  # hours as 19:30
        if center:
            body["locationBias"] = {"circle": {"center": {"latitude": center[0], "longitude": center[1]},
                                               "radius": NEARBY}}
        if open_now:
            body["openNow"] = True
        return (await self._post(PLACES_URL, PLACE_FIELDS, body)).get("places", [])

    async def locate(self, query: str, near: tuple[float, float] | None = None, radius: float = 20_000) -> dict | None:
        """Where a place is: {name, lat, lon}, the best match (near a point, when given), or None."""
        body: dict = {"textQuery": query, "pageSize": 1}
        if near:
            body["locationBias"] = {"circle": {"center": {"latitude": near[0], "longitude": near[1]}, "radius": radius}}
        places = (await self._post(PLACES_URL, "places.displayName,places.location", body)).get("places", [])
        if not places or "location" not in places[0]:
            return None
        p = places[0]
        return {"name": (p.get("displayName") or {}).get("text") or query,
                "lat": p["location"]["latitude"], "lon": p["location"]["longitude"]}

    async def address_near(self, lat: float, lon: float, radius: float = 300) -> str | None:
        """The street address closest to a point, as "Piazza Castello 34, Torino", or None. (The Geocoding API
        isn't needed: the nearest place's address is near enough.)"""
        body = {"maxResultCount": 1, "rankPreference": "DISTANCE",
                "locationRestriction": {"circle": {"center": {"latitude": lat, "longitude": lon}, "radius": radius}}}
        places = (await self._post(NEARBY_URL, "places.formattedAddress,places.addressComponents", body)).get(
            "places", [])
        if not places:
            return None
        parts = {t: c["longText"] for c in places[0].get("addressComponents", []) for t in c.get("types", [])}
        street = " ".join(p for p in (parts.get("route"), parts.get("street_number")) if p)
        town = parts.get("locality") or parts.get("administrative_area_level_3")
        if street and town:
            return f"{street}, {town}"
        return places[0].get("formattedAddress") or None

    async def route(self, body: dict) -> dict | None:
        routes = await self.routes(body)
        return routes[0] if routes else None

    async def routes(self, body: dict) -> list[dict]:
        """Every route Maps gives: one, or a few with `computeAlternativeRoutes`."""
        return (await self._post(ROUTES_URL, ROUTE_FIELDS, body)).get("routes", [])


def _seconds(duration: str | None) -> int:
    return int(float(duration.rstrip("s"))) if duration else 0  # protobuf Duration, e.g. "1234s"


def _human(seconds: int) -> str:
    minutes = round(seconds / 60)
    if minutes < 60:
        return f"{max(minutes, 1)} min"
    return f"{minutes // 60} h {minutes % 60:02d} min" if minutes % 60 else f"{minutes // 60} h"


def _distance(meters: int) -> str:
    return f"{meters} m" if meters < 1000 else f"{meters / 1000:.1f} km"


def _metres(a: tuple[float, float], b: tuple[float, float]) -> int:
    """As the crow flies."""
    la1, lo1, la2, lo2 = map(math.radians, (*a, *b))
    h = math.sin((la2 - la1) / 2) ** 2 + math.cos(la1) * math.cos(la2) * math.sin((lo2 - lo1) / 2) ** 2
    return round(2 * 6_371_000 * math.asin(math.sqrt(h)))


_RANGE = re.compile(r"(\d{1,2}):(\d{2})\s*([ap])?\.?m?\.?\s*[\u2013-]\s*(\d{1,2}):(\d{2})\s*([ap])?\.?m?\.?", re.I)
_AT = re.compile(r"\b(\d{1,2}):(\d{2})\s*([ap])\.?m\.?", re.I)


def _minutes(h: str, m: str, half: str | None) -> int:
    hour = int(h) % 12 + (12 if half and half.lower() == "p" else 0) if half else int(h)
    return hour * 60 + int(m)


def clock24(text: str) -> str:
    """Google's hours in 24-hour time, as the user reads them: "12:00 – 2:30 pm" is "12:00 – 14:30" (en-GB still
    gives am and pm, the first time of a range taking the second's half when it has none)."""
    text = text.replace("\u202f", " ").replace("\u2009", " ").replace("\xa0", " ")

    def hhmm(t: int) -> str:
        return f"{t // 60 % 24:02d}:{t % 60:02d}"

    def span(m: re.Match) -> str:
        h1, m1, a1, h2, m2, a2 = m.groups()
        if not (a1 or a2):
            return m.group(0)
        end = _minutes(h2, m2, a2 or a1)
        start = _minutes(h1, m1, a1 or a2)
        if not a1 and start > end:
            start = _minutes(h1, m1, "a")
        return f"{hhmm(start)} \u2013 {hhmm(end)}"

    text = _RANGE.sub(span, text)
    return _AT.sub(lambda m: hhmm(_minutes(*m.groups())), text)


def hours_note(p: dict, when: datetime, asked: bool = False) -> str | None:
    """Whether a place is open at `when` (local, aware) and until when, from today's periods: "open until 23:00",
    "closed now, opens 19:00 (until 23:00)", "closed all day". `asked` says "at 21:00" instead of "now". None when
    Google gave no periods."""
    hours = p.get("currentOpeningHours") or {}
    periods = hours.get("periods") or []
    if not periods:
        return None
    label = f"at {when:%H:%M}" if asked else "now"
    week = 7 * 1440
    here = ((when.weekday() + 1) % 7) * 1440 + when.hour * 60 + when.minute  # minutes since Sunday 00:00
    spans = []
    for q in periods:
        o, c = q.get("open"), q.get("close")
        if not o:
            continue
        if not c:  # open all the time
            return "open 24 hours"
        start = o.get("day", 0) * 1440 + o.get("hour", 0) * 60 + o.get("minute", 0)
        end = c.get("day", 0) * 1440 + c.get("hour", 0) * 60 + c.get("minute", 0)
        spans.append((start, end if end > start else end + week))

    def hhmm(m: int) -> str:
        return f"{m % 1440 // 60:02d}:{m % 60:02d}"

    for start, end in spans:
        for off in (0, week):
            if start <= here + off < end:
                return f"open {label} until {hhmm(end)}"
    later = sorted((start - here if start >= here else start + week - here, start, end) for start, end in spans)
    if later:
        wait, start, end = later[0]
        if wait < 1440 - (here % 1440):
            return f"closed {label}, opens {hhmm(start)} (until {hhmm(end)})"
    return f"closed {label}, not open again today"


def place_card(p: dict, weekday: int, origin: tuple[float, float] | None) -> dict:
    """A place as the app's card draws it (docs/API.md, Chat, attachments, `places`)."""
    hours = p.get("currentOpeningHours") or {}
    days = hours.get("weekdayDescriptions") or []
    at = p.get("location") or {}
    spot = (at["latitude"], at["longitude"]) if "latitude" in at and "longitude" in at else None
    url = p.get("googleMapsUri")
    return {
        "id": p.get("id") or p.get("displayName", {}).get("text", "?"),
        "name": p.get("displayName", {}).get("text", "?"),
        "kind": (p.get("primaryTypeDisplayName") or {}).get("text"),
        "address": p.get("formattedAddress"),
        "rating": p.get("rating"), "ratings": p.get("userRatingCount"),
        "price": PRICES.get(p.get("priceLevel")),
        "open_now": hours.get("openNow"),
        "today": clock24(days[weekday].split(": ", 1)[-1]) if len(days) == 7 else None,
        "distance": _metres(origin, spot) if origin and spot else None,
        "photo": next((ph["name"] for ph in p.get("photos") or [] if ph.get("name")), None),
        "url": url.split("&g_mp=")[0] if url else None,
        "phone": p.get("nationalPhoneNumber"), "website": p.get("websiteUri"),
        "lat": spot[0] if spot else None, "lon": spot[1] if spot else None,
    }


def _iso(dt: datetime) -> str:
    return dt.astimezone(ZoneInfo("UTC")).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def maps_tools(maps: GoogleMaps, tz: ZoneInfo, home: str | None,
               here: Callable[[], Awaitable[tuple[float, float] | None]] | None = None) -> list[Tool]:
    """`here` gives where the phone is, (lat, lon), or None when that isn't known."""
    def place_or_home(value: str | None, what: str) -> str:
        if value and value.strip():
            return value.strip()
        if not home:
            raise ValueError(f"no home address is set: ask the user for the {what}")
        return home

    async def phone(value: str | None) -> tuple[float, float] | None:
        """The phone's position when value is "here"; None for any other value."""
        if (value or "").strip().lower() != HERE:
            return None
        fix = await here() if here else None
        if fix is None:
            raise ValueError("where the user is isn't known (location is off in the app, or the last fix is "
                             "over 2 hours old): ask where they are")
        return fix

    def parse_time(value: str) -> datetime:
        now = datetime.now(tz)
        if re.fullmatch(r"\d{1,2}:\d{2}", value.strip()):
            h, m = map(int, value.split(":"))
            return now.replace(hour=h, minute=m, second=0, microsecond=0)
        dt = datetime.fromisoformat(value)
        return dt.replace(tzinfo=tz) if dt.tzinfo is None else dt.astimezone(tz)

    def local(timestamp: str) -> datetime:
        return datetime.fromisoformat(timestamp.replace("Z", "+00:00")).astimezone(tz)

    def clock(dt: datetime) -> str:
        return f"{dt:%H:%M}" if dt.date() == datetime.now(tz).date() else f"{dt:%a %d %b %H:%M}"

    async def find_places(query: str, open_now: bool | None = None, near: str | None = None,
                          at: str | None = None) -> str:
        when = parse_time(at) if at else None
        if center := await phone(near):
            where = "where you are"
            found = await maps.search_places(query, bool(open_now), center)
        else:
            where = place_or_home(near, "area to search")
            found = await maps.search_places(f"{query} near {where}", bool(open_now))
            if found:  # the distances on the cards are from there
                try:
                    if spot := await maps.locate(where):
                        center = (spot["lat"], spot["lon"])
                except Exception:
                    log.warning("maps: couldn't place %r for the distances", where, exc_info=True)
        if not found:
            return "No places found." + (" (Only places open now were searched.)" if open_now else "")
        weekday = (when or datetime.now(tz)).weekday()  # weekdayDescriptions start on Monday
        cards = [place_card(p, weekday, center) for p in found]
        out = []
        for p, card in zip(found, cards):
            if when and (n := hours_note(p, when, asked=True)):
                card["open_now"] = n.startswith("open")  # the card's badge says the asked time, not now
            line = p.get("displayName", {}).get("text", "?")
            if card["kind"]:
                line += f" · {card['kind']}"
            if rating := p.get("rating"):
                line += f" · ★{rating}" + (f" ({p['userRatingCount']})" if p.get("userRatingCount") else "")
            if card["price"]:
                line += f" · {card['price']}"
            if card["distance"] is not None:
                line += f" · {_distance(card['distance'])} away"
            hours = p.get("currentOpeningHours") or {}
            if note := hours_note(p, when or datetime.now(tz), asked=bool(when)):
                line += f" · {note}"
            elif "openNow" in hours:
                line += " · open now" if hours["openNow"] else " · closed now"
            line += f"\n   {p.get('formattedAddress', '')}"
            if (days := hours.get("weekdayDescriptions")) and len(days) == 7:
                line += f"\n   {'That day' if when else 'Today'}: {clock24(days[weekday].split(': ', 1)[-1])}"
            if url := p.get("googleMapsUri"):
                line += f"\n   {url.split('&g_mp=')[0]}"  # g_mp is Google's tracking blob; the cid is the link
            out.append(line)
        return ToolOutput(f"Near {where}:\n" + "\n".join(out) + "\n\n(The user also sees cards, which don't replace the answer: "
                          "name each place worth going to in **bold** with whether it's open (at the time asked) and until when, "
                          "its distance and a few words on what it is, in a line each, three at most. No links.)", {"type": "places", "places": cards})

    async def travel_time(destination: str, origin: str | None = None, mode: str | None = None,
                          departure_time: str | None = None, arrival_time: str | None = None) -> str:
        mode = mode or "drive"
        if mode not in MODES:
            raise ValueError(f"mode must be one of {', '.join(MODES)}")
        if departure_time and arrival_time:
            raise ValueError("give a departure time or an arrival time, not both")
        if arrival_time and mode != "transit":
            raise ValueError("an arrival time works only for transit; give a departure time instead")
        if fix := await phone(origin):
            start, link_start = "where you are", f"{fix[0]:.6f},{fix[1]:.6f}"
            start_point: dict = {"location": {"latLng": {"latitude": fix[0], "longitude": fix[1]}}}
        else:
            start = link_start = place_or_home(origin, "starting point")
            start_point = {"address": start}
        travel_mode, url_mode = MODES[mode]
        body: dict = {"origin": start_point, "destination": {"address": destination}, "travelMode": travel_mode}
        if mode == "drive":
            body["routingPreference"] = "TRAFFIC_AWARE"
        when = None
        if departure_time or arrival_time:
            when = parse_time(departure_time or arrival_time)
            if when < datetime.now(tz) - timedelta(minutes=1):
                raise ValueError(f"{when:%a %d %b %H:%M} is in the past")
            stamp = when.astimezone(ZoneInfo("UTC")).strftime("%Y-%m-%dT%H:%M:%SZ")
            body["departureTime" if departure_time else "arrivalTime"] = stamp

        route = await maps.route(body)
        link = "https://www.google.com/maps/dir/?" + urlencode(
            {"api": 1, "origin": link_start, "destination": destination, "travelmode": url_mode})
        if route is None:
            return f"No {mode} route found from {start} to {destination}.\n{link}"

        seconds = _seconds(route.get("duration"))
        distance = route.get("distanceMeters", 0)
        line = f"{mode.capitalize()} from {start} to {destination}: {_human(seconds)}"
        usual = None
        if mode == "drive":
            usual = _seconds(route.get("staticDuration")) or None
            if usual and abs(seconds - usual) >= 120:
                line += f" with traffic ({_human(usual)} without)"
        line += f", {_distance(distance)}."
        out = [line]
        depart = arrive = None
        if mode != "transit":
            depart = when if when and departure_time else datetime.now(tz)
            arrive = depart + timedelta(seconds=seconds)
            if when and departure_time:
                out.append(f"Leaving {clock(when)}, arriving about {clock(arrive)}.")

        card_rides = []
        if mode == "transit":
            rides = [s["transitDetails"] for leg in route.get("legs", []) for s in leg.get("steps", [])
                     if s.get("transitDetails")]
            for t in rides:
                stops, tl = t.get("stopDetails", {}), t.get("transitLine", {})
                name = tl.get("nameShort") or tl.get("name") or "?"
                vehicle = tl.get("vehicle", {}).get("name", {}).get("text", "")
                towards = f" towards {t['headsign']}" if t.get("headsign") else ""
                dep = local(stops["departureTime"]) if stops.get("departureTime") else None
                arr = local(stops["arrivalTime"]) if stops.get("arrivalTime") else None
                board, alight = stops.get("departureStop", {}).get("name"), stops.get("arrivalStop", {}).get("name")
                out.append(f"- {vehicle + ' ' if vehicle else ''}{name}{towards}: "
                           f"{clock(dep) if dep else '?'} from {board or '?'}, {clock(arr) if arr else '?'} at "
                           f"{alight or '?'}")
                card_rides.append({
                    "line": name, "vehicle": VEHICLES.get(tl.get("vehicle", {}).get("type", ""), "Bus"),
                    "towards": t.get("headsign") or None, "from": board, "depart": _iso(dep) if dep else None,
                    "to": alight, "arrive": _iso(arr) if arr else None})
            if rides and rides[0].get("stopDetails", {}).get("departureTime"):
                first = local(rides[0]["stopDetails"]["departureTime"])
                out.insert(1, f"First departure {clock(first)}.")
            elif not rides:
                out.append("No transit rides on this route (it's walking only).")
            depart = next((local(r["depart"]) for r in card_rides[:1] if r["depart"]), None)
            arrive = next((local(r["arrive"]) for r in card_rides[-1:] if r["arrive"]), None)
        out.append("The app shows this route as a card with a button to open it in Maps (no link to paste).")
        card = {
            "id": hashlib.sha1(f"{mode}|{link_start}|{destination}|{departure_time}|{arrival_time}".encode())
            .hexdigest()[:12],
            "mode": mode, "from": start, "to": destination, "duration": seconds, "usual": usual,
            "distance": distance, "depart": _iso(depart) if depart else None,
            "arrive": _iso(arrive) if arrive else None, "rides": card_rides, "url": link}
        return ToolOutput("\n".join(out), {"type": "routes", "routes": [card]})

    return [
        Tool("find_places", "Find places with Google Maps: restaurants, bars, shops, pharmacies, stations. Returns "
             f"up to {MAX_PLACES} with name, kind, rating and reviews, price, walking-ish distance from the search centre, "
             "whether it's open (now, or at `at`) and until when, address, the day's hours and a Google Maps link. "
             "The app also shows cards, but they don't replace the answer. Whenever the user asks about opening "
             "(\"stasera\", \"tonight\", \"domani\"), pass `at` with that time (21:00 for tonight, and the date for "
             "another day) and say for each place whether it's open then and until when, plus its distance (\"circa "
             "450 m\"), rating and what it is: a line each, up to three places, no links, never a place the "
             "results don't have. Searches near the user's home unless near is given (a landmark or address, or "
             "\"here\": near the user's phone).",
             _obj({"query": {"type": "string", "description": "What to look for, e.g. 'pharmacy', 'sushi'"},
                   "open_now": {"type": "boolean", "description": "Only places open right now (not for tonight or later: use at)"},
                   "at": {"type": "string", "description": f"When the user wants it open. {TIME_HELP}"},
                   "near": {"type": "string",
                            "description": "Address or place to search around, or \"here\" for where the "
                                           "user's phone is; default the user's home"}},
                  ["query"]), find_places, step=lambda a: f"Looking on Maps for {a.get('query', 'places')}"),
        Tool("travel_time", "How long it takes to get somewhere, with Google Maps. Driving includes live traffic; "
             "transit lists the lines and departure times. The app shows the route as a card (time, distance, rides and a "
             "button to open it in Maps), so answer in a line and don't paste the link.",
             _obj({"destination": {"type": "string", "description": "Address or place name"},
                   "origin": {"type": "string", "description": "Address or place name, or \"here\" for where "
                                                         "the user's phone is; default the user's home"},
                   "mode": {"type": "string", "enum": list(MODES), "description": "default drive"},
                   "departure_time": {"type": "string", "description": f"Leave at this time. {TIME_HELP}"},
                   "arrival_time": {"type": "string",
                                    "description": f"Arrive by this time (transit only). {TIME_HELP}"}},
                  ["destination"]), travel_time, step=lambda a: f"Checking the way to {a.get('destination', 'there')}"),
    ]
