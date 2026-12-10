"""Generate the Pebble logo, expressions, Pebble at work (and the app's Support/PebbleProps.swift), the agents' family and the idle animation from one set of geometry.

    python3 brand/source/pebble.py              # SVGs only, no dependencies
    uv run --no-project --with cairosvg --with pillow python3 brand/source/pebble.py --gif

render.py turns these into the PNGs and the promo images.

Eyes are real holes in the body (fill-rule evenodd), so every file works in one colour
and on any background.
"""

import argparse
import math
from pathlib import Path

OUT = Path(__file__).parent.parent / "logo"
# The app icon is an Icon Composer document: its colours per appearance live in its icon.json.
APP_ICON = Path(__file__).parent.parent.parent / "ios" / "Aide" / "Aide" / "AppIcon.icon" / "Assets"
SUPPORT = Path(__file__).parent.parent.parent / "ios" / "Aide" / "Aide" / "Support"

SLATE = "#34413F"  # Pebble
SAND = "#ECE5D8"   # background tile

# Body: a horizontal stadium, 160 x 136, sitting optically centred on a 256 canvas.
BODY = "M116 62H140A68 68 0 0 1 140 198H116A68 68 0 0 1 116 62Z"
EYE_Y = 124
EYE_DX = 28  # eye centres at 128 -/+ 28


def _pt(cx, cy, r, deg):
    a = math.radians(deg)
    return f"{cx + r * math.cos(a):.2f} {cy + r * math.sin(a):.2f}"


def arc_eye(cx, cy, r=15, t=11, a0=20, a1=160):
    """A thick arc with round caps. 20..160 deg is a smile-shaped (closed, content) eye; 200..340 is a happy one."""
    ro, ri, c = r + t / 2, r - t / 2, t / 2
    return (
        f"M{_pt(cx, cy, ro, a0)}A{ro} {ro} 0 0 1 {_pt(cx, cy, ro, a1)}"
        f"A{c} {c} 0 0 1 {_pt(cx, cy, ri, a1)}"
        f"A{ri} {ri} 0 0 0 {_pt(cx, cy, ri, a0)}"
        f"A{c} {c} 0 0 1 {_pt(cx, cy, ro, a0)}Z"
    )


def dot_eye(cx, cy, rx=10.0, ry=10.0):
    return f"M{cx - rx:.2f} {cy}a{rx:.2f} {ry:.2f} 0 1 0 {2 * rx:.2f} 0a{rx:.2f} {ry:.2f} 0 1 0 {-2 * rx:.2f} 0Z"


def line_eye(cx, cy, w=26, t=8):
    """Closed, flat eye (asleep)."""
    h = t / 2
    return f"M{cx - w / 2 + h} {cy - h}H{cx + w / 2 - h}A{h} {h} 0 0 1 {cx + w / 2 - h} {cy + h}H{cx - w / 2 + h}A{h} {h} 0 0 1 {cx - w / 2 + h} {cy - h}Z"


def both(fn, dx=0, dy=0, **kw):
    return fn(128 - EYE_DX + dx, EYE_Y + dy, **kw) + fn(128 + EYE_DX + dx, EYE_Y + dy, **kw)


EXPRESSIONS = {
    "calm": both(arc_eye),                          # the logo: content, at rest
    "awake": both(dot_eye),                         # listening
    "thinking": both(dot_eye, dx=8, dy=-10, rx=9, ry=9),  # looking up and away
    "happy": both(arc_eye, dy=6, a0=200, a1=340),   # done
    "sleeping": both(line_eye, dy=8),               # offline / quiet hours
}


# -- at work: a prop for each kind of work (2026-12-10) -----------------------------------------------------------
# Pebble holds what it's at, in its own colour, cut from the body by a thin gap, so it reads in one colour too.
# The app draws them live from the Swift this writes (Support/PebbleProps.swift) and moves them (LivePebble.swift).
# Parts: ("circle", cx, cy, r) · ("ring", cx, cy, r, width) · ("line", [(x, y), …], width) round ends
# ("poly", [(x, y), …], rounding) · ("rrect", x, y, w, h, r). Cuts are holes in the prop.

