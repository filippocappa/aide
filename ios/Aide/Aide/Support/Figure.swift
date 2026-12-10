import SwiftUI

/// Pebble's family: each agent is its own little creature, with Pebble's eyes and expressions (brand/source/pebble.py)
/// on a body shape of its own, so they're told apart by shape as well as colour. Aide, and any agent the app
/// doesn't know yet, is Pebble. Everything is on the brand's 256 grid, and the eyes are holes.
enum Figure: Equatable {
    /// Aide: the wide, smooth stone.
    case pebble
    /// Secretary: a tidy rounded square, like a note card.
    case card
    /// Professor: a tall gumdrop.
    case dome
    /// Coach: a ball.
    case ball
    /// Finance: a gold ingot.
    case ingot

    /// Every agent is Pebble to the user since 2026-12-09 (the specialists are skills inside Aide); the other shapes
    /// stay for the brand kit.
    init(agent id: String?) {
        self = .pebble
    }

    var body: Path {
        switch self {
        case .pebble: Self.pebbleBody
        case .dome: Self.domeBody
        case .ball: Self.ballBody
        case .ingot: Self.ingotBody
        case .card: Self.cardBody
        }
    }

    /// Where the eyes sit: their height, how far each is from the middle, and their size next to Pebble's.
    private var eyes: (y: CGFloat, dx: CGFloat, scale: CGFloat) {
        switch self {
        case .pebble: (124, 28, 1)
        case .dome: (128, 25, 0.92)
        case .ball: (120, 30, 1.05)
        case .ingot: (138, 27, 0.95)
        case .card: (122, 28, 1)
        }
    }

    /// Where open eyes rest, in grid units: a little personality. Coach looks up, eager; Professor down, reading.
    var gaze: CGSize {
        switch self {
        case .pebble, .ingot: .zero
        case .card: CGSize(width: -4, height: 0)
        case .dome: CGSize(width: 0, height: 4)
        case .ball: CGSize(width: 4, height: -4)
        }
    }

    /// How it moves when idle: speed and size of the breathing and bobbing next to Pebble's, and a head start so
    /// a row of them doesn't move in step.
    var motion: (tempo: Double, bounce: CGFloat, phase: Double) {
        switch self {
        case .pebble: (1, 1, 0)
        case .card: (1.1, 1, 1.3)
        case .dome: (0.8, 0.8, 2.9)
        case .ball: (1.25, 1.6, 0.7)
        case .ingot: (0.9, 0.6, 2.1)
        }
    }

    /// The eye holes for an expression. Open eyes (awake, thinking, the working faces) take `look`, `radius` and `openness`, so they
    /// can glance and blink; the others are drawn as in brand/source/pebble.py.
    func eyeHoles(face: String, look: CGSize, radius: CGFloat, openness: CGFloat) -> Path {
        let (y, dx, k) = eyes
        var p = Path()
        for cx in [128 - dx, 128 + dx] {
            switch face {
            case _ where FigureShape.openEyes(for: face) != nil:
                let r = radius * k, ry = max(r * openness, 1.2)
                let at = CGPoint(x: cx + (look.width + gaze.width) * k, y: y + (look.height + gaze.height) * k)
                var eye = Path(ellipseIn: CGRect(x: at.x - r, y: at.y - ry, width: 2 * r, height: 2 * ry))
                // A catchlight, the body's colour left in the hole up toward the light (2026-12-10: open, the eyes
                // read as two empty holes); it shrinks away as the lids close.
                let glint = r * 0.34 * max(0, min(1, (openness - 0.45) / 0.4))
                if glint > 0.4 {
                    let g = CGPoint(x: at.x - r * 0.3, y: at.y - ry * 0.34)
                    eye = eye.subtracting(Path(ellipseIn: CGRect(x: g.x - glint, y: g.y - glint, width: 2 * glint,
                                                                 height: 2 * glint)))
                }
                p.addPath(eye)
            case "happy":
                p.addPath(Self.arcEye(CGPoint(x: cx, y: y + 6 * k), k: k, from: 200, to: 340))
            case "sleeping":
                let w = 26 * k, t = 8 * k
                p.addRoundedRect(in: CGRect(x: cx - w / 2, y: y + 8 * k - t / 2, width: w, height: t),
                                 cornerSize: CGSize(width: t / 2, height: t / 2))
            default: // calm
                p.addPath(Self.arcEye(CGPoint(x: cx, y: y), k: k, from: 20, to: 160))
            }
        }
        return p
    }

