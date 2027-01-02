"""Food log tools. Logging, changing and goals run immediately; deleting a meal waits for the user's OK.

A meal is logged from its items: saved foods (foods.py) with grams, or new foods with the model's numbers per 100 g,
saved as they're logged; the server works out the totals, and the water from the drinks among the items (plain
water comes on its own, as plain_water_ml). Meals logged before items only have their totals.
"""

from datetime import date as Date, datetime, timedelta
from zoneinfo import ZoneInfo

from ..food import DRINKS, MACROS, FoodStore, food_day, logging_day, totals
from ..foods import FoodDB, free_notes
from ..health import HealthStore
from ..nutrition import GOALS, Nutrition, weakest
from ..photos import PhotoStore
from . import Tool, ToolOutput
from .nutrition import OpenFoodFacts, nutrition_tools, quality_schema
from .pages import open_card

MAX_LIST_DAYS = 14
WHEN_HELP = ("Local time as YYYY-MM-DDTHH:MM. Omit for now. A food day runs 04:00 to 04:00: 01:30 on the 26th "
             "counts on the 25th")
NAMES = {"calories": "kcal", "protein_g": "protein", "carbs_g": "carbs", "fat_g": "fat"}


def _obj(properties: dict, required: list[str]) -> dict:
    return {"type": "object", "properties": properties, "required": required, "additionalProperties": False}


def food_day_line(store: FoodStore, nutrition: Nutrition, d: Date) -> str:
    """The day's totals against its targets (the goals plus what workouts burned), and its score. Also stamped on
    each of Coach's messages (Agent.context), so it never answers from an old tool result."""
    sums, day = totals(store.day(d)), nutrition.day(d)
    goals = day["targets"]
    parts = [f"{sums[k]}" + (f"/{goals[k]}" if goals[k] else "") + (" kcal" if k == "calories" else f" g {NAMES[k]}")
             for k in MACROS]
    line = f"{d:%a %d %b} so far: " + ", ".join(parts)
    drinks = [f"{sums['water_ml']} ml water"] if sums["water_ml"] else []
    drinks += [f"{sums['caffeine_mg']} mg caffeine"] if sums["caffeine_mg"] else []
    if drinks:  # amounts with no target, so the model doesn't call them goals reached
        line += f" (also logged, no targets: {' and '.join(drinks)})"
    if day["bonus"]["kcal"]:
        line += f" (targets include +{day['bonus']['kcal']} kcal from workouts)"
    if s := day["score"]:
        line += f". Day score {s['score']}/100" + (f", food quality {s['quality']}" if s["quality"] is not None
                                                    else "")
        if low := weakest(s):
            line += f"; weakest: {low}"
    return line


def food_context(store: FoodStore, nutrition: Nutrition, now: datetime) -> str:
    """Coach's line in each message's stamp (Agent.context): the food day's food against its targets. Until 04:00
    that's still the day before (food.DAY_START), and the stamp's date isn't: said, so "today" and "yesterday" in the
    user's words land on the right days."""
    today = store.today()
    line = "food today: " + food_day_line(store, nutrition, today)
    if today == now.date():
        return line
    return (f"after midnight, still {today:%a %d %b} for food (a food day runs to 04:00: \"today\" is "
            f"{today:%a %d %b}, \"yesterday\" {today - timedelta(days=1):%a %d %b}); " + line)


