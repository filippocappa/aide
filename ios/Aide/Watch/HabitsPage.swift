import SwiftUI

/// The habits: a tap ticks a daily or weekly one (and unticks it), a limit habit takes +1 ("another coffee"), and a
/// swipe takes one back.
struct HabitsPage: View {
    @EnvironmentObject private var store: WatchStore

    var body: some View {
        List {
            let counted = store.habits.filter { !$0.isLimit }
            if !counted.isEmpty {
                Section {
                    ForEach(counted) { habit in
                        HabitRow(habit: habit) { Task { await store.check(habit) } }
                    }
                } header: {
                    Text("\(counted.filter(\.doneToday).count) of \(counted.count) done")
                }
            }
            let limits = store.habits.filter(\.isLimit)
            if !limits.isEmpty {
                Section("Limits") {
                    ForEach(limits) { habit in
                        LimitRow(habit: habit) { Task { await store.count(habit, add: 1) } }
                            .swipeActions {
                                if (habit.count ?? 0) > 0 {
                                    Button("−1") { Task { await store.count(habit, add: -1) } }
                                }
                            }
                    }
                }
            }
            if store.habits.isEmpty, !store.loading {
                Text("No habits yet. Ask Aide to start one.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let error = store.error {
                Text(error)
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

struct LimitRow: View {
    let habit: Habit
    let add: () -> Void

    private var count: Int { habit.count ?? 0 }
    private var most: Int { habit.cadence.max ?? 1 }

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(habit.name)
                    .font(.footnote)
                    .lineLimit(2)
                Text("\(count) of \(most) today")
                    .font(.caption2)
                    .foregroundStyle(count > most ? .orange : .secondary)
            }
            Spacer(minLength: 4)
            Button(action: add) {
                Text("+1")
                    .font(.headline)
                    .frame(width: 40, height: 32)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("One more \(habit.name)")
        }
    }
}
