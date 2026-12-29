import SwiftUI

/// Where the Watch app opens: Talk, big and in the middle, the chat's last line under it, then a tile per section
/// with what matters of it now, all on one screen.
struct HomePage: View {
    @EnvironmentObject private var store: WatchStore
    let open: (WatchPage) -> Void
    /// The chat, already listening.
    let talk: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 5) {
                TalkButton(size: 76, busy: store.turn != nil, talk: talk)
                ChatLine { open(.chat) }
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
                    detail: next?.title ?? (store.today == nil ? "" : "from now on")) { open(.calendar) }
    }

    private var reminders: some View {
        let left = store.reminders.filter { !store.ticked.contains($0.id) }
        return Tile(name: "Reminders", icon: "checklist", value: store.today == nil ? "–" : "\(left.count)",
                    detail: left.first?.title ?? (store.today == nil ? "" : "today"), late: left.contains(where: \.overdue)) { open(.reminders) }
    }

    private var habits: some View {
        let all = store.habits.filter { !$0.isLimit }
        return Tile(name: "Habits", icon: "repeat", value: all.isEmpty ? "–" : "\(all.filter(\.doneToday).count)/\(all.count)",
                    detail: all.isEmpty ? "" : "done") { open(.habits) }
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

/// The app's one big button: a tap (or a double tap of thumb and finger) and Aide listens. While Aide is at
/// something it holds the three dots instead.
struct TalkButton: View {
    let size: CGFloat
    let busy: Bool
    let talk: () -> Void

    var body: some View {
        Button(action: talk) {
            ZStack {
                Circle()
                    .fill(busy ? Color.white.opacity(0.14) : Color.accentColor)
                if busy {
                    TypingDots()
                        .scaleEffect(size / 56)
                } else {
                    Image(systemName: "mic.fill")
                        .font(.system(size: size * 0.42, weight: .semibold))
                        .foregroundStyle(.black)
                }
            }
            .frame(width: size, height: size)
            .contentShape(Circle())
        }
        .buttonStyle(PressedIn())
        .doubleTapped()
        .disabled(busy)
        .accessibilityLabel(busy ? "Aide is working" : "Talk to Aide")
    }
}

/// A big round button gives under the finger.
struct PressedIn: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.92 : 1)
            .animation(.spring(duration: 0.2), value: configuration.isPressed)
    }
}

/// The chat's last line, or what Aide is doing right now: a tap opens the chat.
private struct ChatLine: View {
    @EnvironmentObject private var store: WatchStore
    let open: () -> Void
    @ScaledMetric(relativeTo: .caption2) private var lineSize: CGFloat = 12.5

    var body: some View {
        Button(action: open) {
            HStack(spacing: 5) {
                Image(systemName: "bubble.left.fill")
                    .imageScale(.small)
                    .foregroundStyle(Color.accentColor)
                Text(store.turn?.label ?? last)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .contentTransition(.opacity)
            }
            .font(.system(size: lineSize))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity)
            .background(Color.white.opacity(0.12), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens the chat")
    }

    /// The last message on one line, without its markdown.
    private var last: String {
        guard let line = store.messages.last else { return "Chat" }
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
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(value)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(late ? .orange : .primary)
                        .monospacedDigit()
                        .fixedSize()
                    Text(detail)
                        .font(.system(size: nameSize))
                        .foregroundStyle(.secondary)
                }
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
