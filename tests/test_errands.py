import asyncio
import json
import re

import pytest
from fastapi.testclient import TestClient

from aide.agent import CONVERSATION, Agent
from aide.agents import AGENTS, connectors
from aide.browser import Browser, BrowserError, site_of
from aide.channels.api import create_app
from aide.db import Database
from aide.errands import (ErrandRunner, ErrandStore, Phase, commit_reason, commits, errand_tools, parse_money,
                          picture_for, named_picture, placed, purchase_tools, _same_total)
from aide.photos import PhotoStore
from aide.reminders import ReminderStore
from aide.tools import ToolRegistry
from test_agents import AUTH, ROME, FakeClient, calls

CART = "https://www.amazon.it/cart"
CHECKOUT = "https://www.amazon.it/checkout"
THANKS = "https://www.amazon.it/thanks"

PAGES = {
    "https://www.amazon.it/s?k=cavo": ("Risultati", "Cavo USB-C Anker 2 m 9,99 €", {
        "1": {"text": "Cavo USB-C Anker 2 m, intrecciato, ricarica rapida 60 W, compatibile con iPhone 16"},
        "2": {"text": "Aggiungi al carrello", "goes": CART}}),
    CART: ("Carrello", "Subtotale 9,99 €", {"3": {"text": "Procedi all'ordine", "goes": CHECKOUT}}),
    CHECKOUT: ("Checkout", "Indirizzo: Via Roma 1, Torino. Totale ordine: 12,98 €", {
        "4": {"text": "Acquista ora", "goes": THANKS},
        "5": {"text": "Password", "sensitive": True},
        "6": {"text": "Codice promozionale", "submits": "Applica"}}),
    THANKS: ("Grazie", "Ordine 402-1234 effettuato. Totale 12,98 €. Arriva domani.", {}),
    "https://www.amazon.it/login": ("Accedi", "Accedi", {"7": {"text": "Email"}}),
}


class FakeBrowser:
    """The Browser's interface on scripted pages: each element can lead to another page."""

    def __init__(self, pages=PAGES):
        self.pages = {url: (title, text, dict(els)) for url, (title, text, els) in pages.items()}
        self.at: dict[str, str] = {}
        self._objects: dict[str, object] = {}
        self.clicked, self.typed, self.live_typed, self.taps = [], [], [], []
        self.pictures: dict[str, list[dict]] = {}  # a page's pictures by link
        self.acts: dict[str, dict] = {}
        self.product_pages: list[str] = []
        self.size_grids: dict[str, list[dict]] = {}  # a product page's sizes by address (none: no grid)
        self.scenes: dict[str, dict] = {}  # a page's scene by address (none: the live view sends none)
        self.notes, self.put_in, self.pressed = [], [], []

    def page(self, owner):
        return self._objects.get(owner) if owner in self.at else None

    def where(self, owner):
        return {"url": self.at[owner], "site": site_of(self.at[owner])} if owner in self.at else None

    def _here(self, owner):
        if owner not in self.at:
            raise BrowserError("No page is open: open_page first.")
        return self.pages[self.at[owner]]

    async def open(self, owner, url):
        self.at[owner] = url
        self._objects.setdefault(owner, object())
        return f"{self.pages[url][0]} — {url}"

    async def read(self, owner, everything=False):
        title, text, els = self._here(owner)
        return "\n".join([f"Page: {title} — {self.at[owner]}", text,
                          *(f"[{r}] button \"{e['text']}\"" for r, e in els.items())])

    async def find(self, owner, text):
        return "nothing"

    async def inspect(self, owner, ref):
        els = self._here(owner)[2]
        if ref not in els:
            raise BrowserError(f"There's no [{ref}] on the page now: read_page again.")
        e = els[ref]
        return {"tag": e.get("tag", "button"), "type": "", "text": e["text"], "sensitive": e.get("sensitive", False),
                "texts": e.get("texts", []),
                "submits": e.get("submits", ""), "hints": e.get("hints", ""), "submit_hints": "", "in_form": False}

    async def focused(self, owner):
        return {"submits": ""}

    def last_action(self, owner):
        return self.acts.get(owner)

    def narrate(self, owner, note):
        if note:
            self.notes.append(note)

    async def scene(self, owner):
        return self.scenes.get(self.at.get(owner))

    async def crop(self, owner, ref):
        return b"\xff\xd8 crop", {"x": 0.1, "y": 0.2, "width": 0.5, "height": 0.1}

    async def put(self, owner, ref, text):
        self.put_in.append((ref, text))

    async def press_ref(self, owner, ref, tick=None):
        self.pressed.append((ref, tick))

    async def click(self, owner, ref):
        e = self._here(owner)[2][ref]
        self.clicked.append(e["text"])
        self.acts[owner] = {"seq": len(self.clicked), "kind": "click", "x": 0.5, "y": 0.4, "label": e["text"]}
        if "goes" in e:
            self.at[owner] = e["goes"]
        return "Clicked."

    async def fill(self, owner, ref, text, submit=False):
        self.typed.append(text)
        return "Typed."

    async def choose(self, owner, ref, option, check=None):
        return "Chose."

    async def press(self, owner, key):
        return "Pressed."

    async def scroll(self, owner, direction):
        return "Scrolled."

    async def back(self, owner):
        return "Went back."

    async def screenshot(self, owner, sharp=False, whole=False):
        return b"\xff\xd8\xff fake jpeg"

    async def images(self, owner):
        self._here(owner)
        return self.pictures.get(self.at[owner], [])

    async def main_image(self, owner, url):
        self.product_pages.append(url)
        return f"https://img.test/{url.rsplit('/', 1)[-1]}.jpg"

    async def product(self, owner, url):
        self.product_pages.append(url)
        return {"image": f"https://img.test/{url.rsplit('/', 1)[-1]}.jpg", "sizes": self.size_grids.get(url, [])}

    async def text(self, owner):
        return self._here(owner)[1]

    async def close(self, owner):
        self.at.pop(owner, None)

    async def prune(self):
        pass

    async def stop(self):
        pass

    def sites(self):
        return [{"site": "amazon.it", "used_at": "2026-10-27T10:00:00+00:00", "open": False}]

    async def forget(self, site):
        return site == "amazon.it"

    async def screencast(self, owner, on_frame):
        on_frame("AAAA", 824, 1830)

        async def stop():
            pass
        return stop

    async def tap(self, owner, x, y):
        self.taps.append((x, y))

    async def wheel(self, owner, x, y, dy):
        pass

    async def type_text(self, owner, text):
        self.live_typed.append(text)

    async def key(self, owner, name):
        pass

    async def focus(self, owner):
        return {"field": "password", "label": "Password"}


@pytest.fixture
def env(tmp_path):
    db = Database(":memory:")
    store = ErrandStore(db.conn, ROME)
    browser = FakeBrowser()
    photos = PhotoStore(tmp_path / "photos")

    def make(script=()):
        model = FakeClient(script)
        runner = ErrandRunner(store, browser, model, "m", CONVERSATION, photos=photos, audit=db.audit)
        tools = [*errand_tools(runner, lambda: CONVERSATION), *purchase_tools(store, ROME)]
        agent = Agent(FakeClient([]), db, ToolRegistry(tools), model="m", tz=ROME, photos=photos)
        runner.agent = agent
        return runner, agent, model
    yield make, db, browser
    db.close()


async def next_phase(runner):
    """Run the next queued errand's phase, as the worker would."""
    e = runner.store.get(runner.queue.get_nowait())
    await runner._phase(e)
    return runner.store.get(e["id"])


ITEM = {"title": "Cavo USB-C Anker 2 m", "quantity": 1, "price": "9,99 €", "image": None}


def test_money_and_totals():
    assert parse_money("12,99 €") == (12.99, "EUR")
    assert parse_money("€1.234,50") == (1234.5, "EUR")
    assert parse_money("$5.00") == (5.0, "USD")
    assert parse_money("EUR 1.234") == (1234.0, "EUR")
    assert parse_money("gratis") == (None, None)
    assert _same_total("12,98 €", "Totale ordine: 12,98 €")
    assert _same_total("EUR 12.98", "Totale: 12,98 €")
    assert not _same_total("12,98 €", "Totale ordine: 14,50 €")


def test_commit_words():
    for text in ("Acquista ora", "Ordina", "Paga ora", "Invia", "Place your order", "Buy now", "Iscriviti",
                 "Conferma e paga", "Prenota", "Book now", "Cancel order", "Invia form", "Invia questionario"):
        assert commits(text), text
    for text in ("Aggiungi al carrello", "Procedi all'ordine", "Proceed to checkout", "Continua", "Cerca",
                 "Elimina", "Accedi", "Avanti Invia form", "Avanti  invia form", "Avanti Invia form e vai alla pagina seguente", "Libro: The Book of Tea, copertina flessibile, edizione 2024 tascabile"):
        assert not commits(text), text


def test_commit_reason_beyond_the_text():
    review = "https://shop.test/checkout/review"
    total = "Metodo di pagamento: Visa. Totale ordine: 30,00 €"
    assert commit_reason({"tag": "button", "text": "Acquista ora"}, "https://shop.test/p/1", "") == "its text"
    # An icon-only button the page calls place-order, anywhere.
    assert commit_reason({"tag": "button", "text": "", "hints": "btn place-order-cta"}, "https://shop.test/x", "")
    # On a checkout, a button that only says to go on, or nothing.
    for text in ("Procedi all'ordine", "Continua", "→", ""):
        assert commit_reason({"tag": "button", "text": text}, review, total), text
        assert commit_reason({"tag": "button", "text": text}, "https://shop.test/cart", "Subtotale 9,99 €") is None
    assert commit_reason({"tag": "a", "text": "Procedi"}, "https://shop.test/step2", total)  # the page says checkout
    # Not a quantity's + or a close button, nor a field or a product name.
    assert commit_reason({"tag": "button", "text": "+", "hints": "qty-increment"}, review, total) is None
    assert commit_reason({"tag": "input", "type": "text", "text": ""}, review, total) is None
    assert commit_reason({"tag": "a", "text": "Cavo USB-C Anker 2 m"}, review, total) is None
    assert placed("https://shop.test/order/thank-you", "") and placed("https://x.test/a", "Grazie per il tuo ordine!")
    assert not placed("https://shop.test/cart", "Carrello")


async def test_an_icon_only_pay_button_and_procedi_wait_for_confirm(env):
    make, db, browser = env
    review = "https://www.amazon.it/checkout/review"
    browser.pages[review] = ("Riepilogo", "Metodo di pagamento: Visa. Totale ordine: 12,98 €", {
        "8": {"text": "", "hints": "a-button-input submitOrderButtonId", "goes": THANKS},
        "9": {"text": "Procedi all'ordine", "goes": THANKS}})
    runner, _, _ = make([
        calls(("open_page", {"url": review})),
        calls(("click", {"ref": "8"})),  # refused
        calls(("click", {"ref": "9"})),  # refused
        calls(("open_page", {"url": "https://www.amazon.it/gp/buy/placeorder/handlers/display.html"})),  # refused
        calls(("ask_confirm", {"summary": "Order the cable", "ref": "9", "total": "12,98 €", "items": [ITEM],
                               "delivery": None, "address": None})),
    ])
    runner.start("A cable", "Cable", "amazon.it", CONVERSATION)
    e = await next_phase(runner)
    assert e["status"] == "waiting_confirm" and browser.clicked == []
    for i in (2, 3, 4):
        [r] = [r for r in runner.client.requests[i]["messages"][-1]["content"] if r["type"] == "tool_result"]
        assert r["is_error"], i
    assert db.pending_actions(CONVERSATION, runner_ttl())[0]["detail"]["button"] == "Procedi all'ordine"


async def test_an_order_page_after_an_unconfirmed_click_stops_the_errand(env):
    make, db, browser = env
    browser.pages["https://www.amazon.it/dp/B0X"] = ("Cavo", "Cavo 9,99 €", {"10": {"text": "Vai", "goes": THANKS}})
    runner, _, _ = make([
        calls(("open_page", {"url": "https://www.amazon.it/dp/B0X"})),
        calls(("click", {"ref": "10"})),
        calls(("finish", {"result": "All good", "ok": True})),
    ])
    runner.start("A cable", "Cable", "amazon.it", CONVERSATION)
    e = await next_phase(runner)
    assert browser.clicked == ["Vai"] and "without your Confirm" in e["result"]


