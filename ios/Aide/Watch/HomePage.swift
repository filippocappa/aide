import SwiftUI

/// Where the Watch app opens: the chat with Aide first, then a tile per section with what matters of it now, so a
/// glance is often enough. Talk is in the chat, one tap in.
struct HomePage: View {
    @EnvironmentObject private var store: WatchStore
    let open: (WatchPage) -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 5) {
                ChatCard { open(.chat) }
                LazyVGrid(columns: [GridItem(spacing: 5), GridItem()], spacing: 5) {
                    TimelineView(.everyMinute) { context in calendar(now: context.date) }
                    reminders
                    habits
                    limits
                }
                if let error = store.error {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .toolbar(.hidden, for: .navigationBar) // no title row: it all fits without scrolling
    }

    private func calendar(now: Date) -> some View {
        let next = store.upcoming.first
        let value = switch next?.startDate {
        case let start? where start <= now: "Now"
        case let start?: start.formatted(date: .omitted, time: .shortened)
        case nil: store.today == nil ? "–" : "Free"
        }
        return Tile(name: "Calendar", icon: "calendar", value: value,
                    detail: next?.title ?? (store.today == nil ? " " : "Nothing else today")) { open(.calendar) }
    }

    private var reminders: some View {
        let left = store.reminders.filter { !store.ticked.contains($0.id) }
        return Tile(name: "Reminders", icon: "checklist", value: store.today == nil ? "–" : "\(left.count)",
                    detail: left.first?.title ?? (store.today == nil ? " " : "None today"),
                    late: left.contains(where: \.overdue)) { open(.reminders) }
    }

    private var habits: some View {
        let all = store.habits.filter { !$0.isLimit }
        return Tile(name: "Habits", icon: "repeat", value: all.isEmpty ? "–" : "\(all.filter(\.doneToday).count)/\(all.count)",
                    detail: store.today == nil ? " " : all.isEmpty ? "None yet" : "Done today") { open(.habits) }
    }

    private var limits: some View {
        let first = store.habits.first(where: \.isLimit)
        let count = first.map(store.count(of:)) ?? 0, most = first?.cadence.max ?? 1
        return Tile(name: "Limits", icon: "gauge.with.needle", value: first == nil ? "–" : "\(count)/\(most)",
                    detail: first?.name ?? (store.today == nil ? " " : "None yet"), late: count > most) { open(.limits) }
    }
}

/// The chat: its last line, or what Aide is doing right now.
private struct ChatCard: View {
    @EnvironmentObject private var store: WatchStore
    let open: () -> Void
    @ScaledMetric(relativeTo: .caption2) private var lineSize: CGFloat = 12.5

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Image("Pebble")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 16, height: 16)
                        .foregroundStyle(Color.accentColor)
                    Text("Aide")
                        .font(.headline)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                if let turn = store.turn {
                    HStack(spacing: 6) {
                        TypingDots()
                        Text(turn.label)
                            .font(.system(size: lineSize))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else {
                    Text(store.chatLoading ? "The last thing said in the chat, on two lines" : last)
                        .font(.system(size: lineSize))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .placeholder(store.chatLoading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 11)
            .padding(.vertical, 8)
            .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens the chat")
    }

    /// The last message on one or two lines, without its markdown.
    private var last: String {
        guard let line = store.messages.last else { return "Ask Aide anything" }
        let text = String(Bubble.markdown(line.text).characters).replacingOccurrences(of: "\n", with: " ")
        return line.mine ? "You: \(text)" : text
    }
}

/// A section: its name, the one number that matters, and what it's about; a placeholder of both until they're read.
private struct Tile: View {
    @EnvironmentObject private var store: WatchStore
    let name: String
    let icon: String
    let value: String
    let detail: String
    var late = false
    let open: () -> Void
    @ScaledMetric(relativeTo: .caption2) private var nameSize: CGFloat = 12

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    Image(systemName: icon)
                        .imageScale(.small)
                        .foregroundStyle(Color.accentColor)
                    Text(name)
                        .foregroundStyle(.secondary)
                }
                .font(.system(size: nameSize, weight: .medium)) // "Reminders" fits, in the same size as the others
                .lineLimit(1)
                Text(store.dayLoading ? "0/00" : value)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(late ? .orange : .primary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .placeholder(store.dayLoading)
                Text(store.dayLoading ? "What it is" : detail)
                    .font(.system(size: nameSize))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .placeholder(store.dayLoading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}
