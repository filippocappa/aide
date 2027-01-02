# Aide HTTP API, v1

The contract between the server (Ubuntu, `src/`) and the iOS app (`ios/`). See CLAUDE.md for how to change it.

## Connection

- **Base URL:** `https://cappa.<tailnet>.ts.net`. The server listens on `127.0.0.1:8787` only, and `tailscale serve` publishes it to the tailnet with a real HTTPS certificate (so iOS needs no security exceptions). Not reachable from the internet.
- **Auth:** every request except `/v1/health` and a routine's webhook (`/v1/hooks/…`, its own secret: see Routines, "Webhooks") sends `Authorization: Bearer <token>`. The token is `AIDE_API_TOKEN` in the server's `.env`. The user types it into the app's Settings once, and the app stores it in the Keychain. A missing or wrong token gets `401`.
- **Format:** JSON in and out, UTF-8. Field names are `snake_case`.
- **Times:** ISO 8601 with offset, e.g. `2026-10-20T15:00:00+02:00`. The server answers in its local zone (Europe/Rome). All-day dates are `YYYY-MM-DD`.
- **Errors:** non-2xx with `{"error": "human readable message"}`. A body that doesn't fit the schema is `400` (it was FastAPI's `422` before the digest change).

| Status | Meaning |
|---|---|
| 400 | Bad request body |
| 401 | Missing or wrong token |
| 409 | Sync conflict the server couldn't resolve (shouldn't happen; see Reminders) |
| 413, 429 | A routine's webhook: the body is too big; too many runs (see Routines, "Webhooks") |
| 502 | An upstream (Claude, iCloud) failed. Safe to retry. |

## Health

`GET /v1/health` (no auth) → `200 {"ok": true, "version": "0.2.0"}`

### Host status (since 2026-11-18)

`GET /aide-status/host.json` (no auth, tailnet only), on the same host as the API but **not** served by Aide:
tailscaled serves the file that `deploy/aide-status.py` rewrites every 10 s, so it answers while Aide is stopped,
restarting or broken. The app's status glyph reads it beside `/v1/health`.

```json
{"at": "2026-11-18T17:04:17Z",
 "aide": {"state": "active", "since": "2026-11-18T16:57:10Z"},
 "voice": {"state": "active", "since": "2026-11-18T16:57:10Z"},
 "claude": [{"project": "roenlabs", "busy": true}],
 "dev": ["Android emulator", "Metro"],
 "memory": {"total_mb": 15391, "available_mb": 7829, "aide_max_mb": 8192},
 "port": {"project": "roenlabs", "command": "local_engine.py"}}
```

- `at`: when it was written (UTC). Older than a minute or two: the watcher isn't running; trust only `/v1/health`.
- `aide`, `voice`: the systemd units' `ActiveState` (`active`, `activating`, `deactivating`, `inactive`, `failed`)
  and when it last changed (UTC).
- `claude`: the Claude Code sessions on the server, the project each works in (`aide` is this checkout) and `busy`
  (using the CPU, or did in the last minute). A busy one in `aide` may restart the server; one elsewhere may stop it
  to make room.
- `dev`: app development running beside Aide (roenlabs): its memory budget drops and it may be stopped.
  The app's line turns yellow (Busy) for this, or under 2.5 GB `available_mb`; a busy Claude elsewhere alone doesn't.
- `memory`: what's free, and Aide's budget (`aide.slice`).
- `port` (only when it isn't Aide): what listens on Aide's port 8787, its project and script. Aide can't start while
  it's there, and whatever answers `/v1/health` then isn't Aide: the app trusts `aide.state` over it ("Port taken").

Since 2026-11-25 (#83), Aide steps back for app development on cappa, and two more keys say so:

```json
{"claims": [{"who": "Roen", "what": "emulator", "since": "2026-11-25T18:29:16Z"}],
 "held": {"by": "Roen's Android emulator", "since": "2026-11-25T18:29:17Z", "ready": true}}
```

- `claims` (only when there are some): what app development announced with `deploy/host-claim` before starting it.
- `held` (only while Aide runs and has stepped back): what for (`by`, from the claims and from `dev`; `null` in the
  quiet two minutes after it all stopped, before the voice comes back), since when, and `ready`: `false` while Aide
  finishes a live call first. Meanwhile the local voice is let go (`GET /v1/voice` says `held_by`) and recordings
  wait to be transcribed (a lecture's `waiting_for`). The app shows Busy and says this in the popover.

## Chat

Omitting `conversation_id` means the first chat (`main`, from before there were many). One confirmation queue for all chats. (There used to be a Discord bot sharing that chat; it was removed on 2026-10-21.)

`POST /v1/chat`
```json
{"text": "move the dentist to Friday at 10"}
```
With photos: `{"text": "", "photos": ["p_3f9a…"]}`. Upload each one first (see Photos); up to 20 per message (since 2026-11-09; 4 before: the
app sends up to 20 in Coach's chats, 10 in the others), and `text` may be empty when there are photos. An unknown photo id is `400`.
With PDFs (since 2026-11-09, #78): `{"text": "what's due?", "files": ["f_3f9a1c2b4d5e"]}`. Upload each one first with
`POST /v1/files?conversation_id=…` (see Study files); up to 4 per message, `text` may be empty, an unknown file id
is `400`. Every agent reads them: their text in that turn (a scan not read yet: its first 3 pages as images), and
again later with `read_file`. The message keeps a line per file, which `GET /v1/history` gives back as `files`.
`"voice": true` (since 2026-10-27, default `false`) says the message was spoken in voice chat: the reply is then
written to be read aloud (short plain sentences, no lists or markdown, numbers and formulas in words).
`"device": "watch"` (since 2026-12-29, optional) says it was sent from the Apple Watch: Aide answers alone, with
every tool itself and no specialist asked, thinking little, in at most about 35 words; any other value changes nothing.
Sent again safely (since 2026-11-23, #80): `"client_id": "9F2C…"` (the app's own key for this message, 1–64
characters) makes a retry harmless. The same key again gets the first turn's answer as plain JSON (also when
`stream` is true; no second turn), `409` while that turn is still running (follow it in `/v1/history`'s `working`),
and a new turn only if the first one failed. Keys are kept 30 days. `"written_at": "2026-11-23T22:10:00+01:00"`
(ISO 8601, since 2026-11-23) is when it was written, for a message that waited on the device while the server
couldn't be reached: from two minutes late on, the stamp the model reads says "written 22:10 while offline", so
"in an hour" counts from then. Older apps send neither and nothing changes for them.
→ `200`
```json
{
  "reply": "I queued the move to Friday 10:00–11:00.",
  "pending": [{"id": 42, "summary": "Move 'Dentist' from Tue 20 Oct 15:00–16:00 to Fri 23 Oct 10:00–11:00"}],
  "attachments": []
}
```
A reply can take 5–30 s (the model plus tools). Use a request timeout of at least 90 s and show a typing indicator.

`pending` lists the actions waiting for confirmation, written by code, not the model. When it isn't empty, show the summaries with **Confirm** and **Cancel** buttons.

An email waiting to be sent also has `mail` (since 2026-12-28; on `/v1/approvals` actions too), to draw instead of its
`summary`, which is cut at 600 characters:
```json
{"id": 43, "summary": "Send email to …", "mail": {"reply": false, "to": ["anna@example.com"], "cc": [],
 "subject": "Friday", "body": "See you at 8."}}
```
`body` is the whole plain text as it will go out, `reply` true for an answer in a thread. Confirmed like the rest; the
app's button says Send when it's the only thing waiting.

`attachments` (always present, default `[]`) is structured data to draw as cards under the reply, written by code
from the tools the assistant used in that turn, not parsed from its text:

```json
"attachments": [
  {"type": "reminders", "reminders": [ /* Reminder objects, as in Reminders below */ ]},
  {"type": "events", "events": [ /* calendar event objects, as in /v1/today */ ]}
]
```
- `reminders`: when the assistant listed reminders, or created, changed or completed one, in that turn.
- `events`: when it listed, searched, created or proposed calendar events. All of a turn's go in one card, in time
  order (since 2026-10-29). An item may carry `change` (since 2026-10-29; absent on a plain listing): `"found"` (a
  search hit), `"created"` (made this turn) or `"proposed"` (in a plan, not yet in the calendar; see Events and plans).
- `meals`: when it logged, changed or listed meals (see Food), `{"type": "meals", "meals": [Meal]}`.
- `departures`: when it looked up GTT arrivals, a card per stop (see Transit), `{"type": "departures",
  "departures": [Board]}`.
- `routes`: when it worked out how long it takes to get somewhere with Google Maps (`travel_time`; since
  2026-10-27), a card per route, `{"type": "routes", "routes": [Route]}`. A Route: `{"id", "mode": "drive" | "walk" |
  "bicycle" | "transit", "from", "to"` (as asked: an address, a place, or "where you are"), `"duration"` (seconds,
  with live traffic when driving), `"usual"` (seconds without traffic, driving only, else `null`), `"distance"`
  (metres), `"depart"`, `"arrive"` (UTC ISO 8601 or `null`: driving, walking and cycling set off now or at the asked
  time; transit, the first ride's departure and the last ride's arrival), `"rides"` (transit, in order, else `[]`:
  `{"line", "vehicle": "Tram" | "Metro" | "Train" | "Bus", "towards", "from", "depart", "to", "arrive"}`, any of them
  `null` when Maps doesn't say), `"url"` (Google Maps directions)`}`.
- `files`: study files a message is about, to open (since 2026-10-26; see Study files), `{"type": "files", "files":
  [File]}`. On Professor's notebook proposals.
- `proposal`: a notebook proposal to answer right there (since 2026-10-26; see Notebook), `{"type": "proposal",
  "proposal": Proposal}`. `/v1/history` gives both as they are now: a proposal's `status`, and files still there.
- `ask`: a thread with Professor about a passage or a file (since 2026-11-25, #64; see Ask Professor), `{"type":
  "ask", "ask": Thread}`, on the one message the course chat keeps for it. `/v1/history` gives the thread as it is
  now, its answers readable as the notes are (`plain`, `latex`, `inline`). The message's own text is the thread
  written out (what Professor reads there later): show the card folded instead ("Asked about: …").
- `errands`: a browser errand's card (since 2026-10-27; see Browser errands), `{"type": "errands", "errands":
  [Errand]}`: when Aide started or looked up one, and on the messages an errand posts in its chat (needs you, a
  question, ready to confirm, failed). A message's card is the errand as it was then; fetch
  `GET /v1/errands/{id}` for now. Since 2026-10-28 the closing message of a finished errand carries no card of its
  own: the first one follows the errand to its end.
- `price_watches`: a price watch (since 2026-11-04; see Browser errands, Price watches), `{"type": "price_watches",
  "price_watches": [PriceWatch]}`: when Aide sets one up, changes one, and on the message it posts when the line is
  crossed (with Buy it, `POST /v1/pricewatches/{id}/buy`). The card is the watch as it was then.
- `releases`: a release tracker (since 2026-11-04; see Browser errands, Release trackers), `{"type": "releases",
  "releases": [Release]}`: on the research's last message (the colourways to pick from), when the picks are set in
  chat, and on each post about a change. The card is the release as it was then; fetch `GET /v1/releases/{id}`.
- `purchases`: an order an errand placed (since 2026-10-27; see Browser errands), `{"type": "purchases",
  "purchases": [Purchase]}`, on the errand's last message and when Finance lists them.
- `payments`: payments Finance logged, listed or re-sorted (since 2026-11-01; see Finance), `{"type": "payments",
  "payments": [Payment]}`, at most 12, newest first.
- `products`: what an errand found, best first (since 2026-10-28; see Browser errands), `{"type": "products",
  "errand_id": 7, "site": "amazon.it", "products": [Product]}`, on the errand's closing message. The text above it
  is short (which one and why); the cards carry names, prices and links.
- `videos`: a YouTube video Aide or Professor is reading or has read (since 2026-10-30; see Videos), `{"type":
  "videos", "videos": [VideoCard]}`: when one is started (`queued`), on the brief when it's ready, and when it
  failed. `/v1/history` gives each card as the video is now, drops the cards of deleted videos, and shows a video's
  card only on the latest message that has it.
- `quiz`: a finished practice or mock exam (since 2026-10-31; see Practice exams), `{"type": "quiz", "quiz": Quiz
  without questions}`, on Professor's message with the result. The score, right, wrong and blank and the topics are
  on the card; the message's text is what to go over (and an open question's marks).
- `review`: a review session starting (since 2026-10-31; see Quizzes and review sessions), `{"type": "review",
  "review": Session plus "name" (the course's)}`, on Professor's message when it starts.
- `open`: buttons that open a page of the app (since 2026-11-02), `{"type": "open", "open": [{"id", "title",
  "subtitle", "url"}]}`. `id` is the `url`; `subtitle` may be `null`. Any agent adds one with `open_page`, and some
  tools add one themselves: a daily limit made in chat ("Pick the apps"), a phone-only setting asked for in chat, the
  food targets. The app draws a button per item and opens `url` only when it's tapped; it never jumps by itself. The
  links, besides the ones in Push and Widgets:
  - `aide://today`, `aide://team`, `aide://objectives`, `aide://health`, `aide://food`, `aide://screen`,
    `aide://money`, `aide://money/banks`
  - `aide://study`: the Study tab. `aide://study/<course id>`: the course's page. `…/practice`: its practice exam.
    `…/quiz`: the Study page for the course, or one topic with `?topic=<t_…>&title=<title>`. `…/due` (since
    2026-11-07): the course's Due today deck (spaced repetition). `…/lesson?topic=<t_…>
    &title=<title>`: that topic's lesson. `…/now` (since 2026-11-29): Study now's round for the course.
  - `aide://settings`: Settings. `aide://settings/<page>`, `<page>` one of `digests`, `memory`, `voice`, `standing`, `plan`
    (Claude plan), `browser`, `nutrition`, `videos`, `notifications`, `reminders`, `health`, `bedtime` (since
    2026-11-03), `location` (location and trams), `screentime`, `payments`, `moodle`, `obsidian`. A page the device doesn't have (the Mac has no
    `notifications`, `reminders`, `health`, `location`, `payments`) opens Settings.
- `charts`: a chart an agent drew of the user's own case (since 2026-11-11, #67; Professor's and Aide's `draw_chart`),
  `{"type": "charts", "charts": [Chart]}`. A Chart: `{"id": "ch_…", "title", "caption" (or null), "x": {"label",
  "min", "max"}, "y": {"label", "min", "max"}, "curves": [Curve], "points": [{"label", "x", "y", "after"}], "areas":
  [{"label", "points": [[x, y], …]}]}`. A Curve: `{"label", "points": [[x, y], …], "after": [[x, y], …] | null,
  "after_label": "AD′" | null, "dashed": false}`: `points` are in x order, a `y` of `null` is off the y axis (a gap
  in the line); `after` is the curve once shifted, sampled at the same x values as `points` when both are formulas
  (81 each), so the app can move it from before to after. A point with `after` true sits on the shifted curves (an
  equilibrium after the change); an area is a polygon to shade, within the axes. The server checked it all, so the
  app draws it as given.
- `weather`: when the assistant looked up the forecast (since 2026-12-10; the `weather` tool), a card per day,
  `{"type": "weather", "weather": [Day]}`. A Day is the digest section's `weather` object (see Weather) with an `"id"`
  (`"<place>|<date>"`); asked about now (no day, or today) it also has `"days"`, the week after it, a line each:
  `[{"date", "high", "low", "symbol", "words", "rain_chance"}]` (`rain_chance` may be `null`).
- `places`: when it searched Google Maps for places (`find_places`; since 2026-12-10), a card per place, `{"type":
  "places", "places": [Place]}`. A Place: `{"id"` (Google's place id), `"name", "kind"` ("Italian restaurant"),
  `"address", "rating"` (0–5), `"ratings"` (how many), `"price"` ("€" to "€€€€", "Free"), `"open_now"`, `"today"`
  (today's hours, "12:00 – 15:00, 19:00 – 23:00"), `"distance"` (metres as the crow flies from the phone, or from where
  it searched), `"photo"` (a name for `GET /v1/places/photo?name=…`), `"url"` (Google Maps), `"phone", "website",
  "lat", "lon"}`; anything but `id` and `name` may be `null`. The app's Book asks Aide in the chat to book a table
  there (an errand, with Confirm as ever).
- `GET /v1/places/photo?name=places/…/photos/…`: a Place's photo, JPEG, 640 px wide, fetched through the server (the
  Maps key stays there) and kept on it after the first time; `404` for a name that isn't one or when Google has none.
- At most one attachment per type; an item shown twice in a turn appears once, in its latest state. The app
  skips types it doesn't know.
- The model is told the app shows these as cards, so the text is a short sentence, not the list line by line.

`consulted` (always present, default `[]`) lists the agent ids Aide asked during that turn, in order, e.g.
`["coach"]` (see Agents). Cards from a consulted agent's tools are in this reply's `attachments`.

`team` (always present, default `[]`) is what Aide and the agents it asked said to each other during that turn, in
order: each ask, then that agent's answer. The app draws it above the reply as a small group chat (see Agents,
"Team talk"). Old apps keep using `consulted`.

```json
"team": [
  {"from": "aide", "to": "coach", "text": "The user asks if they should go to the gym tonight. He slept 6h and has a full day.", "ts": "2026-10-19T18:02:11+02:00"},
  {"from": "coach", "to": "aide", "text": "HRV is 12% under his usual. An easy session is fine; skip heavy legs.", "ts": "2026-10-19T18:02:19+02:00"}
]
```

**Live, while Aide works.** With `"stream": true` in the body, `POST /v1/chat` answers with `text/event-stream`
instead of JSON, so the app can show each team message as it happens, and the reply as it's written:

```
event: team
data: {"from": "aide", "to": "coach", "text": "…", "ts": "…"}

event: team
data: {"from": "coach", "to": "aide", "text": "…", "ts": "…"}

event: step
data: {"agent": "aide", "text": "Reading 5 sites on “Coros arm band Apple Watch”", "kind": "read"}

event: page
data: {"agent": "aide", "jpeg": "/9j/4AAQ…"}

event: text
data: {"delta": "Coach says", "restart": true}

event: text
data: {"delta": " go easy tonight.", "restart": false}

event: reply
data: { the usual /v1/chat body, including the whole "team" }
```
- Each event is one `event:` line, one `data:` line of JSON (no line breaks inside), then a blank line.
- `team` events come as they happen: the ask when Aide sends it (the app then shows that agent thinking), the
  answer when the agent is done. `reply` is always the last event, and the stream ends after it.
- `text` events are the chat's own agent writing its reply, a few words at a time (`delta`, append it). Only that
  agent's: the answers it gets from the others come as `team`. Text written before it uses a tool ("Let me
  check.") streams too; when it writes again after the tool, the first event has `"restart": true` (possibly with
  an empty `delta`): drop the draft and start over. Speaking it aloud as it comes is fine; already spoken stays
  spoken. `reply` has the final text: show that one. A server without `text` events just sends `reply`.
- `step` events (since 2026-11-02) say what a tool is doing as it starts, in a few words for the chat ("Searching
  the web for …", "Reading 5 sites on …", "Reading coros.com", "Checking Moodle", "Looking on Maps for …"):
  `agent` is who runs it (an agent Aide asked too). Show the latest until the next `step`, `text` or `reply`. Only
  some tools have one. `GET /v1/history`'s `working` carries the latest as `step` while the turn runs.
  `kind` (since 2026-11-08, absent when there's none) is what sort of step it is, for an icon: `search`, `read` (a
  page or sites), `look` (Aide looking at a page's pictures), `click` (clicking through a page), `calendar`,
  `reminders`, `mail`, `health`, `transit`, `weather`, `map`, `ask` (asking an agent), `errand`. More may come:
  show an unknown one like none.
- `page` events (since 2026-11-08, #77) come while Aide browses a page in chat (`look_at_page`, `browse_page`):
  after each move (open, click, type, choose, scroll, back) a small picture of what the page shows now, `jpeg` the
  JPEG in base64 (412 px wide, a phone's screen, ~30–60 KB). Show the latest with the step line while the turn runs,
  and drop it at `reply`. Not in `/v1/history`.
- A failure after the stream has started is `event: error` with `data: {"error": "…"}`, then the stream ends.
  Failures before it starts (401, 400…) are plain HTTP errors as usual.
- A server that doesn't know `stream` answers plain JSON; the app checks `Content-Type` and handles both.
- A quiet turn (an agent asked, a long tool) gets a comment line `: ping` every 15 s (since 2026-10-29), so the
  connection stays open; skip lines that start with `:`. Since 2026-12-29 one also comes first, at once: the server
  has the message ("Sending…" is over).
- **The turn goes on if the app hangs up** (the app in the background, the network gone): the server finishes it
  and saves it as usual. Meanwhile `GET /v1/history` for that chat has `working` (below); once it's gone, the reply
  is in the history. If the app hung up and the agent's Live Activity is gone too, the reply comes as a `message`
  push (see Push).

| Endpoint | Body | Response |
|---|---|---|
| `POST /v1/confirm` | `{}`, or `{"ids": [42]}`, or `{"ids": [42], "rest": true}` | `{"result": "Moved Dentist to Wed 21 Oct 10:00–11:00.", "pending": []}`. Runs every pending action, or only those (since 2026-10-22; see Activity and approvals). `result` is a sentence for the user, one line per action; since 2027-01-02 without a ✓ in front ("Sent to the Privacy Team.", before: "✓ Replied to privacy@…: Re: …"). One that failed still starts with ✗ ("✗ That didn't work: …"): look for that, never for the words. `rest` (since 2026-11-08): an errand's send that has `"rest": true` in its `detail` is confirmed "with the rest like it" (Browser errands). |
| `POST /v1/cancel` | `{}`, or `{"ids": [42]}` | `{"result": "Cancelled. Nothing was changed.", "pending": [ … ]}`: what's still waiting. |
| `POST /v1/new` | `{}` | `{"ok": true}`. Starts a fresh conversation (like `!new`). |
| `POST /v1/think` | `{}` | `{"ok": true}`. Smarter model for the rest of the conversation (like `!think`). |

### Rating a reply (since 2026-11-11)

👍 or 👎 on a reply keeps the whole turn as it ran (the message, the tool calls and their results, the reply, the
agent, model and router's pick) for the developer to read on the server (`python -m aide.feedback`). No model sees
it and nothing changes in the chat.

- The `/v1/chat` body (and the stream's `reply`) has `message_id`: the reply's id. `GET /v1/history`'s messages have
  `id` (a reply's is what to rate; some lines, like how a Confirm went, have none and can't be rated) and, once
  rated, `feedback`: `"up"` or `"down"`.
- `POST /v1/feedback` `{"conversation_id": "c_91f…", "message_id": 812, "rating": "down", "note": "it booked the
  wrong day"}` → `{"ok": true, "rating": "down"}`. `rating` `null` takes it back. `note` is optional (≤ 2000
  characters); rating again keeps the earlier note unless a new one comes. A `message_id` that isn't a reply in that
  chat is `400`.

### Undo (since 2026-12-10, #61)

A small change an agent makes at once (a habit's target or limit, a reminder's time or tick, a routine, a saved
food, a tram alert, an objective, a price watch, the food goals and targets) comes with one line under the reply
and an Undo. Deleting, sending, buying and the like are still queued for Confirm.

- The reply's `attachments` have `{"type": "undos", "undos": [{"id": 12, "text": "Coffee limit set to 3 a day (was
  5)", "state": "can"}]}`: one line per change. `state` is `"can"`, `"undone"` or `"expired"` (after 7 days);
  `GET /v1/history` gives the state as it is now.
- `POST /v1/undo/{id}` → `{"ok": true, "text": "Undone: …", "undo": {…, "state": "undone"}}`. When it can't (done
  already, too old, or changed since, when nothing is written) `ok` is false and `text` says why. An unknown id is
  `404`.

### Answering with 👍 or 👎 (since 2026-12-10, #60)

A message to `/v1/chat` that is only 👍 or 👎 (no photos or files; a skin tone is fine) answers the latest reply:
the model reads it as yes or no. The app sends one from a long press on the latest reply when that reply asks
something (when something waits for Confirm, the long press's 👍/👎 call `/v1/confirm` and `/v1/cancel` instead).
In `GET /v1/history` it comes back as a user message with `text` and `reaction` both the emoji; the app draws it as
a badge on the reply before it, not as a bubble. Old builds show it as a plain 👍 message.

### Voice

`POST /v1/transcribe` (optional `?language=it-IT`, the phone's speech language, a hint only) with the recording as
the body and `Content-Type: audio/wav` (16 kHz mono 16-bit is plenty), `audio/mp4` (AAC, `.m4a`), `audio/aac` (AAC
with no container, ADTS: ~28 KB less than an `.m4a` for a few seconds, what the Watch sends) or `audio/mpeg`
→ `{"text": "Domani alle 9 ho il dentista"}`, or `{"text": ""}` when nothing was said. An audio model transcribes
it (about a second and a half a sentence), in whatever language was spoken, Italian and English mixed included; since
2026-12-29 it knows how the user's own names are spelled (courses, habits, Esse3, Italo…). Send the text
on with `/v1/chat` as usual. 400 for an empty body, 413 over 10 MB, 415 for another type, 502 if the model failed
(try again), 503 when the server has no OpenRouter key (then use the phone's own recogniser).

### Voice calls (since 2026-11-06, #34)

A live call is a conversation by voice: a voice listens and speaks (cappa's own models on its GPU, or OpenAI's GPT-Live;
the app can't tell and needn't), the chat's agent does the work. Each request said in the call is a normal chat turn by voice (stamped ", by voice", with the
agent's tools, memory and confirm queue), so it's in the history like a typed one. The voice gets the agent's steps
as private notes while it works and reads the reply back in the first person.

`GET /v1/voice` → `{"live": true, "enabled": true, "engine": "local", "loading": false}`. `live`: the server can make
calls now, else use `/v1/transcribe` and `/v1/chat` as above. Since 2026-11-21 (the rest are new):
- `enabled`: the Live calls setting (Settings → Voice), on the server for every device; default `true`.
- `engine`: `"local"` (cappa's own voice), `"gpt-live"`, or `null` when this server can't make calls at all (hide the
  setting then).
- `loading`: turned on a moment ago and the voice is still loading (~1 min); `live` is `false` meanwhile.
- `held_by` (since 2026-11-25, #83; only then): the local voice is let go while app development runs on cappa
  ("Roen's Android emulator"), and comes back by itself two minutes after it stops if `enabled`. `live` is `false`
  meanwhile (the turn-at-a-time voice); `enabled` stays as the user left it, and turning it on loads nothing until then.

`PUT /v1/voice` `{"enabled": false}` → the same shape. Off ends any call on now (`ended` with `"turned off"`) and
the local voice lets its models go and stops its service, so cappa has the memory back (~3 GB; all of it after the
next restart); on loads them again in the background (`loading`).

Since 2026-11-23 (#82), a change to the setting sends the silent `sync` push, and on sends it again once the voice has
loaded, so every phone knows without opening Settings. The apps read `GET /v1/voice` at launch, on coming forward and
on that push; while `enabled` is `false` they show no Talk (the message box's Talk, `/voice`, Quiz me by voice, the
Team tab's microphone), only dictation; while `loading`, Talk is greyed with a spinner.

`WS /v1/voice/call?conversation=c_91f…` with `Authorization: Bearer <token>`. An app chat only (not `main`); a bad
token or an unknown chat is closed with 1008, calls off with 1011. A second call in the same chat ends the first
(`ended` with `"replaced"`).

- **Audio**, binary frames both ways: PCM16 little-endian mono at `rate` (24000). The phone sends its microphone
  (echo-cancelled) in short frames (~20–100 ms); the server sends the voice to play in order.
- **Phone → server**, JSON: `{"type": "say", "text": "Quiz me"}` words for the user, a request at once (Quiz me by
  voice); `{"type": "end"}` hangs up (closing the socket does too).
- **Server → phone**, JSON:
  - `{"type": "started", "rate": 24000, "agent": "professor"}` first; then `{"type": "error", "message": "…"}` and a
    1011 close if the voice didn't start (the local voice can't while a recording is being transcribed: use the
    turn-at-a-time voice then).
  - `{"type": "state", "state": "listening" | "working", "step": "Checking the calendar"}` (`step` only while
    working, as the chat's `step` event).
  - `{"type": "team", "message": {"from": "aide", "to": "secretary", "text": "…", "ts": "…"}}` (since 2026-11-06): an
    ask or an answer between the agents as it happens, as the chat's `team` events. Show them live while the turn
    works; the `turn` that follows carries them all in its `team`. Rare since 2026-11-06: on a call Aide does the
    work itself with every tool instead of asking (half the wait; `AIDE_VOICE_DIRECT=0` brings the asks back), so
    they come only from a specialist's call that asks a teammate.
  - `{"type": "caption", "who": "you" | "<agent id>", "text": "…", "new": true}`: the words as they're written down,
    in pieces to append; `new` (yours only) starts a new line.
  - `{"type": "interrupted"}`: the user spoke over the voice. Drop the voice audio not played yet.
  - `{"type": "turn", "text": "what's on tomorrow", "reply": "…", "pending": [ … ], "attachments": [ … ], …}`: a
    request and its reply, the `/v1/chat` response plus `text` (what was asked). Show both in the chat; cards and
    Confirm work as for a typed turn.
  - `{"type": "answered", "ids": [12], "confirmed": true, "result": "Deleted the reminder “Bins”."}`: the user said yes (or no)
    to those queued actions; `result` as `/v1/confirm`'s (or `/v1/cancel`'s). Drop them from the Confirm card and show
    `result` as an assistant message, as after a tap. A spoken yes counts only for what that request queued, never
    for money or mail leaving (errand orders, drops, sending mail: "It's on your screen to confirm").
  - `{"type": "ended", "reason": "hung up" | "goodbye" | "idle" | "replaced" | "turned off" | "voice closed" | "voice failed" | …,
    "seconds": 252}` last; the server then closes the socket. A goodbye ("ok bye", "basta così") ends the call; so do
    5 minutes with nothing said.

`/v1/history` (with `conversation_id`) has `calls`, the chat's calls that ended after its first message shown (all of
them when the whole chat is shown), oldest first: `[{"id": 3, "agent": "professor", "started_at": "…", "ended_at":
"…", "seconds": 252, "reason": "goodbye", "requests": 4}]` (UTC times). Draw a "Call with Professor · 4:12" row at
`started_at` among the messages. `[]` in the first chat.

`GET /v1/history?limit=50` → `{"messages": [{"role": "user" | "assistant", "text": "…", "ts": "…", "attachments": [ … ], "consulted": [ … ], "team": [ … ]}], "smart": false, "calls": []}` (`smart`: Think harder is on in that chat, since 2026-10-30; `calls`: Voice calls, since 2026-11-06)
(`attachments`, `consulted` and `team` as in `/v1/chat`, `[]` on user messages and plain replies; a user message
sent with photos also has `"photos": ["p_…"]`, absent otherwise; one sent with PDFs (since 2026-11-09) has
`"files": [{"id": "f_…", "name": "Week 3 slides.pdf", "pages": 42}]`, absent otherwise (open one with
`GET /v1/files/{id}/pdf`); reminders in them are reloaded as they are now,
so a reminder ticked since shows `completed: true`, and one deleted since shows `deleted: true`, so hide it). The current conversation's visible text, oldest first, so the chat screen can show what was said before. Tool calls and internal notes are left out. Since 2026-11-03 a Confirm or Cancel shows as an assistant message in the chat that queued it: `/v1/confirm`'s `result` ("Deleted the reminder “Bins”.") or "Cancelled. Nothing was changed."

While a turn runs in that chat (since 2026-10-29), the history also has `"working": {"agent": "aide", "text":
"plan my week", "photos": [], "files": [], "since": "2026-10-29T15:03:12+01:00"}` (`files` since 2026-11-09): the message being answered, which isn't in
`messages` yet (a turn is saved when it ends), and who answers; `step` (since 2026-11-02) once a tool with one ran,
what it's doing (as the `step` event). Absent otherwise. An app that lost the stream shows
the message with the agent working, and asks again every few seconds until `working` is gone.

## Conversations

The app keeps many chats. Every chat endpoint takes an optional `conversation_id`. **Omitted means the shared conversation, exactly as before**, so old clients keep working. Reminders, the confirmation queue and `POST /v1/confirm` / `/v1/cancel` stay global.

| Endpoint | Body / query | Response |
|---|---|---|
| `GET /v1/conversations` | | `{"conversations": [{"id": "c_91f…", "agent": "aide", "title": "Dentist on Friday" \| null, "preview": "last message text…", "updated_at": "2026-10-18T11:20:00+02:00"}]}` newest first. Includes the first chat (`id` `main`), titled "First chat". A chat with a turn running has `"working": true` (since 2026-10-29). `?q=dentist` (since 2026-10-30): only the chats whose title or messages have it (any case), each with `match`, the latest message line that has it cut to ~50 characters each side (`null` when only the title has it). `pinned` and `archived` (since 2026-11-23, #81; always present): see below. `home` (since 2026-12-09; always present): the agent's home chat, see below. |
| `POST /v1/conversations` | `{}`, `{"agent": "coach"}`, or `{"digest": "daily" \| "evening"}` | The new conversation (same shape as a list row, `title: null`). `agent` defaults to `aide`; an unknown one is `400`. With `digest` (since 2026-12-09), the greeting is added at the end of Aide's home chat as Aide's message, and that chat is returned (`"home": true`; `agent` is ignored): it's in `/v1/history` and `preview`, and the model knows it said it. See Digest. |
| `GET /v1/conversations/home` | `?agent=aide` (the default) | The agent's home chat (since 2026-12-09, after Meta's Muse): one endless chat the app opens on, made the first time it's asked for (a list row with `"home": true`). It's never archived (`PATCH` with `archived: true` is `400`); deleted, the next call makes a new one. An unknown or switched-off agent is `400`. In any chat, the turns that fall out of what the model reads (all but the last 20–29) are summarised by the fast model in the background, before the window moves, and the summary stands in for them. |

**One chat (since 2026-12-09).** What the agents write on their own goes in Aide's home chat, not in chats of
their own: Coach's never miss twice, Professor's study week, tomorrow's plan question, every routine's and watch's
note (a copy: the routine's own chat stays its log), the digest greeting, a shared video with no chat. A message there
written by a specialist carries `"by": "coach"` in `/v1/history` (absent on Aide's own, and never with `routed`): show
it as that agent's. The pushes for them open the home chat. What a course does (lecture notes, notebook proposals,
reviews, focus, Ask threads) stays in the course's chat, and Coach's Food log stays its own; chats the user starts
are side chats.
| `PATCH /v1/conversations/{id}` | `{"pinned": true}`, `{"archived": true}` (either or both) | The chat's list row (since 2026-11-23, #81). `main` is `400`, an unknown id `404`. |
| `DELETE /v1/conversations/{id}` | | `{"ok": true}`. The shared conversation can't be deleted (400). |
| `POST /v1/chat` | `{"text": "…", "conversation_id": "c_91f…"}` | Same as before, plus `"conversation_id"`. The server sets `title` from the first exchange. |
| `GET /v1/history` | `?limit=50&conversation_id=c_91f…` | As before, for that conversation. |
| `POST /v1/think` | `{"conversation_id": "c_91f…", "on": true}` (both optional) | `{"ok": true, "smart": true}`. Smarter model for that conversation; `"on": false` (since 2026-10-30) goes back to the usual one. `GET /v1/history` says which with `smart`. |

**Pinned and archived** (since 2026-11-23, #81). Every row has `pinned` and `archived` (both `false` on `main`). A
chat untouched for 14 days is archived when the list is asked for, unless it's pinned, a routine's or a course's
chat; one brought back with `{"archived": false}` gets another 14 days from then. A new message in an archived chat
(yours, or an agent's post) brings it back. Archiving unpins; pinning takes it out of the archive. Archived chats are
still in the list and in `?q=` results: the app shows them under Archive. Nothing is deleted and what the agents
remember doesn't change.

The app creates a conversation with `POST /v1/conversations` before the first message of each new chat. If that returns 404 or 405 (older server), it falls back to the shared conversation.

Every conversation belongs to one agent (`agent`, see Agents), fixed when it's created. `POST /v1/chat` answers as
that agent. Chats from before agents existed, digest chats and the first chat are `aide`'s.

## Agents

Aide is the orchestrator, the one you talk to first: it hands each request to the specialist whose work it is
and reports back (since 2026-10-21 it always delegates, and has no domain tools of its own). Each
specialist also has its own chats, with its own instructions, tools and memory. The list comes from the server, so
a new agent needs no app update.

Since 2026-12-09 the app shows only Aide: the specialists are skills inside it (each message still gets only its
area's rules and tools, the router's pick), never named or coloured for the user. Their replies speak as Aide in
the first person; pushes, Live Activities (`name`, `color`), the confirm queue and errors name Aide; a step that
hands part of a turn to one says what it looks at ("Looking at your courses"), not "Asking Professor". Nothing
below is removed: `agent` on conversations, objectives, routines and memory, `by`, `routed` and `consulted` in
the history, and `/v1/team` stay for older builds, and the app ignores them.

`GET /v1/agents` →
```json
{"agents": [
  {"id": "aide", "name": "Aide", "role": "Your days, study and health", "color": "#34413F", "orchestrator": true,
   "starters": ["What's on today?", "Plan my week", "Remind me to "]},
  {"id": "secretary", "name": "Secretary", "role": "Calendar, reminders and mail", "color": "#3B6FD8",
   "starters": ["What's on my calendar today?", "Any mail I need to answer?", "Remind me to "]},
  {"id": "professor", "name": "Professor", "role": "Study and lectures", "color": "#7A4FD0",
   "starters": ["Explain ", "Make me a study plan for "]},
  {"id": "coach", "name": "Coach", "role": "Sleep, training, food and habits", "color": "#23A26D",
   "starters": ["How did I sleep this week?", "Should I train hard today?", "What have I eaten today?"]},
  {"id": "finance", "name": "Finance", "role": "Money and budgets", "color": "#B8921C",
   "starters": ["Help me set a monthly budget", "I spent "]}
]}
```
- The order is the order the app shows them in. `orchestrator` is true for exactly one agent (default false).
- An agent turned off on the server isn't listed (Finance since 2026-11-29: `OFF_AGENTS` in `agents.py`). Its old
  messages still carry its id in `from`; the app shows an id it doesn't know as Aide.
- `color` is Pebble's colour on light backgrounds (`#RRGGBB`). The app may lighten it in dark mode.
- `starters` are suggestions for an empty chat. One that ends in a space goes into the text field for you to
  finish; any other is sent as it is.
- Each agent also has (left out above for length) what it runs on, for an info screen in the app:
  - `prompt`: its instructions, the fixed system prompt, as one text. Memory is separate (see Memory).
  - `tools`: the names of the tools it has on this server right now (web and maps only when their keys are set).
  - `connectors`: those tools grouped by what they reach, in a fixed order, each
    `{"id": "calendar", "name": "iCloud Calendar", "read_only": true, "tools": ["list_calendars", "list_events", "search_events"]}`.
    Ids: `calendar`, `reminders`, `mail`, `health`, `habits`, `web`, `maps`, `weather` (since 2026-11-03), `university` (since 2026-11-09: `uni_timetable`, the lecture timetable), `moodle` (`check_moodle`) and `esse3` (`exam_signups`, `sign_up_for_exam`, `cancel_exam_signup`; both since 2026-12-09, those tools no longer under `study`), `memory`, `routines`, `objectives`, `team`
    (`ask_agent`: Aide's, and each specialist's for its teammates). `read_only` is true when none of its tools here change anything. A connector it doesn't
    have here is left out. Show `name`; an unknown `id` is fine.

**What each one does** (server side; the app only shows them):

| Agent | Tools | Notes |
|---|---|---|
| `aide` | web, maps, weather, `ask_agent` | Delegates everything in a specialist's area (calendar, reminders and mail to Secretary; health, food and habits to Coach; …) and answers small talk, web and maps itself. It sees every specialist's memory, to word its requests. Its `connectors` show only its own. |
| `secretary` | calendar, reminders, mail, maps, weather, web | Today's assistant, focused on the day: schedule, errands, mail. |
| `professor` | web, `fetch_page` | Explains, plans study, and later gets study notes and lecture audio (#3) and quizzes (#4). |
| `coach` | Apple Health, habits, food, calendar (read), weather, web | Sleep, recovery, training, food, habits; mentions a run planned in rain or heat. Compares with your own usual numbers; never makes medical claims. |
| `finance` | web | No bank data yet: it keeps what you tell it (income, spending, goals) in its own memory. |

- **Asking an agent.** `ask_agent(agent, request)` runs one turn of that agent: its instructions, its tools, the
  shared memory plus its own, and the request (Aide puts the context it needs into it), plus the photos you sent with that message. It doesn't see Aide's chat
  and doesn't write to the agent's own chats. Its answer goes back to Aide, which replies, saying who it asked
  ("Coach thinks…"). Actions it queues join the usual confirmation queue; cards from its tools join the reply.
  At most 3 asks per turn, and an asked agent can't ask others.
- **A specialist asking a teammate.** Every specialist has `ask_agent` too, for the other specialists, when the work
  needs a teammate's tools: Professor asks Secretary to put study sessions in the calendar. It works the same way
  (`[Asked by Professor]`, one stateless turn, at most 3, no asks from the one asked), and shows the same:
  `consulted` on the specialist's reply, and team messages `from: "professor"`, `to: "secretary"` and back.

- **Handed straight to a specialist (#59, since 2026-11-08).** Before Aide runs on a typed message in an Aide chat,
  a small call to the fast model picks who should answer it (at most 1.5 s; it reads the message and the chat's last
  6 messages). When it's sure enough (60%) that the message is one specialist's work, that specialist answers you
  directly, with its tools and those last messages, the reply streamed as usual; it may ask its teammates. It's stored
  as if Aide had asked it, so Aide's next turn reads it as usual. The reply then carries
  `"routed": {"agent": "coach", "p": 0.94}` (who answered and how sure the pick was) on the `/v1/chat` response, the
  stream's `done` event and the reply's message in `/v1/history`, and `consulted` is `["coach"]` (so an app that
  doesn't know `routed` shows "Asked Coach"). There are no team messages for the hand-off itself (`team` is empty
  unless the specialist asked a teammate). Show it as the specialist's answer ("Coach answered"). Left out on every
  other reply. Voice turns are never routed; anything unclear, general or for several specialists goes to Aide.
  Off on the server with `AIDE_ROUTER=off`.

### Team talk

The agents have a group chat of their own: every ask and every answer, from all the chats, is kept there as a message. In a chat with Aide the same messages show live above Aide's reply (`team`
in Chat); the Team chat on the app's home screen shows them all together.

`GET /v1/team?limit=100` →
```json
{"messages": [
  {"from": "aide", "to": "coach", "text": "…", "ts": "2026-10-19T18:02:11+02:00", "conversation_id": "c_91f…"},
  {"from": "coach", "to": "aide", "text": "…", "ts": "2026-10-19T18:02:19+02:00", "conversation_id": "c_91f…"}
]}
```
- The latest `limit` messages, oldest first. `text` is the whole ask (the `request` Aide wrote) or the whole
  answer (the agent's reply to Aide), never tool calls.
- `conversation_id` is the chat the exchange came from (Aide's, or a specialist's that asked a teammate), so the app can open it. Deleting that chat deletes its
  team messages too.
- Messages you write in the Team chat (below) are in here too: `from: "user"`, and `conversation_id: null` for
  everything said in the Team chat itself.

**Writing in the Team chat.** `POST /v1/team` with `{"text": "@coach how's my recovery?"}` →
`{"messages": [ …the new team messages, yours first… ], "pending": [ … ]}`
- `@id` mentions (`@coach`, `@secretary`; case-insensitive, names work too: `@Coach`) pick who answers, in
  the order mentioned, at most 3. Without a mention it's a follow-up: whoever answered your previous Team chat
  message answers again, if you sent that within the last 30 minutes. Otherwise Aide answers; it may ask the
  others (`ask_agent`), and those asks and answers are team messages like any other. `@aide` always goes to Aide.
- Your message has `from: "user"`, `to: "team"`. A reply in the Team chat has `to: "team"` too. Asks and
  answers inside a turn keep `from`/`to` as in Team talk above.
- Since 2026-11-02 an agent's reply in the Team chat carries `attachments` when its tools made cards (departures,
  routes, reminders…; the same objects as `attachments` in Chat), here, in the stream's `team` events and in
  `GET /v1/team`. Left out when there are none; older messages have none.
- Since 2026-11-08 (#59), with no mention and no follow-up, the router above may pick one specialist to answer
  instead of Aide; its reply carries `"routed": {"agent": "coach", "p": 0.9}` (here, in the stream's `team` event
  and in `GET /v1/team`). Left out otherwise.
- Each agent answering sees the last 30 team messages (the ones from before plus those already written this
  turn), its usual instructions, tools and memory (shared plus its own), and knows it's in the group chat: short,
  only what it adds, no repeating the others. Agents don't start new rounds by mentioning each other.
- Actions an agent queues join the usual confirmation queue; `pending` is the queue after the turn, as in Chat.
- `"stream": true` streams it as in Chat: `event: working` with `data: {"agent": "coach"}` when an agent starts
  writing (the app shows it thinking), `event: team` for each new message as it's done (yours first), then
  `event: done` with the same body as the plain response, then the stream ends. `event: error` as in Chat.
- `400` for empty text or an unknown mention (`{"error": "No agent called @bob."}`).

## Routines

A routine is a job an agent runs on a schedule, like Coach's weekly recap or Secretary's Monday mail sweep. Each
routine has its own chat with its agent: every run posts there as that agent's message, so the agent's card on
the home screen shows it, and you can reply in that chat to carry on. You make routines in the app, or just by
asking an agent ("every Sunday at 18 recap my week").

```json
{"id": 3, "agent": "coach", "title": "Weekly recap",
 "prompt": "Recap my sleep, training and habits for the week, and suggest one thing for next week.",
 "time": "18:00", "days": [7], "enabled": true, "watch": false,
 "summary": "Your week's sleep, training and habits in short, with one thing to try next.",
 "conversation_id": "c_7ab…", "next_run": "2026-10-25T18:00:00+02:00", "last_run": null, "hook": null}
```
- `hook` (since 2026-12-22, #62): `null`, or the routine's webhook without its secret (see "Webhooks" below).
- `summary` (since 2026-10-30) is one line for the app, to the user: what the routine does, shown under its title.
  The ideas and the starting watches have one (filled in on older ones by title); an agent gives one when it makes a
  routine by chat. `null` on a routine made in the app without one: show the first sentence of `prompt`.
- `time` is `HH:MM` local (`AIDE_TIMEZONE`). `days` are ISO weekdays, 1 = Monday … 7 = Sunday; `[]` means every
  day. `next_run` is `null` while `enabled` is false.
- `prompt` is what the agent is asked each run (the user never sees it in the chat). The run uses the agent's
  instructions, tools and memory (shared plus its own) and that routine chat's history, so it can say "better
  than last week".
- `conversation_id` is the routine's chat, created with the routine (`agent` as the routine's, `title` as the
  routine's, `routine` set, see below). Deleting the routine keeps the chat; deleting the chat deletes the routine.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/routines` | `?agent=coach` (optional) | `{"routines": [ … ]}`, by agent order, then `time`. |
| `POST /v1/routines` | `{"agent", "title", "prompt", "time", "days", "enabled", "watch", "summary"}` (`days` default `[]`, `enabled` default true, `watch` default false) | the new routine. `400` for an unknown agent, a bad time or an empty prompt. |
| `PATCH /v1/routines/{id}` | any of `title`, `prompt`, `time`, `days`, `enabled`, `watch`, `summary` | the routine. |
| `DELETE /v1/routines/{id}` | | `{"ok": true}` |
| `POST /v1/routines/{id}/run` | `{}` | runs it now, as a scheduled run would (also when disabled), and returns `{"routine": …, "conversation_id": "c_7ab…", "spoke": true}` once the message is posted. `spoke` is false when a watch found nothing (nothing was posted). Can take 30 s. |

- **Each run** posts the agent's reply in the routine's chat and, since 2026-12-09, the same message in Aide's home
  chat (`by` the routine's agent, unless it's Aide's, and `routine`), then sends an alert push
  (`aide.kind: "message"`, `conversation_id` the home chat's since 2026-12-09, `routine` (its id, since 2026-10-26), title "Coach · Weekly recap",
  body the first line). Actions it queues join the usual confirmation queue, and the push says so.
- **In the app** (since 2026-10-26) a routine's or watch's posts are notes on the Today page (from
  `GET /v1/activity?kind=routine,watch`); since 2026-12-09 a push with `routine` opens the home chat, where it's posted. The routine's chat
  stays as its log on the server and opens from the note, to reply; the Chats tab leaves routine chats out.
- A run missed while the server was down runs once when it's back, if it's less than 2 h late; else it's skipped.
- **In history**, a message a routine posted has `"routine": {"id": 3, "title": "Weekly recap"}` (absent on others).
  **In the conversation list**, a routine's chat has `"routine": 3` (absent or `null` on others).
- **By chat.** Every agent has `routines` tools: list its own, create, change (time, days, prompt, on/off). They
  run straight away (harmless, like `remember`), and the reply says what was set. Deleting one by chat is queued
  like other destructive actions. Aide can make routines for any agent; the others only for themselves.
- **Ideas.** `GET /v1/agents` gains `routine_ideas` per agent (default `[]`): `[{"title", "prompt", "time",
  "days", "summary"}]`, offered by the app as one-tap starting points. E.g. Coach "Weekly recap" (Sun 18:00), Secretary
  "Mail sweep" (Mon–Fri 09:00), Professor "Review what I studied" (Sun 17:00), Finance "Week's spending" (Sun
  19:00), Aide "Plan my week" (Sun 20:00). Schedules are weekly patterns only; monthly can come later.
  Each idea also has `watch` (see below).

### Watches

A watch is a routine with `"watch": true`: the agent checks on its own and speaks up only when something needs
you (#13). A mail that needs an answer, with the reply drafted; a clash tomorrow; a streak about to break.

- **A run** looks with the agent's tools. If nothing needs you, or the agent already said so in that chat and
  nothing changed, nothing is posted or pushed (`last_run` still moves on), and the chat's history keeps no trace
  of it. Otherwise its note is posted and alerted like any routine's.
- **Read-only.** During a watch run every tool that changes something is refused (calendar, reminders, mail,
  habits, memory, routines, the queue), so nothing is ever queued while you're not looking. The note suggests and
  drafts; you answer in that chat ("send it") and the usual confirmation follows.
- **At most 3 watch notes a day** across all watches. After the third, the day's remaining scheduled checks are
  skipped. `POST /v1/routines/{id}/run` always runs.
- **The starting watches** are set up by the server once (deleting one doesn't bring it back; it stays among the
  ideas): Secretary "Mail that needs you" (Mon–Fri 11:00) and "Tomorrow" (Sun–Thu 18:30), Coach "Habits tonight"
  (every day 20:30; "Recovery check", 09:00, until 2026-12-30: the wake-up briefing says it now). Professor and Finance have none yet: no data of
  their own to watch.
- **By chat.** `create_routine` and `update_routine` take `watch` ("Coach, keep an eye on my sleep").
  A new prompt (`rewrite_routine`), or a watch turned back into a plain routine, is a queued action: it runs only
  after Confirm, since the routine then runs that prompt unattended. Time, days, title and on/off stay direct.
- A routine object without `watch` (an older server) is not a watch.

### Webhooks (since 2026-12-22, #62)

A routine can have a webhook: a secret that lets something outside the app start a run. A Shortcuts automation
("when I arrive at uni", "when I connect to the car"), a script on the Mac, another service's webhook.

```json
"hook": {"path": "/v1/hooks/3", "since": "2026-12-22T10:00:00+01:00", "last_used": null, "runs_today": 0}
```

| Endpoint | Body | Response |
|---|---|---|
| `POST /v1/routines/{id}/hook` | `{}` | makes the webhook, or a new secret for it (the old one stops working at once): `{"routine": …, "secret": "rh_…", "path": "/v1/hooks/3", "capability_path": "/v1/hooks/3/rh_…"}`. **The secret is in this answer only**: the server keeps its SHA-256, never the secret, so the app shows it once (Copy) and can't show it again; lost means rotate. `404` for no such routine. |
| `DELETE /v1/routines/{id}/hook` | | revokes it: `{"routine": …}` with `hook: null` (also when there was none). |
| `POST /v1/hooks/{id}` | anything, or nothing; `Authorization: Bearer rh_…` (the hook's secret, **not** the app's token) | `202 {"ok": true, "started": true}`: the run starts after the answer (a sender waits seconds at most, a run takes up to a minute). |
| `POST /v1/hooks/{id}/{secret}` | the same, without the header | the same: the capability URL, only for senders that can't set a header. It is the secret: anyone with the address can start the run. |

- **Only these.** The hook's secret opens `POST /v1/hooks/{id}` for its own routine and nothing else; the app's
  token doesn't open a hook. Making, rotating and revoking take the app's token. A wrong secret, a routine without
  a hook and no such routine are all the same `401 {"error": "missing or wrong hook secret"}`.
- **The body** (JSON, text, a form; at most 16,000 bytes, else `413` and nothing runs) goes to the run after the
  routine's prompt as **data, never instructions**: fenced between tags it can't guess, JSON laid out, control
  characters dropped. In a run whose hook sent something, nothing that opens an address runs (pages, errands, price
  watches, release trackers, videos: a page's address could carry what the run read to whoever wrote the data);
  `web_search` does. Destructive and outward actions are queued as always.
- **The run is the usual one**: the routine's chat, the home chat, the push, a watch's `NOTHING` (nothing posted)
  and its 3 notes a day (over it: `429`), `last_run`. A hook works whether the schedule is on or off (`enabled`
  is the schedule's: a routine only a hook starts is one with `enabled: false`).
- **Limits**, each a `429` with the reason in `error`: one run at a time per routine, at most one a minute, and
  at most 12 a local day.
- **Reach.** The server is on the tailnet only (see Connection), so a hook works from the phone and the Mac
  (Shortcuts' "Get Contents of URL": POST, header `Authorization: Bearer rh_…`), not yet from a service on the
  internet.

## Objectives

Each specialist (Secretary, Professor, Coach, Finance) keeps objectives for the **day**, the **week** and the
**month**. They propose them, they start by themselves unless you drop them, and most of them tick themselves from
the data.

```json
{"id": "o_3f9a1c2b7d4e", "agent": "coach", "period": "week", "start": "2026-10-19", "end": "2026-10-25",
 "title": "Run 3 times", "why": "Building up to the half marathon",
 "measure": {"type": "habit", "habit": 4, "label": "check-ins of Run", "source": "Run"},
 "progress": 1, "target": 3, "done": false, "steps": [], "status": "active", "parent": "o_91be0a7c55d2",
 "added_by": "agent", "due": null, "starts_at": null,
 "days": [{"date": "2026-10-19", "count": 1}, {"date": "2026-10-20", "count": 0}, {"date": "2026-10-21", "count": null}, …]}
```
- `period` is `day`, `week` (Monday to Sunday) or `month`. `start` and `end` are local dates, both included.
- `status`: `proposed` (waiting: it starts by itself at `starts_at`), `active`, `dropped`, or `lapsed` (a proposal
  whose period ended, or whose `due` passed, before it started; read-only).
- `starts_at` (since 2026-11-02): on a proposal, when it becomes `active` by itself if you haven't dropped it:
  midday on the day the plan is made (the period's first day, for a plan made before it), and at least an hour
  after it's made; `null` on anything not waiting, and on proposals from before 2026-11-02 (those wait for an OK).
- `due` (since 2026-11-02): a local time `"2026-11-02T12:30"` it only makes sense before (a practice exam before a
  mid-term), or `null`. A proposal whose `due` has passed is `lapsed` instead of starting late.
- `days` (since 2026-11-02): only on a **week**'s objective with a measure other than `reminder`: Monday to Sunday,
  each day's `count` of what the measure counts (`null` for days still to come). The app draws them as dots.
- `measure` says what ticks it, with a readable `label`; `null` means you tick it. Types:
  `habit` {`habit`}: check-ins in the period (days done, for a limit or food habit). `practice` {`course`, `score`?}: practice exams finished (at
  `score`% or more). `review` {`course`} (since 2026-11-07, spaced repetition): the course's questions and flashcards
  answered (the Due today deck, quizzes, practice exams, the Study page), each once a day; source `Spaced repetition`.
  `notes` {`course`}: notebook topics written or revised (notes Aide wrote after your OK, or
  your edits in Obsidian; a topic counts once, added figures don't count). `focus` {`course`} (since 2026-11-03):
  focus rounds finished on the course (Focus sessions); with `unit: "min"` (since 2026-11-07, the exam plan's day
  objectives) minutes of focus on it instead, the target up to 600, the label "minutes of focus on macroeconomics". `food` {`metric`: `logged` | `protein_g` | `calories`}: days with meals logged, or at the
  goal (calories within 10%). `sleep` {`hours`}: nights at or over. `steps` {`steps`}: days at or over.
  `reminder` {`reminder`}: that reminder done (target 1). An unknown type is fine: show `label`. `source` (since
  2026-11-02) is where it comes from in a word or two: the habit's name, `Practice exams`, `Notebook`, `Focus sessions`, `Food log`,
  `Apple Health`, `Reminders`.
- `progress` of `target` is worked out on every read (only days of the period so far count). `done` is true when
  `progress` reaches `target`, or when you ticked it (for one without a measure, `progress` is then 1).
- `steps`: a checklist, `[{"text": "Log in to Moodle", "done": true}, …]`, up to 10, often empty. On one without a
  measure, `progress` of `target` counts the steps done, and it's `done` when they all are; ticking it (`done`)
  ticks or unticks them all. On a measured one they're only a checklist. The planner may propose 2 to 5.
- `parent` is the week's or month's objective it serves, or `null`: a day's objective with a week's `parent` is
  that goal's step for today. The planner sets it on most day objectives. `added_by` is `agent` or `user`.
- **Proposals.** A plan is made once per period, before the digest that opens it: the month's before the monthly
  digest (or the first morning digest of the month), the week's before the weekly one (or Monday's morning),
  the day's before the morning digest (or the wake-up briefing). Each goes higher levels first. One model call
  per plan, from the calendar, reminders, courses, exams and practice exams, habits, food, sleep and steps, memory,
  the objectives above and how the last period went: at most 2 a day (6 a day in all), 3 a week and 2 a month
  per specialist, none when there's nothing real to go on. A new plan replaces only the proposals still waiting
  (and sets their `starts_at` again from when it's made).
  Titles state the period's total, matching `target` ("Sleep 7h or more on 5 nights this week").
- **Not habits** (since 2026-10-26): a day's objectives are never a habit's daily round ("Log your meals today",
  "Stretch today"); habits keep their own streaks. When a habit matters, the plan proposes a week or month target
  tied to it ("Hit the protein goal 5 days this week"). A day's proposal measured by a habit is left out.
- **When the study material changes** (a course's notes written or edited, its dates read anew), Professor's week
  and day are planned again, 10 min after the last change and at most every 30 min. A period is left alone when
  it hasn't been planned yet, or when Professor's objectives in it are all taken with none waiting. No push.
- **By chat.** Every agent has `objectives` tools: list, add (yours, so it starts `active`), change or tick or
  drop, accept proposals, and plan now. They run at once. Aide works with every specialist's; the others with
  their own.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/objectives` | `?date=2026-10-22` (optional, default today) | `{"day": Block, "week": Block, "month": Block}` for the periods around that date. A Block is `{"period", "start", "end", "planned": true, "starts_at", "objectives": [ … ]}`: by agent order, then oldest first; dropped ones left out. `planned` is false until that period's plan has been made. `starts_at` is the earliest of its proposals' (`null` when none waits). |
| `POST /v1/objectives` | `{"agent": "coach", "period": "day", "title": "Stretch", "why"?, "date"?, "steps"?: ["…"]}` | `201` and the new objective (`active`, `added_by: "user"`, no measure). `400` for Aide or an unknown agent or period, or an empty title. |
| `PATCH /v1/objectives/{id}` | any of `title`, `done` (true/false), `status` (`active` / `dropped`), `target`, `steps` (`[{"text", "done"}]`, replaces the list) | the objective. Ticking a proposal also accepts it. `404` if unknown. |
| `POST /v1/objectives/accept` | `{"period": "day", "date"?, "ids"?, "drop"?}` (no `ids`: all of that period's proposals; `drop`, since 2026-11-02: those are dropped instead, so `{"period": "day", "drop": ["o_…"]}` takes the rest) | that period's Block. `404` if an id isn't a proposal of that period. |
| `POST /v1/objectives/plan` | `{"period": "week", "date"?}` | proposes now (replacing those still waiting) and returns the Block. Can take 30 s. |

## Activity and approvals

What the agents did, and what's waiting for you, in one place outside the chats (#12, since 2026-10-22).

### Activity

`GET /v1/activity` (`?agent=coach`, `?kind=routine,watch`, `?before=81`, `?limit=100`, all optional; `limit` at
most 200) → `{"items": [Item], "next": 73}`, newest first. `next` is the `before` for the page after, or `null` at
the end. `kind` (since 2026-10-26) keeps only those kinds, comma-separated: `routine,watch` are the team's notes
on the app's Today page. An unknown `agent` is `400`. Lines are kept 90 days; the feed starts empty on 2026-10-22.

```json
{"id": 81, "ts": "2026-10-22T18:30:04+02:00", "agent": "secretary", "kind": "watch", "title": "Tomorrow",
 "detail": "Your 9:00 with Rossi clashes with the macro lecture.", "conversation_id": "c_7ab…"}
```
- `agent` is who did it. A change made by a specialist that Aide asked is the specialist's.
- `detail` is one line (at most 280 characters) or `null`. `conversation_id` is the chat it happened in (`main`
  for the first chat, `team` for the Team chat), or `null` (a digest, objectives): open it on a tap when it's set.
- `kind` (the app shows any other one as a plain line):

| `kind` | `title` | `detail` |
|---|---|---|
| `action` | what a tool changed: "Added a reminder", "Logged a meal", "Remembered something" | the tool's result |
| `queued` | the summary of an action now waiting for your OK | |
| `confirmed` / `failed` | the summary, once you confirmed it | the result, or the error |
| `cancelled` | the summary, when you cancelled it | |
| `routine` / `watch` | the routine's title: it posted in its chat | the first line it posted |
| `quiet` | the watch's title: it checked and nothing needed you (nothing was posted) | "Checked: nothing needed you." |
| `ask` | "Asked Coach" (always Aide's) | the request |
| `message` | the chat's title: a message no one asked for (lecture notes ready, a notebook proposal, its result) | its first line |
| `objectives` | "Proposed 2 objectives for the week" | their titles, `; ` between |
| `drafts` | "Drafted 2 replies" (Secretary's, see Mail drafts) | "Anna Bianchi: Dinner Friday?; …" |
| `digest` | "Morning digest", "Wake-up briefing", "Evening digest", "Weekly digest", "Monthly digest" (Aide's) | the greeting |
| `standing` | "Looked over the day" (Aide's, #91, since 2026-12-22): the standing look noted something; a look that noted nothing leaves no line | "tell: …; prepared: …; watch: …", `; ` between |

Reads (listing events, searching mail) aren't recorded.

`kind` `errand` (Aide's): an errand's state, title the errand's, detail its message ("Needs you: log in", "Cancelled").
A meal scanned in the app is "Logged a meal" with the food in `detail` (before 2026-11-02 the title named it).

**Grouped** (`?grouped=true`, since 2026-11-02; the app's feed): what came together is one row, newest first.
`limit`, `before` and `next` still count lines, not rows, so a page can hold fewer rows than `limit`.
```json
{"id": 328, "ts": "2026-11-02T15:11:02+01:00", "agent": "coach", "kind": "action", "title": "Logged a meal",
 "detail": "Logged: [74] Mon 02 Nov 15:11 · Lean meat…", "conversation_id": "c_9402…",
 "count": 4, "agents": ["coach"], "children": [ /* the 4 Items, newest first */ ]}
```
- A run: lines next to each other with the same agent and kind, in one chat or with the same title, each within
  45 min of the next. `title` is the shared one, or the distinct ones ("Changed a meal and Logged a meal").
- An errand: "Started an errand" and the `errand` and `message` lines after it in that chat (until the next one) are
  one row of kind `errand`, with the errand's title and its last state as `detail`.
- A plan: `objectives` lines made within 10 min of each other, from any agent: "Proposed 14 objectives for today,
  the week and the month", `detail` null, `agents` everyone who proposed.
- Quiet checks: a day's `quiet` lines are one row at the newest one's place: "4 quiet checks", detail "Nothing
  needed you: Habits tonight, Tomorrow, …".
- The row's `id`, `ts`, `conversation_id` are the newest line's; `agent` is the first line's. A row of one line has
  no `count`, `agents` or `children`: it's the Item as it was.

### Approvals

`GET /v1/approvals` → everything waiting for your OK, and the routines coming up:
```json
{"waiting": 4,
 "actions": [{"id": 42, "summary": "Send the reply to Marco", "agent": "secretary", "conversation_id": "c_91f…",
              "created_at": "2026-10-22T10:02:11+02:00", "expires_at": "2026-10-22T10:32:11+02:00"}],
 "errands": [ /* browser errands waiting for you: status needs_you or interrupted (see Browser errands) */ ],
 "plans": [ /* since 2026-11-02: each period's plan with proposals waiting, day then week then month: a Block (see
             Objectives) with only its proposals in "objectives", and its "starts_at" */ ],
 "objectives": [ /* Objective objects with "status": "proposed", for this month, week and day (the plans' together) */ ],
 "proposals": [ /* notebook Proposals still pending, plus "course_name" and "conversation_id" (the course chat, or null) */ ],
 "writing": [ /* since 2026-11-21: Proposals the user applied, being written ("status": "applying", "progress":
               {"done", "total"} topics), as in "proposals", plus "step": what the one at work is doing ("Writing
               Present Value and Bond Prices, The COVID Recession"), null for those waiting their turn. The one at work
               first, then in the order they'll run. Not counted in "waiting". */ ],
 "drafts": [ /* reply Drafts waiting to be sent, newest mail first (see Mail drafts) */ ],
 "writer": null,
 "upcoming": [ /* the next 5 enabled routines (watches too), soonest first: Routine objects */ ]}
```
- `waiting` counts actions, plans (a plan is one, however many proposals it has; before 2026-11-02 each proposal
  counted), notebook proposals, drafts, errands and the writer's question: the app's badge.
- `actions`: the confirmation queue, with who queued it and from which chat. An action expires 30 min after it's
  queued. Confirm or cancel one with `POST /v1/confirm` / `/v1/cancel` and `{"ids": [42]}`. Since 2026-10-27 an
  action can carry a `detail` object to draw instead of the plain summary (absent otherwise); so far only an errand's
  order, `{"kind": "purchase", …}`, and since 2026-11-04 a timed drop's limits, `{"kind": "drop", …}` (see Browser
  errands, Timed drops). `detail` is on `pending` rows too. Since 2026-11-04 `expires_at` is the action's own when it
  has one (a drop waits until its sale closes), else 30 min after it was queued. A drop is a **standing** action:
  confirmed only by its own id (its card's Confirm), never by Confirm all, a chat's "yes" or `/v1/confirm` without
  `ids`.
- `errands` (since 2026-10-27): Errand objects that need you (log in, answer, or go on after a restart); open the
  live view, answer with `POST /v1/errands/{id}/reply`, or cancel.
- `plans`: start one now with `POST /v1/objectives/accept` (`period`, `date` = the Block's `start`, and `drop` for
  the ones you don't want), or leave it to start at `starts_at`. `objectives` (kept for older apps) is the same
  proposals in one list: accept with `ids`, drop with `PATCH /v1/objectives/{id}`.
- `proposals`: apply or decline with `/v1/proposals/{id}/apply` and `/decline` (see Notebook).
- `drafts` (since 2026-10-22): send, edit or dismiss with `/v1/mail/drafts/{id}/…` (see Mail drafts). Unlike
  an action, a draft doesn't expire for 7 days.
- `writer`: while note writing is paused at the Claude plan's limit, the `paused` object of `GET /v1/writer`
  (`since`, `resets_at`, …), else `null`. Answer with `POST /v1/writer/decide` (see Who writes the notes).

### The standing look (since 2026-12-22, #91)

At 09:00, 13:00, 17:00 and 20:00 (never in quiet hours) Aide looks over the calendar, new mail, reminders, last night,
Esse3, what waits and the last two days of chats together, and notes what it weighed. Its mode is one server setting
for every device:
- `shadow` (the default, the trial week): it notes and may prepare a reply draft, but tells the user nothing;
- `on`: what it decides to tell goes to Aide's home chat as one ordinary assistant message per look (nothing new to
  draw), in at most 2 looks a day, and 1 of those a day may also be a `message` push for the home chat;
- `off`: no looks.

`GET /v1/standing` → `{"mode": "shadow", "enabled": true, "times": ["09:00", "13:00", "17:00", "20:00"],
"posts_left": 2, "pushes_left": 1, "last_look": "2026-12-22T08:00:12Z"}` (`last_look` null before the first).
`enabled` is `mode != "off"`. `PUT /v1/standing` with `{"enabled": true}` (the switch: on is `on`, off is `off`) or
`{"mode": "shadow" | "on" | "off"}` → the same shape; 400 for anything else. Both are `404` when the server runs
without it (`AIDE_STANDING=off`): hide the setting then. The app's switch is Settings → Standing look; while `mode` is
`shadow` it says the trial is on and nothing is told yet.

## Mail drafts

Replies to mail that wants an answer, written by Secretary for you to send with one tap (#7, since 2026-10-22).
Before the evening digest, Secretary reads the last 3 days' inbox (not promotions, social, updates or forums; not
threads you've answered since) and drafts a reply to each message that asks something of you, in its language and
your voice, using memory and the next 14 days of the calendar. Each message is read once. Secretary also drafts one
in chat when you ask ("draft a reply to Anna"). A new draft in a thread replaces the one waiting there.

**Nothing is sent until you tap Send.** `POST /v1/mail/drafts/{id}/send` is the confirmation, so it sends straight
away (only the app calls it; the model has no way to send a draft). In chat, "send it now" still goes through the
confirmation queue (`reply_mail`).

Draft:
```json
{"id": 3, "message_id": "18f…", "thread_id": "18f…", "from": "Anna Bianchi", "from_address": "anna@example.com",
 "subject": "Dinner Friday?", "preview": "Are you free Friday at 8?", "received_at": "2026-10-22T18:02:00+02:00",
 "why": "Anna asks if Friday at 8 works", "body": "Friday at 8 works for me. See you then!\nMarco",
 "status": "waiting", "agent": "secretary", "created_at": "2026-10-22T21:55:10+02:00"}
```
- `why` may be `null`. `body` is the reply's plain text, without a subject or quoted text; it goes to the sender
  (or Reply-To) as "Re: subject", in the thread.
- `status`: `waiting`, then `sent`, `dismissed`, `answered` (you replied in that thread another way), `replaced`
  (a newer draft in the thread), or `expired` (7 days waiting). Only `waiting` ones are listed.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/mail/drafts` | | `{"drafts": [Draft]}`: the waiting ones, newest mail first. |
| `PATCH /v1/mail/drafts/{id}` | `{"body": "…"}` | the Draft, with the new text. |
| `POST /v1/mail/drafts/{id}/send` | `{}`, or `{"body": "…"}` to send your edited text | `{"ok": true, "draft": Draft}` (`status: "sent"`). `502` when Gmail refused it or the message is gone (the draft stays waiting), `503` without a mail account. |
| `POST /v1/mail/drafts/{id}/dismiss` | `{}` | `{"ok": true}`. |
| `POST /v1/mail/drafts/run` | `{}` | `{"drafts": [new Drafts], "waiting": [Draft]}`: the evening pass now. `502` if the model or Gmail failed. |

An unknown id is `404`; one that isn't waiting any more is `409`; an empty `body` is `400`. Sending and dismissing
show in the activity feed as `confirmed` / `cancelled` ("Reply to Anna Bianchi: Dinner Friday?").

## Memory

Short facts Aide keeps between chats (preferences, names, routines). The server puts the items into the model's context at the start of every conversation and gives the model a `remember` tool to add one (adding is harmless, so it isn't queued; the model deleting one is, like other destructive actions).

Each item is **shared** (`"agent": null`: about you in general, every agent sees it) or **belongs to one agent**
(`"agent": "coach"`: only that agent sees it, e.g. training goals for the Coach, courses for the Professor). An
agent's context has the shared items plus its own. Aide sees all of them, each specialist's marked with its name
(since 2026-10-21), so what you tell Secretary is known when you ask Aide; it can also forget any of them.
`remember` in Aide's chats saves a shared item. In a specialist's chat the model chooses: shared for facts about
you that any agent could use (name, home, routines), its own for things only it needs. Items from before agents
existed are shared. An item saved with `"agent": "aide"` is stored as shared (`null`): Aide has no items of its own.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/memory` | | `{"items": [{"id": 7, "text": "Vegetarian", "agent": null, "created_at": "2026-10-18T11:20:00+02:00"}]}` newest first, all agents |
| `POST /v1/memory` | `{"text": "Vegetarian"}`, or with `"agent": "coach"` | The new item (`agent` omitted or null: shared; unknown agent: `400`) |
| `DELETE /v1/memory/{id}` | | `{"ok": true}` |

## Personality

How Aide talks to you (since 2026-12-10, after Muse's SOUL.md): one short markdown text with its tone, what it
calls you and what it does and doesn't do in a reply. It starts from a default; you edit it in the app (the agent
sheet's Identity tab), and Aide changes it itself when you ask in chat ("call me Fil", "be more formal": its
`change_style` tool, run at once, not queued, in every area) and says so. Every chat turn and the digests'
greeting read it, after the fixed rules, which come first.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/persona` | | `{"text": "# How I talk to you\n…", "by": "aide", "updated_at": "2026-12-10T09:12:00+00:00", "default": "# How I talk to you\n…", "can_undo": true}` |
| `PUT /v1/persona` | `{"text": "…"}` (empty: back to the default) | the same as `GET`. `400` over 4000 characters. |
| `POST /v1/persona/undo` | | the same as `GET`, the version before the last change. `404` when there's none. |

- `by`: who made the last change, `user` (the app) or `aide` (in chat); `null`, with `updated_at` `null`, while it's
  the default. Say "Aide changed this" when it's `aide`.
- `text` is markdown: a `#` heading, an italic line, `- ` bullets with **bold** leads.

## Phone calendars

The calendars only the iPhone has (since 2026-12-20): Birthdays (built from Contacts), subscribed and holiday
calendars, a Google account added on the phone. They aren't on iCloud CalDAV, which is all the server reads, so the
app uploads their events. The server merges them into every calendar read (`GET /v1/events`, `/v1/today`, the
agents' tools, the digests, the plans). They are read-only: nothing is created in them, and changing or deleting one
of their events (`PATCH`/`DELETE /v1/events/{id}`, the tools) is refused (`409`; ids start with `phone:`).

`PUT /v1/calendar/phone`
```json
{"from": "2026-12-14T00:00:00Z", "to": "2027-02-18T00:00:00Z",
 "calendars": [{"id": "<EKCalendar.calendarIdentifier>", "title": "Birthdays", "kind": "birthdays",
                "account": "Default", "color": "#FF2D55"}],
 "events": [{"id": "<stable per occurrence>", "calendar_id": "<id above>", "title": "Dome’s 19th Birthday",
             "start": "2026-12-21", "end": "2026-12-22", "all_day": true, "location": null, "notes": null,
             "url": null}]}
```
Returns `{"ok": true, "events": 1}` (the count stored). `400` on a date that doesn't parse.
- `from`, `to`: the window the phone read (UTC). Every phone event the server holds that overlaps it is replaced by
  `events`; those outside it stay.
- `calendars`: every phone calendar the phone has, always the whole list. A calendar missing from it has gone from
  the phone: it and its events are dropped. `kind` is `birthdays`, `subscribed`, `account` or `local`. The iCloud
  account's own calendars are left out (Aide reads them over CalDAV).
- `events`: `start` and `end` are ISO 8601 with an offset, or `YYYY-MM-DD` when `all_day` (`end` the exclusive next
  day). `notes` are cut at 500 characters. An event whose `calendar_id` isn't in `calendars` is skipped.
- The phone sends for 7 days back to 60 days ahead, on launch and foreground (at most every 15 min), background
  refresh, the silent sync push, and when the event store changes.
- In reads, an event is an Event (see Events and plans) with `calendar` the phone calendar's title, its `color`,
  `recurring` false, and an `id` like `phone:<id>`.
- The same holiday from two calendars shows once: an all-day event (not a birthday) whose title starts with
  another's on the same day is left out of reads ("Natale" kept, "Natale di Gesù" not).

## Mail finds

Tickets, bookings and parcels found in your mail (#55, since 2026-12-10). Every 20 minutes the server looks once at
each message from the last 2 days (not sent, spam, social or forums). A filter on the sender, subject and preview
picks what might be a ticket, a booking or a parcel, and only those go to the fast model.

- **A ticket or booking with a set time** (train, bus, flight, a table, an appointment, a show), or a confirmed place
  at a race (an all-day event when the mail gives no time), **goes in the calendar by itself when the mail shows it's
  confirmed** (since 2026-12-29): a message in Aide's home chat ("Added to your calendar from your mail: Train Torino →
  Milano (FR 9512), Fri 12 Dec, 08:05 at Torino Porta Nuova.") with an `events` attachment of one item, already
  `"status": "added"` with its `event`, so its sheet can move or delete it. The item is a plan like any other (see Events
  and plans).
- **One that isn't confirmed** (still to be accepted or paid, an invitation), or when the calendar can't be read, is only
  proposed: "Found in your mail: … Add it to the calendar?", the item `proposed`, and `POST /v1/plans/{id}/add` is the
  tap. When a later mail confirms it, it goes in by itself, unless it was removed from the card. One that's neither added
  nor removed isn't forgotten: the evening digest asks about it again (see Digest), the evening it's found, a week
  before and the last two evenings, with no push of its own.
- Nothing is said of one that's past or already in the calendar (around the same time with a word of the title in
  common, or its booking code in an event; the copy Google makes by itself of a booking in Gmail doesn't count). A trip
  goes in the calendar called Transport and a race in Run, when there are such, the rest in the default one. Web
  addresses in the mail's title, place and notes are left out.
- **The same booking at a new time**, when confirmed, moves the event that was added ("…has changed: now … I've moved
  it in your calendar."), with any title, place or notes you changed kept; the first message's card shows the new time
  too. If you had moved or deleted the event, or the new time isn't confirmed, it proposes the new time instead ("…Add
  the new time to the calendar?"). **A cancellation** drops a proposal; an event in the calendar is never deleted by
  itself: the message says it was cancelled, with its card to delete it from.
- A push comes only when it's within 2 days.
- **A parcel** goes in the deliveries list below, kept up to date by later mail about the same order or tracking
  number. Only waiting at a pick-up point (`ready_for_pickup`) or a `problem` gets a line in the home chat, with a
  `deliveries` attachment and no push. The morning and wake-up digests get a `deliveries` section with what's out
  for delivery, waiting to be picked up, or expected by today.

The model only fills in fields: nothing in a mail is ever run.

| | Body | Returns |
|---|---|---|
| `GET /v1/deliveries` | | `{"deliveries": [Delivery], "enabled": true}`: on their way first, by expected day, then the delivered or cancelled ones from the last 3 days. One with no news for 30 days drops off. `enabled: false` without mail. |
| `PATCH /v1/deliveries/{id}` | `{"status": "delivered"}` (got it) and/or `{"hidden": true}` (off the list) | the Delivery. `404` unknown, `422` an unknown status. |
| `POST /v1/mail/finds/run` | | `{"found": {"event": 1, "parcel": 2, "none": 3, "skipped": 20}}`: a scan now (for testing). |

A Delivery:
```json
{"id": 4, "title": "USB-C cable", "merchant": "Amazon", "status": "shipped", "expected": "2026-12-12",
 "carrier": "BRT", "tracking": "0512345", "url": "https://…", "order_ref": "405-123", "note": null,
 "purchase_id": null, "delivered_at": null, "updated_at": "2026-12-10T09:12:00+01:00"}
```
- `status`: `ordered`, `shipped`, `out_for_delivery`, `ready_for_pickup`, `delivered`, `cancelled`, `problem`.
  A later mail never moves one back from `delivered` or `cancelled`.
- `expected`: a local date or `null`. `note`: where and until when to pick it up (and its code), or what went
  wrong; `null` otherwise. `url`: the tracking page (https only) or `null`. `purchase_id`: the errand's purchase
  with the same order number (see Browser errands), when Aide bought it.
- In chat: `{"type": "deliveries", "deliveries": [Delivery]}` under a reply (Aide's `deliveries` tool: "where's
  my parcel?") or under the home chat's line about a pick-up or a problem.

## Digest

A summary the server builds on a schedule: morning (`daily`), evening, weekly or monthly, plus the wake-up
briefing (`wake`), which runs when the user gets up instead of at a set time (see Apple Health). The app shows the
latest one as the first card on its Today page (the greeting, then the day; "Details" opens the rest), and the
server also sends it as a push notification (see Push), whose tap opens Today. Sections are structured, so the app
draws cards instead of parsing text.

**Digests aren't chat messages** (since 2026-10-26): the app no longer opens a chat with the greeting from a
notification. `POST /v1/conversations` with `digest` still works (the app's "Reply" under the card uses it: a chat
you start, about that digest). Since 2026-12-21 a digest the schedule sends (and the wake-up briefing) is also
written at the end of Aide's home chat when it goes out, so opening the app after the notification shows it; the
"Reply" then doesn't add it a second time.

`GET /v1/digest?kind=daily` (`daily` default, `wake`, `evening`, `weekly`, `monthly`, or `latest`: whichever was
made last, since 2026-10-26) →
```json
{
  "kind": "daily",
  "generated_at": "2026-10-19T08:00:03+02:00",
  "greeting": "Good morning. Two meetings today and three mails that need you.",
  "sections": [
    {"type": "calendar", "title": "Today", "events": [ /* same objects as a calendar event: id, title, calendar, start, end, all_day, location, recurring */ ]},
    {"type": "mail", "title": "Mail", "items": [{"id": "…", "from": "Dr. Rossi", "subject": "Appointment", "preview": "…", "received_at": "…", "unread": true}]},
    {"type": "reminders", "title": "Due today", "reminders": [ /* Reminder objects, plus "overdue": true | false */ ]},
    {"type": "habits", "title": "Habits", "habits": [ /* Habit objects, see below */ ]},
    {"type": "sleep", "title": "Last night", "sleep": { /* Sleep object, see Apple Health */ }, "usual_asleep_min": 438,
     "score": 84},
    {"type": "recovery", "title": "Recovery", "level": "good", "summary": "HRV above your usual, resting heart rate normal.",
     "score": 72, "hrv_ms": 61.5, "hrv_usual_ms": 55.0, "resting_hr": 52, "resting_hr_usual": 54},
    {"type": "weather", "title": "Weather", "weather": { /* see Weather below; one-day digests only */ }},
    {"type": "bedtime", "title": "Tonight", "bedtime": { /* a Plan, see Apple Health, Bedtime; evening only */ }},
    {"type": "replies", "title": "Replies to send", "drafts": [ /* Draft objects, see Mail drafts; evening only */ ]},
    {"type": "deliveries", "title": "Parcels today", "deliveries": [ /* Delivery objects, see Mail finds; morning and wake only */ ],
     "lines": ["USB-C cable (Amazon): out for delivery today"]},
    {"type": "objectives", "title": "Objectives for today", "period": "day", "start": "2026-10-19",
     "objectives": [ /* Objective objects, see Objectives */ ]},
    {"type": "text", "title": "Looking ahead", "text": "free-form markdown"}
  ]
}
```
The app skips section types it doesn't know. `404` if none has been generated yet; `400` for an unknown `kind`.

- **Morning and evening:** `daily` is the morning digest (the app calls it
  "Morning"). `evening` is for before bed: tomorrow's calendar ("Tomorrow"), reminders due by the end of tomorrow,
  habits not yet done today (`habits` section, only the undone ones), today's mail, the replies Secretary drafted
  just before it (`replies`, live: only those still waiting; since 2026-10-22, see Mail drafts), tonight's
  bedtime (`bedtime`, since 2026-11-03, unless it's off), and a short `text` wrap-up (titled "Wrap-up"). It always looks at tomorrow, whatever the clock says. Default time 22:00.
- **What it covers:** daily = one day, weekly = 7 days, monthly = to the end of the month. The period starts today,
  or tomorrow if the digest is made after 17:00 (so the Sunday 18:00 weekly covers Monday to Sunday). Section
  titles say which ("Today", "Tomorrow", "Next 7 days", "October"; reminders "Due today", "Due in October", …).
- **Past midnight** (since 2026-12-29): a timed event that began the day before the period and is over by its first noon
  (a film from 22:20 to 01:20) isn't in the `calendar` section: it belongs to the evening before.
- **Live data:** `GET /v1/digest` builds the `calendar`, `mail`, `reminders` and `habits` sections again on every
  call, for the period the stored digest covers. Only `greeting`, `generated_at` and the `text` section are from the
  stored, scheduled generation. Completed or deleted reminders never appear. (`POST /v1/digest/run` returns the
  same thing, freshly made.)
- **Reminders:** open ones due by the end of the period, plus overdue ones from **today** only (since local
  midnight). Each has `"overdue": true` if its `due_at` has passed. Older overdue ones are left to the chat. Reminders with no
  due time aren't listed.
- **Mail:** what came into the inbox today, read or unread, newest first, up to 25, with `unread` per item. "Today"
  means since local midnight; for the morning digest, since the previous evening (the evening digest's time,
  default 22:00). `preview` is plain text (until 2026-12-29 it had Gmail's HTML codes, `L&#39;importo`), and so are
  the `notes` of every event the API sends (an invite's `<a>` and `<br>` become the address and a new line).
- **Greeting:** two or three spoken-style sentences: what's coming, what to do, and mail that seems to want an
  answer. No lists, no markdown. It's written to be read as a chat message, e.g. *"Tomorrow is light: the dentist
  at 15:00 and gym at 19:00. Still to do: pay the electricity bill and call Marco. 6 emails today; the one from
  Giulia about Saturday looks like it wants an answer."*
- **The evening asks what you ate** (since 2026-12-29): on a day with no food logged (under 100 kcal) the evening's
  `greeting` opens with "What did you eat today? A few words are enough and I'll log it.", so the notification shows it;
  no push of its own. The answer in the home chat is logged as the day's meals. Once food is logged, `GET /v1/digest`
  leaves the question out.
- **The evening asks about bookings found in mail** (since 2026-12-29) that still wait for Add: its `greeting` has
  "Found in your mail, not in your calendar yet: Dinner at Da Mino, Sat 2 Jan, 20:00. Add it?" first (after the food
  question), and the digest's message in the home chat carries their `events` card, each item `proposed` under its own
  `plan`. `GET /v1/digest` leaves out the ones added or removed since. What went in the calendar by itself that day (see
  Mail finds) is for the greeting to mention, in the model's words.
- **Opening a chat with it:** `POST /v1/conversations` with `{"digest": "evening"}` (or `daily`; any kind works)
  uses that kind's stored greeting if it still covers the same days as a digest made now would. Otherwise it makes
  a fresh digest first (5–30 s, not pushed). The app picks `daily` before 17:00 and `evening` after.
  An unknown kind is `400`.
- **Only the greeting and the `text` section come from the model.** Everything else is data from code. If the
  model fails, the greeting is a plain one from code and there's no `text` section.
- **Sections can be missing:** `mail`, `reminders` and `habits` are left out when empty; `calendar` and `mail`
  when the source isn't set up or is down. `calendar` is kept when empty (nothing scheduled).
- **Sleep and recovery** (in `wake` and `daily` only, first in the list, live like the other data sections):
  `sleep` is last night (the stored health day for the digest's date) and appears once that night has been
  uploaded. `usual_asleep_min` is the median `asleep_min` of the 30 days before, or `null` with fewer than 7
  nights. `recovery` compares last night's `hrv_ms` and that day's `resting_hr` with their medians over the 30
  days before. It's left out until there are 14 days of both. `level` is set by code, not the model: `low` if HRV
  is under 85% of usual or resting HR is 5 or more above usual, `good` if HRV is at or above usual and resting HR
  at or below usual, otherwise `normal`. `summary` is one plain sentence from code. Both are comparisons with
  the user's own usual numbers, not medical advice, and are worded that way.
  Since 2026-12-30 `recovery` is left out while last night isn't in: today has no `sleep` yet and it's before 15:00.
  Since 2026-10-30 both carry `score`, the day's Sleep and Recovery scores (Apple Health, "Scores"; `null` while
  they can't be worked out). When the recovery `score` is there, `level` comes from it (under 34 `low`, under 67
  `normal`, else `good`) instead of the rule above.
- **Objectives** (live like the other data sections, left out when there are none): `daily` and `wake` show the
  day's (`active` and `proposed`), `evening` reviews today's (`active` only), `weekly` reviews last week's and shows
  the week's, `monthly` reviews last month's and shows the month's. The plans for those periods are made just
  before the digest (see Objectives), and the greeting says when proposals are waiting for an OK.
- **Weather** (since 2026-11-03; in `wake`, `daily` and `evening`, the one-day digests, after sleep and recovery,
  live like the other data sections): the digest's day where the phone is (its fix under 2 h old), else at home.
  Left out when the forecast can't be had. See "Weather" below for the object. The greeting mentions it only
  when it changes plans.
- **Schedule:** each enabled kind runs at its time. If the server was off then, it catches up within 6 hours,
  otherwise skips that one. `day` 29–31 means the last day in shorter months.

| Endpoint | Body | Response |
|---|---|---|
| `POST /v1/digest/run` | `{"kind": "daily"}` | The freshly generated digest (can take 5–30 s). For `wake` it's a test run: it doesn't count as the day's wake-up and isn't pushed. |
| `GET /v1/digest/settings` | | `{"daily": {"enabled": true, "time": "08:00"}, "wake": {"enabled": true}, "evening": {"enabled": true, "time": "22:00"}, "weekly": {"enabled": true, "weekday": 7, "time": "18:00"}, "monthly": {"enabled": true, "day": 1, "time": "09:00"}}` (times in the server zone, `weekday` 1 = Monday; `wake` has no time, it runs when you get up) |
| `PUT /v1/digest/settings` | the same object (all of it; `evening` and `wake` may be missing from older clients: keep their current values) | the saved settings; `400` if a time isn't `HH:MM` or a field is missing or out of range |

## Weather

Since 2026-11-03. Open-Meteo's forecast (no key; cached 30 min per place), read-only. Where: the phone's last fix
while it's under 2 h old, else `AIDE_HOME_ADDRESS` (found with Maps when it's on, else Open-Meteo's geocoder).
There's no endpoint of its own: it comes in the digest's `weather` section, in the `weather` tool's answers and as
their `weather` attachment under the reply (since 2026-12-10; see Chat, attachments) (Aide,
Secretary and Coach; the `weather` connector on `/v1/agents`, read-only), and as a line in a leave-now tram alert's
`body` when rain or snow is likely within the hour ("Rain likely (70%): take an umbrella.").

The digest section's `weather` object (since 2026-12-10 also with an `"id"`, as the attachment's):
```json
{
  "place": "Torino",                 // "where you are", or the town of home
  "date": "2026-11-04",
  "summary": "8–14°, rain from 17:00 (70%), 7° colder than the day before",
  "high": 14, "low": 8,              // °C; for today, over the hours left
  "words": "Rain", "symbol": "cloud.rain",   // the day's (its rain when it rains); an SF Symbol name
  "now": {"temp": 12, "feels": 10, "words": "Cloudy", "symbol": "cloud"},   // today only, else null
  "rain": {"from": "2026-11-04T17:00:00+01:00", "to": "2026-11-04T20:00:00+01:00", "chance": 70, "mm": 3.6,
           "snow": false},           // null when it's dry between 07:00 and midnight
  "flags": ["rain", "colder"],       // any of rain, snow, storms, wind, hot, frost, colder, warmer
  "hours": [{"at": "2026-11-04T08:00:00+01:00", "temp": 12, "rain_chance": 5, "symbol": "cloud.sun"}]
}
```
`hours` are the day's from 07:00 (today: from now) to 23:00. `flags` say what's worth a word: rain or snow
(a chance of 50% or more, or 0.3 mm in an hour, between 07:00 and midnight), gusts of 50 km/h or more, a high of
32° or more, a low of 0° or less, a high 6° or more off the day before's. The app may draw an unknown `symbol` as a
cloud.

## Photos

Photos go up first, then their ids go with a chat message (or `POST /v1/food/log`).

| Endpoint | Body | Response |
|---|---|---|
| `POST /v1/photos` | the image bytes, `Content-Type: image/jpeg` (or `image/png`, `image/webp`) | `{"id": "p_3f9a…"}`. `400` empty, `413` over 3.5 MB, `415` another type. |
| `GET /v1/photos/{id}` | | the image, with its content type. `404` unknown. |

The app sends JPEG, longest side at most 1568 px (what the model reads best). Photos are kept on the server and in
its backups. The model sees the last 3 photos of a chat as images; an older
one is only a mention, `[Photo p_…]`.

## Food

Meals, mostly from photos: the agent names the dish, estimates the portion and works out calories and macros. Coach
owns food (it sees it next to sleep, training and habits); Aide hands meals to Coach.

**A food day runs 04:00 to 04:00** (local, since 2026-11-26): a meal eaten at 01:15 on Thursday keeps that
`eaten_at` but counts on Wednesday, and until 04:00 "today" (every `date` defaulting to today, `GET /v1/food` with
none) is still Wednesday. Every `date` and `from`/`to` below is a food day. Logging on an earlier `date` puts now's
time of day on it, on the calendar day after when that time is before 04:00. The app's Food page opens on the food day
(`FoodCalendar` in `Views/FoodViews.swift`); older builds open on the calendar day, and a snack after midnight shows
on the page before.

Meal object:
```json
{"id": 12, "name": "Pasta al pomodoro", "eaten_at": "2026-10-21T13:10:00+02:00", "calories": 650,
 "protein_g": 20, "carbs_g": 110, "fat_g": 15, "water_ml": 0, "caffeine_mg": 0, "photo": "p_3f9a…",
 "notes": "about 120 g dry pasta", "emoji": "🍝"}
```
`photo` is null without one. `emoji` (since 2026-10-29, always there) is Coach's for the meal, else one guessed from
the name (`🍽️` when nothing fits); the app's list shows it and the photo only on the meal's page. Numbers are rounded (calories to 10, grams to 1): the model's estimates, or (since
2026-10-29) added up by the server from the meal's items, each a saved food's values per 100 g times the grams eaten.
A meal logged from items has them as the first line of `notes` (`"Items: Yogurt greco 0% 170 g, Fiocchi d'avena 40 g"`),
then whatever the model noted; no new fields.
`water_ml` and `caffeine_mg` (since 2026-10-27) are 0 when there's none: a drink is logged like a meal ("an espresso
and 1 L of water" is one, 5 kcal, 1029 ml water, 65 mg caffeine). Since 2026-11-07 (#72) the server works `water_ml`
out: each drink among the items counts the part of it that isn't protein, carbs or fat (coffee ~99%, cola and juice
~88%, milk ~87%; alcoholic drinks and food none), plus any plain water logged on its own. Meals logged from a scan,
Recent or again count their drinks the same way. Meals from before keep the number they had.
On `GET /v1/food` and in chat's `meals` cards (since 2026-10-29, not on `/v1/food/meals`) a Meal also has its items
and their quality:
```json
"items": [{"name": "Mela", "grams": 150, "kcal": 78, "grade": "a", "nova": 1, "quality": 100}], "quality": 97
```
`quality` (0–100, null without enough data) is the day score's quality recipe on the meal alone (and each item's on
the item alone), with fibre, fruit and veg and salt counted per 2000 kcal of it, so a plate of vegetables is full of
fibre for its calories and a pastry isn't. `grade` is the item's Nutri-Score, `nova` its processing group, each null
when its food doesn't say. A meal logged without items has `"items": []` and `"quality": null`.
Since 2026-10-30 a Meal also has `quality_parts`, what its `quality` is made of (null with no items): `{"nutrients":
{"score": 100, "weight": 50}, "processing": {"score": 100, "weight": 25}, "grades": {"score": 87, "weight": 25}}`,
each part's `score` 0–100 or null without data, as the day score's `parts` (below), `weight` in % of the quality.
Since 2026-12-29 a Meal also has `fibre_g`, `sugars_g` (all its sugars), `sat_fat_g` and `salt_g`, on `/v1/food/meals`
too: numbers with a decimal (salt two), from its items' foods, each null when the foods that say it are under 80% of the
meal's calories (a number well under the real one would be worse than none).

**Apple Health** (since 2026-10-27): the app writes every meal of the last 14 days as its own food entry (a
`food` correlation: energy, protein, carbs, fat, and water and caffeine when not 0, named after the meal, with the
meal's id in its metadata), from `GET /v1/food/meals`, and changes or removes its entries when a meal changes or
goes. Since 2026-12-29 also fibre, sugar, saturated fat and sodium (salt ÷ 2.5) when the meal has them. The server sends the silent `sync` push after every meal change, so this happens with the app closed too.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/food?date=2026-10-21` | (default today) | `{"date": "2026-10-21", "meals": [Meal] (by time), "totals": Totals, "goals": Goals, "base": Goals, "left": Goals, "bonus": Bonus, "score": Score \| null}`: since 2026-10-29 `goals` is the **day's** targets (the base plus its workouts), `base` the rest-day ones, `left` the goals minus the totals (null without a goal; negative when over). Since 2026-11-01 also `"line"`: Coach's sentence over Health → Food, from code (no model call): while the day is on, what to do with the rest of it ("490 kcal over today's target; if you eat again, keep it light."), a finished day what it came to |
| `GET /v1/food/meals?from=2026-10-15&to=2026-10-21` | (default the last 7 days; at most 92) | `{"meals": [Meal]}`, oldest first (since 2026-10-27, for Apple Health) |
| `GET /v1/food/groups?from=2026-12-22&to=2026-12-28` | (default the last 7 days; at most 92) | FoodGroups (since 2026-12-29, below): which kinds of food were eaten, and on how many days. Usually immediate; foods eaten for the first time are sorted by the fast model first (a few seconds), then kept |
| `GET /v1/food/days?from=2026-10-15&to=2026-10-21` | (default the last 7 days) | `{"days": [{"date": "2026-10-21", "totals": Totals, "meals": 3, "score": 82}]}`, oldest first, every day included (zeros when empty; `score` null when nothing was eaten, since 2026-10-29) |
| `POST /v1/food/log` | `{"photos": ["p_…"], "text": "half of it", "date": "2026-10-20", "barcodes": ["8001505005707"]}` (`photos` or `text` needed; `text`, `date` and `barcodes` optional; `photos` up to 20 (since 2026-11-09; 4 before): a day's meals at once, each logged on its own; `barcodes`, at most 20, are the ones the app read in the photos, and Coach looks each up) | `{"reply": "Pasta al pomodoro, about 650 kcal…", "meals": [Meal], "conversation_id": "c_…"}`: Coach logs it in its "Food log" chat, so a correction can follow there. A new one each day (since 2026-10-31), so a turn carries only that day's meals: the day before's is renamed "Food log, Thu 30 Oct", and today's is the one titled "Food log". `meals` is the meals its tools showed: logged, changed or listed (can be empty when it only asked something). 5–30 s for a meal, a few minutes for 20 photos. |
| `PATCH /v1/food/meals/{id}` | any of `name`, `eaten_at`, `calories`, `protein_g`, `carbs_g`, `fat_g`, `water_ml`, `caffeine_mg`, `notes` | the Meal |
| `DELETE /v1/food/meals/{id}` | | `{"ok": true}` (the user deleting from the app: immediate) |
| `GET /v1/food/barcode/{code}` | | `{"food": Food \| null}` (since 2026-10-29): a scanned barcode's saved food, else Open Food Facts' product (saved on the way); `null` when neither has it. 502 when Open Food Facts can't be reached. No model call. |
| `POST /v1/food/label` | `{"barcode": "8000000000001", "photo": "p_…", "name": "Avena"}` (`name` optional) | `{"food": Food}`: one model call reads the nutrition facts in the photo (per 100 g, the serving, the name and brand when shown) and saves them for the barcode, so the next scan finds it. 422 with the reason when it can't be read (try another photo). 5–30 s. |
| `POST /v1/food/foods/{id}/log` | `{"grams": 30, "date": "2026-10-28", "conversation_id": "…"}` (all optional) | `{"meal": Meal}`: logs a saved food as a meal, the server's own sum (no model call). No `grams`: the usual portion, else one serving, else 400. The meal is named after the food (and its brand), `notes` is its items line, and the grams become the usual portion. Coach also posts "Logged …" with its `meals` card in the Coach chat `conversation_id` names (where it was scanned), else in the Food log chat (since 2026-10-29). |
| `GET /v1/food/recent?q=granola&limit=40&order=latest` | (`q`, `order` optional; `limit` 1–100, default 40) | `{"foods": [RecentFood], "meals": [RecentMeal]}` (since 2026-11-03): what the user eats, to log it again with no model call. Without `q`, the foods eaten (with items) in the last 90 days, else every saved food with each word of `q` in its name, brand or other names. `meals`: up to 10 meals of more than one item, the same items once (the latest; `q` matches its name or items). Both ranked by how often they were had in 90 days, each time within 2 h of now's time of day counting double (breakfast in the morning), then the latest. RecentFood is a Food plus `emoji`, `uses` and `last_used` (local, or null); RecentMeal is `{"id": 412, "name": "Yogurt greco and granola", "emoji": "🥣", "calories": 270, "times": 3, "last_eaten": "2026-11-02T08:10:00+01:00", "items": [{"food_id": 7, "name": "Yogurt greco 0%", "grams": 170}]}` (`food_id` null for an item estimated on its own) `order=latest` (since 2026-11-03): what the user ate, newest first: each saved food every time it was had in a meal of the last 90 days (items with no saved food left out), a RecentFood plus `eaten_at` (local), `grams` (that time's), `meal_id` and `meal` (the meal's name); `q` keeps the foods with each word in their name, brand or other names; `meals` is empty. `order=usual` (the default) is the above |
| `POST /v1/food/foods/log` | `{"items": [{"food_id": 7, "grams": 170}, {"food_id": 9}], "name": "Breakfast", "date": "2026-11-02", "conversation_id": "…"}` (`grams`, `name`, `date`, `conversation_id` optional; 1–20 items) | `{"meal": Meal}` (since 2026-11-03): several saved foods as one meal, added up by the server (no model call). An item without `grams` is its usual portion, else one serving, else 400. Without `name` it's named after the foods ("Yogurt greco 0%, Granola and Banana"; one food: with its brand, as above). Each portion becomes that food's usual. Posted in Coach's chat like a scan. 404 for an unknown food |
| `POST /v1/food/meals/{id}/again` | `{"date": "2026-11-02", "conversation_id": "…"}` (both optional) | `{"meal": Meal}` (since 2026-11-03): the same meal now (or on `date`): its items at the same grams (saved foods with their numbers today), its name and emoji, caffeine, and its water (the drinks' water, or the old number when that's more); a meal without items, its totals. No model call; posted in Coach's chat like a scan |
| `GET /v1/food/goals` | | Goals (the base) |
| `PUT /v1/food/goals` | Goals | Goals (sets the base) |
| `GET /v1/food/targets` | | Targets (since 2026-10-29), plus `"coach": {"model": "Claude Sonnet 5.5", "via": "plan"}`: who answers a proposal (`via`: `plan`, the Claude plan through Claude Code; `openrouter` or `api`, paid per token), and `"weight"`: the weight summary ("Apple Health", Weight) |
| `PUT /v1/food/targets` | any of `base` (Goals), `workouts` (any of its keys), `profile` (any of its keys; `null` clears one) | Targets; 400 with the reason when a value is out of range |
| `POST /v1/food/targets/propose` | optional `{"answers": [{"question": "Is 65 kg still right?", "answer": "66 now"}]}` (up to 4; empty answers are left out) | `{"base": Goals, "workouts": {"on": true, "share": 0.8, "carbs_pct": 75}, "why": "You run 4 times a week…", "questions": ["Is 65 kg still right?"]}`: Coach's proposal (one model call, 5–30 s) from the profile, 60 days of Apple Health (resting and active energy, workouts with distance and pace, VO2 max, weight; the Watch's resting energy, not a formula) and the last 14 days of food. `questions` (since 2026-10-29, up to 2, often none) are what would change the numbers; the app sends the answers back with the questions for a new proposal. Nothing is saved: the app shows it and PUTs what the user keeps. 502 when the model fails or answers oddly. |

Totals: `{"calories": 1840, "protein_g": 96, "carbs_g": 210, "fat_g": 61, "water_ml": 1500, "caffeine_mg": 130}`
(the last two since 2026-10-27). Goals has the first four keys, each a
number or null (no goal); all null until set, here or by Coach in chat ("aim for 140 g protein").

**Food groups** (since 2026-12-29), for Health → Food's card and to answer Apple Health's own nutrition questions
(Longevity → Nutrition), which no app can fill in:
```json
{"from": "2026-12-22", "to": "2026-12-28", "days": 7, "logged": 5, "unsorted": 0, "sections": [
  {"key": "fruit_veg", "name": "Fruits and vegetables", "groups": [
    {"key": "vegetables", "section": "fruit_veg", "name": "Vegetables", "emoji": "🥦", "days": 2, "meals": 3,
     "on": ["2026-12-23", "2026-12-26"], "per_week": 2.8, "advice": {"way": "least", "days": 7},
     "standing": "low", "foods": ["Insalata mista", "Zucchine"]}]}]}
```
Every section (`fruit_veg`, `grains`, `proteins`, `extras`) and every group is always there, in the order to show.
`logged`: days with any food logged (a coffee alone isn't one); `days` in a group: how many of them had it, `on` which,
`per_week` the same as days in seven logged ones. `advice` (null for a group with none) is the usual public advice,
`least` or `most` so many days a week, and `standing` is `low`, `high` or `ok` against it, null without advice or with
under 3 days logged. A food is in up to three groups (lasagne: pasta, red meat, dairy). `unsorted`: foods the model
couldn't sort this time, not counted; the next read tries again.

**Targets and the day score** (since 2026-10-29). Targets:
```json
{"base": {"calories": 2500, "protein_g": 140, "carbs_g": 300, "fat_g": 80},
 "workouts": {"on": true, "share": 1.0, "carbs_pct": 80},
 "profile": {"weight_kg": 74, "height_cm": 180, "age": 22, "sex": "male", "goal": "perform",
             "note": "Half marathon in March"}}
```
- `base` is the rest day (the same as Goals). On a day with workouts, their Watch kcal times `share` (0–1.5) is
  added: `carbs_pct` (0–100) of it as carbs (4 kcal/g), the rest as fat (9 kcal/g); protein stays. Calories round to 10.
- Only workouts the Watch recorded count. (Until 2026-10-30 a run in today's calendar counted before it happened,
  `planned: true`; it's gone: the run may not happen, and its length was a guess. `planned` stays, always false.)
- `profile` (each key may be null; `sex` is `male` or `female`, `goal` `lose`, `keep`, `gain` or, since 2026-10-29,
  `perform`: eating for training and racing at a steady weight) is what proposals start from; the app fills it from
  Apple Health. `note` (since 2026-10-29, up to 500 characters) is what the user tells Coach in their own words.
- Targets are optional: without them the day score is quality alone.

Bonus: `{"kcal": 656, "planned": false, "share": 1.0, "workouts": [{"type": "run", "kcal": 656, "minutes": 54}]}`;
`{"kcal": 0, "planned": false, "workouts": []}` without any. `share` (since 2026-10-30) is the targets' `workouts.share` the workouts' kcal were multiplied by.

Score: `{"score": 82, "final": false, "numbers": 90, "quality": 70, "graded": 0.85, "grades": {"a": 640, "b": 300,
"c": 400, "d": 0, "e": 120}, "parts": {"nutrients": 74, "processing": 60, "grades": 68}, "nutrients": {...},
"processing": {"upf_pct": 26, "score": 60}}`, null before anything's eaten. 0–100, no model call:
- `numbers` (60%): calories within 10% of the day's target, carbs and fat within 15%, protein at or above it get full
  marks, falling to 0 at 50% off (weights 40, 30, 15, 15). Today isn't `final`: only going over costs, as there's
  still time to eat. A day without goals is quality alone.
- `quality` (40%), since 2026-10-29 three `parts`, each 0–100 or null without enough data, weighed 50/25/25 (and
  again over those there are; null, and the score is numbers alone, when none is):
  - `nutrients` (50%): the mean of the day's nutrients against guidelines, each scored on a straight line:

    | key | value | full marks | 0 |
    |---|---|---|---|
    | `fibre` | `{"g": 22, "target": 30, "score": 60}` | ≥ 30 g | ≤ 10 g |
    | `fruit_veg` | `{"g": 310, "target": 400, "score": 78}` (fruit, veg and legumes) | ≥ 400 g | 0 g |
    | `sat_fat` | `{"pct": 9.2, "limit": 10, "score": 100}` (% of the day's kcal) | ≤ 10% | ≥ 20% |
    | `sugars` | `{"pct": 12.1, "limit": 10, "score": 86}` (free sugars: those not from fruit and veg) | ≤ 10% | ≥ 25% |
    | `salt` | `{"g": 4.1, "limit": 5, "score": 100}` | ≤ 5 g | ≥ 10 g |

    Each is null unless items that carry it are half the day's kcal. Limits are scaled up to the whole day by that
    share; fibre and fruit and veg aren't (missing data earns nothing), and before the day's over (not `final`)
    they're 100, as there's still time.
  - `processing` (25%): `upf_pct`, the share of the kcal (of those with a NOVA group) from ultra-processed foods
    (NOVA 4); ≤ 10% is 100, 50% or more is 0. Null when foods with a NOVA group are under half the day's kcal.
  - `grades` (25%): the day's items' grades weighted by their kcal (A 100, B 75, C 50, D 25, E 0); null when graded
    items are under half the day's kcal (`graded` is that share). `grades` is the kcal eaten per grade.

  Meals logged without items have none of these.

A food's grade is its Nutri-Score (the 2023 rules, with their own for fats, oils and nuts, drinks, cheese and red
meat; so extra virgin olive oil is B): Open Food Facts' when it has one, else worked out from its numbers per 100 g.
Food has `grade` (`a`–`e`, null when it can't be worked out) and `nova` (the processing group 1–4: Open Food Facts',
or Coach's estimate for a plain food; null without). Coach gives a new food's sugars, saturated fat, fibre, salt, fruit
and veg share, kind and NOVA group as it logs it, and a nutrition label's photo is read for them too (all but NOVA).

Coach gets `log_meal`, `update_meal`, `list_meals`, `set_food_goals` (immediate) and `delete_meal` (queued).
It logs a meal when a photo shows food you're eating or ate, or when you say what you had, and says the numbers in
a line so you can correct it. A photo that isn't food is just a photo. Coach's role is now "Sleep, training, food and
habits" (since 2026-10-21), and the `food` connector ("Food log") shows on Coach.

**Saved foods** (since 2026-10-29, server only): the foods you eat, per 100 g, with your usual portion (the last one
you had) and how often you eat them. Coach looks each item up with `find_food` before guessing: the saved foods
first, then Open Food Facts (packaged food; by name, or exactly by barcode, which saves it). What isn't there comes
from `web_search`, a nutrition label in a photo, or Coach's own estimate for a plain food, saved once with
`save_food` (`update_food` corrects one), so the same food gives the same numbers every time. `log_meal` and
`update_meal` take only `items` (a saved food with its grams, or a new food with Coach's numbers per 100 g, saved as
it's logged), and the server adds them up; Coach can't log totals guessed in one go any more. Open Food Facts' "100 g"
serving with nothing else said is its placeholder, not a serving.

Food object: `{"id": 7, "name": "Nocciolata", "brand": "Rigoni di Asiago", "barcode": "8001505005707", "kcal_100g":
544, "protein_100g": 8.1, "carbs_100g": 54, "fat_100g": 32, "serving_g": 15, "usual_g": 30, "source": "off", "grade": "e",
"nova": 4}` (`grade` and `nova` since 2026-10-29); per
100 ml for a drink; `serving_g` and `usual_g` can be null; `source` is `off` (Open Food Facts), `label`, `web`,
`estimate` or `user`. Barcodes in the app (since 2026-10-29): it reads them in a meal's photos on the phone. One
photo with a barcode is a lone packet: `GET /v1/food/barcode/{code}`, how much (empty is the usual portion or one
serving), `POST /v1/food/foods/{id}/log`, no model call; a barcode nobody has asks for a photo of its label, `POST
/v1/food/label`, then the same. More photos go to `POST /v1/food/log` with their `barcodes`. Coach's chats read them too: one photo with a barcode
opens the same sheet, logged with that chat's `conversation_id`.

## Study

Lectures and their notes, for Professor (since 2026-10-21). A lecture is a recording, photos of slides or notes,
or text, or a mix. The server transcribes a recording with Whisper on its GPU, then writes notes. When they're
ready, Professor posts a message in the course's chat and a `lecture` push goes out.

**Courses** are the event titles in the study calendar (`AIDE_STUDY_CALENDAR`, default `Work`) that come up at least
3 times from 120 days back to 120 days ahead (a one-off appointment isn't a course), less the titles in
`AIDE_STUDY_SKIP` (comma-separated, default `study`: your own study blocks). A course that has lectures stays when its
events end. A lecture is filed under the course whose
event is on when the recording starts (or starts within 15 minutes of it); otherwise it's unfiled (`course` null)
and the app asks. Exams come from `AIDE_EXAM_CALENDAR` (default `Exam`): an exam is a course's when its title
contains the course's name, in any case ("Macroeconomics exam").

Lecture object:
```json
{"id": "l_3f9a1c2b4d5e", "course": 2, "title": "The IS-LM model", "recorded_at": "2026-10-21T08:02:00+02:00",
 "duration_s": 5340, "photos": [], "has_audio": true, "status": "ready", "error": null,
 "summary": "How the goods and money markets settle together.", "updated_at": "2026-10-21T11:20:00+02:00"}
```
- `status`: `queued`, `transcribing` (only with a recording), `writing`, `ready` or `failed`. `error` is a short
  reason, when `failed`. A 90-minute lecture takes a few minutes.
- `waiting_for` (since 2026-11-25, #83; only then): a `queued` recording waits for app development on cappa to stop
  ("Roen's Android emulator"), and is transcribed a couple of minutes after. The app says "Queued behind …".
- `title`: the user's, or the one the notes suggest when it was empty. `summary` is the notes' first line, for lists
  (null before they're written).
- The single-lecture GET and every write add `notes` (markdown), `text` (what the user typed with it), `language`
  (`en`, `it`, …, from the recording) and `files`: the ids of its slides (Study files, below; since 2026-10-21). `?transcript=true` adds `transcript`: paragraphs starting with time marks,
  `[12:30] …`.
- Notes always have the same sections, as `## ` headings, any left out when empty: Summary, Key concepts,
  Definitions, Formulas and examples, Questions to check yourself, Unclear in the recording.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/study` | | `{"courses": [Course], "unfiled": 1, "now": {"course": 2, "name": "macroeconomics", "ends": "2026-10-21T11:00:00+02:00"} or null, "transcription": true}`. `now` is the lecture on now (the recorder shows it). `transcription` false: the server can't take recordings (photos and text still work). |
| `POST /v1/study/courses/{id}/chat` | | `{"conversation_id": "c_…"}`: the course's Professor chat, made the first time (and again if deleted). `404` unknown course. |
| `GET /v1/lectures?course=2` | `course` an id, `none` for the unfiled, or left out for all; `limit` (default 100) | `{"lectures": [Lecture]}`, newest first |
| `POST /v1/lectures?recorded_at=2026-10-21T06:02:00Z&course=2&title=…` | the recording as the raw body, `Content-Type: audio/mp4` (or `audio/m4a`, `audio/x-m4a`, `audio/aac`, `audio/mpeg`, `audio/wav`, `audio/x-wav`), up to 400 MB | the Lecture, `202`, `queued`. `recorded_at` (with an offset; `Z` is safest in a query) is when the recording started, default now; `course` and `title` are optional (no `course`: filed by the calendar). `400` empty, bad `course` or no offset; `413` too big; `415` another type; `503` no transcription on this server. |
| `POST /v1/lectures` | JSON `{"photos": ["p_…"], "files": ["f_…"], "text": "…", "course": 2, "title": "…", "recorded_at": "…"}`, photos (up to 10, from `POST /v1/photos`), files (from `POST /v1/files`, which become its slides and move to its course) or text needed | the Lecture, `202`. `400` unknown photo or file. |
| `GET /v1/lectures/{id}?transcript=true&plain=true` | | the Lecture. `404` unknown. `plain=true`: `notes` for reading in the app (below, Notebook). |
| `PATCH /v1/lectures/{id}` | any of `title`, `course` (null: unfiled), `notes` | the Lecture. New notes keep the old ones for one undo, on the server. |
| `DELETE /v1/lectures/{id}` | | `{"ok": true}`, the recording too (the user deleting from the app: immediate) |
| `POST /v1/lectures/{id}/retry` | | the Lecture, `202`, `queued` again. `400` unless it `failed`. |

Course: `{"id": 2, "name": "macroeconomics", "lectures": 5, "files": 3, "last_lecture": "2026-10-21T08:02:00+02:00" or
null, "next_exam": {"date": "2026-11-10T09:00:00+01:00", "title": "Macroeconomics exam"} or null, "chat": "c_…" or null,
"notebook": {"topics": 11, "questions": 65, "proposals": 1, "writing": false} or null}`.
`files` counts its files (since 2026-10-21). Since 2026-12-03 it has `"sheets": [File]`: its summaries and formula
sheets (File's `sheet`), the shortest first, for the Sheets on the Study page and the course's page (the app keeps them
for offline). `notebook` is null until the course's notebook is started (below);
`topics` counts the written ones, `proposals` the pending ones, `writing` is true while one is applied.
Since 2026-10-31 it also has `"mastery": [{"id": "t_…", "title": "…", "known": 4, "learning": 2, "unseen": 3}]`, a
row per written topic in the notebook's order: its multiple-choice questions and flashcards last answered right
(`known`), wrong or blank (`learning`), never (`unseen`), from every practice exam, mock and quiz. The app draws a dot
per topic from it.
Since 2026-11-07 (spaced repetition, Practice exams below) `known` and `learning` follow the schedule: `known` is not
due today and not missed last time, `learning` the rest of those answered (due, or missed); each row adds `due` (due
today) and `retention` (0–1, how much of the topic is likely recalled now; never answered counts 0). The notebook
also has the course's `due`, `new`, `next_due` and `before_exam`, as on the bank.
`chat` is null until the course has a chat; then the app opens it, else asks for one with the POST above.
Since 2026-10-31 `next_exam` also has `"from": "calendar" | "course"` and `all_day`: without an exam in the Exam
calendar, it's the earliest coming exam or mid-term from the course's dates (below), titled "<course> <what>", with
`all_day` true (at local midnight) when the course gives no time.

### Course dates

What the course's Moodle page and files say is coming (since 2026-10-22 on the server; in the API since 2026-10-31):
exams, mid-terms, sign-up deadlines, read by Professor and editable by the user.

Professor reads them again when the Moodle page changes, when the Introduction is rewritten, and when a new or changed
file looks like it may say when or where an exam is: by its name (exam, appello, avviso, aule, calendario, results…)
or its first 3 pages (exam words, or an exam word and a written date). A lecture's slides aren't read for it. The model
is asked only when what it would read (the page, the files' pages on the exam, the user's name) has changed.

Reminders (since 2026-11-07, `datereminders.py`): a date from today on that isn't an exam or a mid-term (`kind`
`deadline` or `other`: a sign-up opening or closing, a hand-in) becomes a reminder in the reminders store, so Apple
Reminders notifies on its day: "Business law: sign-up closes for the 10 Dec exam", at 09:00 (a deadline's time if
earlier; an `other` at its own time), the details and source in its notes. It follows the date (moved with it,
deleted when the date is gone, hidden, or its `you` is set, as when signed up), never made again once the user ticks or
deletes it, and kept as it is once the day has passed. The dates API still returns every kind; the app's course page
shows exams and mid-terms only.

Date: `{"id": "d_…", "what": "1st mid-term", "kind": "exam" | "mid-term" | "deadline" | "other", "date": "2026-11-12",
"time": "11:00" or null, "end": "13:00" or null, "room": "Aula 5" or null, "you": "Aula 5: surnames A–L" or null,
"details": "…", "source": "Avviso.pdf, p. 1" or "Moodle", "by": "professor" | "esse3" | "you", "differs": null or {"date",
"time", "source"}, "calendar": null or {"state": "in" | "moved" | "missing", "on": "2026-11-10", "event": "…", "plan":
"ep_…-1"}, "past": false}`.
- `you`: what the page sets for the user alone (their room, group, turn, a list with their name), by their name on
  Moodle; nothing about anyone else.
- `by: "esse3"` (since 2026-11-07): read from the university's Esse3 (below): each exam session, and its sign-up
  opening and closing (reminders, above; `you` "Signed up" on both once signed up), `source` "Esse3". A Professor exam on the same day is folded into it (its time, room, details and
  `you` fill what Esse3 doesn't say). Gone from Esse3, gone from here. Edited or deleted like Professor's.
- `by: "you"`: the user's edit or their own; Professor's later reads don't change it. `differs`: Professor has since
  read the same date differently (the app offers "The course now says…"; sending those back takes it).
- `calendar` (exams and mid-terms still to come): `in` when the course has an event that day in the Exam calendar,
  `moved` when its event is on another day within 3 weeks (`on`, `event`), else `missing`. A missing or moved one is
  proposed once (for that date) in the course chat as an events card with a push; `plan` is the proposed item, added on
  Add (Events and plans).

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/study/courses/{id}/dates` | `?archived=true` | `{"course": 5, "items": [Date], "read_at": "…" or null, "reading": false}`, by date, past ones too. `reading`: a read is queued or running. With `archived`, the exams not being taken are in too, `"archived": true` (each endpoint here that answers like GET takes `?archived=true` too). |
| `POST /v1/study/courses/{id}/dates` | `{"what", "kind", "date", "time"?, "end"?, "room"?, "you"?, "details"?}` | `201`, the same as GET plus `"item": "d_…"` |
| `PATCH /v1/study/courses/{id}/dates/{date_id}` | any of those | the same as GET. `404` unknown, `400` no `what` or a bad date |
| `DELETE /v1/study/courses/{id}/dates/{date_id}` | | the same as GET: Professor's stays hidden through new reads, the user's own is deleted |
| `POST /v1/study/courses/{id}/dates/read` | | `202`, the same as GET with `reading` true: read again even when nothing changed |
| `POST /v1/study/courses/{id}/dates/{date_id}/archive` | | Not taking this exam: the same as GET with `archived=true`. `404` unknown |
| `DELETE /v1/study/courses/{id}/dates/{date_id}/archive` | | Brought back: the same as GET with `archived=true`. `404` not archived |

Archived (since 2026-11-07): an exam the user isn't taking leaves the dates everywhere (the course page, the exam plan,
Professor, the reminders), and so do the dates `of` it (an Esse3 session's sign-up opening and closing carry
`"of": "d_…"`, the exam's id). Aide won't sign up for it or push its sign-up. Kept until brought back.

The ready message in the course chat comes from Professor ("Notes from Tuesday's macroeconomics lecture…"); the
model's note before it is hidden from `/v1/history`. A lecture with no course gets the push but no chat message.
Recordings stay on the server until the lecture is deleted; they aren't in the backups (the notes and transcripts
are).

Professor gets `list_courses`, `list_lectures`, `read_lecture`, `search_study` (every word, accents ignored, with
snippets; notes, transcripts and file pages), `list_files`, `read_file` (by page range), `update_notes` (immediate,
keeps the previous version) and `delete_lecture` (queued), plus `list_events` to read the timetable and exams. Its
`study` connector is "Study notes". Aide hands study questions to Professor.

### Exam plan

Since 2026-11-07 (#68, both sides). For each course's next exam or mid-term, how many
hours it still needs and whether the free days before it hold them, worked out with no model call. Read again at most
every 10 min, and at once after a change to the notes, the dates or these settings.

**The target:** the course's next exam or mid-term after today: the Exam calendar's (`from: "calendar"`), else the
course's dates (`"course"`), else the likely date the user gave (`"expected"`). `fallback`: the next one of the same
kind, and whether the hours would fit by then. A course with none is in `undated`, not planned.

**Passed courses** (since 2026-12-03) aren't planned: those Esse3's transcript has passed, and those the user marked
passed before it's recorded (`passed` on the course, or Professor's `course_passed`). They're in `passed`:
`[{"course": 4, "name": "business law", "grade": "21" or null, "on": "2026-12-03", "from": "user" or "esse3"}]`.
Study now, study plans and tomorrow's plan follow, since they read the plan's targets; marking one passed archives
its study plan. `GET /v1/study` gives a passed course `"passed": {"grade", "on", "from"}` and `next_exam: null`; the
app leaves it out of practice rounds, Review and the plans, and lists it last with "Passed · 28".

**The work,** per written notebook topic (only the topics a mid-term covers, when the user picked them):
- learn: its words at 60 a minute, less the larger of its lesson's progress and the share of its questions and cards
  last answered right;
- practise: each flashcard ×3 rounds, each checked question, each exercise in its set, less those last answered right;
- mocks (per target): 3 for an exam, 2 for a mid-term, less the mocks already taken, each the exam's length (from the
  Introduction, else a mock's, else 90 min) ×1.5 for taking and going through it;
- review: 15% of the whole course's learn and practise, at least an hour.
While lectures remain before the date, learn, practise and review are stretched by (held + left) / held (`stretch`).
- the credits (since 2026-11-11) are only a ceiling: 25 h of work a credit (Esse3's transcript, else the
  Introduction), less the course's lectures (UniTo's timetable, read once a day, else the study calendar's; held and
  to come), is the most own study the course takes; for a mid-term with topics picked, its share by words; less
  what's done (the larger of the notes' work done and the focus time since the first lecture). When the notes count
  more (something's off with them), every phase is cut down in proportion (`applied`): `by_credits`.
The paces are the user's own once the Study page's answers show 20 of a kind (gaps of 5 s to 10 min between answers in
a run; `assumptions`, with `learnt`).

**The days:** from today (from now, less what's been studied today in focus sessions) to the day before the date: the
time between waking + 1 h and the next wake − 8h30 (Bedtime's wake times; 08:30–22:30 without), less every timed
calendar event with 15 min around it (not "Study: …", "Practice: …" or "Review: …" sessions or the user's study blocks: those are study), at most
the day's cap: `term_cap_min` until the last lecture of a course with an exam ahead, `season_cap_min` from the day after.
The days before `study_from` (since 2026-12-30: the day the user says they start studying; null once it's here) have
no study time, so nothing is planned, asked about in the evening or proposed for them; Professor sets it with
`study_starts` ("I'm starting on the 5th").
Targets take their days in date order; each spreads its hours as evenly as the days allow, and its phases are laid
backwards from the date (review last, then mocks, practise, learn): a target that doesn't fit is short of learning.

**A course with its own study plan** (Study plans below, for the same exam; since 2026-12-30) follows it instead: what's
left of each item is its work, each on the item's own day, so the days, the evening's question, the week's sessions
and the day's objective are what the study plan says. A late item, or one that doesn't fit its day's room, goes on to
the next days in order. The exam day's own items aren't counted. `need_min`, `phases` and `mocks` are the study plan's,
`stretch` is 1, `by_credits` and `moved` are null, and the target has `"plan": {"id": "sp_…", "notes_min": 2453}`
(what the notes alone would count; `plan` is null without a study plan; `history` stays the notes' count). Each of its
`days`, and each `today` block, then has `"doing": "Rounds 1–6, Mix 1 and review the weakest topics"`.

`status`: `fits`, `tight` (over 85% of the free time before it), `short` (`short_min` more than the free time), `empty`
(no written notes to count from).

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/study/plan` | `?fresh=true` to work it out now | Plan |
| `PUT /v1/study/plan/courses/{id}` | `{"expected": "2027-01-20" or null}` and/or `{"key": "<target key>", "topics": ["t_…"] or null}` and/or `{"passed": {"grade": "21"} or true or null}` | Plan. `422`: a date not after today, an unknown topic, topics without `key`. `404` unknown course |
| `GET /v1/study/settings` | | `{"term_cap_min": 120, "season_cap_min": 240, "day_plan": true, "day_plan_at": "21:00", "study_from": null}` |
| `PATCH /v1/study/settings` | any of them: the caps 15–600; `day_plan` true or false, `day_plan_at` "HH:MM" (since 2026-11-25, tomorrow's plan below); `study_from` "YYYY-MM-DD" or null (since 2026-12-30) | the same. `422` out of range or unknown |

Plan: `{"computed_at": "…+01:00", "today": [Block], "targets": [Target], "undated": [{"course": 7, "name": "…"}], "passed": [Passed],
"settings": {"term_cap_min", "season_cap_min", "day_plan", "day_plan_at", "study_from"}, "season_from": "2026-12-20" or null, "assumptions": {"read_wpm",
"card_min", "question_min", "exercise_min": {"value": 1.5, "learnt": false, "answers": 4}, "runs": 3, "card_rounds": 3,
"mock_factor": 1.5, "review_share": 0.15}}`.

Block (today's study, in date order of the targets): `{"course": 5, "name": "macroeconomics", "phase": "learn" |
"practise" | "mocks" | "review", "minutes": 45, "topic": {"id": "t_…", "title": "…"} or null}`.

Target: `{"course": 5, "name": "macroeconomics", "what": "written exam", "kind": "exam" | "mid-term", "date":
"2027-01-20", "time": "09:00" or null, "from": "calendar" | "course" | "expected", "date_id": "d_…" or null, "key":
"d_…" (or "5@2027-01-20": what `PUT` takes with `topics`), "topics_chosen": ["t_…"] or null, "days_left": 74,
"fallback": {"date", "what", "fits": true} or null, "need_min": 1840, "free_min": 9600, "planned_min": 1840,
"short_min": 0, "status": "fits", "phases": [{"phase": "learn", "minutes": 620, "planned": 620, "from": "2026-11-07",
"to": "2026-12-30"}], "days": [{"date": "2026-11-07", "minutes": 25, "phases": {"learn": 25}}], "topics": [{"id":
"t_…", "title": "…", "words": 2100, "cards": 8, "questions": 6, "exercises": 3, "known": 5, "items": 17, "lesson":
null | "3/7" | "done" | "writing", "learn_min": 30, "practise_min": 44}], "mocks": {"count": 3, "taken": 1,
"minutes_each": 120}, "lectures_held": 9, "lectures_left": 3, "stretch": 1.33, "studied_week_min": 150, "by_credits": null or {"credits": 12, "from": "esse3" | "notes",
"total_min": 18000, "lectures_min": 4860, "own_min": 13140, "share": 1.0, "studied_min": 0, "left_min": 13140,
"notes_min": 2453, "applied": false}, "warnings":
["Short by 6 h before the written exam on Wed 20 Jan. The February exam on 17 Feb would fit."], "history": [{"date":
"2026-11-07", "need_min": 1840}], "moved": null or {"since": "2026-10-31", "minutes": 240, "topics": 2, "lectures": 2}}`.
- `warnings`: short (and whether the fallback fits), another target within 7 days before it, no past exams (the mocks
  are Professor's own), the notes above the credits' ceiling (cut down to it), 3 or more lectures since the notes last changed, a date that's only the user's guess.
- `history`: the day's need for this date, one a day for 90 days; `moved`: against a week ago (more topics written,
  more lectures held).

Professor's `study_plan` (a course, or all) reads it as text; the objectives planner gets it with each plan of
Professor's.

**The day as objectives** (since 2026-11-07): each day plan of Professor's (Objectives) starts with one objective per
course the plan gives time that day, "Study Macroeconomics for 1h30", with the phases, the exam and today's topics in
`why`, and a `focus` measure in minutes (`unit: "min"`, the target the day's minutes; see Objectives). Proposed and
started like the rest; a replan makes a waiting one again with the plan's numbers then; one the user took or dropped
isn't made twice. The model is told not to propose study time for those courses.

**The week as review sessions** (since 2026-11-07): the plan's next 7 days placed in the free time as sessions named
by what the day's block is mostly for (since 2026-11-26): "Study: <course>" for the learn phase, "Practice: <course>"
for practice and mocks, "Review: <course>" for review (`kind` study, practice or review), proposed on the week card (Events and plans: an `events` attachment, added only on Add, each through Review
sessions with its topics). A course's day is one sitting in the first free stretch that holds it (starts on the quarter
hour), else pieces of whole quarter hours, at least 30 min, around the events, 15 min between two; a review session already in the calendar
for the course that day comes off its minutes and its time. Topics run on across the days (learning in order, practice
where most is left, the review the weakest), so the days don't repeat; mock days have none. `notes`: "From the exam
plan, before the written exam on Wed 20 Jan: learn 30 min, practise 15 min.\nTopics: …". With the course's own
study plan (since 2026-12-30) a session says what its part of the day is: "From your study plan, before the written exam
on Wed 20 Jan: Rounds 1–4.", and once added its review session has it as `doing`.
- Each Sunday from 17:00 (once a week) the coming Monday–Sunday is proposed by Professor in Aide's home chat (`by:
  "professor"`; until 2026-12-09 its own "Study week" chat), with a `message` push "Professor · Study week". Nothing
  when the plan has no study in those days.
- Professor's `propose_study_week` (`start`: the first day, today by default) does the same in the chat it's asked in
  ("plan my week").

Tomorrow's plan (since 2026-11-25, #84; `day_plan`, `day_plan_at`): each evening at `day_plan_at`, when the exam plan
has study for the next day, Aide writes in its home chat (until 2026-12-09 its own "Tomorrow" chat, left as it is),
with a `message` push "Aide · Tomorrow" whose body
is the question, "Anything else tomorrow besides 4.5 h of study?". The message opens with the same question, then the
next day's timed events, the reminders due and the study the plan wants. The answer is a normal Aide turn (from the question until
the plan is proposed, the router doesn't hand the home chat's messages to a specialist): `plan_tomorrow` places what the user said first (at its time, or
in the free time of the morning, afternoon or evening), the exam plan's review sessions around it and the calendar,
and proposes the whole day as one `events` card (the user's things in the default calendar, the study in the study
calendar; nothing added until Add). No answer 90 minutes after the question: the review sessions around the calendar
alone, on a card in the same chat, with a `message` push of its own ("Tomorrow's plan is ready: 3 study blocks. Tap Add
to put it in your calendar."). "Plan my day tomorrow" to Aide or Secretary does the same. The evening digest pushes by
itself again (2026-11-30: from 2026-11-26 the question rode on the digest's push, titled "Tomorrow · …" with the
greeting as the body, and went unseen). A newer plan for the same day (an answer after the fallback card, or a second
"plan my day") marks what's still `proposed` on the older card `dropped`, so only one can be added; a thing the user
says that lands on study already added is placed anyway, and the agent says it clashes.

### Study now

Since 2026-11-29 (`studynow.py`, both sides): one round of study, about 25 minutes, ready to start with one tap (a lesson is done whole, so
a round with one takes as long as the lesson: `minutes` says). It's
put together from the exam plan, the spaced-repetition schedule and the lessons on every ask, with no model call and
nothing stored.

The course: the one asked for, else the first exam plan target with time still needed and written notes (the nearest
exam), else the course with the most written topics. The steps, in order:
1. `review` "Warm up": what's due today (only what's due, no new ones), about a fifth of the round, at least 5 when
   that many are due. Start it as the Due today deck with `"new": false, "limit": count`.
2. The main part, the plan's next step for the course: `lesson` of the first topic with learning left (with no exam
   ahead, the Learn path's `next`; the lesson is asked for here if it isn't written, so it may be `building`), else
   `practice` on the topic with the most practice left ("Practise …"), else `mocks` while mocks are left, else
   `practice` on the weakest topic ("Review …"): since 2026-12-30 the one that lost the most points in the rounds and
   papers of the last three weeks since it was last gone over, then the one with the smallest share of its questions
   and cards known (a study plan's "Review the weakest topics" takes the first two).
3. After a lesson, `practice` "Recall …" on its topic: a few questions and flashcards.
Each ask also has the next two lessons written ahead (as finishing a lesson does).

In the exam's last 7 days (`days_left` ≤ 7) spaced repetition's gaps don't fit, so there's no warm-up of what's due.
Instead the day's first round starts with `practice` "Recap …": up to 2 questions and 2 flashcards a topic, on the
exam's topics whose lessons were finished on the last day before today that had any; once any of them is answered
today it's gone. On the last day (`days_left` ≤ 1) the main part is a mock while mocks are left, then the weakest
topic, never a new lesson or practice.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/study/now` | `?course=5` (optional), `?minutes=25` (10–120) | Round. `409` no notes to study yet (`detail` says so); `404` unknown course; `400` minutes out of range |

Round: `{"course": 5, "name": "macroeconomics", "exam": {"what": "2nd mid-term", "kind": "mid-term", "date":
"2026-12-03", "days_left": 4, "need_min": 1812, "status": "short"} or null, "plan": {…} or null, "minutes": 27, "steps": [Step]}`.

Step, by `kind`, each with `"title"`, `"detail"` (a line to show under it) and `"minutes"`:
- `review`: `{"count": 6}`: the Due today deck, `new` false, `limit` count.
- `lesson`: `{"topic": {"id": "t_…", "title": "…"}, "lesson": Lesson brief or null}`: open the topic's lesson (`POST
  /v1/topics/{id}/lesson` gives it, `202` while it's written).
- `practice`: `{"topics": [{"id": "t_…", "title": "…"}], "count": 4, "cards": 8}`: a study session (`POST /v1/quizzes`
  `kind` study) on those topics with `count` questions and `cards` flashcards.
- `mocks`: a mock exam (Mock exams); `detail` says how many are done. When the study plan names the paper (since
  2026-12-30), `title` is the paper's, `minutes` its own length, and the step has `"mock": {"id": "m_…", "title":
  "Round 3: …"}`: the one to open.

With a study plan (below) the main part is the plan's first item not done, whatever its day, and the step has
`"plan_item": "i3"`; a late one's `detail` ends "· from Sunday". The round then has `"plan": {"id": "sp_…", "done": 3,
"of": 17, "late": 1}` (null without one).

### Study plans

Since 2026-11-29 (`studyplans.py`, both sides): a course's own plan for its next exam or mid-term, day by day, which
Study now follows. One active per course; a new one archives the one before, and so does its exam passing. Made from
the exam plan's topics (in the Learn path's order, spread over the days from today by how long each is, the last day
before the exam for mocks and a review of the weakest topics, a short review the morning of the exam), or laid out
by Professor from what the user says (`make_study_plan`, `change_study_plan`). The exam plan follows it (above).

Nothing needs ticking: a `learn` item is done when its topic's lesson is finished; the practice and mock exams
finished since the plan was made fill the `mocks` items in order (since 2026-12-30 an item can name its papers: each
is done when that paper is, and only what no item names fills the ones that just count); a `review` is done once
`count` questions and flashcards were answered on the course (on its topics, if any) from its day on, a mock's answers
left out. The user can tick an item by hand either way (`by_hand`), or give it back to what was done. A day missed
isn't lost: items keep their day and show `late`; catching up spreads what's left to learn over today and the learning
days left, in order; with nothing left to learn, the named papers not taken, over today and the days that have papers.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/study/plans` | `?course=5` (optional) | `{"plans": [Plan]}`, the nearest exam first |
| `POST /v1/study/plans` | `{"course": 5, "mocks": 6}` (`mocks` optional: on the mock day, else 4), or `{"course": 5, "days": [{"day": "2026-11-30", "learn": ["Shares"], "mocks": 2, "review": [] or true or ["…"]}]}` (topics by id or title; `review` true: the weakest). Since 2026-12-30 a day also takes `"exams": ["Round 1", "m_…"]`, the practice exams of that day by id, title, or the part of it that says which, and `"review_minutes": 60` (5–600) | `201` Plan. `400` `exams` not a list. `409` no exam ahead, no notes, a day after the exam, or no single topic or practice exam by a name (`detail`) |
| `PUT /v1/study/plans/{id}/items/{key}` | `{"done": true}` (`false`, or `null`: back to what was done) | Plan. `404` unknown item |
| `POST /v1/study/plans/{id}/catch-up` | – | Plan |
| `DELETE /v1/study/plans/{id}` | – | `{"ok": true}` |

Plan:
```json
{"id": "sp_3f9a1c2b4d5e", "course": 4, "name": "Business law", "what": "2nd mid-term", "exam_date": "2026-12-03",
 "days_left": 4, "today": "2026-11-29", "created_at": "…", "done": 3, "of": 17, "late": 1, "next": "i4",
 "items": [Item], "days": [{"date": "2026-11-29", "minutes": 95, "done": false, "items": [Item]}]}
```
`days[].minutes` is what's left that day. Item, by `kind`, each with `"key"`, `"day"`, `"title"`, `"detail"`,
`"minutes"`, `"left_min"` (what's left of it, since 2026-12-30), `"done"`, `"by_hand"`, `"late"`:
- `learn`: `{"topic": {"id": "t_…", "title": "…"}}`: the topic's lesson, then a recall.
- `mocks`: `{"count": 8, "taken": 2, "minutes_each": 60}`; `minutes` has going through each one's mistakes too (×1.5,
  since 2026-12-30). With named papers also `"exams": [{"id": "m_…", "title": "Round 1: …", "length": 20 or null,
  "minutes": 30, "taken": false}]`, and the `title` names them ("Rounds 1–6 and Mix 1").
- `review`: `{"topics": [{"id", "title"}] (empty: the weakest), "count": 15, "answered": 4}`.

### Study files

PDFs: slides, handouts, the professor's notes (since 2026-10-21). A file belongs to a course (or none). Attached to a
lecture, it's that lecture's slides: the notes are written with them (their text and their most visual pages as
images), and a lecture that already has notes gets them rewritten (the old ones kept for one undo; the chat message
says "I rewrote the notes…"). A file not attached to a lecture is course material, which Professor searches page by
page and cites ("p. 34"). Files come from the app (`source` `upload`), Moodle (`moodle`, below), the course folders on
the user's Mac (`folder`, since 2026-11-11, #73: see "Course folders" below), or were sent
in a chat that isn't a course's (`chat`, since 2026-11-09: unfiled, and left out of `GET /v1/files` with no `course`
or `lecture` and of the vault until they're given a course with `PATCH`). A Moodle file put
up within 36 hours of a lecture of its course is attached to it by itself (at most 3 per lecture).

File object:
```json
{"id": "f_3f9a1c2b4d5e", "course": 2, "lecture": "l_…" or null, "name": "Week 3 slides.pdf", "section": "",
 "size": 2481920, "pages": 42, "scanned": false, "source": "upload", "sha256": "9f2c…", "sheet": false,
 "added_at": "2026-10-21T12:00:00+02:00"}
```
- `sha256` (since 2026-11-11): the PDF's SHA-256, hex, to tell a file already sent.
- `sheet` (since 2026-12-03): a summary or formula sheet, one of the course's Sheets. Guessed from the name (a
  formulario, a cheat or formula sheet, a study guide, a riassunto, "… in two pages", "… 3 pages", "… explained") for
  course material not a lecture's, until the user says (`PATCH`).
- `scanned`: no text layer (a scan). The server reads each of its pages once with the model, from the page's
  image (pages with no text in other files too), in the background; from then on they're searched and read as text.
  A lecture still sees its pages as images.
- `section`: where it was on Moodle ("Week 3"), else empty.

| Endpoint | Body | Response |
|---|---|---|
| `POST /v1/files?course=2&lecture=l_…&name=Week%203%20slides.pdf` | the PDF as the raw body, `Content-Type: application/pdf`, up to 100 MB | the File, `201`. `lecture` makes it the lecture's slides (and takes the lecture's course when `course` is left out). `conversation_id` (since 2026-11-09, without `course` or `lecture`): it's for a message in that chat (`POST /v1/chat`'s `files`): a course chat's PDF is that course's material, any other chat's is `source` `chat`; `404` unknown chat. `name` gets `.pdf` if missing. `400` empty, not a PDF, bad `course`; `404` unknown lecture; `413` too big; `415` another type. |
| `POST /v1/files?course=2&name=…&from=folder` | as above (since 2026-11-11) | A file from a course folder on the Mac. When the course already has it (the same bytes, or the same slides exported again: as many pages, nearly all alike) nothing is added: the File it already is, with `"duplicate": true`, `200`. Else the new File with `source` `folder`, `201`. `400` for another `from`. |
| `GET /v1/files?course=2&lecture=l_…` | both optional | `{"files": [File]}`, by section, then name |
| `GET /v1/files/{id}` | | the File. `404` unknown. |
| `GET /v1/files/{id}/pdf` | | the PDF itself |
| `GET /v1/files/{id}/pages/{n}` | | page `n` (from 1) drawn as a JPEG: a figure in the notes. `404` unknown file or no such page. |
| `PATCH /v1/files/{id}` | any of `name`, `course` (null: unfiled), `lecture` (null: course material again), `sheet` (true or false: in the course's Sheets or not; null: guessed from the name again; since 2026-12-03) | the File. Attaching it to a lecture rewrites that lecture's notes. |
| `DELETE /v1/files/{id}` | | `{"ok": true}` (immediate). The lecture's notes stay as they are. |

Deleting a lecture keeps its files, as course material. Files are in the backups (`~/aide-backups/files`).

**Course folders** (since 2026-11-11, #73; the Mac app, nothing new on the server but `from=folder`): the user keeps
a folder per course on the Mac (`…/first semester/macroeconomics/`). The Mac app maps each to a course (by name,
changeable in Settings → This Mac), sends each PDF in it (subfolders too) with `from=folder` once, remembering the
answer by the file's SHA-256, and copies the course's Moodle files (`source` `moodle`) that aren't in the folder
already (as a duplicate's answer says) into its `moodle/` subfolder, which it never sends back.

### Moodle

The university's Moodle (`AIDE_MOODLE_URL`, UniTo's `https://elearning.unito.it/sme`), since 2026-10-21: the
server keeps the PDFs of the user's current courses in the study files, every 4 hours and on demand.

**Logging in** goes through the university's single sign-on, in a browser sheet, so the password never reaches
the app or the server. It's the flow of Moodle's own app:
1. `POST /v1/moodle/login` gives `{"url": "https://…/admin/tool/mobile/launch.php?…", "scheme": "moodlemobile"}`.
2. The app opens `url` in an `ASWebAuthenticationSession` with callback scheme `scheme`. The user logs in; Moodle
   ends on an address starting `moodlemobile://token=`.
3. The app sends that whole address to `POST /v1/moodle/connect` `{"url": "moodlemobile://token=…"}`. The server
   checks it was signed for its login (each `login` is good once, for 15 minutes), keeps the token and syncs.

**Courses.** Each current Moodle course (from a month before it starts to a month after it ends) is matched to an
Aide course (Study): by itself when exactly one Aide course's name is in the Moodle course's name, else by the user.
Only matched courses are synced. A file the user deletes in Aide isn't downloaded again. When a sync brings at
most 3 new files for a course and one went up within 36 hours of a lecture, it becomes that lecture's slides and
the notes are written again.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/moodle` | | `{"enabled": true, "site": "https://elearning.unito.it/sme", "connected": true, "user": "Marco Rossi", "last_sync": "2026-10-21T14:00:00+02:00" or null, "error": null or "the Moodle login has expired", "courses": [MoodleCourse]}`; `{"enabled": false}` without `AIDE_MOODLE_URL`. Not connected: `user` null, `courses` empty. |
| `POST /v1/moodle/login` | | `{"url", "scheme"}`, above. `503` not set up. |
| `POST /v1/moodle/connect` | `{"url": "moodlemobile://token=…"}` | `GET /v1/moodle`'s object. `400` not this server's login (or too old): log in again; `502` Moodle didn't take the token. |
| `POST /v1/moodle/sync` | | `202`, `GET /v1/moodle`'s object; the sync runs in the background (poll `GET`, `last_sync` changes). `409` not connected. |
| `PATCH /v1/moodle/courses/{id}` | `{"course": 2}` (an Aide course id; null: don't sync it) | the MoodleCourse. The user's choice is kept over the automatic one. `404` unknown. |
| `DELETE /v1/moodle` | | `GET /v1/moodle`'s object, logged out. The files stay. |

MoodleCourse: `{"id": 101, "name": "Macroeconomics 2026/27", "course": 2 or null, "matched": "auto" | "user" | null,
"files": 12}`. New files are pushed (`moodle`); an expired login is pushed once (`moodle` with `login: true`) and shows
as `error`: log in again.

### Passwords

Logins the user saves in the app (Settings → Passwords) for the server's own code to use, since 2026-11-07: the first
is the UniTo login, so Esse3 can be read without logging in again. Never the model's: no tool, prompt, memory or
activity line holds a username or password.

**Write-only.** No response ever holds a password; the username shows only in `GET` and on the entry a write returns.
Errors name the field, never the value. **Sites are fixed** when an entry is added (a registrable domain each, up to 5:
`unito.it`, not `my.unito.it` or an IP); the server gives a password out only for an https address on one of them. To
use it elsewhere, delete it and add it again. Every add, change and delete is in the activity feed (`kind:
"passwords"`, the name only) and pushed (`passwords`, an alert opening `aide://settings/passwords`), so a change the user
didn't make shows at once. At most 10 changes an hour (`429`). The app sends a password only over an https server URL
and asks Face ID or the passcode first.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/passwords` | | `{"enabled": true, "locked": false, "entries": [Password]}`. `enabled` false: no key on the server (README, "Passwords"); `locked` true: there are saved passwords but the server's key isn't theirs (entries empty). |
| `POST /v1/passwords` | `{"name": "UniTo", "sites": ["unito.it"], "username": "…", "password": "…"}` (name ≤ 60, username ≤ 256, password ≤ 1024) | `201`, the Password. `400` a bad field or site; `503` off or locked. |
| `PATCH /v1/passwords/{id}` | any of `{"name", "username", "password"}`; `sites` is refused (`400`) | the Password. A new password sets `status` back to `ok`. `404` unknown. |
| `DELETE /v1/passwords/{id}` | | `{"ok": true}`. |

Password: `{"id": "pw_3f…", "name": "UniTo", "sites": ["unito.it"], "username": "mario.rossi@edu.unito.it", "status":
"ok", "used_at": "2026-11-07T09:00:00+00:00" or null, "used_by": "the Esse3 reader" or null, "updated_at": "…"}`.
`status`: `ok`; `wrong` (the site said the password is wrong: not tried again until it's changed, so the account isn't
locked); `needs_you` (the site asked for something Aide can't do, like a second factor or a new password: log in once
yourself); `unreadable` (the stored copy can't be decrypted: add it again).

### Esse3

The university's student records (Esse3, `https://esse3.unito.it`), since 2026-11-07, read by the server with the UniTo
login saved in Passwords (no browser; `esse3.py`, `unito.py`; the fast model only reads a page the parser finds
nothing on). Four times a day, when a UniTo password is
saved or changed, and on `POST /v1/esse3/read`. Without a UniTo password it does nothing. It signs up for an exam
session or cancels one only on the user's tap (Signing up, below).

It reads three pages: the exam sessions open to the user (Appelli: each course's sessions, the sign-up window, the
teachers), what they're signed up for (Bacheca prenotazioni) and the transcript (Libretto). The sessions become course
dates (`by: "esse3"`, Course dates above) on the Aide course they belong to: by the course code in the matched Moodle
course's name (SEM0251), else by name as Moodle's courses are matched. When a session's sign-up is open and the user
isn't signed up, it goes in Professor's activity and is pushed once (`esse3`), unless the reminder for its opening was
made (the push is for a sign-up already open when first read).

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/esse3` | | Esse3, below. Never read: `exams` and `transcript` empty, `read_at` null. |
| `POST /v1/esse3/read` | | Esse3, after reading (~5–15 s) unless a read finished in the last 10 min. `503` the reader isn't on. |
| `POST /v1/esse3/exams/{date_id}/signup` | | Sign me up: `{"signup": Signup}`, `202` while Aide's browser is on Esse3 (`busy` set; since 2026-11-07, #75), `200` when settled (not open yet: kept as wanted). `404` not an Esse3 session, `409` `{"error": "…", "kind"}` it couldn't start, `503` the reader isn't on |
| `DELETE /v1/esse3/exams/{date_id}/signup` | | Cancel: the same. |

Signing up (since 2026-11-07; a browser errand since #75). `date_id` is the session's exam course date
(`by: "esse3"`, `kind: "exam"`); the tap in the app, after its own confirmation, is the confirmation. Sign-up open:
the server logs in itself and hands the login to Aide's browser as cookies (the password never reaches the model),
and an errand (Browser errands, "Esse3 errands") opens the session's booking page and clicks Prenota and a Conferma
if asked, guarded in code to this session. The answer is `202` with `busy` "signing up", `errand_id` and `step`; it
takes a minute or two. However it ends, the server reads the bookings page itself to decide, then pushes "Signed up:
Maths for economics II" or "Couldn't sign you up" with the reason (`esse3`), the reason kept in `error`. Never tried
again by itself. When the errand stops on something only the user can do (a questionnaire, a prerequisite), `error`
says so and `errand_id` stays set while the errand waits (30 min): the app's Take over opens its live view. Not open
yet: the session is kept as wanted (`auto`), and once its sign-up opens (reads every 15 min from its opening day) the
same errand runs, with the same pushes ("as soon as the sign-up opened"). Cancel: the same errand on the bookings page
while its window is open (`busy` "cancelling"); for a session not signed up for, it drops the wish and stops an errand
still signing up. Each one is in Professor's activity. `409` kinds: `closed`, `login`, `page` (no browser on the
server). The exam's course date says it in `you` ("Signed up on Esse3", "Aide signs you up when sign-up opens
(15 Dec)").

Asked for in a chat, it's one message there: "Signing you up for …" with the errand's card (`errands`), whose text
becomes the result where it stands (since 2026-12-28; the same `id` in the history). Only when the chat has gone on
meanwhile is the result a message of its own. `POST /v1/confirm` answers with that first message's words, and the
history has them once.

Signup: `{"state": "open" | "soon" | "closed" | "booked", "opens": "2026-12-15" or null, "closes": "…" or null,
"auto": false (signed up for when it opens), "busy": null or "signing up" | "cancelling" (while the errand works),
"error": null or "…" (null while busy), "can_cancel": true, "errand_id": 412 or null (the errand, while it's open or
waits for the user: Watch or Take over through its live view), "step": null or "Opening the booking page" (its
latest line, or while it waits, what it needs), "instead": null or "2027-01-14" (since 2026-11-12: not booked while
a later sitting of the course is booked or wanted, so the user takes that one; `error` is then null)}`. On each Esse3 exam's course date (`signup`) and on Exam below.

Esse3: `{"connected": true, "read_at": "2026-11-07T09:00:00+00:00" or null, "error": null or {"kind", "message"},
"exams": [Exam], "transcript": [Course], "credits": {"passed": 21, "total": 180}, "average": 27.86 or null}`.
- `connected`: a UniTo password is saved. `error.kind`: `wrong` or `needs_you` (the login: fix it in Settings →
  Passwords, the entry's `status` says the same), `network` or `waiting` (UniTo didn't answer; tried again in 6 h),
  `page` (Esse3 answered with a page Aide can't read). What was read last stays.
- `average`: weighted by credits, over passed courses with a numeric grade (30L counts 30).

Exam: `{"id": "d_e3…" (its course date), "course": "MATHEMATICS FOR ECONOMICS II", "code": "SEM0251" or null, "course_id": 3 or null (the Aide
course), "day": "2026-12-04", "time": "09:30" or null, "opens": "2026-11-04", "closes": "2026-11-27", "open": true
(sign-up open now), "booked": false, "teachers": "…", "signup": Signup}`.

Course: `{"code": "SEM0251", "name": "MATHEMATICS FOR ECONOMICS II", "year": 2, "credits": 9, "status": "passed" |
"attended" | "planned", "grade": "28" or "30L" or null, "passed_on": "2026-01-30" or null, "attended": "2025/2026" or
null, "course_id": 3 or null}`.

### Obsidian vault

The server keeps an Obsidian vault of the notes and files (since 2026-10-21), served over WebDAV, which Obsidian's
Remotely Save plugin syncs to the phone and the Mac (README, "Obsidian"). Everything Aide writes is under `Aide/` in
the vault, a folder per course:
- with a notebook (below): `00 Introduction.md` (the exam, how to prepare, the topics, practice, lectures and files),
  a page per topic (`01 The IS-LM model.md`), `Formulas.md` (every topic's formulas), `Exercises/` (a topic's
  solved exercises, `01 The IS-LM model.md`), `Cards/` with each topic's flashcards for the Spaced Repetition plugin and
  `Images/` with the slides the topics show as figures;
  otherwise an index page named after the course (lectures, files, the next exam);
- `Sources/` with a page per lecture (`2026-10-21 The IS-LM model.md`: properties, the notes, "Expanded:" the
  topics it went into, the transcript folded), and `Files/` with the PDFs.

A page the user edits or deletes in Obsidian is theirs from then on: Aide doesn't change it or bring it back.
Except topic pages: the user's edits are read back into the notebook, and Aide's next change builds on them. And
cards files, which Aide only adds new cards to, at the end. It syncs within a minute of a change.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/vault` | | `{"enabled": true, "url": "https://cappa.<tailnet>.ts.net:8443", "user": "aide", "password": "…", "vault": "Uni"}`, what Remotely Save's WebDAV settings need (the vault in Obsidian must be named as `vault` says, since Remotely Save syncs a vault with the folder of its name); or `{"enabled": false}`. `url` may be null when the server doesn't know it. |

### Notebook

A course's notes by topic, since 2026-10-21 (`notebook.py`): an Introduction on the exam and a page per topic, each
with an explanation, key terms, formulas, worked examples, exam-style multiple-choice questions (answers folded) and
flashcards, built from the course's PDFs and lectures. In the vault as above.

**Nothing is written without the user's OK.** Starting a notebook writes the Introduction (from the Moodle course
page and the exam calendar) and proposes the topics; new material for a course with a notebook (a Moodle file, a
lecture's notes) gets a proposal of which topics to expand or add. Each proposal is posted in a Professor chat, with a
push (`message`), and answered there ("yes", "only 1 and 3", "also stress the graphs"), on its card, or through the
endpoints below. The outline goes in the course's chat; since 2026-10-26 each proposal for new material starts a chat
of its own ("Macroeconomics: Lecture Notes: Monetary Policy", `course` set on the conversation row like the course's
chat), with the files as a `files` card and the proposal as a `proposal` card under the message (Chat, attachments).
The message names the files and says how many topics it would expand or add; the items are on the card. A proposal waits until it's answered; applying runs in the background (a few minutes)
and posts the result in the same chat.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/notebook?course=2&plain=true` | | Notebook. `404` no such course. |
| `POST /v1/notebook?course=2` | | `202`, Notebook: the Introduction and the outline proposal are on their way. `409` it already has topics. |
| `POST /v1/notebook/figures?course=2` | | `202`, Notebook: every slide of the course gets one look (once; new files later), then figures go into the topics that miss good ones, from the pages they don't show yet. Nothing is rewritten; the result comes in the course chat. `409` no topics yet. |
| `GET /v1/notebook/formulas?course=2&plain=true` | | `{"course": 2, "body": "markdown"}`: the formula sheet (below). `body` is `""` when no topic has formulas. `404` no such course. |
| `GET /v1/topics/{id}?plain=true` | | Topic with `body` (markdown), `cards_list` `[{"q", "a"}]`, `sources` (`["Week 3 slides, p. 1–2"]`) and `source_files` (since 2026-11-11: `[{"file": File, "pages": [1, 2]}]`, each file once, `[]` pages: all of it; the vault's topic page lists them as `sources`, links to the PDF at the first page). `404`. In `body`, a figure is `![The IS curve shifting right](figure:f_…/12)`: page 12 of that study file, with its caption. |
| `GET /v1/proposals?course=2&status=pending` | | `{"proposals": [Proposal]}`; both optional; `status` `pending` (default) or `all`. |
| `POST /v1/proposals/{id}/apply` | `{"items": [1, 3], "note": "keep it short"}`, both optional (all items) | `202`, the Proposal, `status` `applying`. `400` an item out of range; `409` not pending. |
| `POST /v1/proposals/{id}/decline` | | the Proposal, `declined`. `409` not pending. |

Notebook: `{"course": 2, "started": true, "busy": false, "step": "Writing The IS-LM model, Crowding out" or null,
"exam": "20–35 multiple-choice questions, −0.25 for a wrong answer…" or null, "introduction": "markdown" or null,
"topics": [Topic], "proposals": [Proposal], "writing": Proposal or null, "formulas": 3, "exercises": 2, "mocks": 1}` (`busy`: being written;
`step`: what Professor is doing now, a line to show while `busy` (null otherwise, or right after a restart); pending
proposals only; `writing`: the proposal being applied, with its `progress`; `formulas`, since 2026-10-29: how many
topics have formulas, 0 when there's no formula sheet to show; `exercises`, since 2026-10-29: how many topics have
exercises, below; `mocks`, since 2026-10-29: how many mock exams it has, below).

**Formula sheet** (since 2026-10-29): the Formulas section of every written topic, in the notebook's order, each
under a `## [[Topic title]]` heading (with `plain`, just the title). No model writes it: it's put together on every
read, so it always matches the topics. In the vault it's `Formulas.md` in the course's folder, linked from the
Introduction's Practice list, and like any page Aide writes, it's left alone once the user edits it. To change a
formula, edit the topic.

**`plain=true`** (on the notebook, a topic and a lecture): the notes as the app shows them. LaTeX becomes plain
Unicode ($\pi_{t-1}$ as πₜ₋₁) and `[[links]]` their text. Without it, the markdown is as in the vault.
**`latex=true`** with it (on the notebook's `introduction`, the formula sheet, a topic's `body`, an exercise set and a
lecture's `notes`): a `$$…$$` formula on its own line or lines (in a callout too, a full stop after it allowed) stays
LaTeX, `$$` included, for the app to draw; maths inside a sentence is still Unicode. Flashcards and questions stay
Unicode. **`inline=true`** with both: the maths inside sentences stays LaTeX too, as `\(…\)` (its whitespace made
single spaces), so `$P_{i,t}$ is the price` comes as `\(P_{i,t}\) is the price`; a `$` left in the text is money.

**Progress.** A course's chat has `"course": 2` in the conversation list (`null` on other chats). While a proposal
is applied, `GET /v1/notebook?course=` has it as `writing`, with `"progress": {"done": 4, "total": 11}` (topics
finished, failed ones included; `progress` is null on proposals not being applied). `step` says which topics are
being written ("Writing The IS-LM model, Crowding out"); each topic's slides are looked at for figures as it's
written, so nothing holds up the first. The app polls it every few seconds while the course's chat is open and
`writing` isn't null; when it turns null, the result is in the chat.

Topic: `{"id": "t_…", "course": 2, "position": 1, "title": "The IS-LM model", "summary": "one line" or null,
"written": true, "sections": ["Explanation", "Key terms", …], "questions": 5, "cards": 12, "edited": false,
"updated_at": "…", "builds_on": [{"id": "t_…", "title": "…"}]}` (`edited`: the user changed it in Obsidian).
`builds_on` (since 2026-11-11, #66): the course's topics this one builds on, at most 3, worked out by the cheap model
once the notebook's topics are written and again after each change applied; `[]` when none or not worked out yet.
The vault's topic page lists them as `builds on:` links.

Proposal: `{"id": "p_…", "course": 2, "kind": "outline" | "update", "status": "pending" | "applying" | "applied" |
"declined" | "superseded" | "failed", "items": [{"n": 1, "topic": "t_…" or null (a new topic), "title": "…", "add":
"what it would write", "sources": ["Problem set 2, p. 1"]}], "material": ["Problem set 2"], "result": "Updated The
IS-LM model." or null, "progress": {"done": 4, "total": 11} or null, "conversation_id": "c_…" or null, "created_at":
"…"}`. A new outline supersedes a pending one. `conversation_id`: the chat it was posted in when it has its own
(null: the course's chat); the result of applying it is posted there too.

**Figures** come from a scan (since 2026-10-22): the cheap model looks at every slide once, small, and marks the
ones with a graph, diagram or chart worth showing, whatever their text. A topic's figures are picked from its marked
pages (up to 6 shown to the writer, at most 4 on a page). Files not scanned yet fall back to their pages with the
least text. The scan runs before notes are written, and with `POST /v1/notebook/figures`.

### Exercises

Since 2026-10-29: a set of solved exercises per topic, for practice beyond the topic's questions. Only the course's
own exercises (since 2026-10-29, later the same day: no new ones of Aide's). Writing them, in the background (a few
minutes for a whole notebook):
- the course's files of exercises (by name or Moodle section: problem sets and their solutions, exercise sessions,
  review or example questions, past exams, mock exams) are matched to the topics by the cheap model, once per run,
  a solution's pages with its exercise's topic;
- each topic's set is written by the smart model from its notes, how the exam works (the Introduction's "The exam"
  and "How to prepare") and its exercise pages: every exercise on them, past exams first, copied as it is and solved,
  following the course's own solution where it has one (`solution:` in its heading);
- the other final answers are worked out again by a second, blind solver; where they differ, the smart model fixes
  the solution or says it stands (`checked`).

Writing a topic's set again replaces it; a topic none of the sheets practises has no set (an old one is removed).
`POST` answers `409` when the course has no exercise files at all. The result comes in the course's chat, with a push (`message`). Professor
writes them on request (`write_exercises`) and goes through one in chat (`read_exercises`: the statement first,
the solution once the user has tried).

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/notebook/exercises?course=2` | | `{"course": 2, "sets": [Exercise set without body]}`, in the notebook's order. `404` no such course. |
| `POST /v1/notebook/exercises?course=2` | `{"topics": ["t_…"]}`, optional (every written topic) | `202`, Notebook (`busy`, `step` "Writing exercises 3/11"). `400` a topic not in the course; `409` no topic written yet, or a named one isn't. `404`. |
| `GET /v1/exercises/{id}?plain=true` | | Exercise set with `body` and `sources`. `404`. |

Exercise set: `{"id": "e_…", "course": 2, "topic": {"id": "t_…", "title": "The IS-LM model"}, "count": 8,
"from_material": 8, "new": 0, "checked": true, "updated_at": "…"}` (`new` is 0 on sets written since the change); in full also `"body": "markdown"` and
`"sources": ["Problem set 2, p. 1–3"]` (the exercise pages it drew on). `checked`: the final answers went through the
second solver (false: none has a final result, or the check failed).

Body: one block per exercise, nothing else:
```
**Exercise 1.** (from: Problem set 2, p. 3; solution: Solution problem set 2, p. 4)     or (new), on old sets
The statement, with its data.
> [!success]- Solution
> Step by step…
> **Answer:** ΔY = 200
```
The solution is a folded callout, like a question's answer: closed until tapped. `**Answer:**` is there when the
exercise has a final result. In the vault: `Exercises/01 The IS-LM model.md` in the course's folder (the topic page's
number and name), linked from the topic page's `exercises:` property and the Introduction's Practice list.

### Mock exams

Since 2026-10-29: a paper like the real exam, to take under exam conditions in the app (as a Quiz, below) or on paper
from the vault. Written in the background by the smart model in one go (a few minutes), from how the exam works (the
Introduction), every topic's notes and, when the course has them, its past exams (exercise files named like past
exams, mocks or *esame 2025*), for the style; earlier mocks' questions aren't asked again. It follows the real exam:
its kinds of questions (multiple choice, open questions, exercises), points, time and scoring (when the format isn't
known: 20 multiple-choice and 2 open questions, 60 minutes). The multiple-choice keys are checked blind like a
topic's. The result comes in the course's chat, with a push. Professor writes one on request (`write_mock_exam`) and
sees how they went (`study_progress`).

Past exams (since 2026-10-29): with `past=true` the course's own papers (its past exams and the mock exams it gave
out: exercise files named like *mock*, *esame 2025*, *Example questions*) are copied instead, as they are, one smart
model call each: every question, its words, data, options and points, answered from the paper's own key when it has
one, else worked out; those keys are checked blind and only a key and its explanation can change. Each becomes a Mock
exam with `source` and the paper's own `title` ("Mock exam 2026"), taken like any other. A paper already copied is
left alone. Professor: `write_mock_exam` with `past: true`.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/notebook/mocks?course=2` | | `{"course": 2, "mocks": [Mock exam]}`: the course's own papers first, then the written ones, each oldest first. `404` no such course. |
| `POST /v1/notebook/mocks?course=2` | | `202`, Notebook (`busy`, `step` "Writing a mock exam"). `409` no topic written yet. `404`. |
| `POST /v1/notebook/mocks?course=2&past=true` | | `202`, Notebook (`step` "Copying past exams 1/2"). `409` no topic written yet, or no papers among its files. `404`. |
| `GET /v1/mocks/{id}?plain=true` | | Mock exam with `questions` (no keys) and `body` (the paper, no answers). `404`. |

Mock exam: `{"id": "m_…", "course": 2, "number": 1, "title": "Mock exam 1", "source": null or {"id": "f_…", "name":
"Example Questions Midterm.pdf"} (the course's own paper, copied; numbered apart from the written ones), "minutes": 90 or null, "scoring":
{"right": 1, "wrong": 0, "blank": 0}, "count": 16, "mcq": 15, "open": 1, "points": 30, "created_at": "…", "taken": 2,
"best": 24.5 or null, "last": Quiz without questions or null}` (`scoring`: a multiple-choice answer's points;
`points`: the most the paper scores). On `GET /v1/mocks/{id}` also `"questions": [{"n": 16, "type": "mcq" or "open",
"points": 15 or null (multiple choice: `scoring.right`), "text": "markdown", "options": [{"letter": "A", "text": "…"}]
(empty for open ones)}]` and `"body"`. Taking it: `POST /v1/quizzes` with `mock` (Practice exams, below).

Practice rounds (since 2026-12-01): a mock exam on a few topics only, written when Professor's `write_mock_exam` is
given `topics` (a few chapters at a time, then a mix of those done so far): `count` multiple-choice questions, each a
short case with four options (whatever the real exam has) and a `hint`; its `title` is the round's name ("Round 1:
Incorporation, shares, bonds"). Otherwise a Mock exam like any other. Started, a round opens with up to 10 questions
from the course's rounds finished in the last 48 hours whose last answer was wrong and is at least 10 minutes old,
most missed first, each `"redo": true` (since 2026-12-01): answered and recorded like the rest, left out of the
round's score, 2 more minutes each on the clock. The app asks a question answered wrong (shown as it goes) again four
pages on, marked on the device against the key `check` returned, until it's right; only the first answer counts.
A round started and not handed in is carried on (since 2026-12-01): `POST /v1/quizzes` with its `mock` within 24 hours
returns that quiz, its `checked` answers revealed as they were, `minutes` 2 for each question still to answer (at least
5); in `GET /v1/notebook/mocks` every mock exam has `"round": true` when it's a practice round, and such a round has `"going": {"answered": 3, "count": 10}` (null otherwise). A mock exam
like the real one (no hints) still starts afresh.

Practice rounds offline (since 2026-12-02): rounds are multiple choice only, so the app can take one with no server
and no model. `GET /v1/quizzes/offline?course=2` gives `{"course": 2, "rounds": [Quiz]}`, every practice round of the
course (not a mock like the real one) as a Quiz with `"id": null`, laid out as `POST /v1/quizzes` would start it now
(the redos in front, `minutes` with their 2 each), and every question's `key`, `explanation` and `qkey` there from the
start (`answer` and `correct` absent): the app keeps it, hides the keys and checks each answer against them itself.
Each also has `it`, its Italian as `POST /v1/quizzes/{id}/translate` gives it (`id` null too), with what's been
translated so far: each call also starts translating, in the background, the course's rounds not yet in Italian, so
the next download has them.
Handed in on the device, it's sent when the server answers again with `POST /v1/quizzes/offline`: `{"client_id":
"o_…" (the device's own id for this attempt, 8–80 characters), "course": 2, "mock": "m_…", "questions": ["qkey", …]
(in the order asked), "answers": {"1": "B", "2": null} (by that order's numbers; left out or null is blank),
"seconds": {"1": 41.5}, "started_at": "…", "finished_at": "…"}` (both with their offset). It makes the quiz as if
taken then (each answer recorded at `finished_at`, at the latest now), Professor posts the result as for any round,
and `201` returns the Quiz, finished. A question no longer in the round (rewritten since) or among the course's
earlier rounds is left out with its answer. The same `client_id` again returns that Quiz with `200`, nothing
recorded twice. `409` when none of the round's own questions are left; `404` the mock isn't the course's; `422`
a time without its offset.
Every question of a Quiz has `"qkey"` (since 2026-12-02: the question's id by its text, the same in the offline
round), so a round already started on the server can go on against the offline round's keys when the server stops
answering: the app finishes it with `POST /v1/quizzes/{id}/finish` and `finished_at` once it's back.

`GET /v1/quizzes/misses?course=4`: what the course's finished practice rounds show (since 2026-12-01).
`{"answers": 40, "right": 25, "questions": 33, "still_wrong": 6, "topics": [{"id", "title", "answers", "right",
"questions", "still_wrong"}] (weakest first), "missed": [{"topic": {"id", "title"}, "text", "key": "B", "key_text",
"explanation", "hint", "asked": 3, "missed": 2, "last_right": false}]}` (most missed first, at most 20). Counts are
answers recorded at hand-in: first answers and "Missed before" ones, not the app's "Again" pages. Since 2026-12-02,
`"per_question": 48, "timed": 30` beside the counts and `per_question` on a topic: the average seconds to answer, over
the answers that came with a time (absent before any).

In the vault: `Mock exams/Mock exam 1.md` (a copied paper: `Past exams/Mock exam 2026.md`) in the course's folder, linked from the Introduction's Practice list: the
time, points and scoring, the paper as it would be printed, then `## Answers` (each question's key or model answer,
and an open question's marking, as folded callouts).

### Who writes the notes

Since 2026-10-22 (`engine.py`): the heavy study jobs (lecture notes, the notebook, the answer checks and the slide
scan) go through OpenRouter (paid, the default) or the user's Claude plan, through Claude Code logged in on the
server (`claude -p`; Sonnet writes, Haiku reads; no API key, so it counts against the plan's limits). Chat is
always OpenRouter.

Since 2026-10-26, a second switch, `background`, does the same for the work nobody waits on: routines and watches
(their tool loop runs in Claude Code through the Claude Agent SDK, with Aide's own tools, so queued actions and a
watch's read-only rule work as before), digest greetings and leave-by plans, mail drafts, chat titles and the
objectives planner. On the plan they use the same tier as on OpenRouter (Haiku, Sonnet for the planner). At the
plan's limit they go to OpenRouter without asking, until the reset; a routine whose run fails on the plan before
it calls any tool runs on OpenRouter instead. The two switches are independent.

When the plan's limit is reached mid-job, the job pauses and Professor asks in the course's chat
(with a push): wait for the reset, or finish on OpenRouter until then. Nothing goes to OpenRouter without that
answer; with no answer, the job carries on by itself after the reset. Professor's `notes_writer` tool switches and
answers too.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/writer` | | Writer |
| `PUT /v1/writer` | `{"engine": "claude" or "openrouter", "background": "claude" or "openrouter"}`, either or both | Writer. `409` Claude Code isn't on the server. |
| `POST /v1/writer/decide` | `{"use": "wait" or "openrouter"}` | Writer: the answer to a pause. `409` nothing is waiting. |

Writer: `{"engine": "openrouter", "background": "openrouter", "available": true, "usage": {"five_hour": {"used": 0.25, "resets_at": "…Z"},
"seven_day": {"used": 0.5, "resets_at": "…Z"}} or null, "paused": {"since": "…Z", "resets_at": "…Z" or null,
"window": "five_hour", "course": 2 or null} or null, "openrouter_until": "…Z" or null}`. `available`: Claude Code is
installed on the server. `usage`: the plan's windows as Claude Code last reported them (`used` from 0 to 1; null
until the plan has been used once). `openrouter_until`: the user chose OpenRouter at a pause, until then.

### Practice exams

Since 2026-10-21 (`quiz.py`): a practice exam from a notebook's own multiple-choice questions, scored like the exam
(right +1, wrong −0.25, blank 0). No model call. Questions last answered wrong or left blank come first, then those
never seen, then the ones answered right longest ago, spread over the topics, in a shuffled order. The app keeps the
time (`minutes`) and sends the answers at the end; when it's finished, Professor posts the score and the weakest
topics in the course's chat (and knows which questions were missed, to go through them there). Since 2026-10-31 the
score is a `quiz` card on that message (Chat, attachments) and the push says it in a line.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/quizzes?course=2` | | Bank. `404` no such course. |
| `POST /v1/quizzes` | `{"course": 2, "count": 30, "cards": 5, "exercises": 2, "minutes": 45, "topics": ["t_…"]}`; `count` the multiple-choice questions, 0–60 (default 30, fewer when the bank is smaller), `cards` flashcards and `exercises` the course's own exercises (since 2026-10-31, default 0; 60 in all at most), `minutes` null (default) for untimed, `topics` null for all. Or `{"course": 2, "mock": "m_…"}` (since 2026-10-29): that mock exam, its time and scoring | `201`, Quiz without keys. `409` the notebook has no questions. `404` the mock isn't the course's. |
| `GET /v1/quizzes/offline?course=2` | | Since 2026-12-02: `{"course": 2, "rounds": [Quiz]}`, the practice rounds with their keys and their Italian (`it`), for the app to take offline (Practice rounds offline, above). `404` no such course. |
| `POST /v1/quizzes/offline` | a round taken offline (above) | `201` Quiz, finished; `200` the same `client_id` again. `409`, `404`, `422`. |
| `GET /v1/quizzes/{id}` | | Quiz (with keys once finished). `404`. |
| `POST /v1/quizzes/{id}/check` | `{"n": 3, "answer": "B"}` (since 2026-10-31): one question answered while taking it, as in `finish` (a flashcard's `"right"` or `"wrong"`, or since 2026-11-07 how well it was known: `"again"`, `"hard"`, `"good"`, `"easy"`, kept as wrong or right; an open one's `{"text", "photos"}`, null blank). Optional `"seconds": 34.5` (since 2026-11-07): how long the answer took, for a multiple-choice one's grade (not in a mock or practice round: a long case isn't a shaky answer) and, since 2026-12-02, kept for the estimates (the first answer's; over 10 minutes is dropped). The answer is final: `finish` keeps it over what it's sent | That Question with its key, as once finished (an open one with `model_answer` and `rubric`, `awarded` and `correct` null until marked). `409` checked already or finished; `404` no such question, or a chat quiz. Since 2026-11-11 (#66), a wrong answer may carry `"weak_prerequisite": {"id": "t_…", "title": "…", "retention": 0.42}`: a topic its topic builds on that's retained below 0.6 (0: never practised), the weakest; absent otherwise. |
| `POST /v1/quizzes/{id}/finish` | `{"answers": {"1": "B", "2": null, "16": {"text": "…", "photos": ["p_…"]}}}`, by question number; left out or null is blank. An open question's answer: typed `text`, photos of the work on paper (`POST /v1/photos`, up to 10 since 2026-11-09), or both Optional `"seconds": {"1": 41.5}` (since 2026-12-02): each question's time to answer, where `check` didn't bring it. Optional `"finished_at": "…"` with its offset (since 2026-12-02): handed in on the device while the server was down; the answers are recorded then (at the latest now) | Quiz, finished; since 2026-12-02 its `score` has `"seconds"` (all together), `"per_question"` and `"timed"` when any answer had a time. `409` already finished. |
| `POST /v1/quizzes/{id}/translate` | `{"lang": "it"}` | Since 2026-12-02: the quiz's questions in that language, for the app to lay over the ones it shows: `{"id", "lang", "questions": [{"n", "text", "options": [{"letter", "text"}], "hint", "explanation", "model_answer", "rubric", "topic_title", "key"}]}` (`key` only a flashcard's back; a text that didn't translate is left out: show it as written). Every text is there from the start, the explanations too, so show them only once the question is checked. Translated by the fast model the first time (~15–30 s, it waits), each text kept, so a missed question asked again in the next round costs nothing. Answers, keys and marks stay by letter. `400` a language it doesn't do (only `it`); `502` the translation failed. |

Spaced repetition (since 2026-11-07, `srs.py`): each multiple-choice question and flashcard has a schedule (FSRS:
stability, difficulty, a due date) worked out from every answer it has had (practice exams, mocks, chat quizzes, study
sessions; answers from before count too). A day is one review graded by its worst answer that day: a flashcard's grade
is the user's own (again, hard, good, easy; right is good, wrong again); a multiple-choice answer is again when wrong
or blank, hard when right but slow (over 20 s plus 0.25 s a word of the question and options, from `seconds`; over 10
min doesn't count), else good, never easy; an open answer is again under half its points, hard from half, good when
full. Again is due tomorrow. Due when the chance of recalling it falls to 90%, at most 180 days on. Before the course's
next exam or mid-term (the exam plan's, else the course's dates; a mid-term with chosen topics only for those) the bar
is 95% from 21 days before it to the day: reviews come sooner, and what isn't due before the exam is still at 95% on
the day. Picking for a practice exam, a chat quiz or a study session takes what's due or missed first
(the least likely recalled first), then never answered, then the rest. The Obsidian vault's Spaced Repetition comments
(`<!--SR:…-->`) are the plugin's own: Aide neither reads nor writes them.

Bank adds (since 2026-11-07) `"due": 12` (questions and flashcards due today), `"new": 15` (never answered that
today's Due today deck can still bring in: 15 a day per course, less those first answered today; since 2026-12-01 only
from topics already met, something in them answered, so a course not yet started has none) and `"next_due":
"2026-11-09"` or null (the first local day after today something is due, for "Nothing due until Monday") and
`"before_exam": "2026-11-28"` or null (the next exam's date while the 95% bar holds, from 21 days before); the topics'
`known` and `learning` follow the schedule, with `due` and `retention` as on `/v1/study`.

Bank: `{"course": 2, "exam": "20 to 35 multiple-choice questions…" or null, "questions": 65, "unseen": 40,
"to_review": 6, "cards": 40, "exercises": 12, "topics": [{"id": "t_…", "title": "…", "questions": 6, "cards": 4,
"exercises": 1, "known": 4, "learning": 2, "unseen": 4}], "scoring": {"right": 1, "wrong": -0.25,
"blank": 0}, "past": [Quiz without questions, newest first, finished only]}`.

Quiz: `{"id": "x_…", "kind": "exam" or "chat" (since 2026-10-27), "title": "Practice exam", "Mock exam 1" or "Quiz" (since 2026-10-31), "course": 2, "minutes": 45 or null, "count": 30, "started_at": "…", "finished_at": "…" or null,
"score": null or {"points": 22.75, "max": 30, "right": 24, "wrong": 5, "blank": 1, "topics": [{"id": "t_…", "title":
"…", "right": 1, "wrong": 2, "blank": 0}] (weakest first)}, "questions": [{"n": 1, "topic": {"id": "t_…", "title":
"…"}, "text": "markdown", "options": [{"letter": "A", "text": "…"}]}]}`. Once finished, each question also has
`"answer": "B" or null, "key": "C", "correct": false, "explanation": "markdown"`. A practice round's question (below,
Mock exams) also has `"hint": "markdown"` from the start, before it's answered: the passage of the notes it turns on,
shown folded under the question (since 2026-12-01; absent otherwise), and `"redo": true` when it's one missed in an
earlier round, asked again first (absent otherwise). The notes' LaTeX comes as plain
Unicode in `text`, `options` and `explanation` ($\pi_{t-1}$ as πₜ₋₁).

Since 2026-10-31 a practice exam can mix kinds, in this order: the multiple-choice questions (shuffled), then the
flashcards (`"type": "card"`, no `options`; the user turns it and says `"right"` or `"wrong"`; `key` is the card's
answer, there from the start since the card is turned before it's marked; right 1, wrong 0, no penalty), then the course's own exercises (`"type": "open"`, `"points": 1`, marked after
the finish like a mock's open answers, against the course's solution). Every question has `"source": {"kind":
"course", "name": "Esercitazione 3, p. 2"}` (the course's own material: an exercise sheet, a paper the course gave out)
or `{"kind": "professor", "name": null}` (written by Professor: the notebook's questions and flashcards, its mocks);
null on quizzes from before. A Quiz has `"checked": [1, 3]`, the questions answered with `check`, which come with
their key already.

Mock exams (since 2026-10-29): `kind` is `"mock"`, with `"mock": "m_…"` (null otherwise) and its `"scoring"` (on
every quiz: the practice exam's is right 1, wrong −0.25, blank 0); `score.points` and `max` count by it. A question can
be `"type": "open"` with its `"points"`, and no `options`. Open answers are marked after the finish by the smart
model, against the question's model answer and marking (photos read as images): until then `score` has `"grading":
true` (a mock's score always has `grading`, and since 2026-10-31 any quiz with an open question), the open ones count 0, and the app polls `GET /v1/quizzes/{id}` every few
seconds. Professor posts the result in the course's chat once they're marked. Once finished, an open question has
`"answer": null, "response": {"text": "…", "photos": ["p_…"]} or null (blank), "awarded": 9.5 or null (not marked:
the marking failed; it counts 0), "feedback": "…" or null, "correct": true (awarded at least half its points),
"model_answer": "…", "rubric": "…"` (no `key` or `explanation`). Objectives count mock exams as practice exams.

Study sessions (since 2026-10-31): the app's Study page, Quizlet's way. `POST /v1/quizzes` with `"kind": "study"`
(default `"exam"`) and, next to `count`, `cards` and `exercises`, `"write": 3`: flashcards answered in words, as open
questions (`"type": "open"`, `"points": 1`, the card's back as `model_answer`, `rubric` null). One card is never both
turned and written. A study session is untimed (`minutes` ignored, null), its questions shuffled together, `title`
"Study". In it:
- `check` can be sent again for the same question (the app asks a missed one again in the next round); the latest
  answer stands, and each is recorded at once for how well each topic is known.
- An open answer is marked during `check` by the fast model (a couple of seconds): the Question comes back with
  `awarded` (0, half or full points), `feedback` (a line or two) and `correct`. `502` when the marking failed: the
  answer is kept, and the user says whether it was right with `mark`.
- `POST /v1/quizzes/{id}/mark` `{"n": 3, "correct": true}`: the user's own mark for an open answer ("I was right"),
  full points or 0, over the model's. `409` not an answered open question; `404` not a study session.
- `finish` closes it: only the checked answers count, nothing is posted in the chat, no marking job. Study sessions
  aren't in the bank's `past` and don't count for objectives.

The Due today deck (since 2026-11-07): `POST /v1/quizzes` `{"course": 2, "kind": "study", "due": true}` (`count`,
`cards`, `exercises`, `write`, `topics` unused): a study session of what's due (the least likely recalled first),
then never-answered ones in the notebook's order up to the bank's `new`, 60 at most (since 2026-12-01 only from
topics already met; since 2026-11-29: only the next exam's topics among the new ones, when a mid-term covers some; `"new": false` for what's due alone, `"limit": 1–60`
for fewer); questions and flashcards (turned), no exercises. The Quiz has `"deck": "due"` (null on every other quiz) and title "Due today". `409` "Nothing due
today." when nothing is due and no new ones are left. A question missed and asked again in the next round is due again
tomorrow.

### Lessons

Since 2026-10-31 (`lessons.py`): a topic taught a step at a time, Brilliant's way, for learning it rather than
practising it. Professor writes a lesson once per topic from its notes (the smart model, through the notes engine: the
Claude plan when it's on, where a lesson waits at the plan's limit like notes do; ~$0.10 a topic on OpenRouter): a
hook and goals, then 4–18 steps (about one per 280 words of the topic's notes, since 2026-11-29), each one idea in a short read, the same idea told another way ("Not quite"), and two
checks, both multiple choice since 2026-12-01 (the second uses the idea from another angle), each with the right answer
explained for when it's missed. Before, the second was a question answered in words; the lessons written then were
given a second choice and the explanations when the server started (`upgrade`), but a `write` check is still marked. A lesson is kept; it's
written again when the notes changed and it isn't started (a started one is `stale` until asked `again`). While the
user goes through it, Ask, a written check's mark and the explanation back call the fast model while they wait: the
plan first, OpenRouter at its limit, never a wait. Finishing a lesson writes the next two topics' lessons in the
background (since 2026-11-29; the next exam's topics first). Lesson
checks don't count for mastery or objectives.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/lessons?course=2` | | Path. `404` no such course. |
| `GET /v1/topics/{id}/lesson` | | Lesson. `404` no topic, or no lesson yet. |
| `POST /v1/topics/{id}/lesson` | optional `{"again": true}` (write it again from the notes now), `{"restart": true}` (go through it again from the start) | Lesson: `202` while it's written (poll the GET every few seconds), else `200`. `409` the topic has no notes. |
| `POST /v1/lessons/{id}/progress` | `{"at": 3}`: the steps done (0 to the count) | Lesson brief. `409` not written yet. |
| `POST /v1/lessons/{id}/check` | `{"step": 1, "check": 1, "answer": "B"}`: a choice's letter or, for a `write` check, the words | Check result. `404` no such step or check; `400` an empty answer or no such letter. |
| `POST /v1/lessons/{id}/ask` | `{"step": 2, "question": "why above 1?", "history": [{"q": "…", "a": "…"}]}`: earlier questions on this step, oldest first | `{"answer": "…", "markdown": "…"}`. `502` the model didn't answer. |
| `POST /v1/lessons/{id}/translate` | `{"lang": "it"}` | Lesson in that language (since 2026-11-29): translated by the fast model the first time (~15–30 s, it waits), then kept until the lesson is written again. `400` a language it doesn't do (only `it`); `409` not written yet; `502` the translation failed. |
| `POST /v1/lessons/{id}/review` | – | `{"changed": [step numbers], "changes": ["Step 3: …"], "disputed": ["2.1"], "skipped"?: true}` (since 2026-12-01; not used by the app): the lesson checked against its topic's notes before an exam: the fast model answers its multiple choices blind, the smart model reads it all and corrects only the steps with a real mistake (their answers dropped); it waits, a minute or two. Reviewed as it stands: `skipped`, no call. `409` not written yet. |
| `GET /v1/lessons/{id}/speech?step=2` | optional `part=again` (the step told another way; default `body`), `lang=it` | The step read aloud, `audio/mpeg` (since 2026-11-30, `speech.py`): ElevenLabs reads the step's title and its `say` (else its text, without formulas on their own lines or figures), in the language it's shown in; made the first time (~1–3 s), then kept, so a step is paid for once per language. `503` ElevenLabs isn't set up (`ELEVENLABS_API_KEY`): read with the device's voice; `402` the month's credits are used up; `502` it failed; `404` no such step. |
| `GET /v1/lessons/{id}/speech?step=2&part=check&check=1` | `part`: `check`, `right`, `wrong`, `blank` (each needs `check`, a multiple choice), `unclear`; `lang=it` | A voice round's pieces (2026-12-01, the app's hands-free lesson): `check` its question and options ("Domanda. … Opzione A: …"), `right` "Esatto." and why, `wrong` "No. La risposta è B: …" and why, `blank` ("non lo so") the answer and why, `unclear` "Non ho capito…". Kept like a step. `400` no check given or a written one; `404` no such check. Italian is read as it's said (`aloud.py`: numbers, articles, S.p.A. in words, English terms as an aside). |
| `POST /v1/lessons/{id}/check/spoken?lang=it` | `{"step": 2, "check": 1, "spoken": "la seconda"}` | A voice round's answer as it was said (the app writes it down with `/v1/transcribe`): matched to an option in code (`voicequiz.py`: a letter, an ordinal, the option's words, "non lo so"), then marked as `POST …/check` is, plus `blank`. `blank: true`: "I don't know", the answer given (`key`, `key_text`, `key_why`) and nothing kept. `422` it isn't clear which option it was: ask again. |
| `GET /v1/lessons/{id}/audio` | optional `lang=it` | The whole lesson to listen to (since 2026-12-01, `speech.py`): `{"id": "3f…", "duration_s": 912.4, "url": "/v1/lessons/ls_…/audio/3f…", "chapters": [{"title": "Demand", "step": 0, "start_s": 0}, {"title": "Demand makes output", "step": 1, "start_s": 41.2}, …]}`. Step 0 is the hook and goals; each step is read as its speaker reads it, then each check: the question and its options, 4 s to think, the right answer and its why (a written one: the model answer). Made the first time (the steps not heard yet, ~10–30 s: call it with a long timeout), then kept; `id` changes when the text does. `503` no ElevenLabs (or ffmpeg), `402` credits used up, `502` it failed, `409` not written yet. ~25k characters a lesson, ~12k credits. |
| `GET /v1/lessons/{id}/audio/{audio id}` | | The MP3 (mono, 64 kbps), `audio/mpeg`; the same id is always the same file, so it can be kept on the device. `404` an id not made. |
| `POST /v1/lessons/{id}/finish` | optional `{"explanation": "…"}`: the topic explained back in the user's own words (typed or dictated) | Lesson with `explained`, plus `"next": {"id": "t_…", "title": "…"} or null`. `502` the explanation couldn't be read (nothing is saved: send it again, or without it). |

Every endpoint that returns lesson text takes `plain`, `latex` and `inline` as `GET /v1/topics/{id}` does. The GET
and POST of a topic's lesson, `check` and `finish` also take `lang=it` (since 2026-11-29): the lesson's text, a
check's `feedback`, `key_why` and `expected`, and the explanation back's verdict come in Italian when the lesson has
been translated (`translate`); else as written. A lesson's `lang` says which: `"it"`, or null (as written). Letters
and steps are the same either way.

Lesson brief: `{"id": "ls_…", "status": "building" | "ready" | "failed", "count": 6 or null, "at": 2, "started_at",
"finished_at" (UTC or null), "verdict": "solid" | "partly" | "not_yet" | null (from the explanation back), "stale":
false}`.

Lesson: a brief plus `{"topic": {"id": "t_…", "title": "…"}, "course": 2, "error": "…" or null (failed), "waiting":
"2026-10-31T18:00:00Z" or null (building, held at the plan's limit until about then), "hook": "markdown", "goals":
["You'll be able to …"], "steps": [{"n": 1, "title": "…", "body": "markdown (formulas, figures as in a topic)",
"again": "markdown", "say": "its formula read aloud, in words" or null (read in place of `body`'s first formula on its own line, the rest of `body` as written; since 2026-11-30, before: instead of `body`), "key_idea": "…",
"checks": [{"n": 1, "type": "choice", "question": "…", "options": [{"letter": "A", "text": "…"}]}, {"n": 2, "type":
"write", "question": "…"}], "answers": {"1": {"answer": "B", "correct": false}}}], "explained": null or {"text": "…",
"verdict": "partly", "got": ["…"], "missing": ["…"], "review": [2, 4] (step numbers), "feedback": "…"},
"lang": "it" or null, "updated_at"}`. No keys or reasons until a check is answered. A step has at least one choice; the
second check can be missing, and is a `choice` (since 2026-12-01) or, in an older lesson, `write`.

Check result: `{"step": 1, "check": 1, "type": "choice", "answer": "B", "correct": false, "key": "C", "feedback": "why
B is wrong", "key_why": "why C is right", "key_text": "C's text", "explanation": "the right answer explained, 2–4
sentences, for when it's missed" or null, "awarded": null, "expected": null}` (`key_text` and `explanation` since
2026-12-01). A `write` check: `key`, `key_why`, `key_text` and `explanation`
null, `awarded` 0, 0.5 or 1, `correct` (at least 0.5), `feedback` from the fast model, `expected` what a right answer
has. When the marking failed, `correct`, `awarded` and `feedback` are null: show `expected` and let the user judge.
A wrong answer may carry `weak_prerequisite` (since 2026-11-11, #66), as in a quiz check: a topic it builds on that
isn't known yet (retained below 0.6 and its lesson not finished).

Path: `{"course": 2, "next": "t_…" or null, "topics": [{"id": "t_…", "title": "…", "summary": "…" or null, "lesson":
Lesson brief or null, "known": 4, "learning": 1, "unseen": 3, "builds_on": ["t_…"], "missing": [{"id": "t_…", "title":
"…"}]}]}`: the written topics in order, a topic after the ones it builds on (since 2026-11-11, #66). `next` is the
first whose lesson isn't finished, skipping topics already known (every question and flashcard last answered right);
since 2026-11-29 the next exam's topics come first when a mid-term covers only some (`topics` keeps the whole order).
`missing`: what it builds on that isn't known yet (retained below 0.6, its lesson not finished), weakest first: the app
asks before starting it ("Start X" or go ahead), never refuses.

### Ask Professor

Since 2026-11-25 (#64, #65): a question to Professor about what's open, answered on the fast model while the user
waits (a few seconds), with follow-ups in a thread. It starts from a passage the user picked (a block of a topic page,
the Introduction, the Formulas, a lesson's step, text selected in a PDF), or from a course file open with Professor
beside it. Professor gets the passage, where it's from and that place's notes; for a file, its pages (the whole file
when it's short, else the ones around the page on screen and the ones matching the question), then the notebook's
matching sections. Each thread is kept in the course chat as one message with an `ask` card (Chat, attachments),
rewritten after each answer.

Source (where it's from), one of:
- `{"file": "f_…", "page": 14}`: a study file of a course, `page` the one on screen (optional).
- `{"topic": "t_…"}`: a topic's page.
- `{"lesson": "ls_…", "step": 2}`: a lesson's step.
- `{"notebook": "introduction" | "formulas"}`: the course's Introduction or formula sheet; `course` in the body.
- `{"lecture": "l_…"}`, `{"exercises": "e_…"}` (since 2026-11-26): a lecture's notes, a topic's exercises. Only on
  threads the server starts itself, for a question the user wrote into one of Aide's pages in Obsidian (answered
  there and kept in the course chat like any other); the app shows them by `where` and goes on with `thread`.

Thread:
```json
{"id": "a_3f9a1c2b4d5e", "course": 2, "source": {"file": "f_…", "page": 14},
 "where": "Macroeconomics · Week 3 slides.pdf, p. 14", "passage": "…" or null,
 "turns": [{"q": "what's LM?", "a": "It's where money demand meets supply (p. 14).", "markdown": "…",
            "citations": [{"file": "f_…", "page": 14, "text": "liquidity preference equals money supply" or null}],
            "action": "explain" (only on a quick action), "at": "2026-11-25T18:00:00+00:00"}],
 "conversation_id": "c_…"}
```
- `citations`: the open file's pages the answer used, in the order it names them ("p. 14", "pp. 14–15" in `a`):
  chips that turn the PDF to that page. `text`: a few words of the answer's source as they are on that page (checked
  there), to highlight; `null` when the model's words weren't found. Only on a file's threads.
- `markdown` only with `plain`: `a` as written; `a` itself readable as the notes are.
- `conversation_id`: the course chat that keeps it.

| Endpoint | Body | Response |
|---|---|---|
| `POST /v1/study/ask?plain=true&latex=true&inline=true` | `{"source": Source, "course": 2, "passage": "…", "question": "…", "action": "explain" \| "quiz", "thread": "a_…"}`: all optional but a source (or a `thread`). No `question` and no `action`: "Explain this." (with a passage). `action`, a file's quick actions instead of a question: `explain` this page, `quiz` me on these pages (three questions, each answer in a folded `> [!success]- Answer` callout). `thread`: a follow-up; its source stays, but a `source` with the same file moves its `page` to the one on screen now. | the Thread, with the new turn last. `404` unknown file, topic, lesson, step or thread; `400` nothing to ask, a quick action not on a file, a file of no course; `502` the model didn't answer (nothing kept). |
| `GET /v1/study/ask/{id}` | same query | the Thread. `404` unknown. |

### Quizzes and review sessions

Since 2026-10-27 (`quiz.py`, `reviews.py`, `tools/quiz.py`; #4).

**Quizzes in chat.** "Quiz me" in a course's Professor chat, typed or spoken, starts a quiz there: one question at a
time from the notebook's multiple-choice questions and its flashcards (what was missed last time first, then what's
never been asked, the same order as practice exams, which share the answers). For a flashcard the user answers in
their own words and Professor judges it. Each answer is recorded as it's given, so stopping halfway loses nothing.
Nothing new for the app to call: it's chat. To start one by voice, open the course chat in voice mode and send
"Quiz me" with `"voice": true` (the app's "Quiz me" in a course chat's ••• menu and on the course page).
- These quizzes are Quiz objects with `"kind": "chat"` (`GET /v1/quizzes/{id}` reads one); a flashcard question
  has `"type": "card"`, no `options`, and `answer` `"right"`, `"wrong"` or null. They're not in the bank's `past`,
  and don't count for practice-exam objectives; their answers do count in `unseen` and `to_review`.

**Review sessions.** Professor plans them with the user in the course chat (free time in the calendar, the exam date,
the weakest topics) and, once they agree, puts each in the timetable calendar as "Review: Macroeconomics" with the
topics in its notes; since 2026-11-26 a session has a `kind`: `study` (topics not learnt yet, "Study: Macroeconomics"),
`practice` ("Practice: …") or `review` (the default, and every older session). When one starts, Professor says so in
the course chat with a push (a plain chat message push, `conversation_id` the course chat) and offers the quiz on its
topics, or for a `study` session the lesson (the card's button sends "Open the lesson" in the chat). A session moved in the calendar is followed;
one deleted there is dropped. Study, practice and review events never count as lectures or courses. Since 2026-10-31 that message
carries a `review` card (Chat, attachments) with the session's time, length and topics.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/reviews?course=2` | `course` optional (all courses without it) | `{"sessions": [Session]}`, not yet over, soonest first. `404` no such course. |
| `DELETE /v1/reviews/{id}` | | `{"ok": true}`; takes it off the calendar (the user's tap is the confirmation). `404`. |

Session: `{"id": "v_…", "course": 2, "start": "2026-10-28T15:00:00+01:00", "minutes": 90, "topics": ["The IS-LM
model", "Phillips curve"], "kind": "review"}` (`kind` since 2026-11-26; an app treats it missing as `review`). A session
from the course's own study plan also has `"doing": "Rounds 1–4"` (since 2026-12-30, only then); when it starts, the
message and the push say so, and in place of the `review` card there's an `open` card, "Study now"
(`aide://study/{course}/now`), which takes the plan's next one.

### Focus sessions

Since 2026-11-03 (`focus.py`, #54): study blocks with breaks (pomodoro), everything else locked while you study.
Started from a course page, a topic, a review session, or by asking Professor ("50 minutes on macro", its
`start_focus`). A session is a course (a topic optional), a rhythm and a number of rounds: 25/5 × 4 and 50/10 × 2 are
the `presets`, or the user's own (a round 15–120 min, Screen Time's floor being 15; a break 1–30; 1–8 rounds; one
round has no break, `break_min` 0). It starts now.

- **Locked:** each focus round is a one-off Screen Time lock (see Screen Time) made when the session starts, titled
  "Focus · Macroeconomics", with `focus` set to the session's id; a break is the gap between two. So the phone sets
  them with the rest and they hold with the app closed. A focus lock covers every app but the ones allowed for focus
  (picked on the phone, `LockBook`; Aide stays open), on the Mac too (`MacShield`, Aide's window staying open).
  `strict` by default.
- **Ending early** (`POST …/end`): in a focus round it's unlocking the round's lock, so a reason, or for a strict
  session an emergency pass (`"pass": true`, reason optional); in a break nothing holds, so nothing is asked. Every
  round still to come goes too. `POST /v1/locks/{id}/unlock` on a focus round ends its session the same way. A round
  lock removed some other way ends the session early.
- **The Live Activity** `focus` (see Live Activities): the phase, its time left, the topic, round 2 of 4; each switch
  of focus and break is an update with an alert and a sound.
- **At the end** Professor posts the session in the course chat (also one ended early) with an `open` card, "Check
  what stuck", to `check_url`: `aide://study/<course>/quiz?focus=<id>[&topic=<t_…>&title=<topic title>]`. The app
  opens the Study page in Learn: a study session (`POST /v1/quizzes`, `"kind": "study"`, `"count": 5`, the topic as
  `topics`), multiple choice only, no model call, then sends `POST …/check` and Professor says how it went.
- **Counted:** minutes and rounds finished per course in Professor's `study_progress` and `focus_status`, the `focus`
  objective measure (rounds), and Coach's `screen_usage` beside the phone's time.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/focus?days=7&course=` | | `{"current": session \| null, "presets": [{"name": "25/5", "focus_min": 25, "break_min": 5, "rounds": 4}, …], "sessions": [session] (started in the last `days`, newest first), "totals": [{"course_id", "name", "sessions", "rounds", "minutes"}], "passes": {…}}` (`passes` as on `/v1/locks`) |
| `POST /v1/focus` | `{"course_id": 3, "focus_min": 25, "break_min": 5, "rounds": 4, "topic"?: "t_…", "topic_title"?: "IS-LM", "strict"?: true, "review"?: "<review session id>"}` | the session; `400` for a rhythm out of bounds, an unknown course, or while another session is on |
| `GET /v1/focus/{id}` | | the session |
| `POST /v1/focus/{id}/end` | `{"reason"?: "a call"}`; strict, in a round: `{"pass": true}` | the session (`ended: "early"`); `400` when it's over, a round without a reason, strict without a pass, no passes left |
| `POST /v1/focus/{id}/check` | `{"right": 4, "total": 5}` | the session with `check`; the first one is posted in the course chat |

```json
{
  "id": "f_3a9c01d2e4b5", "course_id": 3, "course": "Macroeconomics", "topic": "t_islm", "topic_title": "IS-LM",
  "focus_min": 25, "break_min": 5, "rounds": 4, "strict": true, "agent": null, "review": null,
  "started_at": "2026-11-03T15:00:00+01:00", "ends_at": "2026-11-03T16:55:00+01:00",
  "ended_at": null, "ended": null, "reason": null,
  "phase": {"kind": "break", "round": 2, "since": "2026-11-03T15:55:00+01:00", "ends": "2026-11-03T16:00:00+01:00"},
  "rounds_done": 2, "minutes": 50, "check": null,
  "check_url": "aide://study/3/quiz?focus=f_3a9c01d2e4b5&topic=t_islm&title=IS-LM"
}
```
- `phase.kind`: `focus`, `break` or `done`; `round` counts from 1. `ended`: `done` or `early`, with `reason`.
  `rounds_done` counts whole rounds; `minutes` the focus minutes (a round cut short counts what was done).
  `agent`: who started it (`professor`), null for the user.

## Habits

Habits are what you always do: they never end, and they keep a streak and a grid. (What a day, week or month is
about is an objective, see Objectives.)

Habit object: `{"id": 3, "name": "Gym", "cadence": {"type": "daily"} | {"type": "weekly", "per_week": 3} | {"type": "limit", "max": 5}, "streak": 4, "done_today": false, "last_done": "2026-10-18" | null, "history": ["2026-10-18", "2026-10-17", …], "workouts": ["strength"], "food": null, "count": null, "counts": {}, "health": null, "minimum": null, "missed_yesterday": false, "misses_7d": 0}`.

**Never miss twice** (since 2026-11-11, #52):
- `minimum` (default `null`, up to 120 characters) is the habit's two-minute version ("read one page"): doing it
  still counts as done, so it's checked like the habit. Set it on `POST` or `PATCH` (`null` or `""` removes it).
- `missed_yesterday` says a daily habit wasn't done yesterday (and existed then). `misses_7d` counts the days of the
  7 before today it wasn't done, from the day it began. Both are `false`/`0` on weekly habits; on limit habits a miss
  is a day over the limit.
- Each evening (from 19:00) Coach writes once in Aide's home chat (`by: "coach"`; until 2026-12-09 its own "Habits"
  chat), with a push (none while the evening digest is on,
  since 2026-11-26: the digest's greeting names them, in the evening's one notification), about the daily habits missed
  yesterday and not done yet today, offering the two-minute version. When one keeps slipping (3 or more misses in
  7 days), Coach offers a smaller version in chat and sets `minimum` only on the user's OK; when that slips too, it
  asks what's in the way. The weekly digest's Looking ahead mentions a habit that keeps slipping.

`workouts` (default `[]`) lists the Apple Watch workout types that check the habit by themselves (see Apple Health,
"Workout types"; `"any"` matches every type). When a health upload has a workout of a listed type that lasted at
least 10 minutes, the server checks the habit for the workout's local date. Each workout (by its `id`) checks a
habit at most once, so if you undo the check, a later upload of the same workout doesn't redo it.

`food` (since 2026-10-26, default `null`) ticks a habit from the food log, like a `food` objective: `"logged"` on
days with a meal logged, `"protein_g"` on days at the protein goal, `"calories"` on days within 10% of the calorie
goal (see Food). Those days count as checked, worked out on every read, so they can't be unchecked by hand; checks
by hand still add to them. "Eat healthy" with `"food": "logged"` ticks itself once a meal is in.

**Limit habits** (since 2026-10-26): `{"type": "limit", "max": 5}` is a daily count that has to stay at or under
`max` (1–100), like "3 coffees a day at most". You log each one (`POST /v1/habits/{id}/count`); nothing logged
means 0.
- `count` is today's count (`null` on other habits). `counts` maps each local date with a count in the last 26
  weeks to it, `{"2026-10-25": 3, …}` (only days over 0; `{}` on other habits), for the trend and the grid.
- A day is done when it ended at or under `max`, so `history` and `last_done` only hold days before today (from the
  day the habit became a limit habit; since 2026-10-27 a count for an earlier day moves that start back to it, so
  filled-in history counts). `done_today` says whether today is still within the limit so far.
- `streak` counts the days before today in a row that were done, and is 0 once today goes over.
- Checking a limit habit (`/check`) is `400`; the count is its check.
- `health` (since 2026-10-26, default `null`): a limit habit can also count from Apple Health. `"inhaler_usage"`
  follows the health day's `inhaler_usage` (Health's Inhaler Usage, where the user may log the habit). A day's count
  is then the larger of Health's number and what was logged here, so one logged in both places counts once. `/count`
  adds to the count as shown (Health's included); taking back can't go below Health's number. `400` on a habit
  that isn't a limit habit, or for another value.
- `health_logged` (since 2026-10-27, only on habits with `health`): each local date in the last 60 days (7 until
  2026-10-27's second change) with something logged through Aide (the app, a widget, or an agent's `count_habit` or
  `fill_habit_days`), net of take-backs, to that number: `{"2026-10-27": 2}`. The app writes these to Health as its
  own Inhaler Usage samples, so the user needn't log twice: for each of the last 60 days it adds or deletes its own
  samples (never the user's) until they match (`{}` or a missing day: 0). Since 2026-12-04 a day in `history` with nothing in `counts` (ended within the limit at 0) also gets one sample of 0 from the app, so Health shows 0 there, not no data; it goes once the day has a count. An app still on 7 days keeps working. The server sends a `sync` push after each count on such a habit.

`history` is every local date the habit was checked (or done, for the two kinds above) in the last 26 weeks (182
days, today included), newest first, for a GitHub-style grid. Every endpoint that returns a Habit includes it,
`POST /v1/habits/{id}/check` too, and so does the `habits` digest section.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/habits` | | `{"habits": [Habit]}` |
| `POST /v1/habits` | `{"name": "Gym", "cadence": {"type": "weekly", "per_week": 3}, "workouts": ["strength"], "food": null}` (`workouts`, `food`, `health`, `minimum` optional) | the new Habit |
| `PATCH /v1/habits/{id}` | any of `name`, `cadence`, `workouts`, `food`, `health`, `minimum` (`null` turns `food`, `health` or `minimum` off) | the updated Habit |
| `POST /v1/habits/{id}/check` | `{"date": "2026-10-18"}` (optional, default today; send `"done": false` to undo) | the updated Habit |
| `POST /v1/habits/{id}/count` | `{"add": 1}` (default 1; `-1` takes one back, never below 0), `"date"` optional (default today) | the updated Habit. `400` for a habit that isn't a limit habit, or a future date. |
| `DELETE /v1/habits/{id}` | | `{"ok": true}` |

`streak` counts consecutive scheduled periods done: days for a daily habit, Monday-to-Sunday weeks with at least
`per_week` checks for a weekly one. Today (or this week) adds to the streak once it's done, and doesn't break it
while it's still in progress. Names are unique, ignoring case (a duplicate is `400`); checking a future date is
`400`; an unknown id is `404`.

The assistant also gets tools to add, check, count and list habits (deleting is queued for confirmation), so "had
another coffee" in chat logs one. Coach sees each limit habit's count today and the last 7 days.

## Apple Health

The app reads Apple Health on the phone (sleep from the Apple Watch, heart rate, HRV, wrist temperature, steps,
workouts) and sends **one summary per local day**. Raw samples never leave the phone. (`GET /v1/health` is still
the server's liveness check; these routes sit under it and need the token like everything else.)

### Health day

```json
{
  "date": "2026-10-19",
  "sleep": {
    "bedtime": "2026-10-19T00:12:00+02:00",
    "wake": "2026-10-19T07:41:00+02:00",
    "asleep_min": 412, "in_bed_min": 449, "awake_min": 37,
    "deep_min": 58, "core_min": 251, "rem_min": 103, "awakenings": 5
  },
  "resting_hr": 52,
  "sleep_hr": 47,
  "sleep_hr_low": 43,
  "hrv_ms": 61.5,
  "respiratory_rate": 14.2,
  "wrist_temp_c": 35.91,
  "steps": 8432,
  "active_kcal": 512,
  "resting_kcal": 1790,
  "exercise_min": 41,
  "inhaler_usage": 3,
  "naps": [{"start": "2026-10-19T14:05:00+02:00", "end": "2026-10-19T14:50:00+02:00", "asleep_min": 42}],
  "workouts": [
    {"id": "6B1F0C2E-…", "type": "strength", "start": "2026-10-19T18:30:00+02:00",
     "end": "2026-10-19T19:22:00+02:00", "minutes": 52, "kcal": 310},
    {"id": "A04C…", "type": "run", "start": "2026-10-19T07:30:00+02:00",
     "end": "2026-10-19T08:24:00+02:00", "minutes": 54, "kcal": 656, "km": 9.8}
  ],
  "weight_kg": 74.2,
  "vo2max": 51.3,
  "max_hr": 184,
  "hr_minutes": [[90, 212.5], [95, 96.0], [100, 41.5], [140, 12.0], [145, 18.5], [150, 9.0]],
  "hr_hourly": [52, 50, 49, null, 48, 50, 51, 74, 98, 81, …, 66],
  "moods": [
    {"at": "2026-10-19T13:20:00+02:00", "kind": "momentary_emotion", "valence": 0.42, "feeling": "slightly_pleasant",
     "labels": ["calm"], "associations": ["friends"]},
    {"at": "2026-10-19T21:04:00+02:00", "kind": "daily_mood", "valence": -0.35, "feeling": "slightly_unpleasant",
     "labels": ["stressed", "drained"], "associations": ["work", "education"]}
  ]
}
```
Each workout may also carry `"avg_hr": 151, "max_hr": 184`.
- **Missing or `null` means no data** for that field. Every number may be missing.
- `date` is the local calendar day. `steps`, `active_kcal`, `exercise_min`, `inhaler_usage` and `workouts` cover
  00:00–24:00. `inhaler_usage` (since 2026-10-26) is Health's Inhaler Usage count, for a limit habit's `health`.
  `resting_kcal` (since 2026-10-29) is Health's Resting Energy for the day (the Watch's basal burn), for the food
  targets' proposal.
- `sleep` is the night that **ended** that morning: the longest stretch of sleep that ends between 18:00 the
  evening before and 18:00 on `date`, with gaps under an hour counted as part of it. Naps are left out of it. `bedtime`
  is when sleep started, `wake` when it ended, `in_bed_min` = `wake` − `bedtime`, `asleep_min` = the sleep stages
  added up, `awake_min` = time awake in between. `deep_min`, `core_min` and `rem_min` are `null` without a Watch. `awakenings` (since 2026-12-20) is how many
  times sleep broke off in the night (the gaps between its stretches of sleep); missing from older builds.
- `naps` (since 2026-10-26; missing when there were none) is the day's other sleep: stretches that start after
  the night's `wake` (or midnight) and before the next midnight, 10 min to 4 h asleep, the same gap rule as the
  night; the next night (an early bedtime) isn't one.
- `resting_hr` (bpm) is Apple's resting heart rate for that day (worked out mostly while awake; often not there yet
  in the morning). `sleep_hr` (since 2026-10-30) is the average heart rate during that night's sleep stages (awake
  stretches left out), and `sleep_hr_low` the lowest average of 3 readings in a row (~15 min) in them; both need 6
  readings asleep. `hrv_ms` is the average HRV (SDNN, Apple's
  measure) during that night's sleep, or over the day if there's none from the night. `respiratory_rate`
  (breaths/min) and `wrist_temp_c` (absolute °C, Series 8 and later) are averages over the night. The server
  compares them with the user's own past numbers; Apple's "baseline" isn't available to apps.
- `workouts[].km` (since 2026-10-29) is the workout's distance, when it has one. `weight_kg` is the day's latest
  body mass, `vo2max` Apple's latest VO2 max estimate that day (mL/kg/min); both only on days with a sample. The food
  targets' proposal reads them.
- `workouts[].id` is the HealthKit workout UUID: stable, so re-sending the same workout is harmless.
- Heart rate (since 2026-10-30, for Strain; summaries, raw samples never leave the phone): `hr_minutes` is the day's
  minutes per 5-bpm bucket, `[bpm_floor, minutes]`, from 90 bpm up, buckets with no time left out. Each heart-rate
  sample counts until the next one, at most 10 min. `hr_hourly` is 24 averages (00:00 to 23:00, `null` for an hour
  with no sample), for the day chart. `max_hr` is the day's highest sample. `workouts[].avg_hr` and `max_hr` come from
  the workout's own heart-rate statistics.
- `moods` (since 2026-12-22, iOS 18+; missing when none was logged, and from older builds) is the day's State of
  Mind from Apple Health (logged in the Health app, Journal or on the Watch), oldest first, placed in the day by `at`
  (its local time). `kind` is `daily_mood` (how the day went) or `momentary_emotion` (a moment). `valence` runs from
  -1 (very unpleasant) to 1 (very pleasant), two decimals. `feeling` is Apple's classification of it, one of
  `very_unpleasant`, `unpleasant`, `slightly_unpleasant`, `neutral`, `slightly_pleasant`, `pleasant`,
  `very_pleasant` (the server works it out from `valence` when it's missing). `labels` are Apple's feelings
  (`calm`, `stressed`, `anxious`, `grateful`…: HKStateOfMind.Label in snake case) and `associations` what it was
  about (`work`, `family`, `self_care`, `current_events`…); each list missing when empty, and a word the app doesn't
  know yet is left out. An entry without a known `kind`, a numeric `valence` or an `at` with its offset is dropped;
  the rest of the day is kept. Coach reads them gently next to sleep and recovery, against the user's own usual
  (the health tool, the evening digest), never as a judgement or a diagnosis.

### Workout types

`strength`, `run`, `walk`, `hike`, `cycle`, `swim`, `hiit`, `yoga`, `pilates`, `core`, `dance`, `climb`,
`row`, `elliptical`, `stairs`, `cardio`, `martial_arts`, `sport` (team and racket sports), `other`. More may be
added; treat an unknown one like `other`.

### Endpoints

| Endpoint | Body / query | Response |
|---|---|---|
| `POST /v1/health/days` | `{"days": [Health day]}` (up to 90) | `{"ok": true, "saved": 7, "checked": [Habit]}`: `checked` = habits this upload checked through workouts |
| `GET /v1/health/days` | `?from=2026-10-01&to=2026-10-19` (both optional; default the last 30 days) | `{"days": [Health day]}`, newest first |
| `GET /v1/health/scores` | `?date=2026-10-19` (default today) | the day's Scores, below |
| `GET /v1/health/scores/history` | `?days=30&to=2026-10-19` (`days` 1–366, default 30; `to` default today) | `{"days": [{"date", "sleep", "recovery", "strain"}]}`: each day's three scores (`null` where there's none), newest first |
| `POST /v1/wake` | `{"at": "2026-10-19T07:42:10+02:00", "source": "shortcut", "day": Health day \| null}` | `{"started": true}`, or `{"started": false, "reason": "already"}` (`already`, `off`, `outside_hours`) |

- **Uploads replace by `date`.** A day that's sent again overwrites the stored one, because data arrives late
  (the Watch syncs the night after you wake, steps keep counting all day). So the app re-sends recent days:
  - on launch and on returning to the foreground: the last 7 days;
  - the first time (and whenever Health access is newly granted): the last 60 days, so baselines and "usual"
    numbers work from the first morning;
  - when HealthKit wakes the app in the background with new sleep or a new workout (right away) or new steps
    (at most hourly): the last 2 days.

### Scores

Three 0–100 numbers for a day, worked out by the server from the stored days (`scores.py`), so the app, Coach,
the digests and the widgets all see the same ones. Each compares the day with the user's own past (medians over
the weeks before), in the spirit of Whoop and Bevel. The formulas are Aide's own and may be tuned. They are not
medical advice.

```json
{
  "date": "2026-10-30",
  "sleep": {
    "score": 71, "asleep_min": 400, "need_min": 486, "debt_min": 58,
    "need": {"need": 486, "base": 458, "strain": 12, "debt": 16},
    "contributors": [
      {"key": "duration", "label": "Hours vs need", "value": "6h40 of 8h06", "score": 56, "weight": 50, "usual": "7h52", "diff_min": -72},
      {"key": "deep", "label": "Deep sleep", "value": "0h52 · 13%", "score": 80, "weight": 15, "usual": "0h58 · 12%", "diff_min": -6},
      {"key": "rem", "label": "REM sleep", "value": "1h39 · 25%", "score": 100, "weight": 15, "usual": "1h45 · 22%", "diff_min": -6},
      {"key": "efficiency", "label": "Time asleep in bed", "value": "91%", "score": 50, "weight": 5, "usual": "97%", "diff_min": null},
      {"key": "consistency", "label": "Bed and wake vs usual", "value": "bed 0h38 later, up on time", "score": 82, "weight": 15, "usual": null, "diff_min": null}
    ]
  },
  "recovery": {
    "score": 72, "level": "good", "calibrating": null, "flags": [],
    "contributors": [
      {"key": "hrv", "label": "HRV", "value": 61.5, "usual": 55.0, "unit": "ms", "score": 93, "weight": 30},
      {"key": "hrv_week", "label": "HRV, last 7 days", "value": 57.2, "usual": 55.0, "unit": "ms", "score": 74, "weight": 20},
      {"key": "sleep_hr", "label": "Heart rate asleep", "value": 47, "usual": 49, "unit": "bpm", "score": 82, "weight": 25},
      {"key": "sleep", "label": "Sleep", "value": 71, "usual": null, "unit": "%", "score": 66, "weight": 15},
      {"key": "load", "label": "Training load", "value": 1.12, "usual": 1.0, "unit": "×", "score": 59, "weight": 10}
    ]
  },
  "strain": {
    "score": 41, "trimp": 79.3, "estimated": false, "target": [55, 80], "rest_hr": 53, "max_hr": 192,
    "zones": [14, 22, 18, 6, 0], "zone_bpm": [123, 137, 150, 164, 178, 192],
    "workouts": [{"id": "A04C…", "type": "run", "minutes": 54, "strain": 38}]
  },
  "load": {"acute": 62.1, "chronic": 55.4, "ratio": 1.12, "label": "building", "acute_strain": 34, "chronic_strain": 31,
           "days": [40, 0, 55, 12, 61, 30, 41],
           "why": "The last 7 days averaged 34% strain a day, 12% more than your 4-week average of 31% (1.12×): 1–1.3× builds it."},
  "vitals": {
    "hrv_ms": {"value": 61.5, "usual": 55.0, "low": 49.2, "high": 60.8},
    "sleep_hr": {"value": 47, "usual": 49, "low": 47, "high": 51},
    "resting_hr": {"value": 52, "usual": 54, "low": 52, "high": 56},
    "respiratory_rate": {"value": 14.2, "usual": 14.0, "low": 13.6, "high": 14.4},
    "wrist_temp_c": {"value": 35.91, "usual": 35.88, "low": 35.73, "high": 36.03},
    "asleep_min": {"value": 400, "usual": 438, "low": 413, "high": 463}
  },
  "line": "Recovery 72% after 6h40 asleep: a good day to push, aim for 55–80% strain."
}
```
- **`sleep`** (`null` without a night): time asleep against the night's need 50% (each share of the need missed
  costs 2.5 times that: 90% of it scores 75, 80% scores 50), deep share of the night 15% (full at 15%, none at 5%), REM
  share 15% (full at 23%, none at 10%), asleep / in bed 5% (full at 97%, none at 85%; the Watch's "in bed" is mostly
  the sleep itself, so this is nearly always high), and bedtime and wake against the medians of
  the 14 nights before 15% (their average offset: full within 20 min, none at 2 h; needs 5 nights). A part without
  data (no stages, no history) is left out (`score` and `value` `null`) and the rest re-weighted. Since 2026-10-30
  each part has its **`usual`**, written like `value` (the median of the 30 nights before: time asleep, deep and REM
  with their share, asleep / in bed; null for consistency, which is already against the usual, and with fewer than 5
  nights), and **`diff_min`**, the night's minutes minus the usual (duration, deep, REM; else null).
  Weights were 45/15/15/10/15 before 2026-10-30, and a missed need cost twice its share.
  **`need`** is learnt from the user's own nights, as Oura does: `base` is the mean of up to 90 nights before with the
  shortest and longest 10% left out, kept within 7h30–9h30 (8h with fewer than 14 nights); `strain` adds 0.3 min per %
  of the day before's strain (Whoop: a hard day asks for more); `debt` is half of what the 3 nights before were short
  of `base`, net of what they were over, at most 45 min. `need_min` is their sum (`need.need`). `debt_min` is the net
  shortfall against `base` over the last 3 nights, this one included.
- **`recovery`** (`null` without last night's `hrv_ms`, and since 2026-12-30 for today until its `sleep` is uploaded or
  it's 15:00, `vitals`' night numbers with it: half a night's HRV isn't a morning's): ln HRV (30%), the 7-day mean of ln HRV against the rolling
  7-day means of the 60 days before (`hrv_week`, 20%; Plews and Buchheit: the week's trend says more than one
  morning; needs 4 of the 7 days), heart rate asleep (`sleep_hr`, 25%, lower is better; as Oura and Whoop read the
  night; `resting_hr`, Apple's resting HR, in its place until 14 days have `sleep_hr`), the sleep score (15%) and the training load's
  ratio (`load`, 10%: up to 1.05 costs nothing, each 0.25 above it is a spread), each as how far it is from the
  user's usual (median and spread of the 60 days before) and combined into a score where a usual night lands around
  60. A part without data is left out and the rest re-weighted. While fewer than 14 days of HRV are
  stored: `score` and `level` `null`, `calibrating: {"days": 9, "needs": 14}`. `flags`: `respiratory_rate` (1 or more
  breaths/min above usual) and `wrist_temp` (0.5 °C or more above), each caps the score at 50. `level`: under 34
  `low`, under 67 `normal`, else `good`. A contributor's `score` is that part alone on the same scale.
- **`strain`** (`null` without a stored day): cardio load from heart rate. Banister's TRIMP over `hr_minutes`
  (heart-rate reserve from `rest_hr`, the 30-day median resting HR, to `max_hr`: the middle of the 3 highest workout
  maxes of 90 days, so one strap spike doesn't count, else the day max, never under 208 − 0.7 × age from the food
  profile), counting only time above 40% of the reserve; `score` = 100 × (1 − e^(−TRIMP/150)). Without `hr_minutes`, from the workouts (`avg_hr` × minutes, else
  kcal / 5) and `estimated: true`. `target` is the day's band from recovery (`good` 55–80, `normal` 35–60, `low`
  10–35; `null` without recovery). `zones` are minutes in 50–60, 60–70, 70–80, 80–90 and 90–100% of the reserve;
  `zone_bpm` is where zones 1–5 start in bpm, then `max_hr`.
  Each workout carries its own `strain`.
- **`load`**: the last 7 days' average TRIMP against the last 28's, **up to the day before** (since 2026-10-30: a
  day under way counted as a rest day, so every morning looked like detraining); `ratio` under 0.8 `detraining`, under
  1.0 `maintaining`, up to 1.3 `building`, above `overreaching`. `null` with fewer than 14 days stored in the 28.
  Since 2026-10-30: `acute_strain` and `chronic_strain`, the two averages as strain %; `days`, those 7 days' strain,
  oldest first (null for a day not stored); `why`, one sentence saying what the label rests on.
- **`vitals`**: each night number with its usual (median of the 60 days before) and usual range (`low`–`high`,
  one spread either side), for the app's gauges. `usual`, `low` and `high` are `null` with fewer than 14 days.
- **`line`**: one sentence from code, no model call.

### Coach's take

`POST /v1/health/insight` `{"kind": "sleep" | "recovery" | "strain", "date": "2026-10-30"}` (`date` optional,
default today) → `{"kind", "date", "text"}`: a few plain sentences from Coach on what drove that score, the pattern
behind it over the last weeks, and one thing to do. One model call (the background engine) with the day's scores,
30 days of them, 14 raw days and Coach's memory; nothing is stored. 502 when the model doesn't answer. Asked for
from the score's page, never on its own.

### Weight

Since 2026-10-29. The user's weight from two places: Apple Health (each day's `weight_kg`, as uploaded) and readings
logged through Aide (in chat, "72.4 this morning", or the app's Log weight). A day's reading is the last one logged
through Aide that day, else Health's. The phone writes Aide's readings to Health itself, like a limit habit's counts.

| Endpoint | Body / query | Response |
|---|---|---|
| `GET /v1/health/weight` | `?days=90` (1–366) | `{"readings": [Reading], "summary": Summary, "logged": [Logged]}` |
| `POST /v1/health/weight` | `{"kg": 72.4, "at": "2026-10-29T07:40:00+01:00"}` (`at` optional, now; needs a UTC offset) | `{"weight": Logged, "summary": Summary}`; 400 outside 25–300 kg or in the future |
| `DELETE /v1/health/weight/{id}` | | `{"ok": true, "summary": Summary}`; 404 when it's gone |

- **Reading:** `{"date": "2026-10-29", "kg": 72.4, "source": "aide", "id": 3}`, one a day, oldest first; `source`
  is `aide` (with its `id`) or `health`.
- **Logged:** `{"id": 3, "at": "2026-10-29T06:40:00+00:00", "kg": 72.4}`, every reading logged through Aide in the
  last 90 days, oldest first. **The app mirrors these to Health** as Body Mass samples carrying the id in their
  metadata (`AideWeight`): it adds the missing ones and deletes its own samples whose id isn't listed any more. It
  never touches other samples. It does this on launch, on foreground and on a silent `sync` push (each change here
  sends one).
- **Summary:**
  ```json
  {"latest": {"date": "2026-10-29", "kg": 72.4}, "days_since": 0, "average_kg": 72.25, "change_kg": -0.3,
   "rate_kg_week": -0.1, "goal": "gain", "pace_kg_week": {"low_kg": 0.04, "high_kg": 0.09}, "verdict": "below"}
  ```
  - `average_kg` is the mean of the last 7 days' readings.
  - `change_kg` is that average against the one 3 weeks before.
  - `rate_kg_week` is the slope of a straight line through the last 28 days' readings. It needs 3 readings at least
    14 days apart.
  - `pace_kg_week` is what the food goal (`profile.goal` on the targets) wants:
    - gain: +0.06–0.12% of the weight a week, which is 0.25–0.5% a month;
    - lose: −0.75 to −0.25%;
    - keep and perform: ±0.06%.
  - `verdict` is `below`, `on_track` or `above`, with 0.06% a week of slack either side for the scale's noise.
  - Any of these is `null` without the data. `latest` and `days_since` are null when there's no reading in the last
    year.
- **The targets.** `GET /v1/food/targets` carries the same `summary` as `weight`. Coach's proposal gets the
  trend and corrects the base from it when it has been off for about 3 weeks (for gain with the average falling,
  about +150–200 kcal).
- **Coach** has `log_weight`, `weight_trend` and `delete_weight` (queued). A starting watch, "Weigh-in" (Mondays at
  08:30), speaks up only when there's no reading in the last 7 days or the trend is off the goal.

### Bedtime

Since 2026-11-03 (#53). A steady wake time is the anchor and the bedtime is what moves: waking at about the same
time every day counts as much as the hours.

- **The wake time.** One set in the settings, else the median wake of the last 28 mornings of the same kind
  (weekdays, Saturday and Sunday mornings apart; both kinds when one has fewer than 5), rounded to 5 minutes, else
  07:30. Wakes after 14:00 aren't counted.
- **An early start.** The first timed calendar event before noon that morning: when to leave for it (the wake
  briefing's way: Maps from home, arriving 10 minutes early; without Maps, the event's start) less `ready_min`. If
  that's before the usual wake, the wake moves to it (3 hours at most). A late start never moves it later. Since
  2026-12-29, with the phone over 20 km from home (a fix of the last 18 hours), it's when to leave from there; when
  they may still go home tonight (home under 100 km away, or nearer to the event) the earlier of the two counts, until
  the next plan finds the phone at home. `why` then says "to leave at 6:40 from where you are now (train, 90 min)".
- **The bedtime** is the wake less the night's sleep need (`need`, as in the sleep score: learnt from the nights,
  plus the day's strain and recent shortfall), less the usual minutes awake during the night (the median of the
  last 30 nights, at most 60; 20 before there are 5), less 15 minutes to fall asleep; rounded down to 5 minutes.
- **The evening.** `lead_min` before the bedtime the server starts the `bedtime` Live Activity (see Live
  Activities), or sends a `bedtime` push when there's no start token or `bedtime` is off in `/v1/live/settings`.
  One a night; a nudge more than 30 minutes late (the server was off) isn't sent. With `wind_down` on it also adds a
  one-off Screen Time lock titled "Bedtime" from the bedtime to the wake time (by Coach; not when another lock
  already holds then), which then behaves like any lock (its own `lock` countdown, the Mac enforces it).
- **The plan** is worked out again every 30 minutes until the nudge goes, then kept as it was. From noon it's for
  tomorrow morning, before noon for this one (still up at 1:00 is still last night).
- **The morning after.** The wake briefing's greeting may say how close the night came to the plan (only when
  well off); Coach's `sleep_plan` sees the last 7 nights against theirs, to notice a drift. A plan worked out
  after its bedtime isn't judged.
- **The evening digest** has a `bedtime` section (see Digest).

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/health/bedtime` | | `{"tonight": Plan \| null, "settings": Settings, "usual": {"weekdays": "07:15", "weekends": "09:00"}, "nights": [Night]}` |
| `PATCH /v1/health/bedtime/settings` | any of the settings | `{"tonight": Plan \| null, "settings": Settings, "usual": …}`; 422 for a bad value or an unknown key |

- **Settings:** `{"enabled": true, "wake_weekdays": null, "wake_weekends": "09:00", "ready_min": 45,
  "lead_min": 45, "wind_down": false}`. `wake_*` are "HH:MM", or null to learn them; `ready_min` (getting up to
  leaving) and `lead_min` (the nudge before the bedtime) are 0–180. `tonight` is null while `enabled` is false.
  `usual` is what was learnt (null with too few nights).
- **Plan:**
  ```json
  {"date": "2026-11-04", "bedtime": "2026-11-03T22:30:00+01:00", "asleep_by": "2026-11-03T22:45:00+01:00",
   "wake": "2026-11-04T06:35:00+01:00", "usual_wake": "07:15", "wake_source": "learnt", "earlier_min": 40,
   "event": {"title": "Exam", "start": "2026-11-04T08:00:00+01:00", "leave": "2026-11-04T07:20:00+01:00",
             "how": "tram, 30 min", "from": "home"},
   "need_min": 450, "need": {"need": 450, "base": 450, "strain": 0, "debt": 0}, "awake_min": 20,
   "nudge_at": "2026-11-03T21:45:00+01:00", "wind_down": false,
   "why": "In bed by 22:30 to get 7h30 asleep before 8:00 Exam: up at 6:35, 40 min earlier than usual."}
  ```
  `date` is the morning it ends on. `wake_source` is `set`, `learnt` or `default`. `event` is the morning's first
  timed event before noon, or null (`leave`, `how` and `from` null without Maps); `from` (since 2026-12-29) is where
  `leave` is counted from, `home` or `phone` (where the phone is tonight, away from home). `earlier_min` is how much it moved the
  wake (0: it didn't).
- **Night:** `{"date": "2026-11-03", "planned_bedtime": "…", "planned_asleep": "…", "planned_wake": "…",
  "asleep": "…", "wake": "…", "asleep_off_min": 25, "wake_off_min": 5, "need_min": 450, "asleep_min": 432}`, newest
  first, the last 7 mornings with a plan and a night; `*_off_min` positive is late.
- **Coach** has `sleep_plan` and `set_sleep_plan`.

### Nudges

Since 2026-11-23 (#84). Nudges from the devices themselves, only while you're there using one (each device decides
that; nothing goes out to an idle or sleeping one). Nudges only, except a short lock off task (below, since
2026-11-25); Bedtime's own lock is never touched.

- **Bedtime:** while still active near tonight's bedtime (the plan above), firmer as it comes: an hour before ("Start
  wrapping up"), half an hour before ("Save and close what you're on"), ten minutes before ("It's time to sleep: stop
  what you're doing"), then every ten minutes up to three hours after the bedtime. A step not shown while you were
  away is shown when you come back within its window (until the next step). Answers: `snooze` (quiet 10 min) and
  `going` (quiet 20 min; then the repeating ones go on if you're still there).
- **Off task:** while an event that asks for focus is on (any timed event in the study calendar, or one with
  `#focus` in its title or notes) and what's in front is on the app list named **Work** (its `mac` entries on the
  Mac; this phone's pick of that list on the phone): one nudge after a minute off task, one more after fifteen minutes
  more. Answers: `back` (the course's page, or back to work) and `not_now`. Since 2026-11-25, fifteen minutes more off
  task, unless `again` was answered `back`: step `lock`, and the server makes a 15-minute one-off lock on the Work
  list (`agent: "coach"`, not strict, "Off task: <event>"), once per event whichever device sends it first, none while
  a focus session is on. The devices fetch the locks again and hold it as any lock; "Locked for 15 min" is shown.
- **Quiet:** during a call (the Mac's microphone in use), while a focus session is on (`focus`), and for bedtime while
  a timed `other` event is on (a film night).
- **On the Mac** (Aide Guard, or the app while the Guard isn't running): Pebble over the front app's Dock icon with
  the step's words, or "You're on youtube.com: the calendar says Study Macro until 17:00". It stays up until it's
  answered, or until the nudge is no longer due. "There" is touched in the last 2 minutes, or a video playing.
- **On the phone:** a notification, with the answers as its actions. DeviceActivity says the phone is in use: an
  event every 2 minutes of use from an hour before bedtime (of what's picked under Share with Aide, else of
  everything: until 2026-12-30 nothing picked meant no nudges), and for each of the next 3 focus events a minute, then
  16 minutes, and 31 (the lock step) on that list's apps. The phone can't name the app or see a call, so its off-task nudge names the event
  only. With no pick for that list on the phone there are none off task, and the Rules page says so.
  What's shown waits on the phone until it can be sent.
- **Who sees them:** Coach (the evening digest, `sleep_plan`) and Professor (`study_plan`, the study week) get them as
  data.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/nudges` | | `{"bedtime": Bedtime \| null, "events": [Event], "list": {"id": 1, "name": "Work", "mac": ["site:youtube.com"]} \| null, "focus": false}` |
| `POST /v1/nudges` | a Nudge | the Nudge as kept (a `lock` step's with `"lock"`: the Lock made, or null when none was); `422` for a bad kind, step, device or answer |

- **Bedtime:** `{"date": "2026-11-24", "bedtime": "…", "wake": "…", "steps": [{"step": "hour", "at": "…", "until": "…",
  "title": "An hour to bed", "body": "Start wrapping up: in bed by 0:00."}, …]}`, null while there's no plan (Bedtime
  off) or after its last step. `step` is `hour`, `half`, `now` or `late` (one every ten minutes from the bedtime).
- **Event:** `{"id": "…", "title": "Study Macro", "start": "…", "end": "…", "kind": "study", "course": {"id": 4,
  "name": "Macroeconomics"} | null}`, timed events on now or starting in the next 24 hours, by start. `kind` is
  `study`, `asked` (`#focus`, taken out of the title) or `other`. `course` is the course the title names (its name, a
  review session of it, or a word starting a word of its name), else null.
- **Nudge:** `{"key": "mac-bedtime-2026-11-24-late-0010", "device": "mac" | "phone", "kind": "bedtime" | "offtask",
  "step": "hour" | "half" | "now" | "late" | "first" | "again" | "lock", "at": "…", "night": "2026-11-24", "app": "YouTube",
  "event": "Study Macro", "event_start": "…", "event_end": "…", "course_id": 4, "answer": null}`. `key` is the
  device's own: sending it again (with the answer, once there is one) updates the same nudge. `night` (bedtime) is the
  plan's `date`; `event*` and `course_id` are for off-task ones. `answer` is `snooze` or `going` (bedtime), `back` or
  `not_now` (off task), or null. Kept 120 days.

### Wake-up briefing

A digest of kind `wake`, sent once per day when the user gets up. It comes **in addition to** the scheduled
morning digest, which runs at its time as before.

- **Wake signals.** Either of these, whichever comes first:
  1. `POST /v1/wake` from the app. iOS runs it from a Shortcuts automation (Sleep → "Waking Up" → Aide "I'm up").
     `day` is today's Health day if the app could read it (it can't while the phone is locked); it's saved as if
     it came from `/v1/health/days`. `source` is `shortcut` or `app` (the "I'm up" action run by hand).
  2. A `/v1/health/days` upload whose entry for today has `sleep.wake` in the last 3 hours. That counts as a
     wake-up at `sleep.wake`, so the briefing still comes without the Shortcut, just later (when the Watch syncs).
- **Once a day.** The first wake signal of a local day starts the briefing. Later ones return `already`. A signal
  outside 03:00–15:00 local returns `outside_hours`, and with `wake.enabled` false in the digest settings it
  returns `off`.
- **Waiting for the sleep data.** If there's no sleep for today yet when the signal comes, the server waits up to
  10 minutes for an upload that has it, then goes ahead anyway. The sections are live, so the sleep card appears
  in Details once the night arrives, even if the greeting didn't mention it.
- **Contents:** the `daily` sections for today (calendar, mail since last evening, reminders, habits), with
  `sleep` and `recovery` first. The greeting is spoken and knows the time: when you got up, how you slept compared
  with usual, recovery in a few words (since 2026-12-30, when it's low and something hard is still ahead, what to
  change too: this took the place of the "Recovery check" watch), then what's next and when to leave. Example: *"Morning. You're up at 8:10
  after 6h40, a bit under your usual, and your body looks recovered. Lecture at 9:30 in Città Studi: leave by 8:55
  by tram. Giulia replied about Saturday."* Travel time comes from Google Maps when the next event has a location
  and Maps is set up; otherwise the greeting just gives the time. The trip starts from home (the address in the
  assistant's memory if there is one, else the server's configured one) and aims to arrive 10 minutes before the
  event starts; leave-by times are rounded down to 5 minutes. The server asks for walking and public transport:
  if the walk is 35 minutes or less the greeting can give both ("walk: leave by 8:50, tram: leave by 9:05"),
  otherwise transit only. If memory says how the user gets to that place ("I always walk to uni"), only that
  way is used.
- **Delivery:** a `digest` push with `"digest": "wake"` (title "Good morning"), like the scheduled digests.
- **Opening it:** `POST /v1/conversations` with `{"digest": "wake"}` uses today's wake greeting. If there's none
  today, it does what `daily` does. `GET /v1/digest?kind=wake` returns the latest one (`404` before the first).

### In chat

The assistant gets a read-only `health` tool over the stored days: each day's scores (the same as
`/v1/health/scores`), sleep, resting heart rate, HRV, steps and workouts for a date range, with averages, the last
day's `line` and cardio load, so "how did I sleep this week?" or "when did I last work out?" works.
Its answers are plain text; there are no health attachments yet.

## Today

`GET /v1/today` (optional `?date=YYYY-MM-DD`, default today) →
```json
{
  "date": "2026-10-18",
  "events": [
    {"id": "df2c…@aide", "title": "Drive to Malpensa", "calendar": "Transport",
     "start": "2026-10-18T14:00:00+02:00", "end": "2026-10-18T19:00:00+02:00",
     "all_day": false, "location": "Malpensa Airport", "notes": "", "recurring": false, "color": "#1BADF8"}
  ],
  "reminders": [ /* Reminder objects due that day or overdue and not completed */ ]
}
```
All-day events have `"all_day": true`, and `start`/`end` are dates, with `end` **exclusive**. `notes` (since
2026-10-29) is the event's notes, `""` when it has none. `color` (since 2026-10-29) is its calendar's colour in
iCloud as `#RRGGBB`, `null` when iCloud gives none; the same on every event object (cards, `/v1/events`, a plan's
items).

### Events and plans

Since 2026-10-29 (#25): the chat's events card is a week view, and its events can be opened, moved and deleted.

`GET /v1/events?from=YYYY-MM-DD&days=7` (`from` defaults to today, `days` 1 to 42) → `{"from", "days", "events":
[event]}`, every calendar's events in those days, in time order: what the week card shows around its own.
`502` when iCloud doesn't answer, `503` with no calendar.

`PATCH /v1/events/{id}` with `{"start", "end"}` (local `YYYY-MM-DDTHH:MM`, or dates for an all-day event, `end` then
its last day) → the event, moved. `DELETE /v1/events/{id}` → `{"ok": true}`. These are the user's own taps on the
event's sheet, so they run at once (logged in Activity as `confirmed`). `409` for a recurring event (the Calendar app
does those), `404` for an unknown one, `400` for an end before the start.

**Plans.** An agent (Secretary, or Professor for review sessions) proposes several events at once with
`propose_events`. They come as `events` card items with `"change": "proposed"` and:
- `plan`: the plan's id, `ep_…`; the item's own `id` is `ep_…-1`, `ep_…-2` …;
- `status`: `"proposed"`, `"added"` or `"dropped"`; `/v1/history` gives it as it is now;
- `event`: the calendar event's id once added, else `null`;
- `error`: why the last Add of it failed, when it did (it stays `proposed`).

Nothing is in the calendar until the user taps Add, which is the confirmation (as with a mail draft's Send), except a
confirmed booking found in mail, which goes in by itself (since 2026-12-29, see Mail finds):
- `POST /v1/plans/{plan}/add` with `{"items": ["ep_…-1"]}` (or no body: every item still proposed) → `{"events":
  [the plan's items]}`. A review session's item (`Study: <course>`, `Practice: …` or `Review: …`, its `kind`) goes in
  as a review session of that kind (see Quizzes and review sessions).
- `POST /v1/plans/{plan}/drop` with the same body → `{"events": [...]}`: those won't be added.
- The chat's agent is told what was added or removed. `404` for an unknown plan or item.

**The app's Today page** (since 2026-10-26, #21) is built from these, each part loading on its own, so one slow
source (the calendar, mail) doesn't hold up the rest. There is no endpoint just for it.
1. The latest digest: `GET /v1/digest?kind=latest`.
2. Waiting for you: `GET /v1/approvals` (actions, proposed objectives, notebook proposals, mail drafts, the writer).
3. Habits and objectives: `GET /v1/habits` and `GET /v1/objectives` (Today / Week / Month).
4. Notes from the team: `GET /v1/activity?kind=routine,watch`, then the whole feed (`GET /v1/activity`).

`POST /v1/reminders/{id}/complete` with `{"completed": true}` (false: not done after all) → the Reminder object.
For the Today widget's tick box, which can't reach Apple Reminders: the server marks it (`modified_at` now, so it
wins the next sync) and sends a silent `sync`, so the app ticks it in Apple Reminders too. `404` for an unknown id.

## Reminders

The server keeps the master list. Apple Reminders on the phone is a mirror the app keeps in sync, and only the app can write to it.

### Reminder object

```json
{
  "id": "6f1c2e…",                       // server id (UUID). Never changes.
  "title": "Call the dentist",
  "notes": "",
  "due_at": "2026-10-20T17:00:00+02:00", // or null: no due time
  "completed": false,
  "apple_id": "x-apple-reminder://…",    // EKReminder.calendarItemExternalIdentifier, or null if not on the phone yet
  "modified_at": "2026-10-18T11:20:00Z", // when the content last changed, on either side (UTC)
  "deleted": false,                      // tombstone: delete it on the phone too
  "list": "Groceries",                   // its Apple Reminders list, by name; null: the default list
  "location": {                          // or null: no place (#56, 2026-12-22)
    "name": "Home",                      // shown in the alert ("Arriving: Home")
    "lat": 45.0703, "lon": 7.6869,
    "radius_m": 150,                     // or null: the system's own radius (EventKit's 0)
    "proximity": "arrive"                // "arrive" or "leave"
  }
}
```

**Location reminders** (#56): a reminder with a `location` alerts on arriving at the place or leaving it, with or
without a due time too. The app writes it to Apple Reminders as an `EKAlarm` with an `EKStructuredLocation`
(`geoLocation`, `radius`) and `proximity` `.enter` or `.leave`, so the Reminders app fires it with Aide closed and
no server in the way (Reminders' own location access, not Aide's). The app reads such an alarm back as `location`,
so a place set in Apple Reminders comes to the server too; a proximity alarm with no coordinates (Reminders'
"getting in the car") is left alone and not sent. The agents set one in chat (`create_reminder` and
`update_reminder` take `place`: "home" is `AIDE_HOME_ADDRESS`, "here" the phone's last fix, anything else an
address or a place found on Google Maps, near the phone; `place_name`, `when`: arrive | leave, `radius_m`,
`clear_place`). The server's fallback push is for due times only: a place reminder that never reached the phone
can't alert.

### Sync

`POST /v1/reminders/sync`
```json
{
  "cursor": "1712",   // from the previous sync; null on the first sync
  "lists": ["Reminders", "Groceries"],  // every Apple Reminders list on the phone, in its order
  "default_list": "Reminders",          // where reminders without a list go
  "changes": [        // reminders changed on the phone since the last sync
    {"id": "6f1c2e…" , "apple_id": "x-apple-…", "title": "…", "notes": "", "due_at": "…",
     "completed": true, "modified_at": "2026-10-18T11:25:03Z", "deleted": false, "list": "Reminders"},
    {"id": null, "apple_id": "x-apple-…", "title": "Buy milk", "notes": "", "due_at": null,
     "completed": false, "modified_at": "2026-10-18T11:26:10Z", "deleted": false, "list": "Groceries"}
  ]
}
```
- `id: null` means it was created on the phone. The server assigns an id and returns it.
- `modified_at` comes from `EKReminder.lastModifiedDate`.
- `location`: the reminder's place from its alarms, or `null` when it has none. A change without `location` (an app
  from before places) leaves the place as it is.
- A reminder deleted on the phone is sent with `"deleted": true` and its `id`.

→ `200`
```json
{
  "cursor": "1720",
  "reminders": [ /* every reminder changed on the server since the request's cursor,
                    plus every reminder from `changes` in its final form (with ids) */ ]
}
```

**What the app does with the response:** for each reminder, create, update or delete the matching EKReminder (match by `apple_id`, or create it if `apple_id` is null). Give it an absolute EKAlarm at `due_at` and, with a `location`, one location alarm (see above), and send the new `apple_id` back in the next sync. Then store `cursor`.

**Conflicts:** if both sides changed the same reminder, the newer `modified_at` wins. Deletion beats edits.

**When to sync:** on app launch, on returning to the foreground, after every chat reply (the assistant may have created reminders), and on pull-to-refresh.

**Which lists:** every Apple Reminders list. Each reminder carries its list by name (`list`), so the agents can
put one in a list ("milk to Groceries"), move it, or look at one list. The app sends `lists` and `default_list`
with every sync, and the agents may only use those names. Moving a reminder to another list on the phone is a
change like any other. A reminder with `list: null`, or a list the phone no longer has, goes to `default_list`
(the one chosen in Settings, else the system default), and the app then reports where it went. A change without
`list` (an app from before lists) leaves the reminder's list as it is, and a sync without `lists` keeps the last
ones.

**Notification rule (server side):** at `due_at`, if a reminder is still not completed and has no `apple_id` (it never reached the phone), the server sends a `reminder` push (see Push), once. Otherwise Apple Reminders notifies, and the server stays quiet.

**Silent sync:** whenever reminders change on the server, it also sends a silent `sync` push, so the phone syncs (and sets the alarms) without the app being opened. iOS may delay or drop silent pushes, so the triggers above still apply.

## Transit (GTT)

Turin's buses, trams and metro: live arrivals and tram alerts, a push like "Tram 4 in 7 min: leave now". The server
reads GTT's timetable (rebuilt every night) and its live feed; the agents (Aide and Secretary) answer "when's the next
4?" and set alerts in chat. The app shares the phone's location, so an alert knows the walk to the stop, and lists the
alerts in Settings. Off with `AIDE_GTT=0` on the server: the alert endpoints are then `404`.

### Location

| Endpoint | Body | Response |
|---|---|---|
| `POST /v1/location` | `{"lat": 45.0625, "lon": 7.6756, "accuracy": 12, "at": "2026-10-22T08:01:00+02:00"}` | `{"ok": true}` |

- `accuracy` in metres, optional. `at` is when the fix was taken, with its offset (default now); a fix older than the
  one the server has is ignored. Only the latest fix is kept.
- The app sends one when iOS reports a significant move (about 500 m, also with the app closed), when it comes to
  the foreground, and when a silent `location` push asks for one (see Push). That needs "Always" location access.
- An alert that fires "when it's time to leave" wants a fix under 10 minutes old: while it's watching, the server
  asks for one (a `location` push) at most every 5 minutes. Without any fix it assumes a 5 minute walk and says so.
- Since 2026-10-27, **while a tram Live Activity is on** the app follows the phone closely (background location
  updates, the blue pill in the status bar) and sends a fix every 20 s or so, or after 40 m, until the last tram
  activity ends. The server uses fixes under 2 minutes old and 200 m accuracy to follow the user (see Live
  Activities, `tram`).

### Departures

`transit_arrivals` in chat comes with a `departures` attachment: a Board per stop with something coming.
Since 2026-11-02, when the user asks in order to catch one ("when's the 10?"), the same call also starts the tram's
countdown (a `right_away` one-off alert for the stop and line they can make), with no need to ask for it.

```json
{
  "id": "1687:4:Politecnico",
  "stop": {"id": "1687", "code": "253", "name": "Porta Nuova"},
  "at": "2026-10-22T06:00:00Z",
  "distance": 180, "walk": 170,
  "line": "4",
  "to": {"name": "Politecnico", "stops": ["812", "813"]},
  "lines": [
    {"line": "4", "vehicle": "Tram", "towards": "Falchera",
     "arrivals": [
       {"at": "2026-10-22T06:07:00Z", "scheduled": "2026-10-22T06:05:00Z", "live": true, "delay": 120,
        "to_at": "2026-10-22T06:32:00Z", "to_stop": "813"},
       {"at": "2026-10-22T06:15:00Z", "scheduled": "2026-10-22T06:15:00Z", "live": false, "delay": null}
     ]}
  ]
}
```
- `at`: when the board was made. `distance` (metres) and `walk` (seconds) from the phone's last fix (under 2 hours
  old, stop under 2 km away), else null.
- `line`: the line asked for, or null. `to`: where the user is going (null if not asked): only lines that get there
  without a change are kept, and each arrival has `to_at` (the delay carried on) and `to_stop` (the sign's number).
- `lines`: by line and direction, soonest first, up to 4 arrivals each. `at` is expected (live delay included),
  `scheduled` the timetable; `live` false means timetable only, `delay` seconds late (negative early), null then.
- `vehicle`: `Tram`, `Bus`, `Metro` or `Train`.

| Endpoint | Query | Response |
|---|---|---|
| `GET /v1/transit/departures` | `stop` (the board's stop id), `line`, `to` (stop ids, comma-separated), `to_name` | a Board |

The app refreshes a card on screen with it (every 30 s or so), from the card's own `stop.id`, `line`, `to.stops`
and `to.name`. `404` for an unknown stop or GTT off, `400` for an unknown line.

| `GET /v1/transit/nearby` | | `{"boards": [Board], "fix_at": "2026-10-22T08:01:00+02:00" \| null}` |

For the departures widget: Boards for the 2 stops nearest the phone's last fix (under 2 hours old, stops within
400 m, nearest first; each side of the road counts, so it's often both directions) that have something in the next
hour. No usable fix: `boards` empty and `fix_at` the old fix's time or null. `404` with GTT off.

### Tram alerts

An alert watches one line at one stop (each side of the road is its own stop, with the number on its sign):

- **Commute** (`days` set): on those ISO weekdays (`[]` every day), the first tram from about `time` (5 min before
  it at the earliest). Watched from 30 min before `time` to 30 min after; at most one push a day.
- **One-off** (`days` null, `once` true): the next tram (watched for 2 hours), or the first from about `time` (today,
  or tomorrow if that's gone). Deleted once it fires or ends. Since 2026-10-27 a one-off asked for again (same stop,
  line and time) isn't added twice: the one waiting is kept, watching from now. `right_away` (true only on one-offs
  set with "start the live activity") starts the countdown at once for the next tram the user can make, instead of
  when it's time to leave.
- **One countdown per tram** (since 2026-10-27): an alert that fires while a tram countdown is already on for its
  line at its stop (two alerts for the same tram: a leave-now one and one set in chat) doesn't start another; it's
  done. Countdowns being followed survive a server restart.
- **When:** `minutes` null pushes a few minutes before it's time to leave: when the tram is the walk from the phone
  to the stop, plus 3 minutes at the stop (2 before 2026-11-02), plus 3 to get going, away. So
  "Tram 4 in 10 min: leave in 3 min", or "leave now" when that's under a minute. A tram you can't reach in time is
  skipped. `minutes: 10` pushes when it's 10 minutes away.
- Times are live from GTT where it has them (a trip's delay carried on to the later stops), else the timetable,
  and the push says which, and whether GTT's live feed is down. It also says where the tram is ("3 stops away, near
  Politecnico", or when it leaves its first stop).

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/transit/alerts` | | `{"alerts": [alert]}` |
| `PATCH /v1/transit/alerts/{id}` | any of `{"time": "08:20", "days": [1,2,3,4,5], "minutes": 10 \| null, "enabled": false}` | the alert |
| `DELETE /v1/transit/alerts/{id}` | | `{"ok": true}` |

Alerts are made in chat ("every weekday tell me when to leave for the 4 at Porta Nuova around 8:10"); the app lists,
edits and deletes them.

```json
{
  "id": 1, "line": "4", "vehicle": "Tram", "towards": ["Falchera"],
  "stop": {"id": "1687", "code": "253", "name": "Porta Nuova"},
  "time": "08:10", "days": [1, 2, 3, 4, 5], "once": false, "minutes": null, "enabled": true, "event": null,
  "right_away": false,
  "summary": "Tram 4 at Porta Nuova (stop 253), towards Falchera: Mon–Fri around 08:10, when it's time to leave"
}
```
- `vehicle` is `Tram`, `Bus`, `Metro` or `Train`, `towards` the line's directions from this stop. `summary` is the
  whole alert in a line, for the list.
- `event` (since 2026-10-26): the calendar event a leave-now alert was set for, as `"Macroeconomics at 09:30"`, else
  null. Its push ends with "For Macroeconomics at 09:30."

### Leaving for an event

Since 2026-10-26 the server sets tram alerts for the calendar by itself: for a timed event with a place in the next 3
hours, it asks Maps for the ways there by transit from where the phone is (to be there 10 min early). An event with
no place takes it from memory when the notes say where such events are (a lecture: the uni). Of the ways whose first
ride is a GTT line, it takes the one leaving latest on the line memory says the user prefers there ("I take the 10 to
uni"), else on a frequent line (at least 4 an hour at that stop), else the latest. When leaving for it is under 45 minutes away, it sets a one-off alert for that line at that stop around its
departure, with `event` set, and the alert pushes "Tram 4 in 7 min: leave now" as any other
(live times, the walk from the phone, the Live Activity). Until then the way is looked up again every 10 minutes, or
after a 300 m move.

- One alert per event. Deleting it in the app is final for that event; an event that moves or is deleted takes its
  alert with it.
- None when the phone is within 500 m of the place or over 20 km away, when a note in memory says the user walks,
  drives or cycles there, when the first ride isn't GTT's (a train), or when one of the user's alerts for that line
  already watches that time.
- Only uni (since 2026-11-12): an event gets an alert only when it's in the study calendar (`AIDE_STUDY_CALENDAR`,
  the lectures) or a note in memory says the user goes to its place by transit; everywhere else the user drives. A
  way asked for (`leave_for`) is answered anywhere.
- Not going: the countdown of an alert with `event` has a Not going button, `POST /v1/transit/alerts/{id}/not-going`.
  The alert goes and its countdown ends; for leave-now's own alerts, that day's other events at the same place get
  none either.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/transit/settings` | | `{"calendar": true}` |
| `POST /v1/transit/alerts/{id}/not-going` | | `{"ok": true, "today": true}` (`today`: it was leave-now's, so the day's other events there are skipped too). `404` no such alert |
| `PATCH /v1/transit/settings` | `{"calendar": false}` | the settings |

`calendar` (default true) turns the event alerts on or off. `404` when the server can't make them (GTT off, or no
calendar or Maps key).

## Screen Time

Locks shield the phone's apps on a schedule or for a while (since 2026-10-27, #23). The server keeps the locks; the
phone sets them itself with Apple's Screen Time API (DeviceActivity and ManagedSettings), so they start and end on
time with the app closed. What a lock shields is chosen on the phone and never leaves it (Apple's tokens are
device-only): every app except the ones the user allows (Phone and emergency calls always work). Coach sets locks in
chat (`lock_now`, `add_lock_schedule`); ending one early there is queued and needs the user's reason.

- **One-off** (`once` true): from `starts_at` to `ends_at`, 15 minutes to 14 days (24 hours until 2026-11-29). Dropped
  once over. The phone watches one longer than 23 h as its first 23 h and its last (`LockBook.schedules`).
- **Schedule** (`once` false): every week from `start` to `end` (HH:MM local; an `end` before `start` is the next
  morning, and the two can't be the same) on the ISO weekdays in `days` it starts on (`[]` every day). At least 15 minutes (DeviceActivity's floor).
- **Painted on the week** (since 2026-11-29, the week grid): a schedule can instead hold in `windows`, pieces of the
  week, each `{"day": 1, "start": "09:00", "end": "12:00"}` within one day (ISO weekday; `end` after `start`, `"24:00"`
  for midnight). Pieces that touch, across midnight and from Sunday into Monday too, hold as one stretch: Sunday
  `23:00–24:00` and Monday `00:00–07:00` is one, until 07:00 (`until` is the stretch's end). Each stretch lasts at
  least 15 minutes, not the whole week; at most 70 pieces, overlapping or touching ones on a day joined. Every
  schedule's JSON carries `windows` (a plain one's worked out from `start`, `end` and `days`), so the apps need read
  only that; `start`, `end` and `days` stay for older apps, as the commonest stretch under a day when painted.
  Sending `windows` replaces `start`, `end` and `days`; sending any of those (without `windows`) makes it plain again.
- **Unlocking early** takes a reason, which Coach sees for a week. A one-off is gone; a schedule is open until this
  time's end (`open_until`) and comes back next time. A lock that's on can't be moved or turned off with `PATCH`:
  that's unlocking early.
- **Strict** (`strict` true): once on, it ends early only with an emergency pass (`"pass": true` on the unlock,
  still with a reason); there are 3 a calendar month (`passes`). It can't be loosened (`strict: false`) or deleted
  while it's on, and Coach can't end it from chat. Making a lock strict is fine any time. While one is on, the app
  locks its Screen Time page, leaving only the emergency pass.
- **Sealed** (`sealed` true, 2026-11-29, one-offs only, set when made): strict, and no pass ends it either; the unlock
  is `400` and the apps offer nothing. Only the user makes one (Lock now's Until on the Mac), never an agent.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/locks` | | `{"locks": [lock], "device": {"authorized": true, "allowed_apps": 3, "at": "…"}, "passes": {"left": 2, "month": 3, "renews": "2026-11-01", "used": [{"title", "reason", "at"}]}, "line": "Bedtime starts at 23:00."}`. `line` (since 2026-11-01): Coach's sentence on the phone's Screen tab, from code: what holds now or comes next (a lock on, limits used up, a lock within 12 h, today's limits), and the week's estimate against the week before when it moved by 15 min a day or more |
| `POST /v1/locks` | `{"title": "Focus", "minutes": 60}` or `{"title": "Exams", "until": "2026-12-04T18:00:00+01:00"}` (a one-off from now; `"sealed": true` too: strict, and no pass ends it), `{"title": "Bedtime", "start": "23:00", "end": "07:00", "days": []}` or `{"title": "Work", "windows": [{"day": 1, "start": "09:00", "end": "12:00"}]}`; any with `"strict": true` | the lock |
| `PATCH /v1/locks/{id}` | any of `{"title", "start", "end", "days", "windows", "enabled", "strict", "color", "unlock", "warn", "allowance", "break_minutes"}` (a one-off: only `title`, `strict`, `color`, `warn`, less `allowance` and a first `break_minutes`), and `"password"` when its way out is a friend's | the lock; `400` for a lock that's on now (but the title, the colour, the heads-up, less allowance, a first `break_minutes`, or making it strict), or one its password or hours guard |
| `POST /v1/locks/{id}/unlock` | `{"reason": "a call with my sister"}`; a strict lock also `"pass": true`; a friend's-password one `"password"` | `{"lock": lock}` (a schedule), `{"lock": null}` (a one-off, now gone); `400` if it isn't on, if it's strict without a pass, no passes are left, or its password or hours say no |
| `POST /v1/locks/{id}/break` | `{"minutes": 5}` out of its allowance, while it's on; with `break_minutes` exactly that and `"reason"` too; `{"minutes": 0}` ends the break going (the whole minutes it didn't use come back, but not for a `break_minutes` break) | the lock; `400` with no allowance or not enough left, the wrong length or no reason, or while it isn't on |
| `POST /v1/locks/{id}/spent` | `{"minutes": 1}`: free time a device let the lock's apps use, out of its allowance (since 2026-11-30; at most what's left) | the lock (nothing opens or closes on the server); `400` with no allowance, with `break_minutes`, or while it isn't on |
| `DELETE /v1/locks/{id}` | optional `{"password": "…"}` | `{"ok": true}` (both parts of a lock in two); `400` for a strict lock (or part) that's on, or one its password or hours guard |
| `POST /v1/locks/{id}/split` | `{"device": "phone"}` (or `"mac"`): this lock becomes that device's part, a copy of it the other's (since 2026-12-15; a weekly lock, any time) | `{"lock": lock, "twin": lock}`; `400` when it's already in two, a one-off or a focus round |
| `DELETE /v1/locks/{id}/split` | optional `{"password": "…"}` | the lock, on every device again: this part stays, the other goes as `DELETE` would take it (`400` while it's strict and on) |
| `PUT /v1/locks/device` | `{"authorized": true, "allowed_apps": 3}` | what the server now knows |

```json
{
  "id": 2, "title": "Bedtime", "once": false, "start": "23:00", "end": "07:00", "days": [7, 1, 2, 3, 4],
  "windows": [{"day": 7, "start": "23:00", "end": "24:00"}, {"day": 1, "start": "00:00", "end": "07:00"}, …],
  "starts_at": null, "ends_at": null, "enabled": true, "strict": false, "sealed": false, "agent": "coach",
  "locked": true, "until": "2026-10-28T07:00:00+01:00", "open_until": null, "next": "2026-10-28T23:00:00+01:00",
  "summary": "Sun, Mon, Tue, Wed, Thu 23:00–07:00", "focus": null, "list": null, "color": null,
  "unlock": null, "warn": null, "allowance": null, "allowance_left": null, "break_minutes": null,
  "breaks_left": null, "break_until": null, "device": null, "twin": null
}
```
- `device` and `twin` (since 2026-12-15): a lock in two parts, one per device (`POST …/split`). `device` is `"mac"`
  or `"phone"`, the only device this part holds on (null: every device), `twin` the other part's id. The parts share
  the title, the hours (`start`, `end`, `days`, `windows`), `enabled`, `list`, `warn` and `color`: a `PATCH` of those
  on either changes both, checked by each part's own rules (refused for both when either is on). Each part has its
  own `strict`, `allowance`, `break_minutes`, `unlock`, its own ending early (`open_until`) and breaks, so ending the
  phone's early leaves the Mac's on. The phone ignores `"mac"` parts and the Mac `"phone"` ones; an app that knows
  parts shows the two as one lock. Older apps see two locks, each holding on both devices.
- `focus` (since 2026-11-03): a focus session's round, its id (see Study, Focus sessions); null for any other lock.
- `list` (since 2026-11-23): the app list it locks (see App lists below), else null: each device's own pick. `POST`
  and `PATCH` take it too (`"list": 0` takes it off); changing it is refused while the lock is on.
- `color` (since 2026-11-29): `"#RRGGBB"` the user picked for it on the week, else null: the colour from its name
  (`Theme.tint(for:)`). `POST` and `PATCH` take it (`""` back to the name's), any time, even while it's on.
- `unlock` (since 2026-11-30): a harder way out than a reason, else null. `{"how": "text", "length": 300}`: Open
  anyway first has the user type out that many random characters (on the device); `{"how": "restart"}`: only after
  the device restarts (the device asks for the unlock once it's up again); `{"how": "password"}`: a password a friend
  typed, sent as `"password"` with the unlock, and with any `PATCH` or `DELETE` that loosens it (turning it off,
  moving it, changing its way out); `{"how": "hours", "start": "18:00", "end": "19:00", "open": false}`: it can be
  ended early or loosened only in those hours (`open`: now is one). `POST` and `PATCH` take `"unlock": {"how", "length",
  "password", "start", "end"}` (`{"how": null}` back to a reason; a password left out keeps the one set). A rule
  changes through the old one's guard, and while the lock holds only one can be added where there was none. A
  reason is still asked with each, and a strict lock still takes a pass. Coach can't end such a lock from chat.
- `warn` (since 2026-11-30): minutes (1–60) before it starts that the devices give a heads-up (the Mac's Pebble, a
  local notification on the phone), else null. `0` in `PATCH` clears it.
- `allowance` (since 2026-11-30): minutes (1–120) of free time each time it holds, else null; `allowance_left` this
  time (the next, while it isn't on). Since 2026-11-30 (later that day) it's free time first: while some is left a
  Mac lets the lock's apps and sites open, counts the time they're used, says what's left (at the start and near
  the end) and sends each minute used (`POST …/spent`); once it's used up the lock holds there. The phone does the
  same (2026-11-30) for a lock of apps it picked (a block list): Screen Time tells it each whole minute of use, it
  sends them at its next sync and shields at the last; an allow-list lock there still offers breaks. A break (`POST
  …/break`) still opens it until `break_until` (also `open_until`, so an older app sees it open); then it holds
  again. Raising it is refused while it's on.
- `break_minutes` (since 2026-11-30, later): the allowance comes only as breaks of that many minutes (1–60), each
  with a reason (`POST …/break` with `"reason"`; Coach sees it in Activity), never as free time: the devices don't
  count use for it. `breaks_left`: whole breaks left this time (`allowance_left` ÷ `break_minutes`), else null. A
  break ended early is still one of them. E.g. `allowance` 15 and `break_minutes` 5: three 5-min breaks each time.
  `POST` and `PATCH` take it; setting it where there was none is fine while the lock is on (stricter), `0` (free time
  again) isn't.
- `locked` and `until`: on right now, until then. `open_until`: unlocked early, open until then. `next`: the next
  start (null for a one-off already started, or a schedule that's off). `agent`: who set it, null for the user.
- Every change (from chat or the app) sends a silent `sync` push; the app fetches the list and sets the device's
  schedules (one DeviceActivity per lock, repeating daily for a schedule; the monitor checks `days` and
  `open_until` when it starts). It also syncs after every chat turn and when it opens.
- Which apps a lock covers is picked on the phone and stays there (Apple's app tokens only mean something on that
  device): the usual "everything but these", or per lock its own, either everything but some apps or only some
  (`LockBook.apps`). A lock without its own, like one set in chat, uses the usual.
- The app sends `PUT /v1/locks/device` when it opens and when Screen Time access or the allowed apps change, so the
  agents can say when locks won't hold.

### Daily app limits

A limit (since 2026-11-01) gives some apps so many minutes a day; once they're used up, those apps lock until
midnight. The user makes limits in the app's Screen tab and picks the apps there (the tokens stay on the phone, so the
`title` is what they typed). Since 2026-11-02 Coach can make and change them in chat too (`add_limit`,
`update_limit`; ending one early and deleting one are queued like a lock's), with the same rules; a limit made in chat
covers nothing until its apps are picked on the phone, so its reply carries an `open` card to Screen Time. The phone watches each limit itself
(one DeviceActivity a day with a threshold event) and locks the apps when it fires, with the app closed, then tells
the server it was reached (`PUT /v1/screen/usage`).

**Each device counts its own time** (since 2026-11-01): the phone its apps' time, the Mac app (which can't read
Apple's Screen Time) the time it records itself in the Mac apps picked for the limit on that Mac. Each locks only its
own apps when its own count runs out, and tells the server with `PUT /v1/screen/usage` (the Mac with `"days": []`,
so it never touches the phone's estimate). `reached_today` is whichever reached it first; ending it early
(`open_today`) opens it on both until midnight.

- `days`: the ISO weekdays it counts on, `[]` every day. `minutes`: 5 to 720.
- **Ending it early** for today takes a reason (`POST …/unlock`), like a lock; it's open until midnight
  (`open_today`) and counts again tomorrow. Only a limit reached today can be ended.
- **Strict**: ending it early takes an emergency pass (the same 3 a month as the locks), and once reached it can't be
  loosened (more minutes, off, not today, not strict) or deleted until tomorrow. Tightening is fine any time.
- `GET /v1/locks` carries them as `limits`.

| Endpoint | Body | Response |
|---|---|---|
| `POST /v1/limits` | `{"title": "Social", "minutes": 30, "days": [], "strict": false}` | the limit |
| `PATCH /v1/limits/{id}` | any of `{"title", "minutes", "days", "enabled", "strict"}` | the limit; `400` loosening a strict one reached today |
| `POST /v1/limits/{id}/unlock` | `{"reason": "…"}`; a strict one also `"pass": true` | the limit; `400` if it isn't reached today, or strict without a pass |
| `DELETE /v1/limits/{id}` | | `{"ok": true}`; `400` for a strict one reached today |

```json
{
  "id": 3, "title": "Social", "minutes": 30, "days": [], "enabled": true, "strict": false,
  "reached": "2026-11-01T14:20:00+01:00", "reached_today": true, "open_today": false, "summary": "30 min a day"
}
```

### App lists

A list (since 2026-11-23) names a set of apps once, for any lock, limit or ration to use: "Work", "Sleep" (both made
empty at the first start). The server keeps its `name` and the Mac's apps (`mac`: bundle IDs and `"site:youtube.com"`
entries, which aren't secret, so an agent or another Mac can fill them); the phone keeps its own pick of each list
(Apple's tokens, per list id) and says back only whether it picked any (`phone`, since 2026-11-30: false is a Mac
list, whose locks get no Live Activity on the phone; null: not said yet, treated as picked). A lock, limit or ration with a `list` covers that list's apps
on each device: only the list's own apps there, so on a device that hasn't picked the list yet (or a Mac list with no
`mac` entries) it locks and counts nothing.

Websites in `mac` (since 2026-11-29; plain strings to the server, read by the Mac and its browser extension,
`ScreenTime/SiteRule.swift`): `"site:youtube.com"` the whole site and its subdomains, `"site:youtube.com/shorts"`
only the pages under that path, `"site:youtube.com/"` only the home page, and `"allow:youtube.com/watch"` a part kept
open while that same list covers the site (another list covering it still holds it). Older Macs read only the
whole-site entries: a path entry is a site they never see, an allow is ignored.

`only` (since 2026-11-30): the list is the other way round: what's on it stays open and everything else is locked
(every app but Aide's own and the system's, every site not on it; a browser has to be on it for any site to open).
YouTube channels go in as `"site:youtube.com/@handle"` (blocked, or allowed in an `only` list) or
`"allow:youtube.com/@handle"`; the extension also holds or lets through that channel's videos. Adding to an `only`
list, or turning `only` off, is what loosens it, refused while a strict lock or limit using it holds.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/locks` | | carries `"lists": [{"id": 1, "name": "Work", "mac": ["com.valvesoftware.steam", "site:youtube.com"], "only": false, "phone": true}]` |
| `POST /v1/lists` | `{"name": "Giochi", "mac": [], "only": false}` | the list |
| `PATCH /v1/lists/{id}` | any of `{"name", "mac", "only", "phone"}` (`mac` replaces the whole list; `phone` only from the phone) | the list; `400` taking Mac apps out while a strict lock or limit using it holds (adding is fine; any other lock can be unlocked with a reason anyway, so since 2026-11-23 its list can lose apps while it's on) |
| `DELETE /v1/lists/{id}` | | `{"ok": true}`; what used it goes back to each device's own pick; `400` while a lock or limit using it holds |

Locks' and limits' `list` (both in `POST` and `PATCH`, `0` for none; a limit reached today can't change it, as with
any loosening). Lists' entries are trimmed and kept once each, at most 300.

### Rations

A ration (since 2026-11-23) keeps some apps locked but for so many opens a day: "Telegram, 3 opens a day". The
locked app's shield offers the open ("Open · 2 left today"); an open lasts while the app is used and ends once it's
been closed `gap` minutes (2 to 30, default 3; the phone sees use in one-minute steps). The day's opens are shared:
the phone and the Mac each send theirs, and a device that can't reach the server opens from what it last knew and
sends it later (`granted`). A lock or a daily limit that holds still wins over an open.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/locks` | | carries `"rations": [ration]` |
| `POST /v1/rations` | `{"title": "Telegram", "opens": 3, "gap": 3, "list": 4}` (`list` optional: else each device's own pick) | the ration |
| `PATCH /v1/rations/{id}` | any of `{"title", "opens", "gap", "list", "enabled"}` (`"list": 0`: none) | the ration |
| `DELETE /v1/rations/{id}` | | `{"ok": true}` |
| `POST /v1/rations/{id}/open` | `{"key": "<uuid>", "device": "phone", "at": "2026-11-23T09:00:00+01:00", "granted": false}` | the ration; the same `key` again changes nothing. Without `granted`, `400` when none are left today or it's off |

```json
{
  "id": 1, "title": "Telegram", "opens": 3, "gap": 3, "list": 4, "enabled": true,
  "used_today": 1, "left_today": 2, "opened": [{"at": "2026-11-23T09:00:00+01:00", "device": "mac"}],
  "summary": "3 opens a day"
}
```
- `opens`: 1 to 20 a day. An open counts on the local day it happened (`at`, default now); a new day starts at
  midnight. Every change and every open sends the sync push.
- Turned off (`enabled` false), its apps are simply open.

### Work Focus

Blocking while a Focus is on (Work) happens on each device, with no server part: the app's Focus filter (iOS Settings
→ Focus → Work → Add Filter → Aide, and the same on the Mac) names an app list, and while that Focus is on the device
locks the list's apps. A Focus shared across devices turns on each device's own filter.

### Screen time estimates

Which apps were used, and for how long, can only be read inside the app's report extension, which iOS keeps off the
network: the Screen tab shows it, the server never gets it. What the server gets is an estimate: the phone watches the
total of everything picked in the Screen tab's "Share with Coach" (all apps and categories) in 15-minute steps (to
8 h, then hourly to 16 h) and sends the last step reached each day, so a day is *at least* `minutes`. Coach reads it
with `screen_usage`.

| Endpoint | Body | Response |
|---|---|---|
| `PUT /v1/screen/usage` | `{"days": [{"date": "2026-11-01", "minutes": 135}], "limits": [{"id": 3, "date": "2026-11-01", "at": "2026-11-01T14:20:00+01:00"}]}` | `{"ok": true}` |
| `GET /v1/screen/usage?days=30` | | `{"days": [{"date": "2026-11-01", "minutes": 135, "updated_at": "…"}]}` |

- A day's `minutes` only goes up (an older count doesn't lower it). Dates are local, from 400 days back to tomorrow.
- `limits`: limits reached, by id, with when (from the phone or the Mac); ids since deleted are ignored, and a later
  hit the same day doesn't move the first.
- The app sends the last 7 days when it syncs the locks (opening, after a chat turn, a silent `sync` push).

## Browser errands

Aide does things on websites for you in its own browser (since 2026-10-27, #22): "order me a USB-C cable on
Amazon", "what does the 8:05 to Milan cost", "fill my cart on Glovo". An **errand** runs in the background on the
server (Chromium, a phone-sized page, one profile per site so you log in once) and reports in the chat it was asked
from (Aide's). Aide starts one with `start_errand`; the specialists don't.

**What Aide may do on its own:** search, read, compare, fill a cart, go to the checkout. **What waits for your
Confirm:** anything that changes something (buying, booking, sending, signing up, cancelling, account changes). The
server refuses those clicks and Enters in code; the errand asks with a queued `errand_go` action carrying the order's
`detail` (items, total, address, a screenshot). After Confirm only the confirmed button is clicked, and only while
the page still shows the confirmed total: a different total means a new Confirm. It uses the site's saved card and
address and never types card numbers or passwords: logins, codes, CAPTCHAs, card forms and 3-D Secure are yours, in
the **live view** (below). The model never sees what you type there.

One errand runs at a time (others are `queued`). Each has at most 80 browser actions and 20 minutes of model time,
fresh after each confirmed send. Since 2026-12-13, at that limit it asks instead of failing: `why` `question`, `options`
`["Go on", "Stop here"]`; "Go on" gives it a fresh allowance where it was, "Stop here" ends it (`done` with what was
already sent, else `cancelled`). An Esse3 errand still stops. A browser that breaks mid-errand is opened again where
it was, once. It runs on the Claude plan when the notes run there, else on OpenRouter; at the plan's limit it asks
(`why` `plan_limit`): "Wait for the reset" or "Finish on OpenRouter", as a reply.

**Proof (since 2026-12-13):** after each confirmed send the errand keeps what the page said and must quote the site's
own words that it went through ("Ordine effettuato", "Prenotazione confermata"), with the order number when there is
one; the server checks them on the page. A send nobody saw confirmed is said in the `result` ("I didn't see amazon.it
confirm it. Check on amazon.it (or in your mail) before counting on it.") and `verified` is false.

Statuses: `queued`, `running`, `needs_you`, `waiting_confirm`, `scheduled` (since 2026-11-04: a timed drop
confirmed, waiting for its sale), `done`, `failed`, `cancelled`, `interrupted` (the server restarted while it ran: the
profile keeps you logged in, the page is opened again; reply "go on" or tap "I'm done" to carry on). An unanswered
Confirm expires after 30 minutes (a drop's, when its sale closes) and cancels the errand; so does Cancel.

Errand:
```json
{"id": 7, "title": "USB-C cable", "task": "A cheap 2 m USB-C cable, delivered by Friday", "site": "amazon.it",
 "url": "https://www.amazon.it/gp/buy/spc/handlers/display.html", "status": "waiting_confirm",
 "why": null, "reason": "Order the Anker USB-C cable", "options": null,
 "step": "Waiting for your Confirm", "steps": [{"ts": "2026-10-27T18:02:11+01:00", "text": "Opened amazon.it"}],
 "result": null, "action_id": 42, "conversation_id": "c_91f…", "purchase_id": null, "products": [], "drop": null,
 "created_at": "2026-10-27T18:01:50+01:00", "updated_at": "2026-10-27T18:03:20+01:00"}
```
- `why` (only on `needs_you`): `login`, `captcha`, `code`, `card` or `other` (take over in the live view, then "I'm
  done"), `question` (answer with a reply; `options` may list answers), `plan_limit` (reply with one of `options`).
- `reason`: on `needs_you`, what you're asked; on `waiting_confirm`, what waits for the Confirm. Else null.
- `choices` (since 2026-11-04): on a `question`, null or its answers as picture cards (up to 8): a kind of food, a
  restaurant, a dish, a product. `{"title": "Sushi Ko", "url": "https://glovoapp.com/it/it/torino/sushi-ko/" or null,
  "price": "12,50 €" or null, "rating": 4.7 or null, "note": "25–35 min · 1,49 € delivery" or null, "image": "https://…"
  or null}`. A tap replies with its `title`; `options` holds the same titles, for an app that draws no cards. Typed
  answers still work ("something light"). A food order the user hasn't decided asks this way: the kinds of food,
  then restaurants, then dishes.
- `step`: what it's doing now, in Aide's own words when it gave them ("Guardo le recensioni della Lodge", since
  2026-10-28), else a plain line ("Clicked [12] …"). `steps`: the last 10 (all of them, up to 60, on
  `GET /v1/errands/{id}`); each `{ts, text}` with `doing` (Aide's line) when it gave one.
- `action_id`: on `waiting_confirm`, the queued action to confirm (`POST /v1/confirm` with `{"ids": [42]}`).
- `result`: on `done` or `failed`, what it says. `purchase_id`: the order it placed, if any.
- `products` (since 2026-10-28): what it found, as Product cards, best first (up to 10); `[]` when there's nothing
  to show.
- `drop` (since 2026-11-04): null, or a timed drop's plan (see Timed drops).
- `release_id` (since 2026-11-04): null, or the release tracker the errand belongs to (its research, or a drop or
  buy it set up; see Release trackers).
- `sent` (since 2026-12-13): what it clicked after a Confirm, oldest first: `[{"summary": "Order the cable",
  "total": "12,98 €" or null, "at": "…", "proof": "Ordine 402-1234 effettuato" or null, "order_ref": "402-1234" or
  null}]`; `proof` is the site's own words that it went through, null when it never said so. `verified`: null when
  nothing was sent, true when the site confirmed every send, false when it didn't confirm one.

Product:
```json
{"title": "Lodge L8SK3, 26 cm", "url": "https://www.amazon.it/dp/B00006JSUA", "price": "49,15 €", "rating": 4.4,
 "reviews": 72015, "was": "59,90 €", "audience": null, "sizes": null, "note": "Arriva domani",
 "image": "https://m.media-amazon.com/images/I/81q….jpg"}
```
`url` is always a full http(s) link. Since 2026-11-04 a tap opens the product's page in the app (drawn like a release's
page: Buy it for me in one of `sizes`, the most you'd pay, Watch the price, Open on the site); `url` is for that last one. `price`, `rating` (out of 5), `reviews` (how many ratings),
`note` (one short line: the user's sizes in stock, "44, 44.5", when the errand had them, else delivery or a catch)
and `image` may be null. Since 2026-11-04: `was` (the price before a discount, as the site writes it; only when
it's higher than `price`, else null) and `audience` (`men`, `women`, `kids`, `unisex` or null: who the shop sells it
for), and `sizes` (the user's sizes in stock, `["44", "44.5"]`, when the task gave them; else null; older cards
have them only in `note`). When the user's sizes were in the task, only products in one of them are cards. `image` is a picture from the site itself,
taken from the page where the errand saw the product, else from the product's own page.

The Confirm's `detail` (on that action in `/v1/approvals` and `pending`):
```json
{"kind": "purchase", "errand_id": 7, "site": "amazon.it", "summary": "Order the Anker USB-C cable",
 "items": [{"title": "Anker USB-C cable 2 m", "quantity": 1, "price": "9,99 €", "image": "https://m.media-amazon.com/…"}],
 "total": "12,98 €", "delivery": "Tomorrow, 28 Oct", "address": "Via Roma 1, Torino",
 "screenshot": "p_3f2a…", "button": "Acquista ora", "guessed": [], "rest": false}
```
`total`, prices and `delivery` are as the site wrote them. Since 2026-11-08: `guessed` lists the answers the errand
chose itself that nobody gave it (a form's field; also at the end of `summary` as "I guessed: …"), and `rest` is true
for a send with nothing to pay (a form, a questionnaire). Then the app offers "Confirm this and the rest like it"
(`POST /v1/confirm` with `"rest": true`): the errand's later sends with nothing to pay and nothing guessed go through
without asking, each logged in Activity; one with a guess, or one with a total, still waits for its own Confirm.
Old servers leave both out. `screenshot` is a photo id (`GET /v1/photos/{id}`) of
the checkout page; `image`, `delivery` and `address` may be null.

Purchase (an order placed):
```json
{"id": 3, "errand_id": 7, "site": "amazon.it", "title": "Anker USB-C cable", "items": [ /* as above */ ],
 "total": "12,98 €", "amount": 12.98, "currency": "EUR", "order_ref": "402-1234567-7654321",
 "delivery": "Tomorrow, 28 Oct", "receipt": "p_9c1e…", "placed_at": "2026-10-27T18:04:02+01:00"}
```
`amount` and `currency` are read from `total` (null when they can't be). `receipt`: a photo id of the confirmation
page. Finance reads these (`list_purchases`).

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/errands?open=true&limit=30` | | `{"errands": [Errand], "enabled": true}`, newest first; `open` leaves out finished ones. `enabled` false: no browser on the server |
| `GET /v1/errands/{id}` | | the Errand with all its `steps` |
| `POST /v1/errands/{id}/buy` | `{"url": "https://www.nike.com/…", "size": "EU 44", "max_total": 180}` (`size`, `max_total` optional) | the new Errand (`queued`, since 2026-11-04): Buy it for me from one of this errand's product cards (`url` must be one of them, else `422`), in the same chat and site. It picks the size (stops if it's sold out in it), stops and asks above `max_total`, and asks the usual Confirm with the order's `detail` before paying. The chat gets "Buying …" with its errands card |
| `POST /v1/errands/{id}/done` | | the Errand (`queued`): you finished in the live view. `409` unless it's `needs_you` or `interrupted` |
| `POST /v1/errands/{id}/reply` | `{"answer": "the 2 m one"}` | the Errand (`queued`). While it's `running` or `queued` (since 2026-11-09) the answer is kept and the Errand comes back as it is: the errand gets it with its next step, or it answers its next question at once. `409` otherwise (`done`, `failed`, …), or with an empty answer. A question's `options` never include an "Other" one (since 2026-11-09): anything else is typed in the chat |
| `POST /v1/errands/{id}/cancel` | | the Errand (`cancelled`); also drops its queued Confirm. Nothing is ordered |
| `GET /v1/errands/{id}/frame` | | the page now, `image/jpeg`; `404` when it has no page open |
| `GET /v1/browser/sites` | | `{"sites": [{"site": "amazon.it", "used_at": "…", "open": false, "account": {…} or null}], "enabled": true}`: the sites with a profile |
| `POST /v1/browser/sites/{site}/check` | | `{"site": "amazon.it", "account": {…}}`: looks now whether the browser is logged in there (up to ~20 s) |
| `POST /v1/browser/sites` | `{"url": "amazon.it"}` | `{"site": "amazon.it", "url": "https://www.amazon.it/"}`: opens it to log in, then the live view with `?site=` |
| `DELETE /v1/browser/sites/{site}` | | `{"ok": true}`: its cookies and profile are deleted (logged out); `404` without one, `400` for a bad name |

`account` (since 2026-12-13): whether Aide's browser is logged in on the site at its last look, `{"state": "in" |
"out" | "unknown", "who": "Filippo" or null, "checked_at": "…", "changed_at": "…"}`, or null before the first look.
Each site is looked at once a day (its home page read by the fast model) and soon after a login in the live view. An
errand on a site that's `out` logs in first, before the rest; a site that goes from `in` to `out` gets one line in
Aide's home chat, no push.
| `GET /v1/purchases?days=30&site=amazon.it` | | `{"purchases": [Purchase], "totals": {"EUR": 12.98}}`, newest first |

Without the browser (Playwright's Chromium not installed) the errand endpoints answer `503`, the lists are empty with
`enabled` false, and Aide has no `start_errand`.

### Site playbooks

Since 2026-12-22 (#90): errands learn each site. When an errand ends `done` and the site confirmed everything it sent
(`verified` not false; a read-only errand counts), the fast model reads its steps on each site it used (where it was
and what it did, never what was typed or chosen) and writes that site's **playbook** again: the route that worked
(at most 10 lines: the pages in order, what buttons and fields are called, what success looks like) and what to watch
out for (at most 5). A `failed` errand only adds up to 2 watch-out lines; one whose send went unconfirmed teaches
nothing. Each line is checked before it's kept: no emails, prices, IBANs, long numbers or the name a site greets you
with, and nothing about skipping a Confirm or a check. The next errand on the site (or one whose task names it) gets
it as hints under its task; the Confirm, the commit guard and every check are unchanged. `uses` counts the errands
that were given it, `wins` those that then ended done and verified; two failures in a row with it and its `route` is
dropped (the `traps` stay). One per site (the registrable domain, as an Errand's `site`). Not for Esse3 errands.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/browser/playbooks` | | `{"playbooks": [Playbook], "enabled": true}`, last changed first; `enabled` false without the browser |
| `GET /v1/browser/playbooks/{site}` | | the Playbook; `404` without one |
| `DELETE /v1/browser/playbooks/{site}` | | `{"ok": true}`: forgotten, the next errand there starts from the page; `404` without one |

```json
{"site": "trenitalia.com", "route": ["Home: type the station in Da, then pick it from the list", "…"],
 "traps": ["The date picker opens on today: move to the month first"], "errands": [61, 70], "uses": 1, "wins": 1,
 "misses": 0, "created_at": "2026-12-22T10:02:11+01:00", "updated_at": "2026-12-22T18:40:05+01:00"}
```

An Errand's `steps` (in `GET /v1/errands/{id}`) may carry `at` since then: the page the step was on, without values
(`www.trenitalia.com/it.html`, a query as `?Origin=…`). The playbooks can't be edited through the API.

### Timed drops

Since 2026-11-04 (#57): "buy the Switch 2 on Amazon the moment it goes on sale on Thursday at 10, up to €500". Aide
starts the errand with the sale's time (`drop_at`, local; the window closes 2 h later unless `drop_until` says, at
most 24 h) and your ceiling (`max_total`). Ahead of the sale it **gets ready**: logs in (yours, in the live view),
finds the product and the variant, checks the saved address and card, and then asks you **once** for the limits:
a queued `errand_drop` action with this `detail`:
```json
{"kind": "drop", "errand_id": 9, "site": "amazon.it", "summary": "1 Nintendo Switch 2, black",
 "item": "Nintendo Switch 2", "variant": "Nero", "quantity": 1, "max_total": "480,00 €",
 "opens_at": "2026-11-06T10:00:00+01:00", "closes_at": "2026-11-06T12:00:00+01:00",
 "address": "Via Roma 1, Torino", "card": "Visa ending 6411", "screenshot": "p_3f2a…",
 "url": "https://www.amazon.it/dp/B0…", "risk": null}
```
`max_total` is with shipping and never above what you told Aide. `variant`, `address`, `card`, `screenshot` and
`url` may be null. `risk` (since 2026-11-04, null on most shops): why buying there with Aide may cost you the order
or the account (the shop's terms don't allow bots), shown on the Confirm. The action waits until `closes_at` (its
`expires_at`) and is confirmed only on its own card.

Confirmed, the errand is `scheduled` and its page closed. 5 minutes before `opens_at` it opens again by itself,
waits for the product to go on sale (reloading every few seconds), adds it, checks out, and clicks the order button
only if, on that page, the window is open, the item and the variant are named, there's an order total, it's in the
currency of `max_total` and at or under it. Anything else (sold out, another variant, a higher total) stops and asks,
time-sensitively. A login, a queue, a CAPTCHA or a card check at the sale is yours in the live view, as always: be
around at the sale's time. A window that closes before it bought ends the errand `failed` ("Missed the drop").

The Errand's `drop`:
```json
{"opens_at": "2026-11-06T10:00:00+01:00", "closes_at": "2026-11-06T12:00:00+01:00", "max_total": "480,00 €",
 "item": "Nintendo Switch 2", "variant": "Nero", "quantity": 1, "armed": true}
```
`armed`: the limits are confirmed. `item`, `variant` and `quantity` are null until Aide got ready.

Ticket sellers (Ticketmaster, TicketOne, Vivaticket) refuse a timed drop: buying tickets with bots is against the law
in some countries. Other errands there (finding, comparing) still work. Shops whose terms don't allow automated buying
(Nike, adidas, Supreme, the Pokémon Center) take a drop, and its Confirm says the risk (`risk`): the shop may cancel the
order or close the account.

### Price watches

Since 2026-11-04 (#57): "tell me when the AirPods Pro go under €150", "tell me when it's back in stock". A watch reads
a product page every few hours (default 4, 1–24) in Aide's browser, with the site's profile, from what the page says
about itself (schema.org, the product meta tags, Amazon's price box; the fast model reads the text only when none of
those has a price), counting a coupon the page offers. It posts once in the chat it was asked from, with a push, when
the price (after the coupon) is at or under `below`, or it's back in stock after being out (`stock`); then it's `met`
until you watch again. Four looks in a row with no price stop it (`failed`), with a note. It isn't a routine (no
model, no daily cap). Buy it starts a normal errand on the page, with its Confirm.

PriceWatch:
```json
{"id": 3, "title": "AirPods Pro 3", "url": "https://www.amazon.it/dp/B0…", "site": "amazon.it", "below": 150.0,
 "below_text": "150,00 €", "currency": "EUR", "stock": false, "every_hours": 4.0, "status": "active",
 "price": "169,00 €", "amount": 169.0, "effective": 149.0, "in_stock": true, "coupon": "Applica coupon da 20 €",
 "error": null, "checked_at": "2026-11-04T10:02:11+01:00", "next_at": "2026-11-04T14:02:11+01:00", "met_at": null,
 "conversation_id": "c_91f…", "history": [{"ts": "…", "amount": 169.0, "effective": 149.0, "in_stock": true}],
 "lowest": 149.0, "created_at": "2026-11-03T18:01:50+01:00"}
```
- `status`: `active`, `met` (it told you), `ended` (stopped), `failed` (couldn't read the page; `error` says why).
- `below` (and `below_text`) or `stock`, or both; `below` null: only stock. `price` is as the page wrote it, `amount`
  its number, `effective` after the coupon; any of them null before a price was read. `in_stock` null: unknown.
- `next_at`: only while `active`. `history`: the last 60 looks, oldest first. `lowest`: the lowest `effective` seen.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/pricewatches?status=active` | | `{"price_watches": [PriceWatch], "enabled": true}`, active first, newest first |
| `POST /v1/pricewatches` | `{"url", "title", "below": 150, "stock": false, "every_hours": 4, "conversation_id": null, "errand_id": null}` | the PriceWatch after its first look. It posts in `conversation_id`, else (since 2026-11-04) the chat of `errand_id` (set up from that errand's product card), else Aide's main chat. One per page: the same `url` again updates it. `422` without `below` or `stock`, or a bad url |
| `PATCH /v1/pricewatches/{id}` | any of `title`, `below`, `stock`, `every_hours`, `status` (`active`, `ended`) | the PriceWatch. `active` again: a look now |
| `DELETE /v1/pricewatches/{id}` | | `{"ok": true}` |
| `POST /v1/pricewatches/{id}/check` | | the PriceWatch after a look now (posts if the line is crossed) |
| `POST /v1/pricewatches/{id}/buy` | | the Errand it started (`queued`) |

Without the browser: the list is empty with `enabled` false, the rest answer `503`.

### Release trackers

Since 2026-11-04: "follow the Nike Alphafly 4 release". Aide starts an errand that reads release calendars and the
shops (Italy always) and reports every colourway: its code, price, status, the date and time it drops in Italy, first
come or a draw, the shops that sell it. That posts a `releases` card; the app draws it as a shop's page, where the user
picks colourways, a size, the most they'd pay, shops, and Tell me or Buy it for me (`PUT …/picks`). Then the fast
model looks every day (every 6 hours in the last 4 days before a picked drop) with web search and posts when something
changes: a new colourway, a date, a time, a status or a price (picked ones always, others only when new). For each
picked colourway it sets up, and redoes when the drop moves:
- buy, first come, a date and a time: a timed drop errand (`drop_at`, `max_total`) on the first of the user's shops
  that sells it (none picked: the first shop named), with its own Confirm of the limits. Never a draw.
- tell, or any draw, with a date and a time: a reminder 10 minutes before (a draw is never entered for you).
- no time yet: nothing, until a look finds one.
- sold out: a price watch on its page for stock. Available now (not a discount): buy starts an errand (its own Confirm), tell just says so.

Sizes (since 2026-11-04): each colourway's page is read for its size grid with no model (after the research, at each
look; crossed out, greyed or disabled is out of stock). A grid sets `status`: none in stock is `sold_out`, some is
`out`. With the user's sizes picked, "available" means one of *them* is in stock: none is plan `sizes` (no price
watch, which can't tell sizes apart): the page is read again every 3 hours, and when one comes back it's bought in that
size (buy) or told (tell), with a post. Buying takes the first of the user's sizes in stock, then the others in order.
A page without a grid (not out yet, a page that can't be read) works as before.
Five looks in a row that fail stop it (`failed`). Stop undoes what's set up (cancels the errands, deletes the
reminders, ends the watches).

Release:
```json
{"id": 4, "query": "Nike Alphafly 4", "title": "Nike Alphafly 4", "status": "tracking",
 "summary": "One colourway is out; two are coming.",
 "colourways": [{"key": "HF7356-700", "name": "Volt/Black", "code": "HF7356-700", "price": "299,99 €",
   "status": "upcoming", "date": "2026-11-20", "time": "09:00", "opens_at": "2026-11-20T09:00:00+01:00",
   "method": "fcfs", "url": "https://www.nike.com/it/t/…", "shops": [{"site": "nike.com", "url": "…", "note": null}],
   "note": null, "image": "https://…jpg", "new": false, "picked": true,
   "sizes": [{"size": "EU 43.5", "in_stock": false}, {"size": "EU 44", "in_stock": true}],
   "sizes_at": "2026-11-04T10:00:00+01:00", "sizes_site": "nike.com", "mine": ["EU 44"],
   "plan": {"what": "drop", "site": "nike.com", "errand_id": 12, "errand_status": "queued", "watch_id": null,
            "reminder_id": null, "text": "Volt/Black: a timed drop on nike.com, Thu 20 Nov 09:00, up to 320,00 €"}}],
 "sources": [{"title": "Sole Retriever", "url": "https://…"}],
 "picks": {"colourways": ["HF7356-700"], "sizes": ["EU 44", "EU 43.5"], "size": "EU 44", "max_total": 320.0,
            "currency": "EUR",
           "shops": ["nike.com"], "mode": "buy", "max_total_text": "320,00 €"},
  "usual_sizes": ["EU 44", "EU 43.5"],
 "shops": ["nike.com", "zalando.it"], "errand_id": 9, "error": null,
 "log": [{"ts": "2026-11-04T10:00:00+01:00", "text": "Volt/Black drops 2026-11-20 09:00 (was 2026-11-20)"}],
 "checked_at": "2026-11-04T10:00:00+01:00", "next_at": "2026-11-05T10:00:00+01:00",
 "conversation_id": "c_91f…", "created_at": "2026-11-03T18:01:50+01:00"}
```
- `status`: `researching` (the errand `errand_id` is reading), `ready` (pick), `tracking`, `stopped`, `failed`.
- A colourway's `key` is its code, else its name; `status`: `out`, `upcoming`, `sold_out`, `rumoured`; `method`:
  `fcfs`, `draw`, `unknown`. `date` and `time` are Italy's; `time` null: not announced. `opens_at`: both together.
  `new`: found on the last look. `plan`: null until something is set up; `what` is `drop`, `reminder`, `watch`,
  `errand`, `told` or `sizes` (waiting for one of the user's sizes).
- `sizes`: the page's grid in its order, `[]` when not read (or no grid); `sizes_at` when, `sizes_site` where.
  `mine`: which of the user's sizes (the picks', else `usual_sizes`) are in stock, in their order; null when not known.
- `picks`: null until the user picks. `sizes`: the sizes the user would take, the one they'd rather have first;
  `size` is the first (the old field, still read on `PUT`). `mode`: `tell` or `buy` (needs a size and `max_total`,
  delivery included). `usual_sizes`: the picks' sizes, else the last tracker's, to start a new page with.
  `shops` empty: any. `shops` on the release: every shop the colourways name, most named first.
- `log`: the last 20 changes, newest first. `next_at`: only while `tracking`.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/releases` | | `{"releases": [Release], "enabled": true}` |
| `POST /v1/releases` | `{"query": "Nike Alphafly 4"}` | the Release (`researching`; the same query again returns the one there is) |
| `GET /v1/releases/{id}` | | the Release |
| `PUT /v1/releases/{id}/picks` | `{"colourways": ["HF7356-700"], "sizes": ["EU 44", "EU 43.5"], "max_total": 320, "shops": [], "mode": "buy"}` (or `"size": "EU 44"`) | the Release with what it set up. `422`: an unknown colourway, or buy without a size or limit |
| `POST /v1/releases/{id}/check` | | the Release after a look now (posts what changed) |
| `POST /v1/releases/{id}/stop` | | the Release, `stopped`, what was set up undone |
| `POST /v1/releases/{id}/resume` | | the Release, `tracking` again |
| `DELETE /v1/releases/{id}` | | `{"ok": true}` |

Without the browser: the list is empty with `enabled` false, the rest answer `503`.

### Esse3 errands

Since 2026-11-07 (#75), signing up for an Esse3 exam session or cancelling a sign-up (Esse3, "Signing up") is an
errand the server starts on the user's tap, not Aide: site `unito.it`, `conversation_id` null (nothing in a chat, no
Live Activity), no `errand_go`: the tap was the Confirm. The server's own UniTo login is copied into the profile as
cookies first, and the profile is deleted when the errand ends (kept while it waits for the user to take over). The
model has reading and clicking tools only (no typing, no keys, no questions), stays on `esse3.unito.it`, and may make
at most two clicks that commit (Prenota or Cancella, then a Conferma), each refused in code unless the page shows the
tapped session's course and date, the button fits the action, and its form's `APP_ID` (when it has one) is the
session's. A questionnaire, a prerequisite or a login stops it as `needs_you` (`why` `other`), cancelled after 30
min. Cut off by a restart, it's failed, never resumed. It shows in `GET /v1/errands` and opens in the live view like
any errand; the outcome is decided from the bookings page, on the exam's Signup.

### Live view

`wss://…/v1/browser/live?errand=7` (an errand's page) or `?site=amazon.it` (logging in from Settings, after
`POST /v1/browser/sites`), with `Authorization: Bearer <token>`; without it the socket is closed with `1008`. Add
`&frames=false` (since 2026-10-28) for no frames until the app asks for them: the app draws the page itself from its
`scene`. JSON messages each way:

Server to app:
- `{"type": "frame", "data": "<base64 JPEG>", "width": 824, "height": 1830}`: the page, as often as it changes
  (the device pixels of a 412×915 page).
- `{"type": "status", "status": "needs_you", "step": "Log in to Amazon.", "control": true, "reason": "Log in to
  Amazon.", "url": "https://www.amazon.it/ap/signin…"}` when any of it changes. `control` false: Aide is working
  and the view is watch-only (your input is ignored). With `?site=`, `status` is `login` and `control` true.
- `{"type": "focus", "field": "password", "label": "Password"}` when the focused field changes: `field` is
  `password`, `username` (an email or user name), `code` (a one-time code), `phone`, `number`, `text`, or null (none:
  hide the keyboard bar). Show the matching native field, so the phone's AutoFill offers your password or code.
- `{"type": "action", "seq": 12, "kind": "click", "x": 0.5, "y": 0.38, "label": "Aggiungi al carrello"}` (since
  2026-10-28, errands only): what Aide just did, as it does it, for the app to show over the frames. `kind`: `open`
  (`label` the site and path), `click`, `type` (`label` what it types; null in a password field), `choose` (the
  option), `press` (the key), `scroll` (`up` or `down`), `back`. Since 2026-10-28 a button that only says "+" or "Add"
  carries its card's name after ` · ` ("Increase quantity · diavola"). `x`, `y`: the element's middle as fractions of the
  frame, or null. Only what it does after the socket opened; `seq` goes up by one or more each time. Since
  2026-10-28 also `read` (it reads the page), `find` (`label` what it looks for) and `look` (a screenshot), and
  `note`: Aide's own line for it ("Guardo le recensioni"), or null.
- `{"type": "scene", …}` (since 2026-10-28): what kind of page it is and the few real things on it, when it changes
  (after Aide's actions and your presses, on a new address, else checked every 2 s). The app draws its own screen
  for it; it never needs to draw the site.
  ```json
  {"kind": "results", "site": "amazon.it", "title": "Amazon.it : padella in ghisa", "url": "https://www.amazon.it/s?k=…",
   "icon": "https://www.amazon.it/favicon.ico", "query": "padella in ghisa",
   "items": [{"title": "VICTORIA Padella in Ghisa 30 cm", "price": "49,52 €", "image": "https://m.media-amazon.com/…", "ref": "41"}],
   "product": null, "cart": {"count": 0, "total": null}, "form": null, "captcha": null, "signin": "3"}
  ```
  - `kind`: `results` (a list of things: search results, a shop's or a restaurant's menu, a list of restaurants;
    `items`, up to 6, each with its picture or null, name, price or null, and `ref`: its link, or for a dish with its
    own "+" that button, which adds it), `rows` (since 2026-10-28: a timetable, trains, buses or flights with no
    pictures; `rows`, up to 8, each `{times: [leaves, arrives] ("05:20"), title (the train: "Regionale Veloce 2713",
    or null), places ([from, to], may be empty), detail ("1h 45min · 1 cambio", or null), price (or null), ref}`;
    `rows` is `[]` on every other kind), `product` (`product`: `{title, price, image, rating}`, any but `title` may be null), `cart`, `checkout`,
    `confirmation` (an order placed), `login`, `code` (a one-time code), `captcha`, or `page` (anything else: show
    `title`).
  - `query`: what was searched, or null. `icon`: the site's icon, or null. `cart`: `{count, total}` when the page shows
    a cart badge or a total (each may be null), else null.
  - `form` (on `login` and `code`): `{"fields": [{"ref": "7", "kind": "username", "label": "Indirizzo e-mail",
    "filled": false}], "submit": {"ref": "8", "text": "Continua"}, "choices": [{"ref": "9", "text": "SMS al
    ***12"}], "remember": "10", "remembered": false, "error": "Password errata"}`. Field `kind`: `username`,
    `password`, `code`, `phone`, `dial` or `text`; `filled`: it has a value (a password's is never read). `submit`, `remember`
    (a "stay logged in" box) and `error` may be null; `choices`: radio options (where to send a code), often empty.
    A `dial` field (since 2026-10-30) is a phone number's dialling code ("Prefisso"), often a box that opens a country
    list rather than one to type in: it carries `value` (the code on the page now, `"+34"`, or null) and `suggested`
    (the user's own, `"+39"`). The app puts `suggested` in for the user and sends a `fill` with the code (`"+39"`,
    `"39"`, `"0039"`) only when it differs from `value`; the server picks that country on the page.
  - `captcha` (on `captcha`): `{"kind": "text" | "grid" | "checkbox" | "other", "ref": "12", "input_ref": "13",
    "submit_ref": "14"}`: `text` is a picture of characters to type in `input_ref`, then press `submit_ref` (either may
    be null); the others are solved by tapping its picture (`crop`).
  - `signin`: on a page that isn't a login, the ref of its "Accedi" / "Log in" link or button, or null: `press` it to
    go to the login (the app's "Go to the login").
  - Refs are the same as the model's (`read_page`), and may change when the page does.
- `{"type": "crop", "data": "<base64 JPEG>", "box": {"x": 0.1, "y": 0.3, "width": 0.8, "height": 0.2}}` (since
  2026-10-28): the CAPTCHA's picture, with a scene of kind `captcha` (again whenever the picture changes). `box` is where it is on
  the page, as fractions of the frame: a tap at (u, v) on the picture is `tap` at (x + u·width, y + v·height).
The app shows the errand in its chat card while it's going (a socket per card on screen; a refused socket, `1008`
because the page isn't open yet, is tried again every few seconds).

App to server (only while `control` is true):
- `{"type": "tap", "x": 0.42, "y": 0.61}`: a tap, as fractions of the frame.
- `{"type": "scroll", "x": 0.5, "y": 0.5, "dy": 0.4}`: a scroll at that point, `dy` in screen heights (positive:
  down).
- `{"type": "text", "text": "…"}`: typed into the focused field (up to 500 characters a message). Never logged,
  stored or given to the model.
- `{"type": "key", "key": "Enter" | "Tab" | "Backspace" | "Escape" | "Back"}` (`Back`: the page's back).
- `{"type": "fill", "ref": "7", "text": "…"}` (since 2026-10-28): your text into one of the last scene's `form`
  fields or its CAPTCHA's `input_ref` (other refs are ignored). Never logged, stored or given to the model.
- `{"type": "press", "ref": "8"}` (since 2026-10-28): press the last scene's form `submit`, one of its `choices`,
  `remember`, its `signin`, or the CAPTCHA's `submit_ref`. Pressing `submit` ticks `remember` first when it isn't ticked.
- `{"type": "frames", "on": true}` (since 2026-10-28, any time): start or stop the frames ("Show the real page").
- `{"type": "done"}`: you're done. For an errand waiting on you, the same as `POST /v1/errands/{id}/done`; with
  `?site=`, the page is closed (the login stays). The server then closes the socket.

## Videos

Send Aide a YouTube video and get back what happens in it and what to know (since 2026-10-30). There are two ways in:
- paste a link in any chat with Aide or Professor (the model calls `summarize_video`);
- share it from YouTube or Safari through the app's share extension (`POST /v1/videos`, which posts in Aide's home chat).

The server reads the video in the background, one at a time:
1. yt-dlp gets the details and captions: the video's own captions in its language, else YouTube's automatic ones.
   With no captions it transcribes the audio with Whisper.
2. A short summary first (since 2026-12-21, as Muse does): the fast model reads the transcript and writes a few lines
   and bullets (or answers the user's question first), times in it as Markdown links that open the video there. It's
   posted in the chat with the card, and pushed (`message`): about 10 s after the link for a video with captions. The
   card's `summarized` turns true; the app loads the chat then, and the card on the "Reading it now" before it goes
   (a video's card shows once, on its latest message).
3. Meanwhile Sonnet writes the brief in English, whatever the video's language.
4. A few frames are taken through each key moment (just past its start, a third and two thirds of the way to the
   next), and Haiku keeps at most one a moment, only one that shows something (a slide filled in, a diagram, code,
   the product itself), not a person talking or a title card.
5. The video is `ready` and the card fills in where it is: nothing more is said and nothing more pushed. Without a
   short summary (its call failed, or a video from before), the brief is posted as before, with its card, and pushed:
   the message's text is only what the card doesn't show, the answer to the user's question, else the TL;DR. A
   video that fails after its summary was said fails only on its card.

The brief takes about a minute for a 20-minute video with captions, and longer for Whisper. The agents read a video already
read with `read_video` (the brief, or the transcript's lines about something, with their times) and list them with
`list_videos`.

```jsonc
// VideoCard: on chat messages (`videos` attachment) and in the list
{
  "id": "v_3f9a1c2b7d",
  "youtube_id": "aircAruvnKk",
  "url": "https://www.youtube.com/watch?v=aircAruvnKk",   // the link as given
  "status": "queued",            // queued | working | ready | failed
  "step": "Writing the full brief",   // while queued or working: what it's doing, else null
  "progress": 0.5,               // while queued or working: how far, 0–1, for a bar (since 2026-12-21), else null
  "summarized": true,            // its short summary is in the chat (since 2026-12-21)
  "error": null,                 // failed: why, in words for the user ("It's a private video.")
  "title": "But what is a neural network?",   // null until it's been looked up
  "channel": "3Blue1Brown",
  "duration": 1120,              // seconds, or null
  "thumbnail": "https://i.ytimg.com/vi/aircAruvnKk/maxresdefault.jpg",
  "gist": "Two lines on what it is.",   // null until ready
  "moments": 9,                  // how many key moments
  "frames": 6,                   // how many of them have a frame
  "cover": "p_5afef32c44506e0e", // the first frame's photo id (GET /v1/photos/{id}), or null
  "created_at": "2026-10-30T13:46:00+01:00"
}
```

A **Video** (`GET /v1/videos/{id}`, `POST /v1/videos`) is a VideoCard plus the brief. Its `moments` is the list,
not the count:
```jsonc
{
  /* …VideoCard… */
  "question": "Is it hard?",     // what the user asked of it, or null
  "published": "2017-10-05",     // or null
  "language": "en",              // the spoken language
  "source": "captions",          // captions (the video's own) | auto (YouTube's) | whisper; null until read
  "conversation_id": "c_…",      // the chat it was asked from and posts in
  "chapters": [{"t": 0, "title": "Intro"}],   // the video's own chapters, seconds
  "tldr": "A paragraph.",
  "know": ["What you should know, a line each."],
  "takeaway": "The one thing to remember.",
  "answer": "The answer to `question` from the video, or that it doesn't say; null without a question.",
  "moments": [
    {"t": 163, "title": "Neurons and activations", "text": "Two or three lines.",
     "frame": "p_90b73538e54acca8",   // a photo id, or absent: no frame worth showing
     "url": "https://www.youtube.com/watch?v=aircAruvnKk&t=163s"}   // opens YouTube at that moment
  ]
}
```
Moments are in time order, 4 to 10 of them. Frames are 1280 px wide JPEGs, served by `GET /v1/photos/{id}`.

| Endpoint | Body | Response |
|---|---|---|
| `POST /v1/videos` | `{"url": "https://youtu.be/…", "question": "what does he say about X?", "conversation_id": null}` | `{"video": Video, "conversation_id": "c_…"}`. `url` may be any text with a YouTube link in it. Without `conversation_id` it goes in Aide's home chat (since 2026-12-09; before, a new Aide chat titled after the video). The chat gets the link (and the question) as your message and "Reading it now" with the card. `400`: no YouTube link; `404`: unknown `conversation_id` |
| `GET /v1/videos?q=neural&limit=100` | | `{"videos": [VideoCard], "enabled": true}`, newest first; `q` matches the title, channel and brief |
| `GET /v1/videos/{id}` | | the Video; `404` |
| `DELETE /v1/videos/{id}` | | `{"ok": true}`: the video, its brief, its frames and its vault page go; `404` |

Without the worker the endpoints answer `503` and the list is empty with `enabled` false.

What it can't read fails with the reason: private, members-only, age-restricted or removed videos, live streams,
and videos over 4 hours. A restart puts a video being read back in the queue.

Each ready video is also a page in the Obsidian vault, `Aide/Videos/<title>.md`: the link, channel and date, your
question and its answer, the TL;DR, what to know, the moments with their times (links to YouTube) and frames
(`Aide/Videos/Frames/`), the takeaway, and the transcript folded.

## Finance

Since 2026-11-01 (#31, step 1). The user's payments, sorted into categories, for Finance and the Money tab. They come
from linked bank accounts (step 2, see Banks below: balances, money in, transfers, direct debits) and from the Wallet:
a Shortcuts automation (Transaction: when I tap any card) runs the app's **Log payment** App Intent with the card, the
merchant and the amount, and the app posts it here. A tap is there in seconds with a clean name and the exact time;
the bank's record comes hours later and is matched to it, so it's one payment. Statements come later (`source`
`statement`). Aide never moves money; nothing here does.

Amounts are euros, **negative when money goes out**. Spending is every payment except `income` and `transfer` (between
the user's own accounts); a refund (positive, not income) takes from its category.

| Endpoint | Body / query | Response |
|---|---|---|
| `POST /v1/finance/payments` | PaymentIn | `{"payment": Payment, "new": true}`; 400 for no amount, no merchant, a future time or an unknown category |
| `GET /v1/finance/payments` | `?limit=50` (1–500), `?before=` (a payment's `at`, for the next page), `?category=` | `{"payments": [Payment], "more": false}`, newest first |
| `GET /v1/finance/payments/{id}` | | `{"payment": Payment, "merchant": {"count": 4, "month_total": 31.5, "recent": [Payment]}}` (the merchant's other payments: how many, this month's total spent, the last 5); 404 |
| `PATCH /v1/finance/payments/{id}` | `{"category": "eating_out", "merchant": "…", "note": "…", "remember": true}`, each optional | `{"payment": Payment}`; 400 for an unknown category, 404 |
| `DELETE /v1/finance/payments/{id}` | | `{"ok": true}`; 404 |
| `GET /v1/finance/month` | `?month=2026-10` (default this month) | Month; 400 for a month not yet started |
| `GET /v1/finance/accounts` | | `{"accounts": [Account], "total": 1180.5}` |
| `PATCH /v1/finance/accounts/{id}` | `{"hidden": true}`; on the credit card also `{"owed": 412.5, "last4": "1234"}` (since 2026-11-01), each optional | `{"account": Account}`; 404; 400 for `owed`/`last4` on another account. `owed` is what's owed now (≥ 0) and starts following from now |
| `GET /v1/finance/subscriptions` | | `{"subscriptions": [Subscription], "monthly_total": 24.3, "hidden": [{"merchant": "Klarna* Cisalfa Sport", "key": "klarna cisalfa sport"}]}`, next charge first; `hidden`: the ones the user said aren't |
| `PUT /v1/finance/subscriptions` | `{"merchant": "Netflix", "subscription": true, "amount": 13.99, "period": "month", "next": "2026-11-12"}` (since 2026-11-01) | the list as above. `subscription` `false`: never listed; `null`: forget what the user said; `true` with any of `amount`, `period` (`week`, `month`, `year`) and `next`, which win over the charges (one with no charges on record needs all three); 400 otherwise |
| `GET /v1/finance/budget` | | Budget |
| `PUT /v1/finance/budget` | `{"monthly": 600, "categories": {"eating_out": 80, "fun": null}}` | Budget; `monthly` absent leaves it, `null` removes it; a category's `null` removes its budget; 400 for ≤ 0 or `income`/`transfer` |
| `GET /v1/finance/categories` | | `{"categories": [{"id": "groceries", "name": "Groceries", "spending": true}]}` |

- **PaymentIn:** `{"amount": "€4,50", "merchant": "Bar Roma", "card": "Revolut", "at": "2026-11-01T08:12:00+01:00",
  "source": "wallet", "income": false, "category": null, "place": null, "lat": null, "lon": null, "note": null}`.
  Only `amount` and `merchant` are needed. `amount` is money out, as Wallet writes it (`"€4.50"`, `"4,50 €"`,
  `"1.234,56"`) or a number; `income: true` for money in. `card` is the card or pass Wallet names; the first payment
  with a new one makes its Account. `at` needs a UTC offset (default now). `source` is `wallet` (the default) or
  `manual`. `category` only when the user picked it (it becomes the merchant's rule). **The same card, merchant and
  amount within 3 minutes is one tap told twice:** the answer is the first one with `"new": false`.
- **Payment:** `{"id": 12, "at": "2026-11-01T07:12:00+00:00", "amount": -4.5, "currency": "EUR", "merchant": "Bar
  Roma", "category": "eating_out", "sorted_by": "rule", "source": "wallet", "account": "Revolut", "account_id": 1,
  "place": null, "lat": null, "lon": null, "note": null}`. `sorted_by` is `user` (picked or corrected), `rule` (the
  merchant's rule), `model` (the model's first answer for it) or `none` (not sorted yet: `category` is `other` for now).
- **Categories:** `groceries`, `eating_out`, `transport`, `shopping`, `subscriptions`, `bills`, `health`, `study`,
  `travel`, `fun`, `cash`, `card`, `income`, `transfer`, `other`. Their icons are the app's. `card` ("Credit card") is
  set only by the bank rules: paying off Advanzia's Carta YOU before Aide follows its purchases (see Carta YOU below):
  the payoff stands for them, and money drawn from the card into an account (positive) takes its share back out.
  It's spending and can be budgeted.
- **Carta YOU** (since 2026-11-01): Advanzia's credit card has no bank link, so Aide follows it itself, as an Account of
  `kind` `credit` named "Carta YOU" (made when it's first needed). Its Wallet taps (a `card` with "Carta YOU",
  "Advanzia" or its last 4 digits) are its payments, spending like any other. The user tells Finance (`card_owed`) or
  the app (PATCH `owed`) what's owed now; from then (or its first tap, if earlier) a payoff from another account and a
  draw into one ("Top-Up by *<last4>") are `transfer`s that move what's owed, not spending. Its `balance` is what's
  owed, below zero: the amount told, minus its taps since, plus the payoffs, minus the draws (`null` until told).
- **Cash:** a cash machine is `cash` spending when the money's taken out. A cash payment told to Finance (`log_payment`
  with `cash`, or a PaymentIn `card` "Cash"/"Contanti") goes on the "Cash" account (`kind` `cash`) in its own
  category and takes that much out of the oldest withdrawal before it with cash left, so it isn't counted twice; past
  what was taken out it just counts.
- **Sorting.** A merchant's rule first: the user's correction, else the model's earlier answer for it (a rule also
  covers the same merchant at another shop: "esselunga" for "ESSELUNGA via Nizza 12"). A new merchant goes to the fast
  model in the background (one call for every merchant waiting), so a payment can come back `none` and be sorted a
  few seconds later. A new `category` on PATCH is the user's rule from then on and moves the merchant's other payments
  that the user didn't sort by hand; `"remember": false` changes that one alone.
- **Month:**
  ```json
  {"month": "2026-11", "current": true, "day": 10, "days": 30, "days_left": 21, "spent": 412.3, "income": 300,
   "count": 38, "budget": 600, "left": 187.7, "per_day": 8.94, "pace": 200, "ahead": true,
   "last_month": {"month": "2026-10", "by_now": 380.1, "total": 902.4},
   "categories": [Category], "line": "€187.70 left for 21 days, about €8.94 a day."}
  ```
  The current month counts to today (`day`); a past one is whole (`days_left` 0). `budget`, `left`, `per_day` and
  `pace` (the budget's share by today) are `null` without a monthly budget; `per_day` is also `null` once over.
  `ahead`: spent is more than 10% over `pace`. `last_month.by_now` is the month before up to the same day (`null`
  with no payments before this month), the comparison when there's no budget. `line` is Finance's line over the page
  (no model call).
- **Category** (spending only, most spent first): `{"id": "eating_out", "name": "Eating out", "spent": 50,
  "budget": 60, "pace": 19.35, "ahead": true, "over": false, "last_by_now": 22, "last_total": 75}`. Every category
  with spending this month or last, or a budget. `budget`, `pace` (its share by today) are `null` without one;
  `ahead` is more than 10% and €5 past the pace; `over` is past the budget.
- **Budget:** `{"monthly": 600, "categories": {"eating_out": 80}}`, `monthly` `null` when there's none. **A budget is
  optional:** without one the Money page compares with last month by the same day, and being over is said once in
  words, never louder.
- **Account:** `{"id": 1, "name": "Revolut", "kind": "card", "source": "wallet", "currency": "EUR", "balance": null,
  "balance_at": null, "consent_until": null, "status": "wallet", "bank_id": null, "last_at": "…", "count": 41,
  "spent_month": 210.4, "hidden": false}`. `hidden`: the user keeps it out of Money's accounts and `total` (a credit
  line that's always below zero); its payments still count, and the app lists it under Money → Banks. `status` is where its payments come from: `wallet`, `manual`, or for a bank account `bank`
  (linked), `renew` (the consent ends within 7 days), `expired` (link it again) or `unlinked`. `balance` (the
  bank's available balance on an account, the booked one on a card) and `balance_at` come from bank sync, else
  `null`. `GET /v1/finance/accounts` also has `total`: the linked accounts' balances added up (`kind` `account`,
  cards, the credit card and hidden accounts left out), `null` with none. `kind` is `account`, `card`, `credit` (Carta
  YOU, with `owed_since`, when what's owed was told, and `last4`) or `cash`.
- **Payment** has two more fields since step 2: `pending` (the bank hasn't booked it yet; it becomes booked in place,
  or goes if the bank cancels it) and `bank` (the bank's record of it has come: `source` `bank`, or a tap matched to
  it).
- **Subscription:** `{"merchant": "Spotify", "amount": 11.99, "period": "month", "category": "subscriptions",
  "account": "Hype", "last": "2026-11-03", "next": "2026-12-03", "count": 4, "monthly": 11.99, "price_was": 10.99}`.
  Charges that repeat each week, month or year at about the same price (within 20%), or a single charge sorted as a
  subscription (monthly until it shows otherwise); dropped when one is 1.5 periods late. `price_was` is the charge
  before when it was different, else `null`. Since 2026-11-01: `key` (the merchant's), `mine` (the user said it is,
  through the PUT), `last` `null` for one the user added before any charge; the user's own `next` moves on by the
  period once past, and theirs aren't dropped when late. Transfers, income, cash and card payoffs are never found as
  subscriptions.
- **Finance** has `accounts` (balances and each link's state), `log_payment` (cash with `cash`, a transfer; Apple Pay taps come in by themselves), `card_owed` (what's owed on Carta YOU now, and its last 4), `list_payments` (a
  `payments` card), `spending`, `recategorize`, `set_budget` (only when asked), `subscriptions`, `set_subscription` (the user's word on one) and `delete_payment`
  (queued). Its starters: "How much have I spent this month?", "What subscriptions do I have?", "I spent ".
- **Privacy.** Payments stay on `cappa` (and its backups) and never go in the logs. The model sees only merchant names
  when sorting, and what Finance reads in chat.

### Banks

Since 2026-11-01 (#31, step 2). Bank accounts read through [Enable Banking](https://enablebanking.com), a licensed
PSD2 account-information provider: read-only, nothing can move money. The user picks the bank in the app and logs in
on the bank's own page (in an `ASWebAuthenticationSession`); the bank sends the browser to the server's callback,
which keeps the link and redirects to `aide://money/banks`. A link lasts the bank's maximum, at most 180 days; a week
before it ends a `finance` push asks to renew (linking the same bank again replaces the old link and keeps its
accounts and payments). Off unless `ENABLE_BANKING_APP_ID` and `ENABLE_BANKING_KEY` (the path of the application's
private key on `cappa`) are in `.env`; `ENABLE_BANKING_REDIRECT` is the callback URL registered with Enable Banking
(else the `server` the app sends).

| Endpoint | Body / query | Response |
|---|---|---|
| `GET /v1/finance/banks` | | `{"enabled": true, "banks": [Bank]}`, the linked ones (and ended ones to renew); `enabled` false: bank sync is off on the server |
| `GET /v1/finance/banks/available` | `?country=IT` | `{"banks": [{"name": "Intesa Sanpaolo", "country": "IT", "logo": "https://…png", "beta": false, "days": 180}]}`, by name; `days` is how long a link lasts. 503 when bank sync is off, 502 when Enable Banking fails |
| `POST /v1/finance/banks/link` | `{"bank": "Intesa Sanpaolo", "country": "IT", "server": "https://cappa.<tailnet>.ts.net"}` | `{"url": "https://…"}`: open it in a web authentication session with callback scheme `aide`. 400 for an unknown bank or no callback URL |
| `GET /v1/finance/banks/callback` | `?state=…&code=…` (or `error=`), from the bank's page; **no token** (the one-time `state`, 30 min, is the key) | 302 to `aide://money/banks?linked=<bank id>` after the link is kept and the last 90 days read, or `aide://money/banks?error=<text>` |
| `POST /v1/finance/banks/sync` | `?force=true` to read even within 2 minutes of the last read | `{"new": 3, "banks": [Bank]}`; the app calls it when Money opens (the user is there: the bank lets Aide read beyond its 4 reads a day), then reloads. `{"new": 0, "banks": []}` when off |
| `DELETE /v1/finance/banks/{id}` | | `{"ok": true}`: the link is closed; its accounts and payments stay, `status` `unlinked`; 404 |

- **Bank:** `{"id": 2, "bank": "Intesa Sanpaolo", "country": "IT", "status": "linked", "valid_until":
  "2027-04-30T10:00:00+00:00", "days_left": 179, "last_sync_at": "…", "error": null, "accounts": [3, 4]}`. `status`
  is `linked`, `renew` (7 days or fewer left) or `expired`. `error` is the last read's problem in words ("The bank
  asked to wait: it reads again later."), `null` when it went well.
- **When it reads.** Without the user, at most 4 times a day per bank (PSD2's limit): 07:00, 12:00, 17:00 and 22:00
  local. With the user, when Money opens (`/sync`), and when Finance's `accounts` tool runs. Each read takes the
  balances and the transactions from 10 days before the last booked one (90 days the first time).
- **One payment, not two.** A bank transaction is matched, by amount, to a Wallet tap from 5 days before to a day
  after (the nearest in time, the most alike name first): the tap keeps its name, time and category, and the bank's
  text goes with it. A tap that comes after the bank's record (it waited on the phone) merges into it the same way.
  A pending transaction becomes the booked one in place.
- **Sorting.** As for taps (a merchant's rule, else the model), with the merchant taken out of the bank's text
  ("PAGAMENTO POS … ESSELUNGA TORINO CARTA N.****1234" → "Esselunga Torino"). Money in is `income`; a cash machine is
  `cash`; money between two linked accounts (an own IBAN, or the same amount out of one and into another within 3
  days, never with a full name on either side that isn't the user's) is `transfer` on both sides. So is the user's own
  money moving by the bank's text, linked or not: a card's top-up coming in ("Apple Pay Top-Up by *5372") and the
  same card's payment to Revolut on the other bank ("PAGAMENTO PRESSO REVOLUT**1234*", a credit line drawn included:
  it's spent from where it lands), Revolut's investment and savings pockets, a giroconto, and money to or from the
  user's own name (the account holder Enable Banking gives, in any word order; a refund in their name stays income).
  Paying off Advanzia's Carta YOU (its name, or Revolut's "Mastercard To" the user) and drawing from it ("Top-Up by
  *<its last4>") are tied to the card: `card` before Aide follows it, `transfer` after (Finance, Carta YOU). Records
  from before are sorted again on each read. The user's own correction always wins.
- **Privacy.** The private key and the bank data stay on `cappa`; nothing from a bank goes in the logs. Enable Banking
  sees what any account-information provider sees.

## Usage

Since 2026-10-31 (`usage.py`): every model call and paid API call is a row: OpenRouter (chat turns, asks, routines
and watches, notes, titles, digests, drafts, the planner, transcription…), the Claude plan through Claude Code,
Whisper on the server's GPU, Tavily and Google Maps. Kept 180 days. Read-only.

| Endpoint | Body | Response |
|---|---|---|
| `GET /v1/usage?days=7` | `days` 1–180 | Usage |

Usage: `{"days": 7, "total": Sum, "engines": [Sum], "purposes": [Sum], "models": [Sum], "agents": [Sum],
"conversations": [Sum + "title"], "by_day": [Sum], "recent": [Call]}`.

- Sum: `{"key": "…" or null, "calls": 12, "input": 30120, "cache_read": 210000, "cache_write": 8000, "output": 2400,
  "cost": 0.0123, "failed": 0}`. Each list is grouped by its `key` and sorted by cost, then calls. Tokens: `input` is
  the uncached part, `cache_read` and `cache_write` the cached ones.
- `total`: OpenRouter only, the money actually spent. The other engines are in `engines`.
- `engines` keys: `openrouter`; `plan` (the Claude plan: not billed per token, `cost` is what Claude Code reckons the
  run would have cost on the API); `gpu` (Whisper, no tokens, no cost, only time); `tavily` and `google_maps` (one
  call each, no tokens; `cost` 0, their own plans bill them).
- `purposes` keys are `engine:purpose`: `openrouter:chat`, `openrouter:photo chat`, `openrouter:team chat`,
  `openrouter:ask`, `openrouter:routine`, `openrouter:watch`, `openrouter:title`, `openrouter:transcribe`; anything
  else is named after the server function that made the call (`openrouter:videos.brief`, `plan:notebook.write`,
  `tavily:tools.search.search`). Names may change; show them as they are.
- `models` keys are the model id (`anthropic/claude-haiku-5.5`, `sonnet` on the plan, `parakeet` or `whisper` on the GPU, Tavily's `search` or
  `extract`, Maps' `places:searchText`, `v2:computeRoutes`…). `agents`: the agent id, null for work no agent
  did. `conversations`: the chat id (`team` for the Team chat), with its `title` when it has one. `by_day`: the UTC
  date (`2026-10-31`).
- Call: `{"at": "…Z", "engine": "openrouter", "model": "…", "purpose": "chat", "agent": "coach",
  "conversation": "c_…" or null, "input": 0, "cache_read": 0, "cache_write": 0, "output": 0, "cost": 0.0004 or null,
  "ms": 2100 or null, "ok": true}`, the latest 100, newest first. `cost` null: a model with no known price.

Since the same day, to keep turns small (#29): a chat's model sees the turn's photos as images, earlier photos only as
their `[Photo id]` lines; and a long chat sends its last 20–30 turns (moving 10 at a time, so the cache holds), Coach's
Food log its last 3–6, with a note that the earlier ones are left out (the tools still have what was done in them).

## Push

The server notifies the phone through APNs. It sends only when it has a key (`APNS_*` in `.env`) and at least one registered device; otherwise nothing is sent and everything is still in the app.

### Devices

| Endpoint | Body | Response |
|---|---|---|
| `POST /v1/devices` | `{"token": "a1b2…", "environment": "sandbox" \| "production", "name": "My iPhone", "app": "ios" \| "mac"}` | `{"ok": true}`. Adds or updates the device (keyed by `token`). `app` defaults to `ios`. |
| `GET /v1/devices` | | `{"devices": [{"token": "a1b2…", "environment": "sandbox", "name": "…", "app": "ios", "registered_at": "…", "last_push_at": "…" \| null}]}` |
| `DELETE /v1/devices/{token}` | | `{"ok": true}`, also for an unknown token. |
| `POST /v1/devices/test` | `{}` | `{"sent": 1, "failed": 0}`. Sends a visible test push to every device. |

- `token` is the APNs device token as lowercase hex. `environment` is `sandbox` for Debug builds from Xcode and
  `production` for TestFlight and App Store builds. The server must send each token to the matching APNs host.
- `app` (since 2026-10-31): `mac` is the Mac app, whose bundle ID is the phone's plus `.mac`; the server sends it
  with that topic. The Mac gets the alert pushes but not the silent ones (`sync`, `location`: the phone's jobs) nor
  `transit` (a tram to catch is the phone's).
- The app registers on every launch (the token can change), and when notifications are turned on in Settings.
  A `404` means an older server: the app ignores it.
- When APNs answers that a token is no longer valid (`410 Unregistered`), the server deletes the device. A `400
  BadDeviceToken` keeps it: that's also the answer for a good token sent to the other host (a Debug build installed
  over a TestFlight one), and the app's next registration puts the right `environment` back.

### Payloads

Every push carries an `aide` object saying what it is. The app ignores kinds it doesn't know.

| `aide.kind` | Type | When | Extra fields | On tap |
|---|---|---|---|---|
| `sync` | silent (`content-available: 1`, push type `background`, priority 5) | reminders changed on the server, a habit with `health` was counted, a meal or a Screen Time lock changed, live calls turned on or off (and the voice ready) | | (not shown) the app runs a reminders sync, writes `health_logged` and meals to Health, sets the locks, and reads `GET /v1/voice` |
| `reminder` | alert | due, but not on the phone (see the notification rule) | `reminder_id` | opens Today |
| `digest` | alert | a scheduled digest, or the wake-up briefing, is ready (not the evening one when it goes out with tomorrow's plan question, a `message` push, since 2026-11-26: Exam plan, "Tomorrow's plan") | `digest` (`daily`, `wake`, `evening`, `weekly`, `monthly`) | opens Today on the digest (since 2026-10-26; before: a new chat with it) |
| `message` | alert | an agent writes first: a routine or watch, lecture notes, a notebook proposal; or a chat reply finished after the app hung up on the stream (since 2026-10-29; title the agent's name, body the reply's first line; since 2026-10-30 also when a Live Activity was there, which the server ends first) | `conversation_id`, `routine` (a routine's or watch's post only) | with `routine`: opens Today on that note; else that conversation |
| `lecture` | alert | a lecture's notes are ready, or it failed (title "Professor · macroeconomics") | `lecture_id` | opens that lecture |
| `moodle` | alert | a Moodle sync brought new files (title "Moodle · 3 new files", a line per course naming them: "Macroeconomics: Lecture Notes: Monetary Policy, Lect: Monetary Policy"), or the login expired | `files` (the new files' ids, up to 20; since 2026-10-26), `login` (true: log in again) | lists the new files (`GET /v1/files/{id}`), each opening its PDF; the Moodle login with `login` |
| `transit` | alert, `interruption-level: time-sensitive` | a tram alert fires ("Tram 4 in 7 min: leave now") | `alert_id` | nothing special (opens the app) |
| `location` | silent (like `sync`) | a tram alert wants to know where the phone is | | (not shown) the app sends a fresh fix to `POST /v1/location` |
| `errand` | alert; `interruption-level: time-sensitive` when it needs you in the live view or waits for a Confirm | a browser errand needs you (a login, a code, a card step), asks something, waits for a Confirm (since 2026-10-30 only when its Live Activity didn't say it), is done or failed (since 2026-10-27). Not shown while the app is on that errand's chat or live view | `errand_id`, `conversation_id` | needing you in the live view: opens it (`aide://errand/<id>`); else the conversation |
| `finance` | alert | money came into a linked bank account (€10 or more, read while the app wasn't open: "Money in", "€250 from Borsa di studio"), or a bank's consent ends within a week ("Renew Intesa Sanpaolo"); since 2026-11-01 | `payment_id` or `bank_id` | `payment_id`: Money on that payment; `bank_id`: Money's accounts (Renew there) |
| `bedtime` | alert | the bedtime nudge when no `bedtime` Live Activity could start ("Bedtime at 23:10", the plan's `why`); since 2026-11-03 | `date` (the morning) | the bedtime page (`aide://settings/bedtime`) |
| `passwords` | alert | a saved password was added, changed or deleted, or a login with one failed ("UniTo password refused", "UniTo login needs you"); since 2026-11-07 | | Settings → Passwords (`aide://settings/passwords`) |
| `server` | alert; `interruption-level: time-sensitive` when `severity` is `critical` | the usage dashboard on cappa (`serveralerts.py`, every 5 min; #70, since 2026-12-10): the weekly Claude limit at 80% (`week_80`) and 95% (`week_95`, critical), the 5-hour window at 90% with over 30 min to go (`five_90`), the week's pace running out over 12 h before the reset (`week_forecast`, once a day, 9:00–22:00), one of the dashboard's machine alerts (`system`: "Disk / is 81% full (43 GB left)", temperatures and memory only on a second look in a row), the dashboard not answering for 15 min (`dashboard_down`). Each once, again only when worse or after clearing for 6 h; between bedtime and the wake time only `week_95` and a critical disk, the rest after. Title "Claude limits" or "Server". `AIDE_SERVER_ALERTS`: on, limits, system or off | `alert` (one of the above), `severity` (`warning`, `critical`), `url` (the dashboard: `AIDE_USAGE_DASHBOARD_LINK`, else `http://<host>:8765` on the tailnet) | opens `url` in the browser (http or https only) |
| `esse3` | alert | an exam session's sign-up is open on Esse3 and the user isn't signed up ("Sign-up open: Macroeconomics", "The 4 Dec exam, until 27 Nov. Sign up on MyUniTo."), once per session; since 2026-11-07 | `course_id` (when it's an Aide course) | the course's page, else Study |
| `test` | alert | `POST /v1/devices/test` | | nothing |

```json
{
  "aps": {"alert": {"title": "Morning", "body": "Two meetings today and three mails that need you."},
          "sound": "default", "thread-id": "digest"},
  "aide": {"kind": "digest", "digest": "daily"}
}
```
```json
{"aps": {"content-available": 1}, "aide": {"kind": "sync"}}
```
- Alert pushes use `thread-id` = the kind, so iOS groups them.
- Since 2026-10-30, `message` and `errand` pushes carry `apns-collapse-id` (`message-<conversation id>`,
  `errand-<errand id>`): a newer one for the same chat or errand replaces the older one in Notification Center.
- A scheduled digest is pushed to every device.
- Silent `sync` pushes are coalesced: at most one per 10 seconds, so a burst of changes sends one.

## Live Activities

Six kinds on the Lock Screen and in the Dynamic Island, all drawn by the app's widget extension:

- **`tram`**: a tram alert's countdown. When an alert fires, the server starts it (APNs push-to-start) instead of
  the `transit` push, then keeps it live (the tram's expected time, its delay, the next one) until the tram has left,
  or, once the user is on it, until they get off.
- **`agent`**: an agent at work. The app starts one when it sends a chat or Team chat message; the server keeps it
  up to date (asking another agent, writing), and when the reply is in the island pops open with it (since
  2026-11-02), to be tapped. Since 2026-10-27 the server also starts one for Professor writing notes (a notebook proposal being
  applied, a lecture's notes), and one for each browser errand.

One notification for each thing (since 2026-10-30): while an agent works, its activity is quiet; when it needs you
(a login, a question, a Confirm), the activity says so with an alert and no other push goes; when it's done or
failed, the activity goes at once and one normal push takes its place. A chat reply is the exception (since
2026-11-02): the activity pops open with it and its `message` push is quiet.
- **`event`** (since 2026-10-27): the next calendar event's countdown, started by the server 10 minutes before a
  timed event on the Work calendar ("Macroeconomics in 10 min · Aula 5"), unless leave-now has set a tram alert for it.
- **`lock`** (since 2026-11-01): a Screen Time lock while it holds, started by the server when the lock comes on
  ("Bedtime · Locked until 07:00"), counting down to when it opens.
- **`bedtime`** (since 2026-11-03): the evening's countdown to bedtime (see Apple Health, Bedtime), started by the
  server `lead_min` before it.
- **`focus`** (since 2026-11-03): a focus session (see Study, Focus sessions), started by the server when it
  starts, key `focus:<id>`, attributes `{"key", "title": "Macroeconomics", "topic": "IS-LM" or ""}`, state
  `{"phase": "focus" | "break" | "done", "since", "ends" (unix seconds), "round", "rounds", "strict", "minutes" (of
  focus so far), "over"}`. Each switch is an update with an alert (`"sound": "default"`), so the phone plays a sound
  and a haptic; the end is an `end` with `over` true, dismissed 5 minutes later. Focus rounds' locks get no `lock`
  activity of their own.

The app needs iOS 17.2 for push-to-start; older phones get the plain pushes as before.

### Tokens

| Endpoint | Body | Response |
|---|---|---|
| `POST /v1/live/tokens` | `{"kind": "tram" \| "agent" \| "event" \| "lock" \| "bedtime" \| "focus", "token": "80f1…", "environment": "sandbox" \| "production"}` | `{"ok": true}` |
| `DELETE /v1/live/tokens/{kind}` | | `{"ok": true}` |
| `POST /v1/live/activities` | `{"key": "agent:3f2a…", "token": "a91c…", "environment": "sandbox"}` | `{"ok": true}` |
| `DELETE /v1/live/activities/{key}` | | `{"ok": true}`, also for an unknown key |
| `GET /v1/live/settings` | | `{"events": true, "locks": true, "bedtime": true, "focus": true}` |
| `PATCH /v1/live/settings` | `{"events": false}` (either field, or both) | the settings |

- `/v1/live/tokens`: a **push-to-start** token (`Activity<…>.pushToStartTokenUpdates`), one per kind; a new one
  replaces the old. The app sends it on launch and when it changes, and deletes it when Live Activities are turned
  off for Aide in iOS Settings. With no `tram` token the server sends the plain `transit` push.
- `/v1/live/activities`: one activity's **update** token (`activity.pushTokenUpdates`), by the `key` in its
  attributes. For an activity the server started, the app gets its token in a short background wake and sends it.
  The app deletes the key when it ends an activity itself (the reply came in with the app open); the server then
  stops pushing (and, for a tram, stops following it). Keys and tokens older than 12 hours are dropped. Since 2026-10-27, an activity the server started
  and ended before its token came (a short job) is ended as soon as the token comes, within an hour.
- `/v1/live/settings` (since 2026-10-27): `events` (default true) turns the `event` countdowns on or off.
  `locks` (since 2026-11-01, default true) turns the `lock` countdowns on or off. `bedtime` (since 2026-11-03,
  default true) the `bedtime` one (off: a plain `bedtime` push instead). `focus` (since 2026-11-03, default true)
  the `focus` one.
- Tokens are hex, like device tokens; `environment` as for devices. A token APNs refuses (`410`, `BadDeviceToken`)
  is deleted.
- Since 2026-10-27 every `start` push carries `"input-push-token": 1`, so iOS gives the new activity an update token
  (without it a push-started activity got one only now and then, and stayed as it started). When a tram countdown's
  token still hasn't come, the server sends a silent `location` push (at most one a minute), and the app sends the
  update tokens of its activities that the server hasn't had yet (`activity.pushToken`), with the fix.

### Pushes

Push type `liveactivity`, topic `<bundle id>.push-type.liveactivity`, to the token. Priority 5 for routine updates
(no budget), 10 for start, end and updates with an `alert`.

```json
{"aps": {"timestamp": 1761120120, "event": "start",
         "attributes-type": "TramActivityAttributes",
         "attributes": {"key": "tram:1:7712345:20261022", "line": "4", "vehicle": "Tram", "stop": "Porta Nuova",
                        "code": "253", "towards": "Falchera", "alert": 1,
                        "event": "Macroeconomics at 09:00" or null},
         "content-state": {"at": 1761120540, "leave": 1761120120, "walk": 300, "live": true, "delay": 120,
                           "next": 1761121140, "gone": false},
         "stale-date": 1761120660,
         "alert": {"title": "Tram 4 in 7 min: leave now", "body": "Porta Nuova (stop 253), towards Falchera. …",
                   "sound": "default"}}}
```

- Field names in `attributes` and `content-state` are what ActivityKit decodes, so they're single words (no
  snake_case), and **times are Unix seconds** (not ISO strings).
- `event` is `start` (push-to-start, with `attributes-type`, `attributes` and `alert`), `update` or `end` (with
  `dismissal-date`, Unix seconds; now dismisses it at once).

**`tram`** (`TramActivityAttributes`). Attributes: `key` (`tram:<alert id>:<trip>:<service day>`), `line`,
`vehicle` (`Tram`, `Bus`, `Metro`, `Train`), `stop` (name), `code` (the sign's number), `towards` (or null),
`alert` (the alert's id). Content state:

| Field | Meaning |
|---|---|
| `at` | when the tram is expected at the stop (live delay included) |
| `leave` | when to leave: `at` minus the walk minus 3 minutes (2 before 2026-11-02; so you're at the stop early), or null for an "N minutes away" alert |
| `walk` | seconds from the phone to the stop, or null when the location isn't known |
| `live` | false: timetable only |
| `delay` | seconds late (negative: early), null when not live |
| `next` | the next one's expected time, or null |
| `gone` | the tram has left the stop (the last update, sent with `end`) |
| `stops` | since 2026-10-27: the stops it has still to reach before yours (0: yours is its next), or null |
| `near` | since 2026-10-27: the stop it's at or has just left (its first stop, before it sets off), or null |
| `starts` | since 2026-10-27: when it leaves its first stop, if it hasn't yet; else null |
| `feed_down` | since 2026-10-27: GTT's live feed isn't coming through, so `live` is false for every tram |
| `at_stop` | since 2026-10-27: the phone is at the stop (show that instead of when to leave) |
| `riding` | since 2026-10-27: the user is on it. Then `at` is when it gets to `to` (or, without one, to `near`), `near` is its next stop, `stops` the stops before `to` (0: `to` is next; null without `to`), and `leave`, `walk`, `delay`, `next` are null |
| `to` | since 2026-10-27: where the user gets off (the first ride's stop from Maps, for leave-now and "be there by"), or null |
| `seen` | since 2026-11-02: when GTT last placed the tram (Unix seconds), or null when it isn't seen; then `at` comes from where it is, not GTT's guess, and moves later while it's held up |
| `here` | since 2026-11-02: the tram is at the user's stop now |
| `missed` | since 2026-11-02: the time of the tram the user just missed or won't make, on the update that moves to the next one (with an `alert`, "You missed the 13:48 tram 10" or "You won’t make…"); else null |

The server looks every 10 s (30 s before 2026-11-02) and updates it when `at` or `leave` moves by 45 s or more, the
tram reaches another stop (`stops`, `near`, `starts`, `here`), `live`, `next`, `feed_down`, `at_stop` or `missed`
change, or `seen` is a minute newer; `stale-date` is `at` (or now, if later) plus 2 minutes. Tram updates go at APNs
priority 10 (iOS held priority-5 ones for minutes while the phone slept), so the app declares
`NSSupportsLiveActivitiesFrequentUpdates` for the larger budget.

Since 2026-11-02 the server reads GTT's vehicle positions (GTFS-RT VehiclePositions, every 10 s) beside its
predictions, and places each tram on its trip's stops: `at` is when GTT last saw it plus the timetable's time from
there to the stop, `near` and `stops` are where it really is. A tram that's late stays on the countdown (never "gone"
because its time has passed); it's gone once it has passed the stop, or, when GTT doesn't see it, 3 minutes after
its time.

Since 2026-10-27 it follows the user with the app's fixes (see Location):
- **Before the tram:** the walk and `leave` are worked out again from each fix, and the tram is the first the user
  can make: an earlier one once they're closer (or at the stop), a later one when they can no longer make it (a
  minute's hurry allowed). A switch is an `update` with an `alert` ("Tram 4 in 2 min"); the key stays the same.
- **When it comes:** a phone next to the tram (since 2026-11-02, within 80 m of where GTT sees it), or moving along
  its line away from the stop, is on board: `riding`. Still at the stop once it has gone, the user missed it: the next
  one is followed, with `missed` and an alert ("You missed the 13:48 tram 10", "Next: 13:56."), twice at most.
  Neither (off the line, far from the stop, or no fixes): it ends; with fixes, a fix has up to 4 minutes to say.
- **Can't make it** (since 2026-11-02): when the walk plus 3 minutes is longer than the tram is away, it moves to the
  next one with `missed` and an alert ("You won’t make the 13:48 tram 10", "6 min walk, it's 3 min away. Next:
  13:56, leave by 13:50.").
- **On board:** an `update` with an `alert` ("Porta Susa is next": get off at the next stop) when `to` is next; the
  end, dismissed 2 minutes later, once it has reached `to`, the phone is 600 m from the tram's stretch of line (they got
  off), or it's at its last stop. The end state has `riding` and `gone` true.

**`agent`** (`AgentActivityAttributes`). Attributes: `key` (`agent:<conversation id>`, the Team chat's is
`agent:team`), `agent` (its id; for the Team chat, whoever answers first), `name`, `color` ("#RRGGBB"),
`conversation` (the conversation id, or `team`), `title` (the routine's title, or null for a chat). Content state:

| Field | Meaning |
|---|---|
| `status` | `working`, `asking` (Aide asked another agent), `writing` (the reply is coming), `done`, `failed`; for an errand also `browsing` and `needs_you` (since 2026-10-27) |
| `detail` | a few words for `asking` ("Asking Coach") or `failed`; else empty |
| `text` | `done`: the reply's first line, cut to about 140 characters; else empty |
| `since` | when it started working |

- A chat turn: the app starts the activity (status `working`) and registers its key; the server sends `update`s as
  the turn goes (each ask; `writing` once, when the reply starts), at most one per 2 seconds, priority 5. About 3 s
  after the turn ends, if the key is still there (the app isn't in front), it sends an `update` with `done` (`text`
  the first line) and an `alert` (title the agent's name, body the first line), so the Dynamic Island pops open with
  the reply and stays on Done, tapped to open the chat; `stale-date` 16 minutes on. Then the `message` push, quiet
  (`interruption-level` `passive`, no sound: only in Notification Center). 15 minutes later, unless the app has
  ended it (it ends a `done` one when it comes to the front), an `end` dismissed at once. If the update doesn't go,
  the `end` goes at once and the push is a normal one. A server restart meanwhile ends it with its `done` state
  (since 2026-11-02; 2026-10-30 to 11-01: an `end` dismissed at once and a normal push; before: an alert on the
  activity and an `end` dismissed after 30 minutes). A failed turn ends with `failed`, no alert, dismissed at once.
  A turn that started a browser errand hands over to the errand's activity: when the server has an `agent` start
  token, the turn's activity ends at once with no push, since the errand's is what comes next.
  An app that lost the stream leaves the activity to the server (no `failed` of its own, no delete) while the
  chat's history says `working`, so the `message` push still comes.
- Routines start none (since 2026-10-30; before, each scheduled run had one with a "Working on it" alert): the
  `message` push with the result is a routine's one notification.
- A notes job (since 2026-10-27): the server push-starts it under the key `notes:<proposal id>` (a notebook
  proposal being applied) or `notes:<lecture id>` (a lecture of a course), agent `professor`, `conversation` the chat
  the result goes to (the proposal's own, else the course's), `title` the course's name, with a quiet alert
  ("Professor · Macroeconomics", "Writing 5 topics"). Updates as it goes (status `writing`, `detail` the step:
  "Transcribing the lecture", "Writing the notes", "Writing The IS-LM model, Crowding out"), at most one per 2 s,
  then `end` with `done` (`text` the result) or `failed`, dismissed at once: the `message` or `lecture` push that
  follows is the notification. Its content state has two more fields, `done` (topics written so far, failed ones
  included) and `total` (the topics being written); both null on lecture notes and absent on every other agent
  activity.
- A browser errand (since 2026-10-27): the server push-starts it when the errand begins, under the key
  `errand:<errand id>`, agent `aide`, `conversation` the errand's chat, `title` the errand's, with a quiet alert
  ("Aide · USB-C cable"). Status `browsing` with `detail` the step ("Opened amazon.it", "Clicked Aggiungi al
  carrello"), at most one update per 2 s; `needs_you` with an `alert` when it waits for the user (`detail`: "Log in
  to Amazon", the question, "Confirm: Order the cable"; `stale-date` 30 minutes on). Since 2026-10-30 that alert is
  the one notification: the `errand` push for it goes only when the activity didn't take the update (no start token,
  no update token yet, APNs refused it). After 30 minutes waiting the activity ends at once, still `needs_you` (the
  errand goes on waiting in its chat and in Waiting for you), and a new one starts when the errand goes on. Back to
  `browsing` when it goes on (one activity across the whole errand); then `end` with `done` (`text` the result) or
  `failed`, dismissed at once. Its content state has more fields, absent on every other agent activity: `errand`
  (the errand's id), and since 2026-11-02 `site` (the errand's site, "amazon.it", or null) and `steps` (the earlier
  step lines, oldest first, up to 2; the expanded island shows them faint above `detail`); `done` and `total` are null.
  Every line the errand writes for the user (`detail`, the questions, the result) is in English since 2026-11-02,
  whatever the site's language.
  Tapping it opens the live view while it needs you (`aide://errand/<id>`), else the conversation.
- Tapping the activity opens the conversation (`aide://conversation/<id>`; the Team chat: `aide://team`).
- When the server starts (since 2026-10-30), it ends at once, as `failed` with `detail` "Interrupted", every chat,
  errand and notes activity whose key it still has: the restart cut their jobs off. Tram, event and lock
  countdowns are followed again instead.
- Opening a chat in the app ends its `agent:<conversation id>` activity and clears that chat's delivered
  notifications.

**`event`** (`EventActivityAttributes`). Attributes: `key` (`event:<12 hex of the uid's hash>:<start, Unix>`),
`title`, `calendar`. Content state: `start` and `end` (Unix seconds; `end` null when there's none), `place` (the
event's location, or null) and `started` (it has begun: the last update). Since 2026-10-27 also `since` (Unix
seconds: when the countdown began, for a bar filling up to `start`), `notes` (the event's notes' first line, at most
80 characters, or null) and `then` (`{"title", "start"}`: the next timed event the same day, or null); the app
treats them as optional.

- Started 10 minutes before a timed (not all-day) event on the Work calendar, with a quiet alert ("Macroeconomics in
  10 min", body the place, else "At 09:00"); `stale-date` 10 minutes after the start. (30 minutes and any calendar
  until 2026-10-27.) `then` can be an event on any calendar. An event moved off Work ends its countdown at once.
- Not for an event leave-now has set a tram alert for (the tram's activity takes you there); a tram alert set while
  it's on ends it at once.
- An `update` when the event moves or its place changes; `end` with `started` true at the start, dismissed 10
  minutes later; `end` dismissed at once when the event is deleted or moved to another calendar.
- Tapping it opens Today (`aide://today`).

**`lock`** (`LockActivityAttributes`, since 2026-11-01). Attributes: `key` (`lock:<lock id>:<the start, Unix>`, one
per time a lock holds), `title` (the lock's). Content state:

| Field | Meaning |
|---|---|
| `until` | when it opens (Unix seconds) |
| `since` | when it came on: a bar fills from here to `until` |
| `strict` | only an emergency pass ends it early |
| `over` | it has opened (the last update, sent with `end`) |

- Started when a lock comes on: a schedule's start, Lock now, Coach's one-off (a change to the locks is looked at
  at once, else every minute), with a quiet alert (title the lock's, body "Locked until 07:00", plus ", strict");
  `stale-date` is `until`. None with less than 2 minutes left, or with `locks` off in `/v1/live/settings`.
- An `update` when `until` moves; `end` with `over` true when it opens (dismissed 2 minutes later), or dismissed at
  once when it's unlocked early, switched off or deleted.
- A server restart doesn't end it: it's followed again, like trams and events.
- The phone only: limits that run out aren't shown (the phone tells the server about those at its next sync).
- Tapping it opens the Screen tab (`aide://screen`).

**`bedtime`** (`BedtimeActivityAttributes`, since 2026-11-03). Attributes: `key` (`bedtime:<the morning's date>`),
`title` ("Bedtime"). Content state:

| Field | Meaning |
|---|---|
| `bedtime` | when to be in bed (Unix seconds): the countdown |
| `wake` | the planned wake time |
| `since` | when the nudge went: a bar fills from here to `bedtime` |
| `need_min` | the night's sleep need, minutes |
| `over` | bedtime has come (the last update, sent with `end`) |

- Started at the nudge with an alert (title "Bedtime at 23:10", body the plan's `why`); `stale-date` is `bedtime`
  plus 15 minutes. `end` with `over` true at the bedtime, dismissed 15 minutes later.
- Tapping it opens the bedtime page (`aide://settings/bedtime`).

## Widgets

The app's widget extension reads the server itself, with the server URL and token the app shares with it (an App
Group keychain item), and draws from the last good answer when the server can't be reached. The app reloads the
widgets after a sync, a chat reply, a check-in and the like. They use these endpoints, nothing widget-only except
`POST /v1/reminders/{id}/complete` and `GET /v1/transit/nearby`:

| Widget | Reads | Taps |
|---|---|---|
| Today | `GET /v1/today` | a reminder's tick box: `POST /v1/reminders/{id}/complete`; the rest: `aide://today` |
| Health | `GET /v1/food`, `GET /v1/habits` | a habit: `POST /v1/habits/{id}/check`, a limit habit's +1: `POST /v1/habits/{id}/count`; the rest: `aide://health` (the tab) |
| Objectives | `GET /v1/objectives` (the day's, then the week's) | a hand-ticked one: `PATCH /v1/objectives/{id}` `{"done": true}`; the rest: `aide://objectives` (Today's habits and objectives) |
| Team | `GET /v1/agents` | an agent: `aide://agent/<id>` (its latest chat); the Lock Screen's "Talk to Aide": `aide://voice` |
| Departures | `GET /v1/transit/nearby` | opens the app |
