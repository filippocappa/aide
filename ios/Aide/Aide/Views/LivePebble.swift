import SwiftUI

/// Pebble, or one of its family (`Figure`), with a pulse: it squashes and stretches as it breathes, blinks and
/// looks about while awake (`roam`), does something of its own every few seconds (`idle`), wobbles while thinking,
/// hops when happy, holds what it's at while at work (`workLook`, `PebbleProps`), leans toward the finger and
/// follows it with its eyes, and squints happily when poked. Each figure moves at its own pace.
/// Eyes are drawn in code so they can really close: blinks and switches between open and closed expressions
/// shut the lids first instead of jumping between two pictures.
/// Holds still when Reduce Motion is on.
struct LivePebble: View {
    var mood: String
    var size: CGFloat
    /// -1…1 per axis: how far to lean toward the finger.
    var lean: CGSize = .zero
    /// 0…1 loudness of the user's voice: the body swells and stretches with it.
    var energy: CGFloat = 0
    /// Changes make it squash and bounce.
    var bounceTrigger: Int = 0
    var figure: Figure = .pebble
    /// Its colour. On the phone Pebble moves in a SwiftUI graph of its own (`OwnGraph`), which a `foregroundStyle`
    /// around it doesn't reach.
    var tint: Color?
    /// Already inside its own graph.
    fileprivate var inner = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// In a tab or sidebar out of sight: no frames drawn for it (`offscreen`).
    @Environment(\.offscreen) private var offscreen
    /// The last squash (a touch, a poke, a new face): when, how deep, which way it tips. Worked out per frame from
    /// the timeline, not animated: in Pebble's own graph a `withAnimation` moved only at the timeline's ticks.
    @State private var bounced = Bounce()
    /// Until when every frame is drawn (60 a second): a squash, a face changing.
    @State private var quickUntil = Date.distantPast
    /// The expression on screen. It trails `mood` while the lids close for a change.
    @State private var shown: String?
    /// 0 closed … 1 open, for open-eyed expressions.
    @State private var lids: CGFloat = 1
    /// What it holds at work (`PebbleProps`): 0 put away … 1 out, so a new prop pops up instead of jumping in.
    @State private var propIn: CGFloat = 1
    /// Poked while awake: a happy squint for a moment.
    @State private var poked = false

    /// Each frame makes SwiftUI go over the whole window's view graph, and the app's is big: on the Mac a Pebble at
    /// 60 a second kept half the main thread busy (2026-12-14), so it moves at 30 at most there.
    #if os(macOS)
    private static let topRate = 30.0
    #else
    private static let topRate = 60.0
    #endif

    /// Each frame of Pebble's made SwiftUI go over the window's whole graph (every animatable modifier of every view
    /// marked out of date as the clock moved): in a graph of its own, only Pebble's. On the phone the idle main thread
    /// went from 25% to 12% (1% with Pebble still), 2026-12-14. On the Mac AppKit lays the window out again for a
    /// nested hosting view's frame anyway, so it stays inline there.
    var body: some View {
        #if os(iOS)
        if inner {
            live.modifier(Tint(tint: tint))
        } else {
            OwnGraph(content: innerCopy.environment(\.offscreen, offscreen))
                .frame(width: size, height: size)
        }
        #else
        live.modifier(Tint(tint: tint))
        #endif
    }

    private var innerCopy: LivePebble {
        var copy = self
        copy.inner = true
        return copy
    }

    private struct Tint: ViewModifier {
        var tint: Color?
        func body(content: Content) -> some View {
            if let tint { content.foregroundStyle(tint) } else { content }
        }
    }

