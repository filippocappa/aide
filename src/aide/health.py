"""Apple Health: one summary per local day, sent by the app. Contract in docs/API.md, "Apple Health".

The server keeps the days as sent (an upload replaces a day by date) and works out "usual" numbers from
the user's own past: medians over the 30 days before. Those comparisons are all it says about health; it
makes no medical claims.
"""

import json
import sqlite3
from collections.abc import Callable
from datetime import date, datetime, timedelta
from statistics import median
from zoneinfo import ZoneInfo

from . import scores
from .db import utcnow

SCHEMA = """
CREATE TABLE IF NOT EXISTS health_days (
    day        TEXT PRIMARY KEY,  -- local date, YYYY-MM-DD
    body       TEXT NOT NULL,     -- the Health day JSON, null fields dropped
    updated_at TEXT NOT NULL      -- UTC
);
"""

MAX_DAYS = 90  # per upload
WINDOW = 30  # days before, for "usual" numbers
MIN_SLEEP_NIGHTS = 7
MIN_RECOVERY_DAYS = 14
MIN_MOOD_DAYS = 5  # days with a mood in the window before, for "usual"
MIN_MOOD_SPLIT = 3  # days on each side, for mood after short nights against the others
MAX_MOODS = 50  # per day
NIGHT_BY = 15  # local hour by which last night's sleep is in, or isn't coming (the Watch off): as wake.HOURS
NIGHT_KEYS = ("hrv_ms", "sleep_hr", "sleep_hr_low", "respiratory_rate", "wrist_temp_c")  # measured over the night
MOOD_KINDS = ("daily_mood", "momentary_emotion")
# Apple's ValenceClassification, very unpleasant to very pleasant; the app sends Apple's own word for each entry.
FEELINGS = ("very_unpleasant", "unpleasant", "slightly_unpleasant", "neutral", "slightly_pleasant", "pleasant",
            "very_pleasant")
WORKOUT_TYPES = ("strength", "run", "walk", "hike", "cycle", "swim", "hiit", "yoga", "pilates", "core", "dance",
                 "climb", "row", "elliptical", "stairs", "cardio", "martial_arts", "sport", "other")


def _clean(value):
    """Drop null fields, recursively: missing and null both mean no data. `hr_hourly` keeps its nulls: the position
    is the hour."""
    if isinstance(value, dict):
        return {k: v if k == "hr_hourly" else _clean(v) for k, v in value.items() if v is not None}
    if isinstance(value, list):
        return [_clean(v) for v in value if v is not None]
    return value


def _minutes(value) -> int | None:
    return round(value) if isinstance(value, (int, float)) and not isinstance(value, bool) else None


def _sleep(sleep: dict) -> dict | None:
    """The night as the app reads it (bedtime, wake, asleep_min and in_bed_min are needed there), or None when it's
    not usable: one bad night stored would stop the app reading any day. Minute counts are whole minutes; a missing
    in_bed_min is the time from bedtime to wake."""
    try:
        bedtime, wake = datetime.fromisoformat(sleep["bedtime"]), datetime.fromisoformat(sleep["wake"])
    except (KeyError, TypeError, ValueError):
        return None
    out = dict(sleep)
    for key, value in sleep.items():
        if key.endswith("_min"):
            if (n := _minutes(value)) is None:
                del out[key]
            else:
                out[key] = n
    if "awakenings" in out and not (isinstance(out["awakenings"], int) and out["awakenings"] >= 0):
        del out["awakenings"]  # times awake in the night, from the app (2026-12-20)
    if "asleep_min" not in out:
        return None
    out.setdefault("in_bed_min", max(0, round((wake - bedtime).total_seconds() / 60)))
    return out


def feeling(valence: float) -> str:
    """A valence (-1 to 1) as one of the seven words: Apple's word for an entry when the app didn't send one, and
    the word for an average."""
    return FEELINGS[min(len(FEELINGS) - 1, int((valence + 1) / 2 * len(FEELINGS)))]


def _words(value) -> list[str]:
    return [w for w in value if isinstance(w, str) and w] if isinstance(value, list) else []


def _mood(raw) -> dict | None:
    """One State of Mind entry as stored, or None when it's not usable (dropped; the rest of the day is kept)."""
    if not isinstance(raw, dict) or raw.get("kind") not in MOOD_KINDS:
        return None
    valence = raw.get("valence")
    if not isinstance(valence, (int, float)) or isinstance(valence, bool):
        return None
    try:
        if datetime.fromisoformat(raw["at"]).tzinfo is None:
            return None  # a time without its offset can't be placed in the day
    except (KeyError, TypeError, ValueError):
        return None
    valence = round(max(-1.0, min(1.0, float(valence))), 2)
    out = {"at": raw["at"], "kind": raw["kind"], "valence": valence,
           "feeling": raw["feeling"] if raw.get("feeling") in FEELINGS else feeling(valence)}
    for key in ("labels", "associations"):
        if words := _words(raw.get(key)):
            out[key] = words
    return out


