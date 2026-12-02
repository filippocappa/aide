import asyncio
import json
import random
from types import SimpleNamespace

import pytest
from fastapi.testclient import TestClient

from aide.channels.api import create_app
from aide.lessons import (ASK_PROMPT, BLIND_PROMPT, BUILD_PROMPT, EXPLAIN_PROMPT, REVIEW_PROMPT, TRANSLATE_PROMPT,
                          UPGRADE_PROMPT, LessonStore,
                          parse_lesson)
from aide.quiz import MARK_PROMPT
from aide.reminders import ReminderStore
from test_api import AUTH, TOKEN
from test_notebook import nb  # noqa: F401 (the fixture)
from test_study import ROME

LESSON = r"""# Hook
Why do prices rise when the central bank prints money? This topic is 3–4 questions on the exam.
# Goals
- You'll be able to read the IS curve
- You'll be able to find the multiplier
# Step: Demand makes output
When you spend, someone earns: **demand** sets output in the short run.
$$Y = C + I + G$$
## Again
Think of a café: more customers, more coffee made.
## Say
Y equals C plus I plus G.
## Key idea
Output follows demand in the short run.
## Choice
What sets output in the short run?
- [x] Demand :: Firms make what's bought.
- [ ] The money supply alone :: Money works through interest rates, not directly.
- [ ] Prices :: Prices are fixed in the short run here.
Explain: In the short run prices don't move, so firms make
what's bought: output follows demand.
## Choice
G rises by 10. What happens to Y at first?
- [ ] It rises by exactly 10 :: Spending is someone's income, spent again.
- [x] It rises by more than 10 :: The multiplier.
Explain: Y rises by 10 times $\frac{1}{1-c_1}$.
# Step: The multiplier
Each euro spent is spent again, in part: with $c_1 = 0.6$ the multiplier is $\frac{1}{1-c_1} = 2.5$.
## Again
A rumour passed on: each person tells 60% of what they heard.
## Key idea
The multiplier is $\frac{1}{1-c_1}$.
## Choice
With $c_1 = 0.5$ the multiplier is:
- [ ] 0.5 :: That's $c_1$ itself.
- [x] 2 :: $\frac{1}{1-0.5} = 2$.
- [ ] 1.5 :: Added, not divided.
- [ ] 5 :: That's $\frac{1}{0.2}$.
## Write
Why is the multiplier above 1?
Answer: spending becomes income that is partly spent again.
# Step: A broken one
No check here, so it's left out.
"""


class FakeAsk:
    """Answers by prompt: a list of answers per prompt, used up in order; every call recorded."""

    def __init__(self, answers: dict[str, list[str]]):
        self.answers = answers
        self.calls: list[dict] = []

    async def __call__(self, system, content, max_tokens, fast, live):
        self.calls.append({"system": system, "text": content[0]["text"], "fast": fast, "live": live})
        answer = self.answers[system].pop(0)
        if isinstance(answer, Exception):
            raise answer
        return answer


@pytest.fixture
def ls(nb):
    cid = nb.macro["id"]
    topics = []
    for title, body in [("Demand", "Output follows demand.\n\n$$Y = C + I + G$$"), ("The multiplier", "1/(1-c1)."),
                        ("Not written", ""), ("IS-LM", "Both markets at once.")]:
        t = nb.notebook.add_topic(cid, title)
        if body:
            nb.notebook.set_body(t["id"], body)
        topics.append(nb.notebook.topic(t["public_id"]))
    ask = FakeAsk({BUILD_PROMPT: [LESSON, LESSON, LESSON], ASK_PROMPT: [], MARK_PROMPT: [], EXPLAIN_PROMPT: []})
    store = LessonStore(nb.notebook, ask, rng=random.Random(1))
    api = TestClient(create_app(nb.agent, ReminderStore(nb.db.conn), None, ROME, TOKEN, study=nb.study,
                                notebook=nb.notebook, lessons=store))
    return SimpleNamespace(nb=nb, api=api, store=store, ask=ask, cid=cid, topics=topics)


