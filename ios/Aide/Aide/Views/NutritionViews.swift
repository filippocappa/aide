import SwiftUI

/// What to eat and how the day went (docs/API.md, "Targets and the day score"): the card on top of the Food tab,
/// the day's page behind it, and the targets page (also in Settings) where Coach can propose them.

/// Nutri-Score's own colours, a to e.
enum Grade {
    static let all = ["a", "b", "c", "d", "e"]

    static func color(_ grade: String) -> Color {
        switch grade {
        case "a": Color(red: 0.01, green: 0.51, blue: 0.25)
        case "b": Color(red: 0.52, green: 0.73, blue: 0.18)
        case "c": Color(red: 0.92, green: 0.72, blue: 0.0)
        case "d": Color(red: 0.93, green: 0.51, blue: 0.0)
        default: Color(red: 0.90, green: 0.24, blue: 0.07)
        }
    }

    /// Green from 80, the agent's colour from 60, orange below.
    static func scoreColor(_ score: Int, tint: Color) -> Color {
        score >= 80 ? color("a") : score >= 60 ? tint : .orange
    }
}

/// A quality number (0–100) on a small pill in its colour: green from 80, yellow from 60, orange from 40, red under.
struct QualityBadge: View {
    let score: Int

    var body: some View {
        Text("\(score)")
            .font(.caption.weight(.bold)).monospacedDigit()
            .foregroundStyle(color)
            .frame(minWidth: 30)
            .padding(.vertical, 3)
            .background(color.opacity(0.16), in: Capsule())
            .accessibilityLabel("Quality \(score) of 100")
    }

    private var color: Color {
        score >= 80 ? Grade.color("b") : score >= 60 ? Grade.color("c") : score >= 40 ? Grade.color("d") : Grade.color("e")
    }
}

/// The day's score in a ring.
struct ScoreRing: View {
    let score: Int?
    let tint: Color
    var size: CGFloat = 64

