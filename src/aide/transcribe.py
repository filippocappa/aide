"""Speech to text for the app's voice chats: the recording goes to an audio model on OpenRouter, which handles
Italian and English (and both in one sentence) without being told which. The contract is docs/API.md, "Voice"."""

import base64
import logging
import time
from typing import Callable

import httpx

from . import usage
from .config import OPENROUTER_BASE_URL, TRANSCRIBE_MODEL

MAX_BYTES = 10 * 1024 * 1024  # about five minutes of 16 kHz mono WAV
FORMATS = {"audio/wav": "wav", "audio/x-wav": "wav", "audio/wave": "wav", "audio/mpeg": "mp3", "audio/mp3": "mp3",
           "audio/mp4": "m4a", "audio/m4a": "m4a", "audio/x-m4a": "m4a", "audio/aac": "aac"}

PROMPT = ("Transcribe this voice message exactly as spoken, in the language it is spoken in. It is usually Italian "
          "or English, sometimes both in one sentence. Write numbers, times and names the way the speaker would "
          "type them, with normal punctuation. Return only the transcript: no quotes, labels or notes. If there "
          "is no speech, return nothing.")


log = logging.getLogger(__name__)

# Said often, and misheard without this.
NAMES = {"apps and trains": ["Aide", "Esse3", "MyUniTo", "Moodle", "Italo", "Trenitalia", "GTT"]}
MAX_NAMES = 40  # of a kind


class Transcriber:
    """`names`: the user's own, by kind (courses, habits), so "Esse3" isn't written "2SU7" nor "Terea" "tre"
    (2026-12-29)."""

    def __init__(self, api_key: str, model: str = TRANSCRIBE_MODEL, http: httpx.AsyncClient | None = None,
                 names: Callable[[], dict[str, list[str]]] | None = None):
        self.api_key = api_key
        self.names = names
        self.model = model
        self.http = http or httpx.AsyncClient(timeout=60)

    def _names(self) -> str:
        try:
            own = self.names() if self.names else {}
        except Exception:
            log.exception("transcribe: the user's names")
            own = {}
        kinds = {kind: list(dict.fromkeys(n for n in (" ".join(n.split()) for n in names) if n))[:MAX_NAMES]
                 for kind, names in (NAMES | own).items()}
        return "; ".join(f"{kind}: {', '.join(names)}" for kind, names in kinds.items() if names)

    async def __call__(self, audio: bytes, fmt: str, language: str | None = None) -> str:
        """The transcript, or "" when nothing was said. httpx.HTTPError when the model can't be reached."""
        hint = f" The speaker's phone is set to {language}." if language else ""
        hint += (f" Names they often say, spelled like this: {self._names()}. Where a word sounds like one of these and "
                 "would make no sense otherwise, write that name; never add one that wasn't said.")
        body = {"model": self.model, "temperature": 0, "reasoning": {"effort": "minimal"}, "messages": [{"role": "user", "content": [
            {"type": "text", "text": PROMPT + hint},
            {"type": "input_audio", "input_audio": {"data": base64.b64encode(audio).decode(), "format": fmt}},
        ]}], "usage": {"include": True}}  # the cost comes back with the answer
        started = time.monotonic()
        r = await self.http.post(f"{OPENROUTER_BASE_URL}/v1/chat/completions", json=body,
                                 headers={"Authorization": f"Bearer {self.api_key}"})
        ms = round((time.monotonic() - started) * 1000)
        if r.is_error:
            usage.record("openrouter", self.model, ms=ms, ok=False, purpose="transcribe")
        r.raise_for_status()
        u = r.json().get("usage") or {}
        usage.record("openrouter", self.model, input=u.get("prompt_tokens") or 0, output=u.get("completion_tokens") or 0,
                     cost=u.get("cost"), ms=ms, purpose="transcribe")
        text = (r.json()["choices"][0]["message"].get("content") or "").strip()
        return text.strip('"\u201c\u201d').strip()
