import re
from datetime import timedelta
from types import SimpleNamespace
from zoneinfo import ZoneInfo

import pytest

from aide.agent import Agent, _drop_old_thinking
from aide.db import Database
from aide.tools import Tool, ToolRegistry


class Block(SimpleNamespace):
    def to_dict(self):
        return dict(vars(self))


def text(t):
    return Block(type="text", text=t)


def tool_use(id, name, input):
    return Block(type="tool_use", id=id, name=name, input=input)


class FakeClient:
    """Stands in for AsyncAnthropic: returns scripted responses and records requests."""

    def __init__(self, responses):
        self.responses = list(responses)
        self.requests = []
        self.beta = SimpleNamespace(messages=SimpleNamespace(create=self._create))

    async def _create(self, **kwargs):
        self.requests.append(kwargs)
        stop_reason, content = self.responses.pop(0)
        return SimpleNamespace(stop_reason=stop_reason, content=content)


async def echo(word: str) -> str:
    return word.upper()


async def boom() -> str:
    raise RuntimeError("calendar down")


TOOLS = ToolRegistry([
    Tool("echo", "Echo", {"type": "object", "properties": {"word": {"type": "string"}},
                          "required": ["word"], "additionalProperties": False}, echo),
    Tool("boom", "Fails", {"type": "object", "properties": {}, "required": [],
                           "additionalProperties": False}, boom),
])


@pytest.fixture
def db():
    d = Database(":memory:")
    yield d
    d.close()


def make_agent(db, responses):
    client = FakeClient(responses)
    return Agent(client, db, TOOLS, model="fast-model", delegate=False, smart_model="smart-model"), client


async def test_plain_reply_is_stored(db):
    agent, _ = make_agent(db, [("end_turn", [text("hi there")])])
    assert await agent.reply("discord", "hello") == "hi there"
    conv = db.current_conversation("discord", timedelta(hours=1))
    user, assistant = db.history(conv)
    assert re.fullmatch(r"\[\w{3} \d{2} \w{3} \d{4} \d{2}:\d{2}\] hello", user["content"])
    assert assistant == {"role": "assistant", "content": [{"type": "text", "text": "hi there"}]}


async def test_tool_loop_runs_tools_and_returns_results_together(db):
    agent, client = make_agent(db, [
        ("tool_use", [tool_use("t1", "echo", {"word": "a"}), tool_use("t2", "boom", {})]),
        ("end_turn", [text("done")]),
    ])
    assert await agent.reply("discord", "go") == "done"

    results = client.requests[1]["messages"][-1]
    assert results["role"] == "user"
    assert [{k: v for k, v in b.items() if k != "cache_control"} for b in results["content"]] == [
        {"type": "tool_result", "tool_use_id": "t1", "content": "A", "is_error": False},
        {"type": "tool_result", "tool_use_id": "t2", "content": "Error: calendar down", "is_error": True},
    ]
    audit = db.conn.execute("SELECT tool, error FROM audit_log ORDER BY id").fetchall()
    assert [tuple(r) for r in audit] == [("echo", 0), ("boom", 1)]


async def test_history_is_replayed_on_next_turn(db):
    agent, client = make_agent(db, [("end_turn", [text("one")]), ("end_turn", [text("two")])])
    await agent.reply("discord", "first")
    await agent.reply("discord", "second")
    roles = [m["role"] for m in client.requests[1]["messages"]]
    assert roles == ["user", "assistant", "user"]


async def test_failed_turn_leaves_history_untouched(db):
    agent, _ = make_agent(db, [("tool_use", [tool_use("t1", "echo", {"word": "a"})])])
    with pytest.raises(IndexError):  # scripted client runs out mid-loop, like an API failure
        await agent.reply("discord", "go")
    conv = db.current_conversation("discord", timedelta(hours=1))
    assert db.history(conv) == []


