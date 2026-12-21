# Errand race, 2026-12-15: Aide vs Claude in Chrome vs Muse

Six read-only web errands, the same Italian prompt to each (`raw/tasks.json`), one after another. Time is from sending
to the final answer (wall clock).

- **Aide:** a new side chat per task through the API on cappa (`raw/aide_race.py`), errands in Aide's Chrome (Playwright, on
  the Claude plan through the Agent SDK). One errand at a time.
- **Claude in Chrome:** Claude Code (Opus) driving the user's own Chrome on the Mac through the extension, with page
  scripts allowed (site APIs, fetch + DOMParser).
- **Muse:** Meta's Muse on muse.ai in Chrome (the user's account), a new side chat per task. The iPhone app couldn't be
  driven: the phone was locked.

## Results

| Task | Claude in Chrome | Aide | Muse |
|---|---|---|---|
| Train Turin→Milan, Fri 18 Dec, 7–11 | 90 s ✓ | 213 s ✓ | 169 s ✓ |
| Amazon USB-C 100 W 2 m under €15 | ✗ blocked | **29 s ✓** | 355 s ✗ |
| Flight Turin→London, 15–17 Jan | **26 s ✓** | 66 s ~ | 90 s ✓✓ |
| Sushi on TheFork, Sat 19 Dec 20:30, 2 people | 90 s ✓ | 118 s ✓ | 135 s ✓✓ |
| Used iPhone 15 on Subito, Turin, under €450 | 44 s ✓ | 46 s ✓ | 320 s ✓✓ |
| Hotel in Rome on Booking, 22–24 Jan, under €120/night, ≥8.5 | 38 s ✓ | 32 s ~ | 183 s ✓ |
| **Total, answered** | **288 s, 5/6** | 504 s, **6/6** | 1,252 s, 5/6 |

✓✓ the best answer of the three; ~ answered with a gap.

### What each said

**Train.** All three found the same fares.
- Claude in Chrome: Trenitalia RV €12.90 (07:05 Porta Susa / 07:10 Porta Nuova); Italo 07:30 PN→08:31 €21.90; FR9519 07:00
  €27.90. Through lefrecce.it's own JSON API (2 calls) and Italo's form.
- Aide: RV 2017 07:54 €12.90 (said the 07:10 needs changes), Italo €21.90, FR €27.90.
- Muse: same as Aide. It gave an Italo-only answer first, and flagged the Macro exam that Friday in the calendar.

**Amazon.**
- Claude in Chrome: the extension refuses amazon.it ("Claude cannot access this site").
- Aide: INIU 100 W 2 m, €7.59, 4.7★ (64,205), delivered Friday.
- Muse: Amazon showed its error or bot page to Muse's browser. Muse gave up and offered the live browser, a retry, or
  other shops.

**Flight.**
- Claude in Chrome: Google Flights with the search in the address. Ryanair €51 TRN–STN Fri 21:45–22:45, back Sun
  09:45–12:45; BA €108, easyJet €120.
