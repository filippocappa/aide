"""Study now: one round of study, about 25 minutes (a lesson is done whole, so longer with one), ready to start with one tap. The contract is docs/API.md,
"Study now".

The exam plan (examplan.py) already knows what each course's next exam still needs and which topic comes next; this
turns that into something to do right now, for the course whose exam is nearest (or the one asked for):

1. a warm-up of what spaced repetition has due (only what's due, a fifth of the round at most);
2. the main part, the plan's next step: the lesson of the next topic to learn (written ahead, so it's there), or
   practice on the topic with the most left, or a mock exam when only mocks are left, or the weakest topic's review;
3. after a lesson, a few questions and flashcards on its topic, so what was just read is recalled once.

In an exam's last week (`CRAM_DAYS`) spaced repetition's long gaps don't fit, so there's no warm-up of what's due:
the day's first round starts with a short recap of the topics whose lessons were finished on the last day before
today, then the next lesson and its recall, about three topics a day; on the last day before the exam a mock (while
mocks are left), then the weakest topics, and no new lesson.

When the course has a study plan (studyplans.py) the main part is the plan's first thing not done, whatever day
it was meant for: a skipped day just moves everything along, and the round says how many are late. A plan that
names its papers has the next one here by name.

No model call: it's put together from the plan, the schedule and the lessons on every ask, and nothing is stored.
"""

from __future__ import annotations

from datetime import datetime

ROUND = 25  # minutes
WARM_SHARE = 0.2  # of the round, at most, for what's due
ITEM_MIN = 0.4  # minutes a due item takes (mostly flashcards)
STEP_MIN = 3.0  # minutes a lesson's step takes: reading it and its check
UNWRITTEN_STEPS = 8  # a lesson not written yet, for the minutes
QUESTION_MIN, CARD_MIN = 1.5, 0.5
AFTER_MIN = 5  # minutes of practice after a lesson
CRAM_DAYS = 7  # an exam this close: a recap of yesterday's topics instead of what's due
RECAP_EACH = 2  # questions, and flashcards, per topic in the recap


class NothingToStudy(Exception):
    pass