async def test_an_order_waits_for_confirm_then_goes_through(env):
    make, db, browser = env
    runner, agent, _ = make([
        calls(("open_page", {"url": "https://www.amazon.it/s?k=cavo"})),
        calls(("click", {"ref": "2"})),
        calls(("click", {"ref": "3"})),
        calls(("click", {"ref": "4"})),  # refused: it buys
        calls(("ask_confirm", {"summary": "Order the Anker USB-C cable", "ref": "4", "total": "12,98 €",
                               "items": [ITEM], "delivery": "Domani", "address": "Via Roma 1, Torino"})),
        # After Confirm:
        calls(("click", {"ref": "4"})),
        calls(("record_order", {"total": "12,98 €", "items": [ITEM], "order_number": "402-1234",
                                "delivery": "Domani"})),
        calls(("finish", {"result": "Ordered: the Anker cable, 12,98 €, arriving tomorrow.", "ok": True})),
    ])
    e = runner.start("A USB-C cable, cheap, 2 m", "USB-C cable", "amazon.it", CONVERSATION)
    assert e["status"] == "queued" and e["site"] == "amazon.it"
    e = await next_phase(runner)
    assert e["status"] == "waiting_confirm"
    assert browser.clicked == ["Aggiungi al carrello", "Procedi all'ordine"]  # not "Acquista ora"
    refused = [r for r in runner.client.requests[4]["messages"][-1]["content"] if r["type"] == "tool_result"][0]
    assert refused["is_error"] and "ask_confirm" in refused["content"][0]["text"]

    # The Confirm is queued, with what the app shows.
    [action] = db.pending_actions(CONVERSATION, runner_ttl())
    assert action["tool"] == "errand_go" and action["summary"] == "Order the Anker USB-C cable (12,98 €)"
    assert action["detail"]["items"] == [ITEM] and action["detail"]["total"] == "12,98 €"
    assert action["detail"]["address"] == "Via Roma 1, Torino" and action["detail"]["screenshot"].startswith("p_")
    assert action["detail"]["button"] == "Acquista ora" and action["detail"]["site"] == "amazon.it"
    assert action["detail"]["rest"] is False and action["detail"]["guessed"] == []  # money: one Confirm each

    # Confirm only schedules the next phase: no browser step under the agent's lock.
    result = await agent.confirm(CONVERSATION)
    assert "Aide is doing it now" in result
    assert browser.clicked == ["Aggiungi al carrello", "Procedi all'ordine"]
    e = await next_phase(runner)
    assert e["status"] == "done" and e["result"].startswith("Ordered")
    assert browser.clicked[-1] == "Acquista ora"
    assert "The user confirmed" in prompt_of(runner.client.requests[5])

    [p] = runner.store.purchases()
    assert (p["site"], p["total"], p["amount"], p["currency"], p["order_ref"]) == \
        ("amazon.it", "12,98 €", 12.98, "EUR", "402-1234")
    assert p["receipt"].startswith("p_") and p["errand_id"] == e["id"]
    # Its chat got the cards: the errand, then the purchase.
    history = agent.visible_history(CONVERSATION)
    last = history[-1]
    # Its chat got the purchase card (the errand's own card is on Aide's first message and follows it).
    assert last["text"].startswith("Ordered") and [a["type"] for a in last["attachments"]] == ["purchases"]
    assert last["attachments"][0]["purchases"][0]["order_ref"] == "402-1234"
    # Finance sees it.
    listed = await purchase_tools(runner.store, ROME)[0].handler(days=7, site=None)
    assert "amazon.it" in listed and "Total: 12.98 EUR" in listed


async def test_confirming_the_rest_sends_the_next_forms_unless_one_has_a_guess(env):
    """"Confirm this and the rest like it": the errand's next sends with nothing to pay and nothing guessed go
    through at once; one with a guess waits for its own Confirm, with the guess in what the user reads."""
    make, db, browser = env
    form = "https://forms.example.it/"
    for n in (1, 2, 3):
        browser.pages[f"{form}{n}"] = (f"Questionario {n}", f"Questionario {n}",
                                       {str(n): {"text": "Invia", "goes": f"{form}{n + 1}"}})
    browser.pages[f"{form}4"] = ("Grazie", "Inviato", {})
    form_confirm = lambda n, guessed: ("ask_confirm", {"summary": f"Send questionnaire {n}: all 4", "ref": str(n),
                                                       "total": "", "items": [], "guessed": guessed})
    runner, agent, _ = make([
        calls(("open_page", {"url": f"{form}1"})),
        calls(form_confirm(1, [])),
        # After "this and the rest":
        calls(("click", {"ref": "1"})),
        calls(form_confirm(2, [])),
        calls(("click", {"ref": "2"})),
        calls(form_confirm(3, ["attendance 50-70%"])),
    ])
    runner.start("Fill in the questionnaires", "Questionnaires", "forms.example.it", CONVERSATION)
    e = await next_phase(runner)
    [action] = db.pending_actions(CONVERSATION, runner_ttl())
    assert e["status"] == "waiting_confirm" and action["detail"]["rest"] is True

    assert "with the rest like it" in await agent.confirm(CONVERSATION, rest=True)
    e = await next_phase(runner)
    assert browser.clicked == ["Invia", "Invia"]  # 1 on the tap, 2 with it
    assert e["status"] == "waiting_confirm" and e["reason"] == \
        "Send questionnaire 3: all 4. I guessed: attendance 50-70%"
    [action] = db.pending_actions(CONVERSATION, runner_ttl())
    assert action["detail"]["guessed"] == ["attendance 50-70%"]
    assert any("Confirmed with the rest: Send questionnaire 2" in s["text"] for s in e["steps"])


@pytest.mark.parametrize("page", ["https://other.example.org/2", "https://forms.example.it/checkout",
                                  "https://forms.example.it/priced"])
async def test_the_rest_doesnt_reach_another_site_or_anything_to_pay(env, page):
    make, db, browser = env
    form = "https://forms.example.it/"
    browser.pages[f"{form}1"] = ("Questionario 1", "Questionario 1", {"1": {"text": "Invia", "goes": page}})
    browser.pages[page] = ("Next", "Totale: 40,00 €" if page.endswith("priced") else "Next",
                           {"2": {"text": "Invia"}})
    ask = lambda ref: ("ask_confirm", {"summary": f"Send {ref}", "ref": ref, "total": "", "items": []})
    runner, agent, _ = make([
        calls(("open_page", {"url": f"{form}1"})), calls(ask("1")),
        calls(("click", {"ref": "1"})), calls(ask("2")),
    ])
    runner.start("Fill in the questionnaires", "Questionnaires", "forms.example.it", CONVERSATION)
    await next_phase(runner)
    await agent.confirm(CONVERSATION, rest=True)
    e = await next_phase(runner)
    assert e["status"] == "waiting_confirm" and e["reason"] == "Send 2"
    assert browser.clicked == ["Invia"]


def test_the_labelled_total_wins_over_the_same_amount_elsewhere():
    assert not _same_total("12,98 €", "Cavo 12,98 € x 2. Totale ordine: 25,96 €")
    assert _same_total("25,96 €", "Cavo 12,98 € x 2. Totale ordine: 25,96 €")
    assert _same_total("12,98 €", "Totale articoli: 1. Da pagare 12,98 €")  # a count isn't the total


async def test_an_answer_holds_after_a_confirm(env):
    """The user's answer stays in front of the errand after a Confirm, so the next form's same answers aren't
    guesses."""
    make, db, browser = env
    form = "https://forms.example.it/"
    browser.pages[f"{form}1"] = ("Questionario 1", "Studenti?", {"1": {"text": "Invia", "goes": f"{form}2"}})
    browser.pages[f"{form}2"] = ("Questionario 2", "Studenti?", {"2": {"text": "Invia", "goes": f"{form}3"}})
    runner, agent, _ = make([
        calls(("open_page", {"url": f"{form}1"})),
        calls(("ask_user", {"question": "How many students?", "options": None})),
        calls(("ask_confirm", {"summary": "Send 1", "ref": "1", "total": "", "items": [], "guessed": []})),
        calls(("click", {"ref": "1"})),
        calls(("ask_confirm", {"summary": "Send 2", "ref": "2", "total": "", "items": [], "guessed": []})),
    ])
    runner.start("Fill in the questionnaires", "Questionnaires", "forms.example.it", CONVERSATION)
    e = await next_phase(runner)
    runner.reply(e["id"], "60")
    await next_phase(runner)
    await agent.confirm(CONVERSATION)
    await next_phase(runner)
    prompt = prompt_of(runner.client.requests[3])
    assert "The user confirmed: Send 1" in prompt
    assert "earlier in this errand" in prompt and "You asked: How many students?\nThe user answered: 60" in prompt


def prompt_of(request) -> str:
    """The phase's opening prompt (the first message; a block with the cache breakpoint when it's the only one)."""
    content = request["messages"][0]["content"]
    return content if isinstance(content, str) else content[0]["text"]


def runner_ttl():
    from aide.agent import PENDING_TTL
    return PENDING_TTL


async def test_products_come_with_their_pictures(env):
    make, db, browser = env
    search = "https://www.amazon.it/s?k=cavo"
    browser.pictures[search] = [
        {"path": "/Anker-Cavo-USB-C/dp/B0ANKER/ref=sr_1_1", "src": "https://m.media-amazon.com/anker.jpg", "alt": ""},
        {"path": None, "src": "https://m.media-amazon.com/ugreen.jpg", "alt": "UGREEN cavo USB C 2 m nylon"}]
    runner, agent, _ = make([
        calls(("open_page", {"url": search})),
        calls(("read_page", {"everything": None})),
        calls(("finish", {"result": "Prenderei l'Anker: costa poco ed è molto recensito.", "ok": True, "products": [
            {"title": "Anker USB-C, 2 m", "url": "https://www.amazon.it/dp/B0ANKER", "price": "9,99 €",
             "rating": "4,6", "reviews": "12.463", "note": "Arriva domani"},
            {"title": "UGREEN cavo USB C 2 m", "url": "https://www.amazon.it/dp/B0UGREEN", "price": "8,49 €",
             "rating": 4.5, "reviews": 800, "note": None, "was": "12,99 €", "audience": "everyone"},
            {"title": "Belkin 2 m", "url": "https://www.amazon.it/dp/B0BELKIN", "price": "9,99 €", "rating": None,
             "reviews": None, "note": None, "was": "9,99 €", "audience": "unisex"},
            {"title": "No link", "url": "/dp/B0X", "price": None, "rating": None, "reviews": None, "note": None}]})),
    ])
    e = runner.start("Compare USB-C cables", "USB-C cables", "amazon.it", CONVERSATION)
    e = await next_phase(runner)
    assert e["status"] == "done"
    anker, ugreen, belkin = e["products"]  # the one without a full link is left out
    assert anker["image"] == "https://m.media-amazon.com/anker.jpg"  # from its link on the results
    assert (anker["rating"], anker["reviews"]) == (4.6, 12463)
    assert (anker["was"], anker["audience"]) == (None, None)  # older finishes have neither
    assert (ugreen["was"], ugreen["audience"]) == ("12,99 €", None)  # a discount; not a known audience
    assert (belkin["was"], belkin["audience"]) == (None, "unisex")  # the same price isn't a discount
    assert ugreen["image"] == "https://m.media-amazon.com/ugreen.jpg"  # by its picture's alt text
    assert belkin["image"] == "https://img.test/B0BELKIN.jpg"  # no page showed it: its own page
    assert browser.product_pages == ["https://www.amazon.it/dp/B0BELKIN"]
    assert runner.store.as_json(e)["products"][0]["title"] == "Anker USB-C, 2 m"
    # The closing message: short text and the product cards; Aide's note lists them with their links.
    last = agent.visible_history(CONVERSATION)[-1]
    [cards] = last["attachments"]
    assert cards["type"] == "products" and cards["errand_id"] == e["id"] and cards["site"] == "amazon.it"
    assert [p["title"] for p in cards["products"]] == ["Anker USB-C, 2 m", "UGREEN cavo USB C 2 m", "Belkin 2 m"]
    note = json.loads(db.conn.execute("SELECT content FROM messages WHERE role = 'user' ORDER BY id DESC LIMIT 1")
                      .fetchone()[0])
    assert "1. Anker USB-C, 2 m, 9,99 €: https://www.amazon.it/dp/B0ANKER" in note

    # Buy it for me from a card: a new errand on that page in the same chat, the size and the limit in its task.
    buy = await runner.buy_product(e["id"], "https://www.amazon.it/dp/B0UGREEN", "2 m", 12)
    assert buy["conversation"] == CONVERSATION and buy["site"] == "amazon.it" and buy["status"] == "queued"
    assert "UGREEN cavo USB C 2 m in size 2 m from this page: https://www.amazon.it/dp/B0UGREEN" in buy["task"]
    assert "above 12,00 €" in buy["task"] or "above €12" in buy["task"] or "12" in buy["task"]
    [card] = agent.visible_history(CONVERSATION)[-1]["attachments"]
    assert card["type"] == "errands" and card["errands"][0]["id"] == buy["id"]
    with pytest.raises(ValueError):
        await runner.buy_product(e["id"], "https://www.amazon.it/dp/B0NOTHERE")