def mood_line(m: dict, tz: ZoneInfo) -> str:
    """'21:04 daily mood: slightly unpleasant (stressed, drained; about work)'."""
    what = [", ".join(w.replace("_", " ") for w in m.get("labels", []))]
    if about := m.get("associations"):
        what.append("about " + ", ".join(w.replace("_", " ") for w in about))
    detail = "; ".join(w for w in what if w)
    return (f"{datetime.fromisoformat(m['at']).astimezone(tz):%H:%M} {m['kind'].replace('_', ' ')}: "
            f"{m['feeling'].replace('_', ' ')}" + (f" ({detail})" if detail else ""))


def day_valence(d: dict) -> float | None:
    """The day's mood as one number: its daily mood if it has one (the last), else the average of its moments."""
    moods = d.get("moods") or []
    daily = [m["valence"] for m in moods if m["kind"] == "daily_mood"]
    if daily:
        return daily[-1]
    return round(sum(m["valence"] for m in moods) / len(moods), 2) if moods else None


def check_day(raw: dict) -> dict:
    if not isinstance(raw, dict):
        raise ValueError("each day must be an object")
    day = _clean(raw)
    try:
        day["date"] = date.fromisoformat(str(day.get("date"))).isoformat()
    except ValueError:
        raise ValueError(f"date must be YYYY-MM-DD, not {raw.get('date')!r}") from None
    if "sleep" in day and not isinstance(day["sleep"], dict):
        raise ValueError(f"{day['date']}: sleep must be an object")
    if "sleep" in day and (sleep := _sleep(day["sleep"])) is None:
        del day["sleep"]  # the rest of the day is kept
    elif "sleep" in day:
        day["sleep"] = sleep
    hourly = day.get("hr_hourly")
    if hourly is not None and (not isinstance(hourly, list) or len(hourly) != 24
                               or not all(h is None or isinstance(h, (int, float)) for h in hourly)):
        raise ValueError(f"{day['date']}: hr_hourly must be 24 numbers or nulls")
    if hourly is not None:
        day["hr_hourly"] = [None if h is None else round(h) for h in hourly]
    workouts = day.get("workouts", [])
    if not isinstance(workouts, list) or not all(isinstance(w, dict) and w.get("id") for w in workouts):
        raise ValueError(f"{day['date']}: workouts must be a list of objects with an id")
    if "workouts" in day:  # one without a type can't be shown: dropped
        day["workouts"] = [w for w in workouts if isinstance(w.get("type"), str) and w["type"]]
    if "moods" in day:  # State of Mind (since 2026-12-22): a bad entry is dropped, the rest kept, oldest first
        moods = [m for m in map(_mood, day["moods"] if isinstance(day["moods"], list) else []) if m]
        day["moods"] = sorted(moods, key=lambda m: datetime.fromisoformat(m["at"]))[-MAX_MOODS:]
        if not day["moods"]:
            del day["moods"]
    return day


def hours(value: float | None) -> str:
    """Minutes as hours: 412 -> '6h52'."""
    if value is None:
        return "?"
    m = round(value)
    return f"{m // 60}h{m % 60:02d}"


