"""The Esse3 reader: the pages as Esse3 draws them (made-up rows, the real markup), the course dates, the push."""

import asyncio
from datetime import datetime, timedelta
from types import SimpleNamespace
from zoneinfo import ZoneInfo

from fastapi.testclient import TestClient

from aide.agent import Agent
from aide.channels.api import create_app
from aide.db import Database
import pytest

from aide.esse3 import (BOOKED, EXAMS, TRANSCRIPT, Esse3Reader, SignUpFailed, read_booked, read_bookings, read_exams,
                        student_number, read_transcript)
from aide.icloud import CalEvent
from aide.moodle import MoodleSync
from aide.notebook import NotebookStore
from aide.reminders import ReminderStore
from aide.study import StudyStore
from aide.tools import ToolRegistry
from aide.unito import LoginFailed, NoLogin
from test_api import AUTH, TOKEN, FakeCalendar, FakeClient

ROME = ZoneInfo("Europe/Rome")

CLOSED = ('<img title="iscrizioni chiuse" alt="iscrizioni chiuse" aria-label="iscrizioni chiuse" '
          'src="images/app_no_pren.gif">')
OPEN = ('<div class="tool-bar"> <a id="app-toolbarTipoAppello" href="auth/studente/Appelli/DatiPrenotazioneAppello.do?'
        'APP_ID=1&amp;CDS_ESA_ID=1&amp;ATT_DID_ESA_ID=2&amp;ADSCE_ID=3&amp;ISCR_APERTA=1" title="informazioni '
        'sull\'appello" class="toolbar-s-image">​</a> </div>')


def appello(icon, course, day, opens, closes, teachers="ROSSI MARIO, BIANCHI ANNA"):
    return (f'<tr> <td title="" class="">{icon}</td><td title="" class="">{course}</td><td title="" class="">{day}<br> '
            f'</td><td title="" class="">{opens}<br>{closes}</td><td title="" class="">{course}</td><td title="" '
            f'class="">Non Previsto</td><td title="" class="">2026/2027<br>2025/2026<br> </td><td title="" '
            f'class="">{teachers}</td> </tr>')


APPELLI = f"""<html><head><script>var x = "<td>not a cell</td>";</script></head><body>
<div class="header-h2"><h2>Appelli disponibili per insegnamenti del proprio libretto</h2></div>
<table id="app-tabella_appelli" class="table breaks3 table-1"><thead><tr> <th scope="col"></th><th scope="col">Attivit&agrave;
didattica</th><th scope="col">Appello</th><th scope="col">Iscrizione</th><th scope="col">Descrizione</th><th scope="col">Svolg.
Esame</th><th scope="col">Sessioni</th><th scope="col">Docenti</th> </tr></thead><tbody class="table-1-body">
{appello(CLOSED, "BUSINESS LAW", "10/12/2026", "10/11/2026", "03/12/2026")}
{appello(OPEN, "MATHEMATICS FOR ECONOMICS II", "04/12/2026", "04/11/2026", "27/11/2026")}
{appello(CLOSED, "MATHEMATICS FOR ECONOMICS II", "14/01/2027 09:30", "15/12/2026", "07/01/2027")}
{appello(CLOSED, "MICROECONOMICS", "18/01/2027", "18/12/2026", "11/01/2027")}
</tbody></table></body></html>"""

NONE_BOOKED = """<html><body><h2>Bacheca prenotazioni</h2><p>Nessun appello prenotato in bacheca.</p></body></html>"""
ONE_BOOKED = """<html><body><table class="detail_table"><tr><th>Appello</th><th>Data</th></tr>
<tr><td>MATHEMATICS FOR ECONOMICS II - [SEM0251]</td><td>04/12/2026 - 09:00</td></tr></table></body></html>"""



def booking(course, code, when, kind, building, room, app_id):
    """A block of BachecaPrenotazioni.do as Esse3 draws it (no table: a heading, then dt/dd pairs)."""
    return (f'<div id="boxPrenotazione" class="breaks3 record"> <h2 class="record-h2">{course} [{code}]</h2> '
            f'<dl class="record-riga"> <dt class="app-box_dati_data_esame">{when}</dt> <dd class="app-box_dati_data_'
            f'esame">&nbsp;\u200b<br> </dd> <dt class="">Appello</dt> <dd class="">{course}<img title="Appello con '
            f'verbalizzazione on-line" src="images/online_flg.gif"><br> </dd> <dt class="">Numero Iscrizione</dt> '
            f'<dd class="">1 su 156&nbsp;\u200b<br> </dd> <dt class="">Tipo Prova</dt> <dd class="">{kind}&nbsp;'
            f'\u200b<br> </dd> <dt class="">Edificio</dt> <dd class="">{building}&nbsp;\u200b<br> </dd> <dt class="">'
            f'Aula</dt> <dd class="">{room}&nbsp;\u200b<br> </dd> <dt class="">Docenti</dt> <dd class="">ROSSI MARIO'
            f'<br>BIANCHI ANNA&nbsp;\u200b<br> </dd> </dl> <br> </div> <br class="pulisci"> <div id="toolbarAzioni" '
            f'class="tool-bar"> <a id="btnStampa" href="auth/studente/Appelli/StampaStatino.do?CDS_ESA_ID=1&amp;'
            f'APP_ID={app_id}&amp;ATT_DID_ESA_ID=2">Stampa prenotazione\u200b</a> </div>')