def food_tools(store: FoodStore, photos: PhotoStore, tz: ZoneInfo, foods: FoodDB | None = None,
               off: OpenFoodFacts | None = None, health: HealthStore | None = None) -> list[Tool]:
    foods = foods or FoodDB(store.conn)
    nutrition = Nutrition(store, health)

    def fmt(m: dict) -> str:
        at = datetime.fromisoformat(m["eaten_at"]).astimezone(tz)
        line = (f"[{m['id']}] {at:%a %d %b %H:%M} · {m['name']} · {m['calories']} kcal · P {m['protein_g']} g · "
                f"C {m['carbs_g']} g · F {m['fat_g']} g")
        line += f" · water {m['water_ml']} ml" if m["water_ml"] else ""
        line += f" · caffeine {m['caffeine_mg']} mg" if m["caffeine_mg"] else ""
        return line + (f"\n    notes: {m['notes']}" if m["notes"] else "")

    def cards(text: str, meals: list[dict]) -> ToolOutput:
        quality = nutrition.meals(meals)
        return ToolOutput(text, {"type": "meals", "meals": [store.as_json(m) | quality[m["id"]] for m in meals]})

    def quality_line(meal: dict) -> str:
        """The meal's quality and its foods' grades, for Coach to mention when it's worth it."""
        q = nutrition.meals([meal])[meal["id"]]
        if q["quality"] is None:
            return ""
        foods = ", ".join(f"{i['name']} {i['quality'] if i['quality'] is not None else '?'}" for i in q["items"])
        return f"\nMeal quality {q['quality']}/100 ({foods})"

    def day_line(d: Date) -> str:
        return food_day_line(store, nutrition, d)

    def whole_day(meal: dict) -> list[str]:
        """The rest of the meal's day, so a reply about a day that had meals already speaks of all of it."""
        d = store.local_day(meal)
        meals = store.day(d)
        if len(meals) < 2:
            return []
        lines = [f"{d:%a %d %b} now, the whole day:"]
        for m in meals:
            at = datetime.fromisoformat(m["eaten_at"]).astimezone(tz)
            mark = " (this one)" if m["id"] == meal["id"] else ""
            lines.append(f"  {at:%H:%M} · {m['name']} · {m['calories']} kcal · P {m['protein_g']} g{mark}")
        return lines

    def on_logging_day(eaten_at: str | None) -> str | None:
        """eaten_at moved onto the past day the Food page was on (logging_day), keeping its time of day (now's, when
        none was given); as given when there's no such day or it's already on it."""
        if (day := logging_day.get()) is None:
            return eaten_at
        when = datetime.fromisoformat(eaten_at) if eaten_at else datetime.now(tz)
        when = when.astimezone(tz) if when.tzinfo else when.replace(tzinfo=tz)
        if food_day(when) == day:
            return eaten_at
        return store.at_on(day, when.time().replace(second=0, microsecond=0, tzinfo=None)).replace(
            tzinfo=None).isoformat()

    async def log_meal(name: str, items: list[dict], eaten_at: str | None = None, photo_id: str | None = None,
                       notes: str | None = None, plain_water_ml: int = 0, caffeine_mg: int = 0,
                       emoji: str | None = None) -> str:
        eaten_at = on_logging_day(eaten_at)
        if photo_id and not photos.exists(photo_id):
            raise ValueError(f"no photo {photo_id}")
        if not items and not (plain_water_ml or caffeine_mg):
            raise ValueError("items is empty: give what they ate, each with its grams")
        top = store.conn.execute("SELECT COALESCE(MAX(id), 0) FROM foods").fetchone()[0]
        rows, sums, notes = foods.from_items(items, notes)
        meal = store.add(name, **sums, eaten_at=eaten_at, photo=photo_id, notes=notes,
                         water_ml=foods.water(rows) + (plain_water_ml or 0), caffeine_mg=caffeine_mg, emoji=emoji)
        foods.keep_items(meal["id"], rows, count=True)
        lines = [f"Logged: {fmt(meal)}{quality_line(meal)}", *whole_day(meal), day_line(store.local_day(meal))]
        new = [f"[food {r['food_id']}] {r['name']}" for r in rows if r["food_id"] > top]
        lines += [f"Saved as new foods: {', '.join(new)}"] if new else []
        return cards("\n".join(lines), [meal])

    async def update_meal(meal_id: int, name: str | None = None, items: list[dict] | None = None,
                          eaten_at: str | None = None, notes: str | None = None, plain_water_ml: int | None = None,
                          caffeine_mg: int | None = None, emoji: str | None = None) -> str:
        old, had = store.find(meal_id), foods.items(meal_id)
        rows = None
        sums = {k: None for k in MACROS}
        if items:
            kept = notes if notes is not None else free_notes(old["notes"])
            rows, sums, notes = foods.from_items(items, kept)
        water = None
        if rows or plain_water_ml is not None:
            # The plain water is what the meal had beyond its drinks, unless given again (older meals' water_ml was
            # Coach's own figure, drinks and all).
            plain = plain_water_ml if plain_water_ml is not None else max(0, old["water_ml"] - foods.water(had))
            water = foods.water(rows or had) + plain
        meal = store.update(meal_id, name=name, **sums, eaten_at=eaten_at, notes=notes, water_ml=water,
                            caffeine_mg=caffeine_mg, emoji=emoji)
        if rows:
            foods.keep_items(meal_id, rows, count=False)
        return cards("\n".join([f"Updated: {fmt(meal)}", *whole_day(meal), day_line(store.local_day(meal))]), [meal])

    async def list_meals(date: str | None = None, to: str | None = None) -> str:  # noqa: A002
        first = Date.fromisoformat(date) if date else store.today()
        last = Date.fromisoformat(to) if to else first
        if last < first or (last - first).days >= MAX_LIST_DAYS:
            raise ValueError(f"to must be on or after date, at most {MAX_LIST_DAYS} days")
        lines, shown = [], []
        for n in range((last - first).days + 1):
            d = first + timedelta(days=n)
            meals = store.day(d)
            if first != last:
                lines.append(f"— {d:%a %d %b} —")
            lines += [*(fmt(m) for m in meals), day_line(d)] if meals else [f"No meals logged on {d:%a %d %b}."]
            shown += meals
        return cards("\n".join(lines), shown) if shown else "\n".join(lines)

    async def set_food_goals(calories: int | None = None, protein_g: int | None = None,
                             carbs_g: int | None = None, fat_g: int | None = None) -> str:
        given = {k: v for k, v in (("calories", calories), ("protein_g", protein_g), ("carbs_g", carbs_g),
                                   ("fat_g", fat_g)) if v is not None}
        goals = store.set_goals({**store.goals(), **given})
        set_ = [f"{goals[k]}{' kcal' if k == 'calories' else ' g ' + NAMES[k]}" for k in MACROS if goals[k]]
        return "Daily goals: " + (", ".join(set_) if set_ else "none")

    def targets_text(t: dict) -> str:
        base = t["base"]
        w, p = t["workouts"], t["profile"]
        parts = [f"{base[k]}{' kcal' if k == 'calories' else ' g ' + NAMES[k]}" for k in MACROS if base.get(k)]
        out = ["Rest-day base: " + (", ".join(parts) if parts else "none (the day score is quality alone)")]
        out.append("Workouts: " + (f"add {round(w['share'] * 100)}% of the Watch's workout kcal, {w['carbs_pct']}% of it "
                                   "as carbs" if w["on"] else "add nothing"))
        prof = ", ".join(f"{k} {v}" for k, v in p.items() if v is not None)
        return "\n".join(out + [f"Profile: {prof or 'empty'}"])

    async def food_targets(workouts_on: bool | None = None, workout_share: float | None = None,
                           workout_carbs_pct: int | None = None, goal: str | None = None,
                           note: str | None = None) -> str:
        workouts = {k: v for k, v in (("on", workouts_on), ("share", workout_share),
                                      ("carbs_pct", workout_carbs_pct)) if v is not None}
        profile = {k: v for k, v in (("goal", goal), ("note", note)) if v is not None}
        if not workouts and not profile:
            return targets_text(nutrition.targets())
        t = nutrition.set_targets(workouts=workouts or None, profile=profile or None)
        return ToolOutput("Saved.\n" + targets_text(t) + "\nTo have the numbers proposed from the user's data, they "
                          "tap Ask Aide on the targets page (the card opens it).",
                          open_card("Nutrition targets", "Ask Aide to propose", "aide://settings/nutrition"))

    async def delete_meal(meal_id: int) -> str:
        meal = store.find(meal_id)
        store.delete(meal_id)
        return f"Took “{meal['name']}” off your food log."

    async def describe_delete(meal_id: int) -> str:
        meal = store.find(meal_id)
        at = datetime.fromisoformat(meal["eaten_at"]).astimezone(tz)
        return f"Delete meal '{meal['name']}' ({at:%a %d %b %H:%M}, {meal['calories']} kcal)"

    mid = {"meal_id": {"type": "integer"}}
    numbers = {"calories": {"type": "integer"}, "protein_g": {"type": "integer"}, "carbs_g": {"type": "integer"},
               "fat_g": {"type": "integer"}}
    per_100 = {"kcal_100g": {"type": "number", "description": "Without food_id: kcal per 100 g (100 ml for a drink)"},
               "protein_100g": {"type": "number"}, "carbs_100g": {"type": "number"}, "fat_100g": {"type": "number"}}
    item = _obj({"food_id": {"type": "integer", "description": "A saved food's id, from [food N]"},
                 "name": {"type": "string", "description": "Without food_id: the food, short and specific ('Pasta "
                          "(dry)', 'Pizza margherita', 'Olio extravergine')"},
                 "brand": {"type": "string"},
                 "grams": {"type": "number", "description": "How much they had (ml for a drink). With food_id, "
                           "omit for the food's usual portion"}, **per_100, **quality_schema()}, [])
    items = {"items": {"type": "array", "items": item,
                       "description": "The meal item by item, each a food and its grams: a saved food by food_id, "
                       "or a new one with name and your numbers per 100 g (saved as it's logged, for next time; a "
                       "name already saved is that food). The server adds them up and lists them in notes"}}
    drinks = {"plain_water_ml": {"type": "integer", "description": "ml of plain water drunk (still or sparkling), "
                                 "not an item. Other drinks are items (kind drink) and their water is counted from "
                                 "them; never add their ml here. 0 or omit for none"},
              "caffeine_mg": {"type": "integer", "description": "mg of caffeine (an espresso about 65, a moka cup "
                              "about 100, a cola can about 35). 0 or omit for none"},
              "emoji": {"type": "string", "description": "One emoji for the meal, shown in the app's list instead "
                        "of the photo (🍝, 🥗, 🥣, ☕)"}}
    return [
        Tool("log_meal", "Log a meal (or a drink: water, coffee) the user had from its items, each a food with "
             "the grams they had (ml for drinks); plus plain water and caffeine when there are any (plain water "
             "alone: items empty). The meal's water is worked out from its drinks plus the plain water. Pass "
             "photo_id when it came from a photo. The phone writes it to Apple Health. Returns the day's totals so "
             "far. Runs immediately.",
             _obj({"name": {"type": "string", "description": "Short dish name, e.g. 'Pasta al pomodoro'"}, **items,
                   **drinks,
                   "eaten_at": {"type": "string", "description": WHEN_HELP},
                   "photo_id": {"type": "string", "description": "The id from a [Photo p_…] line"},
                   "notes": {"type": "string", "description": "What the portions assumed, e.g. 'a full plate'"}},
                  ["name", "items"]), log_meal),
        Tool("update_meal", "Correct a logged meal (a bigger portion, the right dish, another time). Give only what "
             "changes; when what they ate or how much changes, give all its items again with the new grams. Runs "
             "immediately.",
             _obj({**mid, "name": {"type": "string"}, **items, **drinks,
                   "eaten_at": {"type": "string", "description": WHEN_HELP},
                   "notes": {"type": "string"}}, ["meal_id"]), update_meal),
        Tool("list_meals", "List the meals logged on a day (default today), or on each day from date to `to`, each "
             "meal with its id in brackets, and each day's totals against the goals. Read it again for any question "
             "about a day: meals may have been added, moved or changed since earlier in the chat.",
             _obj({"date": {"type": "string", "description": "YYYY-MM-DD"},
                   "to": {"type": "string", "description": "YYYY-MM-DD, the last day of a range (\"the last three "
                          f"days\"), at most {MAX_LIST_DAYS} days; omit for one day"}}, []), list_meals),
        Tool("set_food_goals", "Set daily goals for calories and macros (grams). Give only the ones that change; "
             "0 removes a goal. Runs immediately.", _obj(dict(numbers), []), set_food_goals),
        Tool("food_targets", "The nutrition targets: the rest-day base (set with set_food_goals), what the Watch's "
             "workouts add to it, and the profile proposals start from. Without arguments it reads them; with any, it "
             "changes those: workouts_on, workout_share (0–1.5 of the workout kcal added), workout_carbs_pct (0–100, "
             "the rest is fat), goal (lose, keep, gain, perform = fuel my training), note (anything else Aide should "
             "know when proposing). A full proposal from the user's data is made on the targets page (Ask Aide). "
             "Changes run immediately.",
             _obj({"workouts_on": {"type": "boolean"}, "workout_share": {"type": "number"},
                   "workout_carbs_pct": {"type": "integer"}, "goal": {"type": "string", "enum": list(GOALS)},
                   "note": {"type": "string"}}, []), food_targets),
        Tool("delete_meal", "Delete a logged meal. Needs the user's confirmation: it is queued, and runs only "
             "when the user taps Confirm in the app.", _obj(mid, ["meal_id"]),
             delete_meal, confirm=True, describe=describe_delete, target_arg="meal_id"),
        *nutrition_tools(foods, off or OpenFoodFacts()),
    ]