async def test_cut_off_tool_use_gets_a_result(db):
    agent, _ = make_agent(db, [("max_tokens", [text("partial"), tool_use("t1", "echo", {"word": "a"})])])
    assert "cut off" in await agent.reply("discord", "go")
    conv = db.current_conversation("discord", timedelta(hours=1))
    last = db.history(conv)[-1]
    assert last["content"][0]["tool_use_id"] == "t1"


async def test_reset_starts_fresh_conversation(db):
    agent, client = make_agent(db, [("end_turn", [text("one")]), ("end_turn", [text("two")])])
    await agent.reply("discord", "first")
    agent.reset("discord")
    await agent.reply("discord", "second")
    assert len(client.requests[1]["messages"]) == 1


async def test_request_is_cache_friendly(db):
    agent, client = make_agent(db, [("end_turn", [text("x")]), ("end_turn", [text("y")])])
    await agent.reply("discord", "a")
    await agent.reply("discord", "b")
    first, second = client.requests
    assert first["system"] == second["system"]
    assert first["system"][0]["cache_control"] == {"type": "ephemeral", "ttl": "1h"}
    assert first["tools"] == second["tools"]
    assert second["messages"][-1]["content"][-1]["cache_control"] == {"type": "ephemeral"}
    assert "fallbacks" not in first


async def test_cache_breakpoint_does_not_leak_into_history(db):
    agent, _ = make_agent(db, [("end_turn", [text("x")])])
    await agent.reply("discord", "a")
    conv = db.current_conversation("discord", timedelta(hours=1))
    first = db.history(conv)[0]
    assert isinstance(first["content"], str) and first["content"].endswith("] a")


async def test_think_switches_model_until_new_conversation(db):
    agent, client = make_agent(db, [("end_turn", [text("x")])] * 4)
    await agent.reply("discord", "a")
    agent.think("discord")
    await agent.reply("discord", "b")
    await agent.reply("discord", "c")
    agent.reset("discord")
    await agent.reply("discord", "d")
    assert [r["model"] for r in client.requests] == ["fast-model", "smart-model", "smart-model", "fast-model"]


async def test_message_is_stamped_in_local_time(db):
    from zoneinfo import ZoneInfo
    client = FakeClient([("end_turn", [text("x")])])
    agent = Agent(client, db, TOOLS, model="m", delegate=False, tz=ZoneInfo("Pacific/Kiritimati"))  # UTC+14
    await agent.reply("discord", "hi")
    stamp = client.requests[0]["messages"][-1]["content"][0]["text"]
    from datetime import datetime
    assert stamp.startswith(f"[{datetime.now(ZoneInfo('Pacific/Kiritimati')):%a %d %b %Y %H:}")


async def test_stamp_says_where_the_phone_is(db):
    client = FakeClient([("end_turn", [text("x")]), ("end_turn", [text("y")])])
    agent = Agent(client, db, TOOLS, model="m", delegate=False)

    async def where():
        return "phone near Piazza Castello 34, Torino, 5 min ago"

    agent.whereabouts = where
    await agent.reply("discord", "how long from home?")
    stamp = client.requests[0]["messages"][-1]["content"][0]["text"]
    assert stamp.endswith(", phone near Piazza Castello 34, Torino, 5 min ago] how long from home?")

    async def nowhere():
        return None

    agent.whereabouts = nowhere
    await agent.reply("discord", "and now?")
    assert client.requests[1]["messages"][-1]["content"][0]["text"].endswith("] and now?")
    assert "phone" not in client.requests[1]["messages"][-1]["content"][0]["text"]


async def test_stamp_carries_the_agents_context_fresh_each_message(db):
    # Coach's food today: an old tool result in the chat may say lower targets (a run uploaded later raises them)
    client = FakeClient([("end_turn", [text("x")]), ("end_turn", [text("y")])])
    agent = Agent(client, db, TOOLS, model="m", delegate=False)
    eaten = iter(["2690/2450 kcal", "2690/2930 kcal (targets include +481 kcal from workouts]"])
    agent.context = lambda a: "food today: " + next(eaten) if a == "aide" else None
    await agent.reply("discord", "what can I eat?")
    assert client.requests[0]["messages"][-1]["content"][0]["text"].endswith(
        ", food today: 2690/2450 kcal] what can I eat?")
    await agent.reply("discord", "and now?")
    stamp = client.requests[1]["messages"][-1]["content"][0]["text"]
    assert stamp.endswith("food today: 2690/2930 kcal (targets include +481 kcal from workouts)] and now?")
    assert [m["text"] for m in agent.visible_history("discord")][-2] == "and now?"  # the app never shows it


