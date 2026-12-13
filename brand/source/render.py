"""Render the brand kit's PNGs and promo images: each is a small HTML page, photographed by headless Chrome.

    python3 brand/source/render.py              # everything (needs Google Chrome; no Python packages)
    python3 brand/source/render.py promo/faces  # just the ones whose path starts with that

The SVGs come from pebble.py (run it first after changing the geometry); the screenshots from brand/screenshots/.
"""

import subprocess
import sys
import tempfile
from pathlib import Path

import pebble
from pebble import BODY, EXPRESSIONS, PAINT, SAND, SLATE, WORKING, _el, both, dot_eye

BRAND = Path(__file__).resolve().parent.parent
SHOTS = BRAND / "screenshots"
CHROME = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

INK = SLATE
DARK = "#1F2726"     # Slate at night: the promo images' dark ground
SAGE = "#94ADA8"     # Pebble on the dark app icon (AppIcon.icon)
FONT = "-apple-system, 'SF Pro Display', 'Helvetica Neue', sans-serif"

GLASS = "#0F0F0F"    # the ball Pebble sits in, in the app (LivePebble.swift, `PebbleFrame`)
FACES = {
    "calm": "The logo. At rest",
    "awake": "Listening, replying",
    "thinking": "Working on something",
    "happy": "Done",
    "sleeping": "Offline, quiet hours",
}


# -- pieces ----------------------------------------------------------------------------------------------------


def mark(d: str, fill: str, size: float, shade: bool = False, scale: float = 1.0) -> str:
    """An inline SVG of one path. `shade` lights it from above as the app does (Figure.swift, `shaded()`)."""
    t = f' transform="translate(128 128) scale({scale}) translate(-128 -128)"' if scale != 1 else ""
    gid = f"g{abs(hash((d, fill, size))) % 10**8}"
    grad = (
        f'<defs><linearGradient id="{gid}" x1="0" y1="0" x2="0" y2="1">'
        f'<stop offset="0" stop-color="#fff" stop-opacity=".3"/><stop offset=".55" stop-color="#fff" stop-opacity="0"/>'
        f'<stop offset="1" stop-color="#000" stop-opacity=".12"/></linearGradient></defs>'
        f'<path fill="url(#{gid})" fill-rule="evenodd"{t} d="{d}"/>'
        if shade else ""
    )
    return (
        f'<svg viewBox="0 0 256 256" width="{size}" height="{size}" style="display:block;overflow:visible">'
        f'<path fill="{fill}" fill-rule="evenodd"{t} d="{d}"/>{grad}</svg>'
    )


# -- Pebble in 3D, as the app draws it ---------------------------------------------------------------------------
# Not a model: the flat shape lit like a soft round stone (Figure.swift, `shaded()`): the top edge catches the light
# and the bottom falls into shade (inner shadows, so the eyes look set in), a glossy spot up and to the left, the
# lower half darker. `ball` puts it in the dark glass ball the app shows it in (LivePebble.swift, `PebbleFrame`).
# Lengths are fractions of s, the figure's frame times its scale: 256 units on the body's own grid.

_ids = iter(range(10**6))


def _inner(fid: str, shadows) -> str:
    """A filter painting inner shadows (colour, opacity, radius, dx, dy) over the shape, in its own units."""
    out = [f'<filter id="{fid}" x="-30%" y="-30%" width="160%" height="160%" color-interpolation-filters="sRGB">'
           '<feComponentTransfer in="SourceAlpha" result="inv"><feFuncA type="table" tableValues="1 0"/>'
           '</feComponentTransfer>']
    names = []
    for i, (colour, opacity, radius, dx, dy) in enumerate(shadows):
        out.append(f'<feOffset in="inv" dx="{dx:.2f}" dy="{dy:.2f}"/><feGaussianBlur stdDeviation="{radius / 2:.2f}"'
                   f' result="b{i}"/><feFlood flood-color="{colour}" flood-opacity="{opacity}"/>'
                   f'<feComposite in2="b{i}" operator="in"/><feComposite in2="SourceAlpha" operator="in" result="s{i}"/>')
        names.append(f"s{i}")
    out.append("<feMerge><feMergeNode in=\"SourceGraphic\"/>" + "".join(f'<feMergeNode in="{n}"/>' for n in names)
               + "</feMerge></filter>")
    return "".join(out)


