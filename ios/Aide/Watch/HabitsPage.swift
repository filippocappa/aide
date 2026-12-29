import SwiftUI

/// The daily and weekly habits: a tap ticks one, another unticks it. The limits have their own page.
struct HabitsPage: View {
    @EnvironmentObject private var store: WatchStore

    var body: some View {
        let habits = store.habits.filter { !$0.isLimit }
        List {
            if let error = store.error {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
            if !habits.isEmpty {
                Section {
                    ForEach(habits) { habit in
                        HabitRow(habit: habit) { Task { await store.check(habit) } }
                    }
                } header: {
                    Text("\(habits.filter(\.doneToday).count) of \(habits.count) done")
                }
            } else if store.dayLoading {
                ForEach(0..<3, id: \.self) { _ in PlaceholderRow() }
            } else if store.today != nil {
                Text("No habits yet. Ask Aide to start one.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Habits")
        .refreshable { await store.refresh() }
    }
}

struct HabitRow: View {
    let habit: Habit
    let check: () -> Void

    var body: some View {
        Button(action: check) {
            HStack(spacing: 8) {
                Image(systemName: habit.doneToday ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(habit.doneToday ? Color.accentColor : .secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(habit.name)
                        .font(.footnote)
                        .lineLimit(2)
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityLabel(habit.name)
        .accessibilityValue(habit.doneToday ? "Done today" : "Not done today")
    }

    /// "5-day streak", or this week's count for a weekly one.
    private var detail: String {
        if habit.isWeekly { return "\(habit.thisWeek) of \(habit.cadence.perWeek ?? 1) this week" }
        if habit.streak > 1 { return "\(habit.streak)-day streak" }
        return habit.minimum.map { "At least: \($0)" } ?? habit.cadenceText
    }
}