    @ViewBuilder private var live: some View {
        let face = poked ? "happy" : shown ?? mood
        let motion = figure.motion
        TimelineView(PebbleSchedule(tempo: motion.tempo, phase: motion.phase, face: face, topRate: Self.topRate,
                                    slowRate: size > 60 ? 30 : 15, quickUntil: quickUntil,
                                    paused: reduceMotion || offscreen)) { context in
            let t = context.date.timeIntervalSinceReferenceDate * motion.tempo + motion.phase
            let (squash, kick) = bounced.at(context.date)
            let still = reduceMotion
            let thinking = face == "thinking"
            let breath = still ? 0 : sin(t * 2.4) * 0.045
            let bob = still ? 0 : sin(t * 1.2) * size * 0.035 * motion.bounce
            let sway = still ? 0 : sin(t * 0.8) * 2.5
            let wobble = !still && thinking ? sin(t * 5) * 5 : 0
            let hop = !still && face == "happy" ? -abs(sin(t * 4.5)) * size * 0.06 * motion.bounce : 0
            let idle = ["awake", "calm", "happy"].contains(face) ? Self.idle(at: t, still: still) : Idle()
            let eyes = FigureShape.openEyes(for: face)
            let look = (eyes?.look ?? .zero)
            let work = Self.workLook(face, at: t, still: still)
            let roam = face == "awake" ? Self.roam(at: t, still: still) : .zero
            FigureShape(figure: figure, face: face,
                        look: CGSize(width: look.width + roam.width + idle.look.width + work.look.width + lean.width * 8,
                                     height: look.height + roam.height + idle.look.height + work.look.height + lean.height * 5),
                        radius: eyes?.radius ?? 10,
                        openness: lids * Self.blink(at: t, still: still) * work.open,
                        propIn: 0)
            .shaded()
            .overlay { PropPaint(face: face, propIn: propIn * work.beat, propShift: work.shift) }
            .frame(width: size, height: size)
            .scaleEffect(x: 1 + breath + work.press * 0.04 - idle.stretch * 0.6,
                         y: 1 - breath - work.press * 0.07 + idle.stretch, anchor: .bottom)
            .rotationEffect(.degrees(wobble + sway + idle.tilt + work.turn))
            .offset(y: bob + hop - idle.lift * size * 0.09)
            .scaleEffect(x: 1 + squash - energy * 0.05, y: 1 - squash + energy * 0.14, anchor: .bottom)
            .animation(.easeOut(duration: 0.12), value: energy)
            .rotationEffect(.degrees(Double(lean.width) * 9 + kick))
            .offset(x: lean.width * size * 0.10, y: lean.height * size * 0.06)
            .animation(.interpolatingSpring(stiffness: 140, damping: 7), value: lean)
        }
        .frame(width: size, height: size)
        .contentShape(Rectangle())
        .onTapGesture { // poke it
            bounce(0.2)
            Task { await poke() }
        }
        .onChange(of: bounceTrigger) { _, _ in bounce(0.16) }
        .onChange(of: mood) { _, new in
            bounce(0.12)
            Task { await change(to: new) }
        }
    }

    /// How Pebble works (2026-12-10: one Pebble for everything, so it shows what it's at, holding it: the props are
    /// brand/source/pebble.py's). Thinking: a thought bubble, bobbing. Searching: a magnifier, the eyes sweeping and
    /// the lens going with them. Trams, places, errands: a tram rocking, a map pin dropping in, a shopping bag swinging. Reading: an open book, the eyes along a line, back, a line lower. Writing: a pencil
    /// scribbling, eyes down and narrowed, a small nod. The calendar and mail: the page or envelope, the eyes going
    /// over it. The forecast once it's in: the sun turning, a cloud drifting, an umbrella swaying. Health: a heart beating. Doing (clicking through a page, an errand, a confirmed action): a cursor
    /// that clicks every 1.1 s, Pebble pressing with it. `look` adds to the face's own look, `open` narrows the eyes,
    /// `turn` is degrees, `press` 0…1, `shift` moves the prop (grid units) and `beat` scales it.
    private struct Work {
        var look = CGSize.zero
        var open: CGFloat = 1
        var turn: Double = 0
        var press: CGFloat = 0
        var shift = CGSize.zero
        var beat: CGFloat = 1
    }

