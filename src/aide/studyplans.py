"""Study plans: a course's own plan for its next exam, day by day, that Study now follows. The contract is
docs/API.md, "Study plans".

The exam plan (examplan.py) counts hours; a study plan is the list of what to do, in order, each thing with the day
it's meant for: learn these topics on Sunday, those on Monday, eight mocks on Wednesday, a review on the morning of
the exam. It's made from the exam plan's topics (in the order they build on each other, spread over the days by how
long they are), or laid out by Professor from what the user says, and changed the same way.

Nothing is ticked by hand unless the user wants to: what's done is worked out from what was done. A topic is learnt
when its lesson is finished; the mocks are the practice and mock exams finished since the plan was made, counted
into the mock items in order (an item may name its papers, `exams`: then it's those that tick it); a review is done
once its questions and flashcards were answered on or after its day.
A day missed isn't lost: Study now always takes the first thing not done, whatever its day; the plan says how many
are late, and catching up spreads what's left of the learning (with none left, of the named papers) over the days
left. The exam plan (examplan.py) lays a course's days by its study plan when it has one (`todo`), so the evening
question, the study week and the day's objectives say what the plan says.
"""

from __future__ import annotations

import json
import re
import secrets
from collections import Counter
from datetime import date, datetime, timedelta, timezone
from itertools import groupby

from .db import utcnow
from .examplan import MOCK_FACTOR
from .notebook import mock_title
from .tools import Tool

