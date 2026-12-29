import SwiftUI

/// Today's reminders, each with its tick box.
struct RemindersPage: View {
    @EnvironmentObject private var store: WatchStore

    var body: some View {
        List {
            if let error = store.error {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            ForEach(store.reminders) { reminder in
                ReminderRow(reminder: reminder, ticked: store.ticked.contains(reminder.id)) {
                    Task { await store.tick(reminder) }
                }
            }
            if store.dayLoading {
                ForEach(0..<3, id: \.self) { _ in PlaceholderRow() }
            } else if store.reminders.isEmpty, store.today != nil {
                Text("Nothing due today.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Reminders")
        .refreshable { await store.refresh() }
    }
}

struct ReminderRow: View {
    let reminder: Reminder
    let ticked: Bool
    let tick: () -> Void

    var body: some View {
        Button(action: tick) {
            HStack(spacing: 8) {
                Image(systemName: ticked ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(ticked ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(reminder.title)
                        .font(.footnote)
                        .strikethrough(ticked)
                        .lineLimit(3)
                    if let due = reminder.dueDate {
                        Text(Self.due(due, overdue: reminder.overdue))
                            .font(.caption2)
                            .foregroundStyle(reminder.overdue ? .orange : .secondary)
                    }
                }
            }
        }
        .accessibilityLabel(reminder.title)
        .accessibilityValue(ticked ? "Done" : "Not done")
    }

    /// "18:00", or "Yesterday 18:00" for an overdue one.
    static func due(_ date: Date, overdue: Bool) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if Calendar.current.isDateInToday(date) { return time }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday \(time)" }
        return date.formatted(.dateTime.day().month(.abbreviated)) + " " + time
    }
}
