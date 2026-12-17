"""iCloud Calendar over CalDAV. Synchronous: tools call it through asyncio.to_thread."""

import functools
import logging
import pickle
import queue
import subprocess
import sys
import threading
import time
import uuid
from urllib.parse import quote
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from datetime import date, datetime, timedelta, timezone
from typing import Protocol

import caldav
from caldav.elements.ical import CalendarColor
import niquests
import icalendar

log = logging.getLogger(__name__)

ICLOUD_URL = "https://caldav.icloud.com/"
# A listing is kept this long, and reads of the same window asked meanwhile share it: the apps ask for the same week a
# dozen times as they open, and those reads took turns on the one iCloud session (13 at once: 13 s, 2026-12-16).
# Aide's own changes drop them; one made in Calendar on a device shows within this.
FRESH = 30.0
# A window of a week or more is read as the blocks of BLOCK days it falls in (Mondays from BLOCK_EPOCH, local time),
# each kept as a window is: the app's week cards each ask for another week, and seven reads at once took 5 s
# (2026-12-17). Shorter windows (a day's agenda, a digest's day) are read as they are.
BLOCK = 28
BLOCK_EPOCH = date(2026, 1, 5)
# Every listing's per-calendar requests go through these threads. A pool per listing made seven reads at once 56
# threads unrolling repeating events in Python, and the API's event loop barely got the GIL: every request, a chat's
# history too, waited 1-2 s (2026-12-17).
_POOL = ThreadPoolExecutor(max_workers=8, thread_name_prefix="icloud")


@dataclass(frozen=True)
class CalEvent:
    uid: str
    calendar: str
    title: str
    start: date | datetime  # date for all-day events
    end: date | datetime
    location: str = ""
    notes: str = ""
    recurring: bool = False
    color: str = ""  # the calendar's colour as #RRGGBB, when iCloud gives one

    @property
    def all_day(self) -> bool:
        return not isinstance(self.start, datetime)


class RecurringEventError(Exception):
    pass


class Events(list):
    """A listing of events, with the calendars that couldn't be read this time (`unread`). A caller that tells
    "not in the calendar" from what's missing should check it: those calendars' events aren't absent, just unknown."""

    def __init__(self, events=(), unread=()):
        super().__init__(events)
        self.unread = frozenset(unread)


def unread(found) -> frozenset[str]:
    """The calendars a listing couldn't read (none for backends that don't say)."""
    return getattr(found, "unread", frozenset())


class CalendarBackend(Protocol):
    def calendars(self) -> list[str]: ...
    def events(self, start: datetime, end: datetime) -> list[CalEvent]: ...
    def get(self, uid: str) -> CalEvent | None: ...
    def create(self, calendar: str, title: str, start: date | datetime, end: date | datetime,
               location: str = "", notes: str = "") -> CalEvent: ...
    def update(self, uid: str, *, start: date | datetime | None = None, end: date | datetime | None = None,
               calendar: str | None = None, title: str | None = None, location: str | None = None,
               notes: str | None = None) -> CalEvent: ...
    def delete(self, uid: str) -> None: ...


def _event_from_component(comp, calendar: str, color: str = "") -> CalEvent:
    start = comp.decoded("DTSTART")
    if "DTEND" in comp:
        end = comp.decoded("DTEND")
    elif "DURATION" in comp:
        end = start + comp.decoded("DURATION")
    else:
        end = start
    return CalEvent(
        uid=str(comp.get("UID")),
        calendar=calendar,
        title=str(comp.get("SUMMARY", "(no title)")),
        start=start,
        end=end,
        location=str(comp.get("LOCATION", "")),
        notes=str(comp.get("DESCRIPTION", "")),
        recurring="RRULE" in comp or "RECURRENCE-ID" in comp,
        color=color,
    )


def _hex(color) -> str:
    """iCloud's calendar-color (#RRGGBBAA) as #RRGGBB; "" when it isn't one."""
    s = str(color or "").strip()
    return s[:7].upper() if len(s) in (7, 9) and s.startswith("#") else ""