def build(ls) -> None:
    while not ls.store.queue.empty():
        asyncio.run(ls.store.build(ls.store.queue.get_nowait()))


def test_parse_lesson_reads_the_tagged_text_and_keeps_latex():
    lesson = parse_lesson(LESSON, random.Random(1))
    assert lesson["goals"] == ["You'll be able to read the IS curve", "You'll be able to find the multiplier"]
    assert lesson["hook"].startswith("Why do prices rise")
    assert [s["title"] for s in lesson["steps"]] == ["Demand makes output", "The multiplier"]  # the broken one left out
    one, two = lesson["steps"]
    assert "$$Y = C + I + G$$" in one["body"] and one["say"] == "Y equals C plus I plus G." and two["say"] is None
    assert one["again"].startswith("Think of a café")
    choice, second = one["checks"]  # two multiple choices, each explained
    assert choice["type"] == "choice" and len(choice["options"]) == 3
    right = next(o for o in choice["options"] if o["letter"] == choice["key"])
    assert right["text"] == "Demand" and right["why"] == "Firms make what's bought."
    assert choice["explain"] == "In the short run prices don't move, so firms make\nwhat's bought: output follows demand."
    assert second["type"] == "choice" and second["question"] == "G rises by 10. What happens to Y at first?"
    assert len(second["options"]) == 2 and second["explain"] == r"Y rises by 10 times $\frac{1}{1-c_1}$."
    # an older lesson's step: a choice and a written check
    assert "explain" not in two["checks"][0] and two["checks"][1] == {
        "type": "write", "question": "Why is the multiplier above 1?",
        "answer": "spending becomes income that is partly spent again."}
    assert r"\frac{1}{1-0.5}" in next(o["why"] for o in two["checks"][0]["options"] if o["text"] == "2")
    with pytest.raises(ValueError):
        parse_lesson("# Hook\nNothing else.")


