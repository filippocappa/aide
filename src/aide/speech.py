"""A lesson step read aloud by ElevenLabs (the lesson's speaker button, docs/API.md "Lessons"): the step's `say` (the
maths in words) or its text, in the language it's shown in, made once and kept as an MP3 in `data/speech/`, so a
step is paid for once per language and voice. Off without `ELEVENLABS_API_KEY`: the app reads with the device's
voice then, and also when this fails (out of credits, say).

Flash v2.5 (the default, `ELEVENLABS_MODEL`) costs half a credit a character, Multilingual v2 a whole one; a step is
~900 characters, a lesson ~11k. `python -m aide.speech voices it` lists the library's Italian voices to choose from
(`ELEVENLABS_VOICE_IT`, `ELEVENLABS_VOICE_EN`); `python -m aide.speech credits` what's left this month."""

import asyncio
import hashlib
import logging
import re
import sys
import time
from pathlib import Path

import httpx

from . import usage
from .quiz import plain_math

log = logging.getLogger(__name__)

API = "https://api.elevenlabs.io"
MODEL = "eleven_flash_v2_5"
VOICE = "JBFqnCBsd6RMkjVDRZzb"  # George, a premade voice every account has; it speaks Italian too
LANGUAGE_MODELS = ("eleven_flash_v2_5", "eleven_turbo_v2_5")  # the ones told the language (`language_code`)
CREDITS = {"eleven_flash_v2_5": 0.5, "eleven_turbo_v2_5": 0.5}  # a character; 1 for the rest
USD_PER_CREDIT = 22 / 100_000  # the Creator plan's, for usage.py: an estimate
MAX_CHARS = 5_000  # a step is far shorter; more is cut at a sentence


class SpeechError(Exception):
    """ElevenLabs said no: `status` 402 when the credits are used up, 502 otherwise."""

    def __init__(self, message: str, status: int = 502):
        super().__init__(message)
        self.status = status


class Speech:
    def __init__(self, api_key: str | None, folder: Path, model: str = MODEL, voices: dict[str, str] | None = None,
                 http: httpx.AsyncClient | None = None):
        self.api_key = api_key
        self.folder = folder
        self.model = model
        self.voices = {"en": VOICE, "it": VOICE} | {k: v for k, v in (voices or {}).items() if v}
        self.http = http or httpx.AsyncClient(timeout=60)
        self._making: dict[str, asyncio.Future] = {}

    @property
    def enabled(self) -> bool:
        return bool(self.api_key)

    def path(self, text: str, lang: str) -> Path:
        voice = self.voices.get(lang, self.voices["en"])
        key = hashlib.sha1(f"{self.model}|{voice}|{lang}|{text}".encode()).hexdigest()
        return self.folder / f"{key}.mp3"

    async def audio(self, text: str, lang: str) -> Path:
        """The MP3 of `text` read in `lang` ("en" or "it"): from the folder when it was made before, else made now
        (a second or two for a step). Two asks for the same text share one call. SpeechError when it can't be."""
        if not self.enabled:
            raise SpeechError("ElevenLabs isn't set up (ELEVENLABS_API_KEY)", 503)
        text = text.strip()
        if not text:
            raise SpeechError("nothing to read", 400)
        out = self.path(text, lang)
        if out.exists():
            return out
        key = out.name
        if key not in self._making:
            task = asyncio.ensure_future(self._make(text, lang, out))
            task.add_done_callback(lambda _: self._making.pop(key, None))
            self._making[key] = task
        return await asyncio.shield(self._making[key])

    async def _make(self, text: str, lang: str, out: Path) -> Path:
        voice = self.voices.get(lang, self.voices["en"])
        body: dict = {"text": text, "model_id": self.model,
                      "voice_settings": {"stability": 0.5, "similarity_boost": 0.75, "speed": 1.0}}
        if self.model in LANGUAGE_MODELS:
            body["language_code"] = lang
        started = time.monotonic()
        try:
            r = await self.http.post(f"{API}/v1/text-to-speech/{voice}", params={"output_format": "mp3_44100_128"},
                                     json=body, headers={"xi-api-key": self.api_key})
        except httpx.HTTPError as e:
            raise SpeechError(f"ElevenLabs couldn't be reached: {e}") from e
        ms = round((time.monotonic() - started) * 1000)
        if r.is_error:
            usage.record("elevenlabs", self.model, ms=ms, ok=False, purpose="lesson speech")
            detail = _detail(r)
            log.warning("ElevenLabs %s: %s", r.status_code, detail)
            used_up = r.status_code == 402 or "quota" in detail.lower()
            raise SpeechError(f"ElevenLabs: {detail}", 402 if used_up else 502)
        chars = int(r.headers.get("x-character-count") or len(text))
        credits = chars * CREDITS.get(self.model, 1)
        usage.record("elevenlabs", self.model, input=chars, cost=credits * USD_PER_CREDIT, ms=ms,
                     purpose="lesson speech")
        self.folder.mkdir(parents=True, exist_ok=True)
        tmp = out.with_suffix(".part")
        tmp.write_bytes(r.content)
        tmp.replace(out)
        log.info("speech made: %d characters (%g credits), %d ms", chars, credits, ms)
        return out

    async def credits(self) -> dict:
        r = await self.http.get(f"{API}/v1/user/subscription", headers={"xi-api-key": self.api_key})
        r.raise_for_status()
        s = r.json()
        return {"tier": s.get("tier"), "used": s.get("character_count"), "limit": s.get("character_limit"),
                "resets": s.get("next_character_count_reset_unix")}

    async def library(self, lang: str, query: str | None = None) -> list[dict]:
        """Voices in ElevenLabs' library speaking `lang`, the most used first."""
        params = {"language": lang, "page_size": 30, "sort": "usage_character_count_1y"}
        if query:
            params["search"] = query
        r = await self.http.get(f"{API}/v1/shared-voices", params=params, headers={"xi-api-key": self.api_key})
        r.raise_for_status()
        return r.json().get("voices") or []


