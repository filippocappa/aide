import SwiftUI

/// Tapping Pebble or its name in a chat (2026-12-09, after Meta's Muse's avatar sheet): Pebble in its frame, the name
/// and whether it can be reached, then four tabs: what it did, what waits for your OK (Approvals), what's scheduled, and
/// who it is (how it talks to you, how it's told to work, what it remembers). What each can reach is on the sidebar's Connectors page. For Aide it's the whole team's activity; for a
/// specialist, its own. A line tapped opens its chat once the sheet is gone (`open`).
struct AgentSheet: View {
    enum Tab: CaseIterable {
        case activity, waiting, upcoming, identity

        var icon: String {
            switch self {
            case .activity: "list.bullet"
            case .waiting: "checkmark.shield"
            case .upcoming: "calendar"
            case .identity: "touchid"
            }
        }

        var title: String {
            switch self {
            case .activity: "Activity"
            case .waiting: "Approvals"
            case .upcoming: "Scheduled"
            case .identity: "Identity"
            }
        }
    }

    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var chat: ChatViewModel
    @EnvironmentObject private var settings: AppSettings
    @Environment(\.dismiss) private var dismiss
    let agent: Agent
    let open: (String) -> Void
    @State private var tab: Tab = .activity
    @State private var memories: [MemoryItem]?
    @State private var persona: Persona?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                header
                picker
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
                ZStack {
                    // Kept while Identity shows, so coming back doesn't load it all again.
                    ActivitySheet(agent: agent.orchestrator ? nil : agent, open: open, part: part)
                        .opacity(tab == .identity ? 0 : 1)
                        .allowsHitTesting(tab != .identity)
                    if tab == .identity { identity }
                }
            }
            .background(Theme.grouped)
            .toolbar(.hidden, for: .navigationBar)
            #if os(iOS)
            .overlay(alignment: .topLeading) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .glass(in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                .padding(.leading, 16)
                .padding(.top, 14)
            }
            #endif
        }
        .presentationDetents([.large])
        .presentationBackground(Theme.grouped)
        .task { await loadMemories() }
    }

    private var part: ActivitySheet.Part {
        switch tab {
        case .waiting: .waiting
        case .upcoming: .upcoming
        case .activity, .identity: .activity
        }
    }

    private var header: some View {
        VStack(spacing: 6) {
            PebbleFrame(agent: agent, mood: settings.isConfigured ? "awake" : "sleeping", size: 96)
                .padding(.bottom, 6)
            Text(agent.name).font(.title2.weight(.bold))
            HStack(spacing: 5) {
                Image(systemName: reachable ? "bolt.fill" : "bolt.slash.fill")
                    .foregroundStyle(reachable ? .green : .secondary)
                Text(state)
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 30)
        .padding(.bottom, 18)
    }

    private var reachable: Bool { settings.isConfigured && chat.loadError == nil }

    private var state: String {
        if !settings.isConfigured { return "Not set up" }
        if chat.loadError != nil { return "Can't be reached" }
        if chat.working(for: agent) != nil { return "Working" }
        return "Connected"
    }

    /// The tabs as icons in one dark capsule, the one showing raised, as Muse's.
    private var picker: some View {
        HStack(spacing: 4) {
            ForEach(Tab.allCases, id: \.self) { t in
                Button {
                    withAnimation(.snappy(duration: 0.25)) { tab = t }
                } label: {
                    Image(systemName: t.icon)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(tab == t ? .primary : .secondary)
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background {
                            if tab == t {
                                Capsule().fill(Color.white.opacity(0.1))
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(t.title)
                .accessibilityAddTraits(tab == t ? .isSelected : [])
            }
        }
        .padding(4)
        .background(Theme.row, in: Capsule())
    }

    // MARK: Identity

    private var identity: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(agent.role)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                NavigationLink {
                    PersonalityPage(agent: agent, persona: $persona).macPageBack()
                } label: {
                    IdentityCard(title: "Personality", line: personalityLine, quote: tagline,
                                 date: persona?.updatedAt, icon: "heart.fill", skin: .personality)
                }
                .buttonStyle(.plain)
                HStack(spacing: 12) {
                    NavigationLink {
                        InstructionsPage(agent: agent).macPageBack()
                    } label: {
                        IdentityCard(title: "Instructions", line: "How it's told to work",
                                     icon: "text.alignleft", skin: .instructions)
                    }
                    NavigationLink {
                        MemoryView().macPageBack()
                    } label: {
                        IdentityCard(title: "Memory", line: memoryLine, date: memories?.compactMap(\.createdAt).max(),
                                     icon: "bubble.left.fill", skin: .memory)
                    }
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 24)
        }
    }

    /// Who changed the personality last, else what it is.
    private var personalityLine: String {
        switch persona?.by {
        case "aide": "Changed when you asked"
        case "user": "As you wrote it"
        default: "How it talks to you"
        }
    }

    /// The personality's italic line (`*…*`), as a taste of it on the card.
    private var tagline: String? {
        persona?.text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.count > 2 && $0.hasPrefix("*") && $0.hasSuffix("*") && !$0.hasPrefix("**") }
            .map { String($0.dropFirst().dropLast()) }
    }

    /// How many notes this agent reads: the shared ones and its own (Aide reads them all).
    private var memoryLine: String {
        guard let memories else { return "What it remembers" }
        let mine = agent.orchestrator ? memories : memories.filter { $0.agent == nil || $0.agent == agent.id }
        return mine.count == 1 ? "1 thing it remembers" : "\(mine.count) things it remembers"
    }

    private func loadMemories() async {
        async let notes = try? await env.api.memory()
        async let style = try? await env.api.persona()
        (memories, persona) = await (notes, style)
    }
}

