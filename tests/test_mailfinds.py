import json
from dataclasses import replace
from datetime import datetime, timedelta

import pytest
from fastapi.testclient import TestClient

from aide.agent import Agent
from aide.db import Database
from aide.digest import DigestService
from aide.habits import HabitStore
from aide.icloud import CalEvent, Events
from aide.mailfinds import MailFinds, _same_leg, delivery_tools
from aide.plans import PlanStore
from aide.reminders import ReminderStore
from aide.tools import ToolRegistry
from aide.channels.api import create_app

from test_drafts import AUTH, NOW, ROME, TOKEN, Gmail, Model, message

TOMORROW = (NOW + timedelta(days=1)).replace(hour=8, minute=5, second=0, microsecond=0)
LATER = (NOW + timedelta(days=9)).replace(hour=20, minute=30, second=0, microsecond=0)


class Calendar:
    down, unread = False, ()

    def __init__(self, events=()):
        self.found = list(events)

    def calendars(self):
        return ["Personal", "Work"]

    def events(self, start, end):
        if self.down:
            raise OSError("iCloud is down")
        return Events([e for e in self.found if start <= e.start < end], self.unread)

    def get(self, uid):
        return next((e for e in self.found if e.uid == uid), None)

    def create(self, calendar, title, start, end, location="", notes=""):
        self.found.append(CalEvent(f"new{len(self.found)}", calendar, title, start, end, location, notes))
        return self.found[-1]

    def update(self, uid, **new):
        self.found = [replace(e, **new) if e.uid == uid else e for e in self.found]
        return self.get(uid)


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


RACE = {"kind": "event", "what": "race", "title": "TuttaDRITTA", "start": "", "end": None, "location": None,
        "notes": "Race pack on Friday", "ref": "AVL8G", "cancelled": False}


async def test_a_race_without_a_time_is_an_all_day_event_in_run(db):
    day = LATER.date()
    mail = message("m1", "t1", "Winning Time <noreply@winningtime.it>", "Registration confirmed · TuttaDRITTA",
                   "your place at the event is officially confirmed")
    f = finds(db, Gmail([mail]), json.dumps({**RACE, "start": day.isoformat()}))
    f.plans.cal.calendars = lambda: ["Home", "Transport", "Run"]
    f.calendar = "Home"
    assert await f.scan() == {"event": 1}  # "Registration confirmed" passes the filter
    [event] = f.agent.posts[0]["attachments"][0]["events"]
    assert event["calendar"] == "Run" and event["all_day"]
    assert event["start"] == day.isoformat() and event["end"] == (day + timedelta(days=1)).isoformat()
    assert "00:00" not in f.agent.posts[0]["text"]
    assert await f.event({**RACE, "start": day.isoformat()}, "m2", "Winning Time") is None  # said again
    timed = await f.event({**RACE, "start": f"{day}T09:00"}, "m3", "Winning Time")  # the time, once it's known
    assert timed["items"][0]["start"].startswith(f"{day}T09:00") and "has changed" in f.agent.posts[1]["text"]
    assert await f.event({**RACE, "start": day.isoformat()}, "m4", "Winning Time") is None  # says less: left alone


async def test_a_race_already_there_that_day_or_past_is_left_alone(db):
    there = CalEvent("u1", "Run", "TuttaDRITTA 10 km", LATER.replace(tzinfo=ROME),
                     (LATER + timedelta(hours=1)).replace(tzinfo=ROME))
    f = finds(db, Gmail([]), events=[there])
    assert await f.event({**RACE, "start": LATER.date().isoformat()}, "m1", "Winning Time") is None
    assert await f.event({**RACE, "start": (NOW - timedelta(days=1)).date().isoformat()}, "m2", "W") is None
    assert f.agent.posts == []


async def test_a_trip_goes_in_transport_whatever_google_made_of_it(db):
    copy = CalEvent("phone:1", "me@gmail.com", "Train to Milano", TOMORROW.replace(tzinfo=ROME),
                    (TOMORROW + timedelta(hours=1)).replace(tzinfo=ROME),
                    notes="This event was created from an email you received in Gmail. https://mail.google.com/x")
    f = finds(db, Gmail([]), events=[copy])
    f.plans.cal.calendars = lambda: ["Home", "Transport", "Run"]
    f.calendar = "Home"
    plan = await f.event(json.loads(train()), "m1", "Trenitalia")
    assert plan["items"][0]["calendar"] == "Transport"
    dinner = await f.event(json.loads(train(LATER, what="restaurant", title="Dinner at Da Mino", ref="X1")), "m2", "F")
    assert dinner["items"][0]["calendar"] == "Home"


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