SCHEMA = """
CREATE TABLE IF NOT EXISTS study_plans (
    id          INTEGER PRIMARY KEY,
    public_id   TEXT NOT NULL UNIQUE,  -- sp_…
    course_id   INTEGER NOT NULL,
    what        TEXT NOT NULL,         -- "2nd mid-term"
    exam_date   TEXT NOT NULL,         -- YYYY-MM-DD, local
    items       TEXT NOT NULL,         -- JSON, in order: [{"key", "kind", "day", "topic" | "count", "exams" | "topics"…}]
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
REVIEW_RANGE = (5, 600)  # a review's minutes, when the plan says them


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
        self._changed()

    def _changed(self) -> None:
        """The exam plan lays its days by this one: worked out again at the next read."""
        if self.examplan is not None:
            self.examplan.invalidate()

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
        self._changed()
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
        "learn": [topic ids or titles], "exams": [paper ids or titles] or "mocks": n, "review": [topic ids or titles]
        | true, "review_minutes": n}]; without it the exam's topics are spread over the days from `start` (today) to
        the day before the exam, the last of them for `mocks` mocks and a review of the weakest topics, and a short
        review the morning of the exam."""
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
        self._changed()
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
            if exams := [self._exam_id(course_id, x) for x in d.get("exams") or []]:
                items.append({"kind": "mocks", "day": day, "count": len(exams), "exams": exams})
            if d.get("mocks"):
                items.append({"kind": "mocks", "day": day, "count": int(d["mocks"])})
            review = d.get("review")
            if review is True or isinstance(review, list):  # true or []: the weakest topics
                topics = [] if review is True else [self._topic_id(course_id, t) for t in review]
                items.append(_review(day, topics, d.get("review_minutes")))
        return items

    def _exam_id(self, course_id: int, name: str) -> str:
        """A practice round, a mix or a paper by its id, its title, what its title starts with ("Round 1", "Final mix
        2"), or a part of it ("January 27th, 2026")."""
        mocks = self.notebook.mocks(course_id)
        low = str(name).strip().lower()
        for same in (lambda m: m["public_id"] == name, lambda m: mock_title(m).lower() == low,
                     lambda m: _head(mock_title(m)).lower() == low,
                     lambda m: low and re.search(rf"(?<!\w){re.escape(low)}(?!\w)", mock_title(m).lower())):
            hits = [m for m in mocks if same(m)]
            if len(hits) == 1:
                return hits[0]["public_id"]
            if hits:
                break
        raise ValueError(f"{'more than one' if hits else 'no'} practice exam {name!r}: "
                         + ("; ".join(mock_title(m) for m in hits or mocks) or "the course has none written"))

    def papers(self, course_id: int) -> str | None:
        """The course's rounds, mixes, mocks and past papers by title, for Professor to lay a plan out with."""
        if not (mocks := self.notebook.mocks(course_id)):
            return None
        taken = {r[0] for r in self.conn.execute("SELECT mock FROM quizzes WHERE course_id = ? AND mock IS NOT NULL "
                                                 "AND finished_at IS NOT NULL", (course_id,))}
        return "Rounds and papers (`exams` in make_study_plan): " + "; ".join(
            mock_title(m) + (f" ({m['minutes']} min)" if m["minutes"] else "")
            + (" [taken]" if m["public_id"] in taken else "") for m in mocks)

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
        """Topics or whole items moved to another day ([{"topic": a topic or an item's key, "day"}]), the mocks on a
        day set ([{"day", "exams": [ids or titles]} or {"day", "count"}], none or 0 drops them), reviews added
        ([{"day", "topics", "minutes"}]), items removed (keys or topics)."""
        items = [dict(i) for i in plan["items"]]
        cid, exam_day = plan["course_id"], plan["exam_date"]
        for m in move or []:
            if (item := next((i for i in items if i.get("key") == m["topic"]), None)) is not None:
                item["day"] = _day(m["day"], exam_day)
                continue
            tid = self._topic_id(cid, m["topic"])
            hit = next((i for i in items if i.get("topic") == tid), None)
            if hit is None:
                hit = {"kind": "learn", "topic": tid}
                items.append(hit)
            hit["day"] = _day(m["day"], exam_day)
        for m in mocks or []:
            day = _day(m["day"], exam_day)
            hit = next((i for i in items if i["kind"] == "mocks" and i["day"] == day), None)
            exams = [self._exam_id(cid, x) for x in m.get("exams") or []]
            if not (count := len(exams) or int(m.get("count") or 0)) or count < 0:
                items = [i for i in items if i is not hit]
                continue
            if hit is None:
                hit = {"kind": "mocks", "day": day, "minutes_each": next(
                    (i["minutes_each"] for i in items if i["kind"] == "mocks"), MOCK_MIN)}
                items.append(hit)
            hit["count"] = count
            hit.pop("exams", None)
            if exams:
                hit["exams"] = exams
        for a in add or []:
            items.append(_review(_day(a["day"], exam_day), [self._topic_id(cid, t) for t in a.get("topics") or []],
                                 a.get("minutes")))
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
        day and the exam's morning kept); with nothing left to learn, the named papers still to take, over today and
        the days left that had papers."""
        state = self.state(plan)
        today = self.today()
        undone = [i for i in state["items"] if i["kind"] == "learn" and not i["done"]]
        if not undone:
            return self._catch_up_exams(plan, state, today)
        last = max(date.fromisoformat(i["day"]) for i in plan["items"] if i["kind"] == "learn")
        fixed = {i["day"] for i in plan["items"] if i["kind"] != "learn"}
        days = [today + timedelta(days=n) for n in range(max(0, (last - today).days) + 1)]
        days = [d for d in days if d.isoformat() not in fixed or d == today] or [today]
        when = dict(zip((i["key"] for i in undone), _over([i["minutes"] for i in undone], days)))
        items = [dict(i, day=when.get(i["key"], i["day"])) for i in plan["items"]]
        order = {k: n for n, k in enumerate(i["key"] for i in plan["items"])}
        items.sort(key=lambda i: (i["day"], order[i["key"]]))
        return self._save_items(plan, _rekey(items))

    def _catch_up_exams(self, plan: dict, state: dict, today: date) -> dict:
        exam_day = plan["exam_date"].isoformat()
        named = [i for i in state["items"] if i["kind"] == "mocks" and i.get("exams") and not i["done"]
                 and i["day"] < exam_day]
        left = [x for i in named for x in i["exams"] if not x["taken"]]
        if not left or not any(i["late"] for i in named):
            return plan
        last = max(today, date.fromisoformat(max(i["day"] for i in named)))
        days = _over([x["minutes"] for x in left], [today + timedelta(days=n) for n in range((last - today).days + 1)])
        taken = {i["key"]: [x["id"] for x in i["exams"] if x["taken"]] for i in named}
        items = [dict(i, exams=taken[i["key"]], count=len(taken[i["key"]])) if i["key"] in taken else dict(i)
                 for i in plan["items"] if taken.get(i["key"], True)]  # what was taken stays on its day
        for day in sorted(set(days)):
            ids = [x["id"] for x, d in zip(left, days) if d == day]
            new = {"kind": "mocks", "day": day, "count": len(ids), "exams": ids,
                   "minutes_each": named[0].get("minutes_each") or MOCK_MIN}
            at = next((n for n, i in enumerate(items) if i["day"] >= day), len(items))  # before that day's review
            items.insert(at, new)
        return self._save_items(plan, _rekey(items))

    # -- where it stands -------------------------------------------------------------------

    def state(self, plan: dict) -> dict:
        """The plan with each item's title, minutes and whether it's done, the days, what's next and what's late."""
        cid, today = plan["course_id"], self.today()
        finished = Counter(r[0] for r in self.conn.execute(
            "SELECT mock FROM quizzes WHERE course_id = ? AND kind IN ('mock', 'exam') AND finished_at >= ?",
            (cid, plan["created_at"])))
        exams = self._exams(plan, finished)  # the papers the items name, first; the others fill the rest, in order
        mocks_done = sum(finished.values())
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
                i["left_min"] = round((steps - at) * STEP_MIN + RECALL_MIN)
                i["detail"] = ("Lesson finished" if lesson and lesson["finished_at"] else
                               f"Lesson at step {at + 1} of {steps}" if at else f"Lesson, {steps} steps, then a recall")
                worked = bool(lesson and lesson["finished_at"]) or topic is None
            elif i["key"] in exams:
                i["exams"] = papers = exams[i["key"]]
                i["count"], i["taken"] = len(papers), sum(x["taken"] for x in papers)
                i["title"] = _papers([x["title"] for x in papers]) or "A paper no longer there"
                i["minutes"] = sum(x["minutes"] for x in papers)
                i["left_min"] = sum(x["minutes"] for x in papers if not x["taken"])
                worked = i["taken"] >= i["count"]
                nxt = next((x["title"] for x in papers if not x["taken"]), None)
                i["detail"] = ("Under exam conditions, then through the mistakes" if len(papers) == 1 and not worked else
                               f"{i['taken']} of {i['count']} done" + (f" · next {nxt}" if nxt else ""))
            elif i["kind"] == "mocks":
                took = min(i["count"], mocks_done)
                mocks_done -= took
                i["taken"] = took
                i["title"] = _count(i["count"], "mock exam", "mock exams")
                each = _through(i.get("minutes_each"))
                i["minutes"], i["left_min"] = i["count"] * each, (i["count"] - took) * each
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
            i["left_min"] = 0 if i["done"] else i.get("left_min") or i["minutes"]
            out.append(i)
        nxt = next((i for i in out if not i["done"]), None)
        days = []
        for d in sorted({i["day"] for i in out}):
            mine = [i for i in out if i["day"] == d]
            days.append({"date": d, "minutes": sum(i["left_min"] for i in mine),
                         "done": all(i["done"] for i in mine), "items": mine})
        late = [i for i in out if i["late"]]
        course = self.study.course(cid)
        return {"id": plan["public_id"], "course": cid, "name": course["name"] if course else None,
                "what": plan["what"], "exam_date": plan["exam_date"].isoformat(),
                "days_left": (plan["exam_date"] - today).days, "today": today.isoformat(),
                "created_at": plan["created_at"],
                "done": sum(1 for i in out if i["done"]), "of": len(out), "late": len(late),
                "next": nxt["key"] if nxt else None, "items": out, "days": days}

    def _exams(self, plan: dict, finished: Counter) -> dict[str, list[dict]]:
        """The papers each item names, by the item's key: {"id", "title", "taken", "length" (the exam's own minutes,
        or None), "minutes" (with going through it)}; a paper no longer in the course is left out. Those taken come off `finished`."""
        out = {}
        for i in plan["items"]:
            if i["kind"] != "mocks" or not i.get("exams"):
                continue
            out[i["key"]] = papers = []
            for mid in i["exams"]:
                if (m := self.notebook.mock(mid)) is None:
                    continue
                took = finished[mid] > 0
                finished[mid] -= took
                papers.append({"id": mid, "title": mock_title(m), "taken": took, "length": m["minutes"],
                               "minutes": _through(m["minutes"] or i.get("minutes_each"))})
        return out

    def todo(self, course_id: int, exam_day: date) -> dict | None:
        """What's left of the course's plan for the exam on `exam_day`, before that day, in order, for the exam plan to
        lay on its days, each named paper on its own: {"id", "mocks": {"count", "taken"}, "todo": [{"day", "phase" (the
        item's kind), "name", "minutes", "topics": titles}]}. None without a plan for that day."""
        plan = self.active(course_id)
        if plan is None or plan["exam_date"] != exam_day:
            return None
        items = self.state(plan)["items"]
        out = []
        for i in sorted(items, key=lambda i: i["day"]):
            if i["done"] or i["day"] >= exam_day.isoformat():
                continue
            topics = [i["topic"]] if i["kind"] == "learn" else i.get("topics") or []
            one = {"day": i["day"], "phase": i["kind"], "topics": [t["title"] for t in topics]}
            papers = [x for x in i.get("exams") or [] if not x["taken"]]
            out += [one | {"name": x["title"], "minutes": x["minutes"]} for x in papers] or \
                [one | {"name": i["title"], "minutes": i["left_min"]}]
        mocks = [i for i in items if i["kind"] == "mocks"]
        return {"id": plan["public_id"], "todo": out,
                "mocks": {"count": sum(i["count"] for i in mocks), "taken": sum(i["taken"] for i in mocks)}}

    @staticmethod
    def doing(units: list[dict]) -> str:
        """Some of what `todo` gives, in a few words: "Rounds 1–6, Mix 1 and review the weakest topics"."""
        if len(units) == 1:
            return units[0]["name"]
        names: list[str] = []
        for mocks, run in groupby(units, key=lambda u: u["phase"] == "mocks"):
            run = [u["name"] for u in run]
            names += _runs(run) if mocks else run
        return _listed(names[:1] + [n[:1].lower() + n[1:] if n.startswith(("Learn ", "Review ")) else n
                                    for n in names[1:]])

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
              "exams": {"type": "array", "items": {"type": "string"},
                        "description": "The practice rounds, mixes, mocks and past papers to take that day, by title "
                                       "(\"Round 1\", \"January 27th, 2026\") or id: better than a number"},
              "mocks": {"type": "integer", "description": "Mock exams that day, when it doesn't matter which"},
              "review": {"type": "array", "items": {"type": "string"},
                         "description": "Topics to review that day; [] for the weakest ones"},
              "review_minutes": {"type": "integer", "description": "How long that review is; 30 when left out"}},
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
             "Change the course's study plan: move topics or items to another day, set which papers a day has (none "
             "drops them), add a review, remove items, tick items done or not done by hand (by key, as study_plan "
             "shows them), or catch up: spread what's left to learn, or the papers left, over the days left.",
             {**obj, "properties": {
                 "course": {"type": "string"},
                 "move": {"type": "array", "items": {"type": "object", "properties": {
                     "topic": {"type": "string", "description": "A topic, or an item's key"},
                     "day": {"type": "string"}}, "required": ["topic", "day"],
                     "additionalProperties": False}},
                 "mocks": {"type": "array", "items": {"type": "object", "properties": {
                     "day": {"type": "string"},
                     "exams": {"type": "array", "items": {"type": "string"}, "description": "Titles or ids: the "
                               "day's whole list"},
                     "count": {"type": "integer", "description": "How many, when it doesn't matter which"}},
                     "required": ["day"], "additionalProperties": False}},
                 "add_review": {"type": "array", "items": {"type": "object", "properties": {
                     "day": {"type": "string"}, "topics": {"type": "array", "items": {"type": "string"}},
                     "minutes": {"type": "integer"}},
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


def _review(day: str, topics: list[str], minutes: int | None = None) -> dict:
    """A review of `topics` ([]: the weakest): with its minutes, a question or flashcard every two of them."""
    item = {"kind": "review", "day": day, "topics": topics, "count": REVIEW_COUNT}
    if minutes is not None:
        if not isinstance(minutes, int) or isinstance(minutes, bool) or not REVIEW_RANGE[0] <= minutes <= REVIEW_RANGE[1]:
            raise ValueError(f"a review is {REVIEW_RANGE[0]} to {REVIEW_RANGE[1]} minutes")
        item |= {"minutes": minutes, "count": max(3, minutes // 2)}
    return item


def _through(minutes: int | None) -> int:
    """A paper of `minutes` with going through it, as the exam plan counts it, to 5 minutes."""
    return int((minutes or MOCK_MIN) * MOCK_FACTOR / 5 + 0.5) * 5


def _over(weights: list[int], days: list[date]) -> list[str]:
    """The day each thing falls on, spread in order over `days` by its weight (where its middle is)."""
    total, so_far, out = sum(weights), 0.0, []
    for w in weights:
        out.append(days[min(len(days) - 1, int((so_far + w / 2) / total * len(days)))].isoformat())
        so_far += w
    return out


def _head(title: str) -> str:
    """"Round 1" of "Round 1: interest regimes and annuities"."""
    return title.split(":", 1)[0].strip()


def _papers(titles: list[str]) -> str:
    """The papers in a few words: one by its whole title, several by what their titles start with."""
    return titles[0] if len(titles) == 1 else _listed(_runs(titles))


def _runs(titles: list[str]) -> list[str]:
    """What each title starts with, numbers in a row joined: "Rounds 1–6", "Mix 1"."""
    runs: list[list] = []  # [name, first number, last number], or [title, None, None]
    for t in map(_head, titles):
        m = re.fullmatch(r"(.*[^\W\d])\s+(\d{1,3})", t)
        if m and runs and runs[-1][0] == m[1] and runs[-1][2] == int(m[2]) - 1:
            runs[-1][2] += 1
        else:
            runs.append([m[1], int(m[2]), int(m[2])] if m else [t, None, None])
    return [n if a is None else f"{n} {a}" if a == b else f"{n}{'es' if n.endswith('x') else 's'} {a}–{b}"
            for n, a, b in runs]


def _listed(names: list[str]) -> str:
    """"a, b and c"; with commas inside a name, "a; b; c"."""
    if len(names) > 1 and any("," in n for n in names):
        return "; ".join(names)
    return ", ".join(names[:-1]) + " and " + names[-1] if len(names) > 1 else "".join(names)