    private static func workLook(_ face: String, at t: TimeInterval, still: Bool) -> Work {
        guard !still else { return Work(open: face == "writing" ? 0.7 : 1) }
        switch face {
        case "thinking":
            return Work(shift: CGSize(width: 0, height: sin(t * 2) * 2.5))
        case "searching":
            let s = sin(t * 1.7)
            return Work(look: CGSize(width: s * 7, height: cos(t * 0.85) * 2), turn: s * 3,
                        shift: CGSize(width: s * 5, height: cos(t * 1.7) * 3))
        case "tram":
            // rocking along the rails
            let s = sin(t * 3)
            return Work(look: CGSize(width: sin(t * 0.9) * 3, height: 0), turn: s * 1.2,
                        shift: CGSize(width: sin(t * 0.9) * 3, height: abs(s) * -1.5))
        case "map":
            // the pin dropping in again and again, the eyes on it
            let p = t.truncatingRemainder(dividingBy: 1.6) / 1.6
            let drop = p < 0.25 ? -(1 - p / 0.25) * 10 : p < 0.4 ? sin((p - 0.25) / 0.15 * .pi) * -2.5 : 0
            return Work(look: CGSize(width: 2, height: drop * 0.2), shift: CGSize(width: 0, height: drop))
        case "shopping":
            // the bag swinging on its handle
            let s = sin(t * 2.2)
            return Work(look: CGSize(width: s * 3, height: 1), turn: s * 2, shift: CGSize(width: s * 3, height: abs(s) * -1))
        case "reading":
            let p = t.truncatingRemainder(dividingBy: 1.6) / 1.6
            let line = Double(Int(t / 1.6) % 3)
            let x = p < 0.82 ? -10 + 20 * p / 0.82 : 10 - 20 * (p - 0.82) / 0.18
            return Work(look: CGSize(width: x, height: line * 1.5 - 1.5), open: 0.85, turn: x * 0.15,
                        shift: CGSize(width: 0, height: sin(t * 1.2) * 1.5))
        case "writing":
            return Work(look: CGSize(width: sin(t * 2.2) * 4, height: 0), open: 0.7, turn: sin(t * 4.4) * 1.5,
                        shift: CGSize(width: sin(t * 9) * 3, height: cos(t * 4.5) * 2))
        case "sun", "moon":
            // turning slowly in the sky, the eyes up at it
            let s = sin(t * 1.1)
            return Work(look: CGSize(width: s * 2, height: -1), turn: s * 2,
                        shift: CGSize(width: 0, height: cos(t * 1.4) * 1.5), beat: 1 + 0.04 * sin(t * 2.2))
        case "cloud", "raincloud", "snowcloud":
            // drifting over, the eyes following
            let s = sin(t * 0.9)
            return Work(look: CGSize(width: s * 4, height: -1), shift: CGSize(width: s * 5, height: cos(t * 1.8) * 1))
        case "umbrella":
            // held up against the rain, swaying
            let s = sin(t * 1.6)
            return Work(look: CGSize(width: s * 2, height: -2), turn: s * 2.5, shift: CGSize(width: s * 2.5, height: 0))
        case "calendar", "mail":
            return Work(look: CGSize(width: sin(t * 1.8) * 4, height: 0), shift: CGSize(width: 0, height: sin(t * 1.3) * 1.5))
        case "health":
            // lub-dub: two beats, then a rest
            let p = t.truncatingRemainder(dividingBy: 1.1)
            let beat = p < 0.13 ? sin(p / 0.13 * .pi) : p > 0.22 && p < 0.35 ? sin((p - 0.22) / 0.13 * .pi) * 0.6 : 0
            return Work(beat: 1 + 0.16 * beat)
        case "doing":
            let p = t.truncatingRemainder(dividingBy: 1.1)
            let press = p < 0.24 ? sin(p / 0.24 * .pi) : 0
            let side: CGFloat = Int(t / 1.1) % 2 == 0 ? -4 : 4
            return Work(look: CGSize(width: side, height: press * 2), press: press,
                        shift: CGSize(width: -press * 3, height: -press * 3), beat: 1 - press * 0.08)
        default:
            return Work()
        }
    }