BLOCKS = ("<html><body><p>Riepilogo delle prenotazioni effettuate</p>"
          + booking("MICROECONOMICS", "SEM0250", "18/01/2030&nbsp; 09:00", "scritto", "SME - Nuovo Polo Didattico",
                    "Aula Rossa", 7)
          + booking("BUSINESS LAW", "SEM0253", "10/12/2020&nbsp; 09:00", "orale", "", "", 4) + "</body></html>")


def libretto(code, name, year, credits, status, attended="", grade=""):
    return (f'<tr> <td class="cell-alignL libretto-TD-con-icone"><a href="auth/studente/Libretto/LibrettoAdScelta.do?'
            f'adsce_id=1&amp;lreg_id=">{code} - {name}</a> <div id="toolbarNoteAdsce" class="tool-bar"> <a '
            f'id="ad_piano" title="Attivit&agrave; Didattica collegata al piano" class="toolbar-s-image">​</a> '
            f'</div> </td><td data-type="number">{year}</td><td data-type="number">{credits}</td><td><img '
            f'title="{status}" alt="{status}" src="images/x.gif"></td><td>{attended or "&nbsp;"}</td><td>{grade}</td>'
            f'<td></td><td><a href="auth/studente/Libretto/LibrettoDettaglio.do?adsce_id=1"><img '
            f'src="images/detail.jpg"></a></td><td></td> </tr>')


LIBRETTO = f"""<html><body><table id="tableLibretto" class="table breaks3 table-1"><thead><tr> <th>Attivit&agrave;
Didattiche</th><th>Anno</th><th>Peso in crediti</th><th>Stato</th><th>AA Freq.</th><th>Voto - Data Esame</th>
<th>Ric.</th><th>Prove</th><th>Appelli</th> </tr></thead><tbody>
{libretto("SEM0248", "FINANCIAL AND BUSINESS ACCOUNTING", 1, 9, "Superata", "2025/2026", "27&nbsp;-&nbsp;30/01/2026")}
{libretto("SEM0246", "MATHEMATICS FOR ECONOMICS I", 1, 12, "Superata", "2025/2026", "30L&nbsp;-&nbsp;12/02/2026")}
{libretto("SEM0247", "MICROECONOMICS", 1, 12, "Pianificata")}
{libretto("SEM0251", "MATHEMATICS FOR ECONOMICS II", 2, 9, "Frequentata", "2026/2027")}
{libretto("SEM0164", "BUSINESS LAW", 2, 9, "Pianificata")}
</tbody></table></body></html>"""


# -- the pages ------------------------------------------------------------------------------------


def test_exams():
    exams = read_exams(APPELLI)
    assert [(e["course"], e["day"], e["open"]) for e in exams] == [
        ("BUSINESS LAW", "2026-12-10", False), ("MATHEMATICS FOR ECONOMICS II", "2026-12-04", True),
        ("MATHEMATICS FOR ECONOMICS II", "2027-01-14", False), ("MICROECONOMICS", "2027-01-18", False)]
    maths = exams[1]
    assert (maths["opens"], maths["closes"], maths["time"]) == ("2026-11-04", "2026-11-27", None)
    assert maths["teachers"] == "ROSSI MARIO, BIANCHI ANNA"
    assert maths["link"].startswith("https://esse3.unito.it/auth/studente/Appelli/DatiPrenotazioneAppello.do?")
    assert exams[2]["time"] == "09:30" and exams[0]["link"] is None


def test_transcript():
    t = {c["code"]: c for c in read_transcript(LIBRETTO)}
    assert t["SEM0248"] == {"code": "SEM0248", "name": "FINANCIAL AND BUSINESS ACCOUNTING", "year": 1, "credits": 9.0,
                            "status": "passed", "grade": "27", "passed_on": "2026-01-30", "attended": "2025/2026"}
    assert t["SEM0246"]["grade"] == "30L"
    assert (t["SEM0247"]["status"], t["SEM0247"]["grade"], t["SEM0247"]["attended"]) == ("planned", None, None)
    assert t["SEM0251"]["status"] == "attended"


def test_booked():
    exams = read_exams(APPELLI)
    assert read_booked(NONE_BOOKED, exams) == set()
    assert read_booked(ONE_BOOKED, exams) == {"mathematics for economics ii|2026-12-04"}


def test_bookings_as_blocks():
    assert read_bookings(BLOCKS) == [
        {"course": "MICROECONOMICS", "code": "SEM0250", "day": "2030-01-18", "time": "09:00", "kind": "scritto",
         "room": "Aula Rossa, SME - Nuovo Polo Didattico", "teachers": "ROSSI MARIO, BIANCHI ANNA", "app_id": "7"},
        {"course": "BUSINESS LAW", "code": "SEM0253", "day": "2020-12-10", "time": "09:00", "kind": "orale",
         "room": None, "teachers": "ROSSI MARIO, BIANCHI ANNA", "app_id": "4"}]
    assert read_booked(BLOCKS, [{"course": "MICROECONOMICS", "day": "2030-01-18"}]) == {"microeconomics|2030-01-18"}
    assert read_bookings(NONE_BOOKED) == []


async def test_a_booked_session_whose_signup_closed_stays():
    """Esse3 stops listing a session in Appelli.do once its sign-up closes; the bookings page still has it, with
    its time and room (2026-12-14: the Macro exam the user was booked on was gone from Aide, and its 09:00)."""
    session = FakeSession()
    db, study, notebook, push, reader = make(session)
    session.pages[BOOKED] = BLOCKS
    await reader.read()
    micro = next(e for e in reader.exams() if e["course"] == "MICROECONOMICS" and e["day"] == "2030-01-18")
    assert (micro["booked"], micro["time"], micro["room"], micro["open"]) == (
        True, "09:00", "Aula Rossa, SME - Nuovo Polo Didattico", False)
    assert not any(e["day"] == "2020-12-10" for e in reader.exams())  # a past booking isn't added back