GAP = 6


def _pencil(tip, end, w=16, point=22):
    (tx, ty), (ex, ey) = tip, end
    L = math.hypot(ex - tx, ey - ty)
    ux, uy = (ex - tx) / L, (ey - ty) / L
    nx, ny = -uy, ux
    h = w / 2
    at = lambda d, s: (round(tx + ux * d + nx * s, 2), round(ty + uy * d + ny * s, 2))
    parts = [("poly", [at(0, 0), at(point, h), at(point, -h)], 2),
             ("poly", [at(point + 3, h), at(L, h), at(L, -h), at(point + 3, -h)], 3)]
    cuts = [("line", [at(L - 14, h + 3), at(L - 14, -h - 3)], 4)]
    return parts, cuts


def _cursor(tip, k=1.0):
    pts = [(0, 0), (0, 44), (11, 34), (19, 51), (27, 47), (19, 31), (33, 31)]
    return [(round(tip[0] + x * k, 2), round(tip[1] + y * k, 2)) for x, y in pts]


_pencil_parts, _pencil_cuts = _pencil((146, 186), (218, 114))

def _rays(c, r0, r1, angles):
    """A sun's rays: a short line from r0 to r1 at each angle (degrees, y down)."""
    at = lambda r, a: (round(c[0] + r * math.cos(math.radians(a)), 1), round(c[1] + r * math.sin(math.radians(a)), 1))
    return [("line", [at(r0, a), at(r1, a)], 5) for a in angles]


def _arc(cx, cy, r, a0, a1, n=14):
    """Points along a circle from a0 to a1 degrees (y down)."""
    return [(round(cx + r * math.cos(math.radians(a0 + (a1 - a0) * i / n)), 1),
             round(cy + r * math.sin(math.radians(a0 + (a1 - a0) * i / n)), 1)) for i in range(n + 1)]


def _heart(c, k):
    """A heart from its curve, k grid units per step of it, around c."""
    pts = []
    for i in range(36):
        t = 2 * math.pi * i / 36
        x = 16 * math.sin(t) ** 3
        y = -(13 * math.cos(t) - 5 * math.cos(2 * t) - 2 * math.cos(3 * t) - math.cos(4 * t))
        pts.append((round(c[0] + x * k, 1), round(c[1] + y * k, 1)))
    return pts


def _flake(c, r):
    """A snowflake: three strokes through c."""
    at = lambda a, d: (round(c[0] + d * math.cos(math.radians(a)), 1), round(c[1] + d * math.sin(math.radians(a)), 1))
    return [("line", [at(a, r), at(a + 180, r)], 3.2) for a in (90, 30, 150)]


_CLOUD = [("rrect", 166, 140, 58, 24, 12), ("circle", 184, 142, 12), ("circle", 203, 136, 15)]

