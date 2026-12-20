import base64
import json
from datetime import datetime, time, timedelta
from zoneinfo import ZoneInfo

import httpx
import pytest
from fastapi.testclient import TestClient

from aide.agent import CONVERSATION, Agent
from aide.backup import mirror_photos
from aide.channels.api import create_app
from aide.db import Database
from aide.food import FoodStore
from aide.photos import PhotoStore
from aide.reminders import ReminderStore
from aide.tools import ToolRegistry
from aide.tools.food import food_tools
from test_api import AUTH, TOKEN, Block, FakeCalendar, FakeClient, call, done

ROME = ZoneInfo("Europe/Rome")
JPEG = b"\xff\xd8\xff\xe0fake-jpeg"


class RecordingClient(FakeClient):
    """Keeps every request, to see what the model was sent."""

    def __init__(self, responses):
        super().__init__(responses)
        self.requests: list[dict] = []

    async def _create(self, **kwargs):
        self.requests.append(kwargs)
        return await super()._create(**kwargs)


@pytest.fixture
def env(tmp_path):
    db = Database(":memory:")
    food = FoodStore(db.conn, ROME)
    photos = PhotoStore(tmp_path / "photos")

    def make(responses=()):
        client = RecordingClient(responses)
        agent = Agent(client, db, ToolRegistry(food_tools(food, photos, ROME)), model="m", smart_model="smart",
                      tz=ROME, photos=photos, delegate=False)
        app = create_app(agent, ReminderStore(db.conn), FakeCalendar([]), ROME, TOKEN, food=food)
        return TestClient(app), agent, food, photos, client
    yield make
    db.close()


# Items as Coach gives them: a food, its numbers per 100 g and the grams.
PASTA = {"name": "Pasta al pomodoro", "grams": 400, "kcal_100g": 163, "protein_100g": 5.1, "carbs_100g": 27.5,
         "fat_100g": 3.75}  # 652 kcal, 20.4 g protein
PIZZA = {"name": "Pizza", "grams": 360, "kcal_100g": 250, "protein_100g": 9.7, "carbs_100g": 30.5, "fat_100g": 8.9}
RICE = {"name": "Rice", "grams": 250, "kcal_100g": 130, "protein_100g": 2.4, "carbs_100g": 20, "fat_100g": 0.6}
ESPRESSO = {"name": "Espresso", "grams": 30, "kcal_100g": 17, "protein_100g": 0.1, "carbs_100g": 3, "fat_100g": 0.2}


def log_meal(**input):
    """A log_meal call (call() takes the tool's name as `name`, and so does log_meal)."""
    return ("tool_use", [Block(type="tool_use", id="t1", name="log_meal", input=input)])


def upload(api, data=JPEG, kind="image/jpeg"):
    return api.post("/v1/photos", content=data, headers={**AUTH, "Content-Type": kind})


def images(request: dict) -> list[str]:
    """The base64 images in a model request, oldest first."""
    return [b["source"]["data"] for m in request["messages"] if isinstance(m["content"], list)
            for b in m["content"] if b.get("type") == "image"]


def test_photo_upload_and_fetch(env):
    api, *_ = env()
    photo = upload(api).json()["id"]
    assert photo.startswith("p_")
    r = api.get(f"/v1/photos/{photo}", headers=AUTH)
    assert r.content == JPEG and r.headers["content-type"] == "image/jpeg"
    assert api.get("/v1/photos/p_0000000000000000", headers=AUTH).status_code == 404
    assert api.get("/v1/photos/..%2Faide.db", headers=AUTH).status_code == 404
    assert upload(api, b"").status_code == 400
    assert upload(api, kind="image/gif").status_code == 415
    assert upload(api, b"x" * 3_600_000).status_code == 413
    assert api.post("/v1/photos", content=JPEG, headers={"Content-Type": "image/jpeg"}).status_code == 401