- Aide: a chat answer, no errand. Ryanair €51, but no return times (it didn't click through to the return leg).
- Muse: FR467/FR466, both legs with times. Alternatives that shape the weekend: Friday morning €77, Sunday evening €110,
  easyJet €147.41.

**Restaurant.**
- Claude in Chrome: Fugu 9.5 €36, Sans Soushì 9.3 €35, Maika 9.2 €26, Kobe 9.5 €35. Two calls lost on guessed URLs.
- Aide: all 25 places with a 20:30 slot, value picks; said Koi had none.
- Muse: one pick, Samurai Frejus 9.4 (4,632) €28, via Frejus 12, plus a table with addresses and slot discounts.

**Subito.**
- Claude in Chrome: 350 € Torino 128 GB like new (671880420); 450 € Grugliasco 256 GB battery 89% (671742155); 450 €
  Moncalieri battery 100% (671837292). Skipped a suspicious Pro Max at 430 €.
- Aide: 330 € battery 76% (671276457), 350 € (671880420), 350 € battery 78% with a dent (671767990). Dropped the faulty
  Pro Max.
- Muse: about 19 listings checked. Manuel 350 € battery 85% with the box, seller 5.0/20, TuttoSubito shipping, ad from 5
  Sep; Alessandro 350 €, posted 14 Dec, a duplicate ad; Daniele 390 € pink. Offered to draft messages to the sellers
  (IMEI, iCloud). Links through l.meta.ai.

**Hotel.**
- Claude in Chrome: hotels only. Santa Prassede 9.4 €235 total, Domus Praetoria 9.3 €184, Hotel Canada 9.2 €223.
- Aide: an apartment as #1 (a Vatican flat, 10, €187), Vatican Rooms Irene 9.6 €229, Domus Iulia 9.5 €208. Used Booking's
  9+ filter and read only the first ~12 results.
- Muse: Relais Cola di Rienzo 9.3 €214 with breakfast and free cancellation, Momo Central Rome 1 9.1 €145, Vaticano 38
  Suites €177. Said these are B&Bs, not big hotels.

## Reading it

- **Claude in Chrome is the fastest** where it can go: it reads pages as text in one call, sends several actions at a
  time, and uses a site's own API or a search in the address instead of filling in forms. Big sites block it (Amazon).
- **Aide is the only one that answered all six**, and the fastest on Amazon and Booking. It loses time on forms (one
  action per model call) and once crashed (below).
- **Muse gives the best answers** (one pick with the reason, both legs of a flight, seller and listing checks, the
  calendar) and is by far the slowest: 2.5× Aide, 4× Claude in Chrome.

## Why Aide was slower on the train (213 s against 90 s)

From errand 63's 60 steps (`raw/aide.jsonl`) and the server log (`raw/aide-server-log.txt`):

1. **It crashed halfway and redid Italo.** At 11:40:18 the errand failed with `Reached maximum number of turns (60)`
   from the Agent SDK (`errands.py` `_loop` → `engine.run(..., max_turns=…)`), though an errand is allowed 80 actions.
   The browser was reopened (`TargetClosedError` from `open_page` ×3) and the phase tried again from the start,
   filling in Italo's form a second time: about 70 s.
2. **One action per model call.** Each click or field is a round trip to the model, 2–4 s each, 60 of them.
3. **Trenitalia through the form, last.** Station, arrival, date, time, wait, read, where the site's JSON API answers in
   two calls.
4. **Missteps:** "Inverti stazioni" by mistake, "Went back" twice on the departure field.

Flight (66 s against 26 s): a chat turn reading Google Flights over several model rounds, never clicking the €51
option for the return times. Claude in Chrome put the whole search in the address (`?q=flights from Turin to London
2027-01-15 to 2027-01-17`) and read the results in one call.

## Possible fixes (all four made 2026-12-21)

1. **The crash:** the SDK's turn cap at least the errand's action allowance, or a retried phase that carries on from
   where it got to instead of starting over. The biggest and quickest win.
2. **Several actions per model call** (click, type, Enter, read) in an errand.
3. **Site shortcuts:** Trenitalia's BFF API (`/Channels.Website.BFF.WEB/website/locations/search`, `ticket/solutions`),
   Google Flights with `?q=` in the address, Booking's filters in the address
   (`nflt=review_score%3D80%3Bprice%3DEUR-min-120-1%3Bht_id%3D204&order=bayesian_review_score`).
4. **Muse's habits in the errand prompt:** one pick with the reason first; on flights, click through to the return leg;
   keep to the request's constraints (hotels, not apartments) and look past the first dozen results; check the
   calendar for a clash.

Made on 2026-12-21: (1) at the plan's 60-turn cap a phase carries on from the page in a fresh stretch (up to 4),
and a site's browser that closed is launched again (the retry's `TargetClosedError`s); on OpenRouter, running out of
rounds asks "Go on?" instead of reporting done. (3, 4) the errand prompt puts searches in the address (Google Flights
`?q=`, Booking's `nflt` filters), keeps to the request (hotels, past the first dozen) and gives both legs of a return
trip. Rerun the same day: train (8 Jan) 228 s, right, through one turn cap with no restart; hotel 20 s (was 32 s),
filters in the address, hotels only. The train is still slow: one action per model call (fix 2).

Then (2): `do_steps`, up to 8 page actions in one model call, each through its own tool and guard, stopping at the
first that fails or when the page moves to another address, and giving back the page after them.

Reruns after (2) weren't steady (one complete, one stopped by the plan's limit, one reading Trenitalia only to
08:00 and stuck on Italo's "Attendere prego"), so Trenitalia got its shortcut the same evening: `trenitalia_trains`
(`tools/trains.py`, lefrecce.it's JSON API) gives all 25 trains from 07:00 to 11:00 with fares in 3.8 s.

Also seen in the log: APNs `BadDeviceToken` for the errand's Live Activities. Not the errands' at all: every push to the
phone had been refused since 14 Dec (the Release build is signed for development, so its tokens are sandbox ones, but
`#if DEBUG` told the server "production"). The server now tries the other host on `BadDeviceToken` and keeps the one
that works; the app reads `aps-environment` from its profile.

## Raw data (`raw/`)

- `tasks.json`: the six prompts.
- `aide_race.py`: the script that ran Aide's side (on cappa in `~/errand-race/`; reads the API token from `.env`).
- `aide.jsonl`: Aide's log, an event a line: sent, the chat's reply, statuses, the end with the result and every step.
- `aide-server-log.txt`: the server log around errand 63's crash.
- `chrome.log`: Claude in Chrome's start and end times (epoch) and answers.
- `muse.log`: Muse's times and answers.
