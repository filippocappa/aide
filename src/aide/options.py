"""Multiple-choice options that don't give the answer away (2026-12-01). The right option was the longest one in two
thirds of the questions, in topic pages and lessons alike, and a topic page's key was B over half the time (its
prompt's example said **B**). `tell` finds a right option that stands out by its length; the notebook
(`NotebookWorker.even_options`) and the lessons (`LessonStore._even`) have the smart model rewrite those, and a page's
keys are dealt over the letters (`deal`) like cards, so none runs on.

`python -m aide.options "business law"` (`--lessons`: only the lessons' checks; `--mocks`: only the mock exams Aide
wrote, done for macroeconomics 2026-12-01) evens out one course's pages and lessons as they stand: every question on
its pages dealt a letter and rewritten where it needs it (then checked blind, like new ones), every lesson check that
gives itself away rewritten. A page changed so isn't new notes: no change logged, and its lessons stay as fresh as
they were."""

import asyncio
import json
import random
import re

TELL = 1.1  # the right option longer than every other by a tenth: a student picks it without knowing


def tell(texts: list[str], right: int) -> bool:
    """Whether the right option (its index) gives itself away by its length."""
    others = [len(t) for i, t in enumerate(texts) if i != right]
    return bool(others) and len(texts[right]) > TELL * max(others)


# An option that points at others ("Both A and B", "All of the above") must keep its place among them.
_POINTS_AT = re.compile(r"\b(?:[A-E]\s+(?:and|or|e|o)\s+[A-E]\b|[A-E]\)|above|below|sopra|precedenti)|"
                        r"\b(?:all|none|tutte|nessuna)\s+(?:of\s+the|delle|le)\b", re.I)


def points_at_others(texts: list[str]) -> bool:
    return any(_POINTS_AT.search(t) for t in texts)


def deal(counts: list[int], rng: random.Random) -> list[int]:
    """A right option's index for each question (of so many options), spread evenly: drawn from shuffled decks of
    the indices, so a letter can't come up many times in a row."""
    out, deck = [], []
    for n in counts:
        if not deck:
            deck = list(range(max(counts)))
            rng.shuffle(deck)
        pick = next((i for i in deck if i < n), rng.randrange(n))
        if pick in deck:
            deck.remove(pick)
        out.append(pick)
    return out


async def _even_course(name: str, pages: bool = True, lessons_too: bool = True, mocks: bool = False) -> None:
    import logging
    from types import SimpleNamespace

    import anthropic

    from . import usage
    from .config import OPENROUTER_BASE_URL, load_settings
    from .db import Database
    from .engine import Engine
    from .lessons import LessonStore, _hash
    from .notebook import MOCK_NOTES
    from .notebook import NotebookStore, NotebookWorker, _without_questions, mock_questions
    from .study import StudyStore

    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s: %(message)s")
    logging.getLogger("httpx").setLevel(logging.WARNING)
    settings = load_settings()
    client = anthropic.AsyncAnthropic(base_url=OPENROUTER_BASE_URL, auth_token=settings.openrouter_api_key,
                                      api_key=None) if settings.openrouter_api_key else \
        anthropic.AsyncAnthropic(api_key=settings.anthropic_api_key)
    db = Database(settings.db_path)
    usage.setup(db.conn)
    usage.watch(client)
    notebook = NotebookStore(StudyStore(db, settings.timezone))
    engine = Engine(db.conn, client, settings.model, settings.smart_model, workdir=settings.db_path.parent / "claude")
    worker = NotebookWorker(notebook, SimpleNamespace(client=client, model=settings.model,
                                                      smart_model=settings.smart_model), push=None)
    worker.engine = engine

    async def ask(system, content, max_tokens, fast, live):
        return await engine.ask(system, content, max_tokens, fast=fast, wait=not live)
    lessons = LessonStore(notebook, ask)

    found = db.conn.execute("SELECT id FROM courses WHERE name = ? COLLATE NOCASE", (name,)).fetchone()
    if found is None:
        raise SystemExit(f"no course called {name!r}")
    course = {"id": found[0]}
    gate = asyncio.Semaphore(4)  # a few at a time

    async def page(row: dict) -> None:
        async with gate:
            try:
                body = await worker.even_options(row, row["body"], every=True)
                if body == row["body"]:
                    return
                body = await worker.check_answers(row, body, row["body"])
                if notebook._row(row["id"])["body"] != row["body"]:  # written again meanwhile
                    return
                before = _hash(row["body"])
                notebook.set_body(row["id"], body, study=False)
                after = _hash(notebook._row(row["id"])["body"])
                # the notes are the same: a lesson written from this page stays as fresh as it was
                db.conn.execute("UPDATE lessons SET notes_hash = ? WHERE topic_id = ? AND notes_hash = ?",
                                (after, row["id"], before))
                logging.info("page %s: questions evened out", row["title"])
            except Exception:
                logging.exception("page %s not evened out", row["title"])
    if pages:
        await asyncio.gather(*(page(row) for row in notebook.topics(course["id"]) if row["body"]))
    if mocks:  # the mocks Aide wrote, not a course's own papers (their keys are the real ones)
        topics = [t for t in notebook.topics(course["id"]) if t["body"]]
        notes = "\n\n".join(f"## {t['title']}\n{_without_questions(t['body'])[:MOCK_NOTES // len(topics)]}"
                             for t in topics)
        titles = {t["title"].casefold(): t for t in topics}

        async def paper(m: dict) -> None:
            async with gate:
                stub = {"title": f"{name}, mock exam", "public_id": m["public_id"]}
                body = await worker.even_options(stub, m["body"], every=True)
                if body == m["body"]:
                    return
                body = await worker.check_answers(stub, body, m["body"], notes=notes)
                questions = mock_questions(body, titles)
                if len(questions) != len(m["questions"]):
                    logging.warning("mock %s: %d questions read back, not %d: left as it was", m["public_id"],
                                    len(questions), len(m["questions"]))
                    return
                db.conn.execute("UPDATE mock_exams SET body = ?, questions = ? WHERE id = ?",
                                (body, json.dumps(questions), m["id"]))
                logging.info("mock %s: questions evened out", m["public_id"])
        await asyncio.gather(*(paper(m) for m in notebook.mocks(course["id"]) if not m["source"]))
    if not lessons_too:
        return
    # then the lessons, the last opened first
    rows = db.conn.execute("SELECT public_id FROM lessons WHERE course_id = ? AND status = 'ready' "
                           "ORDER BY started_at IS NULL, updated_at DESC", (course["id"],)).fetchall()

    async def one(public_id: str) -> None:
        async with gate:
            try:
                logging.info("lesson %s: %d checks evened out", public_id, await lessons.even_out(public_id))
            except Exception:
                logging.exception("lesson %s not evened out", public_id)
    await asyncio.gather(*(one(public_id) for (public_id,) in rows))


if __name__ == "__main__":
    import sys

    flags = {a for a in sys.argv[1:] if a.startswith("--")}
    name = " ".join(a for a in sys.argv[1:] if not a.startswith("--")) or "business law"
    if "--mocks" in flags:  # only the mocks Aide wrote
        asyncio.run(_even_course(name, pages=False, lessons_too=False, mocks=True))
    else:
        asyncio.run(_even_course(name, pages="--lessons" not in flags))
