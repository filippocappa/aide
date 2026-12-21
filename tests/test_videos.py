import json

import httpx
import pytest
from fastapi.testclient import TestClient

from aide.agent import CONVERSATION, Agent, _merge
from aide.agents import AGENTS, connectors
from aide.channels.api import create_app
from aide.db import Database
from aide.photos import PhotoStore
from aide.reminders import ReminderStore
from aide.study import StudyStore
from aide.tools import ToolRegistry
from aide.tools.videos import video_tools
from aide.vault import Vault
from aide.videos import (VideoError, VideoStore, VideoWorker, find_link, json3_segments, parse_url, transcript,
                         _caption_track)
from test_agents import AUTH, ROME, FakeClient

JPEG = b"\xff\xd8\xff\xe0" + b"frame" * 50

INFO = {
    "title": "How neural networks learn", "channel": "3Blue1Brown", "duration": 1260, "upload_date": "20171103",
    "language": "en", "description": "Gradient descent, explained.",
    "chapters": [{"start_time": 0, "title": "Intro"}, {"start_time": 300, "title": "Gradient descent"}],
    "thumbnails": [{"id": "maxresdefault", "url": "https://i.ytimg.com/vi/IHZwWFHWa-w/maxresdefault.jpg"}],
    "subtitles": {},
    "automatic_captions": {"en-orig": [{"ext": "json3", "url": "https://captions/en-orig"}],
                           "it": [{"ext": "json3", "url": "https://captions/it"}]},
    "requested_formats": [{"url": "https://stream/video", "vcodec": "avc1", "http_headers": {"User-Agent": "x"}},
                          {"url": "https://stream/audio", "vcodec": "none"}],
}
CAPTIONS = {"events": [
    {"tStartMs": 0, "segs": [{"utf8": "Last video I laid out"}, {"utf8": " the structure"}]},
    {"tStartMs": 4000, "segs": [{"utf8": "\n"}]},
    {"tStartMs": 12000, "segs": [{"utf8": "of a neural network."}]},
    {"tStartMs": 310000, "segs": [{"utf8": "Gradient descent finds a local minimum of the cost."}]},
]}
BRIEF = {"gist": "How a network learns by gradient descent on a cost function.",
         "tldr": "The network's weights are tuned to lower a cost.", "know": ["The cost averages over examples."],
         "moments": [{"t": 305, "title": "Gradient descent", "text": "Walk downhill on the cost."},
                     {"t": 2, "title": "Recap", "text": "The structure of the network."},
                     {"t": 9999, "title": "Outro", "text": "Thanks."}],
         "takeaway": "Learning is minimising a cost.", "answer": None}


class FakeEngine:
    def __init__(self, *answers, quick=None):
        self.answers = list(answers)
        self.quick = quick  # the short summary's answer; None: that call fails, and the brief is said when ready
        self.asked = []

    async def ask(self, system, content, max_tokens, fast=False, wait=True, background=False, effort=None,
                  small=False):
        if small:
            if self.quick is None:
                raise RuntimeError("no quick summary here")
            self.asked.append({"system": system, "content": content, "fast": fast, "small": True})
            return self.quick
        self.asked.append({"system": system, "content": content, "fast": fast})
        return self.answers.pop(0)


def captions_http(payload=CAPTIONS):
    def handler(request):
        return httpx.Response(200, json=payload) if request.url.host == "captions" else httpx.Response(404)
    return httpx.AsyncClient(transport=httpx.MockTransport(handler))


@pytest.fixture
def env(tmp_path):
    db = Database(":memory:")
    photos = PhotoStore(tmp_path / "photos")

    def make(*answers, info=INFO, http=None, transcribe=None, quick=None):
        store = VideoStore(db.conn, ROME)
        engine = FakeEngine(*answers, quick=quick)
        worker = VideoWorker(store, engine, photos, transcribe=transcribe, http=http or captions_http())
        worker.info = lambda url: info
        grabbed = []

        async def frame(url, headers, at):
            grabbed.append((url, at))
            return JPEG
        worker.frame = frame
        worker.grabbed = grabbed
        agent = Agent(FakeClient([]), db, ToolRegistry(video_tools(worker, lambda: CONVERSATION)), model="m", tz=ROME,
                      photos=photos)
        worker.agent = agent
        return worker, agent, engine
    yield make, db, photos
    db.close()