# face: (what it means, parts, cuts, eyes (dx, dy, r) from their place). Held up on the right, clear of the eyes and
# of the app's name tag over the frame's foot.
WORKING = {
    "thinking": ("Before the first step", [("circle", 208, 52, 24), ("circle", 184, 86, 8)],
                 [("circle", 196, 52, 4.2), ("circle", 208, 52, 4.2), ("circle", 220, 52, 4.2)], (8, -10, 9)),
    "searching": ("The web", [("line", [(210, 166), (226, 182)], 12), ("ring", 194, 150, 18, 9)],
                  [], (-2, 2, 10)),
    "reading": ("A page, a file", [("poly", [(90, 146), (126, 154), (126, 188), (90, 180)], 4),
                                   ("poly", [(130, 154), (166, 146), (166, 180), (130, 188)], 4)],
                [("line", [(98, 159), (118, 164)], 4), ("line", [(98, 170), (118, 175)], 4),
                 ("line", [(138, 164), (158, 159)], 4), ("line", [(138, 175), (158, 170)], 4)], (0, 2, 9)),
    "writing": ("The reply as it comes", _pencil_parts, _pencil_cuts, (-2, 9, 8.5)),
    "calendar": ("The calendar and reminders", [("rrect", 170, 138, 54, 48, 10),
                                               ("line", [(186, 130), (186, 144)], 7), ("line", [(208, 130), (208, 144)], 7)],
                 [("line", [(164, 154), (230, 154)], 4), ("circle", 186, 167, 3.6), ("circle", 197, 167, 3.6),
                  ("circle", 208, 167, 3.6), ("circle", 186, 177, 3.6), ("circle", 197, 177, 3.6)], (0, 4, 9.5)),
    "mail": ("Mail", [("rrect", 168, 140, 58, 42, 8)], [("line", [(175, 147), (197, 164), (219, 147)], 5)], (2, 5, 9.5)),
    "health": ("Sleep, training, food", [("poly", _heart((198, 162), 1.6), 2)], [], (2, 4, 10)),
    "doing": ("Clicking through a page, an errand", [("poly", _cursor((188, 136)), 3)], [], (2, 4, 10)),
    # The forecast, held for a moment once it's in (while Aide checks, it searches): 2026-12-10.
    "sun": ("Sunny", [("circle", 200, 134, 13)] + _rays((200, 134), 18, 25, range(0, 360, 45)), [], (4, -3, 10)),
    "moon": ("A clear night", [("circle", 198, 136, 22)], [("circle", 211, 126, 18.5)], (4, -3, 10)),
    "cloud": ("Cloudy, fog", _CLOUD, [], (4, -3, 10)),
    "raincloud": ("Storms", _CLOUD + [("line", [(178, 174), (174, 184)], 5), ("line", [(196, 174), (192, 184)], 5),
                                      ("line", [(214, 174), (210, 184)], 5)], [], (4, -3, 10)),
    "snowcloud": ("Snow", _CLOUD + _flake((182, 177), 8) + _flake((207, 180), 8), [], (4, -3, 10)),
    # Open over Pebble's head, the stick down its side (2026-12-10: held lower it looked stuck on, the stick
    # down the middle of its face like a line drawn on it).
    # The canopy's scalloped edge is in its outline, not cut: a cut takes every part, and it broke the stick.
    "umbrella": ("Rain", [("line", [(194, 50), (194, 120), (191, 128), (184, 131), (178, 125)], 5.5),
                          ("poly", _arc(194, 62, 40, 180, 360, 20)
                           + [p for cx in (220, 194, 168) for p in _arc(cx, 69, 13.5, 344.5, 195.5, 8)], 2)],
                 [], (-2, -3, 10)),
    # Trams (GTT), places and directions, errands in the browser (2026-12-10).
    "tram": ("Trams", [("rrect", 172, 128, 48, 50, 11), ("rrect", 178, 136, 36, 17, 5),
                       ("circle", 182, 166, 3.6), ("circle", 210, 166, 3.6),
                       ("line", [(196, 128), (196, 116)], 3.5), ("line", [(186, 116), (206, 116)], 3.5)],
             [], (2, 2, 10)),
    "map": ("Places and directions", [("circle", 196, 140, 17), ("poly", [(182.6, 146.4), (209.4, 146.4), (196, 178)], 2),
                                      ("circle", 196, 140, 6.5)], [], (2, 2, 10)),
    "shopping": ("An errand: shops, bookings", [("rrect", 172, 140, 48, 44, 7),
                                                 ("line", _arc(196, 142, 11, 180, 360, 10), 4.5)],
                 [], (2, 4, 10)),
}

