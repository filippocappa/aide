"""change_style: Aide rewrites its personality when the user asks it to talk differently (persona.py).

Direct, not queued: it changes nothing outside Aide, the user sees it in the app at once, and can undo it there.
"""

from ..persona import Persona
from . import Tool


def style_tools(persona: Persona) -> list[Tool]:
    async def change_style(text: str, change: str) -> str:
        kept = persona.set(text, "aide")
        return f"Changed ({change}). Tell the user in one line what's different now. It reads:\n{kept}"

    return [Tool(
        "change_style",
        "Rewrite your personality (shown under 'Your personality'), when the user asks you to talk to them "
        "differently: what to call them, more or less formal, fewer jokes, shorter, in another way. Pass the whole "
        "new text: the same markdown, addressed to the user as \"you\" like the rest, with only what they asked changed "
        "and everything else kept word for word. One call for everything they asked in a message. Never change it "
        "unasked. Runs at once; they can see it and undo it in the app.",
        {"type": "object", "properties": {
            "text": {"type": "string", "description": "the whole new personality, markdown"},
            "change": {"type": "string", "description": "what changed, in a few words (\"calls you Fil\")"}},
         "required": ["text", "change"], "additionalProperties": False},
        change_style)]
