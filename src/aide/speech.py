"""A lesson step read aloud by ElevenLabs (the lesson's speaker button, docs/API.md "Lessons"): the step's `say` (the
maths in words) or its text, in the language it's shown in, made once and kept as an MP3 in `data/speech/`, so a
step is paid for once per language and voice. Off without `ELEVENLABS_API_KEY`: the app reads with the device's
voice then, and also when this fails (out of credits, say).

The whole lesson to listen to (`lesson_script`, `Speech.lesson`): the hook and goals, each step, and each check as its
question and options, a pause to think, then the answer and why; one MP3 joined by ffmpeg from the pieces (a step's
piece is the speaker button's own, so a step already heard isn't paid for again), kept beside them.

Flash v2.5 (the default, `ELEVENLABS_MODEL`) costs half a credit a character, Multilingual v2 a whole one; a step is
~900 characters, a lesson ~11k. `python -m aide.speech voices it` lists the library's Italian voices to choose from
(`ELEVENLABS_VOICE_IT`, `ELEVENLABS_VOICE_EN`); `python -m aide.speech credits` what's left this month."""

import asyncio
import hashlib
import json
import logging
import re
import sys
import time
from collections.abc import Callable
from pathlib import Path

import httpx

from . import usage
from .aloud import aloud
from .quiz import plain_math

log = logging.getLogger(__name__)

