"""Tool registry. Tools are the only code that touches external services."""

from dataclasses import dataclass
from typing import Any, Awaitable, Callable

ToolHandler = Callable[..., Awaitable[str]]


class ToolOutput(str):
    """A tool result: the text the model reads, plus data the app shows as cards under the reply.

    `attachment` is one docs/API.md attachment, e.g. {"type": "reminders", "reminders": [...]}.
    `image` is a picture the model sees with the text (a browser screenshot): {"media_type", "data" (base64)};
    `images` all of them when there are several (a whole page in pieces), `image` then the first.
    `page` is a small JPEG (base64) of the page Aide is browsing in chat, for the app to show while it works (#77).
    `posted`: a confirmed action that posts this same text in the chat itself, with its card, so the chat doesn't
    show it a second time as the Confirm's answer.
    """

    attachment: dict | None
    image: dict | None
    images: list[dict]
    page: str | None
    posted: bool

    def __new__(cls, text: str, attachment: dict | None = None, image: dict | None = None,
                images: list[dict] | None = None, page: str | None = None, posted: bool = False):
        out = super().__new__(cls, text)
        out.attachment = attachment
        out.page = page
        out.posted = posted
        out.images = list(images) if images else ([image] if image else [])
        out.image = out.images[0] if out.images else None
        return out


class Described(str):
    """What a queued action will do: the line everyone reads, plus `detail`, the same as data for the app to draw
    (an email with its whole text). `detail` needs a `kind`."""

    detail: dict | None

    def __new__(cls, text: str, detail: dict | None = None):
        out = super().__new__(cls, text)
        out.detail = detail
        return out


def drawn(detail: dict | None) -> dict:
    """The keys a queued action's `detail` adds to its row in the API (`pending`, `/v1/approvals`). An email comes as
    `mail`, not `detail`: apps from before it leave an action with a `detail` to an errand's own card."""
    if not detail:
        return {}
    if detail.get("kind") == "mail":
        return {"mail": {k: v for k, v in detail.items() if k != "kind"}}
    return {"detail": detail}


@dataclass(frozen=True)
class Tool:
    name: str
    description: str
    input_schema: dict
    handler: ToolHandler
    # confirm=True: the agent queues the call and runs it only after the user's OK.
    # describe(**args) says in one line what will happen, and raises if it can't happen. A `Described` line also
    # carries the data the app draws instead.
    confirm: bool = False
    describe: ToolHandler | None = None
    # Argument naming what the action changes (e.g. event_id). A newly queued action on the
    # same target replaces older queued ones, so "no, make it 2pm" doesn't leave both waiting.
    target_arg: str | None = None
    # step(args) says in a few words what the call is doing ("Searching the web for …"), shown live in the app
    # while it runs; None (or no step) shows nothing.
    step: Callable[[dict], str | None] | None = None

    def definition(self) -> dict:
        return {
            "name": self.name,
            "description": self.description,
            "input_schema": self.input_schema,
            "strict": True,
        }


class ToolRegistry:
    def __init__(self, tools: list[Tool]):
        # Keep insertion order: a stable tool list keeps the prompt cache warm.
        self._tools = {t.name: t for t in tools}

    def __iter__(self):
        return iter(self._tools.values())

    def definitions(self) -> list[dict]:
        return [t.definition() for t in self._tools.values()]

    def get(self, name: str) -> Tool:
        tool = self._tools.get(name)
        if tool is None:
            raise KeyError(f"unknown tool {name!r}")
        return tool

    async def call(self, name: str, args: dict[str, Any]) -> str:
        return await self.get(name).handler(**args)
