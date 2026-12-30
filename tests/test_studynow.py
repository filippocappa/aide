import asyncio
from datetime import datetime, timedelta, timezone

import pytest

from aide.lessons import BUILD_PROMPT, LessonStore
from aide.quiz import QuizStore
from aide.studynow import NothingToStudy, StudyNow
from test_api import AUTH
from test_lessons import LESSON, FakeAsk
from test_notebook import nb  # noqa: F401 (the fixture)
from test_quiz import notebook_with_questions, with_cards


def ago(days: int) -> str:
    return (datetime.now(timezone.utc) - timedelta(days=days)).isoformat()


class FakePlan:
    def __init__(self, targets):
        self.targets = targets

    async def plan(self, fresh=False):
        return {"targets": self.targets}

    def invalidate(self):
        pass


def target(cid, rows, mocks=None, days_left=4):
    return {"course": cid, "what": "2nd mid-term", "kind": "mid-term", "date": "2026-12-03", "days_left": days_left,
            "need_min": 600, "status": "short", "topics": rows,
            "mocks": mocks or {"count": 2, "taken": 0, "minutes_each": 60}}


def row(t, learn=0, practise=0, known=0, items=3):
    return {"id": t["public_id"], "title": t["title"], "learn_min": learn, "practise_min": practise, "known": known,
            "items": items}


@pytest.fixture
def now(nb):
    t = notebook_with_questions(nb)
    with_cards(nb, t)
    quizzes = QuizStore(nb.notebook)
    lessons = LessonStore(nb.notebook, FakeAsk({BUILD_PROMPT: [LESSON] * 6}))
    lessons.mastery, lessons.scope = quizzes.mastery, quizzes.scope
    plan = FakePlan([])
    return type("Now", (), {"nb": nb, "t": t, "cid": nb.macro["id"], "quizzes": quizzes, "lessons": lessons,
                            "plan": plan, "store": StudyNow(plan, quizzes, lessons, nb.notebook, nb.study)})


def run(coro):
    return asyncio.run(coro)


def test_a_round_is_the_plans_next_lesson_then_a_recall_and_the_lesson_is_written_ahead(now):
    islm, pc = now.t["islm"], now.t["pc"]
    now.plan.targets = [target(now.cid, [row(pc, learn=40, practise=20), row(islm, learn=30)])]
    r = run(now.store.round())
    assert r["course"] == now.cid and r["exam"]["what"] == "2nd mid-term" and r["exam"]["days_left"] == 4
    lesson, recall = r["steps"]  # nothing due yet: no warm-up
    assert lesson["kind"] == "lesson" and lesson["topic"]["id"] == pc["public_id"]
    assert lesson["lesson"]["status"] == "building" and "Being written" in lesson["detail"]
    assert recall["kind"] == "practice" and recall["topics"][0]["id"] == pc["public_id"] and recall["title"].startswith("Recall")
    assert recall["count"] + recall["cards"] > 0 and r["minutes"] == lesson["minutes"] + recall["minutes"]
    # Asked for, then written: the next time it says where to start.
    lid = now.lessons.for_topic(pc["id"])["public_id"]
    run(now.lessons.build(lid))
    now.lessons.advance(lid, 1)
    again = run(now.store.round(now.cid))
    assert again["steps"][0]["detail"].startswith("From step 2 of")


def test_due_items_warm_up_first_and_only_whats_due(now):
    islm = now.t["islm"]
    now.plan.targets = [target(now.cid, [row(islm, practise=30)], days_left=30)]
    q = now.quizzes.bank(now.cid)[0]
    now.quizzes._record(now.cid, q, "Z", ago(1))  # missed yesterday: due today
    r = run(now.store.round())
    warm, main = r["steps"]
    assert (warm["kind"], warm["count"]) == ("review", 1) and warm["detail"] == "1 due card or question"
    assert main["kind"] == "practice" and main["title"].startswith("Practise") and main["topics"][0]["id"] == islm["public_id"]
    deck = now.quizzes.start_due(now.cid, new=False, limit=warm["count"])
    assert [x["qkey"] for x in deck["questions"]] == [q["qkey"]]


