import SwiftUI

/// Under Meals (2026-12-29): the chosen day's week in kinds of food, what's missing and what comes too often. A tap
/// opens every group with its days. It loads its own week from `GET /v1/food/groups`.
struct FoodGroupsCard: View {
    let day: Date
    let tint: Color
    /// Bumped by the page whenever its day reloads (a meal logged, fixed or deleted).
    let reload: Int

    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var settings: AppSettings
    @State private var groups: FoodGroups?
    /// An older server without them.
    @State private var none = false

    private var span: FoodGroupSpan { FoodGroupSpan(week: day, weeks: 1) }

    var body: some View {
        if !none {
            NavigationLink { FoodGroupsView(day: day, tint: tint).macPageBack() } label: {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("Food groups").font(.subheadline.weight(.semibold))
                            Spacer(minLength: 8)
                            if let groups, groups.logged > 0 {
                                Text("\(groups.logged) day\(groups.logged == 1 ? "" : "s") logged")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        lines
                    }
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary).padding(.top, 3)
                }
                .multilineTextAlignment(.leading)
                .foregroundStyle(.primary)
                .card(padding: 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(CardPress())
            .accessibilityHint("Opens every food group")
            .task(id: "\(Wire.dayString(span.start)) \(reload)") { await load() }
        }
    }

    @ViewBuilder private var lines: some View {
        if let groups {
            if groups.logged == 0 {
                note("Nothing logged this week. The last 4 weeks are inside.")
            } else if groups.low.isEmpty, groups.high.isEmpty {
                note(groups.logged < FoodGroupSpan.enough
                     ? "What's missing shows after \(FoodGroupSpan.enough) days with food logged." : "A good mix this week.")
            } else {
                line("Too little", groups.low)
                line("Too often", groups.high)
            }
        } else {
            note("What you eat, by kind of food")
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary)
    }

    @ViewBuilder private func line(_ title: String, _ groups: [FoodGroup]) -> some View {
        if !groups.isEmpty {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(.orange)
                Text(groups.map { "\($0.emoji) \($0.name)" }.joined(separator: "  ")).font(.footnote)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title): \(groups.map(\.name).joined(separator: ", "))")
        }
    }

    private func load() async {
        guard settings.isConfigured else { return }
        let wanted = span
        do {
            let loaded = try await env.api.foodGroups(from: wanted.start, to: wanted.end)
            guard wanted.start == span.start else { return } // another week was picked meanwhile
            groups = loaded
        } catch APIError.server(let status, _) where status == 404 {
            none = true
        } catch {} // what was there stays
    }
}

/// The days a count covers: whole weeks up to the one with `week`, never past today.
struct FoodGroupSpan {
    /// Days logged before a group is called too little or too often (the server's MIN_LOGGED).
    static let enough = 3
    let start: Date
    let end: Date
    /// The last week's seven days.
    let days: [Date]

    init(week day: Date, weeks: Int, today: Date = FoodCalendar.today) {
        let calendar = Calendar.current
        let first = calendar.dateInterval(of: .weekOfYear, for: day)?.start ?? day
        days = (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: first) }
        start = calendar.date(byAdding: .day, value: -7 * (weeks - 1), to: first) ?? first
        end = max(start, min(days.last ?? first, today))
    }
}

/// Every food group in Apple's four sections, for the week or the last four: the days it was eaten, what's usually
/// advised, and the foods it was.
struct FoodGroupsView: View {
    let day: Date
    let tint: Color

    @EnvironmentObject private var env: AppEnvironment
    @State private var weeks = 1
    @State private var loaded: [Int: FoodGroups] = [:]
    @State private var error: String?

    private var span: FoodGroupSpan { FoodGroupSpan(week: day, weeks: weeks) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Picker("Days", selection: $weeks) {
                    Text("Week").tag(1)
                    Text("4 weeks").tag(4)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text(subtitle).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 4)
                if let groups = loaded[weeks] {
                    ForEach(groups.sections) { section in
                        DetailCard(section.name, padding: 14) {
                            ForEach(Array(section.groups.enumerated()), id: \.element.id) { i, group in
                                if i > 0 { Divider().padding(.vertical, 9) }
                                FoodGroupRow(group: group, days: weeks == 1 ? span.days : nil, tint: tint)
                            }
                        }
                    }
                } else if error == nil {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 60)
                }
                Text("Only what you log counts, and the advice is the usual one for adults. Apple Health's own Nutrition score (Health → Longevity) comes from its questions, which Aide can't answer for you: use the 4 weeks here to answer them.")
                    .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 4)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 32)
            .pageColumn()
        }
        .background(Theme.grouped)
        .navigationTitle("Food groups")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: weeks) { await load() }
    }

    /// "22–28 December · 5 days logged".
    private var subtitle: String {
        let range = (span.start..<max(span.end, span.start.addingTimeInterval(1)))
            .formatted(.interval.day().month(.wide))
        if let error { return error }
        guard let groups = loaded[weeks] else { return range }
        return "\(range) · " + (groups.logged == 0 ? "nothing logged"
                                : "\(groups.logged) day\(groups.logged == 1 ? "" : "s") logged")
    }

    private func load() async {
        let (wanted, count) = (span, weeks)
        error = nil
        do {
            loaded[count] = try await env.api.foodGroups(from: wanted.start, to: wanted.end)
        } catch {
            if !Task.isCancelled, loaded[count] == nil { self.error = error.localizedDescription }
        }
    }
}

/// One group: a dot a day for a week, else how many days a week; orange when it's off what's advised.
private struct FoodGroupRow: View {
    let group: FoodGroup
    /// The week's days, for the dots; nil for a longer span.
    let days: [Date]?
    let tint: Color

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Text(group.emoji).font(.title3).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(group.name).font(.subheadline.weight(.medium))
                if let advised = group.advised {
                    Text("Advised \(advised)").font(.caption).foregroundStyle(group.off ? .orange : .secondary)
                }
                if !group.foods.isEmpty {
                    Text(group.foods.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            if let days {
                HStack(spacing: 4) {
                    ForEach(days, id: \.self) { d in
                        let ate = group.on.contains(Wire.dayString(d))
                        Circle()
                            .fill(ate ? (group.standing == "high" ? Color.orange : tint) : Color.primary.opacity(0.1))
                            .frame(width: 8, height: 8)
                    }
                }
                .padding(.top, 6)
            } else {
                VStack(alignment: .trailing, spacing: 0) {
                    Text(group.perWeek.formatted(.number.precision(.fractionLength(0...1))))
                        .font(.subheadline.weight(.semibold)).monospacedDigit()
                        .foregroundStyle(group.off ? .orange : .primary)
                    Text("days a week").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
    }

    private var label: String {
        let eaten = days == nil
            ? "\(group.perWeek.formatted(.number.precision(.fractionLength(0...1)))) days a week"
            : "\(group.days) day\(group.days == 1 ? "" : "s") this week"
        return [group.name, eaten, group.advised.map { "advised \($0)" }].compactMap { $0 }.joined(separator: ", ")
    }
}
