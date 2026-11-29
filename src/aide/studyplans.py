"""Study plans: a course's own plan for its next exam, day by day, that Study now follows. The contract is
docs/API.md, "Study plans".

The exam plan (examplan.py) counts hours; a study plan is the list of what to do, in order, each thing with the day
it's meant for: learn these topics on Sunday, those on Monday, eight mocks on Wednesday, a review on the morning of
the exam. It's made from the exam plan's topics (in the order they build on each other, spread over the days by how
long they are), or laid out by Professor from what the user says, and changed the same way.

Nothing is ticked by hand unless the user wants to: what's done is worked out from what was done. A topic is learnt
when its lesson is finished; the mocks are the practice and mock exams finished since the plan was made, counted
into the mock items in order; a review is done once its questions and flashcards were answered on or after its day.
A day missed isn't lost: Study now always takes the first thing not done, whatever its day; the plan says how many
are late, and catching up spreads what's left of the learning over the days left before the mocks.
"""

from __future__ import annotations

import json
import secrets
from datetime import date, datetime, timedelta, timezone

from .db import utcnow
from .tools import Tool

SCHEMA = """
CREATE TABLE IF NOT EXISTS study_plans (
    id          INTEGER PRIMARY KEY,
    public_id   TEXT NOT NULL UNIQUE,  -- sp_…
    course_id   INTEGER NOT NULL,
    what        TEXT NOT NULL,         -- "2nd mid-term"
    exam_date   TEXT NOT NULL,         -- YYYY-MM-DD, local
    items       TEXT NOT NULL,         -- JSON, in order: [{"key", "kind", "day", "topic" | "count" | "topics"…}]
    status      TEXT NOT NULL DEFAULT 'active',  -- active, archived
    created_at  TEXT NOT NULL,
    updated_at  TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS study_plans_course ON study_plans(course_id, status);
"""

KINDS = ("learn", "mocks", "review")
STEP_MIN, UNWRITTEN_STEPS, RECALL_MIN = 3.0, 8, 5  # as Study now counts a lesson
REVIEW_COUNT = 15  # questions and flashcards that make a review done
REVIEW_MIN = 30
MOCK_DAY_COUNT = 4  # mocks on the mock day when nothing says how many
MOCK_MIN = 60


