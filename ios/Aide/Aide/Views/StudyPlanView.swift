import SwiftUI

/// A course's study plan (docs/API.md, "Study plans"): what to do each day until the exam, ticked from what was done.
/// Study now follows it. Folded (the Study tab, 2026-12-01: every late and today's item listed was too much), it's
/// the next thing to do and a line for the rest; open, the late days, today and tomorrow, and every day on request.
struct StudyPlanCard: View {
    let plan: StudyPlan
    /// Open from the start (the course page); folded on the Study tab.
    var startsOpen = false
    /// The plan as it is after a change here (nil: deleted).
    var changed: (StudyPlan?) -> Void
    @EnvironmentObject private var env: AppEnvironment
    @State private var open: Bool?
    @State private var all = false
    @State private var busy = false
    @State private var error: String?
    @State private var confirmDelete = false

    private var isOpen: Bool { open ?? startsOpen }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(14)
            ProgressView(value: Double(plan.done), total: Double(max(plan.of, 1)))
                .tint(Theme.study).padding(.horizontal, 14).padding(.bottom, 10)
            if isOpen { days } else { folded }
            if let error { Text(error).font(.footnote).foregroundStyle(.red).padding(14) }
        }
        .card(padding: 0)
        .confirmationDialog("Delete this plan?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete plan", role: .destructive) { act { try await env.api.deleteStudyPlan(plan.id); return nil } }
        } message: {
            Text("What you've done stays done. Study now goes back to the exam plan.")
        }
    }

    // MARK: Folded

    /// The next thing to do, then one line for the rest of today (and what's late), Catch up beside it.
    @ViewBuilder private var folded: some View {
        if let next = plan.items.first(where: { $0.key == plan.next }) {
            row(next, day: next.late ? "Late" : next.day == plan.today ? nil : Self.dayName(next.day, today: plan.today))
        }
        HStack(spacing: 10) {
            Text(rest).font(.footnote).foregroundStyle(plan.late > 0 ? Color.orange : .secondary)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 8)
            if plan.late > 0 {
                Chip(title: "Catch up", systemImage: "arrow.uturn.forward", iconColor: .orange) {
                    act { try await env.api.catchUpPlan(plan.id) }
                }
                .disabled(busy)
            }
        }
        .padding(.horizontal, 14).padding(.top, 4).padding(.bottom, 12)
    }

    /// "11 more today, 6 late · 9 h 30"; with nothing more today, "Then 4 on Wed 9 Dec".
    private var rest: String {
        let now = plan.items.filter { !$0.done && $0.day <= plan.today && $0.key != plan.next }
        if now.isEmpty {
            let ahead = plan.days.first { $0.date > plan.today && !$0.done }
            return ahead.map { day in
                let n = day.items.filter { !$0.done }.count
                let when = Self.day.date(from: day.date)?.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
                return "Then \(n) on \(when ?? day.date)"
            } ?? "Nothing else before the exam"
        }
        let minutes = now.reduce(0) { $0 + $1.minutes }
        var text = "\(now.count) more today"
        if plan.late > 0 { text += ", \(plan.late) late" }
        return text + " · " + PlanTime.text(Double(minutes))
    }

    // MARK: Open

    @ViewBuilder private var days: some View {
        if plan.late > 0 { catchUp }
        ForEach(shown) { day in
            dayHeader(day)
            ForEach(day.items.filter { all || !$0.done || day.date == plan.today }) { item in
                row(item)
            }
        }
        if hidden > 0 || all {
            Button { withAnimation { all.toggle() } } label: {
                Text(all ? "Show less" : "Show all \(plan.days.count) days")
                    .font(.subheadline.weight(.medium)).foregroundStyle(Theme.study)
                    .frame(maxWidth: .infinity).padding(12)
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: Parts

    /// "Plan for the 2nd mid-term" on the course's page; on the Study tab, where several sit together, the course's
    /// name too: "Plan for Macroeconomics", "Plan for Business law: 2nd mid-term".
    private var title: String {
        guard !startsOpen, let name = plan.name, !name.isEmpty else { return "Plan for the \(plan.what)" }
        let course = name.prefix(1).uppercased() + name.dropFirst()
        return plan.what.lowercased() == "exam" ? "Plan for \(course)" : "Plan for \(course): \(plan.what)"
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "list.bullet.clipboard")
                .font(.headline).foregroundStyle(Theme.study)
                .frame(width: 36, height: 36).background(Theme.study.opacity(0.15), in: Circle())
            Button { withAnimation(.snappy) { open = !isOpen; all = false } } label: {
                HStack(alignment: .top, spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.headline).foregroundStyle(.primary)
                        Text(subtitle).font(.subheadline).foregroundStyle(plan.late > 0 ? Color.orange : .secondary)
                    }
                    .multilineTextAlignment(.leading)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.down").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isOpen ? 180 : 0)).padding(.top, 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isOpen ? "Fold the plan" : "Open the plan")
            if busy { ProgressView() }
            Menu {
                if plan.late > 0 {
                    Button { act { try await env.api.catchUpPlan(plan.id) } } label: {
                        Label("Catch up", systemImage: "arrow.uturn.forward")
                    }
                }
                Button { act { try await env.api.makeStudyPlan(course: plan.course) } } label: {
                    Label("Start again from today", systemImage: "arrow.counterclockwise")
                }
                Button(role: .destructive) { confirmDelete = true } label: {
                    Label("Delete plan", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis").font(.body.weight(.semibold)).foregroundStyle(.secondary)
                    .frame(width: 32, height: 32).contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain)
            .disabled(busy)
            .accessibilityLabel("Plan options")
        }
    }

    private var subtitle: String {
        let when = plan.daysLeft == 0 ? "today" : plan.daysLeft == 1 ? "tomorrow" : "in \(plan.daysLeft) days"
        if plan.done == 0, let first = plan.days.first?.date, first > plan.today {
            return "Starts \(Self.dayName(first, today: plan.today)) · \(plan.of) things · exam \(when)"
        }
        var parts = ["\(plan.done) of \(plan.of) done"]
        if plan.late > 0 { parts.append("\(plan.late) late") }
        parts.append("exam \(when)")
        return parts.joined(separator: " · ")
    }

    private var catchUp: some View {
        Button { act { try await env.api.catchUpPlan(plan.id) } } label: {
            HStack(spacing: 10) {
                Image(systemName: "arrow.uturn.forward").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Catch up").font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    Text("Spread what's left to learn over the days left").font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(Color.orange.opacity(0.1))
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPress())
        .disabled(busy)
    }

    /// Late days, today and tomorrow; every day when opened up.
    private var shown: [StudyPlan.Day] {
        if all { return plan.days }
        let tomorrow = plan.days.first { $0.date > plan.today }?.date
        let near = plan.days.filter { day in
            day.date == plan.today || day.date == tomorrow || day.items.contains { $0.late }
        }
        return near.isEmpty ? Array(plan.days.prefix(1)) : near
    }

    private var hidden: Int { plan.days.count - shown.count }

    private func dayHeader(_ day: StudyPlan.Day) -> some View {
        HStack {
            Text(Self.dayName(day.date, today: plan.today)).font(.footnote.weight(.semibold))
                .foregroundStyle(day.date < plan.today && !day.done ? Color.orange : .secondary)
            Spacer()
            Text(day.done ? "Done" : "\(day.minutes) min left").font(.footnote.monospacedDigit())
                .foregroundStyle(day.done ? Theme.study : .secondary)
        }
        .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 4)
    }

    /// `day`: said before the detail, for the folded card's next item when it isn't today's.
    private func row(_ item: StudyPlan.Item, day: String? = nil) -> some View {
        let isNext = item.key == plan.next
        return HStack(spacing: 12) {
            Menu {
                if !item.done { Button("Mark done") { mark(item, true) } }
                if item.done { Button("Mark not done") { mark(item, false) } }
                if item.byHand == true { Button("Go by what I do") { mark(item, nil) } }
            } label: {
                ZStack {
                    Circle().strokeBorder(item.done ? Theme.study : isNext ? Theme.study : Color.secondary.opacity(0.4),
                                          lineWidth: 2)
                        .background(Circle().fill(item.done ? Theme.study : .clear))
                    if item.done {
                        Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(.white)
                    }
                }
                .frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .menuStyle(.button).buttonStyle(.plain)
            .accessibilityLabel(item.done ? "Done" : "Not done")
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title).font(.subheadline.weight(isNext ? .semibold : .regular))
                    .foregroundStyle(item.done ? .secondary : .primary)
                    .strikethrough(item.done, color: .secondary)
                    .multilineTextAlignment(.leading)
                Text((isNext ? "Next · " : "") + (day.map { $0 + " · " } ?? "") + item.detail).font(.footnote)
                    .foregroundStyle(isNext ? Theme.study : .secondary)
                    .multilineTextAlignment(.leading)
            }
            Spacer(minLength: 8)
            Image(systemName: StudyNowView.symbol(item.kind == "learn" ? "lesson" : item.kind))
                .font(.footnote).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    // MARK: Actions

    private func mark(_ item: StudyPlan.Item, _ done: Bool?) {
        act { try await env.api.markPlanItem(plan: plan.id, key: item.key, done: done) }
    }

    private func act(_ work: @escaping () async throws -> StudyPlan?) {
        busy = true
        Task {
            defer { busy = false }
            do {
                let fresh = try await work()
                error = nil
                withAnimation { changed(fresh) }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    static func dayName(_ iso: String, today: String) -> String {
        guard let d = Self.day.date(from: iso), let t = Self.day.date(from: today) else { return iso }
        let n = Calendar.current.dateComponents([.day], from: t, to: d).day ?? 0
        let name = d.formatted(.dateTime.weekday(.wide).day().month(.abbreviated))
        return n == 0 ? "Today · " + name : n == 1 ? "Tomorrow · " + name : name
    }

    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
}

/// On a course page with an exam ahead and no plan: make one in a tap, or tell Professor how.
struct MakeStudyPlanCard: View {
    let course: Int
    var made: (StudyPlan) -> Void
    @EnvironmentObject private var env: AppEnvironment
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "list.bullet.clipboard")
                    .font(.headline).foregroundStyle(Theme.study)
                    .frame(width: 36, height: 36).background(Theme.study.opacity(0.15), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text("Make a study plan").font(.headline)
                    Text("What to do each day until the exam. Study now follows it, and a missed day just moves "
                         + "things along. To lay it out yourself, tell Professor.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            Button {
                busy = true
                Task {
                    defer { busy = false }
                    do { made(try await env.api.makeStudyPlan(course: course)) } catch {
                        self.error = error.localizedDescription
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    if busy { ProgressView().tint(.white) }
                    Text("Make the plan").font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(.white).frame(maxWidth: .infinity).frame(height: 40)
                .background(Theme.study, in: Capsule())
            }
            .buttonStyle(CardPress())
            .disabled(busy)
        }
        .card()
    }
}