def test_mocks_when_nothing_is_left_to_learn_or_practise_then_the_weakest_topic(now):
    islm, pc = now.t["islm"], now.t["pc"]
    now.plan.targets = [target(now.cid, [row(islm, known=3), row(pc, known=1)])]
    assert run(now.store.round())["steps"][0]["kind"] == "mocks"
    now.plan.targets = [target(now.cid, [row(islm, known=3), row(pc, known=1)], {"count": 2, "taken": 2})]
    [review] = run(now.store.round())["steps"]
    assert review["title"] == "Review Phillips curve"


def test_the_weakest_topic_is_the_one_the_rounds_went_worst_on_until_its_gone_over(now):
    """In the Maths plan's dry run (2026-12-30) every "Review the weakest topics" was the book's first two: nothing in
    their question banks was answered yet, and the rounds' results weren't looked at."""
    islm, pc = now.t["islm"], now.t["pc"]
    now.plan.targets = [target(now.cid, [row(islm), row(pc)], {"count": 1, "taken": 1})]

    def reviewed() -> str:
        [review] = run(now.store.round())["steps"]
        return review["title"]

    def paper(answers: dict, *topics, **q) -> None:
        m = now.nb.notebook.add_mock(now.cid, 20, {"right": 1, "wrong": 0, "blank": 0}, [
            {"type": "mcq", "topic": t["public_id"], "topic_title": t["title"], "text": f"Case {n} {t['title']}",
             "options": [{"letter": x, "text": x} for x in "ABCD"], "key": "A", "explanation": "", "hint": "Look."} | q
            for n, t in enumerate(topics)], "", title="Round")
        taken = now.quizzes.start_mock(m["public_id"])
        now.quizzes.finish(taken["public_id"], answers)

    assert reviewed() == f"Review {islm['title']}"  # nothing answered: the first
    paper({"1": "A", "2": "B", "3": None}, islm, pc, pc)  # a wrong one and a blank
    assert now.quizzes.slips(now.cid) == {pc["public_id"]: 2.0}
    assert reviewed() == "Review Phillips curve"
    card = now.quizzes.cards(now.cid, [pc["public_id"]]) + now.quizzes.bank(now.cid, [pc["public_id"]])
    now.quizzes._record(now.cid, card[0], "A", datetime.now(timezone.utc).isoformat())  # gone over since
    assert now.quizzes.slips(now.cid) == {} and reviewed() == f"Review {islm['title']}"


def test_an_open_answer_counts_for_the_points_it_lost_once_its_marked(now):
    pc = now.t["pc"]
    m = now.nb.notebook.add_mock(now.cid, 120, {"right": 1, "wrong": 0, "blank": 0}, [
        {"type": "open", "topic": pc["public_id"], "topic_title": pc["title"], "text": "Derive it.", "points": 4.0,
         "model_answer": "So.", "rubric": ""}], "")
    q = now.quizzes.start_mock(m["public_id"])
    now.quizzes.finish(q["public_id"], {"1": {"text": "Half of it", "photos": []}})
    assert now.quizzes.slips(now.cid) == {}
    now.quizzes.set_grades(q["public_id"], {1: (1.0, "Three quarters missing.")})
    assert now.quizzes.slips(now.cid) == {pc["public_id"]: 0.75}


def test_without_an_exam_the_paths_next_topic_and_nothing_to_study_says_so(now, nb):
    r = run(now.store.round(now.cid))
    assert r["exam"] is None and r["steps"][0]["kind"] == "lesson"
    assert r["steps"][0]["topic"]["id"] == now.t["islm"]["public_id"]
    other = nb.db.conn.execute("SELECT id FROM courses WHERE id != ?", (now.cid,)).fetchone()[0]
    with pytest.raises(NothingToStudy):
        run(now.store.round(other))