def test_pages_without_tables():
    assert read_exams("<html><body>Errore</body></html>") == [] and read_transcript("<p>") == []


# -- the reader -----------------------------------------------------------------------------------


class FakeSession:
    def __init__(self, pages=None, fail=None, entry=True):
        self.pages = pages if pages is not None else {EXAMS: APPELLI, BOOKED: NONE_BOOKED, TRANSCRIPT: LIBRETTO}
        self.fail = fail
        self.has_entry = entry
        self.logged_in = False
        self.got = []
        self.resets = 0

    def entry(self):
        if not self.has_entry:
            raise NoLogin("no UniTo password saved")
        return {"id": "pw_1", "status": "ok"}

    def reset(self):
        self.resets += 1

    async def get(self, url):
        self.entry()
        if self.fail:
            raise self.fail
        self.got.append(url)
        self.logged_in = True
        return SimpleNamespace(text=self.pages[url])


class FakePush:
    def __init__(self):
        self.sent = []

    async def send_esse3(self, title, body, course_id=None):
        self.sent.append((title, body, course_id))
        return True


def at(day: datetime, hour: int) -> datetime:
    return day.replace(hour=hour, minute=0, second=0, microsecond=0)


def make(session=None):
    db = Database(":memory:")
    now = datetime.now(ROME)
    events = [CalEvent(f"l{n}{d}", "Work", name, at(now - timedelta(days=d), 9 + n), at(now - timedelta(days=d), 10 + n))
              for n, name in enumerate(["maths for economics II", "business law", "macroeconomics"]) for d in (1, 2, 8)]
    study = StudyStore(db, ROME, FakeCalendar(events))
    notebook = NotebookStore(study)
    MoodleSync(study, None, None)  # its tables
    push = FakePush()
    reader = Esse3Reader(session or FakeSession(), study, notebook, push)
    return db, study, notebook, push, reader


async def ids(study):
    await study.courses()
    return {c["name"]: c["id"] for c in await study.courses()}


async def test_a_read_fills_the_course_dates():
    db, study, notebook, push, reader = make()
    c = await ids(study)
    # Moodle's course with the same code: Business Law's Moodle name says nothing else alike
    db.conn.execute("INSERT INTO moodle_courses (moodle_id, name, course_id) VALUES (1, 'SEM0164 LAW 2026/2027', ?)",
                    (c["business law"],))
    status = await reader.read()
    assert status["error"] is None and status["read_at"]
    exams = reader.exams()
    assert {e["course"]: e["course_id"] for e in exams} == {
        "BUSINESS LAW": c["business law"], "MATHEMATICS FOR ECONOMICS II": c["maths for economics II"],
        "MICROECONOMICS": None}  # no Aide course for it
    maths = notebook.dates(c["maths for economics II"])
    assert [(d["what"], d["date"], d["by"]) for d in maths] == [
        ("Sign-up opens for the 4 Dec exam", "2026-11-04", "esse3"),
        ("Sign-up closes for the 4 Dec exam", "2026-11-27", "esse3"),
        ("Exam", "2026-12-04", "esse3"),
        ("Sign-up opens for the 14 Jan exam", "2026-12-15", "esse3"),
        ("Sign-up closes for the 14 Jan exam", "2027-01-07", "esse3"),
        ("Exam", "2027-01-14", "esse3")]
    exam = maths[2]
    assert exam["kind"] == "exam" and exam["source"] == "Esse3"
    assert exam["you"] == "Sign-up open on MyUniTo until 27 Nov"
    assert "ROSSI MARIO" in exam["details"]
    assert notebook.dates(c["macroeconomics"]) == []
    # the transcript, matched by name
    t = {r["code"]: r for r in reader.transcript()}
    assert t["SEM0251"]["course_id"] == c["maths for economics II"] and t["SEM0248"]["course_id"] is None
    j = reader.json()
    assert j["credits"] == {"passed": 21.0, "total": 51.0}
    assert j["average"] == round((27 * 9 + 30 * 12) / 21, 2)
    # a push for the open sign-up, once
    assert push.sent == [("Sign-up open: Maths for economics II",
                          "The 4 Dec exam, until 27 Nov. Tap Sign me up on the course page.", c["maths for economics II"])]
    await reader.read()
    assert len(push.sent) == 1
    assert db.conn.execute("SELECT COUNT(*) FROM activity WHERE kind = 'study'").fetchone()[0] == 1


async def test_professors_exam_on_the_same_day_is_one_date():
    db, study, notebook, push, reader = make()
    c = (await ids(study))["maths for economics II"]
    notebook.set_dates(c, [
        {"what": "Written exam", "kind": "exam", "date": "2026-12-04", "time": "09:00", "room": "Aula 5",
         "details": "Bring a calculator", "source": "Moodle"},
        {"what": "Homework 3 due", "kind": "deadline", "date": "2026-11-20", "source": "Moodle"}])
    await reader.read()
    got = [(d["what"], d["date"], d["by"]) for d in notebook.dates(c)]
    assert ("Written exam", "2026-12-04", "professor") not in got
    assert ("Homework 3 due", "2026-11-20", "professor") in got
    exam = next(d for d in notebook.dates(c) if d["date"] == "2026-12-04")
    assert (exam["by"], exam["time"], exam["room"]) == ("esse3", "09:00", "Aula 5")
    assert "Bring a calculator" in exam["details"]
    # the user can hide or move one of Esse3's like any other
    notebook.hide_date(c, exam["id"])
    assert all(d["date"] != "2026-12-04" or d["kind"] != "exam" for d in notebook.dates(c))
    late = next(d for d in notebook.dates(c) if d["date"] == "2027-01-14")
    moved = notebook.edit_date(c, late["id"], {"time": "14:00"})
    assert moved["by"] == "you" and moved["time"] == "14:00"
    await reader.read()  # kept through the next read
    assert next(d for d in notebook.dates(c) if d["id"] == late["id"])["time"] == "14:00"