def _figure3d(face: str, fill: str, scale: float = 1.2, at_work: bool = False) -> str:
    """Pebble lit, in a 256 frame: the body, then what it holds at work in the prop's own colours."""
    n = next(_ids)
    work = WORKING.get(face) if at_work or face not in EXPRESSIONS else None
    if work:
        dx, dy, r = work[3]
        d = BODY + both(dot_eye, dx=dx, dy=dy, rx=r, ry=r * (0.7 if face == "writing" else 1))
    else:
        d = BODY + EXPRESSIONS[face]
    t = f"translate(128 128) scale({scale}) translate(-128 -128)"
    S = 256  # s on the body's grid
    # Where the light hits, a little up and left of the body's middle, in the frame's units (EllipticalGradient:
    # a radius fraction of 0.5 reaches the frame's edge).
    cx, cy, rad = (0.5 - 0.11 * scale) * 256, (0.5 - 0.12 * scale) * 256, 0.3 * scale * 256
    out = [
        "<defs>",
        _inner(f"in{n}", [("#fff", 0.4, 0.025 * S, 0.01 * S, 0.022 * S), ("#000", 0.42, 0.055 * S, -0.012 * S, -0.04 * S)]),
        f'<clipPath id="cl{n}"><path transform="{t}" clip-rule="evenodd" d="{d}"/></clipPath>',
        f'<radialGradient id="sp{n}" gradientUnits="userSpaceOnUse" cx="{cx:.1f}" cy="{cy:.1f}" r="{rad:.1f}">'
        '<stop offset="0" stop-color="#fff" stop-opacity=".45"/><stop offset=".5" stop-color="#fff" stop-opacity=".12"/>'
        '<stop offset="1" stop-color="#fff" stop-opacity="0"/></radialGradient>',
        f'<linearGradient id="lo{n}" gradientUnits="userSpaceOnUse" x1="0" y1="0" x2="0" y2="256">'
        '<stop offset=".5" stop-color="#000" stop-opacity="0"/><stop offset=".85" stop-color="#000" stop-opacity=".2"/>'
        "</linearGradient>",
        "</defs>",
        f'<g transform="{t}"><path filter="url(#in{n})" fill="{fill}" fill-rule="evenodd" d="{d}"/></g>',
        f'<g clip-path="url(#cl{n})"><rect width="256" height="256" fill="url(#sp{n})"/>'
        f'<rect width="256" height="256" fill="url(#lo{n})"/></g>',
    ]
    if work:
        # Each colour a solid piece (cuts are holes in it), lit on top and shaded below, with a soft shadow on Pebble
        # (Figure.swift, `PropPaint`).
        _, parts, cuts, _ = work
        colours = []
        for c in PAINT[face]:
            if c not in colours:
                colours.append(c)
        region = 'maskUnits="userSpaceOnUse" x="-64" y="-64" width="384" height="384"'
        out.append(f'<defs>{_inner(f"pi{n}", [("#fff", 0.55, 0.006 * S, 0.003 * S, 0.007 * S), ("#000", 0.3, 0.01 * S, -0.003 * S, -0.01 * S)])}'
                   f'<filter id="ds{n}" x="-30%" y="-30%" width="160%" height="160%"><feDropShadow dx="{-0.003 * S:.2f}" '
                   f'dy="{0.01 * S:.2f}" stdDeviation="{0.013 * S / 2:.2f}" flood-color="#000" flood-opacity=".35"/></filter>'
                   f'<mask id="cu{n}" {region}><rect x="-64" y="-64" width="384" height="384" fill="#fff"/>'
                   + "".join(_el(c, "#000") for c in cuts) + "</mask></defs>")
        pieces = "".join(
            f'<g filter="url(#pi{n})"><g mask="url(#cu{n})">'
            + "".join(_el(p, c) for p, pc in zip(parts, PAINT[face]) if pc == c) + "</g></g>"
            for c in colours)
        out.append(f'<g transform="{t}"><g filter="url(#ds{n})">{pieces}</g></g>')
    return "".join(out)