def test_chat_with_a_photo_logs_the_meal(env):
    api, agent, food, *_ = env()
    photo = upload(api).json()["id"]
    api2, _, _, _, client = env([log_meal(name="Pasta al pomodoro", items=[PASTA], photo_id=photo,
                                      notes="about 120 g dry pasta"),
                                 done("Pasta al pomodoro, about 650 kcal.")])
    body = api2.post("/v1/chat", json={"text": "", "photos": [photo]}, headers=AUTH).json()
    meal = food.day(food.today())[0]
    assert (meal["calories"], meal["protein_g"], meal["photo"]) == (650, 20, photo)  # rounded
    [attachment] = body["attachments"]
    assert attachment["type"] == "meals" and attachment["meals"][0]["name"] == "Pasta al pomodoro"
    # The model saw the photo as an image, with the line naming it.
    assert [r["model"] for r in client.requests] == ["smart", "smart"]  # a photo turn gets the smart model
    first = client.requests[0]["messages"][-1]["content"]
    assert first[0]["type"] == "image" and base64.b64decode(first[0]["source"]["data"]) == JPEG
    assert f"[Photo {photo}]" in first[1]["text"]
    # History shows the photo, not the line.
    user = api2.get("/v1/history", headers=AUTH).json()["messages"][0]
    assert user["text"] == "" and user["photos"] == [photo]
    api3, _, _, _, client = env([done("ok")])
    api3.post("/v1/chat", json={"text": "it was half"}, headers=AUTH)
    assert client.requests[0]["model"] == "m"


def test_only_the_turns_own_photos_are_images(env):
    api, *_ = env()
    ids = [upload(api, JPEG + bytes([i])).json()["id"] for i in range(5)]
    for i in range(4):
        api, *_ = env([done("ok")])
        api.post("/v1/chat", json={"text": f"photo {i}", "photos": ids[i:i + 1]}, headers=AUTH)
    api, _, _, _, client = env([done("ok")])
    api.post("/v1/chat", json={"text": "and this", "photos": [ids[4]]}, headers=AUTH)
    seen = [base64.b64decode(d) for d in images(client.requests[0])]
    assert seen == [JPEG + bytes([4])]  # the earlier ones are [Photo id] lines


def test_coach_reads_what_the_smart_model_saw(env):
    """Coach's photo turn: the smart model looks at the photo in one small call, and Coach, on the everyday model,
    gets what it saw in the message instead of the image. The chat shows only what the user wrote."""
    api, *_ = env()
    photo = upload(api).json()["id"]
    api, _, _, _, client = env([done("Pasta al pesto, about 100 g dry, on a 26 cm plate."), done("Pasta, 560 kcal.")])
    body = api.post("/v1/food/log", json={"text": "dinner", "photos": [photo]}, headers=AUTH).json()
    look, coach = client.requests
    assert look["model"] == "smart" and "photos for Aide" in look["system"] and "tools" not in look
    assert base64.b64decode(images(look)[0]) == JPEG
    assert coach["model"] == "m" and images(coach) == []
    said = coach["messages"][-1]["content"][0]["text"]
    assert f"[Photo {photo}]" in said and "[What the photos show" in said and "26 cm plate" in said
    shown = api.get(f"/v1/history?conversation_id={body['conversation_id']}", headers=AUTH).json()["messages"][0]
    assert shown["text"] == "dinner" and shown["photos"] == [photo]


def test_the_photo_reader_reads_for_coach_and_sonnet_steps_in_when_it_fails(env):
    api, *_ = env()
    photo = upload(api).json()["id"]
    api, agent, _, _, client = env([done("Pasta, 560 kcal."), done("Pasta al pesto, 100 g dry."), done("Pasta again.")])
    asked = []

    async def reader(system, images, text, max_tokens):
        asked.append((system, images, text))
        return "Pasta al pesto: 90 g dry, judged from the plate"
    agent.reader = reader
    api.post("/v1/food/log", json={"text": "dinner", "photos": [photo]}, headers=AUTH)
    [(system, images, text)] = asked
    assert "photos for Aide" in system and images == [(JPEG, "image/jpeg")] and f"[Photo {photo}]" in text
    [coach] = client.requests
    assert coach["model"] == "m" and "90 g dry, judged" in coach["messages"][-1]["content"][0]["text"]

    async def broken(*_):
        raise httpx.ConnectError("down")
    agent.reader = broken
    api.post("/v1/food/log", json={"text": "and again", "photos": [photo]}, headers=AUTH)
    look, coach = client.requests[1:]
    assert look["model"] == "smart" and "100 g dry" in coach["messages"][-1]["content"][0]["text"]


