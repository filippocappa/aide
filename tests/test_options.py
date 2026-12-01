import asyncio
import json
import random
from collections import Counter

from aide.lessons import EVEN_PROMPT as LESSON_EVEN_PROMPT
from aide.notebook import EVEN_PROMPT, mcqs, parse_question
from aide.options import deal, points_at_others, tell
from test_api import AUTH
from test_lessons import build, ls  # noqa: F401 (the fixtures)
from test_notebook import done, nb, sent  # noqa: F401


def test_a_right_option_that_stands_out_by_its_length():
    assert tell(["Demand, because firms make what is bought while prices stay put", "Prices", "Money"], 0)
    assert not tell(["Demand sets output", "Prices set output", "Money sets output"], 0)
    assert not tell(["Short", "A much longer wrong option"], 0)


def test_keys_are_dealt_evenly_and_never_run_on():
    picks = deal([4] * 400, random.Random(3))
    assert all(80 <= n <= 120 for n in Counter(picks).values())
    assert not any(a == b == c for a, b, c in zip(picks, picks[1:], picks[2:]))  # never AAA
    counts = [3, 3, 3, 4, 3, 2]
    assert all(p < n for p, n in zip(deal(counts, random.Random(1)), counts))


def test_an_option_pointing_at_others_keeps_its_place():
    assert points_at_others(["Ann", "Bob", "Both A and B"]) and points_at_others(["x", "All of the above"])
    assert not points_at_others(["A company's shares", "A partnership", "Capital"])


QUESTIONS = """## Exam-style questions
**1.** Who is liable for the S.p.A.'s debts?
- A) The shareholders
- B) The company alone, with its own assets, never its shareholders beyond what they put in
- C) The directors
> [!success]- Answer
> **B**. The company's assets answer for its debts.

**2.** What is the minimum capital of an S.p.A.?
- A) €50,000
- B) €10,000
- C) €120,000
> [!success]- Answer
> **A**. Art. 2327 C.C.

**3.** Who appoints the first directors?
- A) The deed of incorporation
- B) The court
- C) The board itself
> [!success]- Answer
> **A**. They're named in the deed."""


async def test_a_pages_keys_are_dealt_and_its_wrong_options_evened_out(nb, monkeypatch):
    monkeypatch.setattr("aide.notebook.deal", lambda counts, rng: [2, 0, 1])  # C, A (as it is), B
    topic = nb.notebook.add_topic(nb.macro["id"], "S.p.A.", "", [])
    one = ("**1.** Who is liable for the S.p.A.'s debts?\n- A) The shareholders, each for the whole debt and with "
           "everything they own\n- B) The directors, jointly, for any debt they signed for the company\n"
           "- C) The company alone, with its own assets\n> [!success]- Answer\n> **C**. The company's assets answer "
           "for its debts; the shareholders risk only what they put in.")
    three = "**3.** Who names the first directors, usually?\n- A) The court\n- B) The deed\n- C) The board\n" \
            "> [!success]- Answer\n> **B**. The deed."  # the question changed: refused
    nb.client.responses += [done(json.dumps([{"n": 1, "block": one}, {"n": 3, "block": three}]))]
    out = await nb.worker.even_options(topic, QUESTIONS, every=True)
    request, = nb.client.requests
    assert request["system"] == EVEN_PROMPT and request["model"] == "smart"
    asked = sent(request)
    assert "(The right answer goes at: C)" in asked and "(The right answer goes at: B)" in asked
    assert "minimum capital" not in asked  # its key is where it was dealt and nothing gives it away
    got = {n: parse_question(q) for n, q in mcqs(out).items()}
    assert got[1]["key"] == "C" and got[1]["text"] == "Who is liable for the S.p.A.'s debts?"
    assert got[2]["key"] == "A" and got[3]["key"] == "A" and "**3.** Who appoints the first directors?" in out
    # a merge evens out only the questions that are new
    assert await nb.worker.even_options(topic, out, out) == out and len(nb.client.requests) == 1


LONG = "Demand, because firms make what is bought while prices stay fixed in the short run"
EVENED = """@@ check 1.1
What sets output in the short run?
- [ ] The money supply, through the interest rate and the investment it allows
- [x] Demand, because firms make what is bought while prices stay fixed
- [ ] Prices, because firms produce more whenever the price level is higher
Explain: whatever it says here is not used"""


def test_a_lesson_check_that_gives_itself_away_is_evened_out(ls):
    demand = ls.topics[0]
    lesson = ls.api.post(f"/v1/topics/{demand['public_id']}/lesson", headers=AUTH).json()
    build(ls)
    assert len(ls.ask.calls) == 1  # the written lesson has nothing to even out
    row = ls.store.lesson(lesson["id"])
    content = row["content"]
    check = content["steps"][0]["checks"][0]
    next(o for o in check["options"] if o["letter"] == check["key"])["text"] = LONG
    ls.store._save(row["id"], content=content)
    ls.api.post(f"/v1/lessons/{lesson['id']}/check", json={"step": 1, "check": 1, "answer": check["key"]},
                headers=AUTH)
    ls.ask.answers[LESSON_EVEN_PROMPT] = [EVENED]
    assert asyncio.run(ls.store.even_out(lesson["id"])) == 1
    asked = ls.ask.calls[-1]
    assert asked["system"] == LESSON_EVEN_PROMPT and not asked["fast"]
    assert "# Step 1: Demand makes output" in asked["text"] and "@@ check 1.1" in asked["text"]
    assert "@@ check 1.2" not in asked["text"]
    after = ls.store.lesson(lesson["id"])
    new = after["content"]["steps"][0]["checks"][0]
    assert new["question"] == check["question"] and new["explain"] == check["explain"]  # kept as they were
    right = next(o for o in new["options"] if o["letter"] == new["key"])
    assert right["text"] == "Demand, because firms make what is bought while prices stay fixed"
    assert after["answers"]["1.1"]["answer"] == new["key"] and after["answers"]["1.1"]["correct"]
    assert after["content"]["steps"][0]["checks"][1] == content["steps"][0]["checks"][1]
    assert asyncio.run(ls.store.even_out(lesson["id"])) == 0  # nothing left: no call


async def test_a_mock_question_keeps_its_topic_when_evened_out(nb, monkeypatch):
    monkeypatch.setattr("aide.notebook.deal", lambda counts, rng: [0])
    mock = ("**1.** What is the minimum capital of an S.p.A.?\n- A) €10,000\n- B) €50,000\n- C) €120,000\n"
            "> [!success]- Answer\n> **B**. Art. 2327 C.C.\n> Topic: [[S.p.A.]]")
    block = ("**1.** What is the minimum capital of an S.p.A.?\n- A) €50,000\n- B) €10,000\n- C) €120,000\n"
             "> [!success]- Answer\n> **A**. Art. 2327 C.C.")
    nb.client.responses += [done(json.dumps([{"n": 1, "block": block}]))]
    out = await nb.worker.even_options({"title": "mock", "public_id": "m_1"}, mock, every=True)
    assert out.endswith("> **A**. Art. 2327 C.C.\n> Topic: [[S.p.A.]]")
