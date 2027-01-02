"""Reminder tools. Deleting waits for the user's OK; everything else runs immediately."""

import logging
from dataclasses import dataclass, field
from datetime import datetime
from typing import Awaitable, Callable
from zoneinfo import ZoneInfo

from ..reminders import PROXIMITIES, Place, Reminder, ReminderStore
from ..shapes import reminder_json
from . import Tool, ToolOutput

DUE_HELP = "Local time as YYYY-MM-DDTHH:MM. Omit for a reminder with no time."
LIST_HELP = ("An Apple Reminders list by name, as list_reminders shows them (e.g. a shopping list). "
             "Omit for the default list.")
PLACE_HELP = ("For a reminder that alerts on arriving at or leaving a place (\"when I get home\"): \"home\" (the "
              "home address in settings), \"here\" (where the phone is now), or an address or a place to find on "
              "Google Maps. For a place known from memory (uni, the gym, work), pass its address from memory.")
PLACE_NAME_HELP = "A short name for the place, shown in the alert (\"Home\", \"Uni\"). Default: the place found."
WHEN_HELP = "arrive (the default) or leave the place."
RADIUS_HELP = "How close counts as there, in metres (100 to 5000). Omit for the phone's own (about 100 m)."
HOME_WORDS = {"home", "casa", "house", "my home", "at home", "a casa"}
HERE_WORDS = {"here", "qui", "where i am"}

log = logging.getLogger(__name__)


@dataclass
class PlaceFinder:
    """Turns what the user said ("home", "here", an address) into a Place's name and coordinates (#56).
    `locate(query, near)` is Google Maps' (None without a key), `here()` the phone's last fix; both are set once
    the server has them, after the tools are made."""
    home: str | None = None
    locate: Callable[..., Awaitable[dict | None]] | None = None
    here: Callable[[], Awaitable[tuple[float, float] | None]] | None = None
    address_near: Callable[..., Awaitable[str | None]] | None = None
    _found: dict = field(default_factory=dict)  # query → {name, lat, lon}: home isn't looked up every time

    async def find(self, text: str) -> tuple[str, float, float]:
        """(name, lat, lon). ValueError saying what to ask the user when it can't be found."""
        query = " ".join(text.split())
        key = query.casefold()
        if key in HERE_WORDS:
            fix = await self.here() if self.here else None
            if fix is None:
                raise ValueError("where the phone is isn't known (location off, or no recent fix): ask where")
            name = None
            if self.address_near:
                try:
                    name = await self.address_near(*fix)
                except Exception:
                    log.warning("reminders: no address near the phone", exc_info=True)
            return name or "Here", fix[0], fix[1]
        is_home = key in HOME_WORDS
        if is_home:
            if not self.home:
                raise ValueError("no home address is set: ask the user for it, or pass it from memory")
            query = self.home
        if self.locate is None:
            raise ValueError("places can't be looked up (no Google Maps key): a place reminder can't be set")
        found = self._found.get(query.casefold())
        if found is None:
            near = None
            if not is_home and self.here:
                try:
                    near = await self.here()
                except Exception:
                    near = None
            found = await self.locate(query, near)
            if found is None:
                raise ValueError(f"couldn't find {text!r} on Maps: ask the user for the address")
            self._found[query.casefold()] = found
        return ("Home" if is_home else found["name"]), float(found["lat"]), float(found["lon"])


def _obj(properties: dict, required: list[str]) -> dict:
    return {"type": "object", "properties": properties, "required": required, "additionalProperties": False}