async def test_signed_up_and_sessions_gone():
    session = FakeSession()
    db, study, notebook, push, reader = make(session)
    c = (await ids(study))["maths for economics II"]
    session.pages[BOOKED] = ONE_BOOKED
    await reader.read()
    assert push.sent == []  # signed up already: nothing to tell
    exam = next(d for d in notebook.dates(c) if d["date"] == "2026-12-04" and d["kind"] == "exam")
    assert exam["you"] == "Signed up on Esse3"
    # the sessions are gone from Esse3: gone from the dates
    session.pages[EXAMS] = APPELLI.split("<tbody")[0] + "<tbody></tbody></table>"
    await reader.read()
    assert notebook.dates(c) == []
    assert reader.transcript()  # the transcript is still read


async def test_login_trouble_is_kept_and_nothing_is_lost():
    session = FakeSession()
    db, study, notebook, push, reader = make(session)
    c = (await ids(study))["maths for economics II"]
    await reader.read()
    before = notebook.dates(c)
    session.fail = LoginFailed("wrong", "UniTo refused the saved password")
    status = await reader.read()
    assert status["error"] == {"kind": "wrong", "message": "UniTo refused the saved password"}
    assert notebook.dates(c) == before
    session.fail = None
    session.pages[EXAMS] = "<html>Servizio non disponibile</html>"
    session.pages[TRANSCRIPT] = "<html></html>"
    status = await reader.read()
    assert status["error"]["kind"] == "page" and notebook.dates(c) == before
    # no password saved: quiet, nothing read
    session.has_entry = False
    assert not reader.ready()
    assert (await reader.read())["connected"] is False


async def test_a_login_reads_the_page_again():
    session = FakeSession()
    _, _, _, _, reader = make(session)
    await reader.read()
    assert session.got == [EXAMS, EXAMS, BOOKED, TRANSCRIPT]
    session.got.clear()
    await reader.read()
    assert session.got == [EXAMS, BOOKED, TRANSCRIPT]


async def test_a_new_unito_password_reads_again():
    session = FakeSession()
    _, _, _, _, reader = make(session)
    reader.login_changed(["amazon.it"])
    assert session.resets == 0 and not reader._wake.is_set()
    reader.login_changed(["unito.it"])
    assert session.resets == 1 and reader._wake.is_set()


def test_the_api():
    session = FakeSession()
    db, study, notebook, push, reader = make(session)
    agent = Agent(FakeClient([]), db, ToolRegistry([]), model="m", delegate=False, tz=ROME)
    client = TestClient(create_app(agent, ReminderStore(db.conn), FakeCalendar([]), ROME, TOKEN, study=study,
                                   notebook=notebook, esse3=reader))
    assert client.get("/v1/esse3", headers=AUTH).json()["exams"] == []
    r = client.post("/v1/esse3/read", headers=AUTH)
    assert r.status_code == 200 and len(r.json()["exams"]) == 4 and r.json()["connected"]
    assert len(session.got) == 4
    client.post("/v1/esse3/read", headers=AUTH)  # read a moment ago: kept
    assert len(session.got) == 4
    assert client.get("/v1/esse3").status_code == 401
    off = TestClient(create_app(agent, ReminderStore(db.conn), FakeCalendar([]), ROME, TOKEN))
    assert off.get("/v1/esse3", headers=AUTH).json()["connected"] is False
    assert off.post("/v1/esse3/read", headers=AUTH).status_code == 503



# -- signing up, cancelling, not taking an exam ----------------------------------------------------
# The clicking is an errand (tests/test_errands.py); here, what esse3.py does around it: start it with the login as
# cookies, decide from the bookings page when it ends, push once.

COOKIES = [{"name": "JSESSIONID", "value": "s3cret-session", "url": "https://esse3.unito.it/"}]


class BookingSession(FakeSession):
    """Esse3 whose bookings page the test changes, as if the errand had clicked; hands its login over as cookies."""

    def __init__(self):
        super().__init__()
        self.handed = 0

    async def handoff(self, url, user_agent=None):
        await self.get(url)
        self.handed += 1
        self.user_agent = user_agent
        return list(COOKIES)


class FakeErrands:
    """The runner's side: errands started, cancelled; the browser's profile forgotten."""

    def __init__(self):
        self.rows, self.started, self.forgot = {}, [], []
        self.store = SimpleNamespace(get=lambda i: self.rows.get(i), as_json=lambda e: {"id": e["id"]})
        self.browser = SimpleNamespace(forget=self._forget, user_agent=self._user_agent)

    async def _user_agent(self):
        return "the browser's UA"

    async def _forget(self, site):
        self.forgot.append(site)
        return True

    async def start_esse3(self, target, cookies):
        e = {"id": len(self.rows) + 1, "status": "queued", "step": "Waiting to start", "reason": None,
             "esse3": target}
        self.rows[e["id"]] = e
        self.started.append((target, cookies))
        return e

    def cancel(self, errand_id):
        self.rows[errand_id]["status"] = "cancelled"
        return self.rows[errand_id]


