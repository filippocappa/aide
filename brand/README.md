<p align="center"><img src="promo/social-preview.png" width="100%" alt="Aide: a personal assistant for one person, through chat"></p>

# Aide brand kit

Pebble, the colours, the screenshots and the promo images, all in one place. Everything here is drawn
by the two scripts in [`source/`](source); nothing is hand-edited.

| Folder | What's in it |
|---|---|
| [`logo/`](logo) | SVG masters: Pebble in black, Slate and white, the small cut, the faces, the props at work, the breathing animation |
| [`png/`](png) | PNG exports: the same marks at 1024 px, the lockups, the avatar, the 3D Pebble, the faces and poses in 3D, the app icon (light and dark) |
| [`promo/`](promo) | Ready-made images: GitHub's social preview, iPhone and Mac shots, the faces, the palette |
| [`screenshots/`](screenshots) | The app as it is: [iPhone](screenshots/iphone) (900 × 1950) and [Mac](screenshots/mac) (2400 × 1394) |
| [`source/`](source) | `pebble.py` (the geometry, writes `logo/` and the app icon's layer) and `render.py` (writes `png/` and `promo/`) |

## Pebble

A smooth stone with content, closed eyes: Aide at rest, nothing to worry about.

<p>
  <img src="png/avatar.png" width="15%" alt="Pebble on Sand">
  <img src="png/app-icon-light.png" width="15%" alt="App icon, light">
  <img src="png/app-icon-dark.png" width="15%" alt="App icon, dark">
  <img src="logo/idle.gif" width="15%" alt="Pebble breathing">
</p>

| File | Use |
|---|---|
| `logo/pebble-slate.svg`, `png/pebble-slate.png` | The colour mark, on light backgrounds |
| `logo/pebble.svg`, `png/pebble-black.png` | One colour, black |
| `logo/pebble-white.svg`, `png/pebble-white.png` | On dark backgrounds and photos |
| `logo/pebble-small.svg` | 16 to 32 px: a bigger body, heavier eyes (the Mac menu bar's Pebble) |
| `png/lockup-slate.png`, `png/lockup-white.png` | Pebble with the name, for headers and slides |
| `png/pebble-3d-ball.png` | Pebble as the app shows it: Sand, lit from the top left, in its dark glass ball |
| `png/pebble-3d.png` | Pebble in 3D on its own (Slate, transparent), for light backgrounds |
| `png/avatar.png` | Profile pictures: Pebble on a Sand tile, safe for a circle crop |
| `png/app-icon-light.png`, `png/app-icon-dark.png` | The app icon, flat, for pages and slides (the real one is `ios/Aide/Aide/AppIcon.icon`) |
| `logo/idle.gif`, `logo/idle.svg` | Pebble breathing, with a blink every ~4 s (the SVG is CSS and respects reduced motion) |

The eyes are holes, not white shapes, so whatever is behind shows through. The app icon is an Icon Composer
document with one layer, Pebble, from `pebble.py`. Its colours per appearance are in its `icon.json`: Slate on
Sand in light, Sage on near-black in dark, a white Pebble when tinted. iOS and macOS add the glass themselves.

## Flat and 3D

There is one Pebble. As the logo it's flat: the SVG masters, the one-colour files, the small cut, the lockups, the
avatar, the mark beside the name in the promos and the app icon (iOS and macOS add the glass). As a character it's lit as the app lights it (`shaded()` in
`ios/Aide/Aide/Support/Figure.swift`, `PebbleFrame` in `Views/LivePebble.swift`): no 3D model, the flat shape with an
inner light along the top edge and shade along the bottom, a glossy spot up and to the left, the lower half a
little darker, and around it a dark glass ball with a glow, a glint and a rim. `render.py` draws the same in SVG
(`pebble3d`), so the faces and the poses match the app.

## Faces

Pebble's expression follows what's happening in a chat. SVGs on a Sand tile in `logo/expressions/`, 3D PNGs in
`png/expressions/`.

<p align="center"><img src="promo/faces.png" width="100%" alt="Calm, awake, thinking, happy and sleeping"></p>

At work (2026-12-10) Pebble holds what it's at, cut from its body by a thin gap so it still reads in one colour:
a thought bubble before the first step, a magnifier (the web, weather, trams, maps), a book (a page, a file), a
pencil (writing the reply), the calendar, mail, a heart (health), a cursor (clicking through a page, an errand), a bag (shopping), a map, a
tram, and the sky for the weather (sun, cloud, rain, snow, umbrella, moon).
SVGs in `logo/working/`, 3D PNGs in `png/working/` (the prop in its own colours there); `pebble.py` also writes the app's `Support/PebbleProps.swift`, and
the app moves them (`LivePebble.workLook`).

<p align="center"><img src="png/working/thinking.png" width="11%" alt="thinking"><img src="png/working/searching.png" width="11%" alt="searching"><img src="png/working/reading.png" width="11%" alt="reading"><img src="png/working/writing.png" width="11%" alt="writing"><img src="png/working/calendar.png" width="11%" alt="calendar"><img src="png/working/mail.png" width="11%" alt="mail"><img src="png/working/health.png" width="11%" alt="health"><img src="png/working/doing.png" width="11%" alt="doing"><img src="png/working/shopping.png" width="11%" alt="shopping"></p>

## Colours

<p align="center"><img src="promo/palette.png" width="100%" alt="Slate, Sand, Sage and Glass"></p>

| Name | HEX | Use |
|---|---|---|
| Slate | `#34413F` | Pebble, ink, buttons in light mode |
| Sand | `#ECE5D8` | Tiles, eyes on Slate, buttons in dark mode |
| Sage | `#94ADA8` | Pebble on the dark app icon |
| Glass | `#0F0F0F` | The ball Pebble sits in, in the app and the 3D marks |

The pages' own hues (Study's purple, Health's green) are the app's, not the brand's. Type is the system's: SF Pro in the app and in these images.

## Screenshots and promo

<p align="center"><img src="promo/iphone.png" width="100%" alt="Five iPhone screens: Health, an errand's results, the chat with a Glovo order waiting for Confirm, a booked train, Food"></p>
<p align="center"><img src="promo/mac.png" width="100%" alt="The Mac app: Study, Health and the chat"></p>

- `promo/social-preview.png` (2560 × 1280, GitHub's 1280 × 640 at 2×, under 1 MB) is for the repo's Settings → General →
  Social preview.
- `promo/iphone.png` (3200 × 1880) and `promo/mac.png` (2800 × 1720) are for slides and posts.
- The raw screens are in `screenshots/`. Chat, booking, errands, places, checkout, Health and Food show a made-up
  day (13 December 2026) on a copy of the server with the private parts taken out: the errands (a Glovo order at
  its Confirm, a Frecciarossa booked, dumbbells, a fish restaurant) never ran for real. Study and Screen are real.

## Rules

- **Clear space:** keep at least one eye-width (~26 units on the 256 grid) free around Pebble.
- **Minimum size:** 24 px for the regular mark. Below that, use `pebble-small.svg`.
- **Don't:** stretch it, add outlines, shadows or gradients to the flat mark, give it a mouth, or colour the eyes
  apart from the background.
- The logo is always flat; the app's 3D look is for Pebble as a character (faces, poses). Don't light the flat SVGs
  some other way: use `pebble3d` in `render.py`.

## Making it again

```bash
python3 brand/source/pebble.py        # the SVGs in logo/ and the app icon's layer
python3 brand/source/render.py        # png/ and promo/ (needs Google Chrome; render.py promo/faces for one)
uv run --no-project --with cairosvg --with pillow python3 brand/source/pebble.py --gif   # logo/idle.gif
```

Change the geometry in `pebble.py` (Pebble, the faces, the props) and the layouts in `render.py`. New
screenshots go in `screenshots/` under the same names, then run `render.py` again.
