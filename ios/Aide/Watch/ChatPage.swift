import SwiftUI

/// Aide's home chat: its last few messages, and one Talk pill in the middle at the bottom (no keyboard), which listens
/// at once (`ListeningView`) and sends on Send. From then on the page says where the message is (`TurnRow`): being
/// written down, on its way, Aide's three dots with what it's doing, the reply as it's written.
struct ChatPage: View {
    @EnvironmentObject private var store: WatchStore
    @EnvironmentObject private var dictation: Dictation
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ScrollViewReader { scroller in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if store.chatLoading {
                        PlaceholderBlock(height: 30).padding(.leading, 60)
                        PlaceholderBlock(height: 62).padding(.trailing, 20)
                    }
                    ForEach(store.messages) { line in
                        Bubble(text: line.text, mine: line.mine)
                            .id(line.id)
                        if line.unsent != nil {
                            UnsentRow(line: line)
                        }
                        if !line.pending.isEmpty {
                            PendingCard(line: line)
                        }
                    }
                    if let turn {
                        TurnRow(turn: turn)
                    }
                    if let error = store.talkError {
                        Label(error, systemImage: "exclamationmark.circle")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    if dictation.unwritten, turn == nil {
                        Button("Try again") { Task { await store.retrySpoken() } }
                    }
                    Color.clear.frame(height: 1).id("end")
                    Color.clear.frame(height: 24) // room for a reply's first line to come clear of the title
                }
            }
            .onChange(of: store.messages, initial: true) { _, messages in
                // A reply is read from its first line, everything else from the end.
                if let last = messages.last, !last.mine, last.pending.isEmpty {
                    scroller.scrollTo(last.id, anchor: .top)
                } else {
                    scroller.scrollTo("end", anchor: .bottom)
                }
            }
            .onChange(of: stage) { _, stage in
                withAnimation { scroller.scrollTo(stage == 3 ? "turn" : "end", anchor: stage == 3 ? .top : .bottom) }
            }
            .onChange(of: store.talkError) { _, _ in scroller.scrollTo("end", anchor: .bottom) }
        }
        .navigationTitle("Chat")
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if turn == nil { talkBar } // Aide at it: the room goes to the reply
        }
        .ignoresSafeArea(edges: .bottom) // Talk sits at the screen's edge, not above an empty strip
        .animation(.snappy, value: turn == nil)
        .fullScreenCover(isPresented: Binding(get: { dictation.state == .recording },
                                              set: { if !$0 { dictation.cancel() } })) {
            ListeningView(meter: dictation.meter)
                .presentationBackground(.black)
        }
        .task { await store.loadChat() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { Task { await store.keepSpoken() } } // never listening behind another app
        }
    }

    private var talkBar: some View {
        Button { Task { await store.listen() } } label: { Pill(text: "Talk", icon: "mic.fill") }
        .buttonStyle(PressedIn())
        .doubleTapped()
        .accessibilityLabel("Talk to Aide")
        .padding(.top, 14)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity)
        .background {
            LinearGradient(colors: [.clear, .black.opacity(0.85), .black], startPoint: .top, endPoint: .bottom)
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    /// Reaching two minutes ends a recording by itself: it's written down with no Send.
    private var turn: WatchStore.Turn? {
        store.turn ?? (dictation.state == .transcribing ? .writingDown : nil)
    }

    /// Which step the message is at, without the reply's words: the page scrolls once a step, not once a word.
    private var stage: Int {
        switch turn {
        case nil: 0
        case .writingDown, .sending: 1
        case .working: 2
        case .replying: 3
        }
    }
}

/// Aide listening: your voice as it comes in, and Send where Talk was. The X (or a swipe down) throws it away.
private struct ListeningView: View {
    @EnvironmentObject private var store: WatchStore
    @EnvironmentObject private var dictation: Dictation
    let meter: Dictation.Meter

    var body: some View {
        VoiceWave(meter: meter)
            .frame(maxWidth: .infinity)
            .frame(height: 84)
            .frame(maxHeight: .infinity)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                Button { Task { await store.sendSpoken() } } label: { Pill(text: "Send", icon: "arrow.up") }
                    .buttonStyle(PressedIn())
                    .doubleTapped()
                    .padding(.bottom, 10)
            }
            .ignoresSafeArea(edges: .bottom) // on the very spot of the Talk pill
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Throw away", systemImage: "xmark") { dictation.cancel() }
                        .tint(.gray)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Text(Duration.seconds(meter.elapsed), format: .time(pattern: .minuteSecond))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
    }
}

/// The voice as bars coming in from the right, one every tenth of a second, drawn at the screen's own rate: where they
/// are comes from the clock, not from when a reading arrived, and they're shown a little after they're heard, so a late
/// reading never makes them stop and jump. Each grows in as it enters. Dots while it hears nothing.
private struct VoiceWave: View {
    let meter: Dictation.Meter
    private static let width: CGFloat = 4, gap: CGFloat = 3
    /// How long after it's heard a bar comes in.
    private static let behind: TimeInterval = 0.2
    /// How many bars' time one takes to grow to its height.
    private static let growing = 3.0

