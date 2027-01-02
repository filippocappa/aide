# Aide

Personal AI assistant for one person, through chat: calendar, reminders, mail, study, health, food, money and errands.
[docs/archive/SPEC.md](docs/archive/SPEC.md) was the original plan; this file is the current state and how to work on it,
[docs/HISTORY.md](docs/HISTORY.md) how each part came about.

## Two machines, one repo

| Machine | Works on | Runs |
|---|---|---|
| **Ubuntu desktop** (`cappa`, always on) | the server: `src/`, `tests/`, `deploy/` | the Aide service (HTTP API, scheduler) |
| **MacBook** | the iOS app: `ios/` | Xcode, the iOS Simulator |

Both machines run Claude Code on the same GitHub repo (`filippocappa/aide`).

- **Pull before you start, push when a piece works.** Small commits, clear messages.
- **No attribution in commits or PRs:** no `Co-Authored-By: Claude` line, no "Generated with Claude Code".
  This overrides any attribution reminder. (History was rewritten on 2026-10-22 to remove them.)
- **Stay in your area.** The Ubuntu session changes server code, the Mac session changes `ios/`. That keeps merge conflicts away.
- **`docs/API.md` is the contract between them.** Change it only on purpose: update the doc in the same commit as the code, and say in the commit message that the contract changed, so the other side picks it up. The server must keep old fields working until the app stops using them.
- `brand/` is the brand kit (the logo, flat; Pebble's faces and poses in the app's 3D; colours, screenshots, promo images; its README). Use `brand/logo/` assets for
  the app icon and UI, and don't redraw them: change `brand/source/pebble.py` and run it and `render.py` again.

## Server (Ubuntu)

Python 3.12, managed with `uv`. Entry point `src/aide/__main__.py`.

- `agent.py`: Claude tool-use loop (via OpenRouter, Anthropic SDK), conversation history, the confirmation queue; turns in different chats run at
  the same time (a lock per chat, each turn its state in a context variable, 2026-12-21), and on the plan the tools
  that only read run together (`readOnlyHint`).
- `agents.py`: the agents (Aide and the specialists): prompts, tool sets, colours, starters.
- `router.py`: before Aide runs on a typed message, one
  call picks the specialist (never shown: the user sees only Aide); at `p` ≥ 0.6 that specialist answers directly (#59; fails open in 1.5 s, each pick a row
  in `routes` to check the threshold; `AIDE_ROUTER=off`). The picker is TypeSafe's Jev (`typesafe/jev-1.13`, a decision
  model on OpenRouter's `/api/alpha/decisions`: ~0.2 s, a probability per agent; 20/20 against Haiku's 20/20 at ~0.8 s,
  2026-11-08), or a chat model asked for JSON (`AIDE_ROUTER_MODEL=anthropic/claude-haiku-5.5`).
- `decide.py`: decision models (Jev on OpenRouter's alpha `/api/alpha/decisions`): a choice with a probability per
  option. The router uses it, and so does `quiz.mark` for a typed study answer (Study page, lesson checks): Jev ≥ 0.8
  sure it's right is the mark at once, with no feedback; else Haiku's mark and feedback (thinking off: it ran past
  `max_tokens`), Jev's when Haiku fails (85/94 against Haiku's 82/94 with 6 failures, 2026-11-08). `AIDE_DECIDER_MODEL=off`.