def test_a_lesson_written_from_the_notes_then_gone_through(ls):
    demand = ls.topics[0]
    assert ls.api.get(f"/v1/topics/{demand['public_id']}/lesson", headers=AUTH).status_code == 404
    r = ls.api.post(f"/v1/topics/{demand['public_id']}/lesson", headers=AUTH)
    assert r.status_code == 202 and r.json()["status"] == "building" and r.json()["steps"] == []
    # asked again while it's written: the same one, not a second
    assert ls.api.post(f"/v1/topics/{demand['public_id']}/lesson", headers=AUTH).json()["id"] == r.json()["id"]
    build(ls)
    call = ls.ask.calls[0]
    assert call["system"] == BUILD_PROMPT and not call["fast"] and not call["live"]  # may wait at the plan's limit
    assert "Topic: Demand\n" in call["text"] and "Y = C + I + G" in call["text"]
    assert "After it: The multiplier; IS-LM" in call["text"]

    lesson = ls.api.get(f"/v1/topics/{demand['public_id']}/lesson?plain=true&latex=true", headers=AUTH).json()
    assert lesson["status"] == "ready" and lesson["count"] == len(lesson["steps"]) == 2
    assert lesson["topic"] == {"id": demand["public_id"], "title": "Demand"} and lesson["at"] == 0
    step = lesson["steps"][0]
    assert step["say"] == "Y equals C plus I plus G." and step["answers"] == {}
    choice = step["checks"][0]
    assert "key" not in choice and all("why" not in o for o in choice["options"])  # nothing given away
    assert step["checks"][1]["type"] == "choice" and "explain" not in step["checks"][1]
    assert lesson["steps"][1]["checks"][1] == {"n": 2, "type": "write", "question": "Why is the multiplier above 1?"}

    raw = ls.store.lesson(lesson["id"])["content"]["steps"][0]["checks"][0]
    wrong = next(o["letter"] for o in raw["options"] if o["letter"] != raw["key"])
    got = ls.api.post(f"/v1/lessons/{lesson['id']}/check", json={"step": 1, "check": 1, "answer": wrong},
                      headers=AUTH).json()
    assert got["correct"] is False and got["key"] == raw["key"] and got["key_why"] == "Firms make what's bought."
    assert got["feedback"] in {o["why"] for o in raw["options"]} and got["key_text"] == "Demand"
    assert got["explanation"].startswith("In the short run prices don't move")
    assert len(ls.ask.calls) == 1  # a choice needs no model

    ls.ask.answers[MARK_PROMPT].append(json.dumps({"points": 1, "feedback": "Right: times the multiplier."}))
    got = ls.api.post(f"/v1/lessons/{lesson['id']}/check",
                      json={"step": 2, "check": 2, "answer": "it goes up by more than 10"}, headers=AUTH).json()
    assert got["correct"] is True and got["awarded"] == 1 and got["feedback"] == "Right: times the multiplier."
    assert got["explanation"] is None and got["key_text"] is None
    assert ls.ask.calls[-1]["fast"] and ls.ask.calls[-1]["live"]  # the fast model, never waiting
    assert "it goes up by more than 10" in ls.ask.calls[-1]["text"]

    ls.ask.answers[MARK_PROMPT].append(RuntimeError("down"))  # a mark that fails: what was expected, no verdict
    got = ls.api.post(f"/v1/lessons/{lesson['id']}/check", json={"step": 2, "check": 2, "answer": "more"},
                      headers=AUTH).json()
    assert got["correct"] is None and got["expected"].startswith("spending becomes income")

    ls.ask.answers[ASK_PROMPT].append("Because each euro is spent again.")
    r = ls.api.post(f"/v1/lessons/{lesson['id']}/ask",
                    json={"step": 2, "question": "why above 1?", "history": [{"q": "and c1?", "a": "the MPC"}]},
                    headers=AUTH)
    assert r.json()["answer"] == "Because each euro is spent again."
    sent = ls.ask.calls[-1]
    assert sent["live"] and sent["fast"] and "Their question: why above 1?" in sent["text"]
    assert "They asked: and c1?\nYou answered: the MPC" in sent["text"] and '"The multiplier"' in sent["text"]

    assert ls.api.post(f"/v1/lessons/{lesson['id']}/progress", json={"at": 1}, headers=AUTH).json()["at"] == 1
    assert ls.api.post(f"/v1/lessons/{lesson['id']}/progress", json={"at": 9}, headers=AUTH).status_code == 400
    again = ls.api.get(f"/v1/topics/{demand['public_id']}/lesson", headers=AUTH).json()
    assert again["at"] == 1 and again["started_at"] and again["steps"][0]["answers"]["1"]["correct"] is False
    assert again["steps"][1]["answers"]["2"]["correct"] is None

    ls.ask.answers[EXPLAIN_PROMPT].append(json.dumps({
        "verdict": "partly", "got": ["demand sets output"], "missing": ["the multiplier's formula"],
        "review": [2, 7], "feedback": "Good start. Look at the multiplier again."}))
    done = ls.api.post(f"/v1/lessons/{lesson['id']}/finish", json={"explanation": "Demand makes output."},
                       headers=AUTH).json()
    assert done["finished_at"] and done["at"] == 2 and done["verdict"] == "partly"
    assert done["explained"]["review"] == [2] and done["explained"]["missing"] == ["the multiplier's formula"]
    assert "1. Demand makes output: Output follows demand" in ls.ask.calls[-1]["text"]
    assert ls.ask.calls[-1]["fast"] and ls.ask.calls[-1]["live"]
    assert done["next"] == {"id": ls.topics[1]["public_id"], "title": "The multiplier"}
    # the next one is being written already
    assert ls.store.for_topic(ls.topics[1]["id"])["status"] == "building"