def _blocks(start: datetime, end: datetime) -> list[datetime]:
    """The starts of the BLOCK-day blocks that cover [start, end), at local midnight in start's time zone."""
    tz = start.tzinfo
    first = (start.date() - BLOCK_EPOCH).days // BLOCK
    out = []
    n = first
    while True:
        day = BLOCK_EPOCH + timedelta(days=n * BLOCK)
        b = datetime.combine(day, datetime.min.time(), tz)
        if b >= end:
            return out
        out.append(b)
        n += 1


def _overlaps(ev: CalEvent, start: datetime, end: datetime) -> bool:
    """Whether the event falls in [start, end), as CalDAV's time range has it: an all-day day at local midnight, an
    event with no length when it starts in the window."""
    def moment(v: date | datetime) -> datetime:
        if isinstance(v, datetime):
            return v if v.tzinfo else v.replace(tzinfo=start.tzinfo)
        return datetime.combine(v, datetime.min.time(), start.tzinfo)
    s, e = moment(ev.start), moment(ev.end)
    if e <= s:
        return start <= s < end
    return s < end and e > start


class _Read:
    """One listing of a window: being read (`ready` unset) or read at `at`."""

    def __init__(self, generation: int):
        self.generation = generation
        self.ready = threading.Event()
        self.at = 0.0
        self.found: "Events | None" = None
        self.error: BaseException | None = None


def _changes(method):
    """A write: the listings kept from before it are dropped once it's done (or failed half-way)."""
    @functools.wraps(method)
    def write(self, *args, **kwargs):
        try:
            return method(self, *args, **kwargs)
        finally:
            self._forget()
    return write