    /// Pebble's face for a reply on its way: writing once the words come, else what the step is at (the server's
    /// step `kind`, as `stepSymbol` reads it), thinking before the first step or while it consults.
    static func working(kind: String?, writing: Bool) -> String {
        if writing { return "writing" }
        switch kind {
        case nil, "ask": return "thinking"
        case "read", "look": return "reading"
        case "calendar", "reminders": return "calendar"
        case "mail": return "mail"
        case "health": return "health"
        // The weather is looked up like anything else; once it's in, the chat holds up what it's like for a moment
        // (`WeatherScreen.Kind.prop`).
        case "weather": return "searching"
        case "transit": return "tram"
        case "map": return "map"
        case "errand": return "shopping"
        case "click": return "doing"
        default: return "searching" // the web
        }
    }

    /// The symbol for a step's kind (the chat's thinking row).
    static func stepSymbol(_ kind: String?) -> String {
        switch kind {
        case "read": "doc.text.magnifyingglass"
        case "look": "eye"
        case "click": "hand.tap"
        case "calendar": "calendar"
        case "reminders": "checklist"
        case "mail": "envelope"
        case "health": "heart"
        case "transit": "tram"
        case "weather": "cloud.sun"
        case "map": "map"
        case "ask": "bubble.left.and.bubble.right"
        case "errand": "cart"
        default: "magnifyingglass"
        }
    }

    /// What it does now and then on its own: lifted off the ground (0…1 of the hop), tilted (degrees), stretched
    /// (+ taller, − squashed), and where it looks meanwhile (grid units).
    private struct Idle {
        var lift = 0.0
        var tilt = 0.0
        var stretch: CGFloat = 0
        var look = CGSize.zero
    }

    /// Every ~6 s it does something, in turn: a hop (a crouch, a stretch as it takes off, a squash as it lands), a
    /// curious tilt looking up, a happy wiggle, a big stretch. The tilt goes to either side, turn about.
    private static func idle(at t: TimeInterval, still: Bool) -> Idle {
        guard !still else { return Idle() }
        let n = Int(floor(t / 6)), c = t - floor(t / 6) * 6
        let side: Double = (n / 4) % 2 == 0 ? 1 : -1
        switch n % 4 {
        case 0 where c < 0.95:
            let p = c / 0.95
            if p < 0.2 { return Idle(stretch: -0.08 * sin(p / 0.2 * .pi)) }
            if p < 0.78 {
                let q = (p - 0.2) / 0.58
                return Idle(lift: sin(q * .pi), stretch: 0.07 * max(cos(q * .pi), 0),
                            look: CGSize(width: 0, height: -3 * sin(q * .pi)))
            }
            return Idle(stretch: -0.09 * sin((p - 0.78) / 0.22 * .pi))
        case 1 where c < 1.7:
            let e = sin(c / 1.7 * .pi)
            return Idle(tilt: 12 * side * e, look: CGSize(width: 4 * side * e, height: -5 * e))
        case 2 where c < 0.9:
            let p = c / 0.9
            return Idle(lift: 0.25 * abs(sin(p * 3 * .pi)) * (1 - p), tilt: sin(p * 6 * .pi) * 7 * (1 - p))
        case 3 where c < 1.5:
            let e = sin(c / 1.5 * .pi)
            return Idle(stretch: 0.1 * e, look: CGSize(width: 0, height: -4 * e))
        default:
            return Idle()
        }
    }

