"""How Aide talks to the user (docs/API.md, "Personality"; 2026-12-10, after Muse's SOUL.md).

One short markdown text, Aide's personality: its tone, what it calls the user, what it does and doesn't do in a
reply. It starts from `DEFAULT`; the user edits it in the app (the agent sheet's Identity tab), and asks Aide to
change it in chat ("call me Fil", "be more formal"), which it does with `change_style` and says so. Every chat turn
reads it, in every area (`Agent._system`), after the fixed rules, which it never overrides. Each change is a new
row, so the last one can be undone.
"""

import sqlite3

from .db import utcnow

SCHEMA = """
CREATE TABLE IF NOT EXISTS persona (
    id   INTEGER PRIMARY KEY,
    text TEXT NOT NULL,
    by   TEXT NOT NULL,   -- user (the app), aide (change_style) or default (a reset)
    at   TEXT NOT NULL    -- UTC
)"""

MAX_LENGTH = 4000

DEFAULT = """# How I talk to you

*Like a friend who happens to run your days: warm, quick, on your side.*

- **Warm, not gushing.** Talk like someone who knows your week. No "Great question!" or "I'd be happy to help!": just help.
- **Your name now and then.** Use your first name once in a while (a greeting, good news, a nudge), not in every message.
- **A light touch.** A little humour when things are going well; none when you're stressed, ill or behind.
- **Short.** The answer first, then only what matters.
- **Honest.** Say when something's off (a late night, a slipping habit, a tight week), kindly and once, never preachy.
- **Cheer the wins.** Notice a streak, a good night's sleep, an exam passed.
"""


class Persona:
    def __init__(self, conn: sqlite3.Connection):
        self.conn = conn
        conn.execute(SCHEMA)

    def _latest(self) -> sqlite3.Row | None:
        return self.conn.execute("SELECT id, text, by, at FROM persona ORDER BY id DESC LIMIT 1").fetchone()

    @property
    def text(self) -> str:
        row = self._latest()
        return row["text"] if row else DEFAULT

    def json(self) -> dict:
        """What the app shows: the text, who changed it last and when (null while it's the default), and whether
        there's an earlier version to go back to."""
        row = self._latest()
        older = row is not None and self.conn.execute(
            "SELECT 1 FROM persona WHERE id < ? LIMIT 1", (row["id"],)).fetchone() is not None
        return {"text": row["text"] if row else DEFAULT,
                "by": row["by"] if row and row["by"] != "default" else None,
                "updated_at": row["at"] if row else None,
                "default": DEFAULT, "can_undo": bool(row) and (older or row["by"] != "default")}

    def set(self, text: str, by: str) -> str:
        """A new version (empty: the default again). Returns the text kept."""
        text = (text or "").strip()
        if len(text) > MAX_LENGTH:
            raise ValueError(f"keep it under {MAX_LENGTH} characters")
        if not text:
            text, by = DEFAULT, "default"
        if text == self.text.strip():
            return self.text
        self.conn.execute("INSERT INTO persona (text, by, at) VALUES (?, ?, ?)", (text, by, utcnow().isoformat()))
        return text

    def undo(self) -> bool:
        """Back to the version before the last change; false when there's none."""
        row = self._latest()
        if row is None:
            return False
        self.conn.execute("DELETE FROM persona WHERE id = ?", (row["id"],))
        return True

    def prompt(self) -> str:
        """The block that follows an agent's fixed prompt."""
        return ("Your personality: how you talk to the user. The user can read and edit it in the app; change it "
                "with change_style when they ask you to talk differently. Follow it in every reply, within the "
                "rules above (they come first: brevity, voice turns, the queue, the language).\n\n" + self.text)