class StudyPlans:
    def __init__(self, conn, tz, notebook, quizzes, lessons, study, examplan=None):
        self.conn = conn
        self.tz = tz
        self.notebook = notebook
        self.quizzes = quizzes
        self.lessons = lessons
        self.study = study
        self.examplan = examplan
        conn.executescript(SCHEMA)

    def today(self) -> date:
        return utcnow().astimezone(self.tz).date()

    # -- the store -------------------------------------------------------------------------

    def active(self, course_id: int) -> dict | None:
        row = self.conn.execute("SELECT * FROM study_plans WHERE course_id = ? AND status = 'active' "
                                "ORDER BY id DESC LIMIT 1", (course_id,)).fetchone()
        plan = self._row(row)
        if plan and plan["exam_date"] < self.today():  # its exam is over
            self.archive(plan["public_id"])
            return None
        return plan

    def get(self, public_id: str) -> dict | None:
        return self._row(self.conn.execute("SELECT * FROM study_plans WHERE public_id = ?", (public_id,)).fetchone())

    def all_active(self) -> list[dict]:
        ids = [r[0] for r in self.conn.execute(
            "SELECT DISTINCT course_id FROM study_plans WHERE status = 'active'")]
        plans = [p for cid in ids if (p := self.active(cid))]
        return sorted(plans, key=lambda p: p["exam_date"])

    def archive(self, public_id: str) -> None:
        self.conn.execute("UPDATE study_plans SET status = 'archived', updated_at = ? WHERE public_id = ?",
                          (utcnow().isoformat(), public_id))
        self.conn.commit()

    def _row(self, row) -> dict | None:
        if row is None:
            return None
        cols = [d[0] for d in self.conn.execute("SELECT * FROM study_plans LIMIT 0").description]
        p = dict(zip(cols, row))
        p["items"] = json.loads(p["items"])
        p["exam_date"] = date.fromisoformat(p["exam_date"])
        return p

    def _save_items(self, plan: dict, items: list[dict]) -> dict:
        _check(items)
        self.conn.execute("UPDATE study_plans SET items = ?, updated_at = ? WHERE id = ?",
                          (json.dumps(items), utcnow().isoformat(), plan["id"]))
        self.conn.commit()
        return self.get(plan["public_id"])

    # -- making one ------------------------------------------------------------------------

    async def target(self, course_id: int) -> dict | None:
        if self.examplan is None:
            return None
        plan = await self.examplan.plan()
        return next((t for t in plan.get("targets") or [] if t["course"] == course_id), None)

    async def make(self, course_id: int, days: list[dict] | None = None, mocks: int | None = None,
                   start: date | None = None, exam_morning: bool = True) -> dict:
        """A new plan for the course's next exam (the one before is archived). `days` lays it out: [{"day",
        "learn": [topic ids or titles], "mocks": n, "review": [topic ids or titles] | true}]; without it the exam's
        topics are spread over the days from `start` (today) to the day before the exam, the last of them for
        `mocks` mocks and a review of the weakest topics, and a short review the morning of the exam."""
        target = await self.target(course_id)
        if target is None:
            raise ValueError("this course has no exam or mid-term ahead in the exam plan")
        exam_day = date.fromisoformat(target["date"])
        today = start or self.today()
        rows = target.get("topics") or []
        if not rows:
            raise ValueError("this course has no notes to plan from yet")
        mock_min = int((target.get("mocks") or {}).get("minutes_each") or MOCK_MIN)
        if days is not None:
            items = self._laid_out(course_id, days, exam_day)
        else:
            items = self._spread(course_id, rows, today, exam_day, mocks, exam_morning)
        for i, item in enumerate(items, 1):
            item["key"] = f"i{i}"
            if item["kind"] == "mocks":
                item.setdefault("minutes_each", mock_min)
        _check(items)
        for old in self.conn.execute("SELECT public_id FROM study_plans WHERE course_id = ? AND status = 'active'",
                                     (course_id,)).fetchall():
            self.archive(old[0])
        now = utcnow().isoformat()
        public_id = "sp_" + secrets.token_hex(6)
        self.conn.execute("INSERT INTO study_plans (public_id, course_id, what, exam_date, items, created_at, "
                          "updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
                          (public_id, course_id, target["what"], exam_day.isoformat(), json.dumps(items), now, now))
        self.conn.commit()
        return self.get(public_id)

    def _ordered(self, course_id: int, rows: list[dict]) -> list[dict]:
        """The exam's topics in the order they build on each other."""
        ids = {r["id"] for r in rows}
        order = [t["public_id"] for t in self.notebook.in_order(course_id) if t["public_id"] in ids]
        by_id = {r["id"]: r for r in rows}
        return [by_id[i] for i in order] + [r for r in rows if r["id"] not in set(order)]

    def _spread(self, course_id, rows, today, exam_day, mocks, exam_morning) -> list[dict]:
        days = [today + timedelta(days=i) for i in range((exam_day - today).days)]
        if not days:
            raise ValueError("the exam is today: nothing left to plan")
        learn_days = days[:-1] if len(days) >= 2 else days
        mock_day = days[-1]
        topics = self._ordered(course_id, rows)
        weights = [max(1, r.get("words") or 1) for r in topics]
        total, so_far, items = sum(weights), 0.0, []
        for r, w in zip(topics, weights):
            mid = (so_far + w / 2) / total  # where the topic's middle falls, spread evenly over the days
            so_far += w
            items.append({"kind": "learn", "day": learn_days[min(len(learn_days) - 1, int(mid * len(learn_days)))]
                          .isoformat(), "topic": r["id"]})
        if len(days) >= 2 or not items:
            items.append({"kind": "mocks", "day": mock_day.isoformat(), "count": mocks or MOCK_DAY_COUNT})
            items.append({"kind": "review", "day": mock_day.isoformat(), "topics": [], "count": REVIEW_COUNT})
        if exam_morning:
            items.append({"kind": "review", "day": exam_day.isoformat(), "topics": [], "count": REVIEW_COUNT,
                          "minutes": 45})
        return items

    def _laid_out(self, course_id: int, days: list[dict], exam_day: date) -> list[dict]:
        items = []
        for d in sorted(days, key=lambda d: d.get("day") or ""):
            day = _day(d.get("day"), exam_day)
            for t in d.get("learn") or []:
                items.append({"kind": "learn", "day": day, "topic": self._topic_id(course_id, t)})
            if d.get("mocks"):
                items.append({"kind": "mocks", "day": day, "count": int(d["mocks"])})
            review = d.get("review")
            if review is True or isinstance(review, list):  # true or []: the weakest topics
                topics = [] if review is True else [self._topic_id(course_id, t) for t in review]
                items.append({"kind": "review", "day": day, "topics": topics, "count": REVIEW_COUNT})
        return items

    def _topic_id(self, course_id: int, name: str) -> str:
        """A topic by its id or (part of) its title."""
        topics = self.notebook.topics(course_id)
        if any(t["public_id"] == name for t in topics):
            return name
        low = name.strip().lower()
        hits = [t for t in topics if t["title"].lower() == low] or [t for t in topics if low in t["title"].lower()]
        if len(hits) != 1:
            raise ValueError(f"no single topic {name!r}" + (": " + ", ".join(t["title"] for t in hits) if hits else ""))
        return hits[0]["public_id"]

    # -- changing one ----------------------------------------------------------------------

    def change(self, plan: dict, move: list[dict] | None = None, mocks: list[dict] | None = None,
               add: list[dict] | None = None, remove: list[str] | None = None) -> dict:
        """Topics moved to another day ([{"topic", "day"}]), the mocks on a day set ([{"day", "count"}], 0 drops
        them), reviews added ([{"day", "topics"}]), items removed (keys or topics)."""
        items = [dict(i) for i in plan["items"]]
        cid, exam_day = plan["course_id"], plan["exam_date"]
        for m in move or []:
            tid = self._topic_id(cid, m["topic"])
            hit = next((i for i in items if i.get("topic") == tid), None)
            if hit is None:
                hit = {"kind": "learn", "topic": tid}
                items.append(hit)
            hit["day"] = _day(m["day"], exam_day)
        for m in mocks or []:
            day = _day(m["day"], exam_day)
            hit = next((i for i in items if i["kind"] == "mocks" and i["day"] == day), None)
            if int(m.get("count") or 0) <= 0:
                items = [i for i in items if i is not hit]
            elif hit:
                hit["count"] = int(m["count"])
            else:
                minutes = next((i["minutes_each"] for i in items if i["kind"] == "mocks"), MOCK_MIN)
                items.append({"kind": "mocks", "day": day, "count": int(m["count"]), "minutes_each": minutes})
        for a in add or []:
            items.append({"kind": "review", "day": _day(a["day"], exam_day), "count": REVIEW_COUNT,
                          "topics": [self._topic_id(cid, t) for t in a.get("topics") or []]})
        for r in remove or []:
            key = r if any(i["key"] == r for i in items if "key" in i) else None
            tid = None if key else self._topic_id(cid, r)
            items = [i for i in items if not (i.get("key") == key if key else i.get("topic") == tid)]
        return self._save_items(plan, _rekey(items))

    def mark(self, plan: dict, key: str, done: bool | None) -> dict:
        """Tick an item by hand (`done` true or false), or leave it to what was done (None)."""
        items = [dict(i) for i in plan["items"]]
        hit = next((i for i in items if i["key"] == key), None)
        if hit is None:
            raise KeyError(key)
        if done is None:
            hit.pop("done", None)
        else:
            hit["done"] = bool(done)
        return self._save_items(plan, items)

    def catch_up(self, plan: dict) -> dict:
        """What's left to learn spread again, in order, over today and the days left that had learning (the mock
        day and the exam's morning kept)."""
        state = self.state(plan)
        today = self.today()
        undone = [i for i in state["items"] if i["kind"] == "learn" and not i["done"]]
        if not undone:
            return plan
        last = max(date.fromisoformat(i["day"]) for i in plan["items"] if i["kind"] == "learn")
        fixed = {i["day"] for i in plan["items"] if i["kind"] != "learn"}
        days = [today + timedelta(days=n) for n in range(max(0, (last - today).days) + 1)]
        days = [d for d in days if d.isoformat() not in fixed or d == today] or [today]
        weights = [i["minutes"] for i in undone]
        total, so_far, when = sum(weights), 0.0, {}
        for i, w in zip(undone, weights):
            mid = (so_far + w / 2) / total
            so_far += w
            when[i["key"]] = days[min(len(days) - 1, int(mid * len(days)))].isoformat()
        items = [dict(i, day=when.get(i["key"], i["day"])) for i in plan["items"]]
        order = {k: n for n, k in enumerate(i["key"] for i in plan["items"])}
        items.sort(key=lambda i: (i["day"], order[i["key"]]))
        return self._save_items(plan, _rekey(items))

    # -- where it stands -------------------------------------------------------------------

    def state(self, plan: dict) -> dict:
        """The plan with each item's title, minutes and whether it's done, the days, what's next and what's late."""
        cid, today = plan["course_id"], self.today()
        mocks_done = self.conn.execute(
            "SELECT COUNT(*) FROM quizzes WHERE course_id = ? AND kind IN ('mock', 'exam') AND finished_at >= ?",
            (cid, plan["created_at"])).fetchone()[0]
        out = []
        for item in plan["items"]:
            i = dict(item)
            if i["kind"] == "learn":
                topic = self.notebook.topic(i["topic"])
                lesson = self.lessons.for_topic(topic["id"]) if topic else None
                steps = len(((lesson or {}).get("content") or {}).get("steps") or []) or UNWRITTEN_STEPS
                at = lesson["at"] if lesson and not lesson["finished_at"] else 0
                i["title"] = f"Learn {topic['title']}" if topic else "A topic no longer in the notes"
                i["topic"] = {"id": i["topic"], "title": topic["title"] if topic else "?"}
                i["minutes"] = round(steps * STEP_MIN + RECALL_MIN)
                i["detail"] = ("Lesson finished" if lesson and lesson["finished_at"] else
                               f"Lesson at step {at + 1} of {steps}" if at else f"Lesson, {steps} steps, then a recall")
                worked = bool(lesson and lesson["finished_at"]) or topic is None
            elif i["kind"] == "mocks":
                took = min(i["count"], mocks_done)
                mocks_done -= took
                i["taken"] = took
                i["title"] = _count(i["count"], "mock exam", "mock exams")
                i["minutes"] = i["count"] * int(i.get("minutes_each") or MOCK_MIN)
                i["detail"] = f"{took} of {i['count']} done, under exam conditions"
                worked = took >= i["count"]
            else:
                titles = [t["title"] for tid in i.get("topics") or [] if (t := self.notebook.topic(tid))]
                i["topics"] = [{"id": tid, "title": t["title"]} for tid in i.get("topics") or []
                               if (t := self.notebook.topic(tid))]
                i["title"] = ("Review " + ", ".join(titles)) if titles else "Review the weakest topics"
                i["minutes"] = int(i.get("minutes") or REVIEW_MIN)
                answered = self._answered(cid, date.fromisoformat(i["day"]), {t["id"] for t in i["topics"]})
                i["answered"] = min(answered, i["count"])
                i["detail"] = f"{i['answered']} of {i['count']} questions and flashcards"
                worked = answered >= i["count"]
            i["done"] = i["done"] if "done" in item else worked
            i["by_hand"] = "done" in item
            i["late"] = not i["done"] and date.fromisoformat(i["day"]) < today
            out.append(i)
        nxt = next((i for i in out if not i["done"]), None)
        days = []
        for d in sorted({i["day"] for i in out}):
            mine = [i for i in out if i["day"] == d]
            days.append({"date": d, "minutes": sum(i["minutes"] for i in mine if not i["done"]),
                         "done": all(i["done"] for i in mine), "items": mine})
        late = [i for i in out if i["late"]]
        course = self.study.course(cid)
        return {"id": plan["public_id"], "course": cid, "name": course["name"] if course else None,
                "what": plan["what"], "exam_date": plan["exam_date"].isoformat(),
                "days_left": (plan["exam_date"] - today).days, "today": today.isoformat(),
                "created_at": plan["created_at"],
                "done": sum(1 for i in out if i["done"]), "of": len(out), "late": len(late),
                "next": nxt["key"] if nxt else None, "items": out, "days": days}

    def _answered(self, course_id: int, day: date, topics: set[str]) -> int:
        """Questions and flashcards answered on the course from the start of `day` (local), in `topics` if any."""
        since = datetime.combine(day, datetime.min.time(), self.tz).astimezone(timezone.utc).isoformat()
        exams = self.conn.execute(  # a mock's answers aren't a review
            "SELECT started_at, finished_at FROM quizzes WHERE course_id = ? AND kind IN ('mock', 'exam') AND "
            "finished_at >= ?", (course_id, since)).fetchall()
        keys = [r[0] for r in self.conn.execute(
            "SELECT qkey, answered_at FROM quiz_answers WHERE course_id = ? AND answered_at >= ?", (course_id, since))
            if not any(a <= r[1] <= b for a, b in exams if a)]
        if topics:
            covered = self.quizzes._covered(course_id, topics)
            keys = [k for k in keys if k in covered]
        return len(keys)

    def text(self, course_id: int) -> str | None:
        """The active plan for an agent: each day with its items, ticks, what's next and what's late."""
        plan = self.active(course_id)
        if plan is None:
            return None
        s = self.state(plan)
        lines = [f"Study plan {s['id']} for the {s['what']} on {s['exam_date']} ({s['done']} of {s['of']} done"
                 + (f", {s['late']} late" if s["late"] else "") + "):"]
        for d in s["days"]:
            lines.append(f"{date.fromisoformat(d['date']):%a %d %b}:")
            for i in d["items"]:
                mark = "x" if i["done"] else "late" if i["late"] else "next" if i["key"] == s["next"] else " "
                lines.append(f"  [{mark}] {i['key']} {i['title']} ({i['detail']}, ~{i['minutes']} min)")
        return "\n".join(lines)