def test_youtube_links():
    assert parse_url("https://www.youtube.com/watch?v=IHZwWFHWa-w&t=1m30s") == ("IHZwWFHWa-w", 90)
    assert parse_url("https://youtu.be/IHZwWFHWa-w?si=abc&t=42") == ("IHZwWFHWa-w", 42)
    assert parse_url("https://m.youtube.com/shorts/IHZwWFHWa-w") == ("IHZwWFHWa-w", None)
    assert parse_url("https://music.youtube.com/watch?v=IHZwWFHWa-w") == ("IHZwWFHWa-w", None)
    assert parse_url("https://www.youtube.com/channel/UCYO_jab_esuFRV4b17AJtAw") is None
    assert parse_url("https://vimeo.com/123") is None and parse_url("not a link") is None
    assert parse_url("https://www.youtube.com/watch?v=short") is None
    assert find_link("Guarda questo: https://youtu.be/IHZwWFHWa-w?si=x.") == "https://youtu.be/IHZwWFHWa-w?si=x"
    assert find_link("https://www.youtube.com/@3blue1brown") is None


def test_captions_become_marked_paragraphs():
    segments = json3_segments(CAPTIONS)
    assert segments[0] == (0, "Last video I laid out the structure") and len(segments) == 3
    text = transcript(segments)
    assert text == ("[0:00] Last video I laid out the structure of a neural network.\n\n"
                    "[5:10] Gradient descent finds a local minimum of the cost.")
    # Captions: the video's own in its language first, else YouTube's in the spoken language.
    assert _caption_track(INFO)[0] == "en-orig"
    own = {**INFO, "language": "it", "subtitles": {"en": [{}], "it": [{}], "live_chat": [{}]}}
    assert _caption_track(own)[0] == "it"
    # No language from YouTube: the spoken one comes from the -orig track, not the English translation.
    unsaid = {**own, "language": None, "automatic_captions": {"it-orig": [{}], "en": [{}]}}
    assert _caption_track(unsaid)[0] == "it"


async def test_a_video_is_read_briefed_and_posted_with_its_frames(env):
    make, db, photos = env
    worker, agent, engine = make(json.dumps(BRIEF), '```json\n{"keep": [5, 6]}\n```')
    out = await agent.registries["aide"].get("summarize_video").handler(
        url="https://youtu.be/IHZwWFHWa-w", question=None)
    card = out.attachment["videos"][0]
    assert out.attachment["type"] == "videos" and card["status"] == "queued" and card["title"] is None
    assert card["thumbnail"] == "https://i.ytimg.com/vi/IHZwWFHWa-w/hqdefault.jpg"

    v = await worker.process(worker.store.get(worker.queue.get_nowait()))
    assert v["status"] == "ready" and v["source"] == "auto" and v["language"] == "en"
    assert v["title"] == "How neural networks learn" and v["published"] == "2017-11-03"
    assert v["thumbnail"].endswith("/maxresdefault.jpg") and v["chapters"][1] == {"t": 300, "title": "Gradient descent"}
    # The brief is asked in English from the marked transcript, with the chapters.
    prompt = engine.asked[0]["content"][0]["text"]
    assert "[5:10] Gradient descent" in prompt and "Chapters: [0:00] Intro; [5:00] Gradient descent" in prompt
    assert "Write in English" in engine.asked[0]["system"]
    # Moments in order, clamped to the video; frames just past each start and spread through it (none past the
    # end), shown under their moment; the quick look keeps one of the second's, and only one a moment.
    s = v["summary"]
    assert [m["t"] for m in s["moments"]] == [2, 305, 1260]
    assert [round(at) for _, at in worker.grabbed] == [5, 108, 214, 308, 639, 974, 1259]
    look = engine.asked[1]["content"]
    assert engine.asked[1]["fast"] and sum(b["type"] == "image" for b in look) == 7
    labels = [b["text"] for b in look if b["type"] == "text"]
    assert labels[:5] == ["Moment 0:02, Recap: The structure of the network.", "Frame 1 (0:05)", "Frame 2 (1:48)",
                          "Frame 3 (3:34)", "Moment 5:05, Gradient descent: Walk downhill on the cost."]
    assert [bool(m.get("frame")) for m in s["moments"]] == [False, True, False]
    assert photos.load(s["moments"][1]["frame"])[0] == JPEG

    full = worker.store.full(v)
    assert full["moments"][1]["url"] == "https://www.youtube.com/watch?v=IHZwWFHWa-w&t=305s"
    assert full["frames"] == 1 and full["cover"] == s["moments"][1]["frame"] and full["moments"] == full["moments"]
    # Posted in the chat with its card; the note before it stays out of sight.
    last = agent.visible_history(CONVERSATION)[-1]
    assert last["role"] == "assistant" and last["text"] == BRIEF["tldr"]  # the card has the title and the gist
    assert last["attachments"][0]["videos"][0]["status"] == "ready"
    assert not any(m["text"].startswith("[Video #") for m in agent.visible_history(CONVERSATION))
    notes = [c for role, c, *_ in agent.db.history_with_ts(agent._resolve(CONVERSATION, None))
             if role == "user" and isinstance(c, str) and "[Video #" in c]
    assert "- The cost averages over examples." in notes[-1]  # the brief, for follow-ups

    # Follow-ups read the transcript where it mentions something, with its times.
    found = worker.read(v["public_id"], "gradient descent")
    assert "[5:10] Gradient descent finds" in found and "[0:00]" not in found
    assert "Nothing in the transcript" in worker.read(v["public_id"], "banana")
    assert "Gist: How a network learns" in worker.read(v["public_id"])
    listed = await agent.registries["aide"].get("list_videos").handler(query="neural")
    assert v["public_id"] in listed and "21:00" in listed