    /// While awake the eyes wander: every ~3 s a quick glance (a dart, as eyes move) to a new spot, held there,
    /// often back to the middle.
    private static func roam(at t: TimeInterval, still: Bool) -> CGSize {
        guard !still else { return .zero }
        let spots = [CGSize.zero, CGSize(width: -8, height: 1), .zero, CGSize(width: 7, height: -3),
                     CGSize(width: 3, height: 4), .zero, CGSize(width: -5, height: -4), CGSize(width: 8, height: 1)]
        let g = t / 3.1, k = Int(floor(g)), f = g - floor(g)
        let from = spots[(k + spots.count - 1) % spots.count], to = spots[k % spots.count]
        let e = min(f / 0.07, 1), s = e * e * (3 - 2 * e)
        return CGSize(width: from.width + (to.width - from.width) * s, height: from.height + (to.height - from.height) * s)
    }

    /// Poked while awake: the lids shut, a happy squint (and its hop) for a moment, then awake again.
    private func poke() async {
        guard !reduceMotion, !poked, (shown ?? mood) == "awake" else { return }
        withAnimation(.easeIn(duration: 0.08)) { lids = 0 }
        try? await Task.sleep(for: .milliseconds(80))
        poked = true
        try? await Task.sleep(for: .milliseconds(1300))
        lids = 0
        poked = false
        withAnimation(.easeOut(duration: 0.16)) { lids = 1 }
    }

    /// A blink every ~4.3 s: the lids ease shut and open again over 0.22 s; every third one is a double blink.
    private static func blink(at t: TimeInterval, still: Bool) -> CGFloat {
        guard !still else { return 1 }
        let phase = t.truncatingRemainder(dividingBy: 4.3)
        let double = Int(t / 4.3) % 3 == 2
        let p = double && phase >= 0.3 ? phase - 0.3 : phase
        guard p < 0.22 else { return 1 }
        return 1 - 0.92 * sin(p / 0.22 * .pi)
    }

    /// Open to open (awake, thinking) glides the eyes over. Anything involving closed eyes shuts the
    /// lids, swaps the expression at the moment they're shut, and opens them again if the new one has open eyes.
    private func change(to new: String) async {
        let old = shown ?? mood
        let wasOpen = FigureShape.openEyes(for: old) != nil, isOpen = FigureShape.openEyes(for: new) != nil
        let hadProp = PebbleProps.drawn[old] != nil, hasProp = PebbleProps.drawn[new] != nil
        guard !reduceMotion else { shown = new; lids = 1; propIn = 1; return }
        // The prop it held is put away first, then the new face, then the new prop pops up.
        if hadProp && old != new {
            withAnimation(.easeIn(duration: 0.12)) { propIn = 0 }
            try? await Task.sleep(for: .milliseconds(120))
            guard mood == new else { return }
        }
        if hasProp { propIn = 0 }
        defer { if hasProp { withAnimation(.spring(response: 0.4, dampingFraction: 0.55)) { propIn = 1 } } }
        if wasOpen && isOpen {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.75)) { shown = new }
            return
        }
        if wasOpen {
            withAnimation(.easeIn(duration: 0.1)) { lids = 0 }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard mood == new else { return } // it changed again meanwhile; that change takes over
        lids = isOpen ? 0 : 1
        shown = new
        if isOpen { withAnimation(.easeOut(duration: 0.16)) { lids = 1 } }
    }

    private func bounce(_ amount: CGFloat) {
        guard !reduceMotion else { return }
        let now = Date()
        bounced = Bounce(at: now, amount: amount, tip: Bool.random() ? 9 : -9)
        quickUntil = now.addingTimeInterval(Bounce.length)
    }
}

/// A squash and the wobble after it, as a function of time: down for 0.1 s, then a soft spring back that rocks a
/// few times and settles in 1.4 s (the old `withAnimation` springs' feel: stiffness ~130, damping ~5).
private struct Bounce {
    var at = Date.distantPast
    var amount: CGFloat = 0
    var tip: Double = 0