    /// A thick arc with round ends: 20…160° is the content, closed eye; 200…340° the happy one.
    private static func arcEye(_ c: CGPoint, k: CGFloat, from a0: Double, to a1: Double) -> Path {
        var arc = Path()
        arc.addArc(center: c, radius: 15 * k, startAngle: .degrees(a0), endAngle: .degrees(a1), clockwise: false)
        return arc.strokedPath(StrokeStyle(lineWidth: 11 * k, lineCap: .round))
    }

    // MARK: Bodies

    private static let pebbleBody = Path(roundedRect: CGRect(x: 48, y: 62, width: 160, height: 136), cornerRadius: 68)

    private static let domeBody: Path = {
        var p = Path()
        p.move(to: CGPoint(x: 60, y: 122))
        p.addArc(center: CGPoint(x: 128, y: 122), radius: 68, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: 196, y: 166))
        p.addArc(tangent1End: CGPoint(x: 196, y: 200), tangent2End: CGPoint(x: 128, y: 200), radius: 34)
        p.addArc(tangent1End: CGPoint(x: 60, y: 200), tangent2End: CGPoint(x: 60, y: 122), radius: 34)
        p.closeSubpath()
        return p
    }()

    /// A tidy rounded square, like a note card.
    private static let cardBody = Path(roundedRect: CGRect(x: 58, y: 58, width: 140, height: 140), cornerRadius: 46,
                                       style: .continuous)

    private static let ballBody = Path(ellipseIn: CGRect(x: 54, y: 54, width: 148, height: 148))

    /// A trapezoid with its corners rounded: the inner outline, thickened by the corner radius.
    private static let ingotBody: Path = {
        var p = Path()
        p.addLines([CGPoint(x: 96, y: 100), CGPoint(x: 160, y: 100), CGPoint(x: 180, y: 168), CGPoint(x: 76, y: 168)])
        p.closeSubpath()
        return p.union(p.strokedPath(StrokeStyle(lineWidth: 56, lineJoin: .round)))
    }()
}

/// A figure with an expression, fitted to the frame. Open eyes animate: where they look, their size, the lids.
struct FigureShape: Shape {
    var figure: Figure
    var face: String
    var look: CGSize = .zero
    var radius: CGFloat = 10
    var openness: CGFloat = 1
    /// How much the artwork is scaled about the centre of its tile: 1.2 for the live one, 1 for the small mark.
    var scale: CGFloat = 1.2
    /// The prop at work (`PebbleProps`) in the figure's own colour, cut round (the brand kit's way): 0 gone … 1 full
    /// size, and where it's moved to, in grid units. LivePebble passes 0 and paints it on top instead (`PropPaint`).
    var propIn: CGFloat = 1
    var propShift: CGSize = .zero

