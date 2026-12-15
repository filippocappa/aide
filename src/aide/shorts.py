"""A video's short (docs/API.md, "Videos"; 2026-12-16): its brief told by Aide's voice over clips of the video.

A vertical MP4, 720×1280, a minute or two: the hook over the thumbnail, then each key moment's clip (cut from the
stream at the moment, nothing downloaded whole) with its spoken line, the original sound low under the voice and back
up for a beat after it, then the takeaway. The script comes with the brief (videos.py's `WRITE`: `hook`, each moment's
`say`, `outro`); ElevenLabs reads it (speech.py, the English voice); the moment's title and the words said are burned
in (libass), so the file plays and shares as it is. Each part is its own MPEG-TS piece, joined at the end, so sound
and picture line up again at every cut. NVENC when it works, else libx264.

`python -m aide.shorts <video id>` makes a video's short again (one read before shorts had no script: none then).
"""

import asyncio
import logging
import re
import shutil
import sys
import tempfile
from pathlib import Path
from typing import TYPE_CHECKING, Awaitable, Callable

import httpx

from .speech import SpeechError, ffmpeg, length

if TYPE_CHECKING:
    from .speech import Speech

log = logging.getLogger(__name__)

W, H = 720, 1280
FPS = 30
TAIL = 2.5  # seconds of the original at full volume after a moment's line
UNDER = 0.18  # the original's volume under the voice
RISE = 0.4  # seconds for it to come back up
INTRO_AFTER = 0.5  # seconds after the hook
OUTRO_AFTER = 1.2  # after the last line
AT_ONCE = 2  # parts encoded at once (aide.slice's memory; NVENC sessions)
WORDS = 6  # words a caption line holds, at most
FONT = "Noto Sans"
PURPOSE = "video short"

Run = Callable[..., Awaitable[bytes]]


class ShortError(Exception):
    """Why a short couldn't be made, in words for the user."""


def script(summary: dict) -> list[dict]:
    """The parts in order: {"kind": "intro"|"moment"|"outro", "say", "t", "title"}; [] without a script."""
    moments = [m for m in summary.get("moments") or [] if (m.get("say") or "").strip()]
    if not moments:
        return []
    parts = []
    if hook := (summary.get("hook") or "").strip():
        parts.append({"kind": "intro", "say": hook, "t": None, "title": None})
    parts += [{"kind": "moment", "say": m["say"].strip(), "t": m["t"], "title": m.get("title")} for m in moments]
    if outro := (summary.get("outro") or "").strip():
        parts.append({"kind": "outro", "say": outro, "t": None, "title": "Remember"})
    return parts


def streams(info: dict) -> tuple[tuple[str, dict] | None, tuple[str, dict] | None]:
    """The video and the audio stream (URL, headers) yt-dlp chose; one progressive format serves both."""
    formats = [f for f in info.get("requested_formats") or [info] if f.get("url")]
    video = next((f for f in formats if f.get("vcodec") not in (None, "none")), None)
    audio = (next((f for f in formats if f.get("vcodec") in (None, "none") and f.get("acodec") != "none"), None)
             or next((f for f in formats if f.get("acodec") not in (None, "none")), None))

    def pick(f: dict | None) -> tuple[str, dict] | None:
        return (f["url"], f.get("http_headers") or info.get("http_headers") or {}) if f else None
    return pick(video), pick(audio)


def lines(text: str, seconds: float) -> list[tuple[float, float, str]]:
    """The words said as caption lines of a few words, each timed by its share of the characters."""
    chunks: list[list[str]] = []
    for sentence in re.split(r"(?<=[.!?])\s+", " ".join(text.split())):
        words = sentence.split()
        while words:
            n = len(words) if len(words) <= WORDS + 2 else WORDS
            chunks.append(words[:n])
            words = words[n:]
    texts = [" ".join(c) for c in chunks if c]
    total = sum(len(t) for t in texts) or 1
    out, at = [], 0.0
    for t in texts:
        span = seconds * len(t) / total
        out.append((at, at + span, t))
        at += span
    return out


