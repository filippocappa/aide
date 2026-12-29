import SwiftUI

/// Where the Watch app opens: the chat with Aide and its microphone, then a tile per section with what matters of it
/// now, so a glance is often enough.
struct HomePage: View {
    @EnvironmentObject private var store: WatchStore
    let open: (WatchPage) -> Void
    /// The chat, already listening.
    let talk: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 5) {
                ChatCard(open: { open(.chat) }, talk: talk)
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
        .toolbar(.hidden, for: .navigationBar) // no title row: the four tiles fit without scrolling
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
                    detail: left.first?.title ?? (store.today == nil ? " " : "None today"), late: left.contains(where: \.overdue)) { open(.reminders) }
    }

    private var habits: some View {
        let all = store.habits.filter { !$0.isLimit }
        return Tile(name: "Habits", icon: "repeat", value: all.isEmpty ? "–" : "\(all.filter(\.doneToday).count)/\(all.count)",
                    detail: all.isEmpty ? " " : "Done today") { open(.habits) }
    }

    @ViewBuilder private var limits: some View {
        let all = store.habits.filter(\.isLimit)
        if let first = all.first {
            let count = store.count(of: first), most = first.cadence.max ?? 1
            Tile(name: "Limits", icon: "gauge.with.needle", value: "\(count)/\(most)", detail: first.name,
                 late: count > most) { open(.limits) }
        }
    }
}

/// The chat's last line, or what Aide is doing right now; the microphone goes straight to listening.
private struct ChatCard: View {
    @EnvironmentObject private var store: WatchStore
    let open: () -> Void
    let talk: () -> Void
    @ScaledMetric(relativeTo: .caption2) private var lineSize: CGFloat = 12.5

    var body: some View {
        HStack(spacing: 6) {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Image("Pebble")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 16, height: 16)
                            .foregroundStyle(Color.accentColor)
                        Text("Aide")
                            .font(.headline)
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
                        Text(last)
                            .font(.system(size: lineSize))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button(action: talk) {
                Image(systemName: "mic.fill")
                    .font(.title3)
                    .foregroundStyle(.black)
                    .frame(width: 44, height: 44)
                    .background(Color.accentColor, in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(store.turn != nil)
            .opacity(store.turn == nil ? 1 : 0.4)
            .accessibilityLabel("Talk to Aide")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    /// The last message on one or two lines, without its markdown.
    private var last: String {
        guard let line = store.messages.last else { return "Ask Aide anything" }
        let text = String(Bubble.markdown(line.text).characters).replacingOccurrences(of: "\n", with: " ")
        return line.mine ? "You: \(text)" : text
    }
}

/// A section: its name, the one number that matters, and what it's about.
private struct Tile: View {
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
                Text(value)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(late ? .orange : .primary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(detail)
                    .font(.system(size: nameSize))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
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