def test_a_search_match_is_cut_around_the_words():
    from aide.agent import _snippet
    text = "We talked about a lot of things before this. " * 3 + "The dentist is on Friday at 10.\n\nThen " + "more words after it here. " * 4
    cut = _snippet(text, "dentist")
    assert cut.startswith("…") and cut.endswith("…") and "The dentist is on Friday" in cut
    assert len(cut) < 130 and "\n" not in cut
    assert _snippet("dentist friday", "friday") == "dentist friday"


def test_drop_old_thinking_keeps_everything_else():
    history = [
        {"role": "user", "content": "q"},
        {"role": "assistant", "content": [{"type": "thinking", "thinking": "", "signature": "s"},
                                          {"type": "tool_use", "id": "t1", "name": "echo", "input": {}}]},
        {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "t1", "content": "r"}]},
        {"role": "assistant", "content": [{"type": "redacted_thinking", "data": "x"}]},
        {"role": "user", "content": "q2"},
        {"role": "assistant", "content": "plain"},
    ]
    before = repr(history)
    out = _drop_old_thinking(history)
    assert out[1]["content"] == [{"type": "tool_use", "id": "t1", "name": "echo", "input": {}}]
    assert out[3]["content"] == [{"type": "text", "text": "(no reply)"}]  # thinking only: still a message
    assert [out[i] for i in (0, 2, 4, 5)] == [history[i] for i in (0, 2, 4, 5)]
    assert repr(history) == before  # a copy: stored history is untouched


async def test_old_thinking_is_not_sent_on_later_turns(db):
    thinking = Block(type="thinking", thinking="", signature="sig")
    agent, client = make_agent(db, [
        ("tool_use", [thinking, tool_use("t1", "echo", {"word": "a"})]),
        ("end_turn", [text("done")]),
        ("end_turn", [text("again")]),
    ])
    await agent.reply("discord", "first")
    await agent.reply("discord", "second")
    kinds = lambda request: [b.get("type") for m in request["messages"] if isinstance(m["content"], list)  # noqa: E731
                             for b in m["content"]]
    assert "thinking" in kinds(client.requests[1])  # within the turn it goes back
    assert "thinking" not in kinds(client.requests[2])  # the next turn leaves it out
    assert "tool_use" in kinds(client.requests[2])
    conv = db.current_conversation("discord", timedelta(hours=1))
    assert db.history(conv)[1]["content"][0]["type"] == "thinking"  # stored whole


def test_before_dawn_tomorrow_is_the_coming_morning(small_hours):
    # 01:33 on Saturday: "domani mattina" is Saturday morning, not Sunday (2026-11-28)
    from datetime import datetime
    from zoneinfo import ZoneInfo

    _small_hours = small_hours
    rome = ZoneInfo("Europe/Rome")
    hint = _small_hours(datetime(2026, 11, 28, 1, 33, tzinfo=rome))
    assert "Sat 28 Nov" in hint and "tomorrow" in hint
    assert _small_hours(datetime(2026, 11, 28, 4, 59, tzinfo=rome))
    assert _small_hours(datetime(2026, 11, 28, 5, 0, tzinfo=rome)) == ""
    assert _small_hours(datetime(2026, 11, 27, 23, 30, tzinfo=rome)) == ""