def test_the_path_through_a_course_and_lessons_written_again(ls):
    path = ls.api.get(f"/v1/lessons?course={ls.cid}", headers=AUTH).json()
    assert [t["title"] for t in path["topics"]] == ["Demand", "The multiplier", "IS-LM"]  # written topics only
    assert path["next"] == ls.topics[0]["public_id"] and all(t["lesson"] is None for t in path["topics"])
    no_notes = ls.api.post(f"/v1/topics/{ls.topics[2]['public_id']}/lesson", headers=AUTH)
    assert no_notes.status_code == 409

    ls.api.post(f"/v1/topics/{ls.topics[0]['public_id']}/lesson", headers=AUTH)
    build(ls)
    lesson = ls.store.for_topic(ls.topics[0]["id"])
    asyncio.run(ls.store.finish(lesson["public_id"], None))
    path = ls.api.get(f"/v1/lessons?course={ls.cid}", headers=AUTH).json()
    assert path["next"] == ls.topics[1]["public_id"]
    assert path["topics"][0]["lesson"]["finished_at"] and path["topics"][1]["lesson"]["status"] == "building"

    # notes changed: a lesson not started is written again when asked for; a started one stays, marked stale
    build(ls)
    second = ls.store.for_topic(ls.topics[1]["id"])
    ls.nb.notebook.set_body(ls.topics[1]["id"], "The multiplier, rewritten.")
    ls.nb.notebook.set_body(ls.topics[0]["id"], "Demand, rewritten.")
    r = ls.api.post(f"/v1/topics/{ls.topics[1]['public_id']}/lesson", headers=AUTH).json()
    assert r["id"] == second["public_id"] and r["status"] == "building"
    r = ls.api.post(f"/v1/topics/{ls.topics[0]['public_id']}/lesson", headers=AUTH).json()
    assert r["status"] == "ready" and r["stale"] and r["finished_at"]
    r = ls.api.post(f"/v1/topics/{ls.topics[0]['public_id']}/lesson", json={"restart": True}, headers=AUTH).json()
    assert r["at"] == 0 and r["finished_at"] is None and r["stale"]
    r = ls.api.post(f"/v1/topics/{ls.topics[0]['public_id']}/lesson", json={"again": True}, headers=AUTH)
    assert r.status_code == 202 and r.json()["status"] == "building"


def test_a_lesson_that_cant_be_read_fails_and_can_be_asked_again(ls):
    ls.ask.answers[BUILD_PROMPT] = ["Sorry, no.", LESSON]
    ls.api.post(f"/v1/topics/{ls.topics[3]['public_id']}/lesson", headers=AUTH)
    build(ls)
    r = ls.api.get(f"/v1/topics/{ls.topics[3]['public_id']}/lesson", headers=AUTH).json()
    assert r["status"] == "failed" and r["error"]
    r = ls.api.post(f"/v1/topics/{ls.topics[3]['public_id']}/lesson", headers=AUTH)
    assert r.status_code == 202
    build(ls)
    assert ls.store.for_topic(ls.topics[3]["id"])["status"] == "ready"


def test_known_topics_are_skipped_on_the_path(ls):
    ls.store.mastery = lambda cid: [{"id": ls.topics[0]["public_id"], "known": 4, "learning": 0, "unseen": 0}]
    assert ls.api.get(f"/v1/lessons?course={ls.cid}", headers=AUTH).json()["next"] == ls.topics[1]["public_id"]