def test_the_photo_reader_sees_a_whole_days_meals(env):
    """15 photos at once on the Food log: the reader sees every one, in order, with room to write each."""
    api, *_ = env()
    ids = [upload(api, JPEG + bytes([i])).json()["id"] for i in range(15)]
    api, agent, _, _, client = env([done("Logged them.")])
    asked = []

    async def reader(system, images, text, max_tokens):
        asked.append((system, images, text, max_tokens))
        return "\n".join(f"{p}: pasta" for p in ids)
    agent.reader = reader
    assert api.post("/v1/food/log", json={"photos": ids}, headers=AUTH).status_code == 200
    [(system, images, text, max_tokens)] = asked
    assert [data for data, _ in images] == [JPEG + bytes([i]) for i in range(15)]
    assert [line for line in text.splitlines() if line.startswith("[Photo")] == [f"[Photo {p}]" for p in ids]
    assert "Several photos" in system and max_tokens == 1500 + 14 * 500


async def test_the_photo_reader_asks_openrouter_with_the_images():
    from aide.reader import PhotoReader
    sent = []

    def answer(request):
        sent.append(request)
        return httpx.Response(200, json={"choices": [{"message": {"content": " Pasta: 90 g dry "}}],
                                         "usage": {"prompt_tokens": 1300, "completion_tokens": 40, "cost": 0.0013}})
    read = PhotoReader("k", "google/gemini-test", httpx.AsyncClient(transport=httpx.MockTransport(answer)))
    assert await read("Look.", [(JPEG, "image/jpeg")], "dinner", 1500) == "Pasta: 90 g dry"
    body = json.loads(sent[0].content)
    assert body["model"] == "google/gemini-test" and body["max_tokens"] == 1500
    system, user = body["messages"]
    assert system == {"role": "system", "content": "Look."}
    assert user["content"][0]["image_url"]["url"] == "data:image/jpeg;base64," + base64.b64encode(JPEG).decode()
    assert user["content"][1] == {"type": "text", "text": "dinner"}
    assert sent[0].headers["authorization"] == "Bearer k"


def test_unknown_or_too_many_photos_are_400(env):
    api, *_ = env()
    assert api.post("/v1/chat", json={"text": "hi", "photos": ["p_0000000000000000"]}, headers=AUTH).status_code == 400
    ids = [upload(api).json()["id"] for _ in range(21)]
    assert api.post("/v1/chat", json={"photos": ids}, headers=AUTH).status_code == 400  # 20 at most
    assert api.post("/v1/chat", json={"text": "  "}, headers=AUTH).status_code == 400


