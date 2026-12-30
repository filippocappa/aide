"""Food groups (src/aide/foodgroups.py): sorted once by the fast model, counted by code."""

import json
from datetime import datetime, time, timedelta

import pytest

from aide.db import Database
from aide.food import FoodStore
from aide.foodgroups import BATCH, BY_KEY, GROUPS, SECTIONS, FoodGroups, parse, standing
from aide.foods import FoodDB
from test_api import AUTH, done
from test_food import ROME
from test_nutrition import api_env  # noqa: F401 (a fixture)


@pytest.fixture
def stores():
    db = Database(":memory:")
    yield FoodStore(db.conn, ROME), FoodDB(db.conn)
    db.close()


def eat(food, foods, ago, *names, hour=13):
    """A meal `ago` food days ago made of saved foods, 100 g each."""
    at = min(datetime.combine(food.today() - timedelta(days=ago), time(hour), ROME),
             datetime.now(ROME))  # run in the morning, today's meals are now: one in the future is refused
    items = []
    for n in names:
        found = next((f for f in foods.search(n) if f["name"] == n), None) or foods.save(n, 100, 5, 10, 3, "estimate")
        items.append({"food_id": found["id"], "grams": 100})
    meal = food.add(names[0], 100 * len(names), 5, 10, 3, eaten_at=at)
    foods.set_items(meal["id"], foods.resolve(items))
    return meal


def group(answer, key):
    return next(g for s in answer["sections"] for g in s["groups"] if g["key"] == key)


def model(sorts, calls):
    async def ask(system, text, top):
        calls.append(text)
        out = {}
        for line in text.splitlines():
            fid, name = line.split(": ", 1)
            out[fid] = sorts[name.rsplit(", ", 1)[0]]
        return "Here you go:\n" + json.dumps(out)
    return ask


async def test_each_food_is_sorted_once_and_the_days_are_counted_by_code(stores):
    food, foods = stores
    calls = []
    groups = FoodGroups(food, model({"Insalata": ["vegetables"], "Lasagne": ["refined_grains", "red_meat", "dairy"],
                                     "Acqua": [], "Mela": ["fruit", "nonsense"]}, calls))
    eat(food, foods, 0, "Insalata", "Lasagne")
    eat(food, foods, 0, "Insalata", hour=20)
    eat(food, foods, 1, "Lasagne", "Acqua")
    eat(food, foods, 2, "Mela")
    eat(food, foods, 3, "Acqua")  # water alone isn't a logged day
    today = food.today()
    await groups.sort(today - timedelta(days=6), today)
    await groups.sort(today - timedelta(days=6), today)
    assert len(calls) == 1 and "Lasagne, 100 kcal per 100 g" in calls[0]  # kept: no second call

    a = groups.between(today - timedelta(days=6), today)
    assert (a["days"], a["logged"], a["unsorted"]) == (7, 3, 0)
    veg = group(a, "vegetables")
    assert (veg["days"], veg["meals"], veg["on"], veg["per_week"]) == (1, 2, [today.isoformat()], 2.3)
    assert veg["advice"] == {"way": "least", "days": 7} and veg["standing"] == "low"
    assert veg["foods"] == ["Insalata"] and group(a, "red_meat")["days"] == 2
    assert group(a, "dairy")["advice"] is None and group(a, "dairy")["standing"] is None
    assert [s["key"] for s in a["sections"]] == list(SECTIONS)
    assert {g["key"] for s in a["sections"] for g in s["groups"]} == set(BY_KEY) and len(GROUPS) == len(BY_KEY)
    assert groups.between(today - timedelta(days=30), today - timedelta(days=10))["logged"] == 0


async def test_a_renamed_food_is_sorted_again_and_a_failed_call_waits(stores):
    food, foods = stores
    calls = []

    async def broken(system, text, top):
        calls.append(text)
        raise RuntimeError("down")
    groups = FoodGroups(food, broken)
    eat(food, foods, 0, "Mela")
    today = food.today()
    await groups.sort(today, today)
    await groups.sort(today, today)
    assert len(calls) == 1  # not asked again at once
    assert groups.between(today, today)["unsorted"] == 1 and groups.between(today, today)["logged"] == 0

    works = FoodGroups(food, model({"Mela": ["fruit"], "Torta di mele": ["sweets"]}, calls))
    await works.sort(today, today)
    assert group(works.between(today, today), "fruit")["days"] == 1
    foods.update(foods.search("Mela")[0]["id"], name="Torta di mele")
    await works.sort(today, today)
    a = works.between(today, today)
    assert group(a, "fruit")["days"] == 0 and group(a, "sweets")["days"] == 1


def test_what_the_model_says_is_checked():
    assert parse('```json\n{"1": ["fruit", "fruit", "made_up"], "2": [], "x": ["fruit"], "3": "fruit"}\n```') == {
        1: ["fruit"], 2: []}
    with pytest.raises(ValueError):
        parse("I can't do that.")
    assert BATCH <= 60


def test_standing_needs_a_few_logged_days_and_scales_with_them():
    veg, fish, ham = BY_KEY["vegetables"], BY_KEY["fish"], BY_KEY["processed_meat"]
    assert standing(veg, 0, 2) is None and standing(BY_KEY["dairy"], 0, 7) is None
    assert standing(veg, 6, 7) == "ok" and standing(veg, 5, 7) == "low"
    assert standing(fish, 0, 7) == "low" and standing(fish, 2, 7) == "ok" and standing(fish, 7, 26) == "ok"
    assert standing(ham, 1, 4) == "ok" and standing(ham, 2, 7) == "high" and standing(ham, 4, 28) == "ok"


def test_the_api_sorts_and_counts_the_last_week(api_env):  # noqa: F811
    client, food, _, asked = api_env([done('{"1": ["fruit"]}')])
    foods = FoodDB(food.conn)
    eat(food, foods, 0, "Mela")
    a = client.get("/v1/food/groups", headers=AUTH).json()
    assert a["to"] == food.today().isoformat() and a["days"] == 7 and a["logged"] == 1
    assert group(a, "fruit")["days"] == 1 and group(a, "fruit")["emoji"] == "🍎"
    assert client.get("/v1/food/groups?from=2026-01-01&to=2026-12-01", headers=AUTH).status_code == 400
    assert client.get("/v1/food/groups?from=2026-12-02&to=2026-12-01", headers=AUTH).status_code == 400
