import SwiftUI

/// Tapping Pebble or its name in a chat (2026-12-09, after Meta's Muse's avatar sheet): Pebble in its frame, the name
/// and whether it can be reached, then four tabs: what it did, what waits for your OK, what's coming up, and who it is
/// (how it's told to work, what it remembers, what it can reach). For Aide it's the whole team's activity; for a
/// specialist, its own. A line tapped opens its chat once the sheet is gone (`open`).
struct AgentSheet: View {
    enum Tab: CaseIterable {
        case activity, waiting, upcoming, identity

        var icon: String {
            switch self {
            case .activity: "list.bullet"
            case .waiting: "checkmark.shield"
            case .upcoming: "clock"
            case .identity: "touchid"
            }
        }

        var title: String {
            switch self {
            case .activity: "Activity"
            case .waiting: "Waiting for you"
            case .upcoming: "Coming up"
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
                HStack(spacing: 12) {
                    NavigationLink {
                        InstructionsPage(agent: agent).macPageBack()
                    } label: {
                        IdentityCard(title: "Instructions", line: "How \(agent.name) is told to work",
                                     icon: "heart.fill", colors: [Color(uiColor: UIColor(hex: 0x6E5A8A)), Color(uiColor: UIColor(hex: 0x9B7FA8))])
                    }
                    NavigationLink {
                        MemoryView().macPageBack()
                    } label: {
                        IdentityCard(title: "Memory", line: memoryLine,
                                     icon: "bubble.left.fill", colors: [Color(uiColor: UIColor(hex: 0x6B6420)), Color(uiColor: UIColor(hex: 0xA39A3A))])
                    }
                }
                .buttonStyle(.plain)
                if !agent.connectors.isEmpty {
                    DetailCard("Can reach",
                               note: "Anything that sends, changes or deletes waits for your OK.", padding: 0) {
                        ForEach(Array(agent.connectors.enumerated()), id: \.element.id) { i, connector in
                            if i > 0 { RowDivider(leading: 52) }
                            ConnectorRow(connector: connector)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 24)
        }
    }

    /// How many notes this agent reads: the shared ones and its own (Aide reads them all).
    private var memoryLine: String {
        guard let memories else { return "What \(agent.name) remembers" }
        let mine = agent.orchestrator ? memories : memories.filter { $0.agent == nil || $0.agent == agent.id }
        return mine.count == 1 ? "1 thing it remembers" : "\(mine.count) things it remembers"
    }

    private func loadMemories() async {
        memories = try? await env.api.memory()
    }
}

/// One of the Identity tab's two cards, after Muse's Soul and Memory: a colour, the title, a line, an icon.
private struct IdentityCard: View {
    let title: String
    let line: String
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
            HStack {
                Spacer()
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