def test_food_log_goes_to_coachs_food_chat(env):
    api, agent, food, *_ = env()
    photo = upload(api).json()["id"]
    yesterday = food.today() - timedelta(days=1)
    api, *_ = env([done("A margherita pizza, whole."), log_meal(name="Pizza", items=[PIZZA], photo_id=photo,
                        eaten_at=f"{yesterday}T20:00"), done("Pizza, about 900 kcal.")])
    body = api.post("/v1/food/log", json={"photos": [photo], "date": yesterday.isoformat()}, headers=AUTH).json()
    assert body["reply"] == "Pizza, about 900 kcal." and body["meals"][0]["name"] == "Pizza"
    chat = agent.db.app_conversation(body["conversation_id"])
    assert chat["agent"] == "coach" and chat["title"] == "Food log"
    said = api.get(f"/v1/history?conversation_id={body['conversation_id']}", headers=AUTH).json()["messages"][0]
    assert "I ate this on" in said["text"] and said["photos"] == [photo]
    # The next log goes to the same chat; a deleted one is made again.
    api, *_ = env([done("What was it?")])
    again = api.post("/v1/food/log", json={"text": "a snack"}, headers=AUTH).json()
    assert again["conversation_id"] == body["conversation_id"] and again["meals"] == []
    agent.delete_conversation(CONVERSATION, body["conversation_id"])
    api, *_ = env([done("ok")])
    remade = api.post("/v1/food/log", json={"text": "a snack"}, headers=AUTH).json()["conversation_id"]
    assert remade != body["conversation_id"]
    # A new day, a new chat; the day before's keeps its date in the title.
    today = food.today()
    food.today = lambda: today + timedelta(days=1)
    api, *_ = env([done("ok")])
    tomorrow = api.post("/v1/food/log", json={"text": "breakfast"}, headers=AUTH).json()["conversation_id"]
    assert tomorrow != remade and agent.db.app_conversation(tomorrow)["title"] == "Food log"
    assert agent.db.app_conversation(remade)["title"] == f"Food log, {today:%a %-d %b}"
    assert api.post("/v1/food/log", json={}, headers=AUTH).status_code == 400


def test_a_meal_logged_from_a_past_day_lands_on_it(env):
    """The app on yesterday's Food page: the meal goes on yesterday even when Coach names today or no time."""
    api, _, food, *_ = env()
    yesterday = food.today() - timedelta(days=1)
    api, *_ = env([log_meal(name="Pizza", items=[PIZZA], eaten_at=f"{food.today()}T20:30"), done("Pizza.")])
    body = api.post("/v1/food/log", json={"text": "pizza", "date": yesterday.isoformat()}, headers=AUTH).json()
    pizza = food.get(body["meals"][0]["id"])
    at = datetime.fromisoformat(pizza["eaten_at"]).astimezone(ROME)
    assert at.date() == yesterday and (at.hour, at.minute) == (20, 30)
    api, *_ = env([log_meal(name="Rice", items=[RICE]), done("Rice.")])
    body = api.post("/v1/food/log", json={"text": "rice", "date": yesterday.isoformat()}, headers=AUTH).json()
    assert food.local_day(food.get(body["meals"][0]["id"])) == yesterday
    # Today (or no date): eaten_at as Coach gave it.
    api, *_ = env([log_meal(name="Espresso", items=[ESPRESSO], eaten_at=f"{yesterday}T08:00"), done("Espresso.")])
    body = api.post("/v1/food/log", json={"text": "espresso", "date": food.today().isoformat()}, headers=AUTH).json()
    assert food.local_day(food.get(body["meals"][0]["id"])) == yesterday


def test_barcodes_the_app_read_go_to_coach(env):
    api, agent, *_ = env()
    photo = upload(api).json()["id"]
    api, *_ = env([done("A packet of biscuits."), done("Logged.")])
    body = api.post("/v1/food/log", json={"photos": [photo], "barcodes": ["8001505005707", "8001505005707", "x1"]},
                    headers=AUTH).json()
    said = api.get(f"/v1/history?conversation_id={body['conversation_id']}", headers=AUTH).json()["messages"][0]
    assert "Barcodes the app read in the photos: 8001505005707. find_food" in said["text"]
    assert api.post("/v1/food/log", json={"photos": [photo], "barcodes": ["1"] * 21}, headers=AUTH).status_code == 400


