"""Habit tools. Adding, checking and counting run immediately; deleting waits for the user's OK."""

import datetime

from ..food import FOOD_METRICS
from ..habits import HEALTH_COUNTS, Habit, HabitStore
from . import Tool


def _obj(properties: dict, required: list[str]) -> dict:
    return {"type": "object", "properties": properties, "required": required, "additionalProperties": False}


FOOD = {"logged": "ticks itself on days with a meal logged", "protein_g": "ticks itself on days at the protein goal",
        "calories": "ticks itself on days at the calorie goal"}
HEALTH_NAMES = {"inhaler_usage": "Inhaler Usage"}


def fmt(h: Habit, today: datetime.date) -> str:
    if h.max_count is not None:
        counts = dict(h.counts)
        week = [counts.get(today - datetime.timedelta(days=i), 0) for i in range(7, 0, -1)]
        streak = f"streak {h.streak} day{'s' if h.streak != 1 else ''} within the limit"
        source = f" (counted from Apple Health's {HEALTH_NAMES.get(h.health, h.health)} too)" if h.health else ""
        return (f"[{h.id}] {h.name} · at most {h.max_count} a day{source} · {h.count} today"
                f"{' (over the limit)' if not h.done_today else ''} · last 7 days, oldest first: "
                f"{', '.join(map(str, week))} · {streak}")
    if h.per_week is None:
        cadence, unit = "daily", "day"
    else:
        cadence, unit = f"{h.per_week}×/week, {h.this_week} done this week", "week"
    streak = f"streak {h.streak} {unit}{'s' if h.streak != 1 else ''}"
    today = "done today" if h.done_today else "not done today"
    food = f" · {FOOD[h.food]}" if h.food else ""
    minimum = f" · two-minute version: {h.minimum}" if h.minimum else ""
    missed = f" · missed {h.misses_7d} of the last 7 days" if h.misses_7d else ""
    return f"[{h.id}] {h.name} · {cadence}{food}{minimum} · {streak} · {today}{missed}"