def test_the_path_and_the_new_ones_keep_to_the_next_exams_topics(now):
    islm, pc = now.t["islm"], now.t["pc"]
    assert now.lessons.next_topic(now.cid)["id"] == islm["id"]
    now.quizzes.targets = {now.cid: (datetime.now().date() + timedelta(days=4), {pc["public_id"]})}
    assert now.lessons.next_topic(now.cid)["id"] == pc["id"]
    assert now.lessons.next_topic(now.cid, after=pc["id"])["id"] == islm["id"]  # then the rest
    for t in (islm, pc):  # both met: new ones come only from the exam's
        q = now.quizzes.bank(now.cid, [t["public_id"]])[0]
        now.quizzes._record(now.cid, q, q["key"], (datetime.now(timezone.utc) - timedelta(days=2)).isoformat())
    deck = now.quizzes.start_due(now.cid)
    assert {q["topic"] for q in deck["questions"]} == {pc["public_id"]}
    ahead = now.lessons.ahead(now.cid)
    assert [t["id"] for t in ahead] == [pc["id"], islm["id"]]
    assert all(now.lessons.for_topic(t["id"])["status"] == "building" for t in ahead)


def test_the_endpoint(now, nb):
    r = nb.api.get(f"/v1/study/now?course={now.cid}", headers=AUTH)
    assert r.status_code == 200 and r.json()["steps"][0]["kind"] == "lesson"
    assert nb.api.get("/v1/study/now", headers=AUTH).json()["course"] == now.cid  # the course with notes
    other = nb.db.conn.execute("SELECT id FROM courses WHERE id != ?", (now.cid,)).fetchone()[0]
    assert nb.api.get(f"/v1/study/now?course={other}", headers=AUTH).status_code == 409
    assert nb.api.get("/v1/study/now?course=999", headers=AUTH).status_code == 404
    assert nb.api.get(f"/v1/study/now?course={now.cid}&minutes=5", headers=AUTH).status_code == 400
    deck = nb.api.post("/v1/quizzes", json={"course": now.cid, "kind": "study", "due": True, "new": False},
                       headers=AUTH)
    assert deck.status_code == 409  # nothing due, and no new ones asked for


def test_in_the_last_week_yesterdays_lessons_come_back_once_instead_of_whats_due(now):
    islm, pc = now.t["islm"], now.t["pc"]
    now.plan.targets = [target(now.cid, [row(pc, learn=40), row(islm, practise=30)])]
    now.quizzes._record(now.cid, now.quizzes.bank(now.cid, [pc["public_id"]])[0], "Z", ago(2))  # due, but not now
    lid = now.lessons.want(islm)["public_id"]
    now.nb.db.conn.execute("UPDATE lessons SET finished_at = ? WHERE public_id = ?", (ago(1), lid))
    recap, lesson, recall = run(now.store.round())["steps"]
    assert recap["title"] == "Recap The IS-LM model" and [t["id"] for t in recap["topics"]] == [islm["public_id"]]
    assert 0 < recap["count"] <= 2 and recap["cards"] <= 2
    assert lesson["kind"] == "lesson" and lesson["topic"]["id"] == pc["public_id"] and recall["title"].startswith("Recall")
    now.quizzes._record(now.cid, now.quizzes.bank(now.cid, [islm["public_id"]])[0], "A", ago(0))  # recapped today
    assert run(now.store.round())["steps"][0]["kind"] == "lesson"


def test_the_day_before_the_exam_is_a_mock_then_the_weakest_and_nothing_new(now):
    islm, pc = now.t["islm"], now.t["pc"]
    rows = [row(pc, learn=40, known=0), row(islm, practise=30, known=2)]
    now.plan.targets = [target(now.cid, rows, days_left=1)]
    assert [s["kind"] for s in run(now.store.round())["steps"]] == ["mocks"]
    now.plan.targets = [target(now.cid, rows, {"count": 2, "taken": 2}, days_left=1)]
    [review] = run(now.store.round())["steps"]
    assert review["title"] == "Review Phillips curve"
