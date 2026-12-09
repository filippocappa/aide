import SwiftUI

/// Pebble, or one of its family (`Figure`), with a pulse: it squashes and stretches as it breathes, blinks while
/// awake, wobbles while thinking, hops when happy, searches, reads, writes and presses while at work (`workLook`),
/// and leans toward the finger. Each figure moves at its own pace.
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

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var squash: CGFloat = 0
    @State private var kick: Double = 0
    /// The expression on screen. It trails `mood` while the lids close for a change.
    @State private var shown: String?
    /// 0 closed … 1 open, for open-eyed expressions.
    @State private var lids: CGFloat = 1

    var body: some View {
        let face = shown ?? mood
        let motion = figure.motion
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: reduceMotion)) { context in
            let t = context.date.timeIntervalSinceReferenceDate * motion.tempo + motion.phase
            let still = reduceMotion
            let thinking = face == "thinking"
            let breath = still ? 0 : sin(t * 2.4) * 0.045
            let bob = still ? 0 : sin(t * 1.2) * size * 0.035 * motion.bounce
            let sway = still ? 0 : sin(t * 0.8) * 2.5
            let wobble = !still && thinking ? sin(t * 5) * 5 : 0
            let hop = !still && face == "happy" ? -abs(sin(t * 4.5)) * size * 0.06 * motion.bounce : 0
            // Every ~7 s it does something on its own: a little hop and a curious tilt.
            let cycle = t.truncatingRemainder(dividingBy: 7)
            let curious = !still && cycle < 0.7 ? sin(cycle / 0.7 * .pi) : 0
            let tilt = !still && cycle < 0.7 ? sin(cycle / 0.7 * 2 * .pi) * 7 : 0

            // Every ~11 s while awake it looks around: a glance to one side, then the other, then back.
            let glance = t.truncatingRemainder(dividingBy: 11)
            let lookX: CGFloat = !still && face == "awake" && glance < 2.2 ? sin(glance / 2.2 * 2 * .pi) * 9 : 0
            let eyes = FigureShape.openEyes(for: face)
            let look = (eyes?.look ?? .zero)
            let work = Self.workLook(face, at: t, still: still)
            FigureShape(figure: figure, face: face,
                        look: CGSize(width: look.width + lookX + work.look.width, height: look.height + work.look.height),
                        radius: eyes?.radius ?? 10,
                        openness: lids * Self.blink(at: t, still: still) * work.open)
            .shaded()
            .frame(width: size, height: size)
            .scaleEffect(x: 1 + breath + work.press * 0.04, y: 1 - breath - work.press * 0.07, anchor: .bottom)
            .rotationEffect(.degrees(wobble + sway + tilt + work.turn))
            .offset(y: bob + hop - curious * size * 0.07)
            .scaleEffect(x: 1 + squash - energy * 0.05, y: 1 - squash + energy * 0.14, anchor: .bottom)
            .animation(.easeOut(duration: 0.12), value: energy)
            .rotationEffect(.degrees(Double(lean.width) * 9 + kick))
            .offset(x: lean.width * size * 0.10, y: lean.height * size * 0.06)
            .animation(.interpolatingSpring(stiffness: 140, damping: 7), value: lean)
        }
        .frame(width: size, height: size)
        .contentShape(Rectangle())
        .onTapGesture { bounce(0.2) } // poke it
        .onChange(of: bounceTrigger) { _, _ in bounce(0.16) }
        .onChange(of: mood) { _, new in
            bounce(0.12)
            Task { await change(to: new) }
        }
    }

    /// How Pebble works (2026-12-10: one Pebble for everything, so it shows what kind of work it's at). Searching:
    /// the eyes sweep side to side, the body turning with them. Reading: the eyes run along a line, snap back, a line
    /// lower, three lines and again. Writing: eyes down and narrowed, following the words, a small nod. Doing
    /// (clicking through a page, an errand, a confirmed action): a press every 1.1 s, a glance to the next thing.
    /// `look` adds to the face's own look, `open` narrows the eyes, `turn` is degrees, `press` 0…1.
    private static func workLook(_ face: String, at t: TimeInterval, still: Bool)
        -> (look: CGSize, open: CGFloat, turn: Double, press: CGFloat) {
        guard !still else { return (.zero, face == "writing" ? 0.7 : 1, 0, 0) }
        switch face {
        case "searching":
            let s = sin(t * 1.7)
            return (CGSize(width: s * 12, height: cos(t * 0.85) * 3), 1, s * 3, 0)
        case "reading":
            let p = t.truncatingRemainder(dividingBy: 1.6) / 1.6
            let line = Double(Int(t / 1.6) % 3)
            let x = p < 0.82 ? -10 + 20 * p / 0.82 : 10 - 20 * (p - 0.82) / 0.18
            return (CGSize(width: x, height: line * 3.5 - 3.5), 0.85, x * 0.15, 0)
        case "writing":
            return (CGSize(width: sin(t * 2.2) * 5, height: 0), 0.7, sin(t * 4.4) * 1.5, 0)
        case "doing":
            let p = t.truncatingRemainder(dividingBy: 1.1)
            let press = p < 0.24 ? sin(p / 0.24 * .pi) : 0
            let side: CGFloat = Int(t / 1.1) % 2 == 0 ? -6 : 6
            return (CGSize(width: side, height: press * 3), 1, 0, press)
        default:
            return (.zero, 1, 0, 0)
        }
    }

    /// Pebble's face for a reply on its way: writing once the words come, else what the step is at (the server's
    /// step `kind`, as `stepSymbol` reads it), thinking before the first step or while it consults.
    static func working(kind: String?, writing: Bool) -> String {
        if writing { return "writing" }
        switch kind {
        case nil, "ask": return "thinking"
        case "read", "look", "mail", "calendar", "reminders", "health": return "reading"
        case "click", "errand": return "doing"
        default: return "searching"
        }
    }

    /// The small sign on Pebble's frame while it works: what the step is at, a pencil while it writes.
    static func workBadge(kind: String?, writing: Bool) -> String? {
        if writing { return "pencil" }
        guard let kind, kind != "ask" else { return nil }
        return stepSymbol(kind)
    }

    /// The symbol for a step's kind (the chat's thinking row and Pebble's badge).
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
        guard !reduceMotion else { shown = new; lids = 1; return }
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
        withAnimation(.easeOut(duration: 0.07)) { squash = amount; kick = Bool.random() ? 9 : -9 }
        Task {
            try? await Task.sleep(for: .milliseconds(70))
            withAnimation(.interpolatingSpring(stiffness: 170, damping: 5)) { squash = 0; kick = 0 }
        }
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
    /// A symbol in a small glass circle on the frame's shoulder: what Pebble is at (`LivePebble.workBadge`).
    var badge: String? = nil

    var body: some View {
        LivePebble(mood: mood, size: size * (framed ? 0.78 : 1), energy: energy, bounceTrigger: bounceTrigger,
                   figure: agent.figure)
            .foregroundStyle(agent.tint)
            .offset(y: framed ? size * 0.09 : 0)
            .frame(width: size, height: size)
            .background { sphere.opacity(framed ? 1 : 0) }
            // A circle twice the size takes in the whole square: no cut at all once unframed.
            .mask { Circle().scale(framed ? 1 : 2) }
            .overlay { shine.opacity(framed ? 1 : 0).allowsHitTesting(false) }
            .background {
                Circle()
                    .fill(agent.tint.opacity(0.28))
                    .blur(radius: size * 0.14)
                    .scaleEffect(0.9)
                    .opacity(framed ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .animation(.easeInOut(duration: 0.3), value: framed)
            .overlay(alignment: .topTrailing) {
                if let badge, framed {
                    Image(systemName: badge)
                        .font(.system(size: size * 0.16, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: size * 0.34, height: size * 0.34)
                        // Solid, not glass: over the dark frame, glass and a pulse left it hard to see (2026-12-10).
                        .background(Circle().fill(Color(white: 0.2)))
                        .overlay(Circle().strokeBorder(.white.opacity(0.18), lineWidth: max(1, size / 120)))
                        .shadow(color: .black.opacity(0.5), radius: size * 0.03)
                        .offset(x: size * 0.08, y: -size * 0.02)
                        .id(badge)
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.7), value: badge)
    }

    /// The ball: the agent's colour where the light falls, near black away from it, darker still at the bottom.
    private var sphere: some View {
        ZStack {
            Circle().fill(Color(white: 0.06))
            Circle().fill(RadialGradient(colors: [agent.tint.opacity(0.42), agent.tint.opacity(0.12), .clear],
                                         center: UnitPoint(x: 0.32, y: 0.26),
                                         startRadius: 0, endRadius: size * 0.85))
            Circle().fill(LinearGradient(colors: [.clear, .black.opacity(0.5)], startPoint: .center, endPoint: .bottom))
        }
    }

    /// The glint up on the left and a rim brighter on top, as light on glass.
    private var shine: some View {
        ZStack {
            Ellipse()
                .fill(LinearGradient(colors: [.white.opacity(0.22), .white.opacity(0)], startPoint: .top, endPoint: .bottom))
                .frame(width: size * 0.42, height: size * 0.22)
                .rotationEffect(.degrees(-28))
                .offset(x: -size * 0.17, y: -size * 0.28)
                .blur(radius: size * 0.02)
            Circle()
                .strokeBorder(LinearGradient(colors: [.white.opacity(0.32), .white.opacity(0.05), agent.tint.opacity(0.25)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing),
                              lineWidth: max(1, size / 60))
        }
    }
}