async def test_no_captions_goes_to_whisper(env, tmp_path):
    make, *_ = env
    heard = []

    async def transcribe(path):
        heard.append(path.name)
        return "[0:00] Ciao a tutti.", "it", 60

    def audio(url, folder):
        path = folder / "audio.webm"
        path.write_bytes(b"sound")
        return path
    info = {**INFO, "language": "it", "automatic_captions": {}, "duration": 60}
    worker, agent, engine = make(json.dumps({**BRIEF, "moments": []}), info=info, transcribe=transcribe)
    worker.audio = audio
    v = worker.start("https://www.youtube.com/watch?v=IHZwWFHWa-w", CONVERSATION)
    v = await worker.process(v)
    assert heard == ["audio.webm"] and v["source"] == "whisper" and v["language"] == "it"
    assert v["transcript"] == "[0:00] Ciao a tutti." and worker.grabbed == []  # no moments, no frames

    worker, *_ = make(info=info)  # and without Whisper, it says so
    v = worker.start("https://youtu.be/IHZwWFHWa-w", CONVERSATION)
    with pytest.raises(VideoError, match="no captions"):
        await worker.process(v)


async def test_what_cant_be_read_fails_in_plain_words(env):
    make, *_ = env
    worker, agent, _ = make(info={**INFO, "is_live": True})
    worker.start("https://youtu.be/IHZwWFHWa-w", CONVERSATION)
    queued = worker.queue.get_nowait()
    worker.queue.put_nowait(queued)

    async def once():  # the worker's loop, for one video
        vid = await worker.queue.get()
        try:
            await worker.process(worker.store.get(vid))
        except VideoError as e:
            await worker._failed(worker.store.get(vid), str(e))
    await once()
    v = worker.store.get(queued)
    assert v["status"] == "failed" and "live stream" in v["error"]
    last = agent.visible_history(CONVERSATION)[-1]
    assert last["text"].startswith("I couldn't read How neural networks learn. It's a live stream")
    assert last["attachments"][0]["videos"][0]["error"] == v["error"]

    worker, *_ = make(info={**INFO, "duration": 5 * 3600})
    with pytest.raises(VideoError, match="up to 4 hours"):
        await worker.process(worker.start("https://youtu.be/IHZwWFHWa-w", CONVERSATION))
    with pytest.raises(ValueError):
        worker.start("https://vimeo.com/1", CONVERSATION)


