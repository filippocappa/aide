import json
from datetime import datetime, timedelta

import pytest
from fastapi.testclient import TestClient

from aide.agent import Agent
from aide.db import Database
from aide.icloud import CalEvent
from aide.mailfinds import MailFinds, delivery_tools
from aide.plans import PlanStore
from aide.reminders import ReminderStore
from aide.tools import ToolRegistry
from aide.channels.api import create_app

from test_drafts import AUTH, NOW, ROME, TOKEN, Gmail, Model, message

TOMORROW = (NOW + timedelta(days=1)).replace(hour=8, minute=5, second=0, microsecond=0)
LATER = (NOW + timedelta(days=9)).replace(hour=20, minute=30, second=0, microsecond=0)


class Calendar:
    def __init__(self, events=()):
        self.found, self.made = list(events), []

    def calendars(self):
        return ["Personal", "Work"]

    def events(self, start, end):
        return [e for e in self.found if start <= e.start < end]


class Home:
    """What MailFinds needs of the agent: Aide's home chat and posting there."""

    def __init__(self):
        self.posts = []

    def home_chat(self):
        return "c_home"

    async def post(self, conversation, note, text, attachments=None, record=True, by=None):
        self.posts.append({"note": note, "text": text, "attachments": attachments or [], "by": by})


class Push:
    def __init__(self):
        self.sent = []

    async def send_message(self, conversation, title, body, routine=None, quiet=False):
        self.sent.append(body)
        return True


@pytest.fixture
def db():
    d = Database(":memory:")
    yield d
    d.close()


def finds(db, gmail, *answers, events=()):
    cal = Calendar(events)
    f = MailFinds(db.conn, ROME, gmail, Model(*answers), "fast", PlanStore(db.conn, ROME, cal))
    f.agent, f.push = Home(), Push()
    return f


def train(start=TOMORROW, **more):
    return json.dumps({"kind": "event", "what": "train", "title": "Train Torino → Milano (FR 9512)",
                       "start": start.strftime("%Y-%m-%dT%H:%M"), "end": (start + timedelta(hours=1)).strftime(
                           "%Y-%m-%dT%H:%M"), "location": "Torino Porta Nuova", "notes": "Coach 5, seat 12A",
                       "ref": "PNR ABC123", "cancelled": False, **more})


async def test_only_likely_mail_is_read_and_each_once(db):
    gmail = Gmail([message("m1", "t1", "Giulia <g@x.it>", "Sabato?", "ci vediamo sabato?"),
                   message("m2", "t2", "Trenitalia <noreply@trenitalia.it>", "Il tuo biglietto", "Biglietto FR 9512")])
    f = finds(db, gmail, train())
    assert await f.scan() == {"event": 1}
    assert len(f.client.requests) == 1  # Giulia's mail never reached the model
    assert "Biglietto FR 9512" in f.client.requests[0]["messages"][0]["content"]
    assert await f.scan() == {}  # nothing read twice
    assert len(f.client.requests) == 1


async def test_a_ticket_is_proposed_in_the_home_chat_and_pushed_when_soon(db):
    f = finds(db, Gmail([message("m2", "t2", "Trenitalia <noreply@trenitalia.it>", "Il tuo biglietto", "…")]),
              train())
    await f.scan()
    [post] = f.agent.posts
    assert post["text"].startswith("Found in your mail: Train Torino → Milano (FR 9512)")
    assert "Add it to the calendar?" in post["text"]
    [event] = post["attachments"][0]["events"]
    assert event["change"] == "proposed" and event["calendar"] == "Personal"
    assert event["location"] == "Torino Porta Nuova" and "seat 12A" in event["notes"]
    assert f.push.sent == [post["text"]]


async def test_a_booking_far_off_is_not_pushed(db):
    f = finds(db, Gmail([]))
    plan = await f.event(json.loads(train(LATER)), "m1", "TheFork")
    assert plan is not None and f.agent.posts and not f.push.sent


async def test_one_already_in_the_calendar_or_past_is_left_alone(db):
    there = CalEvent("u1", "Personal", "Treno Milano", TOMORROW.replace(tzinfo=ROME),
                     (TOMORROW + timedelta(hours=1)).replace(tzinfo=ROME))
    f = finds(db, Gmail([]), events=[there])
    assert await f.event(json.loads(train()), "m1", "Trenitalia") is None
    assert await f.event(json.loads(train(NOW - timedelta(days=1))), "m2", "Trenitalia") is None
    assert f.agent.posts == []


async def test_a_change_drops_the_old_proposal_and_a_cancellation_says_so(db):
    f = finds(db, Gmail([]))
    first = await f.event(json.loads(train(LATER)), "m1", "Trenitalia")
    assert await f.event(json.loads(train(LATER)), "m1b", "Trenitalia") is None  # the same again: nothing new
    moved = await f.event(json.loads(train(LATER + timedelta(hours=2))), "m2", "Trenitalia")
    assert f.plans.get(first["public_id"])["items"][0]["status"] == "dropped"
    assert "has changed" in f.agent.posts[-1]["text"]
    await f.event(json.loads(train(LATER + timedelta(hours=2), cancelled=True)), "m3", "Trenitalia")
    assert f.plans.get(moved["public_id"])["items"][0]["status"] == "dropped"
    assert "was cancelled, so I took it off the card" in f.agent.posts[-1]["text"]