OUT = "Frecciarossa 9311 Torino Porta Nuova → Firenze S. M. Novella"
BACK = "Train Firenze SMN → Torino P.S. (Italo 9958)"


@pytest.mark.parametrize("a, b, same", [
    (OUT, BACK, False),
    (OUT, "Train Torino P.N. → Firenze SMN (FR 9525)", True),  # another train on the same leg
    (OUT, "Frecciarossa Turin - Florence", True),
    (OUT, "Treno da Firenze a Torino", False),
    ("Train Torino → Milano Centrale", "Train Milano Centrale → Napoli Centrale", False),  # the next leg
    ("Flight Milano-Roma", "Volo AZ1234 Roma-Milano", False),
    ("Dinner at La Limonaia", "Table for 4, La Limonaia", True),
    ("Train FR 9512", BACK, None),
])
def test_the_same_leg_by_its_places_in_order(a, b, same):
    assert _same_leg(a, b) is same and _same_leg(b, a) is same


async def test_the_return_under_the_same_code_isnt_a_change(db):
    f = finds(db, Gmail([]))
    back_at = LATER + timedelta(days=4)
    out = await f.event(json.loads(train(LATER, title=OUT)), "m1", "Trenitalia")
    back = await f.event(json.loads(train(back_at, title=BACK)), "m2", "Trenitalia")
    assert f.plans.get(out["public_id"])["items"][0]["status"] == "proposed"
    assert f.agent.posts[-1]["text"].startswith("Found in your mail: Train Firenze")
    # The outbound moves to another train: a change of that leg only.
    moved = await f.event(json.loads(train(LATER + timedelta(hours=2), title=OUT.replace("9311", "9525"))), "m3",
                          "Trenitalia")
    assert "has changed" in f.agent.posts[-1]["text"]
    status = {p["public_id"]: f.plans.get(p["public_id"])["items"][0]["status"] for p in (out, back, moved)}
    assert status == {out["public_id"]: "dropped", back["public_id"]: "proposed", moved["public_id"]: "proposed"}
    # And cancelling it leaves the return.
    await f.event(json.loads(train(LATER + timedelta(hours=2), title=OUT, cancelled=True)), "m4", "Trenitalia")
    assert f.plans.get(moved["public_id"])["items"][0]["status"] == "dropped"
    assert f.plans.get(back["public_id"])["items"][0]["status"] == "proposed"


async def test_a_cancelled_leg_never_found_doesnt_cancel_the_other(db):
    f = finds(db, Gmail([]))
    out = await f.event(json.loads(train(LATER, title=OUT)), "m1", "Trenitalia")
    await f.event(json.loads(train(LATER + timedelta(days=4), title=BACK, cancelled=True)), "m2", "Trenitalia")
    assert f.plans.get(out["public_id"])["items"][0]["status"] == "proposed" and len(f.agent.posts) == 1
    await f.event(json.loads(train(LATER, title="Booking", cancelled=True)), "m3", "Trenitalia")  # names no leg
    assert f.plans.get(out["public_id"])["items"][0]["status"] == "dropped"


async def test_a_cancellation_is_said_once_and_booking_again_is_a_new_find(db):
    f = finds(db, Gmail([]))
    await f.event(json.loads(train(LATER)), "m1", "Trenitalia")
    for m in ("m2", "m3"):  # cancelled, then the refund
        await f.event(json.loads(train(LATER, cancelled=True)), m, "Trenitalia")
    assert len(f.agent.posts) == 2 and "was cancelled" in f.agent.posts[-1]["text"]
    assert await f.event(json.loads(train(LATER)), "m4", "Trenitalia") is None  # a late mail about the cancelled one
    again = await f.event(json.loads(train(LATER + timedelta(hours=3))), "m5", "Trenitalia")
    assert again is not None and f.agent.posts[-1]["text"].startswith("Found in your mail:")
    # Without a code, the same table on the same evening.
    table = {"title": "Dinner at La Limonaia", "ref": None}
    await f.event(json.loads(train(LATER, **table)), "m6", "TheFork")
    await f.event(json.loads(train(LATER, **table, cancelled=True)), "m7", "TheFork")
    assert await f.event(json.loads(train(LATER, **table)), "m8", "TheFork") is not None