def spoken(title: str, markdown: str, say: str | None = None) -> str:
    """A step as it's read: its title, then the text without markdown or figures (the maths in a sentence as
    Unicode), at most MAX_CHARS. A formula on its own line is read as `say` (the step's maths in words, which the
    lessons' model writes as the formula alone: read instead of the step, it was all you heard, 2026-11-30): the
    first such formula becomes it, the others go; with none, `say` isn't read (the text has the maths)."""
    s = re.sub(r"!\[[^\]]*\]\([^)]*\)", "", markdown)
    said = False

    def formula(_: re.Match) -> str:
        nonlocal said
        if said or not (say or "").strip():
            return ""
        said = True
        return "\n" + say.strip() + "\n"

    s = re.sub(r"\$\$[\s\S]*?\$\$", formula, s)
    s = plain_math(s)
    s = re.sub(r"\[\[(?:[^\]|]*\|)?([^\]]*)\]\]", r"\1", s)  # [[link|text]]
    s = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", s)  # [text](url)
    s = re.sub(r"^\s*>\s*\[![^\]]*\][-+]?\s*", "", s, flags=re.M)  # a callout's first line: its title stays
    s = re.sub(r"^\s*>\s?", "", s, flags=re.M)
    s = re.sub(r"^\s*#{1,6}\s+", "", s, flags=re.M)
    s = re.sub(r"^\s*(?:[-*+]|\d+[.)])\s+", "", s, flags=re.M)
    s = re.sub(r"\*\*|__|`|(?<!\w)\*(?!\s)|(?<!\s)\*(?!\w)", "", s)
    s = re.sub(r"[ \t]+", " ", s)
    lines = [line.strip() for line in s.splitlines() if line.strip()]
    # A line without its own full stop would run into the next one when it's read.
    text = " ".join(line if line[-1] in ".!?:;" else line + "." for line in lines)
    title = title.strip()
    out = (title if title[-1:] in ".!?" else title + ".") + " " + text if title else text
    if len(out) > MAX_CHARS:
        cut = out[:MAX_CHARS]
        out = cut[:cut.rfind(". ") + 1] or cut
    return out


def _detail(r: httpx.Response) -> str:
    try:
        d = r.json().get("detail")
    except ValueError:
        return r.text[:200] or str(r.status_code)
    if isinstance(d, dict):
        return str(d.get("message") or d.get("status") or d)
    return str(d or r.status_code)


async def _main(args: list[str]) -> None:
    from .config import load_settings
    s = load_settings()
    speech = Speech(s.elevenlabs_api_key, Path("data/speech"), s.elevenlabs_model,
                    {"en": s.elevenlabs_voice_en, "it": s.elevenlabs_voice_it})
    if not speech.enabled:
        sys.exit("no ELEVENLABS_API_KEY in .env")
    if args[:1] == ["credits"]:
        print(await speech.credits())
    elif args[:1] == ["voices"]:
        for v in await speech.library(args[1] if len(args) > 1 else "it", " ".join(args[2:]) or None):
            print(f"{v['voice_id']}  {v.get('name')!r:28} {v.get('gender') or '':7} {v.get('age') or '':12} "
                  f"{v.get('accent') or '':12} {v.get('use_case') or '':18} {(v.get('description') or '')[:60]}")
    elif args[:1] == ["say"]:
        print(await speech.audio(" ".join(args[2:]), args[1]))
    else:
        sys.exit("python -m aide.speech credits | voices [lang] [search] | say <lang> <text>")


if __name__ == "__main__":
    asyncio.run(_main(sys.argv[1:]))
