from datetime import datetime, timedelta, timezone

import pytest

from aide.db import Database
from aide.reviews import ReviewStore, ReviewWatcher
from aide.study import StudyStore
from aide.tools.quiz import quiz_tools
from aide.quiz import QuizStore
from test_api import AUTH
from test_calendar import FakeCalendar
from test_notebook import nb  # noqa: F401 (the fixture)
from test_quiz import notebook_with_questions
from test_study import EVENTS, ROME, weekly


def tomorrow(hour: int) -> datetime:
    return (datetime.now(ROME) + timedelta(days=1)).replace(hour=hour, minute=0, second=0, microsecond=0)


@pytest.fixture
def reviews(nb):
    notebook_with_questions(nb)
    cal = FakeCalendar()
    store = ReviewStore(nb.db.conn, ROME, cal, nb.study)
    tools = {t.name: t for t in quiz_tools(QuizStore(nb.notebook), store, nb.study, nb.notebook, ROME)}
    return store, cal, tools


async def test_a_review_session_goes_in_the_timetable_calendar(nb, reviews):
    store, cal, tools = reviews
    start = tomorrow(15)
    out = await tools["add_review_session"].handler(course="macroeconomics", start=f"{start:%Y-%m-%dT%H:%M}",
                                                    minutes=90, topics=["The IS-LM model", "phillips curve"])
    (ev,) = cal.store.values()
    assert (ev.calendar, ev.title, ev.start, ev.end) == ("Work", "Review: Macroeconomics", start, start + timedelta(minutes=90))
    assert ev.notes == "Review with Aide.\nTopics: The IS-LM model; Phillips curve"
    (s,) = store.upcoming()
    assert out == f"Added to the Work calendar: [{s['public_id']}] {start:%a %d %b} 15:00, 90 min · macroeconomics · " \
                  "The IS-LM model; Phillips curve"

    listed = nb.api.get(f"/v1/reviews?course={nb.macro['id']}", headers=AUTH).json()
    assert listed == {"sessions": [{"id": s["public_id"], "course": nb.macro["id"], "start": start.isoformat(),
                                    "minutes": 90, "topics": ["The IS-LM model", "Phillips curve"],
                                    "kind": "review"}]}
    assert nb.api.get("/v1/reviews?course=999", headers=AUTH).status_code == 404

    progress = await tools["study_progress"].handler(course="macroeconomics")
    assert "Next exam: " in progress and "The IS-LM model: 3 questions and cards; 3 never asked" in progress
    assert progress.endswith(f"Review sessions coming: \n{store.line(s)}")

    assert tools["cancel_review_session"].confirm  # queued for the user's OK
    assert await tools["cancel_review_session"].describe(session=s["public_id"]) == \
        f"Take the review session off the calendar: {store.line(s)}"
    await tools["cancel_review_session"].handler(session=s["public_id"])
    assert cal.store == {} and store.upcoming() == []


async def test_a_session_that_starts_is_announced_in_the_course_chat(nb, reviews):
    store, cal, _ = reviews
    start = tomorrow(10)
    s = await store.add(nb.macro["id"], start, 60, ["The IS-LM model"])
    watcher = ReviewWatcher(store, nb.agent, nb.push)
    await watcher.tick(start.astimezone(timezone.utc) - timedelta(minutes=5))
    assert nb.push.messages == []

    # Moved later in the calendar: followed, and not announced at the old time.
    (ev,) = cal.store.values()
    cal.update(ev.uid, start=start + timedelta(hours=2), end=start + timedelta(hours=2, minutes=45))
    await watcher.tick(start.astimezone(timezone.utc))
    assert nb.push.messages == [] and store.get(s["public_id"])["minutes"] == 45

    await watcher.tick((start + timedelta(hours=2, minutes=1)).astimezone(timezone.utc))
    chat = nb.study.chat(nb.macro["id"])
    assert nb.push.messages == [(chat, "Aide · Macroeconomics",
                                 "Time for your Macroeconomics review (45 min): The IS-LM model. Shall I quiz you?")]
    history = nb.api.get(f"/v1/history?conversation_id={chat}", headers=AUTH).json()["messages"]
    assert [m["role"] for m in history] == ["assistant"]  # the note Professor reads isn't shown
    assert history[-1]["text"] == "Time for your Macroeconomics review. Shall I quiz you on these?"
    assert history[-1]["attachments"] == [{"type": "review", "review": {
        "id": s["public_id"], "course": nb.macro["id"], "start": (start + timedelta(hours=2)).isoformat(),
        "minutes": 45, "topics": ["The IS-LM model"], "kind": "review", "name": "Macroeconomics"}}]
    await watcher.tick((start + timedelta(hours=2, minutes=2)).astimezone(timezone.utc))
    assert len(nb.push.messages) == 1  # once