async def booking(session=None):
    session = session or BookingSession()
    db, study, notebook, push, reader = make(session)
    reader.errands = FakeErrands()
    reader._today = lambda: "2026-11-20"  # the fake session's sign-up runs 4 to 27 Nov: a day inside it
    c = await ids(study)
    await reader.read()
    maths = c["maths for economics II"]
    exam = next(d for d in notebook.dates(maths) if d["kind"] == "exam" and d["date"] == "2026-12-04")
    return db, study, notebook, push, reader, maths, exam


async def ended(reader, errand_id, kind, **args):
    e = reader.errands.rows[errand_id]
    e["status"] = {"finish": "done", "need_user": "needs_you", "failed": "failed", "cancelled": "cancelled"}[kind]
    await reader.errand_ended(e, kind, args)


async def test_sign_up_when_open():
    db, study, notebook, push, reader, maths, exam = await booking()
    session, errands = reader.session, reader.errands
    assert reader.signup(exam["id"])["state"] == "open"
    state = await reader.sign_up(exam["id"])
    assert (state["state"], state["busy"], state["errand_id"], state["step"]) == ("open", "signing up", 1,
                                                                                   "Waiting to start")
    (target, cookies), = errands.started
    assert cookies == COOKIES and session.handed == 1
    assert session.user_agent == "the browser's UA"  # Esse3 ties its session to the User-Agent
    assert {k: target[k] for k in ("action", "course", "code", "day", "day_it", "app_id", "others")} == {
        "action": "book", "course": "MATHEMATICS FOR ECONOMICS II", "code": "SEM0251", "day": "2026-12-04",
        "day_it": "04/12/2026", "app_id": "1", "others": []}
    assert "DatiPrenotazioneAppello" in target["start_url"]
    # a second tap while it runs starts nothing
    assert (await reader.sign_up(exam["id"]))["busy"] == "signing up" and len(errands.started) == 1
    # the errand clicked; the bookings say so
    session.pages[BOOKED] = ONE_BOOKED
    push.sent.clear()
    await ended(reader, 1, "finish", ok=True, result="Prenotazione effettuata")
    state = reader.signup(exam["id"])
    assert (state["state"], state["busy"], state["error"], state["errand_id"]) == ("booked", None, None, None)
    assert state["can_cancel"] and errands.forgot == ["unito.it"]
    assert [t for t, *_ in push.sent] == ["Signed up: Maths for economics II"]
    assert next(d for d in notebook.dates(maths) if d["id"] == exam["id"])["you"] == "Signed up on Esse3"
    rows = db.conn.execute("SELECT title FROM activity WHERE kind = 'study'").fetchall()
    assert any("Signed up for Maths for economics II's 4 Dec exam" in r["title"] for r in rows)
    # and cancelled again, from the bookings page
    state = await reader.cancel(exam["id"])
    assert state["busy"] == "cancelling" and errands.started[-1][0]["action"] == "cancel"
    assert errands.started[-1][0]["start_url"] == BOOKED
    session.pages[BOOKED] = NONE_BOOKED
    await ended(reader, 2, "finish", ok=True, result="Cancellata")
    assert reader.signup(exam["id"])["state"] == "open"
    assert push.sent[-1][0] == "Sign-up cancelled: Maths for economics II"


async def test_the_bookings_decide_not_the_model():
    *_, push, reader, maths, exam = await booking()
    await reader.sign_up(exam["id"])
    push.sent.clear()
    await ended(reader, 1, "finish", ok=True, result="Done!")  # says done; Esse3 doesn't list it
    state = reader.signup(exam["id"])
    assert state["state"] == "open" and "didn't list the sign-up" in state["error"]
    assert [t for t, *_ in push.sent] == ["Couldn't sign you up: Maths for economics II"]
    # never tried again by itself
    await reader.read()
    assert len(reader.errands.started) == 1


async def test_a_questionnaire_first():
    *_, push, reader, maths, exam = await booking()
    await reader.sign_up(exam["id"])
    push.sent.clear()
    await ended(reader, 1, "need_user", why="other", reason="Esse3 asks for the course questionnaire first.")
    state = reader.signup(exam["id"])
    assert state["error"] == "Esse3 asks for the course questionnaire first. You can take over in the app."
    assert state["errand_id"] == 1  # waiting for the user: Take over
    assert reader.errands.forgot == []  # kept for the live view
    assert push.sent[0][0] == "Couldn't sign you up: Maths for economics II"
    # the user took over and it got stuck again: told once
    await ended(reader, 1, "need_user", why="other", reason="Esse3 still asks for the questionnaire.")
    assert len(push.sent) == 1 and reader.signup(exam["id"])["error"].startswith("Esse3 still asks")
    # left waiting, then cancelled: nothing pushed again, the profile gone
    await ended(reader, 1, "cancelled")
    assert len(push.sent) == 1 and reader.errands.forgot == ["unito.it"]


async def test_a_new_tap_replaces_one_left_waiting():
    *_, push, reader, maths, exam = await booking()
    await reader.sign_up(exam["id"])
    await ended(reader, 1, "need_user", why="other", reason="A notice.")
    await reader.sign_up(exam["id"])
    assert reader.errands.rows[1]["status"] == "cancelled" and len(reader.errands.started) == 2
    sent = len(push.sent)
    await reader.errand_ended(reader.errands.rows[1], "cancelled", {})  # the old one's end changes nothing
    assert len(push.sent) == sent and reader.signup(exam["id"])["busy"] == "signing up"