def test_food_endpoints(env):
    api, _, food, *_ = env()
    today = food.today()
    noon = datetime.combine(today, time(4, 1), ROME)  # early in the food day (from 04:00): always in the past
    lunch = food.add("Salad", 420, 18, 30, 25, noon)
    food.add("Toast", 300, 10, 40, 10, noon - timedelta(days=2))
    body = api.get("/v1/food", headers=AUTH).json()
    assert body["date"] == today.isoformat()
    assert body["totals"] == {"calories": 420, "protein_g": 18, "carbs_g": 30, "fat_g": 25, "water_ml": 0,
                              "caffeine_mg": 0}
    assert body["goals"] == {"calories": None, "protein_g": None, "carbs_g": None, "fat_g": None}
    assert body["meals"][0]["eaten_at"] == noon.isoformat() and body["meals"][0]["photo"] is None

    days = api.get("/v1/food/days", headers=AUTH).json()["days"]
    assert len(days) == 7 and days[-1]["date"] == today.isoformat() and days[-1]["meals"] == 1
    assert days[-3]["totals"]["calories"] == 300 and days[-2]["meals"] == 0

    r = api.patch(f"/v1/food/meals/{lunch['id']}", json={"calories": 515, "notes": "with dressing"}, headers=AUTH)
    assert r.json()["calories"] == 520 and r.json()["notes"] == "with dressing"
    assert api.patch("/v1/food/meals/999", json={"calories": 1}, headers=AUTH).status_code == 404
    assert api.patch(f"/v1/food/meals/{lunch['id']}", json={"calories": -5}, headers=AUTH).status_code == 400

    goals = api.put("/v1/food/goals", json={"calories": 2400, "protein_g": 140}, headers=AUTH).json()
    assert goals == {"calories": 2400, "protein_g": 140, "carbs_g": None, "fat_g": None}
    assert api.get("/v1/food/goals", headers=AUTH).json() == goals

    assert api.delete(f"/v1/food/meals/{lunch['id']}", headers=AUTH).json() == {"ok": True}
    assert api.delete(f"/v1/food/meals/{lunch['id']}", headers=AUTH).status_code == 404


async def test_tools_correct_list_and_queue_a_delete(env):
    _, agent, food, *_ = env([call("update_meal", meal_id=1, items=[RICE]), done("Fixed."),
                              call("set_food_goals", protein_g=140), done("Set."),
                              call("delete_meal", meal_id=1), done("Queued.")])
    food.add("Rice", 650, 12, 100, 4)
    turn = await agent.respond(CONVERSATION, "it was half")
    assert food.get(1)["calories"] == 330 and turn.attachments[0]["meals"][0]["carbs_g"] == 50
    await agent.respond(CONVERSATION, "aim for 140 g protein")
    assert food.goals()["protein_g"] == 140
    await agent.respond(CONVERSATION, "delete the rice")
    assert food.get(1) is not None and agent.pending(CONVERSATION) == ["Delete meal 'Rice' (" +
                                                                       f"{datetime.fromisoformat(food.get(1)['eaten_at']).astimezone(ROME):%a %d %b %H:%M}, 330 kcal)"]


async def test_drinks_carry_water_and_caffeine_and_every_change_asks_the_phone_to_sync(env):
    api, agent, food, *_ = env([log_meal(name="Espresso and 1 L water", items=[{**ESPRESSO, "kind": "drink"}],
                                         plain_water_ml=1000, caffeine_mg=65), done("Logged.")])
    synced = []
    food.on_change.append(lambda: synced.append(1))
    turn = await agent.respond(CONVERSATION, "an espresso and 1 L of water")
    [meal] = turn.attachments[0]["meals"]
    assert (meal["calories"], meal["water_ml"], meal["caffeine_mg"]) == (10, 1029, 65) and synced == [1]
    assert api.get("/v1/food", headers=AUTH).json()["totals"]["water_ml"] == 1029
    r = api.patch(f"/v1/food/meals/{meal['id']}", json={"water_ml": 530}, headers=AUTH)
    assert r.json()["water_ml"] == 530 and synced == [1, 1]
    old = food.add("Tea", 0, 0, 0, 0, datetime.now(ROME) - timedelta(days=3), caffeine_mg=40)
    meals = api.get(f"/v1/food/meals?from={food.today() - timedelta(days=3)}", headers=AUTH).json()["meals"]
    assert [m["name"] for m in meals] == ["Tea", "Espresso and 1 L water"] and meals[0]["caffeine_mg"] == 40
    assert api.get("/v1/food/meals?from=2026-01-01&to=2026-12-31", headers=AUTH).status_code == 400
    food.delete(old["id"])
    assert len(synced) == 4