    var body: some View {
        ZStack {
            Circle().stroke(tint.opacity(0.15), lineWidth: size * 0.12)
            if let score {
                Circle()
                    .trim(from: 0, to: Double(score) / 100)
                    .stroke(Grade.scoreColor(score, tint: tint), style: StrokeStyle(lineWidth: size * 0.12, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            Text(score.map(String.init) ?? "–")
                .font(.system(size: size * 0.34, weight: .bold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
        }
        .frame(width: size, height: size)
        .animation(.spring(response: 0.5, dampingFraction: 0.85), value: score)
    }
}

/// On top of the Food tab: the day's score, what's left to eat and what a workout added. Taps open the day's page.
struct DayScoreCard: View {
    let day: FoodDay
    let isToday: Bool
    let tint: Color

    var body: some View {
        HStack(spacing: 14) {
            ScoreRing(score: day.score?.score, tint: tint)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.subheadline.weight(.semibold))
                if let left = leftLine {
                    Text(left).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                }
                if day.goals.calories != nil, let bonus = Self.bonusLine(day.bonus) { // without targets it adds to nothing
                    Label(bonus, systemImage: "figure.run")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(tint)
                }
                if let hint = day.score?.hint {
                    Text(hint).font(.footnote.weight(.medium)).foregroundStyle(.orange)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var title: String {
        guard let score = day.score else {
            if !day.meals.isEmpty { return "No score yet" } // eaten, but logged without its foods
            return isToday ? "Log a meal for today's score" : "Nothing logged"
        }
        let word = score.score >= 80 ? "Good day" : score.score >= 60 ? "Not bad" : "Could be better"
        return score.final ? word : "\(word) so far"
    }

    /// "1,240 kcal left · P 60 · C 150 · F 30 g", or what's over; without targets, what the score is.
    private var leftLine: String? {
        if day.score == nil, !day.meals.isEmpty { return "These meals were logged without their foods." }
        if let score = day.score, score.numbers == nil { return "Food quality · no targets" }
        if !isToday, let score = day.score {
            return "Numbers \(score.numbers.map(String.init) ?? "–") · quality \(score.quality.map(String.init) ?? "–")"
        }
        guard let kcal = day.left.calories else { return nil }
        var parts = [kcal >= 0 ? "\(kcal.formatted()) kcal left" : "\((-kcal).formatted()) kcal over"]
        let macros = [("P", day.left.proteinG), ("C", day.left.carbsG), ("F", day.left.fatG)]
            .compactMap { name, g in g.map { "\(name) \(max($0, 0))" } }
        if !macros.isEmpty { parts.append(macros.joined(separator: " · ") + " g") }
        return parts.joined(separator: " · ")
    }

    /// "+656 kcal from your run": only workouts the Watch recorded add anything (since 2026-10-30).
    static func bonusLine(_ bonus: FoodBonus) -> String? {
        guard bonus.kcal > 0, !bonus.planned else { return nil }
        let names = bonus.workouts.map { workoutName($0.type) }
        guard let last = names.last else { return "+\(bonus.kcal) kcal from your workouts" }
        let list = names.count == 1 ? last : names.dropLast().joined(separator: ", ") + " and " + last
        return "+\(bonus.kcal) kcal from your \(list)"
    }

    static func workoutName(_ type: String) -> String {
        switch type {
        case "run": "run"
        case "walk": "walk"
        case "hike": "hike"
        case "cycle": "ride"
        case "swim": "swim"
        case "strength": "workout"
        default: type.replacingOccurrences(of: "_", with: " ")
        }
    }
}

/// The day's page: each target against what was eaten, the quality by grade, how the score is made, and the last
/// four weeks.
struct NutritionDayView: View {
    let day: FoodDay
    let tint: Color
    @EnvironmentObject private var env: AppEnvironment
    @State private var weeks: [FoodDaySummary] = []
    @State private var editing = false

    private var date: Date { Wire.day(day.date) ?? Date() }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                scoreCard
                DetailCard(hasTargets ? "Targets" : "Eaten",
                           note: hasTargets ? DayScoreCard.bonusLine(day.bonus).map { $0 + ", mostly as carbs." } : nil) {
                    target("Calories", eaten: day.totals.calories, goal: day.goals.calories, base: day.base.calories, unit: "kcal")
                    Divider().padding(.vertical, 10)
                    target("Protein", eaten: day.totals.proteinG, goal: day.goals.proteinG, base: day.base.proteinG, unit: "g")
                    Divider().padding(.vertical, 10)
                    target("Carbs", eaten: day.totals.carbsG, goal: day.goals.carbsG, base: day.base.carbsG, unit: "g")
                    Divider().padding(.vertical, 10)
                    target("Fat", eaten: day.totals.fatG, goal: day.goals.fatG, base: day.base.fatG, unit: "g")
                }
                if let score = day.score {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Quality").font(.title3.weight(.bold)).padding(.horizontal, 4)
                        if score.parts != nil {
                            QualityPartCard(icon: "leaf.fill", name: "Nutrients", share: 50, score: score.parts?.nutrients,
                                            value: nutrientsValue(score), tint: tint) {
                                Divider().padding(.vertical, 4)
                                ForEach(QualityLine.nutrients(score), id: \.name) { QualityLineRow(line: $0, tint: tint) }
                            }
                            QualityPartCard(icon: "shippingbox.fill", name: "Processing", share: 25,
                                            score: score.parts?.processing,
                                            value: score.processing.map { "\($0.upfPct)% ultra-processed" } ?? "Not enough data",
                                            tint: tint) { EmptyView() }
                        }
                        QualityPartCard(icon: "tag.fill", name: "Food grades", share: score.parts != nil ? 25 : nil,
                                        score: score.parts?.grades, value: gradesValue(score), tint: tint) {
                            GradeBar(grades: score.grades).padding(.top, 4)
                        }
                        Text(qualityNote).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 4)
                    }
                }
                DetailCard("Last 4 weeks") {
                    ScoreStrip(days: weeks, tint: tint)
                }
                Button { editing = true } label: {
                    HStack {
                        Image(systemName: "target").foregroundStyle(tint)
                        Text(hasTargets ? "Targets" : "Set targets").font(.subheadline.weight(.semibold))
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .foregroundStyle(.primary)
                    .card(padding: 14)
                    .contentShape(Rectangle())
                }
                .buttonStyle(CardPress())
                Text("Targets are optional: without them the score is the quality; with them it's 60% how close you came (calories within 10%, carbs and fat within 15%, protein at least the target) and 40% the quality.")
                    .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 4)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 32)
            .pageColumn()
        }
        .background(Theme.grouped)
        .navigationTitle(Calendar.current.isDateInToday(date) ? "Today" : date.formatted(.dateTime.weekday(.wide).day().month(.wide)))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $editing) { NavigationStack { NutritionTargetsView(inSheet: true) } }
        .task {
            let start = Calendar.current.date(byAdding: .day, value: -27, to: date) ?? date
            weeks = (try? await env.api.foodDays(from: start, to: date)) ?? []
        }
    }

    /// The day's score in a ring, and what it's made of in a line.
    private var scoreCard: some View {
        HStack(spacing: 16) {
            ScoreRing(score: day.score?.score, tint: tint, size: 80)
            VStack(alignment: .leading, spacing: 4) {
                if let score = day.score, score.numbers == nil {
                    Text("Quality \(score.quality.map(String.init) ?? "–")").font(.subheadline.weight(.semibold))
                    Text("No targets, so the score is how good the food was.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if let score = day.score {
                    Text("Numbers \(score.numbers.map(String.init) ?? "–") · Quality \(score.quality.map(String.init) ?? "–")")
                        .font(.subheadline.weight(.semibold))
                    Text(score.final ? "The day's final score." : "So far: only going over costs until the day's done.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else if !day.meals.isEmpty {
                    Text("No score yet").font(.subheadline.weight(.semibold))
                    Text("These meals were logged without their foods, so there's nothing to judge their quality by. Meals Aide logs now have them.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    Text("Nothing logged yet.").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .card()
    }

    /// "3 of 5 on track": the nutrient lines scoring 60 or more, of those with data.
    private func nutrientsValue(_ score: DayScore) -> String {
        let scored = QualityLine.nutrients(score).compactMap(\.score)
        guard !scored.isEmpty else { return "Not enough data" }
        return "\(scored.filter { $0 >= 60 }.count) of \(scored.count) on track"
    }

    /// "Mostly D": the grade with the most calories.
    private func gradesValue(_ score: DayScore) -> String {
        guard let top = score.grades.filter({ $0.value > 0 }).max(by: { $0.value < $1.value }) else { return "No grades yet" }
        return "Mostly \(top.key.uppercased())"
    }

    private var qualityNote: String {
        var note = "Quality comes from the foods in each meal. Nutrients: fibre and fruit & veg count once the day's over, the limits as soon as they're passed. Processing: the share of calories from ultra-processed foods (NOVA 4), full marks at 10% or less, none from 50%. Food grades: each food's Nutri-Score by calories; a grade rates a food per 100 g, not how much you had."
        if let score = day.score, score.parts?.grades == nil {
            note += " Grades aren't counted today: only \(Int(score.graded * 100))% of the calories have one (it counts from half)."
        }
        return note
    }

    private var hasTargets: Bool {
        [day.goals.calories, day.goals.proteinG, day.goals.carbsG, day.goals.fatG].contains { $0 != nil }
    }

    private func target(_ name: String, eaten: Int, goal: Int?, base: Int?, unit: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(name).font(.subheadline.weight(.semibold))
                Spacer()
                Text(goal.map { "\(eaten.formatted()) / \($0.formatted()) \(unit)" } ?? "\(eaten.formatted()) \(unit)")
                    .font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
            }
            if let goal, goal > 0 {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(tint.opacity(0.15))
                        Capsule().fill(Double(eaten) > Double(goal) * 1.1 && name != "Protein" ? Color.orange : tint)
                            .frame(width: geo.size.width * min(Double(eaten) / Double(goal), 1))
                    }
                }
                .frame(height: 6)
                if let base, base != goal {
                    Text("\(base.formatted()) on a rest day").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// One part of the day's quality as a card, as Recovery's contributors are on Health: an icon, the share, how it
/// stands in a word (orange only when it needs attention), the value and a bar, then what's inside.
struct QualityPartCard<Content: View>: View {
    let icon: String
    let name: String
    /// Of the quality, in percent; nil when it's the whole of it (an older server).
    let share: Int?
    let score: Int?
    let value: String
    let tint: Color
    @ViewBuilder var content: () -> Content

    var body: some View {
        let stand = standing(score)
        let color = stand.warns ? Color.orange : tint
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(color)
                    .frame(width: 28, height: 28)
                    .background(color.opacity(0.15), in: Circle())
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.subheadline.weight(.semibold))
                    if let share { Text("\(share)% of quality").font(.caption2).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 6)
                Text(stand.word).font(.caption.weight(.semibold))
                    .foregroundStyle(stand.warns ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background((stand.warns ? Color.orange : Color.primary).opacity(stand.warns ? 0.14 : 0.07), in: Capsule())
            }
            .accessibilityElement(children: .combine)
            HStack(alignment: .firstTextBaseline) {
                Text(value).font(.title3.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                Spacer(minLength: 8)
                if let score { Text("\(score) / 100").font(.caption).monospacedDigit().foregroundStyle(.secondary) }
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.07))
                    if let score {
                        Capsule().fill(color.gradient).frame(width: max(6, geo.size.width * Double(score) / 100))
                    }
                }
            }
            .frame(height: 6)
            content()
        }
        .card()
    }
}

/// The day's calories by Nutri-Score grade as one bar, A to E, with the kcal of each under it.
struct GradeBar: View {
    let grades: [String: Int]

    var body: some View {
        let total = Grade.all.reduce(0) { $0 + (grades[$1] ?? 0) }
        VStack(spacing: 8) {
            GeometryReader { geo in
                HStack(spacing: 2) {
                    if total == 0 {
                        Capsule().fill(Color.primary.opacity(0.07))
                    } else {
                        let shown = Grade.all.filter { (grades[$0] ?? 0) > 0 }
                        let width = geo.size.width - CGFloat(max(shown.count - 1, 0)) * 2
                        ForEach(shown, id: \.self) { g in
                            Rectangle().fill(Grade.color(g))
                                .frame(width: max(2, width * Double(grades[g] ?? 0) / Double(total)))
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
            .frame(height: 10)
            HStack {
                ForEach(Grade.all, id: \.self) { g in
                    HStack(spacing: 4) {
                        Text(g.uppercased())
                            .font(.caption2.weight(.heavy)).foregroundStyle(.white)
                            .frame(width: 16, height: 16)
                            .background(Grade.color(g), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        Text("\(grades[g] ?? 0)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                    if g != Grade.all.last { Spacer(minLength: 2) }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Grade.all.map { "\($0.uppercased()) \(grades[$0] ?? 0) kcal" }.joined(separator: ", "))
    }
}

/// One of the day's quality points: what it is against its guideline, and a bar (`fill` 0–1, a `mark` at the limit).
struct QualityLine: Hashable {
    let name: String
    let value: String
    var fill: Double = 0
    var mark: Double? = nil
    var score: Int? = nil

    static func nutrients(_ s: DayScore) -> [QualityLine] {
        let n = s.nutrients
        return [
            grams("Fibre", n?.fibre, top: 30),
            grams("Fruit & veg", n?.fruitVeg, top: 400),
            percent("Saturated fat", n?.satFat, top: 20),
            percent("Free sugars", n?.sugars, top: 25),
            grams("Salt", n?.salt, top: 10),
        ]
    }

    static func processing(_ s: DayScore) -> QualityLine {
        guard let p = s.processing else { return QualityLine(name: "Ultra-processed", value: "Not enough data") }
        return QualityLine(name: "Ultra-processed", value: "\(p.upfPct)% of kcal · under 10%",
                           fill: min(Double(p.upfPct) / 50, 1), mark: 0.2, score: p.score)
    }

    /// "22 / 30 g" for what's needed at least, "4.1 / 5 g" for a limit (with its mark), up to `top` on the bar.
    private static func grams(_ name: String, _ n: DayScore.Nutrient?, top: Double) -> QualityLine {
        guard let n, let g = n.g else { return QualityLine(name: name, value: "Not enough data") }
        let of = n.target ?? n.limit ?? top
        return QualityLine(name: name, value: "\(number(g)) / \(number(of)) g",
                           fill: min(g / (n.target ?? top), 1), mark: n.limit.map { $0 / top }, score: n.score)
    }

    private static func percent(_ name: String, _ n: DayScore.Nutrient?, top: Double) -> QualityLine {
        guard let n, let pct = n.pct else { return QualityLine(name: name, value: "Not enough data") }
        let limit = n.limit ?? 10
        return QualityLine(name: name, value: "\(number(pct))% of kcal · under \(number(limit))%",
                           fill: min(pct / top, 1), mark: limit / top, score: n.score)
    }

    static func number(_ x: Double) -> String {
        x.rounded() == x || x >= 100 ? String(Int(x.rounded())) : String(format: "%.1f", x)
    }
}

extension DayScore {
    /// The day's weakest quality point, when it's under 70: "Low on fibre: 14 / 30 g".
    var hint: String? {
        var worst: (Int, String)?
        func consider(_ score: Int?, _ text: @autoclosure () -> String) {
            if let score, score < 70, score < worst?.0 ?? 101 { worst = (score, text()) }
        }
        let n = nutrients
        let num = QualityLine.number
        consider(n?.fibre?.score, "Low on fibre: \(num(n?.fibre?.g ?? 0)) / 30 g")
        consider(n?.fruitVeg?.score, "Low on fruit & veg: \(num(n?.fruitVeg?.g ?? 0)) / 400 g")
        consider(n?.satFat?.score, "Saturated fat at \(num(n?.satFat?.pct ?? 0))% of kcal")
        consider(n?.sugars?.score, "Free sugars at \(num(n?.sugars?.pct ?? 0))% of kcal")
        consider(n?.salt?.score, "Salt at \(num(n?.salt?.g ?? 0)) g")
        consider(processing?.score, "\(processing?.upfPct ?? 0)% of kcal ultra-processed")
        return worst?.1
    }
}

/// A quality line: the name and value, and a bar coloured by its score.
struct QualityLineRow: View {
    let line: QualityLine
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(line.name).font(.subheadline.weight(.semibold))
                Spacer()
                Text(line.value).font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
            }
            if let score = line.score {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(tint.opacity(0.15))
                        Capsule().fill(Grade.scoreColor(score, tint: tint))
                            .frame(width: max(6, geo.size.width * line.fill))
                        if let mark = line.mark {
                            Rectangle().fill(.secondary).frame(width: 2, height: 10)
                                .offset(x: geo.size.width * mark - 1)
                        }
                    }
                }
                .frame(height: 6)
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// The days' scores as small columns, oldest first; a gap where nothing was logged.
struct ScoreStrip: View {
    let days: [FoodDaySummary]
    let tint: Color

    var body: some View {
        let scored = days.compactMap(\.score)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .bottom, spacing: 3) {
                ForEach(days, id: \.date) { d in
                    VStack {
                        Spacer(minLength: 0)
                        if let s = d.score {
                            RoundedRectangle(cornerRadius: 2).fill(Grade.scoreColor(s, tint: tint))
                                .frame(height: max(4, 54 * Double(s) / 100))
                        } else {
                            RoundedRectangle(cornerRadius: 2).fill(tint.opacity(0.12)).frame(height: 4)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .frame(height: 54)
            Text(scored.isEmpty ? "No scores yet."
                 : "Average \(scored.reduce(0, +) / scored.count) over \(scored.count) day\(scored.count == 1 ? "" : "s").")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

/// Settings → Nutrition targets: the targets in big numbers (optional: without them the score is quality alone), the
/// goal in a few words and anything else for Coach, Ask Coach (it may ask a question or two), what Coach gets, and
/// editing them, folded away. The profile comes from Apple Health, with no page of its own.
struct NutritionTargetsView: View {
    var inSheet = false
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var health: HealthService
    @Environment(\.dismiss) private var dismiss

    @State private var loaded: FoodTargets?
    @State private var calories = ""
    @State private var protein = ""
    @State private var carbs = ""
    @State private var fat = ""
    @State private var workouts = WorkoutTargets()
    @State private var profile = FoodProfile()
    @State private var goal = "keep"
    @State private var note = ""
    @State private var proposing = false
    @State private var proposal: TargetsProposal?
    @State private var answers: [String] = []
    /// The numbers before Coach's latest proposal (its last one, else your targets), to show what moved.
    @State private var before: FoodGoals?
    @State private var error: String?
    @State private var saving = false
    @State private var editing = false

    var body: some View {
        Form {
            if loaded == nil, error == nil {
                Section { ProgressView().frame(maxWidth: .infinity) }
            } else {
                Section {
                    TargetsSummary(base: currentBase, workouts: workouts, tint: Theme.accent)
                }
                if let weight = loaded?.weight {
                    Section {
                        NavigationLink { WeightView().macPageBack() } label: { WeightTargetsRow(summary: weight) }
                    } header: {
                        Text("Your weight")
                    } footer: {
                        if weight.isOff { Text("The trend is off your goal: Ask Aide, and it adjusts the targets from it.") }
                    }
                }
                if let proposal {
                    proposalSection(proposal)
                } else {
                    goalSection
                    Section {
                        TextField("A race, how you train, what you're after…", text: $note, axis: .vertical)
                            .lineLimit(2...5)
                    } header: {
                        Text("Anything else for Aide")
                    }
                    Section {
                        PillButton(title: proposing ? "Aide is working it out…" : "Ask Aide",
                                   systemImage: "sparkles", working: proposing) { Task { await propose() } }
                    } footer: {
                        Text("Nothing changes until you tap Use these.")
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }
                Section {
                    DisclosureGroup("Edit", isExpanded: $editing) {
                        NumberField(label: "Calories", unit: "kcal", text: $calories, placeholder: "None")
                        NumberField(label: "Protein", unit: "g", text: $protein, placeholder: "None")
                        NumberField(label: "Carbs", unit: "g", text: $carbs, placeholder: "None")
                        NumberField(label: "Fat", unit: "g", text: $fat, placeholder: "None")
                        Toggle("Add what workouts burn", isOn: $workouts.on)
                    }
                } footer: {
                    if editing { Text("For a rest day. Leave one empty for no target, or all of them for none. Save when you're done.") }
                }
            }
            if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.footnote) }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.grouped)
        .navigationTitle("Nutrition targets")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if inSheet {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            if editing {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await save() } }.disabled(loaded == nil || saving)
                }
            }
        }
        .task { await load() }
    }

    /// The goals, one row each.
    private var goalSection: some View {
        Section("Your goal") {
            ForEach(TargetGoal.all) { g in
                Button {
                    goal = g.id
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: g.icon)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(goal == g.id ? Theme.onAccent : Color.primary)
                            .frame(width: 34, height: 34)
                            .background(goal == g.id ? Theme.accent : Color.secondary.opacity(0.14),
                                        in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(g.title).font(.body.weight(.medium)).foregroundStyle(Color.primary)
                            Text(g.detail).font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if goal == g.id {
                            Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Theme.accent)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(goal == g.id ? .isSelected : [])
            }
        }
    }

    /// Coach's numbers and why, its questions to answer, Use these and Ask again.
    @ViewBuilder private func proposalSection(_ proposal: TargetsProposal) -> some View {
        Section("Aide suggests") {
            ProposalView(proposal: proposal, before: before)
            ForEach(proposal.asks.indices, id: \.self) { i in
                VStack(alignment: .leading, spacing: 6) {
                    Label(proposal.asks[i], systemImage: "questionmark.bubble")
                        .font(.subheadline.weight(.semibold))
                    TextField("Your answer", text: answerBinding(i), axis: .vertical)
                }
                .padding(.vertical, 2)
            }
        }
        Section {
            PillButton(title: "Use these", systemImage: "checkmark", working: saving) { Task { await use(proposal) } }
                .disabled(proposing)
            Button {
                Task { await propose() }
            } label: {
                HStack(spacing: 8) {
                    if proposing { ProgressView() } else { Image(systemName: "arrow.clockwise") }
                    Text(askTitle)
                }
                .font(.body.weight(.medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
            }
            .disabled(proposing || saving)
            Button("Not now") { withAnimation { self.proposal = nil; answers = []; before = nil } }
                .font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity)
        }
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
        .listRowSeparator(.hidden)
    }

    private var askTitle: String {
        guard let proposal else { return "Ask Aide" }
        return answers.contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty } && !proposal.asks.isEmpty
            ? "Answer and ask again" : "Ask again"
    }

    private func answerBinding(_ i: Int) -> Binding<String> {
        Binding(get: { answers.indices.contains(i) ? answers[i] : "" },
                set: { value in
                    while answers.count <= i { answers.append("") }
                    answers[i] = value
                })
    }

    private var currentBase: FoodGoals {
        FoodGoals(calories: Self.number(calories), proteinG: Self.number(protein), carbsG: Self.number(carbs),
                  fatG: Self.number(fat))
    }

    private func load() async {
        guard settings.isConfigured else { error = "Set up the server first."; return }
        do {
            let t = try await env.api.foodTargets()
            loaded = t
            show(t.base)
            workouts = t.workouts
            var p = t.profile
            let h = await health.profile() // Apple Health's latest wins: weight changes
            p.weightKg = h.weightKg ?? p.weightKg
            p.heightCm = h.heightCm ?? p.heightCm
            p.age = h.age ?? p.age
            p.sex = h.sex ?? p.sex
            profile = p
            goal = TargetGoal.all.contains { $0.id == p.goal } ? p.goal ?? "keep" : "keep"
            note = p.note ?? ""
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func show(_ base: FoodGoals) {
        calories = base.calories.map(String.init) ?? ""
        protein = base.proteinG.map(String.init) ?? ""
        carbs = base.carbsG.map(String.init) ?? ""
        fat = base.fatG.map(String.init) ?? ""
    }

    private var targets: FoodTargets {
        var p = profile
        p.goal = goal
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        p.note = trimmed.isEmpty ? nil : trimmed
        return FoodTargets(base: currentBase, workouts: workouts, profile: p)
    }

    /// Saves the profile (Apple Health's, the goal and the note) first, so Coach proposes from it; sends the answers
    /// to its last questions.
    private func propose() async {
        proposing = true
        error = nil
        defer { proposing = false }
        do {
            var current = targets
            if let loaded { current.base = loaded.base; current.workouts = loaded.workouts } // only the profile
            current.coach = nil
            let coach = loaded?.coach
            loaded = try await env.api.saveFoodTargets(current)
            loaded?.coach = loaded?.coach ?? coach
            let asked = proposal?.asks ?? []
            let given = asked.indices.compactMap { i -> TargetsAnswers.Answer? in
                let a = answers.indices.contains(i) ? answers[i].trimmingCharacters(in: .whitespacesAndNewlines) : ""
                return a.isEmpty ? nil : TargetsAnswers.Answer(question: asked[i], answer: a)
            }
            let was = proposal?.base ?? loaded?.base
            let got = try await env.api.proposeFoodTargets(answers: given)
            withAnimation {
                before = was
                proposal = got
                answers = []
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Takes Coach's numbers and saves them.
    private func use(_ p: TargetsProposal) async {
        show(p.base)
        workouts = WorkoutTargets(on: true, share: p.workouts.share, carbsPct: p.workouts.carbsPct)
        await save()
        if error == nil { withAnimation { proposal = nil } }
    }

    private func save() async {
        saving = true
        defer { saving = false }
        do {
            var current = targets
            current.coach = nil
            let coach = loaded?.coach
            loaded = try await env.api.saveFoodTargets(current)
            loaded?.coach = loaded?.coach ?? coach
            error = nil
            withAnimation { editing = false }
            if inSheet { dismiss() }
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Empty, zero or not a number: none.
    private static func number(_ text: String) -> Int? {
        Int(text.trimmingCharacters(in: .whitespaces)).flatMap { $0 > 0 ? $0 : nil }
    }
}

/// The goals Coach proposes for (`profile.goal`).
struct TargetGoal: Identifiable {
    let id: String
    let title: String
    let detail: String
    let icon: String

    static let all = [
        TargetGoal(id: "perform", title: "Fuel my training", detail: "Enough carbs for your runs and recovery, weight steady",
                   icon: "figure.run"),
        TargetGoal(id: "keep", title: "Stay as I am", detail: "Eat what you burn", icon: "equal"),
        TargetGoal(id: "lose", title: "Lose weight", detail: "A small deficit, 300–500 kcal a day", icon: "arrow.down.right"),
        TargetGoal(id: "gain", title: "Build muscle", detail: "A small surplus, protein high", icon: "dumbbell.fill"),
    ]
}

/// A full-width capsule in the accent colour with dark text, like Log a meal; a spinner while `working`.
struct PillButton: View {
    let title: String
    let systemImage: String
    var working = false
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if working { ProgressView().tint(Theme.onAccent) } else { Image(systemName: systemImage) }
                Text(title)
            }
            .font(.body.weight(.semibold))
            .foregroundStyle(Theme.onAccent)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(Theme.accent.opacity(isEnabled ? 1 : 0.5), in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(working)
    }
}

/// The day's targets in big numbers: calories, then protein, carbs and fat; what a workout day adds under them.
struct TargetsSummary: View {
    let base: FoodGoals
    let workouts: WorkoutTargets
    let tint: Color
    /// The numbers these replace: each one that moved says what it was.
    var before: FoodGoals? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let kcal = base.calories {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(kcal.formatted()).font(.system(size: 40, weight: .bold, design: .rounded)).monospacedDigit()
                    Text("kcal a day").font(.subheadline).foregroundStyle(.secondary)
                    if let old = was(kcal, before?.calories) {
                        Text("was \(old.formatted())").font(.subheadline.weight(.medium)).foregroundStyle(tint)
                            .padding(.leading, 4)
                    }
                }
            } else {
                Text("No targets").font(.title3.weight(.semibold))
                Text("They're optional. Without them your day's score is the quality of what you eat; with them it's also how close you came. Ask Aide to work them out from your Apple Health.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if base.proteinG != nil || base.carbsG != nil || base.fatG != nil {
                HStack(spacing: 10) {
                    macro("Protein", base.proteinG, was: was(base.proteinG, before?.proteinG))
                    macro("Carbs", base.carbsG, was: was(base.carbsG, before?.carbsG))
                    macro("Fat", base.fatG, was: was(base.fatG, before?.fatG))
                }
            }
            if base.calories != nil {
                Label(Self.workoutLine(workouts), systemImage: "figure.run")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
    }

    private func macro(_ name: String, _ grams: Int?, was old: Int?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(grams.map { "\($0) g" } ?? "–").font(.headline).monospacedDigit()
            if let old {
                Text("\(name) · was \(old)").font(.caption).foregroundStyle(tint)
            } else {
                Text(name).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// The old number, when there was one and it moved.
    private func was(_ now: Int?, _ old: Int?) -> Int? {
        guard let now, let old, old != now else { return nil }
        return old
    }

    /// "Workout days add what the Watch says you burned, mostly as carbs."
    static func workoutLine(_ w: WorkoutTargets) -> String {
        guard w.on, w.share > 0 else { return "Workout days are the same as rest days." }
        let pct = Int((w.share * 100).rounded())
        let how = w.carbsPct >= 60 ? "mostly as carbs" : "as carbs and fat"
        return pct == 100 ? "Workout days add what the Watch says you burned, \(how)."
                          : "Workout days add \(pct)% of what the Watch says you burned, \(how)."
    }
}

/// Coach's proposal: the numbers, what a workout adds, and why.
private struct ProposalView: View {
    let proposal: TargetsProposal
    let before: FoodGoals?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TargetsSummary(base: proposal.base, workouts: proposal.workouts, tint: Theme.accent, before: before)
            if let before, before == proposal.base {
                Label("Same numbers as before", systemImage: "equal.circle").font(.footnote.weight(.semibold))
            }
            if !proposal.why.isEmpty {
                Text(proposal.why).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

/// The targets on the Food page itself (#94): the numbers, Edit to change them right here, and Aide's way to work
/// them out from a goal (`NutritionTargetsView`, pushed). `changed` runs after a save, so the day's score catches up.
struct FoodTargetsCard: View {
    let tint: Color
    var changed: () async -> Void = {}

    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var settings: AppSettings

    @State private var loaded: FoodTargets?
    @State private var editing = false
    @State private var calories = ""
    @State private var protein = ""
    @State private var carbs = ""
    @State private var fat = ""
    @State private var workouts = WorkoutTargets()
    @State private var saving = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text("Targets").font(.headline)
                Spacer()
                if loaded != nil {
                    Button(editing ? "Cancel" : "Edit") { withAnimation { editing ? cancel() : start() } }
                        .font(.subheadline.weight(.semibold))
                        .buttonStyle(.borderless)
                        .tint(Theme.accent)
                        .disabled(saving)
                }
            }
            if let loaded {
                if editing {
                    VStack(spacing: 10) {
                        NumberField(label: "Calories", unit: "kcal", text: $calories, placeholder: "None")
                        Divider()
                        NumberField(label: "Protein", unit: "g", text: $protein, placeholder: "None")
                        Divider()
                        NumberField(label: "Carbs", unit: "g", text: $carbs, placeholder: "None")
                        Divider()
                        NumberField(label: "Fat", unit: "g", text: $fat, placeholder: "None")
                        Divider()
                        Toggle("Add what workouts burn", isOn: $workouts.on)
                    }
                    Text("For a rest day. Leave one empty for no target, or all of them for none.")
                        .font(.footnote).foregroundStyle(.secondary)
                    PillButton(title: saving ? "Saving…" : "Save", systemImage: "checkmark", working: saving) {
                        Task { await save() }
                    }
                } else {
                    TargetsSummary(base: loaded.base, workouts: loaded.workouts, tint: tint)
                }
            } else if error == nil {
                ProgressView().frame(maxWidth: .infinity)
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.footnote)
            }
            if !editing {
                Divider()
                NavigationLink {
                    NutritionTargetsView()
                        .macPageBack()
                        .onDisappear { Task { await load(); await changed() } }
                } label: {
                    HStack {
                        Label("Work them out with Aide", systemImage: "sparkles")
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption.weight(.bold)).foregroundStyle(.tertiary)
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!settings.isConfigured)
            }
        }
        .card()
        .task { if loaded == nil { await load() } }
    }

    private func load() async {
        guard settings.isConfigured else { error = "Set up the server first."; return }
        do {
            loaded = try await env.api.foodTargets()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func start() {
        guard let base = loaded?.base else { return }
        calories = base.calories.map(String.init) ?? ""
        protein = base.proteinG.map(String.init) ?? ""
        carbs = base.carbsG.map(String.init) ?? ""
        fat = base.fatG.map(String.init) ?? ""
        workouts = loaded?.workouts ?? WorkoutTargets()
        error = nil
        editing = true
    }

    private func cancel() {
        editing = false
        error = nil
    }

    /// Only the numbers and workouts change; the profile goes back as it was.
    private func save() async {
        guard let loaded else { return }
        saving = true
        defer { saving = false }
        let base = FoodGoals(calories: Self.number(calories), proteinG: Self.number(protein),
                             carbsG: Self.number(carbs), fatG: Self.number(fat))
        do {
            var saved = try await env.api.saveFoodTargets(FoodTargets(base: base, workouts: workouts,
                                                                      profile: loaded.profile))
            saved.coach = saved.coach ?? loaded.coach
            saved.weight = saved.weight ?? loaded.weight
            withAnimation {
                self.loaded = saved
                editing = false
            }
            error = nil
            await changed()
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Empty, zero or not a number: none.
    private static func number(_ text: String) -> Int? {
        Int(text.trimmingCharacters(in: .whitespaces)).flatMap { $0 > 0 ? $0 : nil }
    }
}