def test_the_path_puts_what_a_topic_builds_on_first_and_says_so(ls):
    demand, multiplier, _, islm = ls.topics
    ls.nb.notebook.set_prerequisites(ls.cid, {demand["public_id"]: [islm["public_id"]],
                                              multiplier["public_id"]: [demand["public_id"]]})
    path = ls.api.get(f"/v1/lessons?course={ls.cid}", headers=AUTH).json()
    assert [t["title"] for t in path["topics"]] == ["IS-LM", "Demand", "The multiplier"]
    assert path["next"] == islm["public_id"]
    by = {t["title"]: t for t in path["topics"]}
    assert by["Demand"]["builds_on"] == [islm["public_id"]]
    assert by["Demand"]["missing"] == [{"id": islm["public_id"], "title": "IS-LM"}]
    assert by["IS-LM"]["missing"] == [] and by["IS-LM"]["builds_on"] == []
    # Learning it anyway: a wrong check points back at what it builds on.
    lesson = ls.api.post(f"/v1/topics/{demand['public_id']}/lesson", headers=AUTH).json()
    build(ls)
    raw = ls.store.lesson(lesson["id"])["content"]["steps"][0]["checks"][0]
    wrong = next(o["letter"] for o in raw["options"] if o["letter"] != raw["key"])
    got = ls.api.post(f"/v1/lessons/{lesson['id']}/check", json={"step": 1, "check": 1, "answer": wrong},
                      headers=AUTH).json()
    assert got["weak_prerequisite"] == {"id": islm["public_id"], "title": "IS-LM", "retention": 0.0}
    key = ls.store.lesson(lesson["id"])["content"]["steps"][1]["checks"][0]["key"]
    right = ls.api.post(f"/v1/lessons/{lesson['id']}/check", json={"step": 2, "check": 1, "answer": key},
                        headers=AUTH).json()
    assert right["correct"] is True and "weak_prerequisite" not in right
    # Once IS-LM's lesson is finished, Demand no longer waits on it.
    islm_lesson = ls.api.post(f"/v1/topics/{islm['public_id']}/lesson", headers=AUTH).json()
    build(ls)
    asyncio.run(ls.store.finish(islm_lesson["id"], None))
    path = ls.api.get(f"/v1/lessons?course={ls.cid}", headers=AUTH).json()
    assert {t["title"]: t["missing"] for t in path["topics"]}["Demand"] == []


def test_a_lessons_length_follows_its_notes():
    from aide.lessons import steps_for
    assert steps_for("word " * 300) == 4 and steps_for("word " * 2800) == 10 and steps_for("word " * 9000) == 18


def test_a_lesson_read_in_italian(ls):
    demand = ls.topics[0]
    lesson = ls.api.post(f"/v1/topics/{demand['public_id']}/lesson", headers=AUTH).json()
    build(ls)
    italian = TRANSLATE_PROMPT.format(language="Italian")
    seen = []

    async def translate(system, content, max_tokens, fast, live):  # every block back with "IT " before it
        if system != italian:
            return await ls.ask(system, content, max_tokens, fast, live)
        seen.append((content[0]["text"], fast, live))
        out = []
        for part in content[0]["text"].split("@@ ")[1:]:
            key, _, text = part.partition("\n")
            if key != "s1.again" or len(seen) > 1:  # left out the first time: asked again
                out.append(f"@@ {key}\n" + ("IT " + text.strip() if key != "s2.body" else text.strip()))
        return "\n\n".join(out)

    ls.store.ask = translate
    assert ls.api.post(f"/v1/lessons/{lesson['id']}/translate", json={"lang": "fr"}, headers=AUTH).status_code == 400
    got = ls.api.post(f"/v1/lessons/{lesson['id']}/translate", json={"lang": "it"}, headers=AUTH).json()
    assert len(seen) == 2 and seen[0][1] and seen[0][2] and "@@ s1.c1.A.why" in seen[0][0]
    assert seen[1][0].startswith("@@ s1.again\n") and seen[1][0].count("@@ ") == 1  # only what was missing
    assert got["lang"] == "it" and got["hook"].startswith("IT Why do prices") and got["goals"][0].startswith("IT ")
    one = got["steps"][0]
    assert one["title"] == "IT Demand makes output" and one["again"].startswith("IT Think of a café")
    assert "$$Y = C + I + G$$" in one["body"] and all(o["text"].startswith("IT ") for o in one["checks"][0]["options"])
    # kept: asked again, no call; without lang, as written
    assert ls.api.get(f"/v1/topics/{demand['public_id']}/lesson?lang=it", headers=AUTH).json()["steps"][0]["title"] \
        == "IT Demand makes output" and len(seen) == 2
    plain = ls.api.get(f"/v1/topics/{demand['public_id']}/lesson", headers=AUTH).json()
    assert plain["lang"] is None and plain["steps"][0]["title"] == "Demand makes output"
    # a check says back in Italian; the letters are the same
    raw = ls.store.lesson(lesson["id"])["content"]["steps"][0]["checks"][0]
    r = ls.api.post(f"/v1/lessons/{lesson['id']}/check?lang=it", json={"step": 1, "check": 1, "answer": raw["key"]},
                    headers=AUTH).json()
    assert r["correct"] is True and r["key_why"] == "IT Firms make what's bought."
    # written again: the translation no longer counts
    ls.api.post(f"/v1/topics/{demand['public_id']}/lesson", json={"again": True}, headers=AUTH)
    build(ls)
    assert ls.api.get(f"/v1/topics/{demand['public_id']}/lesson?lang=it", headers=AUTH).json()["lang"] is None


