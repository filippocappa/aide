import asyncio
import json
from datetime import datetime, timedelta, timezone

import pytest

from aide.studyplans import StudyPlans, studyplan_tools
from test_api import AUTH
from test_notebook import nb  # noqa: F401 (the fixture)
from test_studynow import now, row, target  # noqa: F401 (the fixture)


def run(coro):
    return asyncio.run(coro)


@pytest.fixture
def sp(now):
    store = StudyPlans(now.nb.db.conn, now.nb.study.tz, now.nb.notebook, now.quizzes, now.lessons, now.nb.study,
                       now.plan)
    now.store.plans = store
    today = store.today()
    rows = [dict(row(now.t["islm"], learn=30), words=100), dict(row(now.t["pc"], learn=30), words=100)]
    now.plan.targets = [dict(target(now.cid, rows), date=(today + timedelta(days=4)).isoformat())]
    return type("SP", (), {"store": store, "now": now, "today": today, "cid": now.cid, "t": now.t})


def day(sp, n: int) -> str:
    return (sp.today + timedelta(days=n)).isoformat()


def finish_lesson(sp, topic):
    lid = sp.now.lessons.want(topic)["public_id"]
    sp.now.nb.db.conn.execute("UPDATE lessons SET finished_at = ? WHERE public_id = ?",
                              (datetime.now(timezone.utc).isoformat(), lid))


def take_mock(sp, kind="exam"):
    end = datetime.now(timezone.utc)
    at = end.isoformat()
    sp.now.nb.db.conn.execute("INSERT INTO quizzes (public_id, course_id, questions, started_at, finished_at, kind) "
                              "VALUES (?, ?, '[]', ?, ?, ?)", (f"x_{at[-12:]}{kind}", sp.cid,
                                                               (end - timedelta(minutes=30)).isoformat(), at, kind))


def test_made_from_zero_the_topics_spread_over_the_days_then_mocks_and_a_review_the_day_before(sp):
    plan = run(sp.store.make(sp.cid, mocks=6))
    s = sp.store.state(plan)
    assert [(i["kind"], i["day"]) for i in s["items"]] == [
        ("learn", day(sp, 0)), ("learn", day(sp, 2)), ("mocks", day(sp, 3)), ("review", day(sp, 3)),
        ("review", day(sp, 4))]
    assert [i["topic"]["id"] for i in s["items"][:2]] == [sp.t["islm"]["public_id"], sp.t["pc"]["public_id"]]
    assert s["items"][2]["count"] == 6 and s["items"][2]["minutes"] == 6 * 60
    assert (s["done"], s["of"], s["late"], s["next"]) == (0, 5, 0, "i1")
    assert s["what"] == "2nd mid-term" and s["days_left"] == 4 and len(s["days"]) == 4
    again = run(sp.store.make(sp.cid))  # a new one replaces it
    assert sp.store.active(sp.cid)["public_id"] == again["public_id"] and sp.store.get(plan["public_id"])["status"] == "archived"


def test_whats_done_is_ticked_from_what_was_done_and_study_now_follows_the_plan(sp):
    run(sp.store.make(sp.cid, mocks=2))
    finish_lesson(sp, sp.t["islm"])
    s = sp.store.state(sp.store.active(sp.cid))
    assert s["items"][0]["done"] and s["next"] == "i2"
    r = run(sp.now.store.round(sp.cid))
    lesson = next(x for x in r["steps"] if x["kind"] == "lesson")
    assert lesson["topic"]["id"] == sp.t["pc"]["public_id"] and lesson["plan_item"] == "i2"
    assert r["plan"]["done"] == 1 and r["plan"]["of"] == 5
    finish_lesson(sp, sp.t["pc"])
    take_mock(sp)
    r = run(sp.now.store.round(sp.cid))
    mock = next(x for x in r["steps"] if x["kind"] == "mocks")
    assert mock["title"] == "Mock exam 2 of 2" and mock["plan_item"] == "i3"
    take_mock(sp, "mock")
    s = sp.store.state(sp.store.active(sp.cid))
    assert s["items"][2]["taken"] == 2 and s["items"][2]["done"] and s["next"] == "i4"


def test_a_missed_day_is_late_study_now_still_takes_it_and_catching_up_spreads_whats_left(sp):
    sp.now.plan.targets[0]["date"] = day(sp, 2)
    run(sp.store.make(sp.cid, start=sp.today - timedelta(days=2)))
    s = sp.store.state(sp.store.active(sp.cid))
    assert s["items"][0]["day"] == day(sp, -2) and s["items"][0]["late"] and s["late"] == 1
    step = next(x for x in run(sp.now.store.round(sp.cid))["steps"] if x["kind"] == "lesson")
    assert step["topic"]["id"] == sp.t["islm"]["public_id"] and "from " in step["detail"]
    s = sp.store.state(sp.store.catch_up(sp.store.active(sp.cid)))
    learn = [i for i in s["items"] if i["kind"] == "learn"]
    assert all(i["day"] >= day(sp, 0) for i in learn) and s["late"] == 0
    assert [i["topic"]["id"] for i in learn] == [sp.t["islm"]["public_id"], sp.t["pc"]["public_id"]]