def test_a_meal_in_the_future_is_refused(env):
    _, _, food, *_ = env()
    with pytest.raises(ValueError):
        food.add("Dinner", 500, 20, 50, 20, datetime.now(ROME) + timedelta(hours=3))


def test_backup_copies_only_new_photos(tmp_path):
    src, dst = tmp_path / "photos", tmp_path / "backup"
    store = PhotoStore(src)
    store.save(JPEG, "image/jpeg")
    assert mirror_photos(src, dst) == 1
    store.save(JPEG, "image/png")
    assert mirror_photos(src, dst) == 1 and len(list(dst.iterdir())) == 2
    assert mirror_photos(tmp_path / "none", dst) == 0


def test_a_food_day_runs_from_four_to_four_and_coach_is_told_after_midnight(monkeypatch):
    from aide import food as food_module
    from aide.foods import FoodDB
    from aide.nutrition import Nutrition
    from aide.tools.food import food_context
    db = Database(":memory:")
    food = FoodStore(db.conn, ROME)
    FoodDB(db.conn)  # its tables
    food.add("Carbonara", calories=1180, protein_g=35, carbs_g=88, fat_g=75, eaten_at="2026-11-18T20:30")
    snack = food.add("Ricotta", calories=260, protein_g=8, carbs_g=30, fat_g=12, eaten_at="2026-11-19T01:15")
    food.add("Breakfast", calories=420, protein_g=48, carbs_g=17, fat_g=19, eaten_at="2026-11-19T04:00")
    wed, thu = datetime(2026, 11, 18).date(), datetime(2026, 11, 19).date()
    assert [m["name"] for m in food.day(wed)] == ["Carbonara", "Ricotta"]
    assert [m["name"] for m in food.day(thu)] == ["Breakfast"] and food.local_day(snack) == wed
    assert food.at_on(wed, time(1, 15)) == datetime(2026, 11, 19, 1, 15, tzinfo=ROME)
    assert food.at_on(wed, time(13, 0)) == datetime(2026, 11, 18, 13, 0, tzinfo=ROME)

    class Clock(datetime):
        now_is = datetime(2026, 11, 19, 0, 59, tzinfo=ROME)

        @classmethod
        def now(cls, tz=None):
            return cls.now_is.astimezone(tz) if tz else cls.now_is
    monkeypatch.setattr(food_module, "datetime", Clock)
    nutrition = Nutrition(food)
    assert food.today() == wed
    late = food_context(food, nutrition, Clock.now_is)
    assert late.startswith("after midnight, still Wed 18 Nov for food")
    assert '"yesterday" Tue 17 Nov' in late and "food today: Wed 18 Nov so far: 1440" in late
    Clock.now_is = datetime(2026, 11, 19, 8, 0, tzinfo=ROME)
    assert food.today() == thu
    morning = food_context(food, nutrition, Clock.now_is)
    assert morning.startswith("food today: Thu 19 Nov so far: 420") and "after midnight" not in morning
    db.close()


def test_a_photo_in_a_chat_on_the_plan_goes_to_claude_code_as_an_image(env):
    from test_routines import FakePlan
    api, agent, _, _, client = env()
    agent.engine = FakePlan(reply="A supply curve.")
    photo = upload(api).json()["id"]
    cid = api.post("/v1/conversations", json={"agent": "professor"}, headers=AUTH).json()["id"]
    body = api.post("/v1/chat", json={"text": "what is this?", "photos": [photo], "conversation_id": cid},
                    headers=AUTH).json()
    assert body["reply"] == "A supply curve." and client.requests == []  # nothing on OpenRouter
    run = agent.engine.runs[0]
    assert run["images"] == 1 and f"[Photo {photo}]" in run["prompt"] and run["fast"] is False