def test_picture_for_a_product():
    images = [{"path": "/Lodge-L8SK3/dp/B00006JSUA/ref=sr_1_1", "src": "https://a/lodge.jpg", "alt": "Lodge"},
              {"path": "other.site/dp/B00006JSUA", "src": "https://a/elsewhere.jpg", "alt": ""},
              {"path": None, "src": "https://a/victoria.jpg", "alt": "VICTORIA Padella in ghisa 30 cm stagionata"}]
    assert picture_for("https://www.amazon.it/dp/B00006JSUA", "Lodge", images) == "https://a/lodge.jpg"
    assert picture_for("https://www.amazon.it/dp/B01726HD72", "Victoria padella in ghisa 30 cm", images) == \
        "https://a/victoria.jpg"
    assert picture_for("https://www.amazon.it/dp/B0NOTHERE", "Something else entirely", images) is None
    assert picture_for("https://www.amazon.it/", "x", images) is None  # a bare site isn't a product


def test_picture_for_skips_a_section_of_the_site():
    # Glovo: the sushi circle links to the city's page, which every restaurant's link starts with.
    images = [{"path": "/it/it/torino", "src": "https://g/sushi-icon.png", "alt": ""},
              {"path": "/it/it/torino/stores/poke-sun-tor", "src": "https://g/poke-sun.jpg", "alt": "Poke Sun"}]
    assert picture_for("https://glovoapp.com/it/it/torino/stores/poke-sun-tor", "Poke Sun", images) == \
        "https://g/poke-sun.jpg"
    assert picture_for("https://glovoapp.com/it/it/torino/stores/zj-ravioli-tor", "Zj Poke", images) is None


def test_named_picture_prefers_the_exact_name():
    images = [{"path": None, "src": "https://g/pizzeria.jpg", "alt": "Pizza Hut Lingotto"},
              {"path": None, "src": "https://g/pizza-circle.png", "alt": "Pizza"}]
    assert named_picture("Pizza", images) == "https://g/pizza-circle.png"
    dish = [{"path": None, "src": "https://g/bologna.jpg", "alt": "BOLOGNA"}]
    assert named_picture("BOLOGNA pizza", dish) == "https://g/bologna.jpg"  # an order line says more than the menu


async def test_a_changed_total_isnt_clicked(env):
    make, db, browser = env
    runner, agent, _ = make([
        calls(("open_page", {"url": CHECKOUT})),
        calls(("ask_confirm", {"summary": "Order the cable", "ref": "4", "total": "12,98 €", "items": [ITEM],
                               "delivery": None, "address": None})),
        calls(("click", {"ref": "4"})),
        calls(("finish", {"result": "The price went up, so I didn't order.", "ok": False})),
    ])
    e = runner.start("Order the cable", "Cable", None, CONVERSATION)
    await next_phase(runner)
    await agent.confirm(CONVERSATION)
    title, _, els = browser.pages[CHECKOUT]
    browser.pages[CHECKOUT] = (title, "Totale ordine: 14,50 €", els)  # the price moved meanwhile
    e = await next_phase(runner)
    assert "Acquista ora" not in browser.clicked
    refused = runner.client.requests[3]["messages"][-1]["content"][0]
    assert refused["is_error"] and "isn't on the page any more" in refused["content"][0]["text"]
    assert e["status"] == "failed"
    assert runner.store.purchases() == []


async def test_a_made_up_total_cant_be_asked(env):
    make, db, browser = env
    runner, _, _ = make([
        calls(("open_page", {"url": CHECKOUT})),
        calls(("ask_confirm", {"summary": "Order", "ref": "4", "total": "9,99 €", "items": [ITEM],
                               "delivery": None, "address": None})),
        calls(("finish", {"result": "Couldn't.", "ok": False})),
    ])
    runner.start("Order the cable", "Cable", None, CONVERSATION)
    e = await next_phase(runner)
    assert db.pending_actions(CONVERSATION, runner_ttl()) == []
    assert e["status"] == "failed"


async def test_password_fields_and_sending_forms_are_left_to_the_user(env):
    make, _, browser = env
    runner, _, _ = make([
        calls(("open_page", {"url": CHECKOUT})),
        calls(("type_text", {"ref": "5", "text": "hunter2", "press_enter": None})),
        calls(("type_text", {"ref": "6", "text": "PROMO", "press_enter": True})),
        calls(("need_user", {"why": "login", "reason": "Log in to Amazon."})),
    ])
    runner.start("Order", "Cable", None, CONVERSATION)
    e = await next_phase(runner)
    results = [m["content"][0] for m in runner.client.requests[3]["messages"] if m["role"] == "user"
               and isinstance(m["content"], list)]
    assert "password or card field" in results[1]["content"][0]["text"]
    assert browser.typed == ["PROMO"]  # Applica isn't committing: Enter is fine there
    assert (e["status"], e["why"], e["reason"]) == ("needs_you", "login", "Log in to Amazon.")


async def test_the_user_takes_over_then_it_goes_on(env):
    make, db, browser = env
    runner, agent, _ = make([
        calls(("open_page", {"url": "https://www.amazon.it/login"})),
        calls(("need_user", {"why": "login", "reason": "Log in to Amazon."})),
        calls(("finish", {"result": "Found it: 9,99 €.", "ok": True})),
    ])
    e = runner.start("Price of the Anker cable", "Cable price", "amazon.it", CONVERSATION)
    e = await next_phase(runner)
    assert e["status"] == "needs_you"
    with pytest.raises(ValueError):
        runner.reply(e["id"], "")
    assert runner.store.as_json(e)["why"] == "login"
    assert [x["id"] for x in runner.waiting()] == [e["id"]]
    runner.done(e["id"])
    e = await next_phase(runner)
    prompt = prompt_of(runner.client.requests[2])
    assert "says they're done" in prompt and "Opened https://www.amazon.it/login" in prompt
    assert "Page: Accedi" in prompt  # the page as it is now
    assert e["status"] == "done"
    with pytest.raises(ValueError):
        runner.done(e["id"])


async def test_a_question_is_answered_through_aide(env):
    make, _, _ = env
    runner, agent, _ = make([
        calls(("ask_user", {"question": "2 m or 1 m?", "options": ["2 m", "1 m"]})),
        calls(("finish", {"result": "OK, the 2 m one.", "ok": True})),
    ])
    e = runner.start("A cable", "Cable", None, CONVERSATION)
    e = await next_phase(runner)
    assert (e["status"], e["why"], e["options"]) == ("needs_you", "question", ["2 m", "1 m"])
    reply = agent.registries["aide"].get("reply_errand")
    assert "going on" in await reply.handler(errand=e["id"], answer="2 m")
    e = await next_phase(runner)
    assert "The user answered: 2 m" in prompt_of(runner.client.requests[1])
    assert e["status"] == "done"


async def test_an_other_option_is_left_out(env):
    make, _, _ = env
    runner, _, _ = make([calls(("ask_user", {"question": "Which degree?", "options": [
        "Economia Aziendale", "Economia e Management", "Other (type the exact name)", "Altro"]}))])
    e = runner.start("My timetable", "Timetable", "unito.it", CONVERSATION)
    e = await next_phase(runner)
    assert e["options"] == ["Economia Aziendale", "Economia e Management"]


async def test_an_answer_given_while_it_runs_reaches_its_next_step(env):
    make, _, _ = env
    runner, agent, _ = make([
        calls(("open_page", {"url": "https://www.amazon.it/s?k=cavo"})),
        calls(("finish", {"result": "OK, the 2 m one.", "ok": True})),
    ])
    e = runner.start("A cable", "Cable", None, CONVERSATION)
    reply = agent.registries["aide"].get("reply_errand")
    await reply.handler(errand=e["id"], answer="the 2 m one")  # queued: no error, it's kept for the errand
    e = await next_phase(runner)
    results = [m["content"][0] for m in runner.client.requests[1]["messages"] if m["role"] == "user"
               and isinstance(m["content"], list)]
    assert "[The user, while you worked: the 2 m one." in results[0]["content"][0]["text"]
    assert e["status"] == "done" and runner._heard == {}


async def test_an_answer_given_before_its_question_answers_it(env):
    make, _, _ = env
    runner, _, _ = make([
        calls(("ask_user", {"question": "Which degree?", "options": ["Economia Aziendale"]})),
        calls(("finish", {"result": "Found it.", "ok": True})),
    ])
    e = runner.start("My timetable", "Timetable", "unito.it", CONVERSATION)
    runner.reply(e["id"], "Economics and Finance with Data Science")
    e = await next_phase(runner)
    assert e["status"] == "queued"  # it goes on at once instead of waiting for a tap
    e = await next_phase(runner)
    prompt = prompt_of(runner.client.requests[1])
    assert "You asked: Which degree?\nThe user answered: Economics and Finance with Data Science" in prompt
    assert e["status"] == "done"


GLOVO = "https://glovoapp.com/it/it/torino/"


async def test_a_question_with_pictures_answers_with_a_card(env):
    make, _, browser = env
    browser.pages[GLOVO] = ("Glovo Torino", "Cosa vuoi mangiare?", {})
    browser.pictures[GLOVO] = [{"path": None, "src": "https://cdn.glovo.com/sushi.jpg", "alt": "Sushi"},
                        {"path": "/it/it/torino/sushi-ko/", "src": "https://cdn.glovo.com/ko.jpg", "alt": "Sushi Ko"}]
    sushi = {"title": "Sushi", "url": None, "price": None, "rating": None, "note": None, "image": None}
    ko = {"title": "Sushi Ko", "url": "https://glovoapp.com/it/it/torino/sushi-ko/", "price": None,
          "rating": "4.7", "note": "25–35 min · 1,49 € delivery", "image": None}
    runner, agent, _ = make([
        calls(("open_page", {"url": GLOVO})),
        calls(("ask_user", {"question": "What do you feel like?", "options": None,
                            "choices": [sushi, {**sushi}, {**sushi, "title": "Pizza"}]})),
        calls(("ask_user", {"question": "Which one?", "options": None,
                            "choices": [{**ko, "image": "https://cdn.glovo.com/sushi-icon.png"},
                                        {**ko, "title": "Poke Sun", "url": None,
                                         "image": "https://cdn.glovo.com/sushi-icon.png"},
                                        {**ko, "title": "Zj Poke", "url": None,
                                         "image": "https://cdn.glovo.com/sushi-icon.png"}]})),
    ])
    e = runner.start("Dinner on Glovo; they haven't decided", "Dinner", "glovoapp.com", CONVERSATION)
    e = await next_phase(runner)
    shown = runner.store.as_json(e)
    assert shown["options"] == ["Sushi", "Pizza"]  # the cards' names, for an app that draws no cards
    assert [c["title"] for c in shown["choices"]] == ["Sushi", "Pizza"]
    assert shown["choices"][0]["image"] == "https://cdn.glovo.com/sushi.jpg" and shown["choices"][1]["image"] is None
    runner.reply(e["id"], "Sushi")
    assert runner.store.as_json(runner.store.get(e["id"]))["choices"] is None
    e = await next_phase(runner)
    assert "The user answered: Sushi" in prompt_of(runner.client.requests[2])
    c, poke, zj = runner.store.as_json(e)["choices"]
    assert (c["image"], c["rating"], c["note"]) == ("https://cdn.glovo.com/ko.jpg", 4.7, "25–35 min · 1,49 € delivery")
    assert poke["image"] is None and zj["image"] is None  # the model's one icon for every answer: none