async def test_a_session_moved_earlier_is_announced_at_its_new_time(nb, reviews):
    """2026-11-27: Friday's Business law moved from 14:15 to 10:45 would have been seen only at 14:15, too late."""
    store, cal, _ = reviews
    s = await store.add(nb.macro["id"], tomorrow(14), 120, [])
    (ev,) = cal.store.values()
    cal.update(ev.uid, start=tomorrow(10), end=tomorrow(12))
    watcher = ReviewWatcher(store, nb.agent, nb.push)
    await watcher.tick((tomorrow(10) - timedelta(hours=3)).astimezone(timezone.utc))  # followed ahead of time
    assert nb.push.messages == [] and store.get(s["public_id"])["start"] == tomorrow(10).astimezone(timezone.utc)
    await watcher.tick(tomorrow(10).astimezone(timezone.utc))
    assert [m[2] for m in nb.push.messages] == ["Time for your Macroeconomics review (120 min). Shall I quiz you?"]


async def test_a_session_deleted_in_the_calendar_or_long_missed_is_dropped(nb, reviews):
    store, cal, _ = reviews
    gone = await store.add(nb.macro["id"], tomorrow(9), 60, [])
    missed = await store.add(nb.macro["id"], tomorrow(12), 60, [])
    cal.delete(gone["event_uid"])
    watcher = ReviewWatcher(store, nb.agent, nb.push)
    await watcher.tick((tomorrow(12) + timedelta(minutes=40)).astimezone(timezone.utc))  # the server was off
    assert nb.push.messages == []
    assert store.get(gone["public_id"])["cancelled_at"] and store.get(missed["public_id"])["announced_at"]


async def test_sessions_must_make_sense(nb, reviews):
    store, _, _ = reviews
    with pytest.raises(ValueError, match="15 to 240"):
        await store.add(nb.macro["id"], tomorrow(9), 5, [])
    with pytest.raises(ValueError, match="passed"):
        await store.add(nb.macro["id"], datetime.now(ROME) - timedelta(hours=1), 60, [])


async def test_review_sessions_are_never_a_course(tmp_path):
    db = Database(":memory:")
    sessions = [e.__class__(e.uid + p, e.calendar, f"{p}: Macroeconomics", e.start, e.end)
                for p in ("Review", "Study", "Practice") for e in weekly("x", EVENTS[0].start + timedelta(hours=4))]
    study = StudyStore(db, ROME, FakeCalendar([*EVENTS, *sessions]), files_dir=tmp_path / "files")
    assert not {"Review: Macroeconomics", "Study: Macroeconomics", "Practice: Macroeconomics"} & {
        c["name"] for c in await study.courses()}
    db.close()


async def test_a_study_session_offers_the_lesson_not_a_quiz(nb, reviews):
    """Topics the user hasn't learnt yet: "Study: <course>", and the lesson when it starts (2026-11-26)."""
    store, cal, _ = reviews
    start = tomorrow(10)
    s = await store.add(nb.macro["id"], start, 60, ["The IS-LM model"], "study")
    (ev,) = cal.store.values()
    assert (ev.title, ev.notes) == ("Study: Macroeconomics", "Study with Aide.\nTopics: The IS-LM model")
    assert store.as_json(s)["kind"] == "study"
    await ReviewWatcher(store, nb.agent, nb.push).tick(start.astimezone(timezone.utc) + timedelta(minutes=1))
    chat = nb.study.chat(nb.macro["id"])
    assert nb.push.messages == [(chat, "Aide · Macroeconomics",
                                 "Time to study Macroeconomics (60 min): The IS-LM model. Shall I open the lesson?")]
    history = nb.api.get(f"/v1/history?conversation_id={chat}", headers=AUTH).json()["messages"]
    assert history[-1]["text"] == "Time to study Macroeconomics. Shall I open the lesson on The IS-LM model?"
    with pytest.raises(ValueError):
        await store.add(nb.macro["id"], start, 60, [], "cram")


async def test_a_session_from_the_study_plan_says_what_its_for_and_opens_study_now(nb, reviews):
    store, cal, _ = reviews
    start = tomorrow(10)
    s = await store.add(nb.macro["id"], start, 120, [], "practice", "Rounds 1–4")
    (ev,) = cal.store.values()
    assert (ev.title, ev.notes) == ("Practice: Macroeconomics", "Practice with Aide.\nRounds 1–4.")
    assert store.line(s).endswith("macroeconomics (practice) · Rounds 1–4") and store.as_json(s)["doing"] == "Rounds 1–4"
    await ReviewWatcher(store, nb.agent, nb.push).tick(start.astimezone(timezone.utc))
    chat = nb.study.chat(nb.macro["id"])
    assert nb.push.messages == [(chat, "Aide · Macroeconomics",
                                 "Time for your Macroeconomics practice (120 min): Rounds 1–4.")]
    said = nb.api.get(f"/v1/history?conversation_id={chat}", headers=AUTH).json()["messages"][-1]
    assert said["text"] == "Time for your Macroeconomics practice: Rounds 1–4. Study now takes the next one."
    assert said["attachments"][0]["open"][0]["url"] == f"aide://study/{nb.macro['id']}/now"