    var body: some View {
        TimelineView(.animation) { timeline in
            let bars = meter.bars, count = meter.count, started = meter.started
            Canvas { context, size in
                Self.draw(bars, count: count, started: started, in: context, size: size, at: timeline.date)
            }
        }
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.2),
                                     .init(color: .black, location: 0.92), .init(color: .clear, location: 1)],
                             startPoint: .leading, endPoint: .trailing))
        .accessibilityLabel("Listening")
    }

    private static func draw(_ bars: [CGFloat], count: Int, started: Date, in context: GraphicsContext, size: CGSize,
                             at now: Date) {
        let step = width + gap
        let first = count - bars.count // the oldest bar still kept
        // Where the wave is, in bars since the start. Bar i is due at i + 1, just off the right edge then.
        let at = min((now.timeIntervalSince(started) - behind) / Dictation.barEvery, Double(count) + 1)
        var i = Int(at.rounded(.up)) - 1
        while true {
            let age = at - Double(i + 1)
            let x = size.width - CGFloat(age) * step
            guard x + width > 0 else { break }
            let level = i >= first && i < count ? bars[i - first] : 0
            let grown = min(1, max(0, age / growing))
            let height = width + level * (size.height - width) * CGFloat(grown * grown * (3 - 2 * grown))
            let bar = CGRect(x: x, y: (size.height - height) / 2, width: width, height: height)
            context.fill(Path(roundedRect: bar, cornerRadius: width / 2),
                         with: .color(Color.accentColor.opacity(i >= 0 ? 1 : 0.3)))
            i -= 1
        }
    }
}

/// Talk, and Send in its place: the page's one button.
private struct Pill: View {
    let text: LocalizedStringKey
    let icon: String

    var body: some View {
        Label(text, systemImage: icon)
            .font(.body.weight(.semibold))
            .foregroundStyle(.black)
            .frame(width: 124, height: 44)
            .background(Color.accentColor, in: Capsule())
            .contentShape(Capsule())
    }
}

/// A big button gives under the finger.
private struct PressedIn: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.spring(duration: 0.2), value: configuration.isPressed)
    }
}

/// Where the message is now, as in any chat: your bubble's dots while it's written down, "Sending…" under it, then
/// Aide's dots with what it's doing, then its words.
private struct TurnRow: View {
    let turn: WatchStore.Turn

    var body: some View {
        Group {
            switch turn {
            case .writingDown: dots(mine: true)
            case .sending: caption.frame(maxWidth: .infinity, alignment: .trailing)
            case .working: dots(mine: false)
            case .replying(let text): Bubble(text: text, mine: false)
            }
        }
        .id("turn")
    }

    private func dots(mine: Bool) -> some View {
        VStack(alignment: mine ? .trailing : .leading, spacing: 3) {
            TypingDots()
                .padding(.horizontal, 12)
                .padding(.vertical, 11)
                .background(Bubble.color(mine: mine), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            caption
        }
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
        .accessibilityElement(children: .combine)
    }

    private var caption: some View {
        Text(turn.label)
            .font(.caption2)
            .foregroundStyle(.secondary)
    }
}

extension WatchStore.Turn {
    var label: String {
        switch self {
        case .writingDown: "Writing it down…"
        case .sending: "Sending…"
        case .working(let step): (step ?? "Thinking") + "…"
        case .replying: "Replying…"
        }
    }
}

/// Three dots going up and down in turn, for as long as something is on its way.
struct TypingDots: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { context in
            let time = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 4) {
                ForEach(0..<3, id: \.self) { i in
                    let up = max(0, sin(time * 5.5 - Double(i) * 0.9))
                    Circle()
                        .fill(Color.primary.opacity(0.45 + 0.55 * up))
                        .frame(width: 6, height: 6)
                        .offset(y: -4 * up)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

struct Bubble: View {
    let text: String
    let mine: Bool

    var body: some View {
        Text(Self.markdown(text))
            .font(.footnote)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Self.color(mine: mine), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
    }

    static func color(mine: Bool) -> Color { mine ? Color.accentColor.opacity(0.25) : Color.white.opacity(0.12) }

    /// Bold, italics and links as written; the lines kept.
    static func markdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

/// Under a message that hasn't gone to Aide: the server couldn't be reached, or two minutes ended the recording.
private struct UnsentRow: View {
    @EnvironmentObject private var store: WatchStore
    let line: WatchStore.Line

    var body: some View {
        HStack {
            Text("Not sent")
                .font(.footnote)
                .foregroundStyle(.orange)
            Spacer()
            Button("Send") { Task { await store.sendAgain(line) } }
                .font(.footnote)
                .controlSize(.small)
                .buttonBorderShape(.capsule)
                .fixedSize()
        }
        .disabled(store.turn != nil)
    }
}

/// What a reply queued (an email to send, an event to move): Confirm here is the user's own tap, as on the phone.
private struct PendingCard: View {
    @EnvironmentObject private var store: WatchStore
    let line: WatchStore.Line
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(line.pending) { action in
                Text(action.summary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Confirm") { answer(true) }
                    .tint(.accentColor)
                Button("Cancel", role: .cancel) { answer(false) }
            }
            .disabled(busy)
        }
    }

    private func answer(_ confirm: Bool) {
        busy = true
        Task {
            await store.answer(line, confirm: confirm)
            busy = false
        }
    }
}

private extension View {
    /// The Watch's double tap (thumb and finger) presses this button.
    @ViewBuilder func doubleTapped() -> some View {
        if #available(watchOS 11, *) {
            handGestureShortcut(.primaryAction)
        } else {
            self
        }
    }
}