def test_the_card_merges_and_only_aide_and_professor_read_videos():
    a = {"type": "videos", "videos": [{"id": "v_1", "status": "queued"}]}
    b = {"type": "videos", "videos": [{"id": "v_1", "status": "ready"}]}
    assert _merge([a, b]) == [{"type": "videos", "videos": [{"id": "v_1", "status": "ready"}]}]
    who = {a for a, d in AGENTS.items() if "summarize_video" in d.tools}
    assert who == {"aide", "professor"}
    youtube, = [c for c in connectors(list(AGENTS["aide"].tools)) if c["id"] == "youtube"]
    assert youtube["name"] == "YouTube"


async def test_the_api_shares_a_video_into_the_home_chat(env):
    make, db, photos = env
    worker, agent, _ = make(json.dumps(BRIEF), '{"keep": [1]}')
    client = TestClient(create_app(agent, ReminderStore(db.conn), None, ROME, "t", videos=worker))
    assert client.post("/v1/videos", json={"url": "https://vimeo.com/1"}, headers=AUTH).status_code == 400
    got = client.post("/v1/videos", json={"url": "Look https://youtu.be/IHZwWFHWa-w", "question": "Is it hard?"},
                      headers=AUTH).json()
    chat, video = got["conversation_id"], got["video"]
    assert chat.startswith("c_") and video["status"] == "queued" and video["question"] == "Is it hard?"
    assert db.app_conversation(chat)["agent"] == "aide" and db.app_conversation(chat)["home"]
    history = client.get("/v1/history", params={"conversation_id": chat}, headers=AUTH).json()["messages"]
    assert history[0]["role"] == "user" and history[0]["text"] == "https://youtu.be/IHZwWFHWa-w\n\nIs it hard?"
    assert history[1]["attachments"][0]["videos"][0]["id"] == video["id"]

    await worker.process(worker.store.get(worker.queue.get_nowait()))
    assert db.app_conversation(chat)["title"] is None  # the home chat isn't named after a video
    history = client.get("/v1/history", params={"conversation_id": chat}, headers=AUTH).json()["messages"]
    # One card, on the brief; the "on it" line before it shows none.
    assert [len(m["attachments"]) for m in history] == [0, 0, 1]
    assert history[2]["attachments"][0]["videos"][0]["status"] == "ready"

    listed = client.get("/v1/videos", params={"q": "neural"}, headers=AUTH).json()
    assert listed["enabled"] and listed["videos"][0]["id"] == video["id"]
    assert client.get("/v1/videos", params={"q": "cooking"}, headers=AUTH).json()["videos"] == []
    full = client.get(f"/v1/videos/{video['id']}", headers=AUTH).json()
    assert full["tldr"] == BRIEF["tldr"] and full["moments"][0]["url"].endswith("&t=2s")
    frame = full["moments"][0]["frame"]
    assert photos.exists(frame) and full["cover"] == frame
    assert client.delete(f"/v1/videos/{video['id']}", headers=AUTH).json() == {"ok": True}
    assert not photos.exists(frame)  # its frames go with it
    assert client.get(f"/v1/videos/{video['id']}", headers=AUTH).status_code == 404
    history = client.get("/v1/history", params={"conversation_id": chat}, headers=AUTH).json()["messages"]
    assert all(not m["attachments"] for m in history)  # a deleted video's card goes


async def test_a_ready_video_is_a_page_in_the_vault(env, tmp_path):
    make, db, photos = env
    worker, agent, _ = make(json.dumps({**BRIEF, "answer": "Not very."}), '{"keep": [1]}')
    v = await worker.process(worker.start("https://youtu.be/IHZwWFHWa-w", CONVERSATION, "Is it hard?"))
    vault = Vault(tmp_path / "vault", StudyStore(db, ROME, files_dir=tmp_path / "files"))
    vault.videos, vault.photos = worker.store, photos
    assert await vault.sync() == {"written": 2, "removed": 0}
    page = (vault.folder / "Aide/Videos/How neural networks learn.md").read_text()
    frame = v["summary"]["moments"][0]["frame"]
    assert page.startswith("---\nurl: https://youtu.be/IHZwWFHWa-w\nchannel: \"3Blue1Brown\"\npublished: 2017-11-03\n")
    assert "> [!question] Is it hard?\n> Not very." in page and "## TL;DR\n" in page
    assert ("### [0:02](https://www.youtube.com/watch?v=IHZwWFHWa-w&t=2s) Recap\nThe structure of the network.\n\n"
            f"![[Aide/Videos/Frames/{frame}.jpg]]") in page
    assert "> [!quote]- Transcript\n> [0:00] Last video" in page and "automatic captions" in page
    assert (vault.folder / f"Aide/Videos/Frames/{frame}.jpg").read_bytes() == JPEG
    assert await vault.sync() == {"written": 0, "removed": 0}
    worker.store.delete(v["public_id"])  # deleted: its page and frame go
    assert await vault.sync() == {"written": 0, "removed": 2}