# What each prop's parts are painted in the app (2026-12-10: the props cut out of Pebble in its own colour had a
# dark outline round them; in colours of their own, with light and shade, they need no cut). One per part, in
# order; the brand kit's marks stay one colour.
PAINT = {
    "thinking": ["#F7F5F0", "#F7F5F0"],
    "searching": ["#8B5E3C", "#3A4047"],
    "reading": ["#5B7FB8", "#5B7FB8"],
    "writing": ["#E9C9A0", "#F2C230"],
    "calendar": ["#E46A5E", "#4A4F55", "#4A4F55"],
    "mail": ["#D5E3F3"],
    "health": ["#E8505B"],
    "doing": ["#2E3238"],
    "sun": ["#FFC53F"] * 9,
    "moon": ["#F3E3A0"],
    "cloud": ["#C3C9D0"] * 3,
    "raincloud": ["#A9B2BC"] * 3 + ["#5FA3F0"] * 3,
    "snowcloud": ["#C9CFD6"] * 3 + ["#FFFFFF"] * 6,
    "umbrella": ["#8A9098", "#2A2D31"],  # the stick metal grey (black, it vanished over the dark frame), under the canopy
    "tram": ["#F08A24", "#2E3A48", "#FFF4D6", "#FFF4D6", "#4A4F55", "#4A4F55"],
    "map": ["#EA4B3C", "#EA4B3C", "#FFFFFF"],
    "shopping": ["#C9935A", "#8B5E3C"],
}


def _el(part, colour, grow=0.0):
    """One part as SVG, `grow` wider all round (the gap)."""
    kind = part[0]
    if kind == "circle":
        _, cx, cy, r = part
        st = f' stroke="{colour}" stroke-width="{2 * grow}"' if grow else ""
        return f'<circle cx="{cx}" cy="{cy}" r="{r}" fill="{colour}"{st}/>'
    if kind == "ring":
        _, cx, cy, r, w = part
        return f'<circle cx="{cx}" cy="{cy}" r="{r}" fill="none" stroke="{colour}" stroke-width="{w + 2 * grow}"/>'
    if kind == "line":
        _, pts, w = part
        d = " ".join(f"{x},{y}" for x, y in pts)
        return (f'<polyline points="{d}" fill="none" stroke="{colour}" stroke-width="{w + 2 * grow}" '
                f'stroke-linecap="round" stroke-linejoin="round"/>')
    if kind == "poly":
        _, pts, rnd = part
        d = " ".join(f"{x},{y}" for x, y in pts)
        return (f'<polygon points="{d}" fill="{colour}" stroke="{colour}" stroke-width="{2 * rnd + 2 * grow}" '
                f'stroke-linejoin="round"/>')
    _, x, y, w, h, r = part
    st = f' stroke="{colour}" stroke-width="{2 * grow}" stroke-linejoin="round"' if grow else ""
    return f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{r}" fill="{colour}"{st}/>'


def working_svg(face: str, fill: str = SLATE, tile: str | None = SAND, scale: float = 1.2) -> str:
    """Pebble at work: the body less the gap round the prop, then the prop less its cuts. One colour."""
    _, parts, cuts, (dx, dy, r) = WORKING[face]
    eyes = both(dot_eye, dx=dx, dy=dy, rx=r, ry=r * (0.7 if face == "writing" else 1))
    m = f"m{face}"
    region = 'maskUnits="userSpaceOnUse" x="-64" y="-64" width="384" height="384"'
    t = f' transform="translate(128 128) scale({scale}) translate(-128 -128)"' if scale != 1 else ""
    bg = f'<rect width="256" height="256" fill="{tile}"/>' if tile else ""
    return (
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256"><title>Aide, {face}</title>'
        f'<defs><mask id="{m}-gap" {region}><rect x="-64" y="-64" width="384" height="384" fill="#fff"/>'
        + "".join(_el(p, "#000", GAP) for p in parts)
        + f'</mask><mask id="{m}-cut" {region}><rect x="-64" y="-64" width="384" height="384" fill="#fff"/>'
        + "".join(_el(c, "#000") for c in cuts)
        + f'</mask></defs>{bg}<g{t}><path fill="{fill}" fill-rule="evenodd" mask="url(#{m}-gap)" d="{BODY}{eyes}"/>'
        f'<g mask="url(#{m}-cut)">' + "".join(_el(p, fill) for p in parts) + "</g></g></svg>\n"
    )