    static let length: TimeInterval = 1.4
    private static let down = 0.1

    /// How squashed (+ wider, − taller) and how tipped (degrees) it is at `date`.
    func at(_ date: Date) -> (CGFloat, Double) {
        let d = date.timeIntervalSince(at)
        guard d >= 0, d < Self.length, amount != 0 else { return (0, 0) }
        let shape: Double
        if d < Self.down {
            shape = sin(d / Self.down * .pi / 2) // eased into the squash
        } else {
            let s = d - Self.down
            shape = exp(-2.6 * s) * cos(s * 11.5) // ω 11.5: a rock every ~0.55 s
        }
        return (amount * shape, tip * shape)
    }
}

/// When Pebble needs a frame (2026-12-14). Its breath, bob and sway are so slow that 15 a second look the same as
/// 60 (30 for a big Pebble, whose breath moves further), so it ticks at that and goes fast only for what's quick: a
/// blink, a glance, the trick every 6 s, a squash (60), a face at work (30). Each frame makes SwiftUI go over the window's whole graph: at 60 throughout, the phone's main thread
/// was 38% busy with nothing happening, 1% with Pebble still. The times here are `LivePebble`'s.
private struct PebbleSchedule: TimelineSchedule {
    var tempo: Double
    var phase: Double
    var face: String
    var topRate: Double
    /// Between the quick parts.
    var slowRate: Double
    /// Every frame until then (`LivePebble.quickUntil`).
    var quickUntil: Date
    var paused: Bool

    func entries(from start: Date, mode: TimelineScheduleMode) -> Entries {
        Entries(date: start, schedule: self, low: mode == .lowFrequency)
    }

    struct Entries: Sequence, IteratorProtocol {
        var date: Date?
        let schedule: PebbleSchedule
        let low: Bool

        mutating func next() -> Date? {
            guard let now = date else { return nil }
            date = schedule.paused ? nil : now.addingTimeInterval(low ? 1 : schedule.gap(after: now))
            return now
        }
    }

    func gap(after date: Date) -> TimeInterval {
        func rate(_ fps: Double) -> TimeInterval { 1 / min(fps, topRate) }
        if date < quickUntil { return rate(60) }
        let calm = ["awake", "calm", "sleeping"].contains(face)
        guard calm else { return rate(30) } // at work, thinking, hopping with joy
        let t = date.timeIntervalSinceReferenceDate * tempo + phase
        let open = FigureShape.openEyes(for: face) != nil
        // A blink (a double one too), 0.52 s of every 4.3; a glance, the first 7% of every 3.1 s.
        if open && t.truncatingRemainder(dividingBy: 4.3) < 0.55 { return rate(60) }
        if face == "awake" && (t / 3.1 - floor(t / 3.1)) < 0.08 { return rate(60) }
        if face != "sleeping" && t.truncatingRemainder(dividingBy: 6) < 1.7 { return rate(60) }
        // Slow: but never past the start of the next quick part.
        var starts = [face != "sleeping" ? ceil(t / 6) * 6 : .infinity]
        if open { starts.append(ceil(t / 4.3) * 4.3) }
        if face == "awake" { starts.append(ceil(t / 3.1) * 3.1) }
        let untilQuick = ((starts.min() ?? .infinity) - t) / tempo
        return max(min(1 / slowRate, untilQuick), 0.002)
    }
}

/// Pebble in a round frame (2026-12-09), as Muse's avatar sits in its sphere: a dark ball lit from the top left in
/// the agent's colour, shadowed underneath, a glint and a rim that catches the light, a soft glow behind, and Pebble
/// moving inside with its foot cut by the edge. `framed` false lets the frame go (a voice chat's big Pebble); the
/// change fades and scales instead of jumping.
struct PebbleFrame: View {
    let agent: Agent
    var mood: String
    var size: CGFloat
    var framed = true
    var energy: CGFloat = 0
    var bounceTrigger = 0