async def test_plain_answers_with_pictures_become_cards(env):
    make, _, browser = env
    browser.pages[GLOVO] = ("I Love Poke", "Menu", {})
    browser.pictures[GLOVO] = [{"path": None, "src": "https://cdn.glovo.com/tropical.jpg", "alt": "Tropical Salmon"},
                               {"path": None, "src": "https://cdn.glovo.com/teriyaki.jpg", "alt": "Chicken Teriyaki"}]
    runner, agent, _ = make([
        calls(("open_page", {"url": GLOVO})),
        calls(("ask_user", {"question": "Which poke?", "choices": None,
                            "options": ["Tropical Salmon – 10,43 € (was 14,90 €)", "Chicken Teriyaki – 9,73 €"]})),
    ])
    e = runner.start("A poke from I Love Poke", "Poke", "glovoapp.com", CONVERSATION)
    shown = runner.store.as_json(await next_phase(runner))
    assert [(c["title"], c["price"], c["image"]) for c in shown["choices"]] == [
        ("Tropical Salmon", "10,43 €", "https://cdn.glovo.com/tropical.jpg"),
        ("Chicken Teriyaki", "9,73 €", "https://cdn.glovo.com/teriyaki.jpg")]


async def test_a_cancelled_confirm_cancels_the_errand(env):
    make, db, _ = env
    runner, agent, _ = make([
        calls(("open_page", {"url": CHECKOUT})),
        calls(("ask_confirm", {"summary": "Order", "ref": "4", "total": "12,98 €", "items": [ITEM],
                               "delivery": None, "address": None})),
    ])
    e = runner.start("Order", "Cable", None, CONVERSATION)
    await next_phase(runner)
    await agent.cancel(CONVERSATION)
    await runner._check()
    e = runner.store.get(e["id"])
    assert e["status"] == "cancelled" and runner.queue.empty()


async def test_a_restart_interrupts_running_errands(env):
    make, db, _ = env
    runner, agent, _ = make([calls(("finish", {"result": "Done after all.", "ok": True}))])
    e = runner.start("A cable", "Cable", None, CONVERSATION)
    runner.store.update(e["id"], status="running", url="https://www.amazon.it/s?k=cavo")
    runner.queue.get_nowait()
    stopped = runner.store.interrupt_running()
    assert [x["id"] for x in stopped] == [e["id"]]
    assert runner.store.get(e["id"])["status"] == "interrupted"
    runner.reply(e["id"], "go on")
    e = await next_phase(runner)
    prompt = prompt_of(runner.client.requests[0])
    assert "restarted" in prompt and "Page: Risultati" in prompt  # its last page opened again
    assert e["status"] == "done"


async def test_the_limit_asks_whether_to_go_on(env, monkeypatch):
    import aide.errands as errands
    monkeypatch.setattr(errands, "MAX_ACTIONS", 2)
    make, _, _ = env
    runner, _, _ = make([
        calls(("open_page", {"url": CART})),
        calls(("click", {"ref": "3"})),
        calls(("click", {"ref": "6"})),  # the third action: paused, not refused
        # After "Go on":
        calls(("read_page", {})),
        calls(("finish", {"result": "Got to the checkout.", "ok": True})),
    ])
    runner.start("A cable", "Cable", None, CONVERSATION)
    e = await next_phase(runner)
    assert e["status"] == "needs_you" and e["why"] == "question" and e["options"] == ["Go on", "Stop here"]
    assert "Go on?" in e["reason"] and e["actions"] == 2 and e["progress"]["paused"] == "limit"
    assert runner.store.as_json(e)["options"] == ["Go on", "Stop here"]  # the app draws them as buttons
    e = runner.reply(e["id"], "Go on")
    assert e["status"] == "queued" and e["actions"] == 0
    e = await next_phase(runner)
    assert "fresh allowance" in prompt_of(runner.client.requests[3])
    assert e["status"] == "done" and e["result"] == "Got to the checkout."


class StretchedPlan:
    """The plan's engine for an errand: each run is a list of tool calls, then MaxTurns, or "" as the answer."""

    def __init__(self, runs):
        self.runs, self.prompts = list(runs), []

    def plan_blocked(self):
        return None

    def plan_now(self):
        return True

    async def run(self, system, prompt, tools, call, fast=True, max_turns=12, on_max_turns="text", **kw):
        from aide.engine import MaxTurns
        self.prompts.append(prompt)
        uses, out_of_turns = self.runs.pop(0)
        for name, args in uses:
            await call(name, args)
        if out_of_turns:
            assert on_max_turns == "raise"
            raise MaxTurns("Now the Italo form…")
        return ""


async def test_the_plans_turn_cap_carries_on_from_the_page(env):
    # 2026-12-15's race: at the SDK's turn cap the errand took itself for broken, closed the page and began again.
    make, _, browser = env
    runner, _, _ = make()
    runner.engine = StretchedPlan([
        ([("open_page", {"url": CART})], True),
        ([("click", {"ref": "3"}), ("finish", {"result": "At the checkout.", "ok": True})], False),
    ])
    runner.start("A cable", "Cable", None, CONVERSATION)
    e = await next_phase(runner)
    again = runner.engine.prompts[1]
    assert "fresh one" in again and "Page: Carrello" in again and "Opened" in again  # the page and the steps so far
    assert e["status"] == "done" and e["result"] == "At the checkout."
    assert not e["progress"].get("hiccups") and browser.clicked == ["Procedi all'ordine"]
    assert not any("browser had a problem" in s["text"] for s in e["steps"])


async def test_a_phase_still_going_after_every_stretch_asks_whether_to_go_on(env, monkeypatch):
    import aide.errands as errands
    monkeypatch.setattr(errands, "MAX_ROUNDS", 2)
    monkeypatch.setattr(errands, "STRETCHES", 1)
    make, _, _ = env
    runner, _, _ = make([calls(("open_page", {"url": CART})), calls(("read_page", {}))])
    runner.start("A cable", "Cable", None, CONVERSATION)
    e = await next_phase(runner)  # on OpenRouter it said "I stopped after too many steps" and was done
    assert e["status"] == "needs_you" and e["options"] == ["Go on", "Stop here"]


async def test_stop_here_ends_it_with_what_was_done(env, monkeypatch):
    import aide.errands as errands
    monkeypatch.setattr(errands, "MAX_ACTIONS", 1)
    make, _, _ = env
    runner, _, _ = make([calls(("open_page", {"url": CART})), calls(("click", {"ref": "3"}))])
    runner.start("A cable", "Cable", None, CONVERSATION)
    e = await next_phase(runner)
    assert e["status"] == "needs_you"
    e = runner.reply(e["id"], "Stop here")
    assert e["status"] == "cancelled" and "nothing was sent" in e["result"]


async def test_an_esse3_errand_still_stops_at_its_limit(env, monkeypatch):
    import aide.errands as errands
    monkeypatch.setattr(errands, "MAX_ACTIONS", 1)
    make, _, _ = env
    runner, _, _ = make([calls(("open_page", {"url": CART})), calls(("click", {"ref": "3"}))])
    e = runner.start("A cable", "Cable", None, CONVERSATION)
    runner.store.update(e["id"], esse3={"action": "book", "course": "X", "day_it": "1 gen"})
    phase = Phase(runner, runner.store.get(e["id"]))
    runner.store.conn.execute("UPDATE errands SET actions = 1 WHERE id = ?", (e["id"],))
    with pytest.raises(ValueError, match="Out of browser actions"):
        phase._step("Clicked")


async def test_a_send_the_site_doesnt_confirm_is_said_so(env):
    make, db, browser = env
    failed = "https://www.amazon.it/checkout/failed"
    browser.pages[CHECKOUT][2]["4"]["goes"] = failed
    browser.pages[failed] = ("Pagamento", "Si è verificato un problema con il pagamento. Riprova.", {})
    runner, agent, _ = make([
        calls(("open_page", {"url": CHECKOUT})),
        calls(("ask_confirm", {"summary": "Order the cable", "ref": "4", "total": "12,98 €", "items": [ITEM],
                               "delivery": None, "address": None, "guessed": []})),
        calls(("click", {"ref": "4"})),
        calls(("confirm_done", {"evidence": "Ordine effettuato", "order_number": None})),  # not on the page
        calls(("finish", {"result": "Ordered the cable.", "ok": True})),
    ])
    runner.start("A cable", "Cable", "amazon.it", CONVERSATION)
    await next_phase(runner)
    await agent.confirm(CONVERSATION)
    e = await next_phase(runner)
    results = tool_results(runner.client.requests[-1])
    assert "The page now says: Si è verificato un problema" in results[-2]
    assert "aren't on the page" in results[-1]
    assert "I didn't see amazon.it confirm it" in e["result"]
    out = runner.store.as_json(e)
    assert out["verified"] is False and out["sent"][0]["summary"] == "Order the cable"
    assert out["sent"][0]["proof"] is None and out["sent"][0]["total"] == "12,98 €"
    assert runner.store.sent(e, kept=True)[0]["screenshot"].startswith("p_")


async def test_a_send_with_the_sites_words_is_proven(env):
    make, db, browser = env
    form = "https://forms.example.it/1"
    browser.pages[form] = ("Questionario", "Domande", {"1": {"text": "Invia", "goes": f"{form}/sent"}})
    browser.pages[f"{form}/sent"] = ("Fatto", "La tua risposta è stata registrata. Codice ricevuta AB-77.", {})
    runner, agent, _ = make([
        calls(("open_page", {"url": form})),
        calls(("ask_confirm", {"summary": "Send the questionnaire", "ref": "1", "total": "", "items": [],
                               "guessed": []})),
        calls(("click", {"ref": "1"})),
        calls(("confirm_done", {"evidence": "La tua risposta  è stata registrata.", "order_number": "AB77"})),
        calls(("finish", {"result": "Sent.", "ok": True})),
    ])
    runner.start("Fill in the questionnaire", "Questionnaire", "forms.example.it", CONVERSATION)
    await next_phase(runner)
    await agent.confirm(CONVERSATION)
    e = await next_phase(runner)
    assert e["result"] == "Sent." and runner.store.as_json(e)["verified"] is True
    [sent] = runner.store.as_json(e)["sent"]
    assert sent["proof"] == "La tua risposta è stata registrata" and sent["order_ref"] == "AB77"


async def test_a_broken_phase_is_tried_again_once(env):
    make, _, browser = env
    runner, _, model = make([calls(("open_page", {"url": CART}))])
    e = runner.start("A cable", "Cable", None, CONVERSATION)
    runner.queue.get_nowait()
    runner.store.update(e["id"], status="running")
    assert await runner._again(e["id"])
    e = runner.store.get(e["id"])
    assert e["status"] == "queued" and e["progress"]["hiccups"] == 1 and "restarted" in e["answer"]
    runner.store.update(e["id"], status="running")
    assert not await runner._again(e["id"])  # the second time in a row it stops


async def test_site_accounts(env):
    from aide.siteaccounts import SiteAccounts, guess
    from test_agents import done
    make, db, browser = env
    browser.pages["https://www.amazon.it/"] = ("Amazon", "Ciao, Filippo. Account e liste. I miei ordini", {})
    model = FakeClient([done('{"state": "in", "who": "Filippo"}'), done('{"state": "out", "who": null}')])
    accounts = SiteAccounts(db.conn, ROME, browser, model, "m")
    runner, agent, _ = make()
    accounts.agent, runner.accounts = agent, accounts
    a = await accounts.check("amazon.it")
    assert a["state"] == "in" and a["who"] == "Filippo" and "check:amazon.it" not in browser.at
    assert "was logged in on amazon.it" in accounts.line("amazon.it")
    assert await accounts.sweep() == []  # looked at today already
    accounts.later("amazon.it")
    assert await accounts.sweep() == ["amazon.it"]
    assert accounts.get("amazon.it")["state"] == "out"
    assert "NOT logged in" in accounts.line("amazon.it") and "need_user" in accounts.line("amazon.it")
    home = db.history(db.home_conversation("aide")["id"])
    assert "isn't logged in on amazon.it any more" in json.dumps(home, ensure_ascii=False)
    assert guess("Accedi o registrati") == "out" and guess("Esci · Il mio account") == "in"
    client = TestClient(create_app(agent, ReminderStore(db.conn), None, ROME, "t", errands=runner))
    [site] = client.get("/v1/browser/sites", headers=AUTH).json()["sites"]
    assert site["account"]["state"] == "out"
    client.delete("/v1/browser/sites/amazon.it", headers=AUTH)
    assert accounts.get("amazon.it") is None