def _swift_part(part) -> str:
    kind = part[0]
    pts = lambda ps: "[" + ", ".join(f"CGPoint(x: {x}, y: {y})" for x, y in ps) + "]"
    if kind == "circle":
        return f".circle({part[1]}, {part[2]}, {part[3]})"
    if kind == "ring":
        return f".ring({part[1]}, {part[2]}, {part[3]}, {part[4]})"
    if kind == "line":
        return f".line({pts(part[1])}, {part[2]})"
    if kind == "poly":
        return f".poly({pts(part[1])}, {part[2]})"
    return f".rrect({part[1]}, {part[2]}, {part[3]}, {part[4]}, {part[5]})"


def write_swift() -> None:
    rows, eyes = [], []
    for face, (about, parts, cuts, (dx, dy, r)) in WORKING.items():
        rows.append(f'        // {about}\n        "{face}": ([{", ".join(_swift_part(p) for p in parts)}],\n'
                    f'                   [{", ".join(_swift_part(c) for c in cuts)}]),')
        eyes.append(f'        "{face}": (CGSize(width: {dx}, height: {dy}), {r}),')
    (SUPPORT / "PebbleProps.swift").write_text(
        "// Generated by brand/source/pebble.py: change Pebble's props there and run it again.\n"
        "import CoreGraphics\n\n"
        "/// What Pebble holds at work, on the 256 canvas of its body: parts, and cuts that are holes in them; the body\n"
        "/// is cut `gap` wide round the parts (`Figure.swift` draws them, `LivePebble.swift` moves them).\n"
        "enum PebbleProps {\n"
        "    enum Part {\n"
        "        case circle(CGFloat, CGFloat, CGFloat)\n"
        "        case ring(CGFloat, CGFloat, CGFloat, CGFloat)\n"
        "        case line([CGPoint], CGFloat)\n"
        "        case poly([CGPoint], CGFloat)\n"
        "        case rrect(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)\n"
        "    }\n\n"
        f"    static let gap: CGFloat = {GAP}\n\n"
        "    static let all: [String: (parts: [Part], cuts: [Part])] = [\n" + "\n".join(rows) + "\n    ]\n\n"
        "    /// Each part's colour in the app (0xRRGGBB), in order.\n"
        "    static let paint: [String: [UInt32]] = [\n"
        + "\n".join(f'        "{face}": [{", ".join("0x" + c[1:].upper() for c in PAINT[face])}],' for face in WORKING)
        + "\n    ]\n\n"
        "    /// The open eyes for each: where they look from their place, and their size.\n"
        "    static let eyes: [String: (look: CGSize, radius: CGFloat)] = [\n" + "\n".join(eyes) + "\n    ]\n"
        "}\n"
    )


# -- the family: each agent its own creature with Pebble's eyes (ios/Aide/Aide/Support/Figure.swift) -----------


def _ingot() -> str:
    """A trapezoid with its corners rounded by 28: the outline pushed out by 28, arcs at the corners."""
    v = [(96, 100), (160, 100), (180, 168), (76, 168)]
    r, out = 28, []
    normals = []
    for i in range(4):
        (x0, y0), (x1, y1) = v[i], v[(i + 1) % 4]
        d = math.hypot(x1 - x0, y1 - y0)
        normals.append(((y1 - y0) / d, -(x1 - x0) / d))
    for i in range(4):
        (x0, y0), (x1, y1), (nx, ny) = v[i], v[(i + 1) % 4], normals[i]
        mx, my = normals[(i + 1) % 4]
        if i == 0:
            out.append(f"M{x0 + r * nx:.2f} {y0 + r * ny:.2f}")
        out.append(f"L{x1 + r * nx:.2f} {y1 + r * ny:.2f}A{r} {r} 0 0 1 {x1 + r * mx:.2f} {y1 + r * my:.2f}")
    return "".join(out) + "Z"


