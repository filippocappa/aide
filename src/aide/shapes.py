"""JSON objects from docs/API.md that more than one part of the server sends (the API, the digest)."""

import re
from datetime import datetime, time
from zoneinfo import ZoneInfo

from .gmail import html_to_text
from .icloud import CalEvent
from .reminders import Reminder


def reminder_json(r: Reminder, tz: ZoneInfo) -> dict:
    return {
        "id": r.id, "title": r.title, "notes": r.notes,
        "due_at": r.due_at.astimezone(tz).isoformat() if r.due_at else None,
        "completed": r.completed, "apple_id": r.apple_id,
        "modified_at": r.modified_at.isoformat().replace("+00:00", "Z"), "deleted": r.deleted, "list": r.list,
        "location": r.location.to_dict() if r.location else None,
    }


_MARKUP = re.compile(r"</?(?:a|b|br|div|em|font|h[1-6]|html|i|li|ol|p|span|strong|table|td|tr|u|ul)(?:\s[^<>]*)?/?>", re.I)
_LINK = re.compile(r"""(?is)<a\s[^>]*?href\s*=\s*["']([^"']+)["'][^>]*>(.*?)</a>""")


def plain_notes(notes: str) -> str:
    """An invite's notes can be HTML (Google's, Zoom's: "<a href=…>…</a><br>Orario: 18.00"): as text, with each link's
    address kept. Notes without markup are left as they are."""
    if not notes or not _MARKUP.search(notes):
        return notes

    def link(m: re.Match) -> str:
        words = re.sub(r"<[^>]+>", "", m[2]).strip()
        return words if m[1] in words else f"{words} ({m[1]})" if words else m[1]
    return html_to_text(_LINK.sub(link, notes))


def event_json(e: CalEvent, tz: ZoneInfo) -> dict:
    def t(d):
        return d.astimezone(tz).isoformat() if isinstance(d, datetime) else d.isoformat()
    return {"id": e.uid, "title": e.title, "calendar": e.calendar, "start": t(e.start), "end": t(e.end),
            "all_day": e.all_day, "location": e.location, "notes": plain_notes(e.notes), "recurring": e.recurring,
            "color": e.color or None}


def event_start(e: CalEvent, tz: ZoneInfo) -> datetime:
    """Sort key: all-day events count from local midnight."""
    s = e.start if isinstance(e.start, datetime) else datetime.combine(e.start, time.min, tz)
    return s.astimezone(tz)