def parcel(**more):
    return {"kind": "parcel", "merchant": "Amazon", "title": "USB-C cable", "order_ref": "405-1", "carrier": None,
            "tracking": None, "url": None, "status": "ordered", "expected": None, "note": None, **more}


async def test_a_parcel_is_followed_through_its_mails(db):
    f = finds(db, Gmail([]))
    today = NOW.date().isoformat()
    await f.parcel(parcel(expected=(NOW.date() + timedelta(days=3)).isoformat()), "m1")
    assert f.today(NOW.date()) == []
    await f.parcel(parcel(status="shipped", carrier="BRT", tracking="BRT99", expected=today,
                          url="javascript:alert(1)"), "m2")
    [d] = f.shown()
    assert (d["status"], d["carrier"], d["expected"], d["url"]) == ("shipped", "BRT", today, None)
    assert [x["id"] for x in f.today(NOW.date())] == [d["id"]]
    # by its tracking number, without the order's
    await f.parcel(parcel(order_ref=None, tracking="BRT99", status="ready_for_pickup",
                          note="InPost locker Via Roma 12, code 4411"), "m3")
    assert "waiting to be picked up: InPost locker" in f.agent.posts[-1]["text"]
    assert f.agent.posts[-1]["attachments"][0]["type"] == "deliveries"
    await f.parcel(parcel(status="delivered"), "m4")
    await f.parcel(parcel(status="shipped"), "m5")  # late news doesn't undo delivered
    [d] = f.shown()
    assert d["status"] == "delivered" and d["delivered_at"] and d["note"] is None
    assert f.today(NOW.date()) == []
    assert len(f.agent.posts) == 1


async def test_a_cancelled_order_never_listed_is_not_added(db):
    f = finds(db, Gmail([]))
    assert await f.parcel(parcel(status="cancelled", note="Refund on its way"), "m1") is None
    assert await f.parcel(parcel(status="shipped", note="Thanks for shopping"), "m2") is not None
    assert f.shown()[0]["note"] is None


async def test_a_parcel_matches_aides_own_purchase(db):
    db.conn.execute("CREATE TABLE purchases (id INTEGER PRIMARY KEY, order_ref TEXT)")
    db.conn.execute("INSERT INTO purchases (id, order_ref) VALUES (7, '405-1')")
    f = finds(db, Gmail([]))
    d = await f.parcel(parcel(), "m1")
    assert d["purchase_id"] == 7


async def test_the_list_and_the_tap(db):
    f = finds(db, Gmail([]))
    d = await f.parcel(parcel(status="shipped"), "m1")
    f.update(d["id"], status="delivered")
    assert f.shown()[0]["status"] == "delivered"
    f.conn.execute("UPDATE deliveries SET updated_at = ?",
                   ((datetime.now() - timedelta(days=5)).astimezone().isoformat(),))
    assert f.shown() == []  # delivered days ago: off the list
    d2 = await f.parcel(parcel(order_ref="9", title="Lamp", status="shipped"), "m2")
    f.update(d2["id"], hidden=True)
    assert f.shown() == []
    with pytest.raises(ValueError):
        f.update(d2["id"], status="lost")


async def test_the_tool_lists_them_with_a_card(db):
    f = finds(db, Gmail([]))
    [tool] = delivery_tools(f)
    assert "No parcels" in await tool.handler()
    await f.parcel(parcel(status="shipped"), "m1")
    out = await tool.handler()
    assert "USB-C cable (Amazon): on its way" in out
    assert out.attachment["type"] == "deliveries" and out.attachment["deliveries"][0]["title"] == "USB-C cable"


def test_the_api(db):
    f = finds(db, Gmail([]))
    agent = Agent(Model(), db, ToolRegistry([]), model="fast")
    client = TestClient(create_app(agent, ReminderStore(db.conn), None, ROME, TOKEN, finds=f))
    assert client.get("/v1/deliveries", headers=AUTH).json() == {"deliveries": [], "enabled": True}
    db.conn.execute("INSERT INTO deliveries (created_at, updated_at, title, status) VALUES (?, ?, 'Lamp', 'shipped')",
                    (datetime.now().astimezone().isoformat(),) * 2)
    [d] = client.get("/v1/deliveries", headers=AUTH).json()["deliveries"]
    assert d["title"] == "Lamp" and d["status"] == "shipped"
    r = client.patch(f"/v1/deliveries/{d['id']}", headers=AUTH, json={"status": "delivered"})
    assert r.json()["status"] == "delivered"
    assert client.patch("/v1/deliveries/99", headers=AUTH, json={"hidden": True}).status_code == 404


def test_the_briefing_line():
    from aide.digest import to_text
    out = to_text(None, [{"type": "deliveries", "title": "Parcels today", "deliveries": [],
                          "lines": ["USB-C cable (Amazon): out for delivery today"]}], ROME)
    assert "**Parcels today**\n• USB-C cable (Amazon): out for delivery today" in out