    /// The figure in the surrounding colour, lit from the top left like a soft round stone (2026-12-10): the edge
    /// catches the light on top and falls into shade underneath (inner shadows, so the eyes look set in), a glossy
    /// spot where the light hits, and the lower half a little darker.
    func shaded() -> some View {
        GeometryReader { geo in
            let s = min(geo.size.width, geo.size.height) * scale
            // Where the light hits, a little up and left of the body's middle (the body is ~0.62 × 0.53 of s).
            let spot = UnitPoint(x: 0.5 - 0.11 * scale, y: 0.5 - 0.12 * scale)
            fill(.foreground
                .shadow(.inner(color: .white.opacity(0.4), radius: s * 0.025, x: s * 0.01, y: s * 0.022))
                .shadow(.inner(color: .black.opacity(0.42), radius: s * 0.055, x: -s * 0.012, y: -s * 0.04)))
            .overlay(fill(EllipticalGradient(colors: [.white.opacity(0.45), .white.opacity(0.12), .white.opacity(0)],
                                             center: spot, startRadiusFraction: 0, endRadiusFraction: 0.3 * scale)))
            .overlay(fill(LinearGradient(stops: [.init(color: .black.opacity(0), location: 0.5),
                                                 .init(color: .black.opacity(0.2), location: 0.85)],
                                         startPoint: .top, endPoint: .bottom)))
        }
    }

    /// Eye placement for the expressions with open eyes; nil for the closed-eyed ones.
    static func openEyes(for face: String) -> (look: CGSize, radius: CGFloat)? {
        switch face {
        case "awake": (.zero, 11.5)
        // Thinking looks up and to the side, at its bubble; at work (2026-12-10) the eyes rest near what Pebble
        // holds (brand/source/pebble.py) and LivePebble moves them over it (`workLook`).
        default: PebbleProps.eyes[face]
        }
    }

    var animatableData: AnimatablePair<AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>>,
                                       AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>>> {
        get { .init(.init(.init(look.width, look.height), .init(radius, openness)),
                    .init(propIn, .init(propShift.width, propShift.height))) }
        set {
            look = CGSize(width: newValue.first.first.first, height: newValue.first.first.second)
            radius = newValue.first.second.first
            openness = newValue.first.second.second
            propIn = newValue.second.first
            propShift = CGSize(width: newValue.second.second.first, height: newValue.second.second.second)
        }
    }

    func path(in rect: CGRect) -> Path {
        var shape = figure.body.subtracting(figure.eyeHoles(face: face, look: look, radius: radius, openness: openness))
        // What it holds at work: the body cut round it, then the prop, grown from its middle by `propIn`.
        if propIn > 0.02, let prop = PebbleProps.drawn[face] {
            let c = prop.anchor
            let t = CGAffineTransform(translationX: c.x + propShift.width, y: c.y + propShift.height)
                .scaledBy(x: propIn, y: propIn)
                .translatedBy(x: -c.x, y: -c.y)
            shape = shape.subtracting(prop.gap.applying(t)).union(prop.fill.applying(t))
        }
        let s = min(rect.width, rect.height) / 256 * scale
        return shape.applying(CGAffineTransform(translationX: rect.midX, y: rect.midY)
            .scaledBy(x: s, y: s)
            .translatedBy(x: -128, y: -128))
    }
}


/// What Pebble holds at work, painted over it in the prop's own colours (2026-12-10: cut out of the body in its colour,
/// the gap round it read as a dark outline). Each colour a solid piece, lit on top and shaded below, with a soft
/// shadow on Pebble. Takes the same frame, scale and prop motion as `FigureShape`.
struct PropPaint: View {
    var face: String
    var scale: CGFloat = 1.2
    var propIn: CGFloat = 1
    var propShift: CGSize = .zero

    var body: some View {
        if let prop = PebbleProps.drawn[face] {
            GeometryReader { geo in
                let s = min(geo.size.width, geo.size.height) * scale
                ZStack {
                    ForEach(prop.pieces.indices, id: \.self) { i in
                        let piece = prop.pieces[i]
                        let colour = Color(uiColor: UIColor(hex: piece.colour))
                        PropPiece(path: piece.path, anchor: prop.anchor, scale: scale, propIn: propIn, propShift: propShift)
                            .fill(colour.gradient
                                .shadow(.inner(color: .white.opacity(0.55), radius: s * 0.006, x: s * 0.003, y: s * 0.007))
                                .shadow(.inner(color: .black.opacity(0.3), radius: s * 0.01, x: -s * 0.003, y: -s * 0.01)))
                    }
                }
                .compositingGroup()
                .shadow(color: .black.opacity(0.35), radius: s * 0.013, x: -s * 0.003, y: s * 0.01)
            }
        }
    }
}

