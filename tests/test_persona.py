"""How Aide talks to the user (persona.py, docs/API.md "Personality")."""

from aide.persona import DEFAULT
from test_api import AUTH, call, done, env  # noqa: F401  (the fixture)


def test_the_app_edits_and_undoes_the_personality(env):
    client, _, _ = env()
    start = client.get("/v1/persona", headers=AUTH).json()
    assert start == {"text": DEFAULT, "by": None, "updated_at": None, "default": DEFAULT, "can_undo": False}
    after = client.put("/v1/persona", json={"text": "# Me\n- Call him Fil."}, headers=AUTH).json()
    assert after["text"] == "# Me\n- Call him Fil." and after["by"] == "user" and after["can_undo"]
    assert client.put("/v1/persona", json={"text": "x" * 4001}, headers=AUTH).status_code == 400
    back = client.post("/v1/persona/undo", headers=AUTH).json()
    assert back["text"] == DEFAULT and not back["can_undo"]
    assert client.post("/v1/persona/undo", headers=AUTH).status_code == 404
    client.put("/v1/persona", json={"text": "- Formal."}, headers=AUTH)
    reset = client.put("/v1/persona", json={"text": "  "}, headers=AUTH).json()
    assert reset["text"] == DEFAULT and reset["by"] is None and reset["can_undo"]  # the reset can be undone


def test_aide_changes_its_style_when_asked_and_every_turn_reads_it(env):
    client, agent, _ = env([call("change_style", text="# How I talk\n- Call you Fil.", change="calls you Fil"),
                            done("Fil it is."), done("Hi Fil.")])
    requests = []
    create = agent.client.beta.messages.create

    async def spy(**kwargs):
        requests.append(kwargs)
        return await create(**kwargs)
    agent.client.beta.messages.create = spy

    assert "Use your first name" in agent._system()[1]["text"]  # the default, after the fixed rules
    client.post("/v1/chat", json={"text": "call me Fil"}, headers=AUTH)
    body = client.get("/v1/persona", headers=AUTH).json()
    assert body["text"] == "# How I talk\n- Call you Fil." and body["by"] == "aide"
    client.post("/v1/chat", json={"text": "hi"}, headers=AUTH)
    system = requests[-1]["system"]
    assert "Call you Fil." in system[1]["text"] and "cache_control" not in system[1]  # no breakpoint of its own