def habit_tools(store: HabitStore) -> list[Tool]:
    async def add_habit(name: str, per_week: int | None = None, max: int | None = None,  # noqa: A002
                        food: str | None = None, health: str | None = None, minimum: str | None = None) -> str:
        return "Added: " + fmt(store.add(name, per_week, max_count=max, food=food, health=health, minimum=minimum),
                               store.today())

    async def list_habits() -> str:
        habits = store.all()
        return "\n".join(fmt(h, store.today()) for h in habits) if habits else "No habits yet."

    async def check_habit(habit_id: int, date: str | None = None, done: bool = True) -> str:  # noqa: A002
        day = datetime.date.fromisoformat(date) if date else None
        habit = store.check(habit_id, day, done)
        return ("Checked: " if done else "Unchecked: ") + fmt(habit, store.today())

    async def count_habit(habit_id: int, add: int = 1, date: str | None = None) -> str:  # noqa: A002
        day = datetime.date.fromisoformat(date) if date else None
        return "Counted: " + fmt(store.count(habit_id, add, day), store.today())

    async def fill_habit_days(habit_id: int, days: list[dict]) -> str:
        values: dict[datetime.date, int | bool] = {}
        for d in days:
            day = datetime.date.fromisoformat(d["date"])
            if "count" in d:
                values[day] = int(d["count"])
            elif "done" in d:
                values[day] = bool(d["done"])
            else:
                raise ValueError(f"{d['date']}: give count (a limit habit) or done")
        habit = store.set_days(habit_id, values)
        return f"Filled in {len(values)} day{'s' if len(values) != 1 else ''}: " + fmt(habit, store.today())

    async def update_habit(habit_id: int, name: str | None = None, per_week: int | None = None,
                           max: int | None = None, food: str | None = None, health: str | None = None,  # noqa: A002
                           workouts: list[str] | None = None, minimum: str | None = None) -> str:
        changes: dict = {}
        if name is not None:
            changes["name"] = name
        if per_week is not None:
            changes["per_week"] = per_week or None  # 0: daily
            if per_week:
                changes["max_count"] = None
        if max is not None:
            changes["max_count"] = max or None  # 0: no longer a limit habit
            if max:
                changes["per_week"] = None
        if food is not None:
            changes["food"] = None if food == "none" else food
        if health is not None:
            changes["health"] = None if health == "none" else health
        if workouts is not None:
            changes["workouts"] = workouts
        if minimum is not None:
            changes["minimum"] = None if minimum in ("", "none") else minimum
        if not changes:
            raise ValueError("nothing to change")
        return "Updated: " + fmt(store.update(habit_id, **changes), store.today())

    async def delete_habit(habit_id: int) -> str:
        habit = store.find(habit_id)
        store.delete(habit_id)
        return f"Deleted the habit “{habit.name}”."

    async def describe_delete(habit_id: int) -> str:
        habit = store.find(habit_id)
        return f"Delete habit '{habit.name}' and its {habit.streak}-{'week' if habit.per_week else 'day'} streak"

    hid = {"habit_id": {"type": "integer"}}
    MINIMUM = {"minimum": {"type": "string", "description": "the two-minute version, a few words: still counts as "
                                                            "done (\"put on running shoes\", \"read one page\")"}}
    date = {"date": {"type": "string", "description": "YYYY-MM-DD, default today; not in the future"}}
    return [
        Tool("add_habit", "Start tracking a habit. Daily unless per_week is given (times per Monday-to-Sunday "
             "week, 1–7). max makes it a limit habit: a daily count that has to stay at or under max (e.g. at most "
             "3 coffees a day), logged with count_habit; with health it also counts from that Apple Health number "
             "(inhaler_usage: the Inhaler Usage the user logs there). food makes it tick itself from the food log: logged (a "
             "meal logged), protein_g or calories (at that goal). minimum is its two-minute version (\"read one page\"), "
             "which still counts as done. Runs immediately.",
             _obj({"name": {"type": "string"}, "per_week": {"type": "integer"}, "max": {"type": "integer"},
                   "food": {"type": "string", "enum": list(FOOD_METRICS)},
                   "health": {"type": "string", "enum": list(HEALTH_COUNTS)}, **MINIMUM}, ["name"]), add_habit),
        Tool("list_habits", "List habits with their id in brackets, cadence, two-minute version, streak, whether "
             "today is done and, for a daily habit, how many of the last 7 days were missed; for a limit habit, "
             "today's count and the last 7 days'.", _obj({}, []), list_habits),
        Tool("check_habit", "Mark a habit as done for a day (default today). done=false undoes it. Not for limit "
             "habits (count_habit). Runs immediately.",
             _obj({**hid, **date, "done": {"type": "boolean"}}, ["habit_id"]), check_habit),
        Tool("count_habit", "Log one (or add more) for a limit habit, e.g. the user had a coffee. add=-1 takes "
             "one back. For a habit that counts from Apple Health, the phone also writes it there (Inhaler Usage), "
             "so the user needn't log it twice. Runs immediately.",
             _obj({**hid, "add": {"type": "integer", "description": "default 1"}, **date}, ["habit_id"]),
             count_habit),
        Tool("fill_habit_days", "Fill in many past days of a habit at once, for history the user didn't log as it "
             "happened (\"about 6 coffees a day this past month\", \"I went to the gym every Monday in October\"). "
             "Each day sets that day's total for a limit habit (count, Apple Health's included, not added to it), or "
             "done true/false for another. A limit habit counts every day from the first one filled in, a day left out "
             "as none: so fill in each day of the stretch. Counts logged this way reach Apple Health too (the last 60 "
             "days). Up to 92 days per call; runs immediately.",
             _obj({**hid, "days": {"type": "array", "items": _obj({
                 "date": {"type": "string", "description": "YYYY-MM-DD, not in the future"},
                 "count": {"type": "integer", "description": "limit habits: the day's total"},
                 "done": {"type": "boolean", "description": "other habits"}}, ["date"])}}, ["habit_id", "days"]),
             fill_habit_days),
        Tool("update_habit", "Change a habit: rename it, make it daily (per_week 0) or so many times a week, make it a "
             "limit habit or change its limit (max; 0 makes it an ordinary habit again), tick it from the food log "
             "(food; none stops), count it from Apple Health (health; none stops), or tick it from Watch workouts "
             "(workouts: types like running, strength; [] stops), or set its two-minute version (minimum; none "
             "removes it). Pass only what changes; the history stays. Runs immediately.",
             _obj({**hid, "name": {"type": "string"}, "per_week": {"type": "integer"}, "max": {"type": "integer"},
                   "food": {"type": "string", "enum": [*FOOD_METRICS, "none"]},
                   "health": {"type": "string", "enum": [*HEALTH_COUNTS, "none"]},
                   "workouts": {"type": "array", "items": {"type": "string"}}, **MINIMUM}, ["habit_id"]), update_habit),
        Tool("delete_habit", "Stop tracking a habit and drop its history. Needs the user's confirmation: it is "
             "queued, and runs only when the user taps Confirm in the app.", _obj(hid, ["habit_id"]),
             delete_habit, confirm=True, describe=describe_delete, target_arg="habit_id"),
    ]
