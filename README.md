<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="brand/logo/pebble-white.svg">
    <img src="brand/logo/pebble.svg" width="120" alt="Pebble, Aide's logo">
  </picture>
</p>

<h1 align="center">Aide</h1>

<p align="center">
  A personal assistant for one person, backed by Claude, on your own server.<br>
  It runs errands on the web, keeps your calendar, reminders and mail, plans your study and looks after your health,
  through one chat on the iPhone and the Mac.
</p>

<p align="center">
  <a href="https://filippocappa.github.io/aide/">Website</a> ·
  <a href="#run-your-own">Run your own</a> ·
  <a href="#set-it-up-with-an-ai-agent">Set it up with an AI agent</a> ·
  <a href="#change-it">Change it</a> ·
  <a href="docs/API.md">API</a> ·
  <a href="brand">Brand</a>
</p>

<p align="center"><img src="brand/promo/iphone.png" width="100%" alt="Five iPhone screens: Health, an errand's results, the chat with a Glovo order waiting for Confirm, a booked train, Food"></p>

---

## What it is

Aide is two things: a Python server that runs on a machine at home, and an app for iPhone and Mac that talks to it
over [Tailscale](https://tailscale.com). You chat with **Aide**. You see only Aide, but inside the server its work is
split into areas (calendar and mail, study, health), each with its own prompt, tools and memory. A quick router picks
the right one for each message, so a turn loads only the rules it needs.

**Nothing outward-facing happens without you.** Anything that sends, pays, books or deletes (a mail, an order, a
moved event) is queued in code and runs only after you tap **Confirm** in the app. The model can't run it itself.

What it does, day to day:

- **Errands on the web.** Aide has its own Chrome on the server. Ask it to find the cheapest dumbbells, book the
  07:00 train to Milan or order your usual lunch on Glovo: it searches, fills the cart, and stops at the checkout
  with the total for your Confirm. After a purchase it shows the site's own confirmation (the order number, the
  PNR), or says plainly that the site didn't confirm it. It also keeps price watches and timed drops.