async def test_no_browser_or_no_login():
    session = BookingSession()
    db, study, notebook, push, reader = make(session)
    c = await ids(study)
    await reader.read()
    exam = next(d for d in notebook.dates(c["maths for economics II"]) if d["date"] == "2026-12-04")
    with pytest.raises(SignUpFailed) as e:
        await reader.sign_up(exam["id"])
    assert e.value.kind == "page"
    reader.errands = FakeErrands()

    async def no_login(url, user_agent=None):
        raise LoginFailed("needs_you", "UniTo asks for something Aide can't do")
    session.handoff = no_login
    with pytest.raises(SignUpFailed) as e:
        await reader.sign_up(exam["id"])
    assert e.value.kind == "login" and reader.errands.started == []


async def test_signed_up_as_soon_as_it_opens():
    db, study, notebook, push, reader, maths, _ = await booking()
    session = reader.session
    later = next(d for d in notebook.dates(maths) if d["kind"] == "exam" and d["date"] == "2027-01-14")
    state = await reader.sign_up(later["id"])
    assert (state["state"], state["auto"], state["busy"]) == ("soon", True, None) and reader.errands.started == []
    assert next(d for d in notebook.dates(maths) if d["id"] == later["id"])["you"].startswith("Aide signs you up")
    # it opens: the next read starts the errand
    session.pages[EXAMS] = APPELLI.replace(appello(CLOSED, "MATHEMATICS FOR ECONOMICS II", "14/01/2027 09:30",
                                                   "15/12/2026", "07/01/2027"),
                                           appello(OPEN, "MATHEMATICS FOR ECONOMICS II", "14/01/2027 09:30",
                                                   "15/12/2026", "07/01/2027"))
    push.sent.clear()
    await reader.read()
    (target, _), = reader.errands.started
    assert target["day"] == "2027-01-14" and reader.signup(later["id"])["busy"] == "signing up"
    await reader.read()  # still running: not started again
    assert len(reader.errands.started) == 1
    session.pages[BOOKED] = ONE_BOOKED.replace("04/12/2026 - 09:00", "14/01/2027 - 09:30")
    await ended(reader, 1, "finish", ok=True, result="ok")
    assert [t for t, *_ in push.sent] == ["Signed up: Maths for economics II"]
    assert "as soon as the sign-up opened" in push.sent[0][1] and reader.wants() == {}


async def test_cancelling_a_wish_stops_its_errand():
    *_, reader, maths, exam = await booking()
    await reader.sign_up(exam["id"])
    reader.conn.execute("INSERT INTO esse3_wants (key, at) VALUES (?, '2026-11-07')",
                        (reader.exam_for(exam["id"])["key"],))
    state = await reader.cancel(exam["id"])
    assert reader.errands.rows[1]["status"] == "cancelled" and state["busy"] is None and reader.wants() == {}
    await ended(reader, 1, "cancelled")
    assert not any(t.startswith(("Couldn't", "Signed")) for t, *_ in reader.push.sent)


async def test_the_model_reads_a_page_the_parser_cant():
    pages = {EXAMS: "<html><body><div>MATEMATICA II — 04/12/2026 ore 09:30, iscrizioni 04/11/2026–27/11/2026"
                    "</div></body></html>", BOOKED: NONE_BOOKED, TRANSCRIPT: LIBRETTO}
    asked = []

    async def ask(system, text):
        asked.append(text)
        return ('{"exams": [{"course": "Matematica II", "day": "2026-12-04", "time": "09:30", "opens": "2026-11-04", '
                '"closes": "2026-11-27", "open": true}]}')
    db, study, notebook, push, reader = make(FakeSession(pages))
    reader.ask = ask
    await reader.read()
    (e,) = reader.exams()
    assert (e["course"], e["day"], e["time"], e["open"], e["link"]) == ("Matematica II", "2026-12-04", "09:30", True,
                                                                        EXAMS)
    assert len(asked) == 1 and "04/12/2026" in asked[0]


async def test_not_taking_an_exam():
    db, study, notebook, push, reader, maths, exam = await booking()
    await reader.sign_up(next(d for d in notebook.dates(maths) if d["date"] == "2027-01-14")["id"])
    later = next(d for d in notebook.dates(maths) if d["kind"] == "exam" and d["date"] == "2027-01-14")
    notebook.archive_date(maths, later["id"])
    reader.forget(later["id"])
    left = notebook.dates(maths)
    assert later["id"] not in {d["id"] for d in left} and all(d.get("of") != later["id"] for d in left)
    assert len(left) == 3 and reader.wants() == {}
    every = notebook.dates(maths, archived=True)
    assert [d["archived"] for d in every].count(True) == 3
    notebook.unarchive_date(maths, later["id"])
    assert len(notebook.dates(maths)) == 6