_DAYS = {"type": "array", "description": "The plan day by day; left out, the exam's topics are spread evenly "
          "(in the order they build on each other) over the days to the exam, mocks and a review the day before, a "
          "short review the morning of the exam",
          "items": {"type": "object", "properties": {
              "day": {"type": "string", "description": "YYYY-MM-DD"},
              "learn": {"type": "array", "items": {"type": "string"}, "description": "Topic titles (or ids)"},
              "mocks": {"type": "integer", "description": "Mock exams that day"},
              "review": {"type": "array", "items": {"type": "string"},
                         "description": "Topics to review that day; [] for the weakest ones"}},
              "required": ["day"], "additionalProperties": False}}


def studyplan_tools(store: StudyPlans, study) -> list[Tool]:
    def course_id(name: str) -> int:
        c = study.course_by_name(name) or (study.course(int(name)) if name.isdigit() else None)
        if c is None:
            raise ValueError(f"no course {name!r}; see list_courses")
        return c["id"]

    def active(name: str) -> dict:
        plan = store.active(course_id(name))
        if plan is None:
            raise ValueError("this course has no study plan: make_study_plan makes one")
        return plan

    async def make_study_plan(course: str, days: list[dict] | None = None, mocks: int | None = None,
                              start: str | None = None) -> str:
        cid = course_id(course)
        await store.make(cid, days, mocks, date.fromisoformat(start) if start else None)
        return "Made it; the app shows it on the course page and Study now follows it.\n" + store.text(cid)

    async def change_study_plan(course: str, move: list[dict] | None = None, mocks: list[dict] | None = None,
                                add_review: list[dict] | None = None, remove: list[str] | None = None,
                                done: list[str] | None = None, not_done: list[str] | None = None,
                                catch_up: bool = False) -> str:
        plan = active(course)
        if move or mocks or add_review or remove:
            plan = store.change(plan, move, mocks, add_review, remove)
        for key in done or []:
            plan = store.mark(plan, key, True)
        for key in not_done or []:
            plan = store.mark(plan, key, False)
        if catch_up:
            plan = store.catch_up(plan)
        return "Changed.\n" + store.text(plan["course_id"])

    obj = {"type": "object", "additionalProperties": False}
    return [
        Tool("make_study_plan",
             "Make the course's study plan for its next exam: what to do each day (learn topics, mock exams, "
             "reviews), in order. Study now follows it, and what's done is ticked from what the user does (a "
             "lesson finished, a mock taken), so a missed day just moves everything along. Replaces the course's "
             "plan if there is one. Lay the days out when the user says how they want it; else leave days out.",
             {**obj, "properties": {"course": {"type": "string"}, "days": _DAYS,
                                    "mocks": {"type": "integer", "description": "Mocks on the mock day, without days"},
                                    "start": {"type": "string", "description": "First day, YYYY-MM-DD; today"}},
              "required": ["course"]}, make_study_plan),
        Tool("change_study_plan",
             "Change the course's study plan: move topics to another day, set a day's mocks (0 drops them), add a "
             "review, remove items, tick items done or not done by hand (by key, as study_plan shows them), or "
             "catch up: spread what's left to learn over the days left before the mocks.",
             {**obj, "properties": {
                 "course": {"type": "string"},
                 "move": {"type": "array", "items": {"type": "object", "properties": {
                     "topic": {"type": "string"}, "day": {"type": "string"}}, "required": ["topic", "day"],
                     "additionalProperties": False}},
                 "mocks": {"type": "array", "items": {"type": "object", "properties": {
                     "day": {"type": "string"}, "count": {"type": "integer"}}, "required": ["day", "count"],
                     "additionalProperties": False}},
                 "add_review": {"type": "array", "items": {"type": "object", "properties": {
                     "day": {"type": "string"}, "topics": {"type": "array", "items": {"type": "string"}}},
                     "required": ["day"], "additionalProperties": False}},
                 "remove": {"type": "array", "items": {"type": "string"}, "description": "Item keys or topics"},
                 "done": {"type": "array", "items": {"type": "string"}, "description": "Item keys"},
                 "not_done": {"type": "array", "items": {"type": "string"}, "description": "Item keys"},
                 "catch_up": {"type": "boolean"}},
              "required": ["course"]}, change_study_plan),
    ]


