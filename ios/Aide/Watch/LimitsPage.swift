import SwiftUI

/// The limit habits ("at most 5 a day"): today's count between a − and a +, changed at once and sent when the taps
/// stop, so five in a row are one.
struct LimitsPage: View {
    @EnvironmentObject private var store: WatchStore

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                if let error = store.error {
                    Text(error)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                let limits = store.habits.filter(\.isLimit)
                ForEach(limits) { LimitCard(habit: $0) }
                if store.dayLoading {
                    PlaceholderBlock(height: 116)
                } else if limits.isEmpty, store.today != nil {
                    Text("No limits yet. Ask Aide to set one.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Limits")
    }
}

private struct LimitCard: View {
    @EnvironmentObject private var store: WatchStore
    let habit: Habit

    var body: some View {
        let count = store.count(of: habit), most = habit.cadence.max ?? 1
        VStack(spacing: 4) {
            Text(habit.name)
                .font(.headline)
            HStack {
                step("minus", "One less", -1)
                    .disabled(count == 0)
                Text("\(count)")
                    .font(.system(size: 44, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(count > most ? .orange : .primary)
                    .contentTransition(.numericText(value: Double(count)))
                    .animation(.snappy, value: count)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                    .frame(maxWidth: .infinity)
                step("plus", "One more", 1)
            }
            Text(count > most ? "\(count - most) over today's \(most)" : "of \(most) today")
                .font(.caption2)
                .foregroundStyle(count > most ? .orange : .secondary)
        }
        .padding(10)
        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func step(_ icon: String, _ label: String, _ add: Int) -> some View {
        Button { store.count(habit, add: add) } label: {
            Image(systemName: icon)
                .font(.title3.weight(.semibold))
                .frame(width: 48, height: 48)
                .background(Color.white.opacity(0.16), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(label) \(habit.name)")
    }
}