/// One of the Identity tab's cards, after Muse's Soul and Memory: a textured colour (a mesh of soft light, a fold of
/// light on some, grain), the title in heavy capitals, a mono line, an italic quote on the wide one, the date it last
/// changed and an icon at the foot.
private struct IdentityCard: View {
    let title: String
    let line: String
    var quote: String?
    var date: String?
    let icon: String
    let skin: CardSkin

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title.uppercased())
                .font(.system(size: 19, weight: .heavy))
                .foregroundStyle(.white)
            Text(line.uppercased())
                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                .tracking(1.2)
                .foregroundStyle(.white.opacity(0.6))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            if let quote {
                Text(quote)
                    .font(.subheadline.italic())
                    .foregroundStyle(.white.opacity(0.88))
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 10)
            }
            Spacer(minLength: 18)
            HStack(alignment: .bottom) {
                if let day = Self.day(date) {
                    Text(day)
                        .font(.system(size: 12, weight: .regular, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.62))
                }
                Spacer(minLength: 8)
                Image(systemName: icon)
                    .font(.system(size: 22, weight: .regular))
                    .foregroundStyle(.white.opacity(0.62))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 15)
        .frame(maxWidth: .infinity, minHeight: 142, alignment: .topLeading)
        .background { skin.clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous)) }
        .overlay {
            // Light on the top edge, as on a lit card's bevel.
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(LinearGradient(colors: [.white.opacity(0.28), .white.opacity(0.04), .white.opacity(0.08)],
                                             startPoint: .top, endPoint: .bottom), lineWidth: 1)
        }
        .shadow(color: skin.deep.opacity(0.45), radius: 14, y: 8)
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    /// `2026-12-10…` as 10.12.26.
    private static func day(_ iso: String?) -> String? {
        guard let iso, iso.count >= 10 else { return nil }
        let p = iso.prefix(10).split(separator: "-")
        guard p.count == 3, p[0].count == 4 else { return nil }
        return "\(p[2]).\(p[1]).\(p[0].suffix(2))"
    }
}

/// A card's surface: its colour lit from the top left and deepening to the bottom right through soft blobs of light,
/// on some a fold of light (a wide curve, brighter inside), and a fine grain over it all.
private struct CardSkin: View {
    let light: Color
    let base: Color
    let deep: Color
    var glow: Color
    var fold = false