def reminder_tools(store: ReminderStore, tz: ZoneInfo, places: PlaceFinder | None = None) -> list[Tool]:
    places = places or PlaceFinder()

    def check(when: str | None, radius_m: float | None) -> None:
        if when is not None and when not in PROXIMITIES:
            raise ValueError("when must be arrive or leave")
        if radius_m is not None and not 100 <= radius_m <= 5000:
            raise ValueError("radius_m must be between 100 and 5000 metres")

    async def place_of(place: str, place_name: str | None, when: str | None, radius_m: float | None) -> Place:
        check(when, radius_m)
        name, lat, lon = await places.find(place)
        return Place((place_name or "").strip() or name, lat, lon, radius_m, when or "arrive")

    def parse_due(value: str | None) -> datetime | None:
        if value is None:
            return None
        dt = datetime.fromisoformat(value)
        return dt.replace(tzinfo=tz) if dt.tzinfo is None else dt

    def fmt(r: Reminder) -> str:
        when = f"{r.due_at.astimezone(tz):%a %d %b %H:%M} · " if r.due_at else "" if r.location else "no time · "
        state = " · done" if r.completed else ""
        listed = f" · {r.list}" if r.list and r.list != store.default_list() else ""
        where = f" · {r.location.describe()}" if r.location else ""
        line = f"[{r.id}] {when}{r.title}{where}{state}{listed}"
        return line + (f"\n    notes: {r.notes[:200]}" if r.notes else "")

    def find(reminder_id: str) -> Reminder:
        rem = store.get(reminder_id)
        if rem is None or rem.deleted:
            raise KeyError(f"no reminder with id {reminder_id}")
        return rem

    def cards(text: str, reminders: list[Reminder]) -> ToolOutput:
        return ToolOutput(text, {"type": "reminders", "reminders": [reminder_json(r, tz) for r in reminders]})

    def lists_line() -> str:
        known, default = store.lists(), store.default_list()
        return "Lists: " + ", ".join(f"{n} (default)" if n == default else n for n in known) if known else ""

    async def create_reminder(title: str, due: str | None = None, notes: str | None = None,
                              list: str | None = None, place: str | None = None, place_name: str | None = None,
                              when: str | None = None, radius_m: float | None = None) -> str:
        in_list = store.resolve_list(list) if list else None
        location = await place_of(place, place_name, when, radius_m) if place and place.strip() else None
        rem = store.create(title, parse_due(due), notes or "", in_list, location)
        return cards("Created: " + fmt(rem), [rem])

    async def list_reminders(list: str | None = None) -> str:
        open_ = store.open(store.resolve_list(list) if list else None)
        head = lists_line()
        if not open_:
            return "\n".join(filter(None, [head, f"No open reminders in {list}." if list else "No open reminders."]))
        return cards("\n".join(filter(None, [head, *(fmt(r) for r in open_)])), open_)

    async def update_reminder(reminder_id: str, title: str | None = None, due: str | None = None,
                              notes: str | None = None, clear_due: bool = False, list: str | None = None,
                              place: str | None = None, place_name: str | None = None, when: str | None = None,
                              radius_m: float | None = None, clear_place: bool = False) -> str:
        old = find(reminder_id)
        changes = {k: v for k, v in (("title", title), ("notes", notes)) if v is not None}
        if list:
            changes["list"] = store.resolve_list(list)
        if clear_due:
            changes["due_at"] = None
        elif due is not None:
            changes["due_at"] = parse_due(due)
        if clear_place:
            changes["location"] = None
        elif place and place.strip():
            changes["location"] = await place_of(place, place_name, when, radius_m)
        elif old.location and (place_name or when or radius_m is not None):  # the same place, told differently
            check(when, radius_m)
            was = old.location
            changes["location"] = Place((place_name or "").strip() or was.name, was.lat, was.lon,
                                        radius_m if radius_m is not None else was.radius_m, when or was.proximity)
        elif place_name or when or radius_m is not None:
            raise ValueError("this reminder has no place yet: give place too")
        rem = store.update(reminder_id, **changes)
        return cards("Updated: " + fmt(rem), [rem])

    async def complete_reminder(reminder_id: str) -> str:
        find(reminder_id)
        rem = store.update(reminder_id, completed=True)
        return cards("Completed: " + fmt(rem), [rem])

    async def delete_reminder(reminder_id: str) -> str:
        rem = find(reminder_id)
        store.delete(reminder_id)
        return f"Deleted the reminder “{rem.title}”."

    async def describe_delete(reminder_id: str) -> str:
        rem = find(reminder_id)
        when = f" ({rem.due_at.astimezone(tz):%a %d %b %H:%M})" if rem.due_at else ""
        return f"Delete reminder '{rem.title}'{when}"

    rid = {"reminder_id": {"type": "string"}}
    in_list = {"list": {"type": "string", "description": LIST_HELP}}
    at_place = {"place": {"type": "string", "description": PLACE_HELP},
                "place_name": {"type": "string", "description": PLACE_NAME_HELP},
                "when": {"type": "string", "enum": list(PROXIMITIES), "description": WHEN_HELP},
                "radius_m": {"type": "number", "description": RADIUS_HELP}}
    return [
        Tool("create_reminder", "Create a reminder. It goes to Apple Reminders on the user's iPhone, which alerts "
             "them at the due time, or on arriving at or leaving a place (\"remind me when I get home\": "
             "place home; \"when I leave uni\": when leave). Things to buy go in their shopping list if they "
             "have one. Runs immediately.",
             _obj({"title": {"type": "string"}, "due": {"type": "string", "description": DUE_HELP},
                   "notes": {"type": "string"}, **in_list, **at_place}, ["title"]), create_reminder),
        Tool("list_reminders", "List open (not completed) reminders, from every Apple Reminders list or just one, "
             "after the names of the lists. Each starts with its id in brackets; one outside the default list "
             "ends with its list.",
             _obj(in_list, []), list_reminders),
        Tool("update_reminder", "Change a reminder's title, time, notes or place, or move it to another list. "
             "Runs immediately.",
             _obj({**rid, "title": {"type": "string"}, "due": {"type": "string", "description": DUE_HELP},
                   "notes": {"type": "string"},
                   "clear_due": {"type": "boolean", "description": "Remove the due time"}, **in_list, **at_place,
                   "clear_place": {"type": "boolean", "description": "Remove the place: no alert on arriving or "
                                   "leaving"}},
                  ["reminder_id"]),
             update_reminder),
        Tool("complete_reminder", "Mark a reminder as done. Runs immediately.", _obj(rid, ["reminder_id"]),
             complete_reminder),
        Tool("delete_reminder", "Delete a reminder. Needs the user's confirmation: it is queued, and runs only "
             "when the user taps Confirm in the app.", _obj(rid, ["reminder_id"]),
             delete_reminder, confirm=True, describe=describe_delete, target_arg="reminder_id"),
    ]
