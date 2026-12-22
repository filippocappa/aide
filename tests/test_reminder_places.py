"""Location reminders (#56): a place to arrive at or leave, through the tools, the store and the sync."""

import sqlite3
from types import SimpleNamespace
from zoneinfo import ZoneInfo

import pytest
from fastapi.testclient import TestClient

from aide.agent import Agent
from aide.channels.api import create_app
from aide.db import Database
from aide.reminders import Place, ReminderStore
from aide.tools import ToolRegistry
from aide.tools.reminders import PlaceFinder, reminder_tools
from aide.undo import targets

ROME = ZoneInfo("Europe/Rome")
TOKEN = "secret-token"
AUTH = {"Authorization": f"Bearer {TOKEN}"}
HOME = "Via Roma 1, Torino"


class FakeMaps:
    def __init__(self):
        self.asked: list[tuple[str, object]] = []

    async def locate(self, query, near=None):
        self.asked.append((query, near))
        if "nowhere" in query:
            return None
        return {"name": "Campus Einaudi" if "Siena" in query else query, "lat": 45.07, "lon": 7.69}

    async def address_near(self, lat, lon):
        return "Piazza Castello 34, Torino"


@pytest.fixture
def setup():
    db = Database(":memory:")
    store = ReminderStore(db.conn)
    maps = FakeMaps()
    fix: list = [(45.06, 7.68)]

    async def here():
        return fix[0]
    places = PlaceFinder(HOME, maps.locate, here, maps.address_near)
    tools = ToolRegistry(reminder_tools(store, ROME, places))
    yield store, tools, maps, places, fix
    db.close()


async def test_when_i_get_home(setup):
    store, tools, maps, _, _ = setup
    out = await tools.call("create_reminder", {"title": "Water the plants", "place": "home"})
    rem = store.open()[0]
    assert rem.location == Place("Home", 45.07, 7.69, None, "arrive")
    assert rem.due_at is None and "Water the plants · when arriving at Home" in out and "no time" not in out
    assert out.attachment["reminders"][0]["location"] == {"name": "Home", "lat": 45.07, "lon": 7.69,
                                                          "radius_m": None, "proximity": "arrive"}
    await tools.call("create_reminder", {"title": "Bins", "place": "casa", "when": "leave"})
    assert maps.asked == [(HOME, None)]  # home looked up once, and not near the phone


async def test_a_place_from_memory_and_here(setup):
    store, tools, maps, _, _ = setup
    out = await tools.call("create_reminder", {"title": "Return the book", "place": "Lungo Dora Siena 100, Torino",
                                               "place_name": "Uni", "when": "leave", "radius_m": 200})
    assert "when leaving Uni" in out
    assert store.open()[0].location == Place("Uni", 45.07, 7.69, 200, "leave")
    assert maps.asked[-1] == ("Lungo Dora Siena 100, Torino", (45.06, 7.68))  # found near the phone
    await tools.call("create_reminder", {"title": "Coat", "place": "here", "when": "leave"})
    coat = next(r for r in store.open() if r.title == "Coat")
    assert coat.location == Place("Piazza Castello 34, Torino", 45.06, 7.68, None, "leave")


async def test_places_that_cant_be_found(setup):
    store, tools, _, places, fix = setup
    with pytest.raises(ValueError, match="couldn't find"):
        await tools.call("create_reminder", {"title": "x", "place": "nowhere at all"})
    fix[0] = None
    with pytest.raises(ValueError, match="isn't known"):
        await tools.call("create_reminder", {"title": "x", "place": "here"})
    with pytest.raises(ValueError, match="radius_m"):
        await tools.call("create_reminder", {"title": "x", "place": "home", "radius_m": 10})
    places.home = None
    with pytest.raises(ValueError, match="no home address"):
        await tools.call("create_reminder", {"title": "x", "place": "home"})
    places.locate = None
    with pytest.raises(ValueError, match="Google Maps"):
        await tools.call("create_reminder", {"title": "x", "place": "Via Po 1"})
    assert store.open() == []