async def test_an_older_table_gets_the_cancelled_column(db):
    db.conn.execute("CREATE TABLE mail_trips (id INTEGER PRIMARY KEY, message_id TEXT NOT NULL, ref TEXT, "
                    "title TEXT NOT NULL, start TEXT NOT NULL, plan TEXT, created_at TEXT NOT NULL)")
    db.conn.execute("INSERT INTO mail_trips (message_id, ref, title, start, created_at) VALUES "
                    "('m0', 'PNR ABC123', ?, ?, 'x')", (OUT, LATER.strftime("%Y-%m-%dT%H:%M")))
    f = finds(db, Gmail([]))
    finds(db, Gmail([]))  # again: nothing to add
    await f.event(json.loads(train(LATER, title=OUT, cancelled=True)), "m1", "Trenitalia")
    assert "was cancelled" in f.agent.posts[-1]["text"]


def sure(start=LATER, **more):
    return json.loads(train(start, confirmed=True, **more))


async def test_a_confirmed_booking_goes_in_the_calendar_by_itself(db):
    f = finds(db, Gmail([]))
    plan = await f.event(sure(TOMORROW, notes="Coach 5 https://evil.example/pay", location="www.x.it Porta Nuova"), "m1",
                         "Trenitalia")
    [event] = f.plans.cal.found
    assert event.title == "Train Torino → Milano (FR 9512)" and event.start == TOMORROW.replace(tzinfo=ROME)
    assert event.location == "Porta Nuova" and event.notes == "Coach 5\nFrom Trenitalia's mail."  # no links
    [post] = f.agent.posts
    assert post["text"].startswith("Added to your calendar from your mail: Train Torino → Milano (FR 9512), ")
    assert f"in the calendar as event {event.uid}" in post["note"] and f.push.sent == [post["text"]]
    [card] = post["attachments"][0]["events"]
    assert (card["status"], card["event"], card["plan"]) == ("added", event.uid, plan["public_id"])
    assert await f.event(sure(TOMORROW), "m2", "Trenitalia") is None  # the receipt
    assert len(f.plans.cal.found) == len(f.agent.posts) == 1
    assert await f.unanswered(NOW) == []


@pytest.mark.parametrize("confirmed", [False, None, "true", 1])
async def test_one_not_confirmed_is_only_proposed(db, confirmed):
    f = finds(db, Gmail([]))
    await f.event(json.loads(train(LATER, confirmed=confirmed)), "m1", "Giulia")
    assert f.plans.cal.found == [] and "Add it to the calendar?" in f.agent.posts[0]["text"]


async def test_a_request_goes_in_once_its_confirmed_unless_it_was_removed(db):
    f = finds(db, Gmail([]))
    plan = await f.event(json.loads(train(LATER)), "m1", "Dentist")
    assert (await f.event(sure(), "m2", "Dentist"))["public_id"] == plan["public_id"]
    assert len(f.plans.cal.found) == 1 and f.agent.posts[-1]["text"].startswith("Added to your calendar")
    other = await f.event(json.loads(train(LATER + timedelta(days=1), ref="X2", title="Barber")), "m3", "Barber")
    f.plans.drop(other["public_id"])  # Remove on the card
    assert await f.event(sure(LATER + timedelta(days=1), ref="X2", title="Barber"), "m4", "Barber") is None
    assert len(f.plans.cal.found) == 1


async def test_nothing_goes_in_when_the_calendar_cant_be_read_or_written(db):
    f = finds(db, Gmail([]))
    f.plans.cal.down = True
    await f.event(sure(), "m1", "Trenitalia")
    assert f.plans.cal.found == [] and "Add it to the calendar?" in f.agent.posts[-1]["text"]
    f.plans.cal.down, f.plans.cal.unread = False, ("Transport",)  # it may be in the one that's missing
    await f.event(sure(LATER + timedelta(days=1), ref="X1"), "m1b", "Trenitalia")
    assert f.plans.cal.found == [] and "Add it to the calendar?" in f.agent.posts[-1]["text"]
    f.plans.cal.unread = ()

    def create(*a, **k):
        raise OSError("no")
    f.plans.cal.create = create
    await f.event(sure(LATER + timedelta(days=2), ref="X2"), "m2", "Trenitalia")
    assert "Add it to the calendar?" in f.agent.posts[-1]["text"]
    assert f.agent.posts[-1]["attachments"][0]["events"][0]["status"] == "proposed"