def pebble3d(face: str = "calm", size: float = 256, ball: bool = True, fill: str | None = None,
             at_work: bool = False) -> str:
    """An inline SVG of Pebble in 3D: Sand in the dark glass ball (the app's header), or lit on its own in Slate."""
    n = next(_ids)
    fill = fill or (SAND if ball else SLATE)
    head = f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256" width="{size}" height="{size}" style="display:block;overflow:visible">'
    if not ball:
        return head + _figure3d(face, fill, at_work=at_work) + "</svg>"
    tint = fill
    rim = max(1, size / 60) * 256 / size
    return head + (
        "<defs>"
        f'<radialGradient id="bt{n}" gradientUnits="userSpaceOnUse" cx="81.9" cy="66.6" r="217.6">'
        f'<stop offset="0" stop-color="{tint}" stop-opacity=".3"/><stop offset=".5" stop-color="{tint}" stop-opacity=".08"/>'
        f'<stop offset="1" stop-color="{tint}" stop-opacity="0"/></radialGradient>'
        f'<linearGradient id="bd{n}" x1="0" y1=".5" x2="0" y2="1"><stop offset="0" stop-color="#000" stop-opacity="0"/>'
        f'<stop offset="1" stop-color="#000" stop-opacity=".5"/></linearGradient>'
        f'<linearGradient id="gl{n}" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#fff" stop-opacity=".13"/>'
        f'<stop offset="1" stop-color="#fff" stop-opacity="0"/></linearGradient>'
        f'<linearGradient id="rm{n}" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="#fff" stop-opacity=".16"/>'
        f'<stop offset=".5" stop-color="#fff" stop-opacity=".03"/><stop offset="1" stop-color="{tint}" stop-opacity=".14"/>'
        f'</linearGradient><filter id="bl{n}" x="-50%" y="-50%" width="200%" height="200%">'
        f'<feGaussianBlur stdDeviation="{0.02 * 256 / 2:.2f}"/></filter>'
        f'<clipPath id="bc{n}"><circle cx="128" cy="128" r="128"/></clipPath></defs>'
        f'<circle cx="128" cy="128" r="128" fill="{GLASS}"/><circle cx="128" cy="128" r="128" fill="url(#bt{n})"/>'
        f'<circle cx="128" cy="128" r="128" fill="url(#bd{n})"/>'
        f'<g clip-path="url(#bc{n})"><g transform="translate(128 {128 + 0.09 * 256:.2f}) scale(.78) translate(-128 -128)">'
        + _figure3d(face, fill, at_work=at_work) + "</g></g>"
        f'<ellipse cx="{128 - 0.17 * 256:.1f}" cy="{128 - 0.28 * 256:.1f}" rx="{0.21 * 256:.1f}" ry="{0.11 * 256:.1f}" '
        f'fill="url(#gl{n})" filter="url(#bl{n})" transform="rotate(-28 {128 - 0.17 * 256:.1f} {128 - 0.28 * 256:.1f})"/>'
        f'<circle cx="128" cy="128" r="{128 - rim / 2:.2f}" fill="none" stroke="url(#rm{n})" stroke-width="{rim:.2f}"/>'
        "</svg>"
    )


def pebble_d(face: str = "calm") -> str:
    return BODY + EXPRESSIONS[face]


def phone(name: str, width: float, tilt: float = 0, extra: str = "") -> str:
    """An iPhone screenshot in a thin dark bezel."""
    src = (SHOTS / "iphone" / f"{name}.webp").as_uri()
    pad = width * 0.035
    return (
        f'<div class="phone" style="width:{width}px;padding:{pad}px;border-radius:{width * 0.16}px;'
        f'transform:rotate({tilt}deg);{extra}"><img src="{src}" style="width:100%;display:block;'
        f'border-radius:{width * 0.13}px"></div>'
    )


def window(name: str, width: float, extra: str = "") -> str:
    src = (SHOTS / "mac" / f"{name}.webp").as_uri()
    return f'<img class="window" src="{src}" style="width:{width}px;{extra}">'


def wordmark(size: float, color: str) -> str:
    return (f'<span style="font:700 {size}px/1 {FONT};letter-spacing:-0.035em;color:{color}">Aide</span>')


BASE_CSS = f"""
* {{ box-sizing: border-box; margin: 0; }}
html, body {{ width: 100%; height: 100%; background: transparent; overflow: hidden; }}
body {{ font-family: {FONT}; -webkit-font-smoothing: antialiased; }}
.phone {{ background: #0B0B0C; box-shadow: 0 0 0 1.5px #3A3A3D inset, 0 40px 80px -20px rgba(20,26,25,.45),
          0 12px 30px -10px rgba(20,26,25,.35); }}
.window {{ display: block; filter: drop-shadow(0 30px 50px rgba(0,0,0,.35)) drop-shadow(0 8px 16px rgba(0,0,0,.25)); }}
.over {{ font: 600 13px/1 {FONT}; letter-spacing: .12em; text-transform: uppercase; }}
"""

SAND_BG = f"background: radial-gradient(120% 90% at 30% 20%, #F5F0E7 0%, {SAND} 55%, #E2D9C8 100%);"
DARK_BG = f"background: radial-gradient(110% 90% at 50% 0%, #34413F 0%, {DARK} 60%, #161C1B 100%);"


# -- the images ------------------------------------------------------------------------------------------------
# Each is (path under brand/, width, height, device scale, html body).