def test_laid_out_by_professor_changed_and_ticked_by_hand(sp):
    [make, change] = studyplan_tools(sp.store, sp.now.nb.study)
    text = run(make.handler(course=sp.now.nb.macro["name"], days=[
        {"day": day(sp, 0), "learn": ["Phillips"]},
        {"day": day(sp, 1), "learn": ["IS-LM"], "mocks": 2, "review": []}]))
    assert "Learn Phillips curve" in text and "2 mock exams" in text and "Review the weakest topics" in text
    plan = sp.store.active(sp.cid)
    assert [i["kind"] for i in plan["items"]] == ["learn", "learn", "mocks", "review"]
    run(change.handler(course=sp.now.nb.macro["name"], move=[{"topic": "IS-LM", "day": day(sp, 0)}],
                       mocks=[{"day": day(sp, 2), "count": 5}, {"day": day(sp, 1), "count": 0}], done=["i1"]))
    s = sp.store.state(sp.store.active(sp.cid))
    assert [(i["kind"], i["day"]) for i in s["items"]] == [
        ("learn", day(sp, 0)), ("learn", day(sp, 0)), ("review", day(sp, 1)), ("mocks", day(sp, 2))]
    assert s["items"][0]["done"] and s["items"][0]["by_hand"] and s["next"] == "i2"
    plan = sp.store.mark(sp.store.active(sp.cid), "i1", None)  # back to what was done
    assert not sp.store.state(plan)["items"][0]["done"]
    with pytest.raises(ValueError):
        run(make.handler(course=sp.now.nb.macro["name"], days=[{"day": day(sp, 9), "learn": ["IS-LM"]}]))  # after it
    with pytest.raises(ValueError):
        sp.store.change(sp.store.active(sp.cid), move=[{"topic": "Nothing like this", "day": day(sp, 0)}])


def test_a_review_counts_answers_from_its_day_but_not_a_mocks(sp):
    run(sp.store.make(sp.cid, days=[{"day": day(sp, 0), "review": True}]))
    q = sp.now.quizzes.bank(sp.cid)[0]
    sp.now.quizzes._record(sp.cid, q, "A", datetime.now(timezone.utc).isoformat())
    assert sp.store.state(sp.store.active(sp.cid))["items"][0]["answered"] == 1
    take_mock(sp)  # the answer was given during it
    assert sp.store.state(sp.store.active(sp.cid))["items"][0]["answered"] == 0


def test_the_endpoints(sp):
    api = sp.now.nb.api
    assert api.get("/v1/study/plans", headers=AUTH).json() == {"plans": []}
    assert api.post("/v1/study/plans", json={"course": sp.cid}, headers=AUTH).status_code == 409  # no exam plan here
    assert api.post("/v1/study/plans", json={"course": "x"}, headers=AUTH).status_code == 400
    assert api.post("/v1/study/plans", json={"course": sp.cid, "days": "x"}, headers=AUTH).status_code == 400
    plan = run(sp.store.make(sp.cid))
    [got] = api.get(f"/v1/study/plans?course={sp.cid}", headers=AUTH).json()["plans"]
    assert got["id"] == plan["public_id"] and got["next"] == "i1" and got["days"][0]["items"][0]["kind"] == "learn"
    r = api.put(f"/v1/study/plans/{got['id']}/items/i1", json={"done": True}, headers=AUTH)
    assert r.status_code == 200 and r.json()["next"] == "i2"
    assert api.put(f"/v1/study/plans/{got['id']}/items/i9", json={"done": True}, headers=AUTH).status_code == 404
    assert api.put(f"/v1/study/plans/{got['id']}/items/i1", json={"done": "y"}, headers=AUTH).status_code == 400
    assert api.post(f"/v1/study/plans/{got['id']}/catch-up", headers=AUTH).status_code == 200
    assert api.delete(f"/v1/study/plans/{got['id']}", headers=AUTH).json() == {"ok": True}
    assert api.get("/v1/study/plans", headers=AUTH).json() == {"plans": []}
    assert api.delete(f"/v1/study/plans/{got['id']}", headers=AUTH).status_code == 404
    assert json.loads(sp.now.nb.db.conn.execute("SELECT items FROM study_plans").fetchone()[0])[0]["done"] is True