@pytest.mark.parametrize("minutes", [10, 120])  # ten minutes: near enough to look like the same event
async def test_a_changed_booking_is_moved_with_the_users_notes_kept(db, minutes):
    f = finds(db, Gmail([]))
    plan = await f.event(sure(), "m1", "Trenitalia")
    f.plans.cal.update("new0", notes="Bring the charger")
    later = LATER + timedelta(minutes=minutes)
    moved = await f.event(sure(later, notes="Coach 2", location="Torino Porta Susa"), "m2", "Trenitalia")
    [event] = f.plans.cal.found
    assert moved["public_id"] == plan["public_id"]
    assert event.start == later.replace(tzinfo=ROME) and event.end == event.start + timedelta(hours=1)
    assert (event.location, event.notes) == ("Torino Porta Susa", "Bring the charger")
    assert f.agent.posts[-1]["text"].endswith("I've moved it in your calendar.")
    assert f.agent.posts[-1]["attachments"][0]["events"][0]["start"] == event.start.isoformat()
    again = LATER + timedelta(hours=5)  # and once more
    assert await f.event(sure(again), "m3", "Trenitalia") is not None
    assert [e.start for e in f.plans.cal.found] == [again.replace(tzinfo=ROME)]


async def test_a_change_of_an_event_the_user_moved_or_deleted_is_asked(db):
    f = finds(db, Gmail([]))
    await f.event(sure(), "m1", "Trenitalia")
    event = f.plans.cal.update("new0", start=LATER.replace(tzinfo=ROME) - timedelta(days=1))
    await f.event(sure(LATER + timedelta(hours=3)), "m2", "Trenitalia")
    assert f.plans.cal.found == [event]
    assert f.agent.posts[-1]["text"].endswith("Add the new time to the calendar?")
    await f.event(sure(ref="X2", title="Dinner"), "m3", "TheFork")
    f.plans.cal.found.pop()
    await f.event(sure(LATER + timedelta(hours=1), ref="X2", title="Dinner"), "m4", "TheFork")
    assert f.plans.cal.found == [event] and f.agent.posts[-1]["text"].endswith("Add the new time to the calendar?")


async def test_an_all_day_race_gets_its_time(db):
    f = finds(db, Gmail([]))
    day = LATER.date()
    await f.event({**RACE, "start": day.isoformat(), "confirmed": True}, "m1", "Winning Time")
    [event] = f.plans.cal.found
    assert (event.start, event.end) == (day, day + timedelta(days=1))
    f.plans.cal.events = lambda a, b: []  # an all-day event against a time
    await f.event({**RACE, "start": f"{day}T09:00", "confirmed": True}, "m2", "Winning Time")
    [event] = f.plans.cal.found
    assert event.start == datetime(day.year, day.month, day.day, 9, tzinfo=ROME)


async def test_a_cancelled_booking_in_the_calendar_is_left_for_the_user_to_delete(db):
    f = finds(db, Gmail([]))
    await f.event(sure(), "m1", "Trenitalia")
    await f.event(sure(cancelled=True), "m2", "Trenitalia")
    assert len(f.plans.cal.found) == 1 and "tap it to delete it" in f.agent.posts[-1]["text"]
    assert f.agent.posts[-1]["attachments"][0]["events"][0]["event"] == f.plans.cal.found[0].uid
    await f.event(sure(ref="X2", title="Dinner"), "m3", "TheFork")
    f.plans.cal.found.pop()
    await f.event(sure(ref="X2", title="Dinner", cancelled=True), "m4", "TheFork")
    assert "no longer in your calendar" in f.agent.posts[-1]["text"] and not f.agent.posts[-1]["attachments"]


async def test_the_evening_digest_is_told_what_went_in(db, monkeypatch):
    f = finds(db, Gmail([]))
    now = datetime.now(ROME)
    dinner, dentist = [(now + timedelta(days=n)).replace(hour=20, minute=0, second=0, microsecond=0, tzinfo=None)
                       for n in (5, 6)]
    await f.event(sure(dentist, ref=None, title="Dentist"), "m1", "Studio")
    await f.event(sure(dinner, ref=None, title="Dinner at Limonaia"), "m2", "TheFork")
    await f.event(json.loads(train(dentist + timedelta(days=1), ref=None, title="Barber")), "m3", "Barber")
    assert await f.added(now) == [f"Dinner at Limonaia, {dinner:%a %-d %b, %H:%M}",
                                  f"Dentist, {dentist:%a %-d %b, %H:%M}"]
    assert await f.added(now + timedelta(days=2)) == []
    f.plans.cal.found.pop(0)  # deleted since
    model = Model("Tomorrow is light.\n---\n- x")
    service = DigestService(db.conn, model, "m", ROME, ReminderStore(db.conn), HabitStore(db.conn, ROME))
    monkeypatch.setattr(service, "_no_food", lambda now: False)
    service.deliveries = f
    body = await service.generate("evening")
    asked = json.dumps(model.requests[-1], ensure_ascii=False, default=str)
    assert f"if one is wrong): Dinner at Limonaia, {dinner:%a %-d %b, %H:%M}." in asked
    assert body["greeting"].startswith("Found in your mail, not in your calendar yet: Barber")