API = "https://api.elevenlabs.io"
MODEL = "eleven_flash_v2_5"
VOICE = "JBFqnCBsd6RMkjVDRZzb"  # George, a premade voice every account has
VOICE_IT = "RXoaSpLaWTEckJgPUBG3"  # Tiziana, an Italian voice from the library (chosen 2026-12-01: George read Italian badly)
LANGUAGE_MODELS = ("eleven_flash_v2_5", "eleven_turbo_v2_5")  # the ones that can be told the language
# English is never told: Italian with English terms in it is read best with the language left to the model (told
# "it", the English came out in Italian; 2026-12-01)
TOLD = ("en",)
CREDITS = {"eleven_flash_v2_5": 0.22, "eleven_turbo_v2_5": 0.22}  # a character, as the history showed (2026-12-01)
CREDITS_ELSE = 0.44  # multilingual v2 and v3
USD_PER_CREDIT = 22 / 100_000  # the Creator plan's, for usage.py: an estimate
MAX_CHARS = 5_000  # a step is far shorter; more is cut at a sentence
ALOUD = 2  # aloud.py's version, in a whole lesson's key: a change there makes the lessons again
PAUSE_S = 4  # after a check's question, to think before the answer
AT_ONCE = 4  # pieces made at once for a whole lesson (the Creator plan takes 5)
WORDS = {"en": {"question": "Question", "option": "Option", "answer": "The answer is", "model": "A good answer",
                "right": "Right.", "wrong": "Not quite.",
                "unclear": "I didn't catch that. Say the letter, or I don't know."},
         "it": {"question": "Domanda", "option": "Opzione", "answer": "La risposta è", "model": "Una buona risposta",
                "right": "Esatto.", "wrong": "No.", "unclear": "Non ho capito. Dimmi la lettera, oppure non lo so."}}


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
        self.voices = {"en": VOICE, "it": VOICE_IT} | {k: v for k, v in (voices or {}).items() if v}
        self.http = http or httpx.AsyncClient(timeout=60)
        self._making: dict[str, asyncio.Future] = {}

    @property
    def enabled(self) -> bool:
        return bool(self.api_key)

    def path(self, text: str, lang: str) -> Path:
        voice = self.voices.get(lang, self.voices["en"])
        key = hashlib.sha1(f"{self.model}|{voice}|{lang}|{text}".encode()).hexdigest()
        return self.folder / f"{key}.mp3"

    async def audio(self, text: str, lang: str, source: str = "", purpose: str = "lesson speech") -> Path:
        """The MP3 of `text` read in `lang` ("en" or "it"): from the folder when it was made before, else made now
        (a second or two for a step). Two asks for the same text share one call. SpeechError when it can't be.
        Read as it's said (aloud.py: numbers, articles, abbreviations; in a translation, `source` the English it came
        from, its glosses in brackets dropped)."""
        if not self.enabled:
            raise SpeechError("ElevenLabs isn't set up (ELEVENLABS_API_KEY)", 503)
        text = aloud(text, lang, source)
        if not text:
            raise SpeechError("nothing to read", 400)
        out = self.path(text, lang)
        if out.exists():
            return out
        key = out.name
        if key not in self._making:
            task = asyncio.ensure_future(self._make(text, lang, out, purpose))
            task.add_done_callback(lambda _: self._making.pop(key, None))
            self._making[key] = task
        return await asyncio.shield(self._making[key])

    async def _make(self, text: str, lang: str, out: Path, purpose: str = "lesson speech") -> Path:
        voice = self.voices.get(lang, self.voices["en"])
        body: dict = {"text": text, "model_id": self.model,
                      "voice_settings": {"stability": 0.5, "similarity_boost": 0.75, "speed": 1.0}}
        if self.model in LANGUAGE_MODELS and lang in TOLD:
            body["language_code"] = lang
        started = time.monotonic()
        try:
            r = await self.http.post(f"{API}/v1/text-to-speech/{voice}", params={"output_format": "mp3_44100_128"},
                                     json=body, headers={"xi-api-key": self.api_key})
        except httpx.HTTPError as e:
            raise SpeechError(f"ElevenLabs couldn't be reached: {e}") from e
        ms = round((time.monotonic() - started) * 1000)
        if r.is_error:
            usage.record("elevenlabs", self.model, ms=ms, ok=False, purpose=purpose)
            detail = _detail(r)
            log.warning("ElevenLabs %s: %s", r.status_code, detail)
            used_up = r.status_code == 402 or "quota" in detail.lower()
            raise SpeechError(f"ElevenLabs: {detail}", 402 if used_up else 502)
        chars = int(r.headers.get("x-character-count") or len(text))
        credits = chars * CREDITS.get(self.model, CREDITS_ELSE)
        usage.record("elevenlabs", self.model, input=chars, cost=credits * USD_PER_CREDIT, ms=ms,
                     purpose=purpose)
        self.folder.mkdir(parents=True, exist_ok=True)
        tmp = out.with_suffix(".part")
        tmp.write_bytes(r.content)
        tmp.replace(out)
        log.info("speech made: %d characters (%g credits), %d ms", chars, credits, ms)
        return out

    async def lesson(self, chapters: list[dict], source: str = "") -> dict:
        """The whole lesson as one MP3 (`lesson_script`'s chapters): {"id", "duration_s", "chapters": [{"title",
        "step", "start_s"}]}, the file `lesson_file(id)`. Made the first time (the pieces not made yet, then ffmpeg),
        then kept; two asks share the making. SpeechError when a piece can't be made (the ones made are kept)."""
        if not self.enabled:
            raise SpeechError("ElevenLabs isn't set up (ELEVENLABS_API_KEY)", 503)
        key = hashlib.sha1(json.dumps([self.model, self.voices, PAUSE_S, ALOUD, chapters]).encode()).hexdigest()[:20]
        meta = self.folder / f"lesson-{key}.json"
        if meta.exists() and self.lesson_file(key).exists():
            return json.loads(meta.read_text())
        if meta.name not in self._making:
            task = asyncio.ensure_future(self._lesson(key, chapters, source))
            task.add_done_callback(lambda _: self._making.pop(meta.name, None))
            self._making[meta.name] = task
        return await asyncio.shield(self._making[meta.name])

    def lesson_file(self, key: str) -> Path:
        return self.folder / f"lesson-{key}.mp3"

    async def _lesson(self, key: str, chapters: list[dict], source: str = "") -> dict:
        at_once = asyncio.Semaphore(AT_ONCE)
        pauses = {p for c in chapters for p in c["pieces"] if isinstance(p, (int, float))}
        silences = {p: await self._silence(p) for p in sorted(pauses)}

        async def piece(p) -> Path:
            if isinstance(p, (int, float)):
                return silences[p]
            async with at_once:
                return await self.audio(*p, source)

        files = await asyncio.gather(*(asyncio.gather(*(piece(p) for p in c["pieces"])) for c in chapters))
        flat = [f for fs in files for f in fs]
        out = self.lesson_file(key)
        lengths = await self._join(flat, out)
        starts, at, i = [], 0.0, 0
        for c, fs in zip(chapters, files):
            starts.append({"title": c["title"], "step": c["step"], "start_s": round(at, 2)})
            at += sum(lengths[i:i + len(fs)])
            i += len(fs)
        info = {"id": key, "duration_s": round(at, 2), "chapters": starts}
        (self.folder / f"lesson-{key}.json").write_text(json.dumps(info))
        log.info("lesson audio made: %d pieces, %.0f s", len(flat), at)
        return info

    async def _silence(self, seconds: float) -> Path:
        out = self.folder / f"silence-{seconds:g}.mp3"
        if not out.exists():
            self.folder.mkdir(parents=True, exist_ok=True)
            await ffmpeg("-f", "lavfi", "-i", "anullsrc=r=44100:cl=mono", "-t", f"{seconds:g}",
                          "-c:a", "libmp3lame", "-b:a", "128k", str(out))
        return out

    async def _join(self, files: list[Path], out: Path) -> list[float]:
        """`files` one after the other into `out` (MP3, mono, 64k: speech); each file's length in seconds."""
        lengths = await asyncio.gather(*(length(f) for f in files))
        listing = out.with_suffix(".txt")
        listing.write_text("".join(f"file '{f.resolve()}'\n" for f in files))
        tmp = out.with_suffix(".part.mp3")
        try:
            await ffmpeg("-f", "concat", "-safe", "0", "-i", str(listing), "-ac", "1", "-c:a", "libmp3lame",
                          "-b:a", "64k", str(tmp))
        finally:
            listing.unlink(missing_ok=True)
        tmp.replace(out)
        return list(lengths)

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