async def test_changing_and_clearing_the_place(setup):
    store, tools, _, _, _ = setup
    await tools.call("create_reminder", {"title": "Milk", "place": "home"})
    rem = store.open()[0]
    await tools.call("update_reminder", {"reminder_id": rem.id, "when": "leave", "radius_m": 300})
    assert store.get(rem.id).location == Place("Home", 45.07, 7.69, 300, "leave")
    await tools.call("update_reminder", {"reminder_id": rem.id, "place": "Lungo Dora Siena 100", "place_name": "Uni"})
    assert store.get(rem.id).location == Place("Uni", 45.07, 7.69, None, "arrive")
    await tools.call("update_reminder", {"reminder_id": rem.id, "clear_place": True})
    assert store.get(rem.id).location is None
    with pytest.raises(ValueError, match="no place yet"):
        await tools.call("update_reminder", {"reminder_id": rem.id, "when": "leave"})


def test_the_place_goes_through_the_sync_both_ways():
    db = Database(":memory:")
    store = ReminderStore(db.conn)
    agent = Agent(SimpleNamespace(), db, ToolRegistry(reminder_tools(store, ROME)), model="m", delegate=False, tz=ROME)
    client = TestClient(create_app(agent, store, None, ROME, TOKEN))
    home = Place("Home", 45.07, 7.69, None, "arrive")
    rem = store.create("Plants", location=home)
    down = client.post("/v1/reminders/sync", json={"cursor": None, "changes": []}, headers=AUTH).json()
    assert down["reminders"][0]["location"] == home.to_dict()

    # Made in Apple Reminders with a place: it comes to the server.
    place = {"name": "Gym", "lat": 45.1, "lon": 7.7, "radius_m": 0, "proximity": "leave"}
    made = {"id": None, "apple_id": "apple-1", "title": "Shake", "location": place,
            "modified_at": "2030-01-01T10:00:00Z"}
    body = client.post("/v1/reminders/sync", json={"changes": [made]}, headers=AUTH).json()
    shake = next(r for r in body["reminders"] if r["title"] == "Shake")
    assert shake["location"] == {**place, "radius_m": None}  # 0 is the system's radius, as in EventKit

    # An app from before places sends no location: the place stays. null takes it off.
    old = {"id": rem.id, "apple_id": "apple-2", "title": "Plants!", "modified_at": "2030-01-01T10:01:00Z"}
    client.post("/v1/reminders/sync", json={"changes": [old]}, headers=AUTH)
    assert store.get(rem.id).location == home and store.get(rem.id).title == "Plants!"
    cleared = {**old, "location": None, "modified_at": "2030-01-01T10:02:00Z"}
    client.post("/v1/reminders/sync", json={"changes": [cleared]}, headers=AUTH)
    assert store.get(rem.id).location is None

    bad = {**made, "apple_id": "apple-3", "location": {**place, "proximity": "near"}}
    assert client.post("/v1/reminders/sync", json={"changes": [bad]}, headers=AUTH).status_code in (400, 422)
    db.close()


def test_an_older_database_gets_the_column(tmp_path):
    path = tmp_path / "old.db"
    conn = sqlite3.connect(path)
    conn.execute("CREATE TABLE reminders (id TEXT PRIMARY KEY, title TEXT NOT NULL, notes TEXT NOT NULL DEFAULT '', "
                 "due_at TEXT, completed INTEGER NOT NULL DEFAULT 0, apple_id TEXT UNIQUE, modified_at TEXT NOT NULL, "
                 "deleted INTEGER NOT NULL DEFAULT 0, notified INTEGER NOT NULL DEFAULT 0, seq INTEGER NOT NULL, "
                 "list TEXT)")
    conn.execute("INSERT INTO reminders (id, title, modified_at, seq) VALUES ('a', 'Old', '2026-10-01T10:00:00+00:00', 1)")
    conn.commit()
    conn.close()
    db = Database(str(path))
    store = ReminderStore(db.conn)
    assert store.get("a").location is None
    store.update("a", location=Place("Home", 45.0, 7.6))
    assert store.get("a").location.name == "Home"
    db.close()


async def test_undo_puts_the_place_back(setup):
    store, tools, _, _, _ = setup
    await tools.call("create_reminder", {"title": "Milk", "place": "home"})
    rem = store.open()[0]
    target = targets(store)["update_reminder"][0]
    before = {"title": "Milk", "notes": "", "due_at": None, "completed": 0, "list": None,
              "location": rem.location.to_text()}
    store.update(rem.id, location=None)
    target.restore({"id": rem.id}, before)
    assert store.get(rem.id).location == rem.location