    var body: some View {
        LivePebble(mood: mood, size: size * (framed ? 0.78 : 1), energy: energy, bounceTrigger: bounceTrigger,
                   figure: agent.figure, tint: agent.tint)
            .offset(y: framed ? size * 0.09 : 0)
            .frame(width: size, height: size)
            .background { sphere.opacity(framed ? 1 : 0) }
            // A circle twice the size takes in the whole square: no cut at all once unframed.
            .mask { Circle().scale(framed ? 1 : 2) }
            .overlay { shine.opacity(framed ? 1 : 0).allowsHitTesting(false) }
            .background {
                Circle()
                    .fill(agent.tint.opacity(0.1))
                    .blur(radius: size * 0.14)
                    .scaleEffect(0.9)
                    .opacity(framed ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .animation(.easeInOut(duration: 0.3), value: framed)
    }

    /// The ball: the agent's colour where the light falls, near black away from it, darker still at the bottom.
    private var sphere: some View {
        ZStack {
            Circle().fill(Color(white: 0.06))
            Circle().fill(RadialGradient(colors: [agent.tint.opacity(0.3), agent.tint.opacity(0.08), .clear],
                                         center: UnitPoint(x: 0.32, y: 0.26),
                                         startRadius: 0, endRadius: size * 0.85))
            Circle().fill(LinearGradient(colors: [.clear, .black.opacity(0.5)], startPoint: .center, endPoint: .bottom))
        }
    }

    /// The glint up on the left and a rim brighter on top, as light on glass.
    private var shine: some View {
        ZStack {
            Ellipse()
                .fill(LinearGradient(colors: [.white.opacity(0.13), .white.opacity(0)], startPoint: .top, endPoint: .bottom))
                .frame(width: size * 0.42, height: size * 0.22)
                .rotationEffect(.degrees(-28))
                .offset(x: -size * 0.17, y: -size * 0.28)
                .blur(radius: size * 0.02)
            Circle()
                .strokeBorder(LinearGradient(colors: [.white.opacity(0.16), .white.opacity(0.03), agent.tint.opacity(0.14)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing),
                              lineWidth: max(1, size / 60))
        }
    }
}

private struct OffscreenKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// Kept but out of sight: a tab not in front, the closed sidebar, on the Mac the whole window while another app
    /// is in front. What moves by itself (Pebble breathing, a weather card's sky, a live dot) holds still meanwhile:
    /// hidden tabs' Pebbles took a third of the main thread, 2026-12-14.
    var offscreen: Bool {
        get { self[OffscreenKey.self] }
        set { self[OffscreenKey.self] = newValue }
    }
}

extension View {
    /// Keeps `seen` false while this view is scrolled out of its scroll view, so what it animates by itself can hold
    /// still: the chat is one long stack, so every weather card and live dot in it kept drawing frames (2026-12-14).
    func trackSeen(_ seen: Binding<Bool>) -> some View {
        modifier(SeenTracker(seen: seen))
    }
}

private struct SeenTracker: ViewModifier {
    @Binding var seen: Bool

    func body(content: Content) -> some View {
        if #available(iOS 18, macOS 15, *) {
            content.onScrollVisibilityChange(threshold: 0.01) { seen = $0 }
        } else {
            content
        }
    }
}


#if os(iOS)
/// A view in a SwiftUI graph of its own (its own hosting controller): what it animates frame by frame advances only
/// its own small graph's clock, not the window's.
struct OwnGraph<Content: View>: UIViewRepresentable {
    var content: Content

    final class Coordinator { var host: UIHostingController<Content>?; init() {} }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let host = UIHostingController(rootView: content)
        host.view.backgroundColor = .clear
        host.sizingOptions = []
        host.safeAreaRegions = []
        context.coordinator.host = host
        return host.view
    }

    func updateUIView(_ view: UIView, context: Context) {
        context.coordinator.host?.rootView = content
    }
}
#endif
