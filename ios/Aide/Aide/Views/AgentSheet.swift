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
                                 icon: "heart.fill", colors: [Color(uiColor: UIColor(hex: 0x6E5A8A)), Color(uiColor: UIColor(hex: 0x9B7FA8))])
                }
                .buttonStyle(.plain)
                HStack(spacing: 12) {
                    NavigationLink {
                        InstructionsPage(agent: agent).macPageBack()
                    } label: {
                        IdentityCard(title: "Instructions", line: "How \(agent.name) is told to work",
                                     icon: "text.alignleft", colors: [Color(uiColor: UIColor(hex: 0x3F5872)), Color(uiColor: UIColor(hex: 0x6F8AA3))])
                    }
                    NavigationLink {
                        MemoryView().macPageBack()
                    } label: {
                        IdentityCard(title: "Memory", line: memoryLine,
                                     icon: "bubble.left.fill", colors: [Color(uiColor: UIColor(hex: 0x6B6420)), Color(uiColor: UIColor(hex: 0xA39A3A))])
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
        case "aide": "Changed by \(agent.name) when you asked"
        case "user": "As you wrote it"
        default: "How \(agent.name) talks to you"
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
        guard let memories else { return "What \(agent.name) remembers" }
        let mine = agent.orchestrator ? memories : memories.filter { $0.agent == nil || $0.agent == agent.id }
        return mine.count == 1 ? "1 thing it remembers" : "\(mine.count) things it remembers"
    }

    private func loadMemories() async {
        async let notes = try? await env.api.memory()
        async let style = try? await env.api.persona()
        (memories, persona) = await (notes, style)
    }
}

/// One of the Identity tab's cards, after Muse's Soul and Memory: a colour, the title, a line, a quote, an icon.
private struct IdentityCard: View {
    let title: String
    let line: String
    var quote: String?
    let icon: String
    let colors: [Color]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased())
                .font(.headline.weight(.heavy))
                .foregroundStyle(.white)
            Text(line)
                .font(.caption2.weight(.medium).monospaced())
                .foregroundStyle(.white.opacity(0.7))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 12)
            HStack(alignment: .bottom) {
                if let quote {
                    Text(quote)
                        .font(.subheadline.italic())
                        .foregroundStyle(.white.opacity(0.9))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 118, alignment: .topLeading)
        .background(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(.white.opacity(0.12), lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}