def tool_results(request) -> list[str]:
    return [b["content"][0]["text"] for m in request["messages"] if m["role"] == "user" and isinstance(m["content"], list)
            for b in m["content"] if b.get("type") == "tool_result"]


async def test_a_confirmed_send_starts_a_fresh_allowance(env, monkeypatch):
    import aide.errands as errands
    monkeypatch.setattr(errands, "MAX_ACTIONS", 3)
    make, db, browser = env
    form = "https://forms.example.it/"
    for n in (1, 2):
        browser.pages[f"{form}{n}"] = (f"Questionario {n}", "Domande", {str(n): {"text": "Invia", "goes": f"{form}{n + 1}"}})
    browser.pages[f"{form}3"] = ("Grazie", "Inviato", {})
    runner, agent, _ = make([
        calls(("open_page", {"url": f"{form}1"})),
        calls(("ask_confirm", {"summary": "Send 1", "ref": "1", "total": "", "items": [], "guessed": []})),
        calls(("click", {"ref": "1"})),  # the confirmed send: a fresh allowance
        calls(("read_page", {})),
        calls(("read_page", {})),
        calls(("ask_confirm", {"summary": "Send 2", "ref": "2", "total": "", "items": [], "guessed": []})),
        calls(("click", {"ref": "2"})),
        calls(("finish", {"result": "Both sent.", "ok": True})),
    ])
    runner.start("Fill in the questionnaires", "Questionnaires", "forms.example.it", CONVERSATION)
    await next_phase(runner)
    assert "with the rest like it" in await agent.confirm(CONVERSATION, rest=True)
    e = await next_phase(runner)
    results = [m["content"][0]["content"][0]["text"] for m in runner.client.requests[-1]["messages"]
               if m["role"] == "user" and isinstance(m["content"], list) and m["content"][0].get("type") == "tool_result"]
    assert sum("fresh allowance" in st["text"] for st in e["steps"]) == 2
    assert not any("Out of browser actions" in r for r in results)  # 1 + 3 reads and a click: over 3 without it
    assert browser.clicked == ["Invia", "Invia"] and e["status"] == "done"


async def test_only_aide_starts_errands_and_finance_reads_purchases(env):
    make, _, _ = env
    runner, agent, _ = make()
    assert {"start_errand", "errand_status", "reply_errand", "cancel_errand"} <= \
        {t.name for t in agent.registries["aide"]}
    assert "errand_go" not in {t.name for r in agent.registries.values() for t in r}  # Confirm's only
    assert agent.tools.get("errand_go").confirm
    assert "list_purchases" in {t.name for t in agent.registries["finance"]}
    assert not any(t.name == "start_errand" for a in ("secretary", "coach", "finance", "professor")
                   for t in agent.registries[a])
    aide = connectors(list(AGENTS["aide"].tools))
    assert {"id": "browser", "name": "Browser", "read_only": False,
            "tools": ["start_errand", "errand_status", "reply_errand", "cancel_errand", "watch_price",
                      "list_price_watches", "update_price_watch", "track_release", "set_release_picks",
                      "list_releases", "release_status", "stop_release"]} in aide
    assert {"id": "purchases", "name": "Purchases", "read_only": True, "tools": ["list_purchases"]} in \
        connectors(list(AGENTS["finance"].tools))


async def test_start_errand_shows_a_card(env):
    make, _, _ = env
    runner, agent, _ = make()
    out = await agent.registries["aide"].get("start_errand").handler(task="Find a cable", title="Cable", site=None)
    assert out.attachment["type"] == "errands" and out.attachment["errands"][0]["status"] == "queued"
    assert out.attachment["errands"][0]["conversation_id"] == CONVERSATION


# -- the API ---------------------------------------------------------------------


def api(make, browser=None):
    runner, agent, _ = make()
    client = TestClient(create_app(agent, ReminderStore(agent.db.conn), None, ROME, "t", errands=runner))
    return client, runner, agent


async def test_errands_api(env):
    make, db, browser = env
    client, runner, agent = api(make)
    e = runner.start("A cable", "Cable", "amazon.it", CONVERSATION)
    got = client.get("/v1/errands", headers=AUTH).json()
    assert got["enabled"] and got["errands"][0]["id"] == e["id"]
    assert set(got["errands"][0]) == {"id", "title", "task", "site", "url", "status", "why", "reason", "options",
                                      "choices", "step", "steps", "result", "action_id", "conversation_id", "purchase_id", "products",
                                      "drop", "release_id", "sent", "verified", "created_at", "updated_at"}
    assert client.post(f"/v1/errands/{e['id']}/done", headers=AUTH).status_code == 409  # not waiting for you
    assert client.get(f"/v1/errands/{e['id']}/frame", headers=AUTH).status_code == 404  # no page yet
    await browser.open(f"errand:{e['id']}", CART)
    frame = client.get(f"/v1/errands/{e['id']}/frame", headers=AUTH)
    assert frame.headers["content-type"] == "image/jpeg"
    runner.store.update(e["id"], status="needs_you", why="login", reason="Log in.")
    approvals = client.get("/v1/approvals", headers=AUTH).json()
    assert approvals["waiting"] == 1 and approvals["errands"][0]["why"] == "login"
    assert client.post(f"/v1/errands/{e['id']}/done", headers=AUTH).json()["status"] == "queued"
    assert client.post(f"/v1/errands/{e['id']}/cancel", headers=AUTH).json()["status"] == "cancelled"
    assert client.get("/v1/errands/999", headers=AUTH).status_code == 404
    assert client.get("/v1/browser/sites", headers=AUTH).json()["sites"][0]["site"] == "amazon.it"
    assert client.delete("/v1/browser/sites/amazon.it", headers=AUTH).json() == {"ok": True}
    assert client.delete("/v1/browser/sites/not_a_site", headers=AUTH).status_code == 400
    assert client.get("/v1/purchases", headers=AUTH).json() == {"purchases": [], "totals": {}}
    assert client.get("/v1/errands").status_code == 401


async def test_approvals_carry_the_purchase_detail(env):
    make, db, _ = env
    client, runner, agent = api(make)
    runner.client.responses += [
        calls(("open_page", {"url": CHECKOUT})),
        calls(("ask_confirm", {"summary": "Order the cable", "ref": "4", "total": "12,98 €", "items": [ITEM],
                               "delivery": "Domani", "address": None})),
    ]
    runner.start("Order", "Cable", None, CONVERSATION)
    await next_phase(runner)
    [action] = client.get("/v1/approvals", headers=AUTH).json()["actions"]
    assert action["summary"] == "Order the cable (12,98 €)"
    assert action["detail"]["kind"] == "purchase" and action["detail"]["total"] == "12,98 €"
    assert agent.pending_with_ids(CONVERSATION)[0]["detail"]["items"] == [ITEM]


def test_without_a_browser_the_api_says_so(env):
    make, _, _ = env
    runner, agent, _ = make()
    client = TestClient(create_app(agent, ReminderStore(agent.db.conn), None, ROME, "t"))
    assert client.get("/v1/errands", headers=AUTH).json() == {"errands": [], "enabled": False}
    assert client.get("/v1/browser/sites", headers=AUTH).json() == {"sites": [], "enabled": False}
    assert client.post("/v1/errands/1/done", headers=AUTH).status_code == 404


async def test_the_live_view(env):
    make, db, browser = env
    client, runner, agent = api(make)
    e = runner.start("A cable", "Cable", "amazon.it", CONVERSATION)
    runner.queue.get_nowait()
    await browser.open(f"errand:{e['id']}", "https://www.amazon.it/login")
    with pytest.raises(Exception):
        with client.websocket_connect(f"/v1/browser/live?errand={e['id']}") as ws:  # no token
            ws.receive_json()
    runner.store.update(e["id"], status="running")
    with client.websocket_connect(f"/v1/browser/live?errand={e['id']}", headers=AUTH) as ws:
        first = [ws.receive_json() for _ in range(2)]
        assert first[0] == {"type": "frame", "data": "AAAA", "width": 824, "height": 1830}
        assert first[1]["type"] == "status" and first[1]["control"] is False
        ws.send_json({"type": "tap", "x": 0.5, "y": 0.5})  # Aide is working: ignored
        browser.pages["https://www.amazon.it/login"][2]["8"] = {"text": "Accedi"}
        await browser.click(f"errand:{e['id']}", "8")  # what Aide does shows up as it happens
        action = next(m for m in iter(ws.receive_json, None) if m["type"] == "action")
        assert action == {"type": "action", "seq": 1, "kind": "click", "x": 0.5, "y": 0.4, "label": "Accedi"}
        ws.send_json({"type": "done"})
    assert browser.taps == []
    runner.store.update(e["id"], status="needs_you", why="login", reason="Log in to Amazon.")
    with client.websocket_connect(f"/v1/browser/live?errand={e['id']}", headers=AUTH) as ws:
        seen = [ws.receive_json() for _ in range(3)]
        assert seen[1]["control"] is True and seen[1]["reason"] == "Log in to Amazon."
        assert seen[2] == {"type": "focus", "field": "password", "label": "Password"}
        ws.send_json({"type": "tap", "x": 0.4, "y": 0.6})
        ws.send_json({"type": "text", "text": "s3cret-pass"})
        ws.send_json({"type": "done"})
    assert browser.taps == [(0.4, 0.6)] and browser.live_typed == ["s3cret-pass"]
    assert runner.store.get(e["id"])["status"] == "queued"  # done: it goes on
    logged = json.dumps([list(r) for r in db.conn.execute("SELECT * FROM audit_log")])
    assert "s3cret" not in logged and "s3cret" not in json.dumps(runner.store.get(e["id"]))


LOGIN = {"kind": "login", "site": "amazon.it", "title": "Accedi", "url": "https://www.amazon.it/login", "icon": None,
         "query": None, "items": [], "product": None, "cart": None, "captcha": None, "signin": None,
         "form": {"fields": [{"ref": "7", "kind": "username", "label": "Email", "filled": False},
                             {"ref": "9", "kind": "password", "label": "Password", "filled": False}],
                  "submit": {"ref": "10", "text": "Accedi"}, "choices": [], "remember": "11", "remembered": False,
                  "error": None}}