async def test_old_turns_of_a_long_chat_are_summarised_ahead(db):
    agent, client = make_agent(db, [("end_turn", [text("They booked the dentist for Friday.")])])
    row = db.home_conversation("aide")
    for i in range(29):
        db.append_turn(row["id"], "app", [{"role": "user", "content": f"q{i}"},
                                          {"role": "assistant", "content": [{"type": "text", "text": f"a{i}"}]}])
    # 29 turns: the window leaves out none until the 30th, when 10 go: summarised now, before that turn.
    agent._summarise_ahead(db.app_conversation(row["public_id"]), db.history(row["id"]), 20, 10)
    await agent._summarising[row["id"]]
    row = db.app_conversation(row["public_id"])
    assert (row["summary"], row["summary_turns"]) == ("They booked the dentist for Friday.", 10)
    sent = client.requests[0]["messages"][0]["content"]
    assert "User: q0" in sent and "User: q9" in sent and "q10" not in sent
    agent._summarise_ahead(row, db.history(row["id"]), 20, 10)  # already covered: nothing asked
    assert row["id"] not in agent._summarising and len(client.requests) == 1


async def test_a_lone_thumb_answers_the_last_reply(db):
    """#60: 👍 on its own (a long press, or typed) reaches the model as yes, and shows back as the emoji."""
    agent, client = make_agent(db, [("end_turn", [text("Add it to your calendar?")]), ("end_turn", [text("Added.")])])
    await agent.reply("discord", "lunch with Marco friday")
    await agent.reply("discord", "👍🏻")
    sent = client.requests[1]["messages"][-1]["content"]
    sent = sent if isinstance(sent, str) else "".join(b.get("text", "") for b in sent)
    assert "reacted 👍 to your last message: yes" in sent
    shown = agent.visible_history("discord")
    assert [(m["role"], m["text"], m.get("reaction")) for m in shown] == [
        ("user", "lunch with Marco friday", None), ("assistant", "Add it to your calendar?", None),
        ("user", "👍", "👍"), ("assistant", "Added.", None)]


async def test_a_thumb_in_a_sentence_is_just_text(db):
    agent, client = make_agent(db, [("end_turn", [text("ok")])])
    await agent.reply("discord", "👍 thanks")
    sent = client.requests[0]["messages"][-1]["content"]
    sent = sent if isinstance(sent, str) else "".join(b.get("text", "") for b in sent)
    assert "reacted" not in sent and "👍 thanks" in sent


async def test_turns_in_different_chats_run_at_once_and_one_chat_takes_turns(db):
    """Each chat has its own lock and each turn its own state (2026-12-21: one lock made three questions wait)."""
    import asyncio
    started, release, seen = [], asyncio.Event(), {}

    async def hold(word: str) -> str:
        started.append(word)
        await asyncio.wait_for(release.wait(), 2)  # a single lock for every chat would never get here twice
        seen[word] = agent._conversation  # each turn still sees its own chat
        return word

    tools = ToolRegistry([Tool("hold", "Hold", {"type": "object", "properties": {"word": {"type": "string"}},
                                                "required": ["word"], "additionalProperties": False}, hold)])
    client = FakeClient([])
    agent = Agent(client, db, tools, model="fast-model", delegate=False)
    a, b = agent.new_conversation()["id"], agent.new_conversation()["id"]

    async def create(**kwargs):  # each chat's model calls hold with its own word, then answers
        said = str(kwargs["messages"])
        word = "a" if "first" in said else "b"
        if "tool_result" in str(kwargs["messages"][-1]):
            return SimpleNamespace(stop_reason="end_turn", content=[text(f"done {word}")])
        return SimpleNamespace(stop_reason="tool_use", content=[tool_use(f"t{word}", "hold", {"word": word})])
    client.beta.messages.create = create

    first = asyncio.create_task(agent.reply("app", "first", a))
    second = asyncio.create_task(agent.reply("app", "second", b))
    for _ in range(100):
        if len(started) == 2:
            break
        await asyncio.sleep(0.01)
    assert sorted(started) == ["a", "b"]  # both chats are in their turn together
    release.set()
    assert await first == "done a" and await second == "done b"
    assert seen == {"a": a, "b": b}

    # Two messages in one chat: the second waits for the first.
    release.clear()
    started.clear()
    one = asyncio.create_task(agent.reply("app", "first", a))
    two = asyncio.create_task(agent.reply("app", "first again", a))
    await asyncio.sleep(0.1)
    assert started == ["a"]
    release.set()
    await one
    await two
    assert started == ["a", "a"]