class StudyNow:
    def __init__(self, examplan, quizzes, lessons, notebook, study, plans=None):
        self.examplan = examplan
        self.plans = plans
        self.quizzes = quizzes
        self.lessons = lessons
        self.notebook = notebook
        self.study = study

    async def round(self, course_id: int | None = None, minutes: int = ROUND) -> dict:
        """The round: {"course", "name", "exam", "minutes", "steps"}. NothingToStudy when no course has written
        topics to study (or the one asked for has none)."""
        plan = await self.examplan.plan() if self.examplan is not None else {"targets": []}
        targets = plan.get("targets") or []
        if course_id is None:
            target = next((t for t in targets if t["need_min"] > 0 and self._has_topics(t["course"])), None)
            if target is None:
                course_id = next((r[0] for r in self.notebook.conn.execute(
                    "SELECT course_id FROM topics WHERE TRIM(body) != '' GROUP BY course_id ORDER BY COUNT(*) DESC")),
                    None)
                if course_id is None:
                    raise NothingToStudy("No course has notes to study yet.")
            else:
                course_id = target["course"]
        else:
            target = next((t for t in targets if t["course"] == course_id), None)
            if not self._has_topics(course_id):
                raise NothingToStudy("This course has no notes to study yet.")
        course = self.study.course(course_id)
        left = float(minutes)
        steps: list[dict] = []

        cram = target is not None and target["days_left"] <= CRAM_DAYS
        if cram:
            if recap := self._recap(course_id):
                steps.append(recap)
                left -= recap["minutes"]
        elif due := self.quizzes.due_json(course_id)["due"]:
            n = min(due, max(5, round(minutes * WARM_SHARE / ITEM_MIN)))
            took = max(1, round(n * ITEM_MIN))
            steps.append({"kind": "review", "title": "Warm up", "count": n, "minutes": took,
                          "detail": _count(n, "due card or question", "due cards and questions")})
            left -= took

        plan = self.plans.active(course_id) if self.plans is not None else None
        state = self.plans.state(plan) if plan else None
        if state is not None:
            main = self._from_plan(course_id, target, state, left)
        else:
            main = self._main(course_id, target, left, last_day=cram and target["days_left"] <= 1)
        if main:
            steps.append(main)
            left -= main["minutes"]
            if main["kind"] == "lesson":
                topic = self.notebook.topic(main["topic"]["id"])
                if after := self._practice(course_id, [topic], max(AFTER_MIN, left), "Recall"):
                    steps.append(after)
        self.lessons.ahead(course_id)  # the lessons after this one, written while this one is done
        return {"course": course_id, "name": course["name"] if course else None,
                "exam": {"what": target["what"], "kind": target["kind"], "date": target["date"],
                         "days_left": target["days_left"], "need_min": target["need_min"],
                         "status": target["status"]} if target else None,
                "plan": {"id": state["id"], "done": state["done"], "of": state["of"], "late": state["late"]}
                if state else None,
                "minutes": sum(s["minutes"] for s in steps), "steps": steps}

    def _has_topics(self, course_id: int) -> bool:
        return any(t["body"].strip() for t in self.notebook.topics(course_id))

    def _recap(self, course_id: int) -> dict | None:
        """A few questions and flashcards on the topics whose lessons were finished on the last day before today
        that had any, in the exam's topics; nothing once any of them has been answered today."""
        tz, today = self.study.tz, self.quizzes.today()
        scope = self.quizzes.scope(course_id)
        days: dict = {}
        for r in self.notebook.conn.execute(
                "SELECT t.public_id, t.title, l.finished_at FROM lessons l JOIN topics t ON t.id = l.topic_id "
                "WHERE l.course_id = ? AND l.finished_at IS NOT NULL", (course_id,)):
            day = datetime.fromisoformat(r[2]).astimezone(tz).date()
            if day < today and (scope is None or r[0] in scope):
                days.setdefault(day, []).append({"public_id": r[0], "title": r[1]})
        if not days:
            return None
        topics = days[max(days)]
        ids = [t["public_id"] for t in topics]
        items = self.quizzes.bank(course_id, ids) + self.quizzes.cards(course_id, ids)
        if any(q["last"] and datetime.fromisoformat(q["last"]["answered_at"]).astimezone(tz).date() == today
               for q in items):
            return None
        step = self._practice(course_id, topics, len(topics) * RECAP_EACH * (QUESTION_MIN + CARD_MIN), "Recap",
                              most=len(topics) * RECAP_EACH)
        if step and len(topics) > 1:
            step["title"] = f"Recap {_count(len(topics), 'topic', 'topics')} from {_day(max(days), today)}"
        return step

    def _main(self, course_id: int, target: dict | None, room: float, last_day: bool = False) -> dict | None:
        """The round's main part: the plan's next step for the course. The day before the exam: mocks, then the
        weakest topics, and nothing new to learn."""
        rows = (target or {}).get("topics") or []
        learn = None if last_day else next((r for r in rows if r["learn_min"] >= 1), None)
        if learn is None and not rows:  # no exam ahead: the path's next topic
            nxt = self.lessons.next_topic(course_id)
            learn = {"id": nxt["public_id"], "title": nxt["title"]} if nxt else None
        if learn is not None and (topic := self.notebook.topic(learn["id"])) is not None:
            return self._lesson(topic)
        practise = None if last_day else max((r for r in rows if r["practise_min"] >= 1),
                                             key=lambda r: r["practise_min"], default=None)
        if practise is not None and (topic := self.notebook.topic(practise["id"])) is not None:
            return self._practice(course_id, [topic], room, "Practise")
        mocks = (target or {}).get("mocks") or {}
        if mocks.get("taken", 0) < mocks.get("count", 0):
            return {"kind": "mocks", "title": "Take a mock exam",
                    "detail": f"{mocks['taken']} of {mocks['count']} done, under exam conditions",
                    "minutes": int(mocks.get("minutes_each") or 60)}
        if topics := self._weakest(course_id, rows, 1):
            return self._practice(course_id, topics, room, "Review")
        return None

    def _weakest(self, course_id: int, rows: list[dict], most: int) -> list[dict]:
        """The topics to go over first: those that lost the most in the rounds and papers taken since each was last
        gone over (`QuizStore.slips`), then those with the smallest share of their questions and cards known."""
        slips = self.quizzes.slips(course_id)
        rows = sorted((r for r in rows if r["items"]), key=lambda r: (-slips.get(r["id"], 0.0), r["known"] / r["items"]))
        return [t for r in rows[:most] if (t := self.notebook.topic(r["id"]))]

    def _from_plan(self, course_id: int, target: dict | None, state: dict, room: float) -> dict | None:
        """The study plan's first thing not done."""
        item = next((i for i in state["items"] if i["key"] == state["next"]), None)
        if item is None:
            return None
        step = None
        if item["kind"] == "learn" and (topic := self.notebook.topic(item["topic"]["id"])) is not None:
            step = self._lesson(topic)
        elif item["kind"] == "mocks" and (paper := next((x for x in item.get("exams") or [] if not x["taken"]), None)):
            step = {"kind": "mocks", "title": paper["title"], "mock": {"id": paper["id"], "title": paper["title"]},
                    "detail": (f"{item['taken'] + 1} of {item['count']} · " if item["count"] > 1 else "")
                    + "no notes, the clock running, then through the mistakes",
                    "minutes": int(paper["length"] or item.get("minutes_each") or 60)}
        elif item["kind"] == "mocks":
            step = {"kind": "mocks", "title": f"Mock exam {item['taken'] + 1} of {item['count']}",
                    "detail": "Under exam conditions: no notes, the clock running",
                    "minutes": int(item.get("minutes_each") or 60)}
        elif item["kind"] == "review":
            topics = [t for x in item["topics"] if (t := self.notebook.topic(x["id"]))]
            if not topics:
                topics = self._weakest(course_id, (target or {}).get("topics") or [], 2)
            if topics:
                step = self._practice(course_id, topics, max(room, 10), "Review")
                if step and len(topics) > 1:
                    step["title"] = "Review " + " and ".join(t["title"] for t in topics)
        if step is not None:
            step["plan_item"] = item["key"]
            if item["late"]:
                step["detail"] += " · from " + datetime.fromisoformat(item["day"]).strftime("%A")
        return step

    def _lesson(self, topic: dict) -> dict:
        try:
            lesson = self.lessons.want(topic)
        except ValueError:
            lesson = self.lessons.for_topic(topic["id"])
        steps = len(((lesson or {}).get("content") or {}).get("steps") or []) or UNWRITTEN_STEPS
        at = lesson["at"] if lesson and lesson["status"] == "ready" and not lesson["finished_at"] else 0
        if lesson is None or lesson["status"] == "building":
            detail = "Being written now: ready in a minute or two"
        elif lesson["status"] == "failed":
            detail = "Couldn't be written: try again from the lesson"
        elif at:
            detail = f"From step {at + 1} of {steps}"
        else:
            detail = f"{steps} steps, a check after each"
        return {"kind": "lesson", "title": f"Learn {topic['title']}", "detail": detail,
                "topic": {"id": topic["public_id"], "title": topic["title"]},
                "lesson": self.lessons.brief(lesson, topic) if lesson else None,
                "minutes": max(3, round((steps - at) * STEP_MIN))}

    def _practice(self, course_id: int, topics: list[dict], room: float, verb: str,
                  most: int | None = None) -> dict | None:
        """A study session on the topics sized to `room` minutes: about two flashcards a question (at most `most`
        of each)."""
        ids = [t["public_id"] for t in topics]
        bank, cards = self.quizzes.bank(course_id, ids), self.quizzes.cards(course_id, ids)
        if not bank and not cards:
            return None
        count = min(len(bank), max(1, round(room * 0.5 / QUESTION_MIN))) if bank else 0
        flash = min(len(cards), max(2, round((room - count * QUESTION_MIN) / CARD_MIN))) if cards else 0
        if most is not None:
            count, flash = min(count, most), min(flash, most)
        parts = [p for p in (_count(count, "question", "questions"), _count(flash, "flashcard", "flashcards")) if p]
        return {"kind": "practice", "title": f"{verb} {topics[0]['title']}", "detail": " and ".join(parts),
                "topics": [{"id": t["public_id"], "title": t["title"]} for t in topics], "count": count, "cards": flash,
                "minutes": max(2, round(count * QUESTION_MIN + flash * CARD_MIN))}


def _day(day, today) -> str:
    return "yesterday" if (today - day).days == 1 else day.strftime("%A")


def _count(n: int, one: str, many: str) -> str:
    return "" if not n else f"1 {one}" if n == 1 else f"{n} {many}"

