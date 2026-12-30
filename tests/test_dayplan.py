from datetime import datetime, time, timedelta, timezone

from aide.dayplan import DayPlanner, dayplan_tools
from aide.icloud import CalEvent
from aide.plans import PlanStore
from aide.reminders import ReminderStore
from aide.study import session_course
from aide.studyplans import StudyPlans
from test_examplan import ROME, TODAY, exam_in, overlaps

TOMORROW = TODAY + timedelta(days=1)


def evening(hour: int, minute: int = 0) -> datetime:
    return datetime.combine(TODAY, time(hour, minute), ROME).astimezone(timezone.utc)


class Agent_:
    def __init__(self, db):
        self.db, self.posts = db, []

    def home_chat(self):
        return self.db.home_conversation("aide")["public_id"]

    async def post(self, chat, note, text, attachments=None):
        self.posts.append((chat, note, text, attachments))


class Push:
    def __init__(self):
        self.sent = []

    async def send_message(self, chat, title, body):
        self.sent.append((chat, title, body))


async def setup(tmp_path, events=()):
    db, study, notebook, quizzes, plan, macro = await exam_in(tmp_path, 10)
    plans = PlanStore(db.conn, ROME, study.calendar)
    reminders = ReminderStore(db.conn)
    reminders.create("Call the bank", datetime.combine(TOMORROW, time(10), ROME))

    async def calendar(start, end):
        return [e for e in events if e["start"] < end.isoformat() and e["end"] > start.isoformat()]

    agent, push = Agent_(db), Push()
    planner = DayPlanner(plan, plans, agent, push, reminders, calendar, "Home")
    return db, study, plan, plans, planner, agent, push


def local(value: str) -> datetime:
    return datetime.fromisoformat(value)


async def test_it_asks_once_in_the_evening_then_falls_back(tmp_path):
    run = {"id": "r", "title": "Easy run", "calendar": "Run", "all_day": False, "notes": "",
           "start": datetime.combine(TOMORROW, time(13), ROME).isoformat(),
           "end": datetime.combine(TOMORROW, time(13, 30), ROME).isoformat()}
    db, study, plan, plans, planner, agent, push = await setup(tmp_path, [run])
    assert await planner.tick(evening(20, 55)) is None and not agent.posts
    assert await planner.tick(evening(21, 5)) == "asked"
    chat, note, text, cards = agent.posts[0]
    assert text.startswith("Anything else tomorrow besides ") and "Or just say that's all." in text  # asked first
    assert f"\n\nTomorrow, {TOMORROW:%a %d %b}:" in text and "13:00–13:30 Easy run" in text
    assert "Call the bank (10:00)" in text and "Study from the exam plan: Macroeconomics" in text
    assert "plan_tomorrow" in note and cards is None
    assert push.sent[0][1] == "Aide · Tomorrow" and push.sent[0][2] == text.split("?")[0] + "?"
    assert db.app_conversation(chat)["home"] and db.app_conversation(chat)["agent"] == "aide"  # Aide's home chat
    at = evening(21, 10)
    assert planner.routes_here(chat, at) and not planner.routes_here("c_other", at) and not planner.routes_here(None, at)
    assert await planner.tick(evening(21, 30)) is None and len(agent.posts) == 1  # once an evening
    assert await planner.tick(evening(22, 40)) == "fallback"  # no answer in 90 minutes
    _, _, said, cards = agent.posts[1]
    assert said.startswith("No answer") and cards[0]["type"] == "events"
    assert not planner.routes_here(chat, evening(22, 45))  # planned: the router is back in the home chat
    assert all(session_course(e["title"]) == "Macroeconomics" for e in cards[0]["events"])
    assert len(push.sent) == 2 and push.sent[1][1] == "Aide · Tomorrow"
    assert push.sent[1][2].startswith("Tomorrow's plan is ready: ") and "Tap Add" in push.sent[1][2]
    assert await planner.tick(evening(23)) is None and len(agent.posts) == 2 and len(push.sent) == 2


async def test_their_things_first_then_the_study_around_them(tmp_path):
    db, study, plan, plans, planner, agent, push = await setup(tmp_path)
    tool = dayplan_tools(planner, lambda: ("c_tomorrow", "secretary"))[0]
    assert tool.name == "plan_tomorrow"
    out = await tool.handler(items=[
        {"title": "Dentist", "start": "10:00", "end": "11:00"},
        {"title": "Groceries", "minutes": 45, "part": "afternoon"},
    ])
    events = out.attachment["events"]
    mine = {e["title"]: e for e in events if not session_course(e["title"])}
    study_items = [e for e in events if session_course(e["title"])]
    assert set(mine) == {"Dentist", "Groceries"} and all(e["calendar"] == "Home" for e in mine.values())
    assert local(mine["Dentist"]["start"]).hour == 10
    groceries = local(mine["Groceries"]["start"])
    assert 13 <= groceries.hour < 18 and local(mine["Groceries"]["end"]) - groceries == timedelta(minutes=45)
    assert study_items and all(e["calendar"] == study.study_calendar for e in study_items)
    for s in study_items:
        s0, e0 = local(s["start"]), local(s["end"])
        assert s0.date() == TOMORROW
        for m in mine.values():
            assert not overlaps(s0, e0, local(m["start"]), local(m["end"]))
    assert "Not in the calendar until the user taps Add" in out
    # Answered: no fallback card later that evening.
    planner._mark("day_asked", TOMORROW)  # asked earlier that evening
    assert await planner.tick(evening(23)) is None
    assert not any(said.startswith("No answer") for _, _, said, _ in agent.posts)


