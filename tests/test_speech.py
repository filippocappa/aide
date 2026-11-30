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
    assert call["model_id"] == "eleven_flash_v2_5" and call["language_code"] == "it"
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
    return SimpleNamespace(client=client, eleven=eleven, speech=speech, lesson=lesson["id"])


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