def _clock(s: float) -> str:
    cs = max(0, round(s * 100))
    return f"{cs // 360000}:{cs // 6000 % 60:02d}:{cs // 100 % 60:02d}.{cs % 100:02d}"


def _ass_text(s: str) -> str:
    return s.replace("\\", "/").replace("{", "(").replace("}", ")").replace("\n", " ")


def subtitles(say: str, said: float, title: str | None, until: float) -> str:
    """The ASS file of one part: the title as a chip over the clip, the words said under it."""
    head = f"""[Script Info]
ScriptType: v4.00+
PlayResX: {W}
PlayResY: {H}
WrapStyle: 0
ScaledBorderAndShadow: yes

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, \
Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, \
MarginV, Encoding
Style: Say,{FONT},50,&H00FFFFFF,&H00FFFFFF,&H00000000,&H64000000,-1,0,0,0,100,100,0,0,1,4,2,2,60,60,250,1
Style: Title,{FONT},34,&H00FFFFFF,&H00FFFFFF,&H50000000,&H00000000,-1,0,0,0,100,100,0,0,3,14,0,8,70,70,300,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
"""
    events = []
    if title:
        events.append(f"Dialogue: 0,{_clock(0)},{_clock(until)},Title,,0,0,0,,{_ass_text(title)}")
    for start, end, text in lines(say, said):
        events.append(f"Dialogue: 1,{_clock(start)},{_clock(end)},Say,,0,0,0,,{_ass_text(text)}")
    return head + "\n".join(events) + "\n"


def picture_filter(ass: Path, until: float) -> str:
    """The input's picture, as large as fits, over itself blurred to fill the frame; the captions on top."""
    return (f"[0:v]fps={FPS},setsar=1,tpad=stop_mode=clone:stop=-1,split[a][b];"
            f"[a]scale={W}:{H}:force_original_aspect_ratio=increase,crop={W}:{H},gblur=sigma=30,"
            f"eq=brightness=-0.12[bg];"
            f"[b]scale={W}:{H}:force_original_aspect_ratio=decrease[fg];"
            f"[bg][fg]overlay=(W-w)/2:(H-h)/2,ass='{ass}',trim=duration={until:.3f},format=yuv420p[v]")


def sound_filter(said: float, until: float, original: bool) -> str:
    """The voice over the original: low while it speaks, back up for the tail, a short fade at the end."""
    voice = "[2:a]aresample=44100,aformat=channel_layouts=stereo,apad[n]"
    if not original:
        return f"{voice};[n]atrim=duration={until:.3f}[s]"
    rise = f"{UNDER}+(1-{UNDER})*min(1\\,max(0\\,(t-{said:.3f})/{RISE}))"
    return (f"[1:a]aresample=44100,aformat=channel_layouts=stereo,volume='{rise}':eval=frame,apad[o];{voice};"
            f"[o][n]amix=inputs=2:duration=longest:normalize=0,atrim=duration={until:.3f},"
            f"afade=t=out:st={max(0.0, until - 0.3):.3f}:d=0.3[s]")


ENCODERS = {
    "h264_nvenc": ["-c:v", "h264_nvenc", "-preset", "p5", "-rc", "vbr", "-cq", "24", "-b:v", "0"],
    "libx264": ["-c:v", "libx264", "-preset", "veryfast", "-crf", "23"],
}