- `db.py`: SQLite (WAL) at `data/aide.db`.
- Smaller pieces: `config.py` (settings from `.env`), `usage.py` (what every model and paid API call cost, by purpose),
  `shapes.py` (JSON the API and the digest both send), `fts.py` (full-text search with a question), `lang.py` (Italian
  or English), `transcribe.py` (voice-chat recordings to text on OpenRouter, told how the user's own names are spelled), `agenda.py` (today's and tomorrow's
  calendar in a spoken turn's stamp, #71), `reader.py` (the photo reader: Gemini Flash looks at photos once for Coach's
  food turns), `gmail.py` (`gmail_auth.py`: the one-time setup), `drafts.py` (Secretary's reply drafts before the
  evening digest), `mailfinds.py` (#55: every 20 min, mail that a cheap filter takes for a ticket, a booking or a
  parcel goes to the fast model once; a ticket, booking or race place the mail
  shows as confirmed goes in the calendar by itself (the user's choice, 2026-12-29; trips in Transport, races in Run,
  the rest in the default one), a changed one is moved unless the user touched it (`PlanStore.move`), a cancelled one
  only said, never deleted; one not confirmed is proposed with Add and asked about again in the evening digest
  (`unanswered`); parcels in
  `deliveries`: Today's "On the way", the wake briefing), `serveralerts.py` (#70: every 5 min the usage dashboard's
  limits and machine alerts on cappa, `~/Developer/token`, become `server` pushes that open it; once each, quiet at
  night but for the weekly limit at 95% and a disk nearly full), `scores.py` (Strain, Recovery, Sleep), `weight.py` (readings, the trend, the verdict), `reviews.py`
  (review sessions in the timetable calendar), `datereminders.py` (course dates that aren't exams, as reminders; those to sign up are ticked once Esse3 says signed up),
  `options.py` (multiple choices that don't give the answer away: a page's keys dealt over the letters, a right
  option that stands out by its length rewritten, in pages and lessons; `python -m aide.options "<course>"` evens
  out a course as it stands: done for business law 2026-12-01).
- `phonecal.py` (2026-12-20): the calendars only the iPhone has (Birthdays, subscribed, holidays, accounts added on the
  phone). The app uploads their events (`PUT /v1/calendar/phone`), `PhoneMerged` adds them to every calendar read
  (after the workers' listing, from SQLite) and refuses changes to them: read-only, ids `phone:…`, never a place to
  create an event (`calendars()` lists only the writable ones; `list_calendars` marks the others).
- `tools/`: everything that touches the outside world (`calendar.py` uses `icloud.py`, CalDAV; its listings are read
  and parsed in two `aide.calworker` processes, since parsing in Aide's own held the GIL and stalled every request,
  and a week or more comes from shared 28-day blocks).
- `channels/api.py` (FastAPI): the app's API, the only way in since the Discord bot was removed (2026-10-21).
- `reminders.py`: reminders store and the sync rules. A reminder may carry a place (#56: name, point, radius,
  arrive or leave; `create_reminder`'s `place`: "home" is `AIDE_HOME_ADDRESS`, "here" the phone's fix, else Maps),
  which the phone writes to Apple Reminders as a location `EKAlarm`, so Reminders fires it with the app closed. `scheduler.py`: background jobs (a push for reminders not yet on the phone).
- `push.py`: APNs sender and the devices table (off without `APNS_*` in `.env`; then nothing is pushed). A token APNs calls
  `BadDeviceToken` is tried on the other host and kept there if it works (the phone's Release build has sandbox tokens:
  every push refused 14–21 Dec 2026; the app now reads `aps-environment` from its profile). Every alert
  is kept 90 days in `pushes`: "how many notifications" means `ssh cappa 'cd ~/Developer/aide && uv run --no-sync
  python -m aide.push 1'` (the last 24 hours). The evening is two notifications at 21:00: the evening digest and
  tomorrow's plan question, each its own (together, the question went unseen: 2026-11-30), and never miss twice says
  nothing of its own while the digest is on.
- `photos.py`: photos for chat and food, files in `data/photos/` (backed up once each). `food.py`: meals and food goals (a food day runs 04:00 to 04:00: a snack after midnight is the day before's).
  `foods.py`: saved foods per 100 g with the usual portion, which meals are added up from (`tools/nutrition.py`: Open Food Facts).
  `foodgroups.py` (2026-12-29): how many days a week each kind of food was eaten (vegetables, whole grains, fish…), each saved
  food sorted once by the fast model, the counting code: Food's card, and the answers for Apple's Longevity → Nutrition
  questions, which no app can fill in. A day with no food logged: the evening digest opens with "What did you eat today?"
  (`FOOD_QUESTION`, no push of its own), and a few words are logged as the day's meals.
- `health.py`: Apple Health days, "usual" numbers, sleep and recovery; moods (#86, State of Mind, iOS 18+: `moods`
  on each day, `mood_lines` for the health tool and the evening digest, used gently, never judged). `wake.py`: the wake-up briefing.
  `bedtime.py`: the steady wake time (learnt or set) and tonight's bedtime worked back from it, the evening nudge
  (a `bedtime` Live Activity or a push), the optional wind-down lock, each night against its plan.
  `nudges.py` (#84): what the devices need for their nudges (tonight's bedtime steps, an hour before to three hours
  after; the next day's events as study, `#focus` or other, with the course; the Work list), and what they showed and
  the answers (off task a third time: a 15-min lock on the Work list, the only lock it makes), for Coach (evening digest, `sleep_plan`) and Professor (`study_plan`, the study week) as data. The Mac
  (`Mac/MacNudges.swift`, in Aide Guard) and the phone (`ScreenTime/NudgeBook.swift`, DeviceActivity) decide when.
- `habits.py`: habits and streaks; never miss twice (#52): each evening Coach writes once about daily habits missed
  yesterday and not done today, offering the habit's two-minute version (`minimum`). `digest.py`: daily/weekly/monthly digests and their schedule.
- `study.py`: courses (from the timetable calendar), lectures, notes; the worker that runs `whisper.py` on the GPU
  (Parakeet for English, Whisper for the rest and to pick the language).
  `material.py`: study files (PDFs, page text, search). `vault.py`: the Obsidian vault Aide writes (and reads a
  course's `My notes/` from: a note of the user's left 10 min becomes a typed lecture, `origin` "vault:…", no push;
  and reads back edited topic, exercise and lecture pages: `pageedits.py` tidies what was added once the page is
  left 10 min, only the added lines rewritten, a question in it answered under it as a folded callout and as an Ask
  thread in the course chat, one chat line, no push, Professor's `undo_page_tidy`), served by
  `webdav.py` (its own unit, `deploy/aide-webdav.service`, published by `tailscale serve` on 8443). `moodle.py`:
  the university Moodle's PDFs into the study files (login through the app; the token in `.env`).
  `passwords.py`: saved logins (Settings → Passwords) for the server's own code, never the model's: AES-256-GCM in
  the database, the key a systemd credential (`deploy/aide-passwords.conf`, README "Passwords"), given out only by
  `use()` for an https address on the entry's sites; write-only API, every change pushed. `tools/` never imports it.
  `unito.py`: UniTo's single sign-on in plain HTTP with the saved login (wrong: never tried again until changed).
  `unitimetable.py`: the lecture timetable from UniTo's University Planner (Cineca's public API, no login; the year's
  calendar link in `AIDE_UNITO_TIMETABLE`): Secretary's and Professor's `uni_timetable`, reading a week and adding
  the missing lectures to the study calendar under the course's name (room and teachers in the notes, no location).
  A routed specialist that needs the browser hands the message back with `pass_to_aide` (`agent.py`).
  `esse3.py`: Esse3 read through it (exam sessions with their sign-up windows into the course dates as `by: "esse3"`,
  `official_dates` in `notebook.py`; bookings; the transcript), four times a day, the fast model when a page won't parse;
  signing up and cancelling only on the user's tap (now, or when the sign-up opens: `esse3_wants`), as an Esse3 errand
  (#75, `start_esse3` in `errands.py`): `unito.handoff` gives the browser the login as cookies (never the password), no
  typing, at most two committing clicks, each only on the tapped session (`esse3_mismatch`), never retried or resumed;
  then the bookings decide and the UniTo profile is forgotten (kept 30 min only while it waits for the user).
  From chat: Professor's `exam_signups`, `sign_up_for_exam` and `cancel_exam_signup` (`tools/esse3.py`), the two
  queued, so Confirm is the tap; in the chat it's one message, "Signing you up…" over the errand's card, whose words
  become the result (2026-12-28: `Agent.repost`, `ToolOutput.posted`).
- `engine.py`: OpenRouter or the Claude plan through Claude Code, for the notes and (its own switch) background work:
  routines and watches (Claude Agent SDK, Aide's tools in-process), digests, drafts, titles, objectives.
  Every typed chat turn runs on the plan too, with Sonnet, whenever the notes do (2026-12-20; only Professor's before):
  a turn's photos and files go to Claude Code with the message, as image blocks and text, as on OpenRouter. While the
  plan is at its limit, and for voice turns, OpenRouter's Haiku answers, as it does when the plan fails before a tool
  ran. Never Sonnet on the key.
- `notebook.py`: course notebooks (an Introduction on the exam, a page per topic with questions and flashcards),
  built and grown from the study material, each change proposed in the course chat first; the worker that writes them.
  Practice rounds (2026-12-01): a mock on a few topics only (`write_mock_exam` with `topics`, `count`, `title`),
  two in three questions a short case, the rest a precise rule (as the exam asks), four options and a `hint` (the passage it turns on, folded in the app); a plan
  of rounds goes a few chapters at a time, then a mix of those so far (the user learns this way, not from lessons).
  Prerequisites (#66): `builds_on` per topic (the cheap model, at most 3, no cycles), `in_order` (a topic after what it
  builds on: the Learn path's order); `quiz.weak_prerequisites` (retained below `WEAK`) under a missed answer, and weak
  bases first in practice exams and Due today.
- `charts.py`: Professor's and Aide's `draw_chart` (#67): the spec checked (formulas in x through a small evaluator,
  never `eval`), curves sampled, equilibria worked out; the app draws the card with Swift Charts.
- `persona.py`: how Aide talks to the user (2026-12-10, after Muse's SOUL.md): a markdown text from a warm `DEFAULT`,
  a system block after every agent's prompt (no cache breakpoint of its own) and in the digests' greeting; Aide's
  `change_style` rewrites it when asked ("call me Fil"), the app edits or undoes it (`/v1/persona`; the agent sheet's
  Identity tab: Personality, Instructions, Memory; `PersonalityPage`).
- `undo.py` (#61): small changes made at once (`targets()`: habits, reminders, routines, foods, tram alerts,
  objectives, price watches, food goals and targets) keep the rows they changed, before and after; the reply gets an
  `undos` line with Undo (`POST /v1/undo/{id}`), which writes them back only if nothing changed them since (7 days).
  Screen Time locks and limits are left out on purpose: undoing "make it strict" would loosen a lock.
- `feedback.py`: 👍/👎 on a reply with the whole turn as it ran (tools, results, agent, model, the router's pick).
  "Check the feedback" means `ssh cappa 'cd ~/Developer/aide && uv run --no-sync python -m aide.feedback'`.
- `srs.py`: spaced repetition (#63): FSRS-4.5 over each question's and flashcard's answers in `quiz_answers`
  (one review a day, its worst grade; no state of its own), used by `quiz.py` for picking, mastery and the Due today deck;
  the user grades flashcards (Again/Hard/Good/Easy), a slow right MCQ is Hard, and from 21 days before the course's next
  exam (`QuizStore.exam`: the exam plan's `targets`, else the course's dates) items come due at 95% instead of 90%.
- `examplan.py`: the exam plan (#68): the hours each course's next exam still needs (learn, practise, mocks, review,
  less what's known; at most the credits' own study: 25 h a CFU from Esse3 less the lectures in UniTo's timetable)
  against the free days before it, under a daily cap; no model call. Professor's `study_plan`.
- `dayplan.py` (#84): tomorrow's plan the evening before: at `day_plan_at` (21:00) Aide asks in its Tomorrow
  chat what else the day holds (the question first, in the push too; the router leaves that chat to Aide until the plan is proposed); `plan_tomorrow` places those things, the exam plan's review sessions around them
  (`ExamPlan.week(days=1, busy=…)`), one card to Add; no answer in 90 min: the study around the calendar alone.
- `studynow.py`: Study now, one ~25-min round for the nearest exam (what's due, then the exam plan's next lesson,
  practice, mock or review, a recall after a lesson), no model call; it and finishing a lesson write two lessons ahead.
  "Review the weakest" goes by the points lost in the rounds since a topic was last gone over (`QuizStore.slips`).
- `studyplans.py`: a course's own study plan for its next exam (topics to learn, mocks, reviews, a day each),
  made from the exam plan's topics or laid out by Professor (`make_study_plan`, `change_study_plan`), naming its rounds
  and papers (`exams`); ticked from what was done (a lesson finished, a mock taken), late items kept in order; Study now
  takes its first item not done, and the exam plan's days (the evening question, the study week, the objective) follow
  it (`todo`, `doing`; `follow` in `examplan.py`, 2026-12-30).
- `lessons.py`: a lesson per notebook topic (hook, goals, steps with two multiple-choice checks, each explained for a
  wrong answer; 2026-12-01, a written check right after reading was too hard), written from the topic's notes through
  `engine.py`; marking, Ask and the explanation back; EN | IT in the lesson (`translate`: the fast model, kept).
  Read aloud by ElevenLabs (`speech.py`): a step at a time (its speaker), or the whole lesson as one MP3 (2026-12-01:
  each step, then its checks as question, a 4 s pause, the answer and why; joined by ffmpeg from the steps' own pieces,
  ~5k credits a lesson; Italian in Tiziana's voice, written as it's said first: `aloud.py`) that the app keeps for offline and plays in the background (`Support/LessonListener.swift`).
- `reading.py` (#64, #65): Ask Professor about a passage (a block of the notes, a lesson's step, text selected in a
  PDF) or a course file open beside him: the fast model, with the place's notes or the file's pages; answers cite
  pages, the words checked on the page for the app to highlight; each thread one folded message in the course chat
  (`ask` card, rewritten after each answer). App: `Views/AskViews.swift` (`FileReader`: side by side when wide, a
  panel from the bottom on the phone).
- `standing.py` (#91, step 1 since 2026-12-22): the standing look. At 09:00, 13:00, 17:00 and 20:00 (not in quiet
  hours, `serveralerts.quiet`) one Sonnet turn on the plan gets a snapshot built in code (calendar today and tomorrow,
  mail since the last look, reminders, last night, Esse3, what waits, errands and watches, the last 48 h of chats) and
  its ledger (`considered`: nothing, watch with `until`, prepared, tell; nothing prepared or told twice), with only the
  tools that read (`READS` in `agents.py`), `draft_reply` and `note`. Its mode (`/v1/standing`, Settings →
  Standing look): `shadow` (the default, the trial week: it posts and pushes nothing, `tell` only in the ledger),
  `on` (since 2026-12-29: a look's tells as one message in the home chat, 2 looks a day, 1 of them pushed when a tell asks), `off`.
  `ssh cappa 'cd ~/Developer/aide && uv run --no-sync python -m aide.standing 7'` reads the ledger. Event triggers
  wait for its review. `AIDE_STANDING=off` leaves it out.
- `routines.py`: routines (an agent's scheduled job, posting in its own chat, its log, and the same message in Aide's
  home chat), their schedule and alerts. A routine's webhook (#62): `POST /v1/hooks/<id>` with its own secret (a
  SHA-256 in `routines.hook_hash`, shown once; made in the routine's page), the body quoted after the prompt as data,
  no page opened in such a run (`OUTSIDE_REFUSED`), one a minute, 12 a day; the tailnet only.
- `activity.py`: the feed of what the agents did, behind `/v1/activity`; `/v1/approvals` gathers what waits for the user.
- `objectives.py`: each specialist's objectives for the day, week and month: the store, progress from the data,
  and the planner (one model call per period, through `engine.py`, before the digest that opens it).
- `transit.py`: GTT (Turin's buses and trams): the GTFS timetable (rebuilt nightly into `data/gtt.db`), the live
  feed, the phone's location, and tram alerts with their watcher. `tools/transit.py`: the agents' transit tools.
  `leave.py`: leave-now for calendar events (the event's GTT ride from Maps becomes a one-off tram alert).
- `tools/trains.py` (2026-12-21): Trenitalia's trains and fares from lefrecce.it's own JSON API (public, no login):
  `trenitalia_trains`, every train in a window with its lowest fare in one call (~4 s), Aide's, Secretary's and the
  errands' (which open trenitalia.com only to book). Italo and coaches are still errands.
- `weather.py`: Open-Meteo forecasts (no key, 30 min cache): the `weather` tool, the one-day digests' section, rain
  in a leave-now tram alert.
- `plans.py`: events an agent proposes together (`propose_events`), added when the user taps Add on the week card.
- `upcoming.py`: the next calendar event's Live Activity (a countdown from 30 min before; `live.py` sends it).
- `lockwatch.py`: a Screen Time lock's Live Activity while it holds (a countdown to when it opens).
- `locks.py`: Screen Time locks (one-offs and weekly schedules, unlocking early with a reason); `tools/locks.py`: Coach's.
- `focus.py`: focus sessions (study rounds and breaks, each round a strict lock over all but the focus apps), the
  watcher (the Live Activity at each switch, the end), the check at the end and Professor's post in the course chat.
- `browser.py`: Aide's own Chrome (Playwright; Google Chrome, desktop, headed on Xvfb `:99` (`deploy/aide-xvfb.service`), only the window phone-sized (#76); a profile per site in `data/browser/`),
  the page listing the model reads, the live view's screencast and input. `read_whole`: a page as it shows, folded parts opened, every
  tab, the pages behind Next or Load more, for `fetch_page` (`tools/search.py`; its own profiles in `data/reading/`,
  closed after each read; Tavily when it fails; long pages in parts of 30k). `errands.py`: browser errands (the store,
  the runner and its phases, the commit guard, the purchases log; one on a unito.it page logs in with the saved UniTo
  login, `unito_login`, its profile deleted at the end); `tools/browser.py`: Aide's and the errand's tools.
  Trust (2026-12-13): each confirmed send is kept in the errand's `progress` and needs the site's own words
  (`confirm_done`, checked on the page), else the result says the site didn't confirm it (`verified`); later phases
  are told what was sent; at the limit it asks "Go on?"; a broken phase is tried again once, while the plan's turn cap isn't a break: the phase carries on from the page; what only the user knows
  is asked once, first; `do_steps` does up to 8 page actions in one model call, each through its own tool's guard. `siteaccounts.py`: whether the browser is still logged in on each site (once a day and after a
  login, the fast model on its home page), on the Browser page and in an errand's first prompt.
  `playbooks.py` (#90): what errands learnt on each site. After an errand ends done and verified, the fast model
  rewrites the site's playbook (a route of at most 10 lines, at most 5 traps) from where each step was and what it did,
  never what was typed; a failed one only adds watch-outs; lines with personal data or that read as skipping a check
  are dropped. The next errand there gets it as hints under its task; two failures in a row cut it to its traps. Not
  for Esse3. `GET`/`DELETE /v1/browser/playbooks/{site}`, `python -m aide.playbooks`; in the app on the Browser page ("What Aide has learnt").
  `browsing.py`: the page tools and their read-only guard, shared by errands and chat; in chat (#77) Aide's
  `look_at_page` (screenshots the model sees, the latest two in a turn, a line in the history) and `browse_page`
  (clicks through, refusing anything that buys, sends, signs up or logs in: that's `start_errand`), a page per
  conversation in the reading browser, its cookie banner refused, kept 5 min for a follow-up, 15 page calls a turn.
  `pricewatch.py`: price watches. `releases.py`: release trackers (research by an errand, the user's picks, a daily
  look by the fast model, and the timed drop, reminder or price watch each pick calls for).
- `livecall.py`: live voice calls (#34): a voice behind an adapter listens and speaks over `WS /v1/voice/call`: the
  local one (`localvoice.py`: Silero and the smart-turn model hear when you're done, Parakeet v3 writes it down,
  Chatterbox speaks in its own service (`deploy/chatterbox/`, voices cloned from `data/voices/en.wav` and `it.wav`,
  streamed, `deploy/aide-voice.service`; Kokoro on the CPU while it's down); `voicemodels.py` loads them in the service at start, ~25 s and
  ~5 GB of the GPU, and lets them go while Whisper has a recording) or OpenAI's GPT-Live (`gptlive.py`, `AIDE_LIVE=gpt-live`: `gpt-live-1.1`, $0.05 a minute; ready but not on, 2026-12-04: no `OPENAI_API_KEY` on cappa yet, and Italian isn't among its voices' languages, so try a call in each first); each spoken request is a normal turn for the chat's agent (Aide on a call, or in the voice mode, uses every tool itself, with the specialists' rules in `AIDE_VOICE_PROMPT`, instead of asking: ~2.5–3 s against ~5 s; no thinking in spoken turns; the cache warmed when a call opens), a spoken yes or
  no to queued actions is decided in code (`consent.py`), the call kept in `calls`. Off with `AIDE_LIVE=off`, or with neither a GPU nor the key; the app's Settings → Voice → Live calls (`PUT /v1/voice`, 2026-11-21) turns them off for every device: the models let go, `aide-voice` stopped, nothing loaded at the next start. The message box's microphone is dictation (`Support/Dictation.swift`, `/v1/transcribe`).
  `voicequiz.py`: a spoken multiple-choice answer in a course chat's quiz marked with no model call.
- `videos.py`: YouTube videos (yt-dlp, captions or Whisper, the brief, frames), posted back in the chat it came from.
- `finance.py`: payments, categories, the month, subscriptions, budget, accounts. `banks.py`: bank accounts through
  Enable Banking (PSD2, read-only): linking, the reads (4 a day and when Money opens), matching taps to the bank's records.
- `deploy/aide-status.py` (`aide-status.service`, system python, outside Aide): every 10 s what's going on on cappa
  (Aide's and the voice's state, this user's Claude Code sessions with their project and busy or idle, what else holds port 8787, roenlabs'
  emulator, Expo, Metro or Gradle, memory) into `~/.local/state/aide-status/host.json`, which tailscaled serves at
  `/aide-status/host.json`, so the app can say why Aide is down: a coloured line and a word at the top (the
  Mac's window title, after the date on the phone's Team tab), a tap says why (`Support/ServerStatus.swift`; the Mac's system title stays hidden).
- `host.py` (#83): Aide steps back for app development on cappa (Roen). `deploy/host-claim <what> -- <command>`
  (on PATH as `host-claim`, said in roenlabs' CLAUDE.md) claims the host while the command runs (a file per claim in
  `~/.local/state/aide-host/claims/`), and what runs without it is seen from its processes; meanwhile Aide takes no
  new calls (a call going is finished first, at most a minute's wait for the claim), lets the voice go, and holds
  Whisper (a lecture `waiting_for`); 2 min after it all stops the voice loads again if Live calls are on. Aide's
  side in `aide.json` beside the claims; aide-status.py and aide-budget.sh read both.
- `backup.py`: nightly backup to `~/aide-backups` (`deploy/aide-backup.timer`; restore notes in README.md).

```bash
uv run pytest                       # tests; keep them green
uv sync --extra whisper             # after a pull that changed dependencies (the extra: Whisper on the GPU)
systemctl --user restart aide       # deploy after changes (it runs from this checkout)
journalctl --user -u aide -f        # logs
```

Rules that matter here:
- **Destructive or outward-facing actions are queued in code** and run only after the user's `POST /v1/confirm` (Confirm in the app). Never let the model execute them directly.
- What a queued action answers after Confirm is read by the user: a plain sentence ("Sent to Anna Bianchi.", "Moved Dentist to…":
  no ✓, address, subject or "queued"; ✗ only in front of a failure, which the app looks for), no notes to the model in it. An email waits with its
  whole text (`Described`, `mail` in the API), since the summary is cut.
- Each user message is stamped with local time and the live queue. The model shouldn't rely on remembered times or queue state.
- Secrets live in `.env` only (git-ignored), saved logins in `passwords` (encrypted, the key outside the repo and backups). Never commit or print them.
- Times: store UTC, talk to the user in `AIDE_TIMEZONE` (Europe/Rome).
- Memory: cappa has 15 GB and is also the user's dev box (an Android emulator, Expo). Aide and its voice share
  `deploy/aide.slice` (8 GB, 1 GB of swap; killed inside it, never cappa frozen, 2026-11-07; 10 GB while no
  emulator, Expo or Gradle runs or is claimed: `deploy/aide-budget.sh`; the voice let go meanwhile: `host.py`); each restart reloads
  the voice models (~5 GB for a minute), so one restart per deploy. Tests on cappa go in a capped scope:
  `systemd-run --user --scope -q -p MemoryMax=4G -p MemorySwapMax=0 uv run pytest`.

## iOS app (MacBook)

SwiftUI, iOS 17+, Xcode project in `ios/Aide/`. Paid Apple Developer Program account (active since
2026-10-20; team ID in `Signing.local.xcconfig`), so:
- Sign with the paid team, not "Personal Team". Installs last a year, and TestFlight is available.
- **Push notifications** (APNs): live since 2026-10-20 (the key on `cappa`, in `~/.config/aide/`, its ID in `.env`). `PushService` registers the
  device token, silent `sync` pushes run the reminders sync, taps route through `AppEnvironment.open(_:)`.
- The phone uploads its own calendars the server can't read (Birthdays, subscribed, other accounts, On My iPhone; never the iCloud account's) with `PUT /v1/calendar/phone` (`Sync/PhoneCalendarService.swift`): the full list every time, 7 days back to 60 ahead, skipped when unchanged (hash) but sent at least every 6 h; on launch and coming forward (15 min), the silent `sync` push, the background refresh and `EKEventStoreChanged`. Phone-only; `phone:` events can't be moved or deleted.
- Push is opt-in per Mac: `AIDE_ENTITLEMENTS = Aide/Aide.entitlements` in `ios/Aide/Config/Signing.local.xcconfig`
  (see the `.example`). This MacBook has it on. A Personal Team can't sign it.
- The team ID goes in `Signing.local.xcconfig`, not in Xcode's Signing tab: `xcodegen generate` rewrites the project.
- Develop against the **Simulator** (no signing needed). Install on the phone only to try it for real.

```bash
cd ios/Aide
xcodebuild -scheme Aide -destination 'platform=iOS Simulator,name=iPhone 18 Pro' build   # compile check
xcodebuild -scheme Aide -destination 'platform=iOS Simulator,name=iPhone 18 Pro' test    # unit tests
```
(Check `xcrun simctl list devices available` if that simulator name doesn't exist.)

What the app does, v1:
1. **Chat** with Aide, with photos.
2. **Today:** today's calendar events and reminders.
3. **Reminders sync** with Apple Reminders through EventKit. The app is the only part that can touch Apple Reminders. Each synced reminder gets an EventKit alarm at its due time, so **Apple** notifies the user even with the app closed. Reminders that haven't reached the phone are pushed.
4. **Settings:** server URL and API token, kept in the Keychain. Never hardcode them.

The app reaches the server over Tailscale (the phone needs the Tailscale app). Everything is in `docs/API.md`.

### The Mac app (same project, target `AideMac`)

The phone's app in a Mac window (#89, 2026-12-14): the same pages (`AppTab` in `Views/AppTabs.swift`, shared), Pebble's
header on every page, the phone's colours, and the phone's sidebar (`ChatsView`'s drawer: the pages, Connectors, side
chats, Settings behind the gear, search, ✎) beside the page in a window 760 pt or wider, sliding over it in a narrower
one (as narrow as 390 pt, a phone's column); ☰ or ⌃⌘S shows or hides it (remembered, `macSidebarShown`), and while
it's hidden the `TabCapsule` sits at the bottom. The sidebar has the phone's five pages (`AppTab.mac`, #94: Chat,
Today, Study, Health, Screen; Goals, Habits and Food are places on them, `AppTab.tab`, `choose()`). Activity is in Aide's sheet, as on the phone. macOS 14+, bundle
`$(AIDE_BUNDLE_ID).mac`, its own server URL and token in the Mac's keychain. Same server, same API, no contract of its
own except `app: "mac"` on `POST /v1/devices`. What only the phone has stays on the phone: Apple Health uploads, Live
Activities, location, the meal camera, the Apple Reminders sync, the silent pushes (the Mac reads what
the phone sent; a reminder ticked on the Mac goes through the server and the phone's next sync).

- `Mac/AideMacApp.swift`, `Mac/MacRootView.swift`: the app, one window (a second would share the one
  `AppEnvironment`), `MacNavigation` (the page and the sidebar; `go(_:)` for the panel, Peek and the glance), the
  menus (⌘N new chat, Go → the pages on ⌘1–5,
  ⌃⌘S the sidebar, Show in Menu Bar) and the Pebble in the menu bar (the
  small cut, `MenuBarPebble`, cropped to the Pebble, 15 pt tall, a template). The Pebble opens a panel, not a menu
  (`Mac/MacMenuBarPanel.swift`): Pebble breathing with the greeting, Ask Aide (a new chat in the window), the glance,
  a week strip with a dot per calendar and the chosen day's events (today: what's left and its reminders), what's
  waiting, the tabs as icons. The window toolbar has no background of its own (no hard
  line) and only the server's status in it. Closing the window leaves Aide running.
- Peek (`Mac/MacPeek.swift`, `Mac/MacPeekTiles.swift`, after peek.zone): hold fn ⌥ (`MacChordWatcher`, needs
  Accessibility) and a non-activating `.screenSaver` panel shows the board over every space; a tap keeps it (`keep()`).
  Tiles are `PeekTile`s in `PeekLayout` (UserDefaults `peekTiles`), packed by `PeekMasonry`; Arrange moves, resizes
  (span) and adds them; `PeekData` loads only the kinds on the board; web tiles keep their `WKWebView` in
  `PeekWebViews`. A question asked there goes through the shared `ChatViewModel` and its reply is drawn on the board.
- On the Mac, Return sends in a chat (`MessageBox`'s `onReturn`; Option-, Shift-, Cmd- or Cmd-Shift-Return is a new line), drops go through
  `dropZone` (`Support/Drops.swift`, #78): an overlay says what the drop will do (the agent's Pebble, or the course)
  or that it isn't taken; photos and PDFs on a chat go into the message, PDFs or recordings on a course page are
  uploaded, photos on Food log a meal, and on any other page they start a chat with Aide (`composerDrop`).
  `-previewDrop takes|refused` shows the overlay in a debug build.
- Push (`Mac/MacAppDelegate.swift`): alerts only, with the topic `<bundle id>.mac` (the server's `push.py`). Off unless
  `Signing.local.xcconfig` sets `AIDE_MAC_ENTITLEMENTS = Mac/AideMacPush.entitlements`, which needs the Mac registered
  on the team (`xcodebuild -scheme AideMac -allowProvisioningUpdates -allowProvisioningDeviceRegistration build`
  once). Without it the app doesn't ask APNs (`UIApplication.canPush`).
- Screen Time on the Mac (#30, in progress): Apple's Screen Time API is iOS-only, so Aide enforces the phone's locks
  itself. `Mac/MacScreenTime.swift` reads `/v1/locks` (on open, after a chat turn, every minute, on wake) and works out
  when each holds with `ScreenTime/LockClock.swift` (shared with the phone and its extensions), waking at the next
  start or end; the menu bar panel's glance says "Locked until 07:00". Step 2 (2026-11-01): the Mac app is no longer sandboxed
  (it quits other apps, an Apple Event). What a lock covers is the Mac's own, "only these" apps by bundle ID, kept on
  this Mac (`MacLockApps`). `Mac/MacShield.swift` quits a covered app when it opens or comes forward (hides it if it
  won't quit) and Pebble pops up asleep over its Dock icon with Open anyway. The Locks page
  (`Mac/MacScreenTimeView.swift`, its pieces in `Mac/MacLockParts.swift`; 2026-11-29), tabs Schedule · Limits · Lists ·
  Browsers: the week with every lock painted (a click or drag on it opens a popover by the block, `Mac/MacLockTimes.swift`:
  a suggested name like "Mornings", from and to, the days it repeats on like an alarm, the list, Strict), a card per lock,
  each lock's editor in three steps (2026-12-15, on the phone too): what it closes (a list), when (times as rows over the week), how hard on this Mac and on the iPhone (strict, free time: different ones make a lock in two parts), a heads-up and the way out under More; Lock now is a popover (a list, how long,
  strict). The old "usual apps" (`MacLockApps.usual`) show as the list Distractions: Lock now's and Coach's. Debug builds:
  `-shieldTest 2` adds a local 2-minute lock.
  Aide Guard (#85, 2026-11-23, `Mac/MacGuard.swift`, `Guard/`): a quit Aide left Bedtime unenforced, so the shield,
  Pebble's nudge and `MacUsage`'s counting run in a helper, `AideGuard.app` in Aide.app's `Contents/Library/LoginItems`,
  a LaunchAgent (`SMAppService.agent`, KeepAlive; its plist written at build time by AideMac's script phase) that
  launchd starts at login and again whenever it stops, and that restarts itself when a new Aide is installed. It's
  registered only from /Applications. The app hands it the server and token (a 0600 file it takes into its own keychain
  items), both read the Mac's picks from the app's defaults (`MacGuard.defaults`), and each tells the other after a
  change (`MacGuard.tell`, a distributed notification). While it runs the app's own shield and counting stand down and
  Quit is free; turned off in Login Items, the app enforces while open: Quit refused in a strict lock, asked in any
  other. Its own TCC asks (Automation per browser, Accessibility for the Dock icon) are "AideGuard". Debug locks for
  it: `defaults write <id>.mac.guard shieldTest -int 2` (and `shieldApps`), `launchctl kickstart -k
  gui/$(id -u)/<id>.mac.guard`, then `defaults delete` both. After installing over /Applications/Aide.app, open it again.
  Daily limits on the Mac (2026-11-01): the phone's limits, each with its own Mac apps (`MacLockApps.perLimit`),
  counted from this Mac's own time (`Mac/MacUsage.swift`) and held until midnight when used up (`MacHold` is a lock
  or a limit holding now, what the shield and the unlock sheet show); a hit goes to the server with `days: []`.
- The Screen section (`Mac/MacScreenPage.swift`): the phone's Screen tab for this Mac, Day · Week · Month, Lock now (the
  popover) and Locks (⇧⌘,) in the corner, a line under the date only while a lock or limit holds, the report drawn by the phone's `Usage/UsageReportView.swift` (shared;
  on the Mac app icons come from the bundle ID). `MacUsage` records it in Aide Guard (the app reads the files; it
  opens at login too, `Mac/MacLoginItem.swift`, Settings → This Mac): every 5 s one app gets the time, so it's never doubled: the app in
  front if touched in the last minute; else an app playing a video (it holds the display awake; `runningboardd` holds it
  for Safari's WebKit) up to 30 min, in front or on the other screen (after that only for limits and free time); else, still up to 5 min (reading), the app in
  front once you touch something again (dropped after 5 min). A video on the side also counts for the limits covering it
  (`limits` in the day's file), not for the total. A pickup after 5 min away, a JSON file a day in Application
  Support/Aide/usage (120 days), never sent to the server.
  Websites (2026-11-01, `Mac/MacBrowser.swift`): in Safari and the Chromium browsers (Chrome, Arc, Brave, Edge,
  Vivaldi, Opera) each tick asks the front tab (AppleScript, 1 s timeout; macOS asks once per browser, a "no" or
  Firefox is just the app; when the browser won't answer, the site the extension says is in front, `front` in its
  beat, 1.3+: macOS's Automation question for Aide Guard never showed, 2026-11-30) and keeps only the site (youtube.com), never the URL: `sites` in the day's file, part of the
  browser's time. The report shows a Websites card and a browser's sites when it's opened (`UsageSite`, Mac-only data
  in the shared view). Locks and limits take sites beside apps ("site:youtube.com" in the same sets, `MacSites.covers`
  matches subdomains), counted in any browser in front or playing on the side; when one holds `MacShield` closes the
  tab (not the browser) at the next tick and Open anyway opens it again.
  Parts of sites and the browser extension (2026-11-29, `ScreenTime/SiteRule.swift`, `Mac/MacExtension.swift`,
  `Extension/`): a list takes "site:youtube.com/shorts" (a path), "site:youtube.com/" (the home page) and
  "allow:youtube.com/watch" (an exception, that list's only). One MV3 extension for Chrome, Arc, Brave and Safari stops
  a held page before it loads (network rules where no allow is under the site, else the navigation and history
  events) and shows `blocked.html`, which goes back by itself once the page is free (Pebble's Open anyway, the hold's
  end). Safari can't go to the extension's own page (the tab stayed blank, stuck loading: 2026-11-30), so there
  `guard.js` asks at the start of each page and draws the same page in the tab itself (`held.js`: the words, shared),
  its videos paused; Aide Guard leaves Safari's tabs to it while extension 1.2+ beats. Its test:
  `node ios/Aide/ExtensionTests/safari.test.js`. `MacShield` writes `rules.json` every 2 s and reads each browser's beat in
  ~/Library/Application Support/Aide/extension/ (`ExtensionFiles`): Chromium reaches them through Aide Guard's own
  binary as its native messaging host (`MacExtension.runHost`, `Guard/main.swift`; the host manifest written into
  each browser's folder, the unpacked extension copied to ~/Library/Application Support/Aide/Browser extension, a
  fixed ID from the manifest's `key`), Safari through the `AideSafari` app extension (sandboxed, that one folder
  opened). A page it stopped makes Pebble say why on the Mac. No way around it: while any hold has websites, a
  browser without the extension beating (or kept out of private windows) and Firefox and the like are quit, with
  Pebble saying why (not in the first hour after the folder first appears: time to set it up). The Locks page's Browsers tab
  shows each browser and how to turn it on. yt-dlp (or youtube-dl, `python -m yt_dlp`) run from a Terminal for a held site
  (a bare video id counts as YouTube) is stopped too, with ffmpeg under it (`Mac/MacDownloads.swift`, every 2 s while
  websites are held), and Pebble says so. The extension's test:
  `node ios/Aide/ExtensionTests/background.test.js` (and `channels.test.js`). Extension 1.4 (2026-12-25): each Chromium
  profile beats for itself (a file a profile); one without the extension only shows on the Browsers tab, not closed.
  Allow lists, channels, ways out, breaks (2026-11-30): a list with `only` keeps open only what's on it (the
  "mode:only" marker in `MacSites`; the Dock, Spotlight and the like always open, `MacLockApps.alwaysOpen`; on the
  phone everything but its pick is shielded; limits don't take them). "site:youtube.com/@name" and
  "allow:youtube.com/@name" name a channel: the extension's `youtube.js` tells it a video's channel and the page waits
  for it. A lock's way out (`unlock`) beside the reason: typing a random text (`Mac/MacWayOut.swift`'s `WayOutStep`,
  no pasting), a restart first (the request kept on the device, sent after the boot time passes it), a friend's
  password or set hours (the server's `guard`: those two also stand before turning it off, changing or deleting it).
  An allowance of minutes per time on, taken as breaks (or with `break_minutes` only as breaks of that length, each asking why: Pebble's "5-min break · 2 left") (the shield dropped until `break_until`; a break still counts
  as on for what may change), and `warn`: a heads-up before it starts and a minute before a break ends (`MacHeadsUp`,
  Pebble's card; local notifications on the phone, `Support/ScreenTimeExtras.swift`).
- Course folders (#73, `Mac/MacCourseFolders.swift`, Settings → This Mac → Course folders): each subfolder of the
  chosen folder is a course (guessed by name, or chosen); its PDFs go up once (`POST /v1/files?from=folder`, by SHA-256),
  the course's Moodle files come down into `<course>/slides/`, `exercises/`, `exams/`, `infos/` or `readings/`
  (`kind(name:section:)`), tagged Moodle in the Finder (never sent back, never copied again once deleted).
  State in Application Support/Aide/course-folders.json, a log beside it; every 10 min and when the app comes forward.
- `Mac/MacServices.swift`: stand-ins with the same names as the phone-only services (`HealthService`,
  `LiveActivities`, …); `project.yml` leaves the real ones out of `AideMac`.
- The Mac look (2026-10-31): `Mac/MacList.swift` makes `List` a grouped `Form` (rounded inset sections, no heavy
  lines; buttons in rows are accent text), the phone's black and greys since #89, and
  `Mac/MacNavigationStack.swift` makes `NavigationStack` give a sheet a glass close button (Esc) in its top-left
  corner, since phone sheets often close only by swiping. Both shadow SwiftUI's types for `AideMac` only.
- Sheets: macOS opens a sheet at its *minimum* size (an ideal size is ignored), so `MacSheetSize` works the minimum
  out from the window (`MacRootView`'s own sheets: `.macSheet(windowSize)`, and no `.frame(minWidth:)` around a
  sheet's stack: a smaller outer minimum makes the sheet narrower than the stack, cut off on both sides) (`macWindowSize` in the environment, set by `MacRootView`): a sheet about two thirds of it, a
  cover (`fullScreenCover`, `.macCoverSize()`, a no-op on the phone: slides, a video's page) nearly all of it. A centred
  title by the close button is `.macSheetTitle(_:)`; then keep `navigationTitle` to iOS (the Mac shows it too). Sheets
  don't inherit the window's styles, so each gets `.toggleStyle(.phoneSwitch)` (the switch at the row's end) and the
  grouped form again. A Mac `Button` centres its label's lines: give multi-line rows `.multilineTextAlignment(.leading)`. `.pageColumn()` keeps a ScrollView page's column at 860 pt;
  `List` (a `Form`) is 820 pt wide in the middle. On the Mac, `Theme.toggle` is the accent (ivory), not green.
  `.toolbar(.hidden, for: .navigationBar)` hides the back chevron there (`MacPhoneBar`).
- A practice exam, a lesson, the Learn path and the Study page (quizzes) open as a card over the page inside Aide's
  one window (`macWindowCover`, `Mac/MacCoverLayer.swift`; `fullScreenCover` on the phone): not a sheet, since macOS
  won't take a window with a sheet into full screen, and not a window of their own (they piled up, 2026-11-03). The
  card is the sheet's size with a border, in full screen too (the window's green button); its ⤢ (⇧⌘F,
  `MacCoverExpandButton`, remembered) makes it fill Aide's window, the title and toolbar hidden meanwhile. One opened from a card goes on top. `dismiss` doesn't close a card: `coverClose` does (the views' Close), and so does the X its
  `NavigationStack` puts in the corner (`macCoverRoot`). Toolbar items in a card would land in Aide's window toolbar, so
  the cover views keep theirs to the phone (`coverClose == nil`, titles through `.macSheetTitle`).
- `Mac/iOSCompat.swift`: lets the shared views build unchanged: `UIColor`/`UIImage`/`UIPasteboard` as their AppKit
  twins, `navigationBarTitleDisplayMode`, `topBarTrailing`, `keyboardType`, `fullScreenCover` (a sheet) and the like.

### The Watch app (same project, target `AideWatch`, #58)

watchOS 10+, `$(AIDE_BUNDLE_ID).watchkitapp`, embedded in the phone's app; complications in `AideWatchWidgets`
(`.watchkitapp.widgets`): the next event, habits done, Talk to Aide (opens already listening). It opens on a home
(2026-12-29, `HomePage`): the chat first (its last line; no microphone there, the user's choice), then a tile each for
Calendar (two weeks, a day at a time), Reminders, Habits and Limits (− and +, shown at once; taps in a row go as one
`add`), each a page one tap in, all on one screen without scrolling. Until something is read its place shows a
breathing placeholder of the same size (`Placeholders.swift`; `dayLoading`, `chatLoading`), never a hole.
- Chat (`ChatPage`): one Talk pill at the bottom, in the middle, no keyboard. It records at once
  (`Support/Dictation.swift`, AAC with no container, `/v1/transcribe`) and sends only on Send, in Talk's place (or a double tap),
  under the voice's waveform (`VoiceWave`: a bar every 0.1 s, where they are worked out from the clock and drawn at the
  screen's rate, 0.2 s behind so a late reading never stops them). At two minutes, or in the background, it stops and what was said waits with its own Send.
  `WatchStore.Turn` is where a message is: written down, sending, Aide's three dots with the step it's at, the reply as
  it's written, else "Not sent" with Send (the same `client_id`). With the wrist down watchOS freezes the app at once,
  so what sends runs in `awake` (`performExpiringActivity`, ~30 s). A typed turn with
  `device: "watch"`, so Sonnet on the plan with every tool itself, no specialist asked, at most ~35 words
  (`brief`, `AIDE_WATCH_PROMPT`; "how's my week" 25 s before, 7 s so); nothing read aloud. Confirm and Cancel for what
  it queued. A tick for Talk and Send, one sound for the reply (more were "a lot of chimes"). Nothing else is read over
  the link while it listens or a message is on its way (`talking`), and the page follows each step to its last line.
- `Watch/`: the app (`WatchStore` the state, `PhoneLink` the phone's side of the link); `WatchWidgets/`;
  `WatchShared/WatchSnapshot.swift` what the complications read; it reuses the phone's Models, `APIClient`,
  `AppSettings` and Keychain.
- Only the phone has Tailscale, so the phone (`Support/WatchLink.swift`, WatchConnectivity) hands the Watch the server
  and token (kept in its own keychain) and makes requests for it (`Shared/WatchRelay.swift`): through the phone when
  it's near, else straight, the other way on a connection error. A big answer comes compressed, in 48 KB parts, a big
  request (a recording) goes up in pieces, and a streamed reply is passed on as it comes (`WatchRelay.Live`), so the
  phone and the Watch need builds of the same day or later (2026-12-29). When iOS ends the phone's ~30 s in the
  background, the Watch is told at once and follows the chat's `working` instead. No contract of its own.
- Trying the way through the phone (no simulator has it): `devicectl device process launch --console
  --terminate-existing --device <watch> com.filippocappa.aide.watchkitapp -- -relayTest YES` (`Watch/RelayTest.swift`:
  reads, a count of +0, two recordings' worth, a message in a chat of its own, deleted after). Looks in the simulator:
  `-fakeVoice YES` moves the waveform.
- What the Watch did and which way each call went, with the reason when it failed, is in its own log (`WatchLog`, no
  words of the user's): `devicectl device copy from --device <watch> --domain-type appDataContainer --domain-identifier
  com.filippocappa.aide.watchkitapp --source Documents/watch.log --destination <file>`, with the Watch awake.
- A new watch: Xcode's Device Hub (+ → Pair Nearby Device…) while the watch shows Settings → Privacy & Security →
  Developer Mode; then build the `AideWatch` scheme for the watch once (that registers it), then `Aide`.
- `APIClient` must stay free of QuartzCore (watchOS has no `CACurrentMediaTime`: its clock is
  `ProcessInfo.systemUptime`).
- The first device build needs `-allowProvisioningUpdates` once, to make the two Watch App IDs with the App Group.

Keeping both working:
- **Build both before pushing a change to `ios/Aide/Aide/`.** When the Mac build breaks on something new from iOS:
  add it to `Mac/iOSCompat.swift` if it has a Mac meaning (or none: a no-op), else wrap it in `#if os(iOS)`.
- A new file that only makes sense on the phone (HealthKit, ActivityKit, a camera…) goes in `AideMac`'s `excludes` in
  `project.yml`, with a stand-in in `Mac/MacServices.swift` if shared code calls it.
- `#available(iOS 26, *)` needs `macOS 26` too: `#available(iOS 26, macOS 26, *)`.

```bash
cd ios/Aide
xcodebuild -scheme AideMac -destination 'platform=macOS' build    # the Mac app
xcodebuild -scheme AideWatch -destination 'generic/platform=watchOS Simulator' build   # the Watch app
```

## Where things stand

Built on both sides and in use unless it says otherwise. Each area's contract is its section in `docs/API.md`; how it
came about, with dates and what was tried, is in [docs/HISTORY.md](docs/HISTORY.md) and the closed issues.

- **Chat and the team:** only Aide to the user (2026-12-10). The specialists (Secretary, Professor, Coach; Finance is
  off) are parts of Aide inside the server, each with its prompt, tools and memory, so a turn loads only its area's
  rules (the router, #59, picks invisibly; typed turns are Sonnet on the plan): they speak as Aide in the first
  person (one rule in every prompt, `_BASICS`), and every push, Live Activity, step and activity line says Aide
  (`agents.shown()`, `looking()`). Agent ids, `by`, `routed`, `consulted`, `/v1/team` stay in the API for old builds.
  The app draws Aide's Pebble and name for any agent id (`ChatViewModel.agents` holds only Aide, `everyone` all of
  them for Connectors; `Figure` is always Pebble), Activity is one feed, Memory one list, objectives go by area (Days,
  Study, Health: `ObjectiveArea`), and no screen says Professor, Coach or Secretary. The Team chat is gone (its
  links open Aide's home chat; the Team widget is Aide's). Before: `ask_agent`, the router, queued messages (#69),
  streamed replies, photos, cards under replies (`attachments`, `open` links into the app), the confirm queue,
  Activity and approvals (#12). Chats readable offline (#79, `Support/ChatCache.swift`: the server's JSON kept per
  device, 30 chats per agent and the course chats, photos up to 200 MB) and written offline (#80: the #69 queue kept
  on the device, each message's `client_id` answered once, `written_at` in the stamp; on the phone a background
  refresh sends it too). Old chats (#81): grouped Pinned, Today, This week, Earlier; archived after 14 days untouched
  (`archive_idle`, not course or routine chats) or by hand, a new message brings one back; Delete asks first and
  leaves the agent's memory as it is; no compression yet.
  Home (2026-12-09, after Meta's Muse, step 1 of a simpler app): the Chat tab is the chat itself (`HomeView`): Aide's
  home chat, one endless chat (`GET /v1/conversations/home`, never archived; `ChatViewModel.openHome`, its id kept for
  offline), with the day's greeting at its end until you've written that day; ✎ a side chat with Aide; the chat you last
  wrote in carries on at launch if that was in the last 3 hours (an agent's post doesn't count). On the server, every
  chat's turns that fall out of the model's window (`_window`, past 20–29) are summarised by the fast model in the
  background before the window moves (`_summarise_ahead`; `summary`, `summary_turns` on conversations), the summary in
  the window's note. One chat (2026-12-09): what the agents write on their own goes in Aide's home chat, a
  specialist's with `by` (`Agent.post(…, by=)`, `home_chat()`): never miss twice, the study week, tomorrow's
  question, routines and watches, the digest greeting, shared videos; course chats and the Food log stay their own.
  ☰ on the phone slides the whole app aside for a sidebar (`ContentView`'s drawer, `ChatsView` with
  `drawer`, laid out as Muse's: Aide's name, TABS, MORE (Connectors, a sheet laid out as Muse's: the accounts, then cards by kind (no specialists' Pebbles on them: the app is Aide's alone); only outside services (`ConnectorLogo.outside`): the server's other groups, memory, routines, objectives, settings and the like, are Aide's own features, not shown; products show their App Store icons, `ConnectorLogo`, `Assets.xcassets/Logos`), SIDE CHATS (only Aide's chats you started: no specialist, routine or course chats; a long press Pins, Archives or Deletes one; Archived at the end), and Settings, a search
  field and ✎ at the foot); a drag from the chat's left edge opens it (`HomeView`'s `edgeSwipe`, `drawerPull`), a tap or drag on the app closes it (`SideDrawer` in `AideApp.swift`: the drag lives there,
  measured on the screen, and the app has no shadow, or it stuttered). On the Mac ☰ is still a sheet (`ChatsView` as
  the menu, Aide's chats).
  Steps 2 and 3 (2026-12-09): Pebble sits in a round frame (`PebbleFrame`) with a small name tag under it (the step
  while this chat's reply comes; Pebble holds what it's at: a magnifier, a book, a pencil, the calendar…, `PebbleProps` from brand/source/pebble.py); either opens the agent's sheet (`AgentSheet`, after Muse's avatar sheet: an X,
  Pebble, Connected, then Activity · Approvals · Scheduled · Identity, the first three `ActivitySheet`'s `part`s as
  plain rows (`PlainRow`, `EmptyTab`), Identity the Instructions and Memory cards). Memory and Instructions are
  document pages (`DocumentPage`: an italic line on what the page is, then headings and bullets, no cards), the
  style for pages that are mostly read. The message box is the system's glass, untinted, as Muse's.
  The phone's tabs are the system's TabView on iOS 26 (#92, 2026-12-21, as in Lapis: Liquid Glass, with labels, and
  the lens that follows a finger sliding along the bar; Settings drawn over the tab you were on, never a `Tab` with
  `.hidden()`: selecting one crashes, 2026-12-26; Today's badge `waiting`), and our own
  glass capsule of icons before it (`TabCapsule` in `Views/AppTabs.swift`, 2026-12-09; the Mac's while its sidebar is
  hidden). Either way `tabActive` tells Today and Study to reload when shown again, a pushed chat hides the bar
  (`.tabCapsuleHidden()`: the system's through `.toolbar(.hidden, for: .tabBar)`), and the capsule's room is
  `tabRoom` (0 under the system bar: the chat's box is a `safeAreaBar`). Chat · Today ·
  Study · Health · Screen (#94, 2026-12-20): Today is Day | Week on its switch (`TodayHalf`; Day the digest, what
  waits, today's goals, habits, parcels; Week the week's goals by area and the month: Goals was a tab before), Health
  is Body | Food (`HealthHalf`), Screen its own tab (`ScreenTab`, still Usage | Rules: the report is the extension's
  own scroll view, so it can't sit in a list over the locks). The routines' notes are in Aide's sheet, Due today on Study. Settings is a page opened from the sidebar's gear. The chat itself looks like Muse's: replies in
  grey bubbles (`Theme.replyBubble`), yours in the accent, the time over a message after 30 min of quiet (`at`, from
  the history's `ts`), Copy, Share and 👍/👎 on a long press (a rating a badge on the bubble), + at the box's start and
  the microphone until there's something to send; the home chat's header is ☰ and … (a menu: Settings, About Aide; no ✎: side chats start in the sidebar).
  Type at Muse's sizes (2026-12-09): chat text and the message box 16 pt (`Theme.chatText`), page titles 22 pt bold
  (`TopBlock`, and the navigation bar's large title through `UINavigationBar.appearance()`), and the app never below
  iOS's default Text Size (`.dynamicTypeSize(.large...)`: the phone is on the smallest, which put the chat at 14 pt).
  Every tab has the chat's header (`PebbleHeader`, `.pebbleHeader { trailing }`): ☰, Aide's Pebble and name tag (a
  tap opens Aide's sheet), the tab's own button (Today's +, Study's Moodle), the page's 22 pt title under it.
- **Calendar, reminders, mail:** iCloud Calendar, Apple Reminders sync (every list, EventKit alarms), Gmail (read,
  send after Confirm), Secretary's reply drafts (#7), the events card as a week with proposed plans (#25).
- **Digests, objectives, routines:** the wake-up briefing, evening, weekly and monthly digests (the morning one is
  off); each specialist's objectives as plans that start by themselves; routines and watches (#13); weather (#51).
- **Health:** Apple Health uploads and the scores, a page per metric, weight, bedtime (#53), habits (limit habits,
  some counted from Health); Health is Body · Food, Screen a tab of its own.
- **Food:** meals from a photo, a description, a barcode or Recent; saved foods; targets and the day score.
- **Screen Time:** locks (strict ones don't end early in the app: the emergency pass is hidden on purpose, 2026-11-30, and
  where isn't written here; the user asks Claude), a lock in two parts, one per device, sharing name, hours and list
  with each its own strict and free time (2026-12-15, `split` in `locks.py`: Macro strict with 30 min on the Mac,
  plain on the iPhone), daily limits, the usage report (the Screen tab: Usage | Rules); the Mac holds the
  same locks and limits itself, apps and websites (#30). Nudges while still at a device (#84): firmer ones toward
  bedtime, and off the Work list during a study or `#focus` event; Pebble on the Mac, notifications on the phone.
  Not tried for real on the phone yet.
- **Study:** Moodle files, lecture notes from recordings, notebooks, lessons, quizzes and the Study page, practice and
  mock exams, spaced repetition (#63), Ask Professor about a passage or beside a PDF (#64, #65), the exam plan and study week (#68), focus sessions (#54), Esse3 (#74: sessions,
  bookings, transcript; sign-up as an errand, #75). Practice rounds offline (2026-12-02, `Support/OfflineRounds.swift`,
  `GET`/`POST /v1/quizzes/offline`): each course's rounds come down with their keys when the Study page loads; with
  Aide unreachable a round is taken, checked and scored on the device (or one already started goes on there), and
  sent when Aide answers again. Multiple choice only, so no model is needed. Recording on the phone isn't tried for real yet.
- **Errands:** Aide's Chrome on cappa for shops and bookings (#22), the live view, price watches and timed drops
  (#57), release trackers, the bot-check fixes (#76).
- **Getting around:** GTT trams (alerts, Live Activities, following the ride), leave-now for events, Maps, web search.
- **Money:** Apple Pay taps through a Shortcut, categories, budget, subscriptions, bank accounts (#31). **Off since
  2026-11-29** (the user doesn't use it): the code stays; `OFF_AGENTS` in `agents.py` takes Finance off the team (not
  in `/v1/agents`, never asked or routed to, no objectives), the bank reads stop, and the phone has no Money tab.
  Take it out of `OFF_AGENTS` and put the tab back to bring it back.
- **Voice:** voice chat and live calls on cappa's own voice (#34); the faster answers (#71) are live, not yet tried on
  a call.
- **On the phone:** push, Live Activities (trams, the next event, agents at work, locks, focus, bedtime), widgets,
  Control Center controls, App Intents and Shortcuts, the share extension (YouTube videos). The Watch app (#58,
  2026-12-22): on the user's Ultra 4 since 2026-12-26, Today loads; ticks, habits and Talk not yet tried.

Worth remembering:
- Family Controls works in development builds; TestFlight needs Apple's approval (a request form).
- The first install on a phone needs the App Group and the `.widgets` bundle ID on the team (automatic signing adds them).
- yt-dlp must be kept current (README, "YouTube videos").
- Debug launch arguments: `-previewMonth 2026-10`, `-previewRoute <aide:// link>`, `-shieldTest 2` (Mac), `-homeMenu YES` (the ☰ menu),
  `-previewMail YES` (an email waiting for Send, on the chat).
- The phone gets Release builds (`-configuration Release`, still development-signed, so push is unchanged): Debug's
  unoptimised Swift was part of "the app lags" (2026-12-14). The performance log (`Support/PerfLog.swift`, Settings →
  Performance, on by default only in Debug): a JSON line a second (frames, stutters, main-thread and process CPU,
  memory, the page, which views redrew: `let _ = PerfLog.body("Name")` at a body's top), each hang, each server call
  with its wait and the JSON's reading, launch marks (also signposts, `aide.perf`), MetricKit's reports beside it. The
  phone's: `xcrun devicectl device copy from --device <udid> --domain-type appDataContainer --domain-identifier
  com.filippocappa.aide --source Documents/perf --destination <dir>`; the Mac's in Application Support/Aide/perf.
  Profiles: `xcrun xctrace record --template 'Time Profiler' …` (the phone unlocked), `xctrace triage --style hangs`.
  Anything that moves by itself (a `TimelineView(.animation)`, a forever animation) costs a pass over the whole
  window's graph each frame: hold it still while `offscreen` (a hidden tab, the closed sidebar, the Mac behind another
  app) and, in a scroll view, while scrolled away (`.trackSeen($seen)`). On the phone Pebble (`LivePebble`) moves in
  a SwiftUI graph of its own (`OwnGraph`, so pass `tint:`, not `.foregroundStyle`) and ticks at 15 a second but for
  its quick moves (`PebbleSchedule`).
- Checking on the iPhone (Wi-Fi, paired): Xcode's device-interaction tools take only simulators, so build with
  `-configuration Release -destination 'generic/platform=iOS' -derivedDataPath build-device`, then `xcrun devicectl device install app`,
  `device process launch --terminate-existing … com.filippocappa.aide -- <launch args>` and `device capture screenshot`.
  Taps and typing, in any app (Muse too): `~/Developer/tools/phonedrive` (an XCUITest driver: `drive.sh <run> "open
  <bundle> || tapl <label> || tap 0.5 0.9 || type … || up || shot <name>"`, screenshots and element trees in `out/<run>/`).
  Nudges on the Mac (debug): `defaults write <bundle id> nudgeTest -string bedtime` (or `offtask`, with
  `nudgeTestApps` as the Work list; Notes by default), then `defaults delete` it and `nudgesShown`.

**Next** (GitHub issues):
0. Live with #84's nudges for a few evenings: on the phone (where none was ever set until 2026-12-30: nothing was picked
   under Share with Aide; bedtime now counts every use), check its notifications come while it's in use (and only
   then), and that Coach's evening digest mentions them kindly. Off task there needs the Work list's apps picked on it.
1. Record a real lecture with the app. Notebooks for the other courses.
2. A real small purchase by an errand with the user watching (none yet): Confirm, the proof, the purchases log.
   Esse3 sign-ups from the app have worked since the #76 fixes.

Later, for health: a bedtime nudge in the evening digest,
weekly health recap, the getting-sick hint (resting HR, HRV and wrist temperature off baseline together).