def logo_pngs():
    for name, fill in [("pebble-slate", SLATE), ("pebble-black", "#000"), ("pebble-white", "#fff")]:
        yield f"png/{name}.png", 512, 512, 2, mark(pebble_d(), fill, 512)
    # In 3D, as the app shows it: the ball (profile pictures fill the square, so a circle crop is the ball itself),
    # the ball alone, and Pebble lit on its own.
    yield "png/avatar.png", 512, 512, 2, f'<div style="background:{SAND}">{mark(pebble_d(), SLATE, 512, scale=1.2)}</div>'
    yield "png/pebble-3d-ball.png", 512, 512, 2, pebble3d("calm", 512)
    yield "png/pebble-3d.png", 512, 512, 2, pebble3d("calm", 512, ball=False)
    for face in EXPRESSIONS:
        yield f"png/expressions/{face}.png", 256, 256, 2, pebble3d(face, 256)
    for face in WORKING:
        yield f"png/working/{face}.png", 256, 256, 2, pebble3d(face, 256, at_work=True)
    # The app icon, flat (iOS and macOS add the glass): Slate on Sand in light, sage on near-black in dark.
    for look, bg, fill in [("light", f"linear-gradient(#F4EFE6, {SAND} 60%, #E3DACA)", SLATE),
                           ("dark", "linear-gradient(#2A2D2D, #121414)", SAGE)]:
        yield (f"png/app-icon-{look}.png", 512, 512, 2,
               f'<div style="margin:16px;width:480px;height:480px;border-radius:108px;background:{bg};'
               f'box-shadow:0 0 0 1px rgba(0,0,0,.06) inset">'
               f'<div style="filter:drop-shadow(0 6px 10px rgba(0,0,0,.18))">{mark(pebble_d(), fill, 480, scale=1.2)}'
               f'</div></div>')
    for look, colour in [("slate", SLATE), ("white", "#fff")]:
        yield (f"png/lockup-{look}.png", 760, 256, 2,
               f'<div style="display:flex;align-items:center;gap:8px;height:256px">{mark(pebble_d(), colour, 256)}'
               f'{wordmark(150, colour)}</div>')


