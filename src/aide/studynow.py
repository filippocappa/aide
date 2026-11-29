"""Study now: one round of study, about 25 minutes, ready to start with one tap. The contract is docs/API.md,
"Study now".

The exam plan (examplan.py) already knows what each course's next exam still needs and which topic comes next; this
turns that into something to do right now, for the course whose exam is nearest (or the one asked for):

1. a warm-up of what spaced repetition has due (only what's due, a fifth of the round at most);
2. the main part, the plan's next step: the lesson of the next topic to learn (written ahead, so it's there), or
   practice on the topic with the most left, or a mock exam when only mocks are left, or the weakest topic's review;
3. after a lesson, a few questions and flashcards on its topic, so what was just read is recalled once.

No model call: it's put together from the plan, the schedule and the lessons on every ask, and nothing is stored.
"""

from __future__ import annotations

ROUND = 25  # minutes
WARM_SHARE = 0.2  # of the round, at most, for what's due
ITEM_MIN = 0.4  # minutes a due item takes (mostly flashcards)
STEP_MIN = 1.5  # minutes a lesson's step takes
UNWRITTEN_STEPS = 8  # a lesson not written yet, for the minutes
QUESTION_MIN, CARD_MIN = 1.5, 0.5
AFTER_MIN = 5  # minutes of practice after a lesson


class NothingToStudy(Exception):
    pass


class StudyNow:
    def __init__(self, examplan, quizzes, lessons, notebook, study):
        self.examplan = examplan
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

        if due := self.quizzes.due_json(course_id)["due"]:
            n = min(due, max(5, round(minutes * WARM_SHARE / ITEM_MIN)))
            took = max(1, round(n * ITEM_MIN))
            steps.append({"kind": "review", "title": "Warm up", "count": n, "minutes": took,
                          "detail": _count(n, "due card or question", "due cards and questions")})
            left -= took

        main = self._main(course_id, target, left)
        if main:
            steps.append(main)
            left -= main["minutes"]
            if main["kind"] == "lesson":
                topic = self.notebook.topic(main["topic"]["id"])
                if after := self._practice(course_id, topic, max(AFTER_MIN, left), "Recall it"):
                    steps.append(after)
        self.lessons.ahead(course_id)  # the lessons after this one, written while this one is done
        return {"course": course_id, "name": course["name"] if course else None,
                "exam": {"what": target["what"], "kind": target["kind"], "date": target["date"],
                         "days_left": target["days_left"], "need_min": target["need_min"],
                         "status": target["status"]} if target else None,
                "minutes": sum(s["minutes"] for s in steps), "steps": steps}

    def _has_topics(self, course_id: int) -> bool:
        return any(t["body"].strip() for t in self.notebook.topics(course_id))

    def _main(self, course_id: int, target: dict | None, room: float) -> dict | None:
        """The round's main part: the plan's next step for the course."""
        rows = (target or {}).get("topics") or []
        learn = next((r for r in rows if r["learn_min"] >= 1), None)
        if learn is None and not rows:  # no exam ahead: the path's next topic
            nxt = self.lessons.next_topic(course_id)
            learn = {"id": nxt["public_id"], "title": nxt["title"]} if nxt else None
        if learn is not None and (topic := self.notebook.topic(learn["id"])) is not None:
            return self._lesson(topic)
        practise = max((r for r in rows if r["practise_min"] >= 1), key=lambda r: r["practise_min"], default=None)
        if practise is not None and (topic := self.notebook.topic(practise["id"])) is not None:
            return self._practice(course_id, topic, room, "Practise")
        mocks = (target or {}).get("mocks") or {}
        if mocks.get("taken", 0) < mocks.get("count", 0):
            return {"kind": "mocks", "title": "Take a mock exam",
                    "detail": f"{mocks['taken']} of {mocks['count']} done, under exam conditions",
                    "minutes": int(mocks.get("minutes_each") or 60)}
        weakest = min((r for r in rows if r["items"]), key=lambda r: r["known"] / r["items"], default=None)
        if weakest is not None and (topic := self.notebook.topic(weakest["id"])) is not None:
            return self._practice(course_id, topic, room, "Review")
        return None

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

    def _practice(self, course_id: int, topic: dict, room: float, verb: str) -> dict | None:
        """A study session on the topic sized to `room` minutes: about two flashcards a question."""
        bank = self.quizzes.bank(course_id, [topic["public_id"]])
        cards = self.quizzes.cards(course_id, [topic["public_id"]])
        if not bank and not cards:
            return None
        count = min(len(bank), max(1, round(room * 0.5 / QUESTION_MIN))) if bank else 0
        flash = min(len(cards), max(2, round((room - count * QUESTION_MIN) / CARD_MIN))) if cards else 0
        parts = [p for p in (_count(count, "question", "questions"), _count(flash, "flashcard", "flashcards")) if p]
        return {"kind": "practice", "title": f"{verb} {topic['title']}", "detail": " and ".join(parts),
                "topics": [{"id": topic["public_id"], "title": topic["title"]}], "count": count, "cards": flash,
                "minutes": max(2, round(count * QUESTION_MIN + flash * CARD_MIN))}


def _count(n: int, one: str, many: str) -> str:
    return "" if not n else f"1 {one}" if n == 1 else f"{n} {many}"

