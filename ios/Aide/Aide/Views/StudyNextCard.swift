import SwiftUI

/// One thing to do on the Study tab, from whichever card said it before (#94): a practice round, Study now's round,
/// the Due today deck, a review session, a piece of today's exam plan.
struct StudyNextItem: Identifiable {
    let id: String
    /// The course's name, over the first item.
    let course: String
    let title: String
    var subtitle: String?
    /// "10 questions · 20 min", "4 of 10 answered".
    let detail: String
    /// Its length, at the end of a Then row.
    var minutes: Int?
    var symbol = "play.fill"
    /// "Start", "Carry on", "Study anyway".
    var action = "Start"
    /// A started round: the first item says Carry on.
    var going = false
    /// A chip under the first item (a course's Mistakes).
    var extra: (title: String, action: () -> Void)?
    /// A focus session on it instead, from a long press.
    var focus: (() -> Void)?
    let start: () -> Void
}

/// The top of the Study tab (#94, 2026-12-20): what to do now, with Start, then a few lines for what comes after.
/// In place of five cards (practice rounds, Study now, Up next, today's plan, Due today), each with its own Start.
struct StudyNextCard: View {
    let items: [StudyNextItem]
    /// The Then rows under the first.
    var then = 4

    var body: some View {
        if let first = items.first {
            VStack(alignment: .leading, spacing: 14) {
                main(first)
                let rest = Array(items.dropFirst().prefix(then))
                if !rest.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("THEN").font(.caption2.weight(.bold)).tracking(0.8).foregroundStyle(.secondary)
                            .padding(.bottom, 4)
                        ForEach(Array(rest.enumerated()), id: \.element.id) { index, item in
                            if index > 0 { Divider().opacity(0.5) }
                            row(item)
                        }
                    }
                }
            }
            .card()
        }
    }

    private func main(_ item: StudyNextItem) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(item.going ? "Carry on" : "Next") · \(item.course)".uppercased())
                        .font(.caption2.weight(.bold)).tracking(0.8).foregroundStyle(Theme.study)
                        .lineLimit(1)
                    Text(item.title).font(.title2.weight(.bold))
                    if let subtitle = item.subtitle {
                        Text(subtitle).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                Button(action: item.start) {
                    Label(item.going ? "Carry on" : item.action, systemImage: item.symbol)
                        .font(.body.weight(.semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 22).frame(height: 46)
                        .background(Theme.study, in: Capsule())
                }
                .buttonStyle(CardPress())
                .keyboardShortcut(.defaultAction)
                .accessibilityLabel("\(item.going ? "Carry on" : item.action): \(item.title)")
            }
            .contextMenu { focusButton(item) }
            // Under both, the card's width: beside Start it broke into a narrow column.
            Text(item.detail).font(.caption).foregroundStyle(.tertiary)
            if item.extra != nil || item.focus != nil {
                HStack(spacing: 8) {
                    if let extra = item.extra { chip(extra.title, symbol: "xmark.circle", action: extra.action) }
                    if let focus = item.focus { chip("Focus", symbol: "timer", action: focus) }
                }
            }
        }
    }

    private func row(_ item: StudyNextItem) -> some View {
        Button(action: item.start) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.subtitle.map { "\(item.title) · \($0)" } ?? item.title)
                        .font(.subheadline.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
                    Text("\(item.course) · \(item.detail)").font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 8)
                if let minutes = item.minutes, minutes > 0 {
                    Text("\(minutes) min").font(.footnote).monospacedDigit().foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { focusButton(item) }
    }

    @ViewBuilder private func focusButton(_ item: StudyNextItem) -> some View {
        if let focus = item.focus {
            Button("Start a focus session", systemImage: "timer", action: focus)
        }
    }

    private func chip(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                .padding(.horizontal, 14).frame(height: 34)
                .background(Theme.chip, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// The coming exams, a line each: which, when, how far off. A tap opens the course.
struct StudyExamsLine: View {
    let exams: [(course: StudyCourse, date: Date, title: String)]
    let open: (StudyCourse) -> Void

    var body: some View {
        if !exams.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(exams.enumerated()), id: \.element.course.id) { index, exam in
                    if index > 0 { Divider().opacity(0.5) }
                    Button { open(exam.course) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "flag.checkered").font(.footnote).foregroundStyle(Theme.study).frame(width: 20)
                            Text(exam.course.title).font(.subheadline.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
                            Text(exam.date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)))
                                .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                            Spacer(minLength: 8)
                            Text(Self.left(exam.date)).font(.footnote.weight(.semibold)).monospacedDigit()
                                .foregroundStyle(StudyDay.days(to: exam.date) < 14 ? Color.orange : .secondary)
                        }
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(exam.title.prefix(1).uppercased() + exam.title.dropFirst()), \(exam.course.title), \(Self.left(exam.date))")
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 4)
            .background(Theme.row, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
    }

    private static func left(_ date: Date) -> String {
        let days = StudyDay.days(to: date)
        return days == 0 ? "today" : days == 1 ? "tomorrow" : "in \(days) days"
    }
}

enum StudyTime {
    /// "25 min", "1 h 30".
    static func duration(_ minutes: Int) -> String {
        guard minutes >= 60 else { return "\(minutes) min" }
        let h = minutes / 60, m = (minutes % 60) / 5 * 5
        return m == 0 ? "\(h) h" : "\(h) h \(m)"
    }

    /// "12 to go over, 3 new" (new ones only come from topics already started: docs/API.md, "Due today").
    static func dueCounts(_ course: StudyCourse) -> String {
        let due = course.notebook?.due ?? 0, new = course.notebook?.new ?? 0
        return [due > 0 ? "\(due) to go over" : nil, new > 0 ? "\(new) new" : nil].compactMap { $0 }.joined(separator: ", ")
    }
}