UPGRADED = r"""# Step 2
Explain: Each euro spent is income
that is spent again, in part.
## Choice
With $c_1 = 0.8$, G up by 1 raises Y by:
- [ ] 0.8 :: That's only the first round.
- [x] 5 :: $\frac{1}{1-0.8} = 5$.
- [ ] 1 :: Spending is spent again.
Explain: $\frac{1}{0.2} = 5$.
"""


def test_an_older_lesson_given_two_choices_and_explanations(ls):
    demand = ls.topics[0]
    lesson = ls.api.post(f"/v1/topics/{demand['public_id']}/lesson", headers=AUTH).json()
    build(ls)
    ls.api.post(f"/v1/lessons/{lesson['id']}/check", json={"step": 2, "check": 2, "answer": "x"}, headers=AUTH)
    assert ls.store.outdated(ls.store.lesson(lesson["id"])["content"]) == [2]
    ls.ask.answers[UPGRADE_PROMPT] = [UPGRADED]
    assert asyncio.run(ls.store.upgrade(lesson["id"])) == 1
    call = ls.ask.calls[-1]
    assert call["system"] == UPGRADE_PROMPT and not call["fast"] and "# Step 1" not in call["text"]
    assert "In words: Why is the multiplier above 1?" in call["text"] and "- [x] 2 :: " in call["text"]
    after = ls.store.lesson(lesson["id"])
    one, two = after["content"]["steps"][1]["checks"]
    assert one["explain"] == "Each euro spent is income\nthat is spent again, in part." and one["question"].startswith("With $c_1 = 0.5$")
    assert two["type"] == "choice" and two["question"].startswith("With $c_1 = 0.8$") and two["explain"]
    assert "2.2" not in after["answers"] and ls.store.outdated(after["content"]) == []
    assert asyncio.run(ls.store.upgrade(lesson["id"])) == 0  # nothing left: no call
    assert ls.ask.calls[-1] is call


REVIEWED = r"""@@ step 2
# Step: The multiplier
Each euro spent is spent again, in part: with $c_1 = 0.6$ the multiplier is $\frac{1}{1-c_1} = 2.5$.
## Again
A rumour passed on: each person tells 60% of what they heard.
## Key idea
The multiplier is $\frac{1}{1-c_1}$.
## Choice
With $c_1 = 0.5$ the multiplier is:
- [ ] 0.5 :: That's $c_1$ itself.
- [x] 2 :: $\frac{1}{1-0.5} = 2$.
- [ ] 1.5 :: Added, not divided.
Explain: Divide 1 by $1-c_1$: $1/0.5 = 2$.
## Choice
With $c_1 = 0.8$ the multiplier is:
- [x] 5 :: $\frac{1}{0.2} = 5$.
- [ ] 0.8 :: That's $c_1$.
Explain: $1/(1-0.8) = 5$.
@@ changes
- Step 2: the second check now asks for the multiplier with $c_1 = 0.8$
"""