def promo():
    # GitHub's social preview (Settings → General → Social preview): 1280 × 640 at 2x, kept under 1 MB.
    yield "promo/social-preview.png", 1280, 640, 2, f"""
<div style="position:absolute;inset:0;{SAND_BG}"></div>
<div style="position:absolute;left:96px;top:0;bottom:0;width:560px;display:flex;flex-direction:column;justify-content:center">
  <div style="display:flex;align-items:center;gap:6px;margin-left:-14px">{mark(pebble_d(), INK, 150)}{wordmark(112, INK)}</div>
  <p style="margin-top:22px;font:500 30px/1.32 {FONT};color:{INK};letter-spacing:-0.01em;max-width:520px">
    A personal assistant for one person, through chat.</p>
  <p style="margin-top:18px;font:400 21px/1.45 {FONT};color:rgba(52,65,63,.62)">
    Errands, calendar, mail, study, health and food.<br>On your own server, iPhone and Mac.</p>
</div>
<div style="position:absolute;left:820px;top:96px">{phone("booking", 250, 6)}</div>
<div style="position:absolute;left:676px;top:52px">{phone("chat", 262, -4)}</div>
"""

    yield "promo/iphone.png", 1600, 940, 2, f"""
<div style="position:absolute;inset:0;{SAND_BG}"></div>
<div style="position:absolute;top:50px;width:100%;display:flex;flex-direction:column;align-items:center">
  <div style="display:flex;align-items:center;gap:2px;margin-left:-10px">{mark(pebble_d(), INK, 76)}{wordmark(54, INK)}</div>
  <p style="margin-top:12px;font:400 20px/1.4 {FONT};color:rgba(52,65,63,.62)">
    A personal assistant for one person, through chat.</p>
</div>
<div style="position:absolute;left:0;right:0;top:206px;display:flex;align-items:flex-start;justify-content:center;gap:28px">
  {phone("health", 236, 0, "margin-top:120px")}
  {phone("errands", 262, 0, "margin-top:40px")}
  {phone("chat", 290)}
  {phone("booking", 262, 0, "margin-top:40px")}
  {phone("food", 236, 0, "margin-top:120px")}
</div>
"""

    yield "promo/mac.png", 1400, 860, 2, f"""
<div style="position:absolute;inset:0;{DARK_BG}"></div>
<div style="position:absolute;top:44px;width:100%;display:flex;flex-direction:column;align-items:center">
  <div style="display:flex;align-items:center;gap:2px;margin-left:-10px">{mark(pebble_d(), SAND, 72)}{wordmark(50, SAND)}</div>
  <p style="margin-top:14px;font:400 19px/1.4 {FONT};color:rgba(236,229,216,.66)">
    The same app on the Mac, with Screen Time it enforces itself.</p>
</div>
<div style="position:absolute;left:56px;top:200px">{window("study", 640, "opacity:.9")}</div>
<div style="position:absolute;right:56px;top:200px">{window("health", 640, "opacity:.9")}</div>
<div style="position:absolute;left:260px;top:282px">{window("chat", 880)}</div>
"""

    tiles = "".join(
        f"""<div style="flex:1;display:flex;flex-direction:column;align-items:center">
          {pebble3d(f, 196)}
          <div style="margin-top:20px;font:700 22px/1 {FONT};color:{SAND};text-transform:capitalize">{f}</div>
          <div style="margin-top:8px;font:400 16px/1.3 {FONT};color:rgba(236,229,216,.55)">{FACES[f]}</div>
        </div>"""
        for f in EXPRESSIONS
    )
    yield "promo/faces.png", 1400, 410, 2, f"""
<div style="position:absolute;inset:0;{DARK_BG}"></div>
<div class="over" style="position:absolute;top:50px;width:100%;text-align:center;color:rgba(236,229,216,.5)">Pebble's faces</div>
<div style="position:absolute;left:60px;right:60px;top:104px;display:flex">{tiles}</div>
"""

    swatches = [("Slate", SLATE, "Pebble, ink, buttons", "#fff"), ("Sand", SAND, "Tiles, eyes on Slate", SLATE),
                ("Sage", SAGE, "Pebble on the dark app icon", SLATE), ("Glass", GLASS, "The ball Pebble sits in", SAND)]

    def rgb(h):
        return ", ".join(str(int(h[i:i + 2], 16)) for i in (1, 3, 5))

    chips = "".join(
        f"""<div style="flex:1;border-radius:22px;overflow:hidden;background:#fff;box-shadow:0 1px 2px rgba(0,0,0,.06)">
          <div style="height:150px;background:{c};{'box-shadow:0 0 0 1px rgba(0,0,0,.06) inset;' if c == SAND else ''}
               display:flex;align-items:flex-end;padding:16px;font:700 20px/1 {FONT};color:{ink}">{n}</div>
          <div style="padding:14px 16px 16px;font:500 15px/1.5 ui-monospace,Menlo,monospace;color:{INK}">{c.upper()}
            <div style="color:rgba(52,65,63,.5)">{rgb(c)}</div>
            <div style="font:400 14px/1.3 {FONT};color:rgba(52,65,63,.6);margin-top:6px">{use}</div></div>
        </div>"""
        for n, c, use, ink in swatches
    )
    yield "promo/palette.png", 1400, 344, 2, f"""
<div style="position:absolute;inset:0;background:#F6F3EE"></div>
<div style="position:absolute;left:48px;right:48px;top:48px;display:flex;gap:16px">{chips}</div>
"""


# -- rendering -------------------------------------------------------------------------------------------------


def render(rel: str, w: int, h: int, scale: int, body: str, tmp: Path) -> None:
    out = BRAND / rel
    out.parent.mkdir(parents=True, exist_ok=True)
    page = tmp / (rel.replace("/", "_") + ".html")
    # Promo images get rounded corners (they sit in READMEs and slides); the social preview stays square, since the
    # sites that show it round it themselves and a transparent corner turns black on some.
    rounded = f"border-radius:{w * 0.018:.0f}px;overflow:hidden;" if rel.startswith("promo/") and "social" not in rel else ""
    page.write_text(f"<!doctype html><meta charset=utf-8><style>{BASE_CSS}</style>"
                    f'<body><div style="position:relative;width:{w}px;height:{h}px;{rounded}">{body}</div></body>')
    subprocess.run(
        [CHROME, "--headless", "--disable-gpu", "--hide-scrollbars", "--allow-file-access-from-files",
         "--default-background-color=00000000", f"--force-device-scale-factor={scale}",
         f"--window-size={w},{h}", "--virtual-time-budget=3000", f"--screenshot={out}", page.as_uri()],
        check=True, capture_output=True,
    )
    print(f"{rel}  {w * scale}×{h * scale}  {out.stat().st_size // 1024} KB")


if __name__ == "__main__":
    pebble.write_svgs()
    only = sys.argv[1:]
    with tempfile.TemporaryDirectory() as tmp:
        for rel, w, h, scale, body in [*logo_pngs(), *promo()]:
            if not only or any(rel.startswith(o) for o in only):
                render(rel, w, h, scale, body, Path(tmp))