# id: (name, colour, body, eye height, eye distance from the middle, eye size next to Pebble's)
FAMILY = {
    "aide": ("Aide", SLATE, BODY, 124, 28, 1.0),
    "secretary": ("Secretary", "#3B6FD8",
                  "M104 58H152A46 46 0 0 1 198 104V152A46 46 0 0 1 152 198H104A46 46 0 0 1 58 152V104A46 46 0 0 1 104 58Z",
                  122, 28, 1.0),
    "professor": ("Professor", "#7A4FD0", "M60 122A68 68 0 0 1 196 122V166A34 34 0 0 1 162 200H94A34 34 0 0 1 60 166Z",
                  128, 25, 0.92),
    "coach": ("Coach", "#23A26D", "M54 128A74 74 0 1 1 202 128A74 74 0 1 1 54 128Z", 120, 30, 1.05),
    "finance": ("Finance", "#B8921C", _ingot(), 138, 27, 0.95),
}


def family_path(agent: str) -> str:
    """The agent's body with calm eyes cut out, as one path (fill-rule evenodd)."""
    _, _, body, y, dx, k = FAMILY[agent]
    return body + arc_eye(128 - dx, y, r=15 * k, t=11 * k) + arc_eye(128 + dx, y, r=15 * k, t=11 * k)


def svg(eyes: str, fill: str = "#000", tile: str | None = None, scale: float = 1.0,
        body_transform: str = "", title: str = "Aide", body: str = BODY) -> str:
    group = []
    if scale != 1.0:
        group.append(f"translate(128 128) scale({scale}) translate(-128 -128)")
    if body_transform:
        group.append(body_transform)
    transform = f' transform="{" ".join(group)}"' if group else ""
    bg = f'<rect width="256" height="256" fill="{tile}"/>' if tile else ""
    return (
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256"><title>{title}</title>{bg}'
        f'<path fill="{fill}" fill-rule="evenodd"{transform} d="{body}{eyes}"/></svg>\n'
    )


def lit(eyes: str, shine: bool, scale: float = 1.2) -> str:
    """The light on Pebble for the app icon's layers, inside the body (eyes left as holes): the glossy spot where
    the light hits, up and to the left, or the shade over the lower half."""
    t = f"translate(128 128) scale({scale}) translate(-128 -128)"
    if shine:
        paint = ('<radialGradient id="g" cx="0.36" cy="0.3" r="0.42"><stop offset="0" stop-color="#fff" '
                 'stop-opacity="0.55"/><stop offset="0.45" stop-color="#fff" stop-opacity="0.16"/>'
                 '<stop offset="1" stop-color="#fff" stop-opacity="0"/></radialGradient>')
    else:
        paint = ('<linearGradient id="g" x1="0" y1="0" x2="0" y2="1"><stop offset="0.45" stop-color="#000" '
                 'stop-opacity="0"/><stop offset="1" stop-color="#000" stop-opacity="0.32"/></linearGradient>')
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256"><title>Aide, {"shine" if shine else "shade"}'
            f'</title><defs>{paint}</defs><path fill="url(#g)" fill-rule="evenodd" transform="{t}" '
            f'd="{BODY}{eyes}"/></svg>\n')


# Small-size cut: bigger body, heavier eyes, for 16-32 px (the Mac menu bar).
def small_svg(fill: str = "#000") -> str:
    eyes = arc_eye(128 - 30, 126, r=17, t=16) + arc_eye(128 + 30, 126, r=17, t=16)
    return svg(eyes, fill=fill, scale=1.3, title="Aide (small)")