def round_text(check: dict, part: str, lang: str) -> str:
    """What a voice round (the app's hands-free lesson) says about a multiple-choice `check`: "check" its question
    and options; "right", "wrong" or "blank" (I don't know) the right answer and why; "unclear" asks again."""
    w = WORDS.get(lang, WORDS["en"])
    if part == "unclear":
        return w["unclear"]
    if part == "check":
        return spoken(w["question"], "\n".join([check["question"]] + [f"{w['option']} {o['letter']}: {o['text']}"
                                                                       for o in check["options"]]))
    right = next(o for o in check["options"] if o["letter"] == check["key"])
    if part == "right":
        return spoken("", f"{w['right']} {right['why']}")
    answer = f"{w['answer']} {right['letter']}: {right['text']}\n\n{right['why']}"
    return spoken("", f"{w['wrong']} {answer}" if part == "wrong" else answer)


def lesson_script(content: dict, title: str, lang_of: Callable[[str], str]) -> list[dict]:
    """The lesson as it's listened to, in chapters {"title", "step", "pieces"} (step 0: the hook and goals), each
    piece (text, lang) or a pause in seconds: each step as its speaker button reads it, then each check: the question
    with its options, a pause, the right answer and why (a written one: the model answer). `lang_of(text)` is the
    language a text is read in ("en" or "it")."""
    steps = content.get("steps") or []
    lang = lang_of(" ".join(s["body"] for s in steps))
    w = WORDS.get(lang, WORDS["en"])
    out = []
    intro = "\n\n".join([content.get("hook") or ""] + list(content.get("goals") or [])).strip()
    if intro:
        out.append({"title": title, "step": 0, "pieces": [(spoken(title, intro), lang)]})
    for n, s in enumerate(steps, 1):
        body = spoken(s["title"], s["body"], s.get("say"))
        pieces: list = [(body, lang_of(body))]
        for c in s.get("checks") or []:
            if c["type"] == "choice":
                ask = "\n".join([c["question"]] + [f"{w['option']} {o['letter']}: {o['text']}" for o in c["options"]])
                right = next((o for o in c["options"] if o["letter"] == c["key"]), None)
                if right is None:
                    continue
                # The right option's own why, not the longer `explain` (for a wrong pick): a third of the cost.
                answer = f"{w['answer']} {right['letter']}: {right['text']}\n\n{right['why']}"
                pieces += [(spoken(w["question"], ask), lang), PAUSE_S, (spoken("", answer), lang)]
            elif c.get("answer"):
                pieces += [(spoken(w["question"], c["question"]), lang), PAUSE_S,
                           (spoken(w["model"], c["answer"]), lang)]
        out.append({"title": s["title"], "step": n, "pieces": pieces})
    return out


async def ffmpeg(*args: str) -> bytes:
    try:
        p = await asyncio.create_subprocess_exec("ffmpeg", "-hide_banner", "-loglevel", "error", "-y", *args,
                                                 stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
    except FileNotFoundError as e:
        raise SpeechError("ffmpeg isn't installed", 503) from e
    out, err = await p.communicate()
    if p.returncode:
        raise SpeechError(f"ffmpeg: {err.decode(errors='replace')[-300:]}")
    return out


async def length(path: Path) -> float:
    try:
        p = await asyncio.create_subprocess_exec(
            "ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", str(path),
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
    except FileNotFoundError as e:
        raise SpeechError("ffprobe isn't installed", 503) from e
    out, _ = await p.communicate()
    try:
        return float(out.decode().strip())
    except ValueError:
        raise SpeechError(f"ffprobe couldn't read {path.name}")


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
