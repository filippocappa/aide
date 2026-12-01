import asyncio
import json
import random
from types import SimpleNamespace

import httpx
import pytest
from fastapi.testclient import TestClient

from aide.channels.api import create_app
from aide.lessons import BUILD_PROMPT, LessonStore
from aide.reminders import ReminderStore
from aide.speech import Speech, SpeechError, spoken
from test_api import AUTH, TOKEN
from test_lessons import LESSON, FakeAsk, build
from test_notebook import nb  # noqa: F401 (the fixture)
from test_study import ROME


class FakeEleven:
    """ElevenLabs' text-to-speech: every request kept; `refuse` answers with that status instead."""

    def __init__(self):
        self.calls: list[dict] = []
        self.refuse: tuple[int, dict] | None = None

    def __call__(self, request: httpx.Request) -> httpx.Response:
        body = json.loads(request.content)
        self.calls.append({"path": request.url.path, "key": request.headers.get("xi-api-key"), **body})
        if self.refuse:
            return httpx.Response(self.refuse[0], json=self.refuse[1])
        return httpx.Response(200, content=b"ID3 mp3 of " + body["text"].encode(),
                              headers={"x-character-count": str(len(body["text"]))})


def test_a_step_is_read_without_markdown_or_formulas():
    text = spoken("Demand makes output", "When you spend, **someone** earns:\n\n$$Y = C + I + G$$\n\n"
                  "- one *idea*\n- [[Topic|another]] with $c_1$\n\n![a figure](figure:f_ab/2)")
    assert text == "Demand makes output. When you spend, someone earns: one idea. another with c₁."
    assert spoken("", "Just this.") == "Just this."
    # The formula in words where the formula is, the rest of the step around it.
    assert spoken("Rules", "Pay a quarter.\n\n$$P \\ge 0.25 C$$\n\nThen the rest.\n$$X$$", "P is at least a quarter of C") \
        == "Rules. Pay a quarter. P is at least a quarter of C. Then the rest."
    assert spoken("", "With $c_1$ only.", "c one") == "With c₁ only."
    assert len(spoken("T", "A sentence here. " * 600)) <= 5_000


def test_made_once_then_kept(tmp_path):
    eleven = FakeEleven()
    speech = Speech("sk", tmp_path, voices={"it": "voice-it"},
                    http=httpx.AsyncClient(transport=httpx.MockTransport(eleven)))

    async def go():
        return await asyncio.gather(speech.audio("Ciao a tutti.", "it"), speech.audio("Ciao a tutti.", "it"))

    first, second = asyncio.run(go())
    assert first == second and first.read_bytes() == b"ID3 mp3 of Ciao a tutti." and len(eleven.calls) == 1
    call = eleven.calls[0]
    assert call["path"] == "/v1/text-to-speech/voice-it" and call["key"] == "sk"
    assert call["model_id"] == "eleven_flash_v2_5" and "language_code" not in call  # Italian: left to the model
    asyncio.run(speech.audio("Ciao a tutti.", "it"))
    assert len(eleven.calls) == 1  # from the folder
    asyncio.run(speech.audio("Hello.", "en"))
    assert eleven.calls[-1]["path"] != "/v1/text-to-speech/voice-it"  # English has its own (the default)

    eleven.refuse = (401, {"detail": {"status": "quota_exceeded", "message": "This request exceeds your quota."}})
    with pytest.raises(SpeechError) as e:
        asyncio.run(speech.audio("Something new.", "en"))
    assert e.value.status == 402
    assert not Speech(None, tmp_path).enabled


@pytest.fixture
def api(nb, tmp_path):
    cid = nb.macro["id"]
    t = nb.notebook.add_topic(cid, "Demand")
    nb.notebook.set_body(t["id"], "Output follows demand.")
    store = LessonStore(nb.notebook, FakeAsk({BUILD_PROMPT: [LESSON]}), rng=random.Random(1))
    eleven = FakeEleven()
    speech = Speech("sk", tmp_path / "speech", http=httpx.AsyncClient(transport=httpx.MockTransport(eleven)))
    client = TestClient(create_app(nb.agent, ReminderStore(nb.db.conn), None, ROME, TOKEN, study=nb.study,
                                   notebook=nb.notebook, lessons=store, speech=speech))
    lesson = client.post(f"/v1/topics/{t['public_id']}/lesson", headers=AUTH).json()
    build(SimpleNamespace(store=store))
    return SimpleNamespace(client=client, eleven=eleven, speech=speech, lesson=lesson["id"],
                           topic=t["public_id"])


def test_a_step_read_aloud(api):
    url = f"/v1/lessons/{api.lesson}/speech"
    r = api.client.get(url, params={"step": 1}, headers=AUTH)
    assert r.status_code == 200 and r.headers["content-type"] == "audio/mpeg"
    assert api.eleven.calls[0]["text"] == ("Demand makes output. When you spend, someone earns: demand sets output "
                                           "in the short run. Y equals C plus I plus G.")  # its `say` for the formula
    again = api.client.get(url, params={"step": 1, "part": "again"}, headers=AUTH)
    assert again.status_code == 200 and api.eleven.calls[1]["text"] == "Think of a café: more customers, more coffee made."
    api.client.get(url, params={"step": 1}, headers=AUTH)
    assert len(api.eleven.calls) == 2  # kept
    assert api.client.get(url, params={"step": 9}, headers=AUTH).status_code == 404
    api.eleven.refuse = (402, {"detail": "payment required"})
    assert api.client.get(url, params={"step": 2}, headers=AUTH).status_code == 402
    api.speech.api_key = None
    assert api.client.get(url, params={"step": 1}, headers=AUTH).status_code == 503