class HealthStore:
    def __init__(self, conn: sqlite3.Connection, tz: ZoneInfo):
        self.conn = conn
        self.tz = tz
        self.age: Callable[[], int | None] = lambda: None  # the food profile's age, for max heart rate (create_app)
        self.now: Callable[[], datetime] = lambda: datetime.now(tz)
        self.conn.executescript(SCHEMA)

    def today(self) -> date:
        return self.now().astimezone(self.tz).date()

    def night_pending(self, d: dict | None = None) -> bool:
        """Whether last night is still under way or not uploaded: today has no sleep yet, before NIGHT_BY. `d` is
        today's day when it's already read."""
        now = self.now().astimezone(self.tz)
        d = d if d is not None else self.get(now.date()) or {}
        return now.hour < NIGHT_BY and not d.get("sleep")

    def settled(self, days: list[dict]) -> list[dict]:
        """`days` without today's night numbers while the night isn't over: half a night's HRV made a recovery of 14%
        at 09:00 that was 83% once he was up (2026-12-29)."""
        today = self.today().isoformat()
        return [{k: v for k, v in d.items() if k not in NIGHT_KEYS}
                if d["date"] == today and self.night_pending(d) else d for d in days]

    def save(self, days: list[dict]) -> list[dict]:
        """Upsert by date. Returns the days as stored."""
        if len(days) > MAX_DAYS:
            raise ValueError(f"send at most {MAX_DAYS} days at a time")
        clean = [check_day(d) for d in days]
        with self.conn:
            self.conn.execute("BEGIN")
            for d in clean:
                self.conn.execute(
                    "INSERT INTO health_days (day, body, updated_at) VALUES (?, ?, ?) "
                    "ON CONFLICT(day) DO UPDATE SET body = excluded.body, updated_at = excluded.updated_at",
                    (d["date"], json.dumps(d), utcnow().isoformat()))
        return clean

    def get(self, day: date) -> dict | None:
        row = self.conn.execute("SELECT body FROM health_days WHERE day = ?", (day.isoformat(),)).fetchone()
        return json.loads(row["body"]) if row else None

    def between(self, start: date, end: date) -> list[dict]:
        """Stored days in [start, end], both included, newest first."""
        rows = self.conn.execute("SELECT body FROM health_days WHERE day >= ? AND day <= ? ORDER BY day DESC",
                                 (start.isoformat(), end.isoformat())).fetchall()
        return [json.loads(r["body"]) for r in rows]

    def _before(self, day: date) -> list[dict]:
        return self.between(day - timedelta(days=WINDOW), day - timedelta(days=1))

    # -- scores (scores.py) ----------------------------------------------------------

    def _window(self, start: date, end: date) -> dict[str, dict]:
        """The days the scores for start..end look at, by date."""
        return {d["date"]: d for d in self.settled(self.between(start - timedelta(days=scores.MAX_WINDOW), end))}

    def scores(self, day: date) -> dict:
        return scores.day_scores(self._window(day, day), day, self.age())

    def score_history(self, start: date, end: date) -> list[dict]:
        """Each day's three scores (null where there's no data), newest first."""
        days, age, out = self._window(start, end), self.age(), []
        for i in range((end - start).days + 1):
            day = end - timedelta(days=i)
            sleep = scores.sleep_score(days, day, age)
            recovery = scores.recovery_score(days, day, sleep, age)
            strain = scores.strain_score(days, day, recovery, age)
            out.append({"date": day.isoformat(), "sleep": sleep and sleep["score"],
                        "recovery": recovery and recovery["score"], "strain": strain and strain["score"]})
        return out

    # -- mood (State of Mind) --------------------------------------------------

    def mood_lines(self, day: date) -> list[str]:
        """How the user said they felt on `day`, against their own usual and next to their sleep, for Coach and the
        evening digest. Empty when nothing was logged that day."""
        found = self.get(day) or {}
        today = day_valence(found)
        if today is None:
            return []
        out = [mood_line(m, self.tz) for m in found["moods"]]
        past = [v for d in self._before(day) if (v := day_valence(d)) is not None]
        if len(past) >= MIN_MOOD_DAYS:
            usual = median(past)
            diff = today - usual
            than = "lower than" if diff <= -0.25 else "higher than" if diff >= 0.25 else "about"
            out.append(f"The day overall: {feeling(today).replace('_', ' ')}, {than} their usual "
                       f"({feeling(usual).replace('_', ' ')}, over {len(past)} days with a mood in the last {WINDOW}).")
        if split := self.mood_after_short_nights(day):
            out.append(split)
        return out

    def mood_after_short_nights(self, day: date) -> str | None:
        """Mood on days after a short night (40 min or more under the usual) against the other days, over the
        window up to `day`; None without enough of either."""
        days = self.between(day - timedelta(days=WINDOW), day)
        usual = self.usual_asleep(day)
        if usual is None:
            return None
        short, other = [], []
        for d in days:
            v, asleep = day_valence(d), (d.get("sleep") or {}).get("asleep_min")
            if v is not None and asleep is not None:
                (short if asleep <= usual - 40 else other).append(v)
        if len(short) < MIN_MOOD_SPLIT or len(other) < MIN_MOOD_SPLIT:
            return None
        a, b = sum(short) / len(short), sum(other) / len(other)
        return (f"Over the last {WINDOW} days, after a short night (under {hours(usual - 40)}) their mood was "
                f"{feeling(a).replace('_', ' ')} on average ({len(short)} days), after the others "
                f"{feeling(b).replace('_', ' ')} ({len(other)} days).")

    # -- digest sections -------------------------------------------------------

    def usual_asleep(self, day: date) -> int | None:
        nights = [d["sleep"]["asleep_min"] for d in self._before(day) if "asleep_min" in d.get("sleep", {})]
        return round(median(nights)) if len(nights) >= MIN_SLEEP_NIGHTS else None

    def sleep_section(self, day: date) -> dict | None:
        found = self.get(day)
        if not found or not found.get("sleep"):
            return None
        sleep = scores.sleep_score(self._window(day, day), day, self.age())
        return {"type": "sleep", "title": "Last night", "sleep": found["sleep"], "usual_asleep_min": self.usual_asleep(day),
                "score": sleep and sleep["score"]}

    def recovery_section(self, day: date) -> dict | None:
        found = next(iter(self.settled(self.between(day, day))), {})
        hrv, rhr = found.get("hrv_ms"), found.get("resting_hr")
        if hrv is None or rhr is None:
            return None
        past = [d for d in self._before(day) if d.get("hrv_ms") is not None and d.get("resting_hr") is not None]
        if len(past) < MIN_RECOVERY_DAYS:
            return None
        hrv_usual = median(d["hrv_ms"] for d in past)
        rhr_usual = median(d["resting_hr"] for d in past)
        level, summary = recovery(hrv, hrv_usual, rhr, rhr_usual)
        days = self._window(day, day)
        score = (scores.recovery_score(days, day, scores.sleep_score(days, day, self.age()), self.age()) or {}).get("score")
        if score is not None:  # the score has the last word on the level
            level = scores.level(score)
        return {"type": "recovery", "title": "Recovery", "level": level, "summary": summary, "score": score,
                "hrv_ms": hrv, "hrv_usual_ms": round(hrv_usual, 1), "resting_hr": rhr,
                "resting_hr_usual": round(rhr_usual)}