class ShortMaker:
    def __init__(self, speech: "Speech", folder: Path, http: httpx.AsyncClient | None = None):
        self.speech, self.folder = speech, folder
        self.http = http or httpx.AsyncClient(timeout=30, follow_redirects=True)
        self.encoder = "h264_nvenc"  # libx264 once NVENC has failed
        # Seams for the tests: ffmpeg and ffprobe.
        self.run: Run = ffmpeg
        self.length: Callable[[Path], Awaitable[float]] = length

    @property
    def enabled(self) -> bool:
        return self.speech.enabled

    def path(self, public_id: str) -> Path:
        return self.folder / f"{public_id}.mp4"

    def delete(self, public_id: str) -> None:
        self.path(public_id).unlink(missing_ok=True)

    async def make(self, v: dict, info: dict) -> dict:
        """The short of a read video: {"status": "ready", "seconds", "parts": [{"start_s", "t"}]}, its file `path`.
        ShortError when it can't be made."""
        parts = script(v["summary"] or {})
        for p in parts:
            if p["kind"] == "intro":
                p["title"] = v.get("title")
        if not parts:
            raise ShortError("The brief has no script for a short.")
        video, audio = streams(info)
        if video is None:
            raise ShortError("YouTube didn't give me the video's picture.")
        work = Path(tempfile.mkdtemp(prefix="aide-short-"))
        try:
            thumb = await self._thumbnail(v, work)
            voices = await self._voices(parts)
            said = await asyncio.gather(*(self.length(p) for p in voices))
            duration = float(v["duration"] or 0)
            gate = asyncio.Semaphore(AT_ONCE)
            plan = []
            for i, (part, voice, s) in enumerate(zip(parts, voices, said)):
                until = s + {"intro": INTRO_AFTER, "outro": OUTRO_AFTER}.get(part["kind"], TAIL)
                start = None
                if part["kind"] == "moment":
                    start = float(part["t"])
                    if duration:
                        start = max(0.0, min(start, duration - until))
                plan.append((i, part, voice, s, until, start))
            # The first part alone, so a failed NVENC falls back before the others start.
            first = await self._part(work, video, audio, thumb, *plan[0])
            rest = await asyncio.gather(*(self._gated(gate, work, video, audio, thumb, *p) for p in plan[1:]))
            pieces = [first, *rest]
            self.folder.mkdir(parents=True, exist_ok=True)
            out = self.path(v["public_id"])
            await self._join(pieces, work, out)
        except SpeechError as e:
            log.warning("short for %s: %s", v["public_id"], e)
            if e.status == 402:
                raise ShortError("ElevenLabs is out of credits for this month.") from None
            raise ShortError("Something went wrong while I was making the short.") from None
        finally:
            shutil.rmtree(work, ignore_errors=True)
        starts, at = [], 0.0
        for _, part, _, _, until, start in plan:
            starts.append({"start_s": round(at, 2), "t": part["t"] if part["kind"] == "moment" else None})
            at += until
        log.info("short for %s: %d parts, %.0f s, %s", v["public_id"], len(plan), at, self.encoder)
        return {"status": "ready", "seconds": round(at, 1), "parts": starts}

    async def _thumbnail(self, v: dict, work: Path) -> Path | None:
        for url in (v["thumbnail"], f"https://i.ytimg.com/vi/{v['youtube_id']}/hqdefault.jpg"):
            if not url:
                continue
            try:
                r = await self.http.get(url)
                if r.is_success and r.content:
                    path = work / "thumb.jpg"
                    path.write_bytes(r.content)
                    return path
            except httpx.HTTPError as e:
                log.info("thumbnail %s: %s", url, e)
        return None

    async def _voices(self, parts: list[dict]) -> list[Path]:
        gate = asyncio.Semaphore(4)

        async def one(text: str) -> Path:
            async with gate:
                return await self.speech.audio(text, "en", purpose=PURPOSE)
        return await asyncio.gather(*(one(p["say"]) for p in parts))

    async def _gated(self, gate: asyncio.Semaphore, *args) -> Path:
        async with gate:
            return await self._part(*args)

    async def _part(self, work: Path, video: tuple[str, dict], audio: tuple[str, dict] | None, thumb: Path | None,
                    i: int, part: dict, voice: Path, said: float, until: float, start: float | None) -> Path:
        ass = work / f"part{i:02d}.ass"
        ass.write_text(subtitles(part["say"], said, part["title"], until))
        args: list[str] = []
        original = False
        if part["kind"] == "moment":
            url, headers = video
            args += [*_headers(headers), "-ss", f"{start:.2f}", "-t", f"{until:.3f}", "-i", url]
            if audio is not None:
                a_url, a_headers = audio
                args += [*_headers(a_headers), "-ss", f"{start:.2f}", "-t", f"{until:.3f}", "-i", a_url]
                original = True
            else:
                args += ["-f", "lavfi", "-i", "anullsrc=r=44100:cl=stereo"]
        else:
            if thumb is not None:
                args += ["-loop", "1", "-framerate", str(FPS), "-t", f"{until:.3f}", "-i", str(thumb)]
            else:
                args += ["-f", "lavfi", "-t", f"{until:.3f}", "-i", f"color=c=0x15171c:s={W}x{H}:r={FPS}"]
            args += ["-f", "lavfi", "-i", "anullsrc=r=44100:cl=stereo"]
        args += ["-i", str(voice)]
        graph = picture_filter(ass, until) + ";" + sound_filter(said, until, original)
        out = work / f"part{i:02d}.ts"
        tail = ["-filter_complex", graph, "-map", "[v]", "-map", "[s]", "-r", str(FPS), "-g", str(FPS * 2),
                "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "128k", "-ar", "44100", "-ac", "2",
                "-t", f"{until:.3f}", "-f", "mpegts", str(out)]
        try:
            await self.run(*args, *ENCODERS[self.encoder], *tail)
        except SpeechError:
            if self.encoder == "libx264":
                raise
            log.info("NVENC failed for a short's part: libx264 from now on")
            self.encoder = "libx264"
            await self.run(*args, *ENCODERS[self.encoder], *tail)
        return out

    async def _join(self, pieces: list[Path], work: Path, out: Path) -> None:
        listing = work / "parts.txt"
        listing.write_text("".join(f"file '{p}'\n" for p in pieces))
        tmp = out.with_suffix(".part.mp4")
        await self.run("-f", "concat", "-safe", "0", "-i", str(listing), "-c:v", "copy", "-c:a", "aac",
                       "-b:a", "128k", "-movflags", "+faststart", str(tmp))
        tmp.replace(out)