def _day(value, exam_day: date) -> str:
    try:
        d = date.fromisoformat(str(value))
    except ValueError:
        raise ValueError(f"not a day: {value!r} (YYYY-MM-DD)") from None
    if d > exam_day:
        raise ValueError(f"{d} is after the exam ({exam_day})")
    return d.isoformat()


def _check(items: list[dict]) -> None:
    if not items:
        raise ValueError("a plan needs something in it")
    for i in items:
        if i.get("kind") not in KINDS or not i.get("day"):
            raise ValueError(f"not a plan item: {i}")
        if i["kind"] == "mocks" and int(i.get("count") or 0) < 1:
            raise ValueError("mocks need a count")
    learnt = [i["topic"] for i in items if i["kind"] == "learn"]
    if len(learnt) != len(set(learnt)):
        raise ValueError("a topic is in the plan twice")


def _rekey(items: list[dict]) -> list[dict]:
    """Keys stay as they were; new items get the next free ones."""
    used = {int(i["key"][1:]) for i in items if i.get("key", "").startswith("i") and i["key"][1:].isdigit()}
    n = max(used, default=0)
    for i in items:
        if not i.get("key"):
            n += 1
            i["key"] = f"i{n}"
    items.sort(key=lambda i: i["day"])  # stable: the order within a day is kept
    return items


def _count(n: int, one: str, many: str) -> str:
    return f"1 {one}" if n == 1 else f"{n} {many}"