async def test_the_live_view_draws_scenes_and_logs_in_through_the_app(env):
    make, db, browser = env
    client, runner, agent = api(make)
    e = runner.start("A cable", "Cable", "amazon.it", CONVERSATION)
    runner.queue.get_nowait()
    await browser.open(f"errand:{e['id']}", "https://www.amazon.it/login")
    browser.scenes["https://www.amazon.it/login"] = LOGIN
    runner.store.update(e["id"], status="running")
    with client.websocket_connect(f"/v1/browser/live?errand={e['id']}&frames=false", headers=AUTH) as ws:
        first = [ws.receive_json() for _ in range(2)]
        assert [m["type"] for m in first] == ["status", "scene"]  # no frames
        assert first[1] == {"type": "scene", **LOGIN}
        ws.send_json({"type": "fill", "ref": "7", "text": "me@example.it"})  # Aide is working: ignored
        ws.send_json({"type": "done"})
    assert browser.put_in == []
    runner.store.update(e["id"], status="needs_you", why="login", reason="Log in to Amazon.")
    with client.websocket_connect(f"/v1/browser/live?errand={e['id']}&frames=false", headers=AUTH) as ws:
        assert [ws.receive_json()["type"] for _ in range(2)] == ["status", "scene"]
        ws.send_json({"type": "fill", "ref": "7", "text": "me@example.it"})
        ws.send_json({"type": "fill", "ref": "9", "text": "s3cret-pass"})
        ws.send_json({"type": "fill", "ref": "3", "text": "elsewhere"})  # not in the scene: ignored
        ws.send_json({"type": "press", "ref": "4"})  # nor this
        ws.send_json({"type": "press", "ref": "10"})  # Accedi, "stay logged in" ticked first
        ws.send_json({"type": "frames", "on": True})  # "Show the real page"
        assert next(m for m in iter(ws.receive_json, None) if m["type"] == "frame")["data"] == "AAAA"
        # A CAPTCHA comes with its picture.
        browser.scenes["https://www.amazon.it/login"] = {**LOGIN, "kind": "captcha", "form": None, "captcha": {
            "kind": "text", "ref": "12", "input_ref": "13", "submit_ref": "14"}}
        crop = next(m for m in iter(ws.receive_json, None) if m["type"] == "crop")
        assert crop["box"] == {"x": 0.1, "y": 0.2, "width": 0.5, "height": 0.1} and crop["data"]
        ws.send_json({"type": "fill", "ref": "13", "text": "XKCD42"})
        ws.send_json({"type": "press", "ref": "14"})
        ws.send_json({"type": "fill", "ref": "9", "text": "late"})  # the login's field is gone from the scene
        ws.send_json({"type": "done"})
    assert browser.put_in == [("7", "me@example.it"), ("9", "s3cret-pass"), ("13", "XKCD42")]
    assert browser.pressed == [("10", "11"), ("14", None)]
    logged = json.dumps([list(r) for r in db.conn.execute("SELECT * FROM audit_log")])
    assert "s3cret" not in logged and "s3cret" not in json.dumps(runner.store.get(e["id"]))


async def test_each_step_carries_what_aide_says_its_doing(env):
    make, db, browser = env
    runner, agent, _ = make()
    e = runner.start("A USB-C cable", "USB-C cable", "amazon.it", CONVERSATION)
    runner.queue.get_nowait()
    runner.store.update(e["id"], status="running")
    phase = Phase(runner, runner.store.get(e["id"]))
    tools = {t.name: t for t in phase.tools()}
    await tools["open_page"].handler(url="https://www.amazon.it/s?k=cavo", doing="Cerco un cavo USB-C")
    assert runner.store.get(e["id"])["step"] == "Cerco un cavo USB-C"
    await tools["read_page"].handler(doing="Guardo   i risultati")
    await tools["click"].handler(ref="2")
    e = runner.store.get(e["id"])
    assert browser.notes == ["Cerco un cavo USB-C", "Guardo i risultati"]
    assert e["step"].startswith("Clicked [2]")  # no line of its own: the plain one
    assert [s.get("doing") for s in e["steps"]][-3:] == ["Cerco un cavo USB-C", "Guardo i risultati", None]
    assert e["steps"][-2]["text"] == "Read the page"  # the model's log keeps the plain lines
    assert e["actions"] == 2  # reading doesn't count


async def test_several_actions_in_one_call_each_checked(env):
    make, db, browser = env
    runner, agent, _ = make()
    e = runner.start("A USB-C cable", "USB-C cable", "amazon.it", CONVERSATION)
    runner.queue.get_nowait()
    runner.store.update(e["id"], status="running")
    phase = Phase(runner, runner.store.get(e["id"]))
    tools = {t.name: t for t in phase.tools()}
    await tools["open_page"].handler(url="https://www.amazon.it/s?k=cavo")
    # the page moves after the first: the second's ref is the old page's, so it isn't done
    out = await tools["do_steps"].handler(steps=[{"action": "click", "ref": "2"}, {"action": "click", "ref": "3"}],
                                          doing="Adding the cable to the cart")
    assert browser.clicked == ["Aggiungi al carrello"]
    assert "weren't done" in out and PAGES[CART][1] in out
    assert runner.store.get(e["id"])["step"] == "Adding the cable to the cart"
    # a committing click in the middle is the guard's as ever: nothing after it, the user asked first
    await tools["open_page"].handler(url=CHECKOUT)
    out = await tools["do_steps"].handler(steps=[{"action": "type", "ref": "6", "text": "SCONTO10"},
                                                 {"action": "click", "ref": "4"},
                                                 {"action": "scroll", "direction": "down"}])
    assert browser.typed[-1] == "SCONTO10" and "Acquista ora" not in browser.clicked
    assert "Step 2 (click) failed" in out and "ask_confirm" in out and "Scrolled" not in out
    # the first failing is the tool's own error; a later one ends the batch with what was done
    with pytest.raises(BrowserError):  # counted as the page's error, as a click alone
        await tools["do_steps"].handler(steps=[{"action": "click", "ref": "99"}])
    out = await tools["do_steps"].handler(steps=[{"action": "scroll", "direction": "down"},
                                                 {"action": "click", "ref": "99"}])
    assert "Step 2 (click) failed" in out
    assert runner.store.get(e["id"])["actions"] == 4  # open, click, type, open; scrolls are free; refused ones too
    with pytest.raises(ValueError):
        await tools["do_steps"].handler(steps=[{"action": "scroll", "direction": "down"}] * 9)


def test_an_errand_given_several_sites_starts_on_the_first(env):
    make, db, browser = env
    runner, agent, _ = make()
    e = runner.start("Train Turin to Milan on Friday", "Train", "trenitalia.com, italotreno.com", CONVERSATION)
    assert e["site"] == "trenitalia.com"
    assert "italotreno.com" in e["task"]
    e = runner.start("Compare www.amazon.it and ebay.it", "Cable", "https://www.amazon.it/s?k=x and ebay.it")
    assert e["site"] == "amazon.it" and e["task"].count("ebay.it") == 1  # already in the task: not added again
    with pytest.raises(ValueError):
        runner.start("x", "x", "the shop")


def test_site_names():
    assert site_of("https://www.amazon.it/s?k=x") == "amazon.it"
    assert site_of("amazon.co.uk") == "amazon.co.uk"
    assert site_of("https://m.trenitalia.com") == "trenitalia.com"
    with pytest.raises(ValueError):
        site_of("http://127.0.0.1:8000")


# -- the real browser ------------------------------------------------------------

SHOP = """<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<meta property="og:image" content="https://shop.test/og.jpg">
<title>Shop</title></head><body>
<h1>Cavo USB-C</h1><p>Prezzo: 9,99 €</p>
<form action="/order"><label>Email <input name="email" type="email" value="a@b.it"></label>
<label>Password <input name="pw" type="password" value="hunter2"></label>
<img src="https://shop.test/pic.jpg" width="100" height="100" alt="Cavo USB-C"><a href="/dp/B0TEST?ref=x">Scheda</a>
<button type="button" onclick="document.title='added'">Aggiungi al carrello</button>
<button type="submit">Acquista ora</button></form>
<div style="height:3000px"></div><p>In fondo</p></body></html>"""


@pytest.mark.skipif(not Browser.available(), reason="Playwright's Chromium isn't installed")
async def test_a_browser_that_closed_is_launched_again(tmp_path):
    # Chrome quits with its last page; the dead context stayed cached and every later page failed (TargetClosedError).
    browser = Browser(tmp_path / "browser")
    try:
        for _ in range(2):
            context = await browser._context("shop.test")
            await context.route("**/*", lambda route: route.fulfill(body=SHOP, content_type="text/html"))
            assert "Shop" in await browser.open("errand:1", "https://shop.test/")
            await browser.close("errand:1")
            await context.close()
            assert "shop.test" not in browser._contexts
    finally:
        await browser.stop()


@pytest.mark.skipif(not Browser.available(), reason="Playwright's Chromium isn't installed")
async def test_real_chromium_reads_and_clicks(tmp_path):
    browser = Browser(tmp_path / "browser")
    try:
        context = await browser._context("shop.test")
        picture = '<svg xmlns="http://www.w3.org/2000/svg" width="80" height="80"><rect width="80" height="80"/></svg>'
        await context.route("**/*", lambda route: route.fulfill(body=picture, content_type="image/svg+xml")
                            if route.request.url.endswith(".jpg") else route.fulfill(body=SHOP, content_type="text/html"))
        assert "Shop" in await browser.open("errand:1", "https://shop.test/")
        page = await browser.read("errand:1")
        assert "Prezzo: 9,99 €" in page and "In fondo" not in page and "(more below" in page
        assert '"Scheda" → /dp/B0TEST' in page
        pictures = await browser.images("errand:1")
        assert {"path": "/dp/B0TEST", "src": "https://shop.test/pic.jpg", "alt": "Cavo USB-C"} in pictures
        assert await browser.main_image("errand:2", "https://shop.test/dp/B0TEST") == "https://shop.test/og.jpg"
        assert "hunter2" not in page and "(filled, hidden)" in page and 'value="a@b.it"' in page
        ref = next(line.split("]")[0][1:] for line in page.splitlines() if line.startswith("[") and "Aggiungi" in line)
        buy = next(line.split("]")[0][1:] for line in page.splitlines() if line.startswith("[") and "Acquista" in line)
        pw = next(line.split("]")[0][1:] for line in page.splitlines() if line.startswith("[") and "Password" in line)
        assert (await browser.inspect("errand:1", buy))["text"] == "Acquista ora"
        assert (await browser.inspect("errand:1", pw))["sensitive"]
        await browser.click("errand:1", ref)
        assert await browser._page("errand:1").title() == "added"
        act = browser.last_action("errand:1")
        assert act["kind"] == "click" and act["label"] == "Aggiungi al carrello" and 0 < act["x"] < 1 and 0 < act["y"] < 1
        await browser.fill("errand:1", pw, "hunter3")
        assert browser.last_action("errand:1")["label"] is None  # never a password
        assert "In fondo" in await browser.read("errand:1", everything=True)
        shot = await browser.screenshot("errand:1")
        assert shot[:2] == b"\xff\xd8"
        frames = []
        stop = await browser.screencast("errand:1", lambda data, w, h: frames.append((w, h)))
        await asyncio.sleep(0.5)
        await stop()
        assert frames and frames[0] == (824, 1830)
        assert [s["site"] for s in browser.sites()] == ["shop.test"]
    finally:
        await browser.stop()


def _html(body: str, title: str = "Shop", head: str = "") -> str:
    return (f'<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width">'
            f"<title>{title}</title>{head}</head><body>{body}</body></html>")


