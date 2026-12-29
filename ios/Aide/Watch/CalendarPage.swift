import SwiftUI

/// Two weeks along the top, a dot under the days with something on, and the chosen day's events in their calendars'
/// colours. Today opens first; what's over is one dimmed line, what's on now stands out.
struct CalendarPage: View {
    @EnvironmentObject private var store: WatchStore
    @State private var day = Calendar.current.startOfDay(for: Date())

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                DayStrip(day: $day)
                Text(title)
                    .font(.headline)
                if let events = store.events(on: day) {
                    if events.isEmpty {
                        Text("Nothing on.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    TimelineView(.everyMinute) { context in
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(events) { event in
                                if event.isOver(at: context.date) {
                                    PastRow(event: event)
                                } else {
                                    EventRow(event: event, now: context.date)
                                }
                            }
                        }
                    }
                } else if store.error == nil {
                    PlaceholderBlock(height: 44)
                    PlaceholderBlock(height: 44)
                }
                if let error = store.error {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
        }
        .navigationTitle("Calendar")
        .task { await store.loadEvents() }
    }

    private var title: String {
        if Calendar.current.isDateInToday(day) { return "Today" }
        if Calendar.current.isDateInTomorrow(day) { return "Tomorrow" }
        return day.formatted(.dateTime.weekday(.wide).day().month(.abbreviated))
    }
}

/// The days, today first: a tap shows one.
private struct DayStrip: View {
    @EnvironmentObject private var store: WatchStore
    @Binding var day: Date

    var body: some View {
        let today = Calendar.current.startOfDay(for: Date())
        ScrollView(.horizontal) {
            HStack(spacing: 2) {
                ForEach(0..<WatchStore.daysShown, id: \.self) { i in
                    if let date = Calendar.current.date(byAdding: .day, value: i, to: today) {
                        cell(date)
                    }
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private func cell(_ date: Date) -> some View {
        let chosen = date == day
        let busy = !(store.events(on: date) ?? []).isEmpty
        return Button { day = date } label: {
            VStack(spacing: 1) {
                Text(date.formatted(.dateTime.weekday(.narrow)))
                    .font(.system(size: 11))
                    .foregroundStyle(chosen ? .black.opacity(0.6) : .secondary)
                Text(date.formatted(.dateTime.day()))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(chosen ? .black : .primary)
                Circle()
                    .fill(chosen ? Color.black.opacity(0.6) : Color.accentColor)
                    .frame(width: 4, height: 4)
                    .opacity(busy ? 1 : 0)
            }
            .frame(width: 29, height: 44)
            .background(chosen ? Color.accentColor : .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(date.formatted(.dateTime.weekday(.wide).day().month(.wide)))
        .accessibilityValue(busy ? "Has events" : "Nothing on")
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// One event: when, what and where, beside its calendar's colour.
private struct EventRow: View {
    let event: CalendarEvent
    let now: Date

    var body: some View {
        let color = Color(calendar: event.color)
        HStack(alignment: .top, spacing: 7) {
            Capsule()
                .fill(color)
                .frame(width: 4)
            VStack(alignment: .leading, spacing: 1) {
                if !event.allDay {
                    Text(isOn ? "Now · \(event.timeText)" : event.timeText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(isOn ? AnyShapeStyle(color) : AnyShapeStyle(.secondary))
                }
                Text(event.title)
                    .font(.footnote.weight(.semibold))
                    .lineLimit(2)
                if let place = event.location, !place.isEmpty {
                    Text(place)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(8)
        .background(color.opacity(isOn ? 0.35 : 0.16), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private var isOn: Bool { !event.allDay && !event.isOver(at: now) && (event.startDate ?? .distantFuture) <= now }
}

/// One that's over: its time and name on a line, so what's left of the day is what shows.
private struct PastRow: View {
    let event: CalendarEvent

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(Color(calendar: event.color))
                .frame(width: 5, height: 5)
            Text(event.startDate?.formatted(date: .omitted, time: .shortened) ?? "")
                .monospacedDigit()
            Text(event.title)
                .lineLimit(1)
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .padding(.leading, 8)
        .accessibilityElement(children: .combine)
    }
}

private extension CalendarEvent {
    func isOver(at now: Date) -> Bool { !allDay && (endDate ?? startDate ?? .distantFuture) <= now }
}

private extension Color {
    /// iCloud's `#RRGGBB`, as it is on the phone; the accent when there's none.
    init(calendar hex: String?) {
        guard let digits = hex?.drop(while: { $0 == "#" }).prefix(6), digits.count == 6,
              let value = UInt32(digits, radix: 16) else { self = .accentColor; return }
        self.init(red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }
}