def _headers(headers: dict) -> list[str]:
    head = "".join(f"{k}: {v}\r\n" for k, v in (headers or {}).items())
    return ["-headers", head] if head else []


async def _main(args: list[str]) -> None:
    """Make a video's short again: `python -m aide.shorts <video id>`."""
    from .config import load_settings
    from .db import Database
    from .speech import Speech
    from .videos import VideoStore, _info, watch_url

    if len(args) != 1:
        sys.exit("python -m aide.shorts <video id>")
    s = load_settings()
    db = Database(s.db_path)
    store = VideoStore(db.conn, s.timezone)
    v = store.get(args[0])
    if v is None or v["status"] != "ready":
        sys.exit(f"no ready video {args[0]}")
    voices = {k: v for k, v in {"en": s.elevenlabs_voice_en, "it": s.elevenlabs_voice_it}.items() if v}
    speech = Speech(s.elevenlabs_api_key, s.db_path.parent / "speech", s.elevenlabs_model, voices)
    maker = ShortMaker(speech, s.db_path.parent / "shorts")
    info = await asyncio.to_thread(_info, watch_url(v["youtube_id"]))
    try:
        short = await maker.make(v, info)
    except ShortError as e:
        short = {"status": "failed", "error": str(e)}
    store.update(v["public_id"], short=short)
    print(short, maker.path(v["public_id"]) if short["status"] == "ready" else "")


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO)
    asyncio.run(_main(sys.argv[1:]))