class _Elsewhere:
    """Listings read in processes of their own (`python -m aide.calworker`), each logged in to iCloud itself: parsing
    the events (icalendar, all Python) took the GIL from the API's event loop, so every request waited while the app's
    week cards loaded, 1-2 s (2026-12-17). Each process does one listing at a time and hands back plain CalEvents."""

    def __init__(self, email: str, app_password: str, size: int = 2):
        self._auth = (email, app_password)
        self._idle: queue.Queue[subprocess.Popen | None] = queue.Queue()
        for _ in range(size):
            self._idle.put(self._start())  # started now: each finds the calendars while Aide starts

    def _start(self) -> subprocess.Popen:
        proc = subprocess.Popen([sys.executable, "-m", "aide.calworker"], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        pickle.dump(self._auth, proc.stdin)
        proc.stdin.flush()
        return proc

    def listing(self, start: datetime, end: datetime) -> tuple[list, frozenset, dict, bool]:
        """(events, calendars not read, uid -> where, whether the calendar list was lost). Raises what the listing
        raised there; OSError or EOFError when the process failed (it's started again next time)."""
        proc = self._idle.get()
        try:
            if proc is None or proc.poll() is not None:
                proc = self._start()
            pickle.dump((start, end), proc.stdin)
            proc.stdin.flush()
            ok, *answer = pickle.load(proc.stdout)
        except BaseException:
            if proc is not None:
                proc.kill()
            proc = None
            raise
        finally:
            self._idle.put(proc)
        if not ok:
            raise answer[0]
        return tuple(answer)


def serve_listings(inp, out) -> None:
    """The worker's side of `_Elsewhere`: the login, then a listing for each window asked for, until stdin closes."""
    email, password = pickle.load(inp)
    cal = ICloudCalendar(email, password)
    try:
        cal.calendars()
    except Exception:
        log.exception("calendar worker: couldn't list the calendars yet")
    while True:
        try:
            start, end = pickle.load(inp)
        except EOFError:
            return
        try:
            found = cal._listing(start, end)
            reply = (True, list(found), found.unread, {e.uid: cal._where[e.uid] for e in found if e.uid in cal._where},
                     cal._calendars is None)
            data = pickle.dumps(reply)
        except Exception as e:
            try:
                data = pickle.dumps((False, e))
            except Exception:
                data = pickle.dumps((False, RuntimeError(f"{type(e).__name__}: {e}")))
        out.write(data)
        out.flush()


class ICloudCalendar:
    def __init__(self, email: str, app_password: str, elsewhere: bool = False):
        """`elsewhere`: listings are read and parsed in worker processes (`_Elsewhere`), not this one."""
        self._elsewhere = _Elsewhere(email, app_password) if elsewhere else None
        self.client = caldav.DAVClient(url=ICLOUD_URL, username=email, password=app_password, features="icloud")
        # niquests tries HTTP/3 (QUIC over UDP) with iCloud, and receiving fails on this host with
        # "OSError: [Errno 90] Message too long". Plain HTTPS over TCP works everywhere.
        self.client.session = niquests.Session(multiplexed=self.client.session.multiplexed, disable_http3=True)
        self._calendars: dict[str, caldav.Calendar] | None = None
        self._colors: dict[str, str] = {}
        # The first request logs in: iCloud answers 401 and caldav retries with the password. Two threads doing that
        # at once fail the second one (the password is set by then, so it doesn't retry), as at every startup.
        self._first = threading.Lock()
        # uid -> (calendar name, URL), remembered from listings. iCloud rejects lookups by UID
        # (412 on the REPORT that event_by_uid sends), so events are fetched by URL instead.
        self._where: dict[str, tuple[str, str]] = {}
        self._failing: set[str] = set()  # calendars whose last read failed, logged once until they work again
        self._reads: dict[tuple[datetime, datetime], _Read] = {}  # listings kept (FRESH) or under way, by window
        self._reading = threading.Lock()
        self._generation = 0  # one more at each write: a listing from before it isn't handed out again

    def _cals(self) -> dict[str, caldav.Calendar]:
        # Cached for the process lifetime; restart Aide after adding a calendar.
        with self._first:
            if self._calendars is None:
                self._calendars = self._discover()
        return self._calendars

    def _discover(self) -> dict[str, caldav.Calendar]:
        def describe(cal):
            # Reminders lists are calendars too; keep only those that hold events.
            try:
                color = _hex(cal.get_property(CalendarColor()))
            except Exception:  # the colour is only for the app's cards
                color = ""
            return cal.get_display_name(), "VEVENT" in cal.get_supported_components(), color

        cals = self.client.principal().calendars()
        with ThreadPoolExecutor(max_workers=8) as pool:
            info = list(pool.map(describe, cals))
        found = {name: cal for (name, events, _), cal in zip(info, cals) if events}
        self._colors = {name: color for name, events, color in info if events and color}
        log.info("iCloud calendars: %s", ", ".join(found))
        return found

    def calendars(self) -> list[str]:
        return list(self._cals())

    def color(self, calendar: str) -> str:
        self._cals()
        return self._colors.get(calendar, "")

    def _ev(self, comp, calendar: str) -> CalEvent:
        return _event_from_component(comp, calendar, self._colors.get(calendar, ""))

    def events(self, start: datetime, end: datetime) -> Events:
        """Every calendar's events in the window. A week or more comes from the BLOCK-day blocks it falls in."""
        if end - start < timedelta(days=7):
            return self._window(start, end)
        blocks = _blocks(start, end)
        found = [self._window(b, b + timedelta(days=BLOCK)) for b in blocks]
        seen: set[tuple] = set()
        out = []
        for listing in found:
            for ev in listing:
                key = (ev.uid, ev.start, ev.calendar)
                if key not in seen and _overlaps(ev, start, end):
                    seen.add(key)
                    out.append(ev)
        return Events(out, unread=frozenset().union(*(unread(f) for f in found)))

    def _window(self, start: datetime, end: datetime) -> Events:
        """Every calendar's events in the window, read once for everyone asking for that window at the same time and
        then kept FRESH seconds (until Aide changes an event; only when every calendar answered)."""
        key = (start, end)
        now = time.monotonic()
        with self._reading:
            self._reads = {k: r for k, r in self._reads.items() if not r.ready.is_set() or now - r.at < FRESH}
            read = self._reads.get(key)
            # Not kept: a read that failed, or left a calendar out (tried again next time).
            mine = read is None or read.generation != self._generation or (
                read.ready.is_set() and (read.error is not None or bool(read.found.unread)))
            if mine:
                read = self._reads[key] = _Read(self._generation)
        if mine:
            try:
                read.found = self._listing_elsewhere(start, end) if getattr(self, "_elsewhere", None) \
                    else self._listing(start, end)
            except BaseException as e:
                read.error = e
            finally:
                read.at = time.monotonic()
                read.ready.set()
        else:
            read.ready.wait()
        if read.error is not None:
            raise read.error
        return Events(read.found, unread=read.found.unread)

    def _listing_elsewhere(self, start: datetime, end: datetime) -> Events:
        """`_listing` in a worker process; here when the worker itself failed."""
        try:
            events, missing, where, lost = self._elsewhere.listing(start, end)
        except (OSError, EOFError, pickle.UnpicklingError) as e:
            log.warning("calendar worker failed (%s: %s); reading here", type(e).__name__, e)
            return self._listing(start, end)
        self._where.update(where)
        if lost:  # a calendar gone or moved in iCloud: this process finds them again too, before its next write
            with self._first:
                self._calendars = None
        return Events(events, unread=missing)

    def _forget(self) -> None:
        with self._reading:
            self._generation += 1
            self._reads.clear()

    def _listing(self, start: datetime, end: datetime) -> Events:
        """Every calendar's events in the window, from iCloud. One calendar iCloud won't answer for (gone, moved: a 404) doesn't
        fail the rest: it's left out and named in `unread`, and the calendar list is found again next time. Raises
        only when no calendar could be read."""
        def one(name: str, cal: caldav.Calendar) -> list[CalEvent] | caldav.error.DAVError:
            try:
                found = cal.search(event=True, start=start, end=end, expand=True)
            except caldav.error.DAVError as e:
                return e
            events = [self._ev(obj.icalendar_component, name) for obj in found]
            for ev, obj in zip(events, found):
                self._where[ev.uid] = (name, str(obj.url))
            return events

        cals = self._cals()
        # One request per calendar; in parallel, since iCloud users often have a dozen (on the shared threads).
        results = dict(zip(cals, _POOL.map(lambda item: one(*item), cals.items())))
        failed = {name: r for name, r in results.items() if isinstance(r, caldav.error.DAVError)}
        for name, err in failed.items():
            if name not in self._failing:
                log.warning("calendar %r couldn't be read (%s: %s); the others' events still come back",
                            name, type(err).__name__, err)
        self._failing = set(failed)
        if any(isinstance(e, caldav.error.NotFoundError) for e in failed.values()):
            with self._first:
                if self._calendars is cals:
                    self._calendars = None  # gone or moved in iCloud: discover them again on the next read
        if failed and len(failed) == len(results):
            raise next(iter(failed.values()))
        return Events((ev for r in results.values() if not isinstance(r, caldav.error.DAVError) for ev in r),
                      unread=failed)

    def _fetch(self, name: str, url) -> caldav.Event | None:
        try:
            obj = self._cals()[name].event_by_url(url)
            obj.load()
            return obj
        except caldav.error.DAVError:  # 404 and friends
            return None

    def _find(self, uid: str) -> tuple[str, caldav.Event] | None:
        def matches(obj) -> bool:
            return obj is not None and str(obj.icalendar_component.get("UID")) == uid

        if uid in self._where:  # 1. where a recent listing saw it
            name, url = self._where[uid]
            if matches(obj := self._fetch(name, url)):
                return name, obj
        cals = self._cals()
        with ThreadPoolExecutor(max_workers=8) as pool:
            # 2. <uid>.ics, where Aide and most Apple clients store events
            guesses = pool.map(lambda n: (n, self._fetch(n, cals[n].url.join(quote(uid) + ".ics"))), cals)
            for name, obj in guesses:
                if matches(obj):
                    return name, obj
            # 3. scan a wide window (no expansion, so recurring masters come back whole)
            now = datetime.now(timezone.utc)
            def scan(name):
                found = cals[name].search(event=True, start=now - timedelta(days=365), end=now + timedelta(days=730))
                return [(name, o) for o in found if matches(o)]
            for hits in pool.map(scan, cals):
                if hits:
                    return hits[0]
        return None

    def get(self, uid: str) -> CalEvent | None:
        found = self._find(uid)
        return self._ev(found[1].icalendar_component, found[0]) if found else None

    @_changes
    def create(self, calendar, title, start, end, location="", notes="") -> CalEvent:
        cals = self._cals()
        if calendar not in cals:
            raise KeyError(f"no calendar named {calendar!r}; available: {', '.join(cals)}")
        ev = icalendar.Event()
        ev.add("uid", f"{uuid.uuid4()}@aide")
        ev.add("dtstamp", datetime.now(timezone.utc))
        ev.add("summary", title)
        ev.add("dtstart", start)
        ev.add("dtend", end)
        if location:
            ev.add("location", location)
        if notes:
            ev.add("description", notes)
        cal = icalendar.Calendar()
        cal.add("prodid", "-//Aide//EN")
        cal.add("version", "2.0")
        cal.add_component(ev)
        cal.add_missing_timezones()
        obj = cals[calendar].add_event(cal.to_ical().decode())
        created = self._ev(ev, calendar)
        self._where[created.uid] = (calendar, str(obj.url))
        return created

    @_changes
    def update(self, uid, *, start=None, end=None, calendar=None, title=None, location=None, notes=None) -> CalEvent:
        """Change what's given and leave the rest. A new calendar moves the event there, keeping its UID."""
        found = self._find(uid)
        if not found:
            raise KeyError(f"no event with id {uid}")
        name, obj = found
        if self._ev(obj.icalendar_component, name).recurring:
            raise RecurringEventError("recurring events can't be changed by Aide yet")
        cals = self._cals()
        if calendar is not None and calendar not in cals:
            raise KeyError(f"no calendar named {calendar!r}; available: {', '.join(cals)}")
        original = obj.icalendar_instance.to_ical().decode()
        with obj.edit_icalendar_component() as comp:
            if start is not None:
                for key in ("DTSTART", "DTEND", "DURATION"):
                    comp.pop(key, None)
                comp.add("dtstart", start)
                comp.add("dtend", end)
            for key, value in (("SUMMARY", title), ("LOCATION", location), ("DESCRIPTION", notes)):
                if value is not None:
                    comp.pop(key, None)
                    if value:
                        comp.add(key.lower(), value)
            comp["SEQUENCE"] = int(comp.get("SEQUENCE", 0)) + 1
        with obj.edit_icalendar_instance() as cal:
            cal.add_missing_timezones()
        if calendar is None or calendar == name:
            obj.save()
            return self._ev(obj.icalendar_component, name)
        # CalDAV has no "change calendar": the event is written into the new one under the same UID. The old copy
        # goes first, so the UID is never in two calendars at once, and comes back if the new one can't be written.
        data = obj.icalendar_instance.to_ical().decode()
        obj.delete()
        try:
            new = cals[calendar].add_event(data)
        except Exception:
            cals[name].add_event(original)
            raise
        self._where[uid] = (calendar, str(new.url))
        return self._ev(obj.icalendar_component, calendar)

    @_changes
    def delete(self, uid) -> None:
        found = self._find(uid)
        if not found:
            raise KeyError(f"no event with id {uid}")
        name, obj = found
        if self._ev(obj.icalendar_component, name).recurring:
            raise RecurringEventError("recurring events can't be deleted by Aide yet")
        obj.delete()