def test_a_lesson_reviewed_against_its_notes_before_the_exam(ls):
    demand = ls.topics[0]
    lesson = ls.api.post(f"/v1/topics/{demand['public_id']}/lesson", headers=AUTH).json()
    build(ls)
    ls.api.post(f"/v1/lessons/{lesson['id']}/check", json={"step": 2, "check": 1, "answer": "A"}, headers=AUTH)
    ls.api.post(f"/v1/lessons/{lesson['id']}/check", json={"step": 1, "check": 1, "answer": "A"}, headers=AUTH)
    before = ls.store.lesson(lesson["id"])
    key = before["content"]["steps"][0]["checks"][0]["key"]
    other = next(o["letter"] for o in before["content"]["steps"][0]["checks"][0]["options"] if o["letter"] != key)
    ls.ask.answers[BLIND_PROMPT] = [json.dumps({"1.1": other})]
    ls.ask.answers[REVIEW_PROMPT] = [REVIEWED]
    got = ls.api.post(f"/v1/lessons/{lesson['id']}/review", headers=AUTH).json()
    assert got == {"changed": [2], "changes": ["Step 2: the second check now asks for the multiplier with $c_1 = 0.8$"],
                   "disputed": ["1.1"]}
    blind, review = ls.ask.calls[-2:]
    assert blind["system"] == BLIND_PROMPT and blind["fast"] and "[1.1] What sets output" in blind["text"]
    assert "[2.2]" not in blind["text"]  # a written check isn't answered blind
    assert review["system"] == REVIEW_PROMPT and not review["fast"]
    assert "@@ step 1\n# Step: Demand makes output" in review["text"] and "## Write\nWhy is the multiplier" in review["text"]
    assert f"Step 1, multiple choice 1: the key is {key}, the second reader picked {other}" in review["text"]
    after = ls.store.lesson(lesson["id"])
    two = after["content"]["steps"][1]
    assert [c["type"] for c in two["checks"]] == ["choice", "choice"] and two["checks"][0]["explain"].startswith("Divide")
    assert after["content"]["steps"][0] == before["content"]["steps"][0]
    assert "2.1" not in after["answers"] and "1.1" in after["answers"]  # the changed step's answers dropped
    # reviewed as it stands: no call
    assert ls.api.post(f"/v1/lessons/{lesson['id']}/review", headers=AUTH).json()["skipped"]
    assert ls.ask.calls[-1] is review


def test_a_review_that_finds_nothing_or_breaks_a_check_changes_nothing(ls):
    lesson = ls.api.post(f"/v1/topics/{ls.topics[0]['public_id']}/lesson", headers=AUTH).json()
    build(ls)
    before = ls.store.lesson(lesson["id"])["content"]
    broken = REVIEWED.split("## Choice\nWith $c_1 = 0.8$")[0] + "@@ changes\n- Step 2: something"
    broken = broken.replace("@@ step 2", "@@ step 1")  # step 1 had two choices: one would be lost
    ls.ask.answers[BLIND_PROMPT] = ["not json"]
    ls.ask.answers[REVIEW_PROMPT] = [broken]
    assert ls.api.post(f"/v1/lessons/{lesson['id']}/review", headers=AUTH).json() == \
        {"changed": [], "changes": [], "disputed": []}
    assert ls.store.lesson(lesson["id"])["content"] == before
    assert ls.api.post("/v1/lessons/xx/review", headers=AUTH).status_code == 404