# -- Coach's take on a score (POST /v1/health/insight) ------------------------------------------------

INSIGHT_KINDS = ("sleep", "recovery", "strain")
INSIGHT_TOKENS = 700
INSIGHT_PROMPT = """You are Aide, a personal assistant for one person, here as its health and training coach. He opened \
his {kind} score in the app and asked for your take. You get the day's three scores (Sleep, Recovery, Strain, each \
0-100, with what they're made of), last night's numbers against his usual, his last 30 days of scores, the last 14 \
days of raw data, and what you remember about him.

Write 3 to 5 short sentences, plain text, no headings, lists or markdown, no greeting:
- what drove today's {kind} score, with the numbers that matter (as the app shows them);
- the pattern behind it over the last days or weeks, if there is one (a run of short nights, late bedtimes, a heavy \
training block, HRV drifting);
- one concrete thing to do today or tonight.
Talk to him as "you". Speak only from the data you're given; say so when it's thin. Compare with his own usual, \
not population norms. No diagnoses or medical claims; if something has been off for days (breathing rate, \
temperature, resting heart rate), suggest he keeps an eye on it. A day's `moods` are how he said he felt (State of \
Mind): not part of any score; mention one only if it plainly goes with the pattern (lower after short nights), \
kindly, never judging or reading anything into it."""


def insight_input(store: HealthStore, kind: str, day: date, memories: list[str]) -> str:
    """What Coach reads for its take on one score: the day's scores, 30 days of them, 14 raw days, memory."""
    raw = [{k: v for k, v in d.items() if k not in ("hr_minutes", "hr_hourly")}
           for d in store.settled(store.between(day - timedelta(days=13), day))]
    parts = {
        "score asked about": kind,
        "date": day.isoformat(),
        "today": store.scores(day),
        "last 30 days (newest first)": store.score_history(day - timedelta(days=29), day),
        "raw health days, last 14 (newest first)": raw,
        "what you remember": memories,
    }
    return json.dumps(parts, ensure_ascii=False, default=str)


def recovery(hrv: float, hrv_usual: float, rhr: float, rhr_usual: float) -> tuple[str, str]:
    """The level (thresholds as in docs/API.md) and one plain sentence comparing with the usual numbers."""
    if hrv < 0.85 * hrv_usual or rhr >= rhr_usual + 5:
        level = "low"
    elif hrv >= hrv_usual and rhr <= rhr_usual:
        level = "good"
    else:
        level = "normal"
    if hrv < 0.85 * hrv_usual:
        h = "well below your usual"
    elif hrv < hrv_usual:
        h = "a little below your usual"
    elif hrv > 1.05 * hrv_usual:
        h = "above your usual"
    else:
        h = "about your usual"
    diff = rhr - rhr_usual
    if diff >= 5:
        r = "well above your usual"
    elif diff > 1:
        r = "a little above your usual"
    elif diff < -1:
        r = "below your usual"
    else:
        r = "normal for you"
    return level, f"HRV {h}, resting heart rate {r}."


def workout_date(w: dict, day: str, tz: ZoneInfo) -> date:
    try:
        return datetime.fromisoformat(w["start"]).astimezone(tz).date()
    except (KeyError, TypeError, ValueError):
        return date.fromisoformat(day)


def workout_minutes(w: dict) -> float:
    if isinstance(w.get("minutes"), (int, float)):
        return w["minutes"]
    try:
        return (datetime.fromisoformat(w["end"]) - datetime.fromisoformat(w["start"])).total_seconds() / 60
    except (KeyError, TypeError, ValueError):
        return 0