    static let personality = CardSkin(light: hex(0xC9A2C4), base: hex(0x8C6894), deep: hex(0x3E2A48), glow: hex(0xE8C3D8))
    static let instructions = CardSkin(light: hex(0x8FB2CF), base: hex(0x3D6283), deep: hex(0x152233), glow: hex(0xB9D6EC),
                                       fold: true)
    static let memory = CardSkin(light: hex(0xA25AE0), base: hex(0x5A1FA6), deep: hex(0x1F0A3D), glow: hex(0xC98BFF),
                                 fold: true)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // The light drifts, slowly, each blob on its own beat, and the fold sways: alive, as Muse's cards are.
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
            let t = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
            GeometryReader { g in
                let w = g.size.width, h = g.size.height
                ZStack {
                    LinearGradient(colors: [light, base, deep],
                                   startPoint: UnitPoint(x: 0.1 * sin(t / 7), y: 0.1 * cos(t / 9)),
                                   endPoint: .bottomTrailing)
                    Ellipse().fill(glow.opacity(0.55 + 0.1 * sin(t / 3.1)))
                        .frame(width: w * 0.9, height: h * 0.8)
                        .blur(radius: min(w, h) * 0.22)
                        .offset(x: w * (-0.28 + 0.14 * sin(t / 4.3)), y: h * (-0.32 + 0.16 * cos(t / 5.7)))
                    Ellipse().fill(base.opacity(0.9))
                        .frame(width: w * 0.7, height: h * 0.7)
                        .blur(radius: min(w, h) * 0.2)
                        .offset(x: w * (0.1 + 0.18 * cos(t / 6.1)), y: h * (0.12 + 0.14 * sin(t / 4.9)))
                    Ellipse().fill(deep)
                        .frame(width: w * 0.9, height: h * 0.9)
                        .blur(radius: min(w, h) * 0.25)
                        .offset(x: w * (0.38 + 0.1 * sin(t / 7.3)), y: h * (0.5 + 0.08 * cos(t / 6.7)))
                    if fold {
                        // A big circle whose edge sweeps from the top across to the bottom right: lighter inside,
                        // a bright rim fading along it.
                        let r = max(w, h) * 1.25
                        Circle()
                            .fill(LinearGradient(colors: [glow.opacity(0.32), glow.opacity(0.06)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing))
                            .overlay(Circle().strokeBorder(LinearGradient(colors: [.white.opacity(0.35), .clear],
                                                                          startPoint: .top, endPoint: .bottom), lineWidth: 1.5)
                                        .blur(radius: 1.5))
                            .frame(width: r * 2, height: r * 2)
                            .position(x: w * (0.42 + 0.07 * sin(t / 5.3)) + r, y: h * (-0.35 + 0.08 * cos(t / 6.9)) + r * 0.15)
                            .blur(radius: 2)
                    }
                    Grain()
                }
            }
        }
    }

    private static func hex(_ v: UInt32) -> Color { Color(uiColor: UIColor(hex: v)) }
}

/// Film grain: a tile of random specks, light and dark, laid over the colour.
private struct Grain: View {
    var body: some View {
        Image(decorative: Self.tile, scale: 2)
            .resizable(resizingMode: .tile)
            .blendMode(.overlay)
            .opacity(0.55)
            .allowsHitTesting(false)
    }

    private static let tile: CGImage = {
        let n = 128
        var g = SystemRandomNumberGenerator()
        var pixels = [UInt8](repeating: 0, count: n * n * 2)  // grey, alpha
        for i in 0..<(n * n) {  // premultiplied: the grey no more than the alpha
            let alpha = UInt8.random(in: 40...110, using: &g)
            pixels[i * 2] = UInt8.random(in: 0...alpha, using: &g)
            pixels[i * 2 + 1] = alpha
        }
        return pixels.withUnsafeMutableBytes { bytes in
            CGContext(data: bytes.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 2,
                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                .makeImage()!
        }
    }()
}