async def test_what_doesnt_fit_is_said(tmp_path):
    db, study, plan, plans, planner, agent, push = await setup(tmp_path)
    tool = dayplan_tools(planner, lambda: ("c_tomorrow", "secretary"))[0]
    out = await tool.handler(items=[{"title": "Long trip", "minutes": 600, "part": "morning"}])
    assert "Say so (and ask when for anything not placed): Long trip" in out


async def test_no_question_without_study_tomorrow(tmp_path):
    db, study, plan, plans, planner, agent, push = await setup(tmp_path)
    plan.update_caps(day_plan=False)
    assert await planner.tick(evening(21, 5)) is None and not agent.posts
    assert plan.caps()["day_plan"] is False and plan.update_caps(day_plan_at="21:30")["day_plan_at"] == "21:30"


async def test_no_question_before_the_day_they_start(tmp_path):
    db, study, plan, plans, planner, agent, push = await setup(tmp_path)
    plan.update_caps(study_from=(TOMORROW + timedelta(days=1)).isoformat())
    assert await planner.tick(evening(21, 5)) is None and await planner.tick(evening(22, 40)) is None
    assert not agent.posts and not push.sent
    plan.update_caps(study_from=TOMORROW.isoformat())  # the evening before the first day it asks
    planner._mark("day_asked", TODAY)
    assert await planner.tick(evening(21, 5)) == "asked"


async def test_the_old_tomorrow_chat_gives_way_to_the_home_chat(tmp_path):
    db, study, plan, plans, planner, agent, push = await setup(tmp_path)
    old = db.new_app_conversation("aide")["public_id"]
    plan._save(plan.settings() | {"day_chat": old, "day_asked": TOMORROW.isoformat()})
    chat = planner.chat()
    assert chat != old and db.app_conversation(chat)["home"] and planner.chat() == chat
    assert planner.routes_here(chat, evening(21, 10)) and not planner.routes_here(old, evening(21, 10))
    assert not planner.routes_here(chat, evening(21, 10) + timedelta(days=1))  # a question from another evening


async def test_a_newer_plan_for_the_day_drops_the_older_card(tmp_path):
    db, study, plan, plans, planner, agent, push = await setup(tmp_path)
    tool = dayplan_tools(planner, lambda: ("c_tomorrow", "secretary"))[0]
    first = (await tool.handler()).attachment["events"][0]["plan"]
    out = await tool.handler(items=[{"title": "Dentist", "start": "10:00", "end": "11:00"}])
    second = out.attachment["events"][0]["plan"]
    assert first != second
    assert {i["status"] for i in plans.get(first)["items"]} == {"dropped"}
    assert {i["status"] for i in plans.get(second)["items"]} == {"proposed"}


async def test_a_thing_on_top_of_study_already_added_is_said(tmp_path):
    db, study, plan, plans, planner, agent, push = await setup(tmp_path)
    tool = dayplan_tools(planner, lambda: ("c_tomorrow", "secretary"))[0]
    first = (await tool.handler()).attachment["events"]
    block = next(e for e in first if session_course(e["title"]))
    s0, e0 = local(block["start"]), local(block["end"])
    study.calendar._events.append(CalEvent("r1", "Work", block["title"], s0, e0))  # the fallback card, added
    plan.invalidate()
    out = await tool.handler(items=[{"title": "Gym", "start": f"{s0:%H:%M}", "minutes": 30}])
    assert f"Gym clashes with study already in the calendar (Macroeconomics, {s0:%H:%M}–{e0:%H:%M})" in out
    assert not any(session_course(e["title"]) for e in out.attachment["events"])  # the study is there


async def test_what_runs_past_midnight_is_only_its_end_tomorrow(tmp_path):
    """2026-12-27: "22:20–01:20 Avengers" under tomorrow, for tonight's film."""
    film = {"id": "f", "title": "Avengers", "calendar": "Home", "all_day": False, "notes": "",
            "start": datetime.combine(TODAY, time(22, 20), ROME).isoformat(),
            "end": datetime.combine(TOMORROW, time(1, 20), ROME).isoformat()}
    _, _, _, _, planner, _, _ = await setup(tmp_path, [film])
    text, _ = await planner.summary(TOMORROW, evening(21))
    assert "- until 01:20 Avengers" in text and "22:20" not in text


async def test_the_evening_names_the_rounds_of_the_courses_own_plan(tmp_path):
    db, study, plan, plans, planner, agent, push = await setup(tmp_path)
    macro = (await study.courses())[0]
    store = plan.studyplans = StudyPlans(db.conn, ROME, plan.notebook, plan.quizzes, None, study, plan)
    for n, topic in ((1, "demand"), (2, "supply"), (3, "money")):
        plan.notebook.add_mock(macro["id"], 20, {"right": 1, "wrong": 0, "blank": 0}, [], "", title=f"Round {n}: {topic}")
    await store.make(macro["id"], days=[{"day": TOMORROW.isoformat(), "exams": ["Round 1", "Round 2", "Round 3"],
                                         "review": True, "review_minutes": 30}])
    assert await planner.tick(evening(21, 5)) == "asked"
    assert "(Rounds 1–3 and review the weakest topics, before the" in agent.posts[0][2]
    assert push.sent[0][2] == "Anything else tomorrow besides 2 h of study?"
    out = await dayplan_tools(planner, lambda: ("c_tomorrow", "aide"))[0].handler(items=[])
    session, = [e for e in out.attachment["events"] if session_course(e["title"])]
    assert "Rounds 1–3 and review the weakest topics" in session["notes"]