async def test_signing_up_through_the_api():
    db, study, notebook, push, reader, maths, exam = await booking()
    agent = Agent(FakeClient([]), db, ToolRegistry([]), model="m", delegate=False, tz=ROME)
    app = create_app(agent, ReminderStore(db.conn), FakeCalendar([]), ROME, TOKEN, study=study, notebook=notebook,
                     esse3=reader)
    with TestClient(app) as client:
        items = client.get(f"/v1/study/courses/{maths}/dates", headers=AUTH).json()["items"]
        assert next(d for d in items if d["id"] == exam["id"])["signup"]["state"] == "open"
        assert "signup" not in next(d for d in items if d["kind"] != "exam")
        r = client.post(f"/v1/esse3/exams/{exam['id']}/signup", headers=AUTH)
        assert r.status_code == 202 and r.json()["signup"]["busy"] == "signing up"
        assert r.json()["signup"]["errand_id"] == 1
        later = next(d for d in items if d["kind"] == "exam" and d["date"] == "2027-01-14")
        r = client.post(f"/v1/esse3/exams/{later['id']}/signup", headers=AUTH)
        assert r.status_code == 200 and r.json()["signup"]["auto"] is True
        r = client.post(f"/v1/study/courses/{maths}/dates/{exam['id']}/archive", headers=AUTH)
        assert [d["archived"] for d in r.json()["items"] if d["id"] == exam["id"]] == [True]
        assert exam["id"] not in {d["id"] for d in client.get(f"/v1/study/courses/{maths}/dates", headers=AUTH)
                                  .json()["items"]}
        assert client.delete(f"/v1/study/courses/{maths}/dates/{exam['id']}/archive", headers=AUTH).status_code == 200
        assert client.post("/v1/esse3/exams/d_nope/signup", headers=AUTH).status_code == 404


async def test_professor_signs_up_from_chat():
    """"Book me maths II on 4 Dec" in chat: Professor finds the session and queues the sign-up; it runs only on the
    user's Confirm, as the app's tap does."""
    from aide.tools import ToolRegistry
    from aide.tools.esse3 import esse3_tools
    *_, push, reader, maths, exam = await booking()
    posts = []

    async def post(chat, note, text, attachments=None, record=True):
        posts.append((chat, text, [a["type"] for a in attachments or []]))
    reader.post = post
    tools = ToolRegistry(esse3_tools(reader, lambda: "c-prof"))
    listed = await tools.call("exam_signups", {"course": "maths"})
    assert f"[{exam['id']}] Maths for economics II (SEM0251), exam Fri 04 Dec 2026" in listed
    assert "sign-up open until Fri 27 Nov" in listed
    sign = tools.get("sign_up_for_exam")
    assert sign.confirm and sign.target_arg == "date_id"
    assert await sign.describe(date_id=exam["id"]) == ("Sign up for Maths for economics II (SEM0251)'s exam on "
                                                       "Fri 04 Dec on Esse3 (open until Fri 27 Nov)")
    with pytest.raises(ValueError, match="exam_signups lists them"):
        await sign.describe(date_id="d_nope")
    with pytest.raises(ValueError, match="isn't signed up"):
        await tools.get("cancel_exam_signup").describe(date_id=exam["id"])
    out = await tools.call("sign_up_for_exam", {"date_id": exam["id"]})  # what Confirm runs
    assert out.posted and out.attachment["open"][0]["url"] == f"aide://study/{maths}"
    assert len(reader.errands.started) == 1 and "Aide is signing up on Esse3 now" in await tools.call(
        "exam_signups", {})
    await asyncio.sleep(0)  # the errand's card goes in the chat it was asked from, its steps live there
    assert posts == [("c-prof", "Signing you up for Maths for economics II's 4 Dec exam on Esse3 now. It takes a "
                                "minute or two.", ["errands"])]
    assert out == posts[0][1]  # Confirm answers with the same words, so the chat has them once
    assert "already" in await tools.call("sign_up_for_exam", {"date_id": exam["id"]})
    reader.session.pages[BOOKED] = ONE_BOOKED
    await ended(reader, 1, "finish", ok=True, result="ok")
    assert posts[-1] == ("c-prof", "Done: signed up for Maths for economics II's 4 Dec exam. Esse3 lists it.",
                         ["open"])
    assert "signed up" in await tools.call("exam_signups", {"course": "SEM0251"})
    assert await tools.get("cancel_exam_signup").describe(date_id=exam["id"]) == (
        "Cancel the Esse3 sign-up for Maths for economics II (SEM0251)'s exam on Fri 04 Dec")
    with pytest.raises(ValueError, match="already signed up"):
        await sign.describe(date_id=exam["id"])


async def test_a_sign_up_is_one_message_in_the_chat():
    """After Confirm: "Signing you up…" over the errand's card, then the result in that same message; one of its own
    only when the chat has gone on (2026-12-28: five messages for one sign-up)."""
    from types import SimpleNamespace

    from aide.agent import Agent
    from aide.tools import ToolRegistry
    from aide.tools.esse3 import esse3_tools
    db, *_, reader, maths, exam = await booking()
    tools = ToolRegistry(esse3_tools(reader, lambda: agent._conversation))
    agent = Agent(SimpleNamespace(), db, tools, model="m", delegate=False)
    reader.post, reader.repost = agent.post, agent.repost
    chat = agent.home_chat()

    async def confirm():
        db.add_pending("main", "sign_up_for_exam", {"date_id": exam["id"]}, "Sign up", None, chat, "professor")
        out = await agent.confirm("main")
        for _ in range(5):
            await asyncio.sleep(0)
        return out

    def shown():
        return [(m["text"], [a["type"] for a in m["attachments"]])
                for m in agent.visible_history("main", conversation=chat)]
    going = ("Signing you up for Maths for economics II's 4 Dec exam on Esse3 now. It takes a minute or two.",
             ["errands"])
    assert await confirm() == going[0]
    assert shown() == [going]
    first = agent.visible_history("main", conversation=chat)[0]["id"]
    await ended(reader, 1, "need_user", why="other", reason="A questionnaire comes first.")
    (text, cards), = shown()
    assert text.startswith("Couldn't sign you up") and "take over" in text and cards == ["errands"]
    reader.session.pages[BOOKED] = ONE_BOOKED  # taken over, and done
    await ended(reader, 1, "finish", ok=True, result="ok")
    assert shown() == [("Done: signed up for Maths for economics II's 4 Dec exam. Esse3 lists it.", ["errands"])]
    assert agent.visible_history("main", conversation=chat)[0]["id"] == first
    assert not await agent.repost(chat, 999, "x")