def test_grab_frame_tries_again_after_youtubes_first_403(monkeypatch):
    """A stream URL just handed out answers 403 for a couple of seconds, then serves it."""
    import asyncio
    from aide import videos

    class Proc:
        def __init__(self, code, out, err):
            self.returncode, self.out, self.err = code, out, err

        async def communicate(self):
            return self.out, self.err

    answers = [Proc(1, b"", b"Server returned 403 Forbidden (access denied)"), Proc(0, JPEG, b"")]
    calls = []

    async def fake_exec(*args, **kw):
        calls.append(args)
        return answers.pop(0)

    monkeypatch.setattr(videos.asyncio, "create_subprocess_exec", fake_exec)
    monkeypatch.setattr(videos, "FRAME_RETRY", 0)
    assert asyncio.run(videos.grab_frame("https://x", {}, 600)) == JPEG
    assert len(calls) == 2

    # Anything else isn't tried again.
    answers[:] = [Proc(1, b"", b"Invalid data found when processing input")]
    calls.clear()
    assert asyncio.run(videos.grab_frame("https://x", {}, 600)) is None
    assert len(calls) == 1


async def test_a_short_summary_is_said_first_and_the_card_fills_in_under_it(env):
    """Muse answers in seconds: the fast model's summary is said as soon as the transcript is in, the card under it
    shows how far the brief has got, and when it's ready the card fills in and nothing more is said."""
    make, db, photos = env
    worker, agent, engine = make(json.dumps({**BRIEF, "answer": "Not very."}), '{"keep": [5]}',
                                 quick="Gradient descent, explained.\n\n- **The cost** averages over examples [5:10].")
    v = worker.start("https://youtu.be/IHZwWFHWa-w", CONVERSATION, "Is it hard?")
    card = worker.store.card(v)
    assert card["progress"] == 0.03 and card["summarized"] is False and card["step"] == "Waiting to start"

    v = await worker.process(v)
    quick = engine.asked[0]
    assert quick["small"] and "The user asked: Is it hard?" in quick["content"][0]["text"]
    assert "[5:10] Gradient descent" in quick["content"][0]["text"]  # the transcript, with its times
    replies = [m for m in agent.visible_history(CONVERSATION) if m["role"] == "assistant"]
    assert len(replies) == 1  # said once: the brief only fills the card in
    said = replies[0]
    assert said["text"] == ("Gradient descent, explained.\n\n- **The cost** averages over examples "
                            "[5:10](https://www.youtube.com/watch?v=IHZwWFHWa-w&t=310s).")
    assert said["attachments"][0]["videos"][0]["id"] == v["public_id"]
    card = worker.store.card(v)
    assert v["status"] == "ready" and card["summarized"] and card["progress"] is None and card["frames"] == 1
    assert worker.store.full(v)["answer"] == "Not very."  # the page has the brief's own answer

    # A brief that then fails leaves the summary to stand: the card says so, the chat isn't told twice.
    worker2, agent2, _ = make("not json", quick="Short.")
    w = worker2.start("https://youtu.be/IHZwWFHWa-w", CONVERSATION, None)
    with pytest.raises(Exception):
        await worker2.process(w)
    await worker2._failed(worker2.store.get(w["public_id"]), "Something went wrong while I was reading the video.")
    texts = [m["text"] for m in agent2.visible_history(CONVERSATION) if m["role"] == "assistant"]
    assert texts[-1] == "Short." and worker2.store.card(worker2.store.get(w["public_id"]))["status"] == "failed"