def write_svgs() -> None:
    (OUT / "expressions").mkdir(parents=True, exist_ok=True)
    (OUT / "pebble.svg").write_text(svg(EXPRESSIONS["calm"]))
    (OUT / "pebble-slate.svg").write_text(svg(EXPRESSIONS["calm"], fill=SLATE))
    (OUT / "pebble-white.svg").write_text(svg(EXPRESSIONS["calm"], fill="#fff"))
    (OUT / "pebble-small.svg").write_text(small_svg())
    for name, eyes in EXPRESSIONS.items():
        (OUT / "expressions" / f"{name}.svg").write_text(svg(eyes, fill=SLATE, tile=SAND, scale=1.2))
    (OUT / "family").mkdir(exist_ok=True)
    for agent, (name, colour, *_rest) in FAMILY.items():
        (OUT / "family" / f"{agent}.svg").write_text(svg("", fill=colour, body=family_path(agent), title=name))
    (OUT / "working").mkdir(exist_ok=True)
    for face in WORKING:
        (OUT / "working" / f"{face}.svg").write_text(working_svg(face))
    write_swift()
    # The app icon's layers on Icon Composer's 1024 canvas, no tile: Pebble, and over it the light as the app draws
    # it (Figure.swift's `shaded`, 2026-12-10): a glossy spot up and left, the lower half in shade.
    APP_ICON.mkdir(parents=True, exist_ok=True)
    size = '<svg width="1024" height="1024" '
    (APP_ICON / "pebble.svg").write_text(svg(EXPRESSIONS["calm"], fill=SLATE, scale=1.2).replace("<svg ", size, 1))
    (APP_ICON / "shine.svg").write_text(lit(EXPRESSIONS["calm"], shine=True).replace("<svg ", size, 1))
    (APP_ICON / "shade.svg").write_text(lit(EXPRESSIONS["calm"], shine=False).replace("<svg ", size, 1))


# -- idle animation: slow breathing, a blink every few seconds ------------------

FRAMES, FRAME_MS = 48, 80  # 3.84 s loop
BLINK = {38: 0.55, 39: 0.15, 40: 0.15, 41: 0.55}  # frame -> eye openness


def idle_frame(i: int) -> str:
    s = math.sin(2 * math.pi * i / FRAMES)
    sx, sy = 1 - 0.012 * s, 1 + 0.03 * s  # breathe, anchored at the base
    breathe = f"translate(128 198) scale({sx:.4f} {sy:.4f}) translate(-128 -198)"
    open_ = BLINK.get(i, 1.0)
    eyes = both(dot_eye, rx=10, ry=10 * open_)
    return svg(eyes, fill=SLATE, tile=SAND, scale=1.2, body_transform=breathe)


def write_animated_svg() -> None:
    """CSS-animated SVG for web pages (the README)."""
    eyes = both(dot_eye)
    doc = f"""<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256"><title>Aide</title>
<style>
  .body {{ transform-origin: 128px 198px; animation: breathe 3.84s ease-in-out infinite; }}
  .eyes {{ transform-origin: 128px {EYE_Y}px; animation: blink 3.84s infinite; }}
  @keyframes breathe {{ 0%,100% {{ transform: scale(1,1); }} 25% {{ transform: scale(.988,1.03); }} 75% {{ transform: scale(1.012,.97); }} }}
  @keyframes blink {{ 0%,78%,88%,100% {{ transform: scaleY(1); }} 82%,84% {{ transform: scaleY(.15); }} }}
  @media (prefers-reduced-motion: reduce) {{ .body, .eyes {{ animation: none; }} }}
</style>
<rect width="256" height="256" fill="{SAND}"/>
<g transform="translate(128 128) scale(1.2) translate(-128 -128)">
  <g class="body"><path fill="{SLATE}" d="{BODY}"/>
    <path class="eyes" fill="{SAND}" d="{eyes}"/></g>
</g></svg>
"""
    (OUT / "idle.svg").write_text(doc)


def write_gif(size: int = 512) -> None:
    import io

    import cairosvg
    from PIL import Image

    frames = [
        Image.open(io.BytesIO(cairosvg.svg2png(bytestring=idle_frame(i).encode(), output_width=size, output_height=size))).convert("RGB")
        for i in range(FRAMES)
    ]
    frames[0].save(OUT / "idle.gif", save_all=True, append_images=frames[1:], duration=FRAME_MS, loop=0, optimize=True)


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--gif", action="store_true", help="also render idle.gif (needs cairosvg and pillow)")
    args = ap.parse_args()
    write_svgs()
    write_animated_svg()
    if args.gif:
        write_gif()
    print(f"wrote {OUT}")