def test_the_whole_lesson_as_its_listened_to():
    from aide.lessons import parse_lesson
    from aide.speech import PAUSE_S, lesson_script
    content = parse_lesson(LESSON, random.Random(1))
    chapters = lesson_script(content, "Demand", lambda text: "en")
    assert [(c["title"], c["step"]) for c in chapters] == [("Demand", 0), ("Demand makes output", 1),
                                                          ("The multiplier", 2)]
    intro = chapters[0]["pieces"][0][0]
    assert intro.startswith("Demand. Why do prices rise") and "You'll be able to find the multiplier." in intro
    first = chapters[1]["pieces"]
    # The step as its speaker button reads it, then each check: the question, a pause, the answer explained.
    assert first[0] == (spoken("Demand makes output", content["steps"][0]["body"], content["steps"][0]["say"]), "en")
    assert len(first) == 7 and first[2] == PAUSE_S and first[5] == PAUSE_S
    assert first[1][0].startswith("Question. What sets output in the short run? Option A:")
    assert first[3][0].startswith("The answer is ") and first[3][0].endswith(": Demand. Firms make what's bought.")
    written = chapters[2]["pieces"][-3:]
    assert written[0][0] == "Question. Why is the multiplier above 1?"
    assert written[2][0] == "A good answer. spending becomes income that is partly spent again."
    italian = lesson_script(content, "Domanda", lambda text: "it")
    assert italian[1]["pieces"][1][0].startswith("Domanda.") and italian[1]["pieces"][1][1] == "it"


def test_the_whole_lesson_read_aloud(api, monkeypatch):
    joined: list[list[str]] = []

    async def join(files, out):
        joined.append([f.name for f in files])
        out.write_bytes(b"ID3 the lesson")
        return [10.0 if f.name.startswith("silence") else 20.0 for f in files]

    async def silence(seconds):
        path = api.speech.folder / f"silence-{seconds:g}.mp3"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(b"ID3 silence")
        return path

    monkeypatch.setattr(api.speech, "_join", join)
    monkeypatch.setattr(api.speech, "_silence", silence)
    api.client.get(f"/v1/lessons/{api.lesson}/speech", params={"step": 1}, headers=AUTH)
    assert len(api.eleven.calls) == 1
    r = api.client.get(f"/v1/lessons/{api.lesson}/audio", headers=AUTH)
    assert r.status_code == 200, r.text
    info = r.json()
    assert [c["step"] for c in info["chapters"]] == [0, 1, 2]
    assert info["chapters"][1]["start_s"] == 20.0 and info["chapters"][2]["start_s"] == 20.0 + 5 * 20 + 2 * 10
    texts = [c["text"] for c in api.eleven.calls]
    assert texts.count(texts[0]) == 1  # step 1 was heard already: not made again
    made = len(api.eleven.calls)
    again = api.client.get(f"/v1/lessons/{api.lesson}/audio", headers=AUTH).json()
    assert again == info and len(api.eleven.calls) == made and len(joined) == 1  # kept
    f = api.client.get(info["url"], headers=AUTH)
    assert f.status_code == 200 and f.headers["content-type"] == "audio/mpeg" and f.content == b"ID3 the lesson"
    assert api.client.get(f"/v1/lessons/{api.lesson}/audio/../../x", headers=AUTH).status_code == 404
    assert api.client.get(f"/v1/lessons/{api.lesson}/audio/{'0' * 20}", headers=AUTH).status_code == 404
    api.speech.api_key = None
    assert api.client.get(f"/v1/lessons/{api.lesson}/audio", headers=AUTH).status_code == 503


def test_a_voice_round(api):
    """The app's hands-free lesson: a check read out, a spoken answer marked in code, what's said after it."""
    lesson = api.client.get(f"/v1/topics/{api.topic}/lesson", headers=AUTH).json()
    c = next(c for c in lesson["steps"][0]["checks"] if c["type"] == "choice")
    key = next(o["letter"] for o in c["options"] if o["text"] == "Demand")
    url = f"/v1/lessons/{api.lesson}/speech"
    r = api.client.get(url, params={"step": 1, "part": "check", "check": c["n"]}, headers=AUTH)
    assert r.status_code == 200 and api.eleven.calls[-1]["text"].startswith("Question.")
    assert f"Option {key}: Demand" in api.eleven.calls[-1]["text"]
    said = api.client.post(f"/v1/lessons/{api.lesson}/check/spoken", headers=AUTH,
                           json={"step": 1, "check": c["n"], "spoken": "I think it's demand"}).json()
    assert said["correct"] and said["answer"] == key and not said["blank"]
    api.client.get(url, params={"step": 1, "part": "right", "check": c["n"]}, headers=AUTH)
    assert api.eleven.calls[-1]["text"] == "Right. Firms make what's bought."
    api.client.get(url, params={"step": 1, "part": "wrong", "check": c["n"]}, headers=AUTH)
    assert api.eleven.calls[-1]["text"].startswith(f"Not quite. The answer is {key}: Demand")
    blank = api.client.post(f"/v1/lessons/{api.lesson}/check/spoken", headers=AUTH,
                            json={"step": 1, "check": c["n"], "spoken": "non lo so"}).json()
    assert blank["blank"] and blank["key"] == key
    unclear = api.client.post(f"/v1/lessons/{api.lesson}/check/spoken", headers=AUTH,
                              json={"step": 1, "check": c["n"], "spoken": "wait, what was the question?"})
    assert unclear.status_code == 422
    assert api.client.get(url, params={"step": 1, "part": "unclear"}, headers=AUTH).status_code == 200
    assert api.client.get(url, params={"step": 1, "part": "check"}, headers=AUTH).status_code == 400
    assert api.client.get(url, params={"step": 1, "part": "check", "check": 9}, headers=AUTH).status_code == 404
