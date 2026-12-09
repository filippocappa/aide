import SwiftUI
import WidgetKit

/// Aide (2026-12-10: only Aide, the team is inside it): the medium one opens the chat or starts talking, the small one
/// and the Lock Screen's start talking (docs/API.md, "Widgets"). The kind stays "Team", so widgets already placed keep
/// working.
struct TeamWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "Team", provider: TeamProvider()) { TeamWidgetView(entry: $0) }
            .configurationDisplayName("Aide")
            .description("Open your chat with Aide, or talk to it.")
            .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular])
    }
}

struct TeamEntry: TimelineEntry {
    let date: Date
    var agents: [Agent] = [.aide]
}

struct TeamProvider: TimelineProvider {
    func placeholder(in context: Context) -> TeamEntry { TeamEntry(date: Date()) }

    func getSnapshot(in context: Context, completion: @escaping (TeamEntry) -> Void) {
        if context.isPreview {
            return provide({ completion($0.entries[0]) }) {
                Timeline(entries: [TeamEntry(date: Date(), agents: WidgetSamples.agents)], policy: .never)
            }
        }
        provide({ completion($0.entries[0]) }) { await timeline() }
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<TeamEntry>) -> Void) {
        provide(completion) { await timeline() }
    }

    /// The team rarely changes: once a day is plenty.
    @MainActor private func timeline() async -> Timeline<TeamEntry> {
        let now = Date()
        return Timeline(entries: [TeamEntry(date: now, agents: await WidgetCache.agents())], policy: .after(now + 86_400))
    }
}

struct TeamWidgetView: View {
    let entry: TeamEntry
    @Environment(\.widgetFamily) private var family

    private var aide: Agent { entry.agents.first(where: \.orchestrator) ?? .aide }

    var body: some View {
        switch family {
        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                PebbleMark(size: 30, figure: aide.figure)
            }
            .widgetURL(URL(string: "aide://voice"))
            .containerBackground(for: .widget) { Color.clear }
        case .systemSmall:
            talk.widgetBackground().widgetURL(URL(string: "aide://voice"))
        default:
            grid.widgetBackground()
        }
    }

    private var talk: some View {
        VStack(spacing: 8) {
            AgentMark(agent: aide, size: 64)
            Label("Talk to \(aide.name)", systemImage: "mic.fill")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Theme.card, in: Capsule())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Aide's Pebble, then Chat (the home chat: `aide://team` opens it now) and Talk.
    private var grid: some View {
        HStack(spacing: 14) {
            AgentMark(agent: aide, size: 72)
            VStack(alignment: .leading, spacing: 8) {
                Text(aide.name).font(.headline)
                HStack(spacing: 6) {
                    pill("Chat", icon: "bubble.left.fill", url: "aide://team")
                    pill("Talk", icon: "mic.fill", url: "aide://voice")
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity)
    }

    private func pill(_ title: String, icon: String, url: String) -> some View {
        Link(destination: URL(string: url)!) {
            Label(title, systemImage: icon)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Theme.card, in: Capsule())
        }
    }
}