async def test_a_queued_action_only_replaces_one_on_the_same_kind_of_thing():
    async def act(**_):
        return "done"
    number = {"type": "object", "properties": {}}
    tools = ToolRegistry([Tool("delete_lecture", "l", number, act, confirm=True, target_arg="lecture_id"),
                          Tool("delete_meal", "d", number, act, confirm=True, target_arg="meal_id")])
    db = Database(":memory:")
    agent = Agent(FakeClient([]), db, tools, model="m", delegate=False, tz=ZoneInfo("Europe/Rome"))
    await agent._run_tool("aide", "main", "delete_lecture", {"lecture_id": 3})
    await agent._run_tool("aide", "main", "delete_meal", {"meal_id": 3})
    assert [a["tool"] for a in db.pending_actions("main", timedelta(hours=1))] == ["delete_lecture", "delete_meal"]
    await agent._run_tool("aide", "main", "delete_meal", {"meal_id": 3})
    assert [a["tool"] for a in db.pending_actions("main", timedelta(hours=1))] == ["delete_lecture", "delete_meal"]
    db.close()


def confirming(db, act):
    tools = ToolRegistry([Tool("send", "s", {"type": "object", "properties": {"to": {"type": "string"}},
                                             "required": ["to"], "additionalProperties": False}, act, confirm=True)])
    return Agent(FakeClient([]), db, tools, model="fast-model", delegate=False)


async def test_an_action_is_claimed_before_it_runs(db):
    sent = []

    async def send(to: str) -> str:
        sent.append(to)
        # Meanwhile the model tries to cancel both: the one running can't be, the next one can and then doesn't run.
        assert db.cancel_pending("main", [first, second]) == 1
        return f"Sent to {to}"

    agent = confirming(db, send)
    first, _ = db.add_pending("main", "send", {"to": "a"}, "Send to a")
    second, _ = db.add_pending("main", "send", {"to": "b"}, "Send to b")
    assert await agent.confirm("main") == "✓ Sent to a"
    assert sent == ["a"]
    assert db.pending_status(first, timedelta(hours=1)) == "done"


async def test_an_action_cut_off_by_a_restart_is_not_run_again(db):
    async def send(to: str) -> str:
        raise AssertionError("run again")

    agent = confirming(db, send)
    action, _ = db.add_pending("main", "send", {"to": "a"}, "Send to a")
    assert db.claim_pending(action)  # the stop came while it ran
    agent.recover_interrupted()
    assert db.pending_status(action, timedelta(hours=1)) == "failed"
    assert await agent.confirm("main", [action]) == "Nothing is waiting for confirmation."
    shown = agent.visible_history("main")
    assert len(shown) == 1 and "may have gone through" in shown[0]["text"]


async def test_a_turn_that_failed_after_a_change_is_kept(db):
    async def create_event(title: str) -> str:
        return f"Added {title}"

    tools = ToolRegistry([Tool("create_event", "c", {"type": "object", "properties": {"title": {"type": "string"}},
                                                     "required": ["title"], "additionalProperties": False},
                               create_event)])
    client = FakeClient([("tool_use", [tool_use("t1", "create_event", {"title": "Dentist"})])])  # then it runs out
    agent = Agent(client, db, tools, model="fast-model", delegate=False)
    reply = await agent.reply("discord", "add the dentist")
    assert "already happened" in reply and "Added Dentist" in reply
    history = db.history(db.current_conversation("discord", timedelta(hours=1)))
    assert [m["role"] for m in history] == ["user", "assistant", "user", "assistant"]
    assert history[-1]["content"][0]["text"] == reply