def test_a_practice_round_read_in_italian(ls):
    from aide.lessons import TEXTS_PROMPT
    from aide.notebook import mock_questions
    body = ("**1.** Who calls the meeting?\n- A) The board\n- B) The auditors\n- C) A notary\n- D) The court\n\n"
            "> Topic: [[Meetings]]\n> [!hint]- Hint\n> Art. 2366 c.c.\n\n> [!success]- Answer\n> **A**. The board does.")
    m = ls.nb.notebook.add_mock(ls.cid, 4, {"right": 1, "wrong": 0, "blank": 0}, mock_questions(body, {}), body)
    quiz = ls.api.post("/v1/quizzes", json={"course": ls.cid, "mock": m["public_id"]}, headers=AUTH).json()
    italian = TEXTS_PROMPT.format(language="Italian")
    seen = []

    async def translate(system, content, max_tokens, fast, live):  # every block back with "IT " before it
        assert system == italian and fast and live
        seen.append(content[0]["text"])
        blocks = [part.partition("\n") for part in content[0]["text"].split("@@ ")[1:]]
        return "\n\n".join(f"@@ {k}\nIT {t.strip()}" for k, _, t in blocks if "court" not in t or len(seen) > 1)

    ls.store.ask = translate
    url = f"/v1/quizzes/{quiz['id']}/translate"
    assert ls.api.post(url, json={"lang": "fr"}, headers=AUTH).status_code == 400
    got = ls.api.post(url, json={"lang": "it"}, headers=AUTH).json()
    assert len(seen) == 2 and seen[1].count("@@ ") == 1  # the one left out asked again, alone
    [q] = got["questions"]
    assert got["lang"] == "it" and q["n"] == 1 and q["text"] == "IT Who calls the meeting?"
    assert q["hint"] == "IT Art. 2366 c.c." and q["explanation"] == "IT The board does."
    assert [o["letter"] for o in q["options"]] == ["A", "B", "C", "D"] and q["options"][3]["text"] == "IT The court"
    # kept: asked again, no call
    assert ls.api.post(url, json={"lang": "it"}, headers=AUTH).json() == got and len(seen) == 2


def test_a_translation_out_of_step_is_asked_again(ls):
    """2026-12-02: the model split an explanation in two and numbered on, so each text after got the one before's
    translation (option A read "Il corso", the topic's title). Blocks that slip against their ids aren't kept."""
    from aide.notebook import mock_questions
    body = ("**1.** Who calls the meeting of the shareholders?\n- A) The board of directors, by a notice\n"
            "- B) The auditors, always\n- C) A notary\n- D) The court\n\n> Topic: [[Meetings]]\n"
            "> [!hint]- Hint\n> Art. 2366 c.c.\n\n> [!success]- Answer\n> **A**. The board does.\n>\n> Second part.")
    m = ls.nb.notebook.add_mock(ls.cid, 4, {"right": 1, "wrong": 0, "blank": 0}, mock_questions(body, {}), body)
    quiz = ls.api.post("/v1/quizzes", json={"course": ls.cid, "mock": m["public_id"]}, headers=AUTH).json()
    seen = []

    async def translate(system, content, max_tokens, fast, live):
        seen.append(content[0]["text"])
        blocks = [part.partition("\n") for part in content[0]["text"].split("@@ ")[1:]]
        out = []
        for k, _, t in blocks:  # the first time, the explanation's second paragraph as a block of its own
            first, _, rest = t.strip().partition("\n\n")
            out.append(f"@@ {k}\nIT {first}" + (f"\n\n@@ 7\nIT {rest}" if rest and len(seen) == 1 else
                                                (f"\n\nIT {rest}" if rest else "")))
        return "\n\n".join(out)

    ls.store.ask = translate
    got = ls.api.post(f"/v1/quizzes/{quiz['id']}/translate", json={"lang": "it"}, headers=AUTH).json()
    assert len(seen) == 2
    [q] = got["questions"]
    assert q["options"][0]["text"] == "IT The board of directors, by a notice" and q["text"].startswith("IT Who calls")


def test_a_number_written_again_replaces_the_question_before():
    """2026-12-02: the writer corrected a question in the text ("I need to correct this question…") and wrote it
    again under the same number; only the second is a question."""
    from aide.notebook import mock_questions
    q = ("**{n}.** {text}\n- A) Yes\n- B) No\n- C) Maybe\n- D) Never\n\n> [!success]- Answer\n> **{key}**. {why}\n\n")
    body = (q.format(n=1, text="Wrong one?", key="C", why="Hmm?? No.") + "I need to correct this question.\n\n"
            + q.format(n=1, text="Right one?", key="A", why="Because.") + q.format(n=2, text="Next?", key="B", why="So."))
    assert [(x["text"], x["key"]) for x in mock_questions(body, {})] == [("Right one?", "A"), ("Next?", "B")]