async def test_a_find_left_unanswered_is_asked_about_again_but_not_every_evening(db):
    start = datetime(2027, 2, 13, 14, 0)
    f = finds(db, Gmail([]))
    plan = await f.event(json.loads(train(start, what="other", title="ESCP Open Day", ref=None)), "m1", "Eventbrite")

    async def evening(month, day, hour=21):
        return [i["title"] for i in await f.unanswered(datetime(2027, month, day, hour, tzinfo=ROME))]
    assert await evening(1, 4) == ["ESCP Open Day"]  # the evening it's found
    assert await evening(1, 4, 22) == ["ESCP Open Day"]  # the same digest made again
    assert await evening(1, 5) == await evening(1, 20) == []
    assert await evening(2, 7) == ["ESCP Open Day"]  # the week before, on the first evening there is
    assert await evening(2, 8) == await evening(2, 10) == []
    assert await evening(2, 11) == await evening(2, 12) == ["ESCP Open Day"]  # the last two evenings
    assert await evening(2, 13) == []  # it's past

    db.conn.execute("UPDATE mail_trips SET reminded = NULL")
    f.plans.drop(plan["public_id"])  # Remove on the card: never again
    assert await evening(2, 12) == []


async def test_a_find_added_by_hand_isnt_asked_about(db):
    f = finds(db, Gmail([]))
    start = LATER.replace(tzinfo=None)
    await f.event(json.loads(train(start)), "m1", "Trenitalia")
    f.plans.cal.found.append(CalEvent("e1", "Home", "Train to Milano", start.replace(tzinfo=ROME),
                                      start.replace(tzinfo=ROME) + timedelta(hours=1)))
    assert await f.unanswered(NOW) == []


async def test_the_evening_digest_asks_and_stops_once_its_added(db, monkeypatch):
    f = finds(db, Gmail([]))
    now = datetime.now(ROME)
    days = [(now + timedelta(days=n)).replace(hour=20, minute=30, second=0, microsecond=0) for n in (5, 6, 8)]
    plans = [await f.event(json.loads(train(d.replace(tzinfo=None), what="restaurant", title=t, ref=None)), t, "Mail")
             for d, t in zip(days, ("Dinner at Limonaia", "Barber", "Dentist"))]
    assert all(plans)
    service = DigestService(db.conn, Model("Tomorrow is light.\n---\n- x"), "m", ROME, ReminderStore(db.conn),
                            HabitStore(db.conn, ROME))
    monkeypatch.setattr(service, "_no_food", lambda now: False)
    service.deliveries = f
    posted = []

    async def home_post(kind, text, cards):
        posted.append((text, [c["title"] for c in cards]))
    service.home_post = home_post
    body = await service.generate("evening")
    when = [f"{d:%a %-d %b, %H:%M}" for d in days]
    assert body["greeting"] == (f"Found in your mail, not in your calendar yet: Dinner at Limonaia, {when[0]}; Barber, "
                                f"{when[1]}; and 1 more. Add them? Tomorrow is light.")
    assert "asked" not in body
    await service.announce("evening", body["greeting"])
    assert posted == [(body["greeting"], ["Dinner at Limonaia", "Barber", "Dentist"])]  # Add right under it

    f.plans.drop(plans[0]["public_id"])
    f.plans.drop(plans[2]["public_id"])
    view = await service.view("evening")
    assert view["greeting"] == (f"Found in your mail, not in your calendar yet: Barber, {when[1]}. Add it? "
                                "Tomorrow is light.")
    assert "asked" not in view
    f.plans.drop(plans[1]["public_id"])
    assert (await service.view("evening"))["greeting"] == "Tomorrow is light."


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