async def test_a_result_is_its_own_message_once_the_chat_has_gone_on():
    from types import SimpleNamespace

    from aide.agent import Agent
    from aide.tools import ToolRegistry
    db, *_, reader, maths, exam = await booking()
    agent = Agent(SimpleNamespace(), db, ToolRegistry([]), model="m", delegate=False)
    reader.post, reader.repost = agent.post, agent.repost
    chat = agent.home_chat()
    await reader.sign_up(exam["id"], chat)
    for _i in range(5):
        await asyncio.sleep(0)
    await agent.post(chat, "[A note]", "Something else", record=False)
    reader.session.pages[BOOKED] = ONE_BOOKED
    await ended(reader, 1, "finish", ok=True, result="ok")
    texts = [m["text"] for m in agent.visible_history("main", conversation=chat)]
    assert [t.split()[0] for t in texts] == ["Signing", "Something", "Done:"]


async def test_a_sitting_skipped_for_a_later_one_isnt_nagged_about():
    """Maths II on 4 Dec failed once (the course evaluation), then the user chose the January sitting: the December
    one is described as skipped, its old error gone, not as a sign-up still to do."""
    from aide.tools import ToolRegistry
    from aide.tools.esse3 import esse3_tools
    *_, reader, maths, exam = await booking()
    e = reader.exam_for(exam["id"])
    reader._set(f"error:{e['key']}", "evaluate the course on edumeter first")
    assert reader.signup(exam["id"])["error"] == "evaluate the course on edumeter first"
    later = e | {"key": e["key"].replace(e["day"], "2027-01-14"), "day": "2027-01-14", "opens": "2026-12-14",
                 "closes": "2027-01-10", "open": 0, "booked": 0}
    reader.conn.execute("DELETE FROM esse3_exams WHERE course = ? AND day > ?", (e["course"], e["day"]))
    reader.conn.execute(f"INSERT INTO esse3_exams ({', '.join(later)}) VALUES ({', '.join('?' * len(later))})",
                        tuple(later.values()))
    reader.conn.execute("INSERT INTO esse3_wants (key, at) VALUES (?, ?)", (later["key"], "2026-11-09T11:33:05+00:00"))
    s = reader.signup(exam["id"])
    assert (s["instead"], s["error"]) == ("2027-01-14", None)
    listed = await ToolRegistry(esse3_tools(reader)).call("exam_signups", {})
    assert "Fri 04 Dec 2026: the user isn't taking this sitting: they're on the Thu 14 Jan one instead" in listed
    assert "exam Thu 14 Jan 2027: sign-up opens Mon 14 Dec, closes Sun 10 Jan; queued: Aide signs the user up the " \
        "moment it opens (Mon 14 Dec)" in listed
    # The exam plan, the review schedule and the reminders go by the January one; the course page still shows both.
    reader._redate()
    course = e["course_id"]
    assert [d["date"] for d in reader.notebook.dates(course) if d["kind"] == "exam"] == ["2027-01-14"]
    shown = {d["date"]: d for d in reader.notebook.dates(course, archived=True) if d["kind"] == "exam"}
    assert shown[e["day"]]["you"] == "Not taking it: you're on the 14 Jan one"


def test_professor_has_the_esse3_tools():
    from aide.agents import AGENTS
    assert {"exam_signups", "sign_up_for_exam", "cancel_exam_signup"} <= set(AGENTS["professor"].tools)


def test_aide_sends_exam_sign_ups_to_professor():
    from aide.agents import AGENTS
    prompt = AGENTS["aide"].prompt
    assert "Exam sign-ups and cancels on Esse3" in prompt and "never an errand" in prompt


def test_aide_does_other_university_sites_as_errands():
    from aide.agents import AGENTS
    from aide.router import GENERAL
    prompt = AGENTS["aide"].prompt
    assert "Edumeter" in prompt and "Professor has no browser" in prompt
    assert "Edumeter" in GENERAL

def test_the_student_number_from_esse3s_pages():
    assert student_number("<p>Nothing</p>", "<div class='user'>Mario Rossi<br>Matricola: <b>1213458</b></div>") == "1213458"
    assert student_number("<span>Mat. 1213458</span>") == "1213458"
    assert student_number("<p>Appelli</p>") is None


@pytest.mark.parametrize("url", [EXAMS, BOOKED, TRANSCRIPT])
async def test_a_page_that_cant_be_read_keeps_what_was_saved(url):
    session = FakeSession()
    db, study, notebook, push, reader = make(session)
    c = (await ids(study))["maths for economics II"]
    await reader.read()
    db.conn.execute("INSERT INTO esse3_wants (key, at) VALUES ('microeconomics|2027-01-18', '2026-12-01')")
    exams, courses, dates = reader.exams(), reader.transcript(), notebook.dates(c)
    session.pages[url] = "<html><body>Sito in manutenzione</body></html>"
    status = await reader.read()
    assert status["error"]["kind"] == "page"
    assert reader.exams() == exams and reader.transcript() == courses and notebook.dates(c) == dates
    assert list(reader.wants()) == ["microeconomics|2027-01-18"]
