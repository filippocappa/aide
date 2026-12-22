import SwiftUI

/// The next event, what's left of today, and the reminders due with their tick boxes.
struct TodayPage: View {
    @EnvironmentObject private var store: WatchStore

    var body: some View {
        List {
            let upcoming = store.upcoming
            if let next = upcoming.first {
                Section {
                    NextEventRow(event: next)
                }
            }
            if upcoming.count > 1 {
                Section("Later") {
                    ForEach(upcoming.dropFirst()) { event in
                        EventRow(event: event)
                    }
                }
            }
            if !store.allDay.isEmpty {
                Section("All day") {
                    ForEach(store.allDay) { event in
                        Text(event.title).font(.footnote)
                    }
                }
            }
            if !store.reminders.isEmpty {
                Section("Reminders") {
                    ForEach(store.reminders) { reminder in
                        ReminderRow(reminder: reminder, ticked: store.ticked.contains(reminder.id)) {
                            Task { await store.tick(reminder) }
                        }
                    }
                }
            }
            if store.today != nil, upcoming.isEmpty, store.reminders.isEmpty {
                Text("Nothing else today.")
                    .foregroundStyle(.secondary)
            }
            if store.today == nil, store.loading {
                ProgressView()
            }
            if let error = store.error {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Today")
        .refreshable { await store.refresh() }
    }
}

/// The event on now or coming next, in large: when, how long until, where.
struct NextEventRow: View {
    let event: CalendarEvent

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let start = event.startDate {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(Self.until(start, end: event.endDate, now: context.date))
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                }
            }
            Text(event.title)
                .font(.headline)
                .lineLimit(3)
            Text(event.timeText)
                .font(.footnote)
                .foregroundStyle(.secondary)
            if let place = event.location, !place.isEmpty {
                Label(place, systemImage: "mappin")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }

    /// "Now, until 15:00", "In 25 min", "At 18:30".
    static func until(_ start: Date, end: Date?, now: Date) -> String {
        if start <= now {
            guard let end else { return "Now" }
            return "Now, until \(end.formatted(date: .omitted, time: .shortened))"
        }
        let minutes = Int(start.timeIntervalSince(now) / 60)
        if minutes < 1 { return "Starting" }
        if minutes < 60 { return "In \(minutes) min" }
        if minutes < 180 { return "In \(minutes / 60) h \(minutes % 60) min" }
        return "At \(start.formatted(date: .omitted, time: .shortened))"
    }
}

struct EventRow: View {
    let event: CalendarEvent

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(event.title)
                .font(.footnote)
                .lineLimit(2)
            Text(event.timeText)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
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