/// One colour of a prop, grown from the prop's middle by `propIn` and moved by `propShift` (grid units).
struct PropPiece: Shape {
    let path: Path
    let anchor: CGPoint
    var scale: CGFloat
    var propIn: CGFloat
    var propShift: CGSize

    var animatableData: AnimatablePair<CGFloat, AnimatablePair<CGFloat, CGFloat>> {
        get { .init(propIn, .init(propShift.width, propShift.height)) }
        set {
            propIn = newValue.first
            propShift = CGSize(width: newValue.second.first, height: newValue.second.second)
        }
    }

    func path(in rect: CGRect) -> Path {
        guard propIn > 0.02 else { return Path() }
        let s = min(rect.width, rect.height) / 256 * scale
        return path.applying(CGAffineTransform(translationX: anchor.x + propShift.width, y: anchor.y + propShift.height)
            .scaledBy(x: propIn, y: propIn)
            .translatedBy(x: -anchor.x, y: -anchor.y))
            .applying(CGAffineTransform(translationX: rect.midX, y: rect.midY)
                .scaledBy(x: s, y: s)
                .translatedBy(x: -128, y: -128))
    }
}

/// The props as paths (their parts in `PebbleProps.swift`, generated): each prop's fill less its cuts, the gap the
/// body loses round it, its middle, which it grows from, and its pieces by colour (`paint`). Made once.
extension PebbleProps {
    struct Drawn {
        let fill: Path
        let gap: Path
        let anchor: CGPoint
        let pieces: [(path: Path, colour: UInt32)]
    }

    static let drawn: [String: Drawn] = Dictionary(uniqueKeysWithValues: all.map { face, prop in
        let cuts = union(prop.cuts, grow: 0)
        let fill = union(prop.parts, grow: 0).subtracting(cuts)
        let box = fill.boundingRect
        // Parts of one colour together, in the order the colours first come (later ones on top).
        let paint = PebbleProps.paint[face] ?? []
        var colours: [UInt32] = []
        for c in paint where !colours.contains(c) { colours.append(c) }
        let pieces = colours.map { c in
            (path: union(zip(prop.parts, paint).filter { $0.1 == c }.map(\.0), grow: 0).subtracting(cuts), colour: c)
        }
        return (face, Drawn(fill: fill, gap: union(prop.parts, grow: gap), anchor: CGPoint(x: box.midX, y: box.midY),
                            pieces: pieces))
    })

    private static func union(_ parts: [Part], grow: CGFloat) -> Path {
        parts.reduce(Path()) { $0.union(path($1, grow: grow)) }
    }

    private static func path(_ part: Part, grow: CGFloat) -> Path {
        let round = { (w: CGFloat) in StrokeStyle(lineWidth: w, lineCap: .round, lineJoin: .round) }
        switch part {
        case let .circle(x, y, r):
            let r = r + grow
            return Path(ellipseIn: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
        case let .ring(x, y, r, w):
            return Path(ellipseIn: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
                .strokedPath(round(w + 2 * grow))
        case let .line(points, w):
            var p = Path()
            p.addLines(points)
            return p.strokedPath(round(w + 2 * grow))
        case let .poly(points, rounding):
            var p = Path()
            p.addLines(points)
            p.closeSubpath()
            return p.union(p.strokedPath(round(2 * (rounding + grow))))
        case let .rrect(x, y, w, h, r):
            let p = Path(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: r, style: .circular)
            return grow > 0 ? p.union(p.strokedPath(round(2 * grow))) : p
        }
    }
}