- **Calendar, reminders and mail.** iCloud Calendar, Apple Reminders (synced on the phone, with Apple's own alarms),
  Gmail (read; replies drafted, sent after Confirm), tickets and parcels found in the mail, Turin's trams and buses,
  and when to leave for the next event.
- **Briefings.** A wake-up briefing, and evening, weekly and monthly digests: the day's calendar, reminders, mail,
  sleep and weather. At 21:00 it asks what tomorrow holds and proposes the day as one card.
- **Study.** Course files from Moodle, lecture notes from recordings, a notebook per course in Obsidian, practice
  rounds built from the exam, spaced repetition, an exam plan with the hours still needed, and focus sessions that lock
  the phone and the Mac while you study.
- **Health and food.** Strain, Recovery and Sleep scores from Apple Health, against your own past; tonight's bedtime
  worked back from a steady wake time; habits; meals from a photo, a description or a barcode.
- **Screen Time.** Locks and daily limits held on both devices: Apple's Screen Time on the phone, and on the Mac a
  helper that closes apps and websites itself, with a browser extension.
- **Voice.** Dictation, and live calls on a voice that runs on your own GPU.

On the phone the app has five tabs in the system's Liquid Glass bar: **Chat** (Aide's home chat, one endless
conversation), **Today** (the day, and the week's goals), **Study**, **Health** (body and food) and **Screen**
(Screen Time); Settings is behind the sidebar's gear. The **Mac app** is the same app in a window, with Pebble in the
menu bar and [Peek](#peek-on-the-mac): hold **fn ⌥** anywhere for Aide's board over whatever is on screen. Chats are
kept on the device, so you can read and write them offline; what you write is sent when the server is back.

## Screenshots

The chat, errands, Health and Food show a made-up day on a copy of the server; Study and Screen are real.

<p align="center">
  <img src="brand/screenshots/iphone/chat.webp" width="24%" alt="An order from Glovo waiting at the checkout for Confirm">
  <img src="brand/screenshots/iphone/checkout.webp" width="24%" alt="Review and confirm: the items, the delivery time and the total">
  <img src="brand/screenshots/iphone/booking.webp" width="24%" alt="A Frecciarossa booked, with the PNR the site gave">
  <img src="brand/screenshots/iphone/errands.webp" width="24%" alt="The cheapest dumbbells, with the products">
</p>
<p align="center">
  <img src="brand/screenshots/iphone/health.webp" width="24%" alt="Health: Strain, Recovery and Sleep, last night">
  <img src="brand/screenshots/iphone/food.webp" width="24%" alt="Food: the day's calories, macros, Log a meal">
  <img src="brand/screenshots/iphone/study.webp" width="24%" alt="Study: practice rounds, the plan, the courses">
  <img src="brand/screenshots/iphone/screen.webp" width="24%" alt="Screen: time a day, the apps">
</p>

<p align="center"><img src="brand/promo/mac.png" width="100%" alt="The Mac app: Study, Health and the chat"></p>

The API is in [docs/API.md](docs/API.md), the contract between the server and the app. [CLAUDE.md](CLAUDE.md) is the
map of the code and how it's built now, [docs/HISTORY.md](docs/HISTORY.md) how it got there, and
[docs/archive/SPEC.md](docs/archive/SPEC.md) the original plan.

## Run your own

Aide is built for one person on their own machine, with nothing shared: your server, your tailnet, your keys.
Everything personal lives in `.env` (git-ignored) and in `data/` (git-ignored), never in the code.

**You need:**
- A Linux machine that stays on (a mini PC is plenty; an NVIDIA GPU only for lecture transcription), with
  Python 3.12, [uv](https://docs.astral.sh/uv/) and `poppler-utils` (for the study PDFs).
- [Tailscale](https://tailscale.com) on that machine and on your iPhone (the free plan is fine). The server
  listens on localhost only; `tailscale serve` publishes it to your tailnet with a real HTTPS certificate. Nothing
  is open to the internet.
- An [OpenRouter](https://openrouter.ai) or Anthropic API key.
- A Mac with Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`) for the app,
  and an Apple ID. A free one signs a build for your own phone for 7 days. Push notifications, and installs that last a
  year, need the paid Developer Program.

**Server:**

```bash
git clone https://github.com/filippocappa/aide ~/Developer/aide   # the systemd units expect this path
cd ~/Developer/aide
cp .env.example .env              # see the steps below
uv sync && uv run pytest
# run it as a service: see "Running as a service" below, then
sudo tailscale serve --bg http://127.0.0.1:8787    # https://<machine>.<tailnet>.ts.net
```

**App:**

```bash
cd ios/Aide
cp Config/Signing.local.xcconfig.example Config/Signing.local.xcconfig
#   DEVELOPMENT_TEAM: your team ID. AIDE_BUNDLE_ID: a bundle ID of your own (and APNS_BUNDLE_ID in .env to match).
#   A free Apple ID: leave AIDE_ENTITLEMENTS out (no push).
xcodegen generate
open Aide.xcodeproj               # run the Aide scheme on your phone, AideMac on the Mac
```

In the app, Settings: the server URL (`https://<machine>.<tailnet>.ts.net`) and your `AIDE_API_TOKEN`. Both are
kept on the device (the token in the Keychain). The Mac app asks for them once, the same way.

**Tuned for its first user, so check these:** the time zone (`AIDE_TIMEZONE`); the calendars the study side
reads (`AIDE_STUDY_CALENDAR`, `AIDE_EXAM_CALENDAR`: a course is an event title that repeats there); practice exams
score +1 / −0.25 / 0, as in one university's exams (`src/aide/quiz.py`); the Gmail consent screen's home page and
privacy policy (make your own, see [Gmail](#gmail)); the agents' prompts, in `src/aide/agents.py`.

### Set it up with an AI agent

The quickest way in is to let a coding agent ([Claude Code](https://claude.com/claude-code), or any other that can
run commands) do the setup with you. Open it in an empty folder on the machine that will be the server and paste:

```text
I want to run Aide (https://github.com/filippocappa/aide), a personal assistant, on my own machine.

1. Clone it to ~/Developer/aide (its systemd units expect that path). Read README.md, the "Run your own" part and
   the sections it links to, and CLAUDE.md, the map of the code and the rules it keeps.
2. Look at what this machine has (Linux or macOS, Python 3.12, uv, poppler, Tailscale, an NVIDIA GPU) and tell me
   what's missing before you install anything.
3. Make .env from .env.example. Ask me for each value one at a time and tell me where to get it. Secrets go in
   .env only: never in the code, in a commit or in your replies.
4. Get the basics working first: uv sync, the tests, the server on localhost, then tailscale serve so my phone
   can reach it. Show me that it answers.
5. Then the app, on my Mac: Signing.local.xcconfig with my team ID and a bundle ID of my own, xcodegen, and a
   build for my iPhone. Tell me what to type in the app's Settings.
6. Aide was made for one student in Turin. Go through "Tuned for its first user" in the README with me and
   change what doesn't fit (time zone, language, the study calendars; Moodle, Esse3, UniTo and GTT are that
   university's and that city's, so leave them off unless they're mine).
7. Only then ask which optional parts I want (iCloud Calendar, Gmail, push, web search and Maps, transcription,
   errands) and set them up one at a time, following their sections in the README.

Ask before anything that uses sudo, installs system-wide or costs money, and tell me what you did at each step.
```

### Setup, step by step

1. **Env file.** `cp .env.example .env` and fill in your OpenRouter (or Anthropic) key, `AIDE_TIMEZONE` and
   `AIDE_API_TOKEN` (the app's token).
2. **iCloud Calendar (optional).** Create an app-specific password at account.apple.com → Sign-In and Security, and set `ICLOUD_EMAIL` and `ICLOUD_APP_PASSWORD`. Without them the calendar tools are off.
3. **Gmail (optional).** See [Gmail](#gmail) below. Without it the mail tools are off.
   **Web search and Maps (optional)** are in [Web search and Maps](#web-search-and-maps); without their keys those tools are off.
4. **Push (optional).** See [Push notifications](#push-notifications). Without it nothing reaches the phone
   unless the app is open.
5. **Lecture transcription (optional).** On a box with an NVIDIA GPU and `ffmpeg`, `uv sync --extra whisper` adds
   faster-whisper, NVIDIA's NeMo and the CUDA libraries (about 8 GB). English goes to Parakeet (about 2.4 GB), the
   rest to Whisper (about 1.6 GB); both download on first use.
   Without it, lectures from photos and text still work.
6. **Run.** `uv sync && uv run aide` (`uv sync --extra whisper` on the server). The API listens on localhost;
   `tailscale serve` publishes it to the phone.

Aide can list, search and create events on your iCloud calendars right away. Moving or deleting an event is queued: the app shows exactly what will change, and nothing happens until you confirm. Queued actions expire after 30 minutes. Recurring events are listed but can't be changed yet.

## Change it

Aide is made to be changed with an AI agent. [CLAUDE.md](CLAUDE.md) is written for one: where each part lives,
how to build and test it, and the rules the code keeps (Claude Code reads it by itself). To change something, open
the agent in the repo and paste, with your idea at the end:

```text
Read CLAUDE.md first: it's the map of this repo and the rules it keeps. Then help me change Aide.
Server code is in src/aide (Python, uv), the app in ios/Aide (SwiftUI, iPhone and Mac).
Show me a short plan before writing code. Keep `uv run pytest` green; for the app, build both the Aide and the
AideMac schemes. If the change touches what the server and the app send each other, update docs/API.md in the same
commit and keep the old fields working. Anything that sends, pays, books or deletes goes through the confirmation
queue, never straight from the model.

What I want: <your idea>
```

Good places to start:

- **How Aide talks:** its personality is a text you can edit in the app (the agent sheet → Identity), or `DEFAULT` in
  `src/aide/persona.py`.
- **What each area knows and can do:** the prompts and tool sets in `src/aide/agents.py`; a new tool goes in
  `src/aide/tools/`.
- **When things happen:** the digests and their times in `src/aide/digest.py`, background jobs in
  `src/aide/scheduler.py`.
- **The look:** Pebble and the brand in [`brand/`](brand) (change `brand/source/pebble.py`, don't redraw the files),
  the app's colours in `ios/Aide/Aide/Support/Theme.swift`.

## How it fits together

```mermaid
flowchart TB
    subgraph Phone["📱 iPhone"]
        direction LR
        HK["Apple Health"] --> App["Aide app<br/>SwiftUI"]
        EK["Apple Reminders"] <--> App
        Obs["Obsidian"]
    end

    subgraph Server["🖥️ Home server, always on"]
        API["HTTP API<br/>FastAPI"]
        Sched["Scheduler<br/>digests · routines · watches"]
        Loop["Agent loop<br/>Aide + specialists"]
        Queue["Confirmation queue"]
        DB[("SQLite")]
        Workers["Study workers<br/>Whisper · notebook"]
        Vault["Obsidian vault<br/>WebDAV"]
        Browser["Aide's browser<br/>Chrome on a virtual screen"]
    end

    subgraph Outside["☁️ Outside"]
        direction LR
        LLM["Claude<br/>OpenRouter or Claude plan"]
        Services["iCloud Calendar · Gmail<br/>Tavily · Google Maps"]
        Moodle["University Moodle"]
        Sites["Shops, delivery, trains"]
        GTT["GTT live feed"]
        APNs["APNs"]
    end

    App <-->|"Tailscale"| API
    API --> Loop
    Sched --> Loop
    Loop <--> DB
    Loop <--> LLM
    Loop -->|"reads"| Services
    Loop --> Queue -->|"after Confirm"| Services
    Moodle --> Workers
    Workers <--> LLM
    Workers --> Vault
    Vault <-->|"WebDAV over Tailscale"| Obs
    Sched -->|"push"| APNs --> App
    Loop --> Browser -->|"reads, fills carts;<br/>orders after Confirm"| Sites
    Sched -->|"tram alerts"| GTT
```

## Health scores

The Health page opens on three rings, Bevel-style: **Strain**, **Recovery** and **Sleep**, each 0–100 and each
opening a page with what it's made of and the last 30 days. They're worked out on the server (`scores.py`, contract
in [docs/API.md](docs/API.md), "Scores") from the days the app uploads from Apple Health, against your own past
rather than population norms, so Aide, the wake-up briefing and the app all quote the same numbers. None of it is
medical advice.

| Score | From | How |
|---|---|---|
| **Sleep** | last night's sleep and the 14 before | hours asleep against the need (7h30, plus half of what the last 3 nights were short, at most +1 h) 50%; deep and REM share 20%; time asleep in bed 15%; bedtime against your usual 15% |
| **Recovery** | HRV, resting heart rate, the sleep score | each against a 60-day baseline (median and MAD): HRV 50%, resting HR 30%, sleep 20%, so a usual night lands in the 60s. Breathing rate (+1/min) or wrist temperature (+0.5 °C) above usual caps it at 50. Needs 14 days to calibrate |
| **Strain** | heart-rate minutes per 5-bpm band | Banister's TRIMP above 40% of your heart-rate reserve (walking about isn't load), as `100·(1 − e^(−TRIMP/150))`: a hard hour is ~60%. Recovery sets the day's target (low 10–35, normal 35–60, good 55–80). Before heart rate arrives, estimated from workout calories |

Also: heart-rate zones and each workout's share of the day's strain, and cardio load, the last 7 days' average
TRIMP against the last 28 (detraining under 0.8×, maintaining, building 1.0–1.3×, overreaching above). The phone
sends only summaries of heart rate (minutes per band, hourly averages, the day's top); the samples stay on it. The
constants are at the top of `scores.py`.

## How study notes are made

Aide turns everything a course produces (lecture recordings, slides, Moodle PDFs) into notes you can study
from, in Obsidian on the phone and the Mac. Two kinds of notes come out of it:

- **Lecture notes**: one page per lecture, written as soon as the lecture is in. A lecture can also be your own
  notes: type what the teacher says in a course's `My notes` folder in Obsidian, as rough as you like. About ten
  minutes after you stop typing, Aide writes clean notes from it with the slides (no push) and proposes what to add
  to the notebook. Aide never changes your page; change it and the notes are written again.
- **Writing in Aide's pages**: add a line to a topic, its exercises or a lecture's notes, as rough as you like, or a
  question ("why does IS slope down??"). Ten minutes after you stop, Aide rewrites only what you added in the page's
  style (the rest is left exactly as it was) and answers a question in a folded box under it, also kept in the
  course chat for follow-ups. Aide says so in the course chat, without a push; "undo" puts your version back.
- **A course notebook**: an Introduction on the exam, then one page per topic in the order it's taught, with an
  explanation, key terms, formulas, worked examples, figures from the slides, exam-style questions with checked
  answer keys, and flashcards. It grows as new material comes in, but nothing is written until you say yes.

### From material to notes

```mermaid
flowchart TD
    subgraph In["What comes in"]
        Rec["🎙️ Lecture recording"]
        Snap["📷 Photos of slides or notes"]
        PDF["📄 PDF from the app"]
        MD["🎓 Moodle<br/>every 4 hours"]
    end

    Rec --> Whisper["Whisper on the GPU<br/>transcript with timestamps"]
    Whisper --> Lecture
    Snap --> Lecture["Lecture"]
    MD -->|"new or changed PDFs"| Files["Study files<br/>text page by page, page images"]
    PDF --> Files
    Files -->|"slides close to a lecture"| Lecture

    Lecture --> LNotes["✍️ Lecture notes<br/>one model call"]
    LNotes --> Sources["Vault: Sources/"]
    LNotes -->|"posted"| Chat["Course chat"]

    LNotes -->|"new material"| Triage
    Files -->|"new material"| Triage["🔎 Triage against the outline<br/>Haiku"]

    Triage -->|"adds nothing"| Drop(["skipped"])
    Triage -->|"expand a topic,<br/>or a new one"| Proposal["📝 Proposal in the course chat<br/>'Shall I? All of it, some, or not now.'"]

    Proposal --> You{"You"}
    You -->|"Not now"| Drop
    You -->|"Apply<br/>all or some"| Pull["Read your Obsidian edits back"]

    Pull --> Scan["Scan new slides for figures<br/>Haiku, 8 at a time"]
    Scan --> Write["Write or merge each topic page<br/>Sonnet, 3 at a time"]
    Write --> Check["Check answer keys<br/>Haiku answers blind,<br/>Sonnet fixes what it disputes"]
    Check --> Page["Topic page + new flashcards"]
    Page --> V["Vault: topic page, Cards/, Images/"]
    V --> O["📱 Obsidian on phone and Mac"]
    Page --> Quiz["🧪 Practice exams<br/>no model call"]
```

The model calls run in background workers, one job at a time, outside the chat turn that asked for them. They go
through OpenRouter or through your Claude plan (Claude Code on the server, `claude -p`), as set in the app under
Settings → *Claude plan*. When the plan hits its limit, the job pauses and Aide asks whether to wait
for the reset or finish on OpenRouter.

### Starting a notebook

```mermaid
sequenceDiagram
    actor You
    participant P as Aide<br/>(course chat)
    participant W as Notebook worker
    participant M as Model
    participant V as Obsidian vault

    You->>P: "Make a notebook for Macroeconomics"
    P->>W: start job
    W->>M: Moodle page + exam date + file list
    M-->>W: Introduction (exam format, textbook, instructors)
    W->>V: 00 Introduction.md
    W->>M: a map of every file (first line of each page)
    M-->>W: topics in teaching order, with their pages
    W->>P: proposal: 11 topics
    P->>You: "Here's the plan: 1. Goods market, 2. IS-LM… Shall I?"
    You->>P: "Yes, all of it"
    P->>W: apply job
    loop each topic, 3 at a time
        W->>M: only that topic's pages (text + images)
        M-->>W: page + flashcards
        W->>M: answer the questions blind (Haiku)
        M-->>W: its picks, and Sonnet fixes any key they dispute
    end
    W->>V: 01 … 11 topic pages, Cards/, Images/
    W->>P: "Wrote the notes: … N flashcards in all. They're in Obsidian."
    P-->>You: push notification
```

### Example: a new PDF on Moodle, a week later

1. Moodle sync finds `Lecture 7 - Open economy.pdf` and adds it to the course's study files.
2. Triage reads the notebook's **outline** (titles, summaries, headings, not the text) and the file's page map,
   and finds what's new:
   > New in Macroeconomics: Lecture 7 - Open economy.pdf. I'd add to the notes:
   > 1. Expand **IS-LM model**: the open-economy IS curve with net exports (p. 3–6)
   > 2. New topic **Exchange rates**: nominal vs. real, uncovered interest parity (p. 7–15)
   >
   > Shall I? All of it, some, or not now.
3. You answer "just 2" in the chat, or tap **Apply** in the Study tab.
4. The worker pulls your latest edits from Obsidian, writes *Exchange rates* from pages 7–15 only, checks its
   answer keys, and slots it in after *IS-LM model*. Its flashcards are **appended** to `Cards/`, so the
   Spaced Repetition plugin's review history is never lost.

What ends up in the vault for one course:

```
Aide/Macroeconomics/
├── 00 Introduction.md          the exam, textbook, instructors
├── 01 The goods market.md      explanation · key terms · formulas · worked examples
├── 02 The IS-LM model.md       · figures · exam-style questions (folded answers)
├── …
├── Formulas.md                 every topic's formulas, gathered (the formulario)
├── Exercises/                  per topic: the sheets' and past exams' exercises, and new ones, solved
├── Mock exams/                 papers like the real exam: the questions, then the answers and marking
├── Cards/                      question :: answer, tagged #flashcards/macroeconomics
├── Images/                     slide figures the topic pages show
├── Sources/                    one page per lecture: its notes
└── Files/                      the PDFs
```

Topic pages are shared: edit them in Obsidian and your wording stands; Aide builds on it the next time it adds
material. Any other page you edit becomes yours, and Aide leaves it alone.

### What it costs

Rough numbers for **100 slides**, from the macroeconomics notebook (449 slides, 11 topic pages, 163 flashcards).
Aide doesn't count tokens, so these are estimates from the sizes it sends, not a bill.

| Job | Model | On the API (OpenRouter) |
|---|---|---|
| Scanning the slides for figures (13 calls of 8 slides) | Haiku | ~$0.01 |
| 2–3 topic pages: the slides' text, 6 slide images, the page and its cards back | Sonnet | ~$0.10–0.20 each |
| Checking each page's answer keys (Haiku answers blind, Sonnet looks at the disputed ones) | Haiku, Sonnet | ~$0.01–0.03 each |
| **100 slides, in all** | | **~$0.30–0.60** |
| Once per course: the Introduction and the topic plan | Sonnet | ~$0.10 |
| Later: triage of a new file, then a merge per topic it adds to | Haiku, Sonnet | ~$0.01, then ~$0.10–0.15 each |
| Notes for a 90-minute lecture (Whisper runs on your GPU, free) | Sonnet | ~$0.10–0.25 |

At Sonnet 5.5 at $2 / $10 and Haiku 5.5 at $0.10 / $0.50 per million tokens in / out, plus OpenRouter's ~5%.
Almost all of it is Sonnet writing. A whole course (~450 slides and ~24 lectures) comes to about $5–10.

**On a Claude plan** (Settings → Claude plan), the notes cost nothing extra; they use the
plan's limits instead. Those reset every 5 hours, with a weekly cap on top, and aren't published in tokens, so
these are guesses. Check `/usage` in Claude Code on the server for the real picture:

| Plan | 100 slides | A whole course's notebook |
|---|---|---|
| **Pro** | a good share of one 5-hour window | likely 2–3 windows: Aide pauses at the limit and asks whether to wait or finish on OpenRouter |
| **Max 5x** (5× Pro) | a small part of a window | about one window |
| **Max 20x** | hardly noticed | a fraction of a window |

The plan is shared with your own Claude use: a notebook written while you code in Claude Code takes from the
same window.

## Studying

The Study tab opens on what to do now, built from each course's next exam and the exam plan (no model call):

- **Study now** is one ~25-minute round for the nearest exam: what's due for review, then the next item of that
  course's **study plan** (a topic to learn, practice, a mock, a review, one a day up to the exam; Aide lays it
  out or changes it when you ask). Late items stay in order, and what you finish ticks itself.
- **Practice rounds** are the main way in: a few chapters at a time, then a mix of those so far. Most questions are
  a short case, the rest a precise rule (a threshold, a deadline), each with four options and a folded hint (the
  passage of the notes it turns on). Each answer shows at once, right or wrong and why; a missed question comes back
  a few pages on until it's right, and first in the next round. A round left halfway goes on from any device, and
  **Mistakes** lists the questions missed most. EN | IT switches a round's language.
- **Offline:** each course's rounds come down with their keys whenever the app comes forward, so with Aide
  unreachable a round is taken and scored on the device, and sent when Aide answers again.
- **Lessons** go a topic at a time: steps you move through with ← →, each ending with two multiple-choice checks
  explained for a wrong pick, then *explain it back*. A lesson is read aloud by ElevenLabs a step at a time, or
  whole as one MP3 the app keeps for offline and plays in the background (Italian in its own voice); a voice round
  asks the checks out loud and marks the spoken answer. Without an ElevenLabs key the device's voice reads.
- **Spaced repetition** (FSRS) over every question and flashcard picks what's due; in the three weeks before an exam
  items come due sooner.
- **Ask** about a passage, a lesson's step or text selected in a PDF, with the course file open beside the answer.

ElevenLabs, optional: `ELEVENLABS_API_KEY` in `.env` (`ELEVENLABS_MODEL`, default Flash v2.5; `ELEVENLABS_VOICE_EN`
and `ELEVENLABS_VOICE_IT` to change the voices). Each step is made once per language and voice and kept in
`data/speech/`; `uv run python -m aide.speech credits` says what's left this month.

## Focus sessions

A focus session is study in rounds with breaks between them: 25/5 × 4, 50/10 × 2, or your own (rounds of 15–120 min,
up to 8). Start one with **Focus** on a course or topic page, from a review session, or by asking Aide
("focus on chapter 3 for an hour").

- **Rounds lock.** Each round is a strict Screen Time lock over everything except what you study with. On the phone
  that's the apps picked in Screen → Rules → During focus (pick Aide, so the Study page stays open). On the
  Mac, Aide closes every app you switch to except its focus apps (Notes, Preview, Obsidian… in Settings → This Mac →
  Screen Time). Breaks unlock both.
- **A round holds to its end**: it's strict, so the app has no way to end it early. A break ends freely.
- **On the Lock Screen and in the Dynamic Island**, a Live Activity shows the round or break, the time left and the
  topic, with a sound at each switch.
- **At the end**, Aide posts the session in the course chat (rounds, minutes, why it ended early if it did), and
  the app offers five quick multiple-choice questions on what you studied (no model call). Aide adds how they
  went.
- **It counts.** Minutes per course go into the study progress and plans, the `focus` objectives measure, and
  the evening digest's look at your day.

## Screen Time

Locks and daily limits are set on either device and kept on the server, so the phone and the Mac hold the same ones.
A lock is a window on the week (painted on a grid: "Mornings", weekdays 09:00–12:00) or one for now or until a day and
time, over a list of apps and sites. A list can close what's on it, or keep open only what's on it. A lock can be
**strict** (no ending it early in the app), take a **way out** (typing a long random text, a restart first, a
friend's password, or set hours), allow **breaks** (minutes of free time, or breaks of a set length that ask why), and
warn before it starts.

- **The phone** uses Apple's Screen Time (Family Controls): shields over the picked apps, the usage report, and
  nudges as notifications.
- **The Mac** enforces them itself, in **Aide Guard**: it quits a covered app as it comes forward (Pebble pops up
  asleep over its Dock icon), counts the Mac's own apps and websites, and holds limits until midnight. Websites,
  parts of them (`youtube.com/shorts`, a channel) and exceptions go through **Aide's browser extension** for Safari
  and the Chromium browsers (Chrome, Arc, Brave), which stops a held page before it loads. While a lock holds
  websites, a browser without the extension is closed. Locks → Browsers on the Mac shows each browser and how to
  turn it on.

## Peek on the Mac

Hold **fn ⌥** and Aide's board covers the screen under the pointer, over any app, full-screen ones included; let go
and it's gone. A quick tap keeps it open until Esc, a click outside the tiles, or fn ⌥ again. fn ⌥ with another key
is left to that shortcut. It needs Aide in System Settings → Privacy & Security → Accessibility (asked once; Settings →
This Mac has the button, and switches Peek off).

- **Ask.** Typing goes to the ask box, and the reply is written under it on the board: the step it's on, the words and the chat's cards, with Confirm for anything that needs your OK. Continue in Aide opens the chat.
- **Hand off.** Right-click a tile to open its section in Aide or ask Aide about it.
- **Make it yours.** Arrange (in the corner) lets you drag tiles to move them, drag their ↔ to span up to four
  columns, and remove or add them: the week, the glance, the chat, what's waiting, Body's three rings, habits (ticked
  there), food today, today's study plan, weather, bedtime, trams near you, and web pages (and money, while Finance
  is on).
- **Web pages** stay live in their tile (log in once, follow links) and are read again every 5 min, 15 min, an hour,
  or only by hand. Their menu opens the page in Safari.

The board is kept on the Mac, and each tile loads only while it's on it.

## Layout

```
src/aide/
  __main__.py            entry point: wires settings, db, agent, API, background jobs
  config.py              settings from the environment
  db.py                  SQLite (WAL): conversations, messages, audit_log
  agent.py               Claude tool-use loop, conversation history, the confirmation queue
  agents.py              Aide and the specialists: prompts, tool sets, colours, starters
  tools/                 everything that touches the outside world: calendar, reminders, mail, web, maps…
  channels/api.py        the HTTP API the app uses (FastAPI)
  scheduler.py           background jobs; routines.py: scheduled agent jobs and watches
  digest.py              daily, weekly and monthly digests; objectives.py: each specialist's objectives
  reminders.py, habits.py, photos.py
  food.py, foods.py      meals and food goals; saved foods per 100 g
  nutrition.py           the day's food targets, Nutri-Score, NOVA and the day score
  reader.py              the photo reader: what a meal photo shows, for Coach
  weight.py              weigh-ins, the 7-day average and the trend against the goal
  health.py, wake.py     Apple Health days and usual numbers; the wake-up briefing
  scores.py              Strain, Recovery and Sleep scores from the Health days
  bedtime.py             the steady wake time and tonight's bedtime, the evening nudge, the wind-down lock
  weather.py             Open-Meteo forecasts for the digests, the weather tool and tram alerts
  gmail.py, gmail_auth.py  Gmail API client; one-time OAuth sign-in script
  drafts.py              Secretary's mail drafts, sent only from the app
  icloud.py              iCloud CalDAV, under tools/calendar.py
  transcribe.py          voice chat's speech to text (OpenRouter)
  push.py                APNs pushes and the devices table
  study.py, whisper.py   courses, lectures and their notes; transcription on the GPU
  material.py, moodle.py study files (PDFs) and the Moodle sync
  notebook.py, quiz.py   course notebooks; practice exams
  lessons.py, reviews.py lessons a topic at a time; quizzes in chat and review sessions in the calendar
  fts.py                 full-text search over notes and study files
  engine.py              who writes the notes: OpenRouter or the Claude plan
  vault.py, webdav.py    the Obsidian vault and its WebDAV server
  browser.py, errands.py Aide's Chromium (pages read for the model, scenes and the live view for the app); errands
  transit.py, leave.py   GTT timetable and live feed, tram alerts; leave-now for calendar events
  live.py, upcoming.py   Live Activities (trams, the next event, agents at work)
  lockwatch.py           a Screen Time lock's Live Activity while it holds
  plans.py               events an agent proposes together, added on a tap
  videos.py              YouTube videos: captions or Whisper, the brief, the frames
  finance.py, banks.py   payments, categories, budget, subscriptions; bank accounts through Enable Banking (off)
  usage.py               what every model call and paid API call cost
  shapes.py              JSON shapes the API and the digest both send
  activity.py            the feed of what the agents did
  locks.py               Screen Time locks
  focus.py               focus sessions: rounds as strict locks, the Live Activity, the check and Professor's post
  router.py, decide.py   the router that sends a typed message to the right specialist; decision models (Jev) for it and for marking a typed study answer
  consent.py             a spoken yes or no to queued actions, decided in code
  livecall.py            live voice calls; localvoice.py, voicemodels.py, gptlive.py, voicequiz.py: the voice behind them
  srs.py, examplan.py    spaced repetition (FSRS); the exam plan: the hours each exam still needs, against the free days
  studynow.py            Study now: one ~25-min round for the nearest exam; studyplans.py: a course's plan for its exam
  speech.py, aloud.py    lessons read aloud (ElevenLabs), a step or the whole lesson; text written as it's said
  options.py             multiple choices that don't give the answer away (python -m aide.options "<course>")
  dayplan.py             tomorrow's plan, asked the evening before and proposed as one card
  nudges.py              what the devices need for their nudges (bedtime, off task) and what they showed
  pageedits.py           what you write into Aide's pages in Obsidian, tidied and its questions answered
  reading.py, charts.py  Ask Professor about a passage or file; Professor's and Aide's charts
  esse3.py, unito.py     Esse3 read and signed up to through UniTo's single sign-on; unitimetable.py: the lecture timetable
  datereminders.py       course dates that aren't exams, as reminders
  passwords.py           saved logins, encrypted, for the server's own code
  browsing.py            page tools for chat and errands; pricewatch.py, releases.py: price watches, release trackers
  feedback.py, agenda.py thumbs on replies with the whole turn; today's and tomorrow's calendar for spoken turns
  host.py                Aide steps back while another project needs the machine (deploy/host-claim)
  lang.py                Italian or English
  backup.py              nightly backup of data/ (run by deploy/aide-backup.timer)
ios/Aide/                the app (SwiftUI): iPhone (iOS 17+) and Mac (target AideMac, macOS 14+)
brand/                   the brand kit: Pebble, colours, screenshots, promo images
site/                    the website (GitHub Pages, .github/workflows/pages.yml): the README's story with a video example
deploy/                  systemd units, host-claim, aide-status.py (what's going on on the machine, for the app's status line)
```

## Gmail

Aide reads and searches your mail, and sends or replies only after you confirm. It uses the Gmail API with
two scopes: `gmail.readonly` (read) and `gmail.send` (send as you). It can't delete, archive or label anything.

One-time setup in Google Cloud, by hand:

1. [console.cloud.google.com](https://console.cloud.google.com): create a project, e.g. "Aide".
2. **APIs & Services → Library → Gmail API → Enable.**
3. **Google Auth Platform → Branding:** app name "Aide", your address as support email and as developer
   contact (at the bottom of the page). Publishing also needs an app domain: home page
   `https://filippocappa.github.io/aide/`, privacy policy `https://filippocappa.github.io/aide/privacy.html`
   (both served from the `gh-pages` branch), authorized domain `filippocappa.github.io` (no `https://`). On your
   own fork, publish the `gh-pages` branch from your GitHub account and use those addresses instead.
   **Audience:** External.
4. **Data Access:** leave it empty. The sign-in script asks for the two scopes itself.
5. **Clients → Create client:** type **Desktop app**, name "Aide server". Copy the client ID and secret into
   `.env` as `GMAIL_CLIENT_ID` and `GMAIL_CLIENT_SECRET`.
6. **Audience → Publish app** ("In production"). Skip this and the refresh token dies after 7 days, which is
   Google's limit for apps in Testing. You don't need verification for an app only you use. Google warns
   "Google hasn't verified this app" when you sign in: click *Advanced → Go to Aide*.

Then sign in once, on the server:

```
uv run python -m aide.gmail_auth        # opens the consent page, writes GMAIL_REFRESH_TOKEN to .env
systemctl --user restart aide
```

The browser has to reach `http://127.0.0.1:8765` on the server. If you sign in from another computer (the
Mac), run it with `--paste` instead: when the browser says it can't connect, copy the whole address from the
address bar straight into the script's prompt, within a few minutes. (Or forward the port first with
`ssh -L 8765:127.0.0.1:8765 cappa`.) The token is never printed. If Aide later says Gmail
access expired, run the script again.

## Web search and Maps

Read-only tools, so they run without confirmation. Each one is on only when its key is set.

**Web search (Tavily).** Sign up at [tavily.com](https://tavily.com) (the free plan gives 1,000 searches a
month), copy the API key from the dashboard into `.env` as `TAVILY_API_KEY`. Aide gets `web_search` and
`fetch_page` (reads one page in full).

**Google Maps.** Aide gets `find_places` (Places API (New) Text Search) and `travel_time` (Routes API).

1. [console.cloud.google.com](https://console.cloud.google.com): pick a project (the Gmail one is fine) or make one.
2. **Billing:** link a billing account. Both APIs need it, even within Google's free monthly usage.
3. **APIs & Services → Library:** enable **Places API (New)** and **Routes API** (not the legacy "Places API"
   or "Directions API").
4. **APIs & Services → Credentials → Create credentials → API key.** Edit the key: under *API restrictions*
   choose *Restrict key* and tick only Places API (New) and Routes API. (No application restriction: the
   server calls from its own IP.) Copy it into `.env` as `GOOGLE_MAPS_API_KEY`.
5. Set `AIDE_HOME_ADDRESS` (e.g. `Via Roma 1, 20121 Milano`): "near me" and travel times start there. If you
   tell Aide you've moved, it remembers that and uses it instead.

Requests ask only for the fields Aide shows (field masks), which keeps them on the cheapest SKU that has them.
Then `systemctl --user restart aide`.

## Push notifications

The server sends pushes through APNs (docs/API.md, "Push"): a silent `sync` when reminders change on the
server, a `reminder` alert for one that never reached the phone, and a `digest` alert for each scheduled
digest. Without a key, or with no device registered, nothing is sent; it's all still in the app.

1. [developer.apple.com/account](https://developer.apple.com/account) → **Certificates, IDs & Profiles → Keys**
   → **+**. Name it (e.g. "Aide push"), tick **Apple Push Notifications service (APNs)**, register, and
   download the `.p8`. Apple lets you download it only once.
2. Note the **Key ID** (on the key's page) and your **Team ID** (Membership details, top right of the account
   page).
3. Keep the key outside the repo, readable only by you:
   ```bash
   mkdir -p ~/.config/aide && mv ~/Downloads/AuthKey_XXXXXXXXXX.p8 ~/.config/aide/
   chmod 600 ~/.config/aide/AuthKey_XXXXXXXXXX.p8
   ```
4. In `.env`: `APNS_KEY_PATH=/home/<you>/.config/aide/AuthKey_XXXXXXXXXX.p8`, `APNS_KEY_ID`, `APNS_TEAM_ID`,
   and `APNS_BUNDLE_ID` (default `com.filippocappa.aide`, from `ios/Aide/project.yml`). Then
   `systemctl --user restart aide`.

The app registers its device token on launch. Debug builds from Xcode use the sandbox APNs host, TestFlight
and App Store builds production; the server picks the host from what each device registered with. Check with
`GET /v1/devices`, and send a test with `POST /v1/devices/test`. One key works for both hosts and doesn't
expire; revoking it in the portal stops all pushes.

## Obsidian

Aide writes the study notes and files into an Obsidian vault on this server (`data/obsidian/Uni`, everything under
`Aide/`), and serves it over WebDAV, so Obsidian syncs it to the phone and the Mac with the free **Remotely Save**
plugin, over Tailscale. Pages you edit in Obsidian are yours: Aide doesn't touch them again. Except a course
notebook's topic pages: Aide reads your edits back and builds on them when it adds new material.

**Server, once:**
1. In `.env`: `AIDE_WEBDAV_PASSWORD` (generate one: `python3 -c "import secrets; print(secrets.token_urlsafe(18))"`)
   and `AIDE_WEBDAV_URL=https://<this machine>.<tailnet>.ts.net:8443`. Optional: `AIDE_VAULT_NAME` (default `Uni`),
   `AIDE_VAULT_DIR` (default `data/obsidian`), `AIDE_WEBDAV_PORT` (default 8789).
2. The WebDAV service, next to Aide's:
   ```bash
   ln -sf "$PWD/deploy/aide-webdav.service" ~/.config/systemd/user/aide-webdav.service
   systemctl --user daemon-reload
   systemctl --user enable --now aide-webdav
   sudo tailscale serve --bg --https=8443 http://127.0.0.1:8789   # tailnet only, with a real certificate
   systemctl --user restart aide
   ```

**Each device** (phone and Mac; Tailscale on):
1. Install Obsidian, create a vault named **Uni** (the same name as `AIDE_VAULT_NAME`).
2. Settings → Community plugins → turn them on → Browse → **Remotely Save** → Install → Enable.
3. Remotely Save's settings: remote service **WebDAV**; address, user and password as the app shows them (Settings
   → Obsidian), or from `GET /v1/vault`; auth type **basic**; depth "supports depth 1". Check the connection.
4. Sync on start and every few minutes (Remotely Save's "schedule for auto run"), or tap its sync icon.
5. For the flashcards: Community plugins → Browse → **Spaced Repetition** → Install → Enable. In its settings, set
   the flashcard tags to `#flashcards` (the default) and the inline separator to `::`. Each course's cards are in
   `Aide/<course>/Cards/`, tagged `#flashcards/<course>`; review them from the command palette ("Review flashcards").

`data/obsidian` isn't in the nightly backups: Aide's pages come from the database, and your own pages are on your
devices too. To rebuild Aide's pages, delete `Aide/` and the `vault_files` rows (else Aide takes them for pages you
deleted, and leaves them gone).

## Moodle

Course PDFs from the university's Moodle, every 4 hours (docs/API.md, "Moodle"). Set `AIDE_MOODLE_URL` in `.env`
(UniTo: `https://elearning.unito.it/sme`), restart, then log in from the app (Study → Moodle): it's the university's
own login page, so the password stays with you; the server keeps only Moodle's token, as `MOODLE_TOKEN` in `.env`.
Logging out in the app removes it.

## Passwords

Logins Aide's own code uses (Settings → Passwords in the app; docs/API.md, "Passwords"), first the UniTo login for
Esse3. Each username and password is encrypted (AES-256-GCM) in `data/aide.db`; the key is 32 random bytes kept as a
systemd credential, encrypted with the machine's root-only secret and handed to the service in its own private tmpfs.
It's never in the repo, `.env`, `data/` or the backups. Set it up once:

```bash
mkdir -p ~/.config/aide ~/.config/systemd/user/aide.service.d
(umask 077; head -c 32 /dev/urandom | systemd-creds --user encrypt --name=aide-passwords - ~/.config/aide/passwords.cred)
cp deploy/aide-passwords.conf ~/.config/systemd/user/aide.service.d/passwords.conf
systemctl --user daemon-reload && systemctl --user restart aide
journalctl --user -u aide | grep "passwords:"     # "passwords: on"
```

Without a credential (or on a system whose user manager can't decrypt one) a key file works too:
`head -c 32 /dev/urandom > ~/.config/aide/passwords.key; chmod 400 ~/.config/aide/passwords.key`.

What it guards: a copy of the database, the backups or the repo shows no password, and nothing reaches the model, the
logs or a reply. What it can't: someone running code as you on this machine while Aide runs can ask systemd for the key
just as Aide does. **If this machine is lost, so are the passwords** (the key isn't backed up, on purpose): a restored
database shows them as locked; delete them in the app (or the `passwords` and `password_meta` tables) and add them
again. Never make a new key over saved passwords: Aide refuses to use it and shows them locked.

## Esse3

With a UniTo password saved (Settings → Passwords, the site `unito.it`), the server reads Esse3 four times a day:
the exam sessions and their sign-up windows (into each course's dates), what you're signed up for, and the transcript
(docs/API.md, "Esse3"). It logs in the way a browser does, through UniTo's single sign-on with the university's own
login (not SPID or CIE), and keeps the session in memory only. If UniTo says the password is wrong it stops and pushes
once; it won't try again until the password is changed, so the account isn't locked. A page it doesn't know (a code, a
new password to set, a consent) pushes "UniTo login needs you": log in once yourself at my.unito.it and deal with it; Aide
tries again the next day. Exam sign-ups and cancellations are an errand that runs only on your tap in the app, never retried. `journalctl --user -u aide | grep "unito login\|esse3"` shows the steps by name.

## UniTo timetable

Set `AIDE_UNITO_TIMETABLE` in `.env` to the link id of your degree year's calendar in UniTo's University Planner (the
`linkCalendarioId=…` at the end of the schedule link on the degree's site; a new one each academic year). No login is
needed. Aide can then read a week of lectures and, when you say so, add the missing ones to the study
calendar under the course's name, with the room and teachers in the notes.

## Errands on the web

Aide runs errands in its own Chrome on the server: "order me a diavola from Glovo", "find a train to Ivrea
tomorrow morning", "compare three cast-iron pans on Amazon". The errand card in the chat draws what Aide is doing
(results with their pictures and prices, a menu, a timetable, the cart), with a line for each step. It isn't a
video of the site; the real page is in the card's long-press menu.

- **Reading, comparing and filling a cart** happen on their own.
- **Anything that changes something** (buying, booking, sending, signing up, cancelling) is refused in code and
  comes to you as **Review and confirm**, with the total. After Confirm only that button is pressed, and only while
  the page still shows the total you confirmed. Placed orders are logged for Finance.
- **Logins, codes and CAPTCHAs are yours.** When an errand reaches one, you get a push ("Aide needs you on
  glovoapp.com") and the app's own login screen opens: native fields, so iOS fills in passwords and SMS codes.
  It types into the site for you, and Aide goes on once you're in. There's nothing to set up per site; Settings →
  Browser only lists the sites you're logged in to (and can log in ahead of time). Google or Apple sign-in buttons
  open popups the app's screen can't show; use the real page for those.
- What you type there is never logged, stored or shown to the model. Each site keeps its own browser profile
  (cookies, the login) in `data/browser/`.

Setup on the server, once: `uv run playwright install chromium` (and `uv run playwright install-deps chromium` on a
fresh Ubuntu for its libraries).

### Browser

The browser is a real desktop Chrome on a screen of its own, so bot checks see a person's browser (#76; measured with
`scripts/browser_check.py`, results in `~/browser-check/`). Only its window is phone-sized, for the live view.

```bash
sudo apt install ./google-chrome-stable_current_amd64.deb   # from dl.google.com; adds Google's apt repository
ln -sf "$PWD/deploy/aide-xvfb.service" ~/.config/systemd/user/   # the screen, DISPLAY=:99 (aide.service wants it)
systemctl --user daemon-reload && systemctl --user enable --now aide-xvfb
```

Without Google Chrome it falls back to Playwright's Chrome for Testing; without the screen, to headless.

## YouTube videos

Share a YouTube video to Aide (the share sheet, from the YouTube app or Safari) or paste its link in a chat. A short
summary comes back in that chat within seconds, with a bar on the video's card showing how far the rest has got; then
the card fills in with the full brief: what it's about, what to know, the key moments with their times (a tap opens
YouTube there), and a few frames from the video where the picture matters. The brief opens as a page and plays as
slides. Briefs are in English, whatever the video's language. Settings → Videos lists them, and each is a page in the
Obsidian vault under `Aide/Videos/`.

For example, 3Blue1Brown's [But what is a neural network?](https://www.youtube.com/watch?v=aircAruvnKk) (18 min):
the summary came back in 4 s, the full brief with 8 frames in 34 s. The summary, as it came:

> An introduction to what a neural network is, using digit recognition: a network that takes a 28×28 pixel image and
> says which digit it shows. The structure is a function built from weighted sums, biases and squishing functions, and
> its roughly 13,000 weights and biases are what "learning" adjusts.
>
> - The input layer has 784 neurons, one per pixel, each a grayscale value between 0 and 1 [3:14](https://www.youtube.com/watch?v=aircAruvnKk&t=194s)
> - The hoped-for structure is layered: edges combine into loops and lines, which combine into digits [6:57](https://www.youtube.com/watch?v=aircAruvnKk&t=417s)
> - Each neuron takes a weighted sum of the previous layer plus a bias, then squashes it with a sigmoid [10:14](https://www.youtube.com/watch?v=aircAruvnKk&t=614s)
> - Modern networks mostly use ReLU instead of sigmoid, since it is easier to train [17:10](https://www.youtube.com/watch?v=aircAruvnKk&t=1030s)

The full brief's moments, each with its frame: why digit recognition is hard (0:00), neurons and layers (2:43), why
layers should work (5:31), weights and weighted sums (8:38), sigmoid and bias (10:14), counting 13,000 parameters
(11:31), matrix and vector notation (13:26), the network is a function (15:26), ReLU vs sigmoid (17:10). The
[website](https://filippocappa.github.io/aide/#videos) plays it as the app shows it.

It reads the video's captions with [yt-dlp](https://github.com/yt-dlp/yt-dlp), or, with no captions, transcribes the
audio with Whisper (the `whisper` extra). Frames are taken with `ffmpeg`, so the server needs it. YouTube changes
often and old yt-dlp versions stop working: when videos start failing to load, update it with
`uv lock --upgrade-package yt-dlp --upgrade-package yt-dlp-ejs && uv sync --extra whisper` and restart. YouTube asks
a JavaScript puzzle before it serves a video past its start (without an answer every frame is a 403), so yt-dlp comes
with its solver (`yt-dlp-ejs`, the `[default]` extra) and Deno to run it (the `deno` package, in the venv; the
service is pointed at it, since its PATH doesn't reach the venv). A stream link just handed out still answers 403 for
a couple of seconds, so a frame refused that way is tried again.

## Banks

**Off since 2026-11-29**, with Finance: `OFF_AGENTS` in `src/aide/agents.py` takes it off the team, the bank reads
stop and the phone has no Money tab. The code stays; take Finance out of `OFF_AGENTS` (and put the tab back in
`AideApp.swift`) to bring it back. What follows is how it works when on.

Finance reads your bank accounts through [Enable Banking](https://enablebanking.com), a licensed PSD2
account-information provider: balances, money in, transfers and direct debits, every transaction sorted into the
month. It's read-only; nothing can move money. You log in on your bank's own page (Money → Banks → Link a bank), and
the link lasts the bank's maximum, up to 180 days; a week before it ends Aide asks you to renew. Without you it reads
four times a day (07:00, 12:00, 17:00, 22:00, PSD2's limit), and again whenever Money opens. Apple Pay taps sent by
the Wallet automation (Settings → Payments) are there in seconds and are matched to the bank's record when it comes,
so a payment is never counted twice. The bank data stays on the server.

Setup, once:

1. Sign up at [enablebanking.com](https://enablebanking.com) and create an application in the Control Panel
   (production, for your own accounts: it's free; Enable Banking activates it once you link your own accounts).
   Give it the redirect URL `https://<your server>/v1/finance/banks/callback` (the `tailscale serve` address).
2. Keep the private key it generates on the server, e.g. `~/.config/aide/enablebanking.pem` (`chmod 600`).
3. In `.env`:
   ```
   ENABLE_BANKING_APP_ID=<the application's id>
   ENABLE_BANKING_KEY=~/.config/aide/enablebanking.pem
   ENABLE_BANKING_REDIRECT=https://<your server>/v1/finance/banks/callback
   ```
4. Restart the service, then link a bank in the app.

## Trams and buses (Turin)

Aide knows GTT: the timetable (rebuilt nightly from GTT's GTFS) and the live feed. Tram alerts push "Tram 4 in
7 min: leave now" from where the phone is, for a weekday commute or a one-off, and follow the ride in a Live Activity.
For a calendar event with a place, Aide works out the ride (Google Maps) and sets a one-off alert before it's time
to leave. It needs the app's location permission (Settings → Location and trams). It's Turin's network only.

## Tests

```
uv run pytest
```

## Running as a service

Aide runs as a systemd **user** service straight from this checkout, reading `.env` here. It starts at boot and restarts on crashes.

```bash
mkdir -p ~/.config/systemd/user
ln -sf "$PWD/deploy/aide-user.service" ~/.config/systemd/user/aide.service
ln -sf "$PWD/deploy/aide.slice" ~/.config/systemd/user/aide.slice   # Aide's memory budget (8 GB with the voice)
ln -sf "$PWD/deploy/aide-budget.service" ~/.config/systemd/user/   # 10 GB of it while no emulator or Expo runs
ln -sf "$PWD/deploy/aide-status.service" ~/.config/systemd/user/   # what's going on, for the app's status glyph
ln -sf "$PWD/deploy/host-claim" ~/.local/bin/host-claim   # other projects tell Aide before a big start (#83)
systemctl --user daemon-reload
systemctl --user enable --now aide aide-budget aide-status
sudo tailscale serve --bg --set-path /aide-status ~/.local/state/aide-status   # served by tailscaled, Aide up or not
sudo loginctl enable-linger "$USER"   # keep running while logged out, and start at boot
```

Day to day:

```bash
systemctl --user status aide          # is it running?
systemctl --user restart aide         # after a git pull or editing .env
journalctl --user -u aide -f          # live logs
```

The database is `data/aide.db` in this folder. `deploy/aide.service` is a hardened system-wide alternative (dedicated `aide` user, `/opt/aide`) if you ever want that instead.

## Live calls' voice

On a call the local voice hears with Parakeet in the Aide service and speaks with
[Chatterbox](https://github.com/resemble-ai/chatterbox) (Resemble AI, MIT) in a service of its own, since it pins
torch and transformers apart from Aide's. Each language speaks with the voice of a clip: `data/voices/en.wav` and
`data/voices/it.wav`, 10–20 s of one voice talking in that language (the clip's accent carries over). It streams:
the first sound ~0.6 s after a sentence is asked for, ~3 GB of the GPU. While it isn't running, Kokoro speaks (on the
CPU); `AIDE_VOICE_URL=off` puts Kokoro back on the GPU and leaves the service out.

```bash
uv venv -p 3.11 deploy/chatterbox/.venv
uv pip install -p deploy/chatterbox/.venv -r deploy/chatterbox/requirements.txt
ln -sf "$PWD/deploy/aide-voice.service" ~/.config/systemd/user/aide-voice.service
systemctl --user daemon-reload && systemctl --user enable --now aide-voice
journalctl --user -u aide-voice -f    # each sentence: time to the first sound
```

A new voice: put the clip in `data/voices/` (24 kHz mono WAV) and `systemctl --user restart aide-voice`.
`AIDE_VOICE_STEPS` (4) is the decoder's steps: Chatterbox's own 10 sound a little cleaner but start ~0.3 s later.
`AIDE_VOICE_SPEED` (1.15) is how fast it talks, the pitch kept.

## Backups

Every night at about 03:30 a user-level timer copies `data/` to `~/aide-backups/YYYY-MM-DD/`. Databases are
copied with SQLite's online backup (safe while Aide is running) and the copy must pass `integrity_check`, or the
run fails and no folder is written. The Gmail refresh token lives in `.env`, not the database, so its
`GMAIL_*` lines go into `gmail.env` next to it (mode 600; the folder is 700). Nothing else from `.env` is copied,
and none of it is in git. It keeps the newest 14 backups plus the newest of each of the last 8 weeks.
Photos (`data/photos/`) never change, so they go once into `~/aide-backups/photos/`, which pruning leaves alone;
study PDFs (`data/files/`) go the same way into `~/aide-backups/files/`. Lecture recordings (`data/audio/`) aren't
backed up (their transcripts are). The Obsidian vault (`data/obsidian/`) goes into each dated folder as `obsidian/`,
text only (notes, cards, meeting notes); its PDFs and images are skipped, since Aide writes them again.

```bash
ln -sf "$PWD/deploy/aide-backup.service" ~/.config/systemd/user/aide-backup.service
ln -sf "$PWD/deploy/aide-backup.timer" ~/.config/systemd/user/aide-backup.timer
systemctl --user daemon-reload
systemctl --user enable --now aide-backup.timer
systemctl --user start aide-backup          # run one now
journalctl --user -u aide-backup -n 20     # "backup ok: …" or "backup FAILED: …"
systemctl --user list-timers aide-backup.timer
```

**Restore.** Stop the service first, so it doesn't write to the old database while you swap it:

```bash
systemctl --user stop aide
mv data data.broken                          # keep the old one until you're sure
mkdir data && cp ~/aide-backups/2026-10-18/aide.db data/
cp -r ~/aide-backups/photos ~/aide-backups/files data/
systemctl --user start aide
```

The copy is a single self-contained file (no `-wal`/`-shm` needed). If `.env` was lost too, rebuild it from
`.env.example` and paste in the lines from `gmail.env`; the other secrets (OpenRouter, iCloud, API
token) aren't backed up and have to be re-entered or regenerated. The same goes for the APNs `.p8`: if it's
lost, revoke it and make a new one (README, "Push notifications"). Devices are in the database, so they come
back with it.

## Notes

- LLM: OpenRouter (`OPENROUTER_API_KEY`) or the Anthropic API directly (`ANTHROPIC_API_KEY`). Haiku 5.5 by default, Sonnet 5.5 after "think harder" in the app (`/v1/think`); override with `AIDE_MODEL` / `AIDE_SMART_MODEL`. Voice chats in the app are transcribed by
  `google/gemini-3.5-flash` over OpenRouter, told the names of the courses and habits (`AIDE_TRANSCRIBE_MODEL` to change it; off without an OpenRouter key). Prompt caching is on for both; server-side refusal fallback only works direct, and not on Haiku.
- Before Aide answers a typed message, a router picks the specialist (TypeSafe's Jev on OpenRouter, about 0.2 s; at 60%
  sure or more that specialist answers directly). `AIDE_ROUTER=off` turns it off, `AIDE_ROUTER_MODEL` changes it.
  Typed study answers are marked the same way (`AIDE_DECIDER_MODEL=off` to disable).
- Live calls can be turned off for every device in Settings → Voice; the voice models are then let go and nothing loads
  at the next start (`AIDE_LIVE=off` does it from `.env`). While another project claims the machine with `host-claim`,
  Aide takes no new calls and holds Whisper.
- Typed study turns run on the Claude plan with Sonnet whenever the notes do (Settings → Claude plan);
  voice turns and the other agents stay on OpenRouter.
- Each turn is saved to SQLite only after it completes. A crash mid-turn loses that turn but never corrupts history.
- Every tool call is written to `audit_log`.

## Credits

- **The idea:** [Gabriele De Stalis](https://github.com/DeStalisGabriele) and his
  [daneel](https://github.com/DeStalisGabriele/daneel), which turns Claude Code on your own server into a personal
  assistant on the iPhone. Aide started from it. Thanks, Gabriele.
- **Ideas from other apps:** the code and formulas here are our own, but these apps shaped them.
  - The health scores follow the spirit of [Whoop](https://www.whoop.com), [Bevel](https://www.bevel.health) and
    [Athlytic](https://www.athlyticapp.com).
  - The sleep need and the training load are done the way [Oura](https://ouraring.com) does them (`scores.py`).
  - The Health page's look comes from Bevel.
  - The Study page works the way [Quizlet](https://quizlet.com) does, and lessons the way
    [Brilliant](https://brilliant.org) does.
- **Methods:**
  - Strain uses Banister's training impulse (TRIMP).
  - Food quality uses [Nutri-Score](https://www.santepubliquefrance.fr/en/nutri-score) (the 2023 rules) and the
    [NOVA](https://world.openfoodfacts.org/nova) processing groups.
  - The nutrient lines follow the World Health Organization's guidelines.
- **Data:**
  - [Open Food Facts](https://world.openfoodfacts.org) (ODbL) for foods and barcodes.
  - [GTT](https://www.gtt.to.it)'s GTFS timetable and live feed for Turin's trams and buses.
  - Google Maps and [Tavily](https://tavily.com) for places, routes and web search.
- **Models:**
  - Claude (Anthropic), through [OpenRouter](https://openrouter.ai) or the Claude plan in Claude Code.
  - Gemini for voice and meal photos.
  - [ElevenLabs](https://elevenlabs.io) reads lessons aloud.
  - [Whisper](https://github.com/openai/whisper) (through
    [faster-whisper](https://github.com/SYSTRAN/faster-whisper)) and NVIDIA's
    [Parakeet](https://github.com/NVIDIA/NeMo) for lectures.
  - On calls: [Chatterbox](https://github.com/resemble-ai/chatterbox) speaks (Kokoro when it can't), Silero and
    smart-turn hear when you're done.
- **Libraries and tools:**
  - On the server: [FastAPI](https://fastapi.tiangolo.com), [Uvicorn](https://www.uvicorn.org), the
    [Anthropic SDK](https://github.com/anthropics/anthropic-sdk-python), the
    [Claude Agent SDK](https://github.com/anthropics/claude-agent-sdk-python),
    [caldav](https://github.com/python-caldav/caldav), [Playwright](https://playwright.dev),
    [yt-dlp](https://github.com/yt-dlp/yt-dlp) and [FFmpeg](https://ffmpeg.org),
    [WsgiDAV](https://github.com/mar10/wsgidav), [httpx](https://www.python-httpx.org),
    [niquests](https://github.com/jawah/niquests), [PyJWT](https://github.com/jpadilla/pyjwt) and
    [gtfs-realtime-bindings](https://github.com/MobilityData/gtfs-realtime-bindings).
  - In the app: [SwiftMath](https://github.com/mgriebling/SwiftMath) draws the formulas.
  - Building: [uv](https://docs.astral.sh/uv/) and [XcodeGen](https://github.com/yonaskolb/XcodeGen).
  - Notes: [Obsidian](https://obsidian.md) with Remotely Save.