SCENE_PAGES = {
    # A restaurant's menu: dishes with a "+" each and no links, and the address picker open over it.
    "/stores/pizzeria": _html('<a href="/stores/pizzeria"><img src="/logo.jpg" width="80" height="80" alt=""></a><h1>Pizzeria</h1>' + "".join(
        f'<div class="dish"><button aria-label="Increase quantity"></button><span>-20%</span><p>{name}</p>'
        f'<img src="/{name}.jpg" width="120" height="120" alt=""><span>{price} €</span></div>'
        for name, price in [("margherita", "6,40"), ("diavola", "8,00"), ("capricciosa", "9,20")]) +
        '<div role="dialog" aria-modal="true"><h2>Dove dobbiamo consegnare l\'ordine?</h2>'
        '<button>Aggiungi un nuovo indirizzo</button></div>', "Pizzeria | Delivery"),
    # A timetable: rows of times, no pictures; the train's name is screen-reader text beside its row, a station
    # field opens its own search when tapped (read-only, under a see-through link) and suggests on a keystroke.
    "/trains": _html('<header style="position:sticky;top:0;height:60px;background:#fff"><a href="/news">Infotraffico</a>'
                     '</header><div style="position:relative"><input readonly placeholder="Partenza" id="from">'
                     '<a href="#search" style="position:absolute;inset:0" onclick="document.getElementById(\'panel\')'
                     '.hidden = false; document.getElementById(\'q\').focus(); return false"><span hidden>Cerca</span></a>'
                     '</div><div id="panel" hidden><input id="q" aria-label="Stazione di partenza" onkeyup="document'
                     '.getElementById(\'hint\').hidden = false"><div id="hint" role="option" hidden>Torino Porta Nuova'
                     '</div></div>' + "".join(
        f'<section><span style="position:absolute;left:-9999px">Treno: Regionale Veloce;{n}</span>'
        f'<button><b>{a}</b> {span} <b>{b}</b><p>Torino Porta Nuova</p><p>Ivrea</p>{extra}'
        f'<span>da 7,10€</span></button></section>'
        for n, a, b, span, extra in [(2713, "05:20", "06:14", "54min", ""), (2013, "05:54", "07:39", "1h 45min", "<span>1 cambio</span>"),
                                     (2717, "07:20", "08:23", "1h 3min", "")]), "Soluzioni | Treni"),
    "/s": _html("".join(f'<div class="card"><a href="/p/lamp{i}"><img src="/lamp{i}.jpg" width="160" height="160" '
                        f'alt=""></a><h3><a href="/p/lamp{i}">Lampada da tavolo FADO {i}, bianco</a></h3>'
                        f"<span>€{i}9,95</span></div>" for i in range(1, 5)), "Cerca lampada"),
    "/dp/B0LODGE": _html('<a href="/ap/signin">Ciao, accedi</a><h1>Lodge L8SK3 Tegame tondo</h1><img src="/lodge.jpg" width="300" height="300">'
                         "<button>Aggiungi al carrello</button>", "Lodge L8SK3 Tegame tondo : Shop",
                         '<script type="application/ld+json">{"@context": "https://schema.org", "@type": "Product", '
                         '"name": "Lodge L8SK3", "image": "https://shop.test/lodge.jpg", "offers": {"price": "49.15", '
                         '"priceCurrency": "EUR"}, "aggregateRating": {"ratingValue": "4.7"}}</script>'),
    "/ap/signin": _html('<form action="/ap/password"><label>Indirizzo e-mail <input type="email" name="email"></label>'
                        '<button type="submit">Continua</button></form>', "Accedi"),
    "/ap/password": _html('<form onsubmit="document.title = this.rememberMe.checked ? \'remembered\' : \'forgot\'; '
                          'return false"><div role="alert">Password errata</div>'
                          '<label>Password <input type="password" name="password" value="hunter2"></label>'
                          '<label><input type="checkbox" name="rememberMe"> Resta connesso</label>'
                          '<input type="submit" value="Accedi"></form>', "Accedi"),
    "/ap/otp": _html('<p>Inserisci il codice che ti abbiamo inviato</p><form><input name="otp" '
                     'autocomplete="one-time-code" maxlength="6"><button type="submit">Invia codice</button></form>',
                     "Verifica"),
    # Glovo's phone login: the dialling code is a read-only box that opens a country search, in English.
    "/it/login": _html('<form onsubmit="return false"><span id="flag">🇪🇸</span><input type="tel" placeholder="Prefisso" '
                       'aria-label="Prefisso" value="+34" readonly onclick="m.hidden = false; q.focus()">'
                       '<input type="tel" placeholder="Numero di telefono"><button type="submit">Continua con WhatsApp'
                       '</button></form><div id="m" hidden role="dialog"><input id="q" type="search" placeholder="Cerca un '
                       'Paese" oninput="for (const r of m.querySelectorAll(\'button\')) r.hidden = !r.innerText.includes'
                       '(this.value)">' + "".join(
                           f'<button type="button" onclick="document.querySelector(\'[aria-label=Prefisso]\').value = '
                           f'\'{code}\'; m.hidden = true">{name} ({code})</button>'
                           for name, code in [("Spain", "+34"), ("Italy", "+39"), ("Ivory Coast", "+225")]) +
                       "</div>", "Glovo"),
    "/captcha": _html('<form><p>Inserisci i caratteri che vedi</p><img src="/captcha.jpg" alt="captcha" width="200" '
                      'height="70"><input type="text" name="captchacharacters"><button type="submit">Continua'
                      "</button></form>", "Amazon.it"),
    # Glovo's second step: the SMS code in four boxes, a digit each, moving along as you type.
    "/it/login/code": _html("<h2>Ti abbiamo inviato un codice via SMS al +39 333 1234567</h2><form>"
                            + "".join(f'<input inputmode="numeric" maxlength="1" id="d{i}">' for i in range(4))
                            + "</form><script>document.querySelectorAll('input').forEach((b, i, all) => "
                              "b.addEventListener('input', () => all[i + 1] && all[i + 1].focus()))</script>",
                            "Glovo"),
    # Glovo's as it really is: boxes named code-0 … code-3, no maxlength.
    "/it/login/code2": _html("<h2>Inserisci il codice</h2><form>"
                             + "".join(f'<input type="text" aria-label="code-{i}">' for i in range(4))
                             + '<button type="submit">Continua</button></form>', "Glovo"),
    # Glovo after the code: ways to finish logging in, buttons only.
    "/it/login/ways": _html("<h2>Come vuoi accedere?</h2><button>Continua con la password</button>"
                            "<button>Continua con Facebook</button><a href='/it/it/torino/'>Torna a Glovo</a>",
                            "Glovo"),
    # A link to tap, nothing to type.
    "/it/login/link": _html("<h2>Controlla la tua email: ti abbiamo inviato un link per accedere</h2>", "Glovo"),
}


@pytest.mark.skipif(not Browser.available(), reason="Playwright's Chromium isn't installed")
async def test_real_chromium_scenes(tmp_path):
    from urllib.parse import urlparse
    browser = Browser(tmp_path / "browser")
    picture = '<svg xmlns="http://www.w3.org/2000/svg" width="200" height="200"><rect width="200" height="200"/></svg>'

    async def serve(route):
        path = urlparse(route.request.url).path
        if path.endswith(".jpg"):
            await route.fulfill(body=picture, content_type="image/svg+xml")
        else:
            await route.fulfill(body=SCENE_PAGES.get(path, _html("<p>Nothing</p>")), content_type="text/html")
    try:
        await (await browser._context("shop.test")).route("**/*", serve)
        owner = "errand:1"

        await browser.open(owner, "https://shop.test/s?k=lampada")
        scene = await browser.scene(owner)
        assert scene["kind"] == "results" and scene["query"] == "lampada" and scene["site"] == "shop.test"
        assert [(i["title"], i["price"]) for i in scene["items"][:2]] == \
            [("Lampada da tavolo FADO 1, bianco", "€19,95"), ("Lampada da tavolo FADO 2, bianco", "€29,95")]
        assert scene["items"][0]["image"] == "https://shop.test/lamp1.jpg"
        await browser.click(owner, scene["items"][0]["ref"])  # the scene's refs are the model's
        assert browser.where(owner)["url"] == "https://shop.test/p/lamp1"

        # A timetable: a row per train, its times, how long, its changes and price, named after the train.
        await browser.open(owner, "https://shop.test/trains")
        scene = await browser.scene(owner)
        assert scene["kind"] == "rows" and scene["items"] == []
        assert [(r["times"], r["title"], r["places"], r["detail"], r["price"]) for r in scene["rows"]] == [
            (["05:20", "06:14"], "Regionale Veloce 2713", ["Torino Porta Nuova", "Ivrea"], "54min", "7,10€"),
            (["05:54", "07:39"], "Regionale Veloce 2013", ["Torino Porta Nuova", "Ivrea"], "1h 45min · 1 cambio", "7,10€"),
            (["07:20", "08:23"], "Regionale Veloce 2717", ["Torino Porta Nuova", "Ivrea"], "1h 3min", "7,10€")]
        # The station field: typing in it taps it, types in the search it opens, the last letter as a keystroke.
        page = await browser.read(owner)
        field = re.search(r'\[(\d+)\] input:text "Partenza"', page).group(1)
        await browser.fill(owner, field, "Torino")
        assert "Torino Porta Nuova" in await browser.read(owner)
        await browser.click(owner, scene["rows"][1]["ref"])

        # A menu is a list too: each dish by its "+", named after it for the model and the live view.
        await browser.open(owner, "https://shop.test/stores/pizzeria")
        scene = await browser.scene(owner)
        assert scene["kind"] == "results"
        assert [(i["title"], i["price"]) for i in scene["items"]] == \
            [("margherita", "6,40 €"), ("diavola", "8,00 €"), ("capricciosa", "9,20 €")]
        page = await browser.read(owner)
        lines = page.splitlines()
        assert lines[lines.index("A dialog is open over the page:") + 1] == "Dove dobbiamo consegnare l'ordine?"
        assert lines.index("Under it:") < next(i for i, l in enumerate(lines) if "Increase quantity" in l)
        assert f'[{scene["items"][1]["ref"]}] button "Increase quantity" (for "diavola")' in page
        await browser.click(owner, scene["items"][1]["ref"])
        assert browser.last_action(owner)["label"] == "Increase quantity · diavola"

        await browser.open(owner, "https://shop.test/dp/B0LODGE")
        scene = await browser.scene(owner)
        assert scene["kind"] == "product"
        assert scene["product"] == {"title": "Lodge L8SK3", "price": "49.15 EUR",
                                    "image": "https://shop.test/lodge.jpg", "rating": 4.7}
        assert scene["signin"] is not None  # its "Accedi" link
        await browser.press_ref(owner, scene["signin"])
        assert browser.where(owner)["url"] == "https://shop.test/ap/signin"

        await browser.open(owner, "https://shop.test/ap/signin")
        scene = await browser.scene(owner)
        assert scene["kind"] == "login" and [f["kind"] for f in scene["form"]["fields"]] == ["username"]
        assert scene["form"]["submit"]["text"] == "Continua"
        await browser.put(owner, scene["form"]["fields"][0]["ref"], "me@example.it")
        await browser.press_ref(owner, scene["form"]["submit"]["ref"])
        assert browser.where(owner)["url"].startswith("https://shop.test/ap/password")
        assert browser.last_action(owner)["kind"] == "open"  # the user's typing isn't recorded as Aide's

        scene = await browser.scene(owner)
        form = scene["form"]
        assert scene["kind"] == "login" and form["fields"][0]["kind"] == "password" and form["fields"][0]["filled"]
        assert "hunter2" not in json.dumps(scene)
        assert form["remember"] and form["remembered"] is False and form["error"] == "Password errata"
        await browser.press_ref(owner, form["submit"]["ref"], tick=form["remember"])
        assert await browser._page(owner).title() == "remembered"

        await browser.open(owner, "https://shop.test/ap/otp")
        scene = await browser.scene(owner)
        assert scene["kind"] == "code" and scene["form"]["fields"][0]["kind"] == "code"

        # A dialling code: shown as a code with the user's suggested, set by picking the country from its list.
        await browser.open(owner, "https://shop.test/it/login")
        scene = await browser.scene(owner)
        dial, number = scene["form"]["fields"]
        assert scene["kind"] == "login" and number["kind"] == "phone"
        assert (dial["kind"], dial["value"], dial["suggested"]) == ("dial", "+34", "+39")
        await browser.put(owner, dial["ref"], "39")
        assert await browser._page(owner).locator("[aria-label=Prefisso]").input_value() == "+39"
        assert (await browser.scene(owner))["form"]["fields"][0]["value"] == "+39"
        assert await browser.fill(owner, dial["ref"], "+225") == "Set the dialling code to +225."  # the model's too
        assert await browser._page(owner).locator("[aria-label=Prefisso]").input_value() == "+225"

        # The SMS code in boxes: one code field, the code typed across the boxes.
        await browser.open(owner, "https://shop.test/it/login/code")
        scene = await browser.scene(owner)
        assert scene["kind"] == "code" and [f["kind"] for f in scene["form"]["fields"]] == ["code"]
        await browser.put(owner, scene["form"]["fields"][0]["ref"], "4821")
        assert await browser._page(owner).evaluate(
            "[...document.querySelectorAll('input')].map(b => b.value).join('')") == "4821"
        await browser.open(owner, "https://shop.test/it/login/code2")
        scene = await browser.scene(owner)
        assert [(f["kind"], f["label"]) for f in scene["form"]["fields"]] == [("code", "Code")]
        await browser.put(owner, scene["form"]["fields"][0]["ref"], "4821")
        assert await browser._page(owner).evaluate(
            "[...document.querySelectorAll('input')].map(b => b.value).join('')") == "4821"
        await browser.open(owner, "https://shop.test/it/login/ways")
        scene = await browser.scene(owner)
        assert scene["kind"] == "login" and scene["form"]["fields"] == []
        assert [c["text"] for c in scene["form"]["choices"]] == ["Continua con la password", "Continua con Facebook"]
        await browser.open(owner, "https://shop.test/it/login/link")
        scene = await browser.scene(owner)
        assert scene["kind"] == "code" and scene["form"]["fields"] == [] and scene["form"]["sent"]

        await browser.open(owner, "https://shop.test/captcha")
        scene = await browser.scene(owner)
        assert scene["kind"] == "captcha" and scene["captcha"]["kind"] == "text"
        assert scene["captcha"]["input_ref"] and scene["captcha"]["submit_ref"]
        shot, box = await browser.crop(owner, scene["captcha"]["ref"])
        assert shot[:2] == b"\xff\xd8" and 0 < box["width"] < 1 and 0 <= box["y"] < 1
    finally:
        await browser.stop()


class ErrandPush:
    def __init__(self):
        self.sent = []

    async def send_errand(self, errand_id, conversation_id, title, body, level=None):
        self.sent.append((errand_id, title))
        return True


class FakeRun:
    def __init__(self, reaches: bool):
        self.reaches, self.asked, self.away = reaches, [], False

    def start(self, detail):
        pass

    def step(self, detail):
        pass

    async def needs_you(self, detail):
        self.asked.append(detail)
        return self.reaches

    def put_away(self):
        self.away = True


class ErrandLive:
    def __init__(self, reaches: bool):
        self.reaches, self.runs, self.handed = reaches, [], []

    def errand(self, errand_id, conversation, title, site=None):
        self.runs.append(FakeRun(self.reaches))
        return self.runs[-1]

    def handed_over(self, conversation):
        self.handed.append(conversation)


@pytest.mark.parametrize("reaches", [True, False])
async def test_a_login_is_one_notification(env, reaches):
    """The errand's activity says it needs you with its alert; the errand's own push only goes without one."""
    make, _, _ = env
    runner, _, _ = make([
        calls(("open_page", {"url": "https://glovoapp.com/login"})),
        calls(("need_user", {"why": "login", "reason": "Log in to Glovo."})),
    ])
    runner.push, runner.live = ErrandPush(), ErrandLive(reaches)
    runner.start("Order a pizza", "Pizza", "glovoapp.com", CONVERSATION)
    assert runner.live.handed == [CONVERSATION]  # the chat turn's activity hands over to the errand's
    e = await next_phase(runner)
    assert e["status"] == "needs_you" and runner.live.runs[0].asked == ["Log in to Glovo."]
    assert runner.push.sent == ([] if reaches else [(e["id"], "Aide needs you on glovoapp.com")])


async def test_an_errand_waiting_too_long_puts_its_activity_away(env):
    make, db, _ = env
    runner, _, _ = make([
        calls(("open_page", {"url": "https://glovoapp.com/login"})),
        calls(("need_user", {"why": "login", "reason": "Log in to Glovo."})),
    ])
    runner.push, runner.live = ErrandPush(), ErrandLive(True)
    runner.start("Order a pizza", "Pizza", "glovoapp.com", CONVERSATION)
    e = await next_phase(runner)
    run = runner.live.runs[0]
    await runner._check()
    assert not run.away  # not yet
    db.conn.execute("UPDATE errands SET updated_at = '2020-01-01T00:00:00+00:00' WHERE id = ?", (e["id"],))
    await runner._check()
    assert run.away and e["id"] not in runner._runs
    assert runner.store.get(e["id"])["status"] == "needs_you"  # still waiting in its chat


def test_shop_pictures_are_asked_for_big():
    from aide.browser import sharp_image
    nike = "https://static.nike.com/a/images/t_PDP_144_v1/f_auto,q_auto:eco/ae08/AIR+ZOOM+ALPHAFLY+NEXT%25+3.png"
    assert sharp_image(nike) == nike.replace("t_PDP_144_v1", "t_PDP_1280_v1")
    amazon = "https://m.media-amazon.com/images/I/61p4sgpkqKL._AC_SX296_SY426_FMwebp_QL65_.jpg"
    assert sharp_image(amazon) == "https://m.media-amazon.com/images/I/61p4sgpkqKL._AC_SL1200_.jpg"
    assert sharp_image("https://m.media-amazon.com/images/I/61p4sgpkqKL.jpg").endswith("61p4sgpkqKL.jpg")
    assert sharp_image("https://shop.it/a.jpg?width=300&v=2") == "https://shop.it/a.jpg?width=1200&v=2"
    assert sharp_image("https://shop.it/a.jpg?w=1600") == "https://shop.it/a.jpg?w=1600"
    assert sharp_image("https://shop.it/a.jpg") == "https://shop.it/a.jpg"
    assert sharp_image(None) is None


class FakeUnito:
    """The Esse3 reader's UniTo session, as `unito_login` uses it."""

    def __init__(self, fails=None):
        self.fails, self.handoffs = fails, []

    async def handoff(self, url, user_agent=None):
        if self.fails:
            raise self.fails
        self.handoffs.append((url, user_agent))
        return [{"name": "shib_idp_session", "value": "x", "url": "https://idp.unito.it/"}]


class UnitoBrowser(FakeBrowser):
    def __init__(self):
        super().__init__({**PAGES,
                          "https://edumeter.unito.it/": ("Edumeter", "Questionari da compilare", {}),
                          "https://idp.unito.it/idp/login": ("Accedi", "Nome utente Password", {})})
        self.cookies, self.forgot = [], []

    async def user_agent(self):
        return "UA"

    async def add_cookies(self, site, cookies):
        self.cookies.append((site, cookies))

    async def forget(self, site):
        self.forgot.append(site)
        return True


def unito_runner(tmp_path, script, session):
    from types import SimpleNamespace
    db = Database(":memory:")
    browser = UnitoBrowser()
    runner = ErrandRunner(ErrandStore(db.conn, ROME), browser, FakeClient(script), "m", CONVERSATION,
                          photos=PhotoStore(tmp_path / "photos"), audit=db.audit)
    runner.agent = Agent(FakeClient([]), db, ToolRegistry(errand_tools(runner, lambda: CONVERSATION)), model="m",
                         tz=ROME, photos=runner.photos)
    runner.esse3 = SimpleNamespace(session=session)
    return runner, browser


async def test_an_errand_on_unito_logs_in_with_the_saved_login(tmp_path):
    session = FakeUnito()
    runner, browser = unito_runner(tmp_path, [
        calls(("open_page", {"url": "https://edumeter.unito.it/"})),
        calls(("finish", {"result": "Filled in, waiting for your OK.", "ok": True})),
    ], session)
    runner.start("Fill in the Edumeter", "Edumeter", None, CONVERSATION)
    e = await next_phase(runner)
    assert e["status"] == "done"
    assert session.handoffs == [("https://esse3.unito.it/auth/studente/Appelli/BachecaPrenotazioni.do", "UA")]
    assert browser.cookies[0][0] == "unito.it"
    assert browser.forgot == ["unito.it"]  # the login doesn't outlive the errand


async def test_a_unito_login_page_is_passed_with_the_saved_login(tmp_path):
    session = FakeUnito()
    runner, browser = unito_runner(tmp_path, [
        calls(("need_user", {"why": "login", "reason": "Log in to UniTo."})),
        calls(("finish", {"result": "Done.", "ok": True})),
    ], session)
    e = runner.start("Fill in the Edumeter", "Edumeter", None, CONVERSATION)
    browser.at[f"errand:{e['id']}"] = "https://idp.unito.it/idp/login"  # got there through a link
    e = await next_phase(runner)
    assert e["status"] == "done" and len(session.handoffs) == 1
    assert "saved UniTo login" in json.dumps(runner.client.requests[1]["messages"])


async def test_a_login_asked_after_the_saved_login_passed_is_read_again_first(tmp_path):
    """#40 asked for a login on my.unito.it while the redirect was still landing: it's told to read again, once."""
    session = FakeUnito()
    runner, browser = unito_runner(tmp_path, [
        calls(("need_user", {"why": "login", "reason": "Log in to UniTo."})),
        calls(("open_page", {"url": "https://edumeter.unito.it/"})),
        calls(("need_user", {"why": "login", "reason": "Log in to MyUniTo."})),
        calls(("need_user", {"why": "login", "reason": "Still a login form."})),
    ], session)
    e = runner.start("Fill in the Edumeter", "Edumeter", None, CONVERSATION)
    browser.at[f"errand:{e['id']}"] = "https://idp.unito.it/idp/login"
    e = await next_phase(runner)
    assert "already logged in" in json.dumps(runner.client.requests[3]["messages"])
    assert (e["status"], e["why"]) == ("needs_you", "login") and len(session.handoffs) == 1


async def test_a_forms_confirm_shows_the_whole_page_and_no_empty_total(tmp_path):
    runner, browser = unito_runner(tmp_path, [
        calls(("open_page", {"url": "https://edumeter.unito.it/"})),
        calls(("ask_confirm", {"summary": "Send the questionnaire: all 4", "ref": "9", "total": "", "items": []})),
    ], FakeUnito())
    shots = []
    async def screenshot(owner, sharp=False, whole=False):
        shots.append(whole)
        return b"\xff\xd8\xff fake jpeg"
    browser.screenshot = screenshot
    browser.pages["https://edumeter.unito.it/"][2]["9"] = {"text": "Invia", "tag": "button"}
    runner.start("Fill in the Edumeter", "Edumeter", None, CONVERSATION)
    e = await next_phase(runner)
    assert e["status"] == "waiting_confirm" and e["reason"] == "Send the questionnaire: all 4"
    assert shots == [True]


async def test_without_a_unito_login_the_user_logs_in(tmp_path):
    from aide.unito import NoLogin
    runner, browser = unito_runner(tmp_path, [
        calls(("open_page", {"url": "https://edumeter.unito.it/"})),
        calls(("need_user", {"why": "login", "reason": "Log in to UniTo."})),
    ], FakeUnito(fails=NoLogin("none")))
    runner.start("Fill in the Edumeter", "Edumeter", None, CONVERSATION)
    e = await next_phase(runner)
    assert (e["status"], e["why"]) == ("needs_you", "login")
    assert browser.cookies == [] and browser.forgot == []


def test_about_user_gives_an_errand_the_notes_and_the_transcript():
    """A form asking about the user (Edumeter's credits so far) is filled from what Aide knows, not guessed."""
    from aide.errands import about_user_text
    db = Database(":memory:")
    db.conn.execute("INSERT INTO memory (text, created_at) VALUES ('Studies at SME, UniTo', '2026-11-01')")
    db.conn.execute("INSERT INTO memory (text, created_at, agent) VALUES ('Secretary only', '2026-11-01', 'secretary')")

    class Reader:
        def transcript(self):
            return [{"name": "Statistics", "year": 1, "credits": 9, "status": "passed", "grade": "28",
                     "passed_on": "2026-02-03"},
                    {"name": "Microeconomics", "year": 1, "credits": 6, "status": "passed", "grade": "27",
                     "passed_on": None},
                    {"name": "Macroeconomics", "year": 2, "credits": 9, "status": "planned", "grade": None,
                     "passed_on": None}]

    text = about_user_text(db.conn, Reader())
    assert "Studies at SME" in text and "Secretary only" not in text  # only the shared notes
    assert "2 exams passed; credits earned so far" in text and ": 15, of 24 in the plan" in text
    assert "average 27.60" in text and text.index("transcript") < text.index("Studies at SME")  # the form's part first
    assert "- Statistics (year 1, 9 CFU): 28, 2026-02-03" in text and "- Macroeconomics (year 2, 9 CFU)" in text
    assert "No transcript" in about_user_text(db.conn, None)
    db.close()


async def test_a_restart_forgets_the_unito_login_unless_a_sign_up_waits(tmp_path):
    runner, browser = unito_runner(tmp_path, [], FakeUnito())
    task = asyncio.create_task(runner.run())
    await asyncio.sleep(0.05)
    task.cancel()
    assert browser.forgot == ["unito.it"]
    runner, browser = unito_runner(tmp_path, [], FakeUnito())
    monkey = runner.store.by_status
    runner.store.by_status = lambda status: [{"id": 1, "esse3": {"action": "book"}}] if status == "queued" else monkey(status)
    runner._work = lambda: asyncio.sleep(1)  # the queued one isn't run here
    task = asyncio.create_task(runner.run())
    await asyncio.sleep(0.05)
    task.cancel()
    assert browser.forgot == []
