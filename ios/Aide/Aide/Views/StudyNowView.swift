import SwiftUI

/// Study now (docs/API.md, "Study now"): one round (about 25 minutes, longer with a whole lesson) for the nearest exam (or this course), put
/// together by the server from the exam plan: what's due, then the plan's next lesson, practice, mock or review, and a
/// recall after a lesson. Each step opens the view that already does it; the round ticks them off and offers another.
struct StudyNowView: View {
    /// The course, or nil for the nearest exam's.
    var course: Int?
    /// The courses the page knows, for the mock exams' page.
    var courses: [StudyCourse] = []
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @Environment(\.coverClose) private var coverClose
    @State private var round: StudyRound?
    @State private var error: String?
    @State private var done: Set<String> = []
    @State private var opened: StudyRound.Step?
    @State private var loading = false
    /// The step whose cover is open: `opened` is nil again by the time the cover's `onDismiss` runs.
    @State private var lastOpened: StudyRound.Step?
    /// Study sessions answered all the way through (their steps' ids).
    @State private var answered: Set<String> = []

    private func close() {
        if let coverClose { coverClose() } else { dismiss() }
    }

    private var next: StudyRound.Step? { round?.steps.first { !done.contains($0.id) } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    TopBlock("Study now", overline: round.map { Self.capitalised($0.name ?? "") }) {
                        Text(subtitle).foregroundStyle(.secondary)
                    }
                    if let error { ErrorCard(text: error) }
                    if let round {
                        if let exam = round.exam { examLine(exam) }
                        if let plan = round.plan {
                            Label("Following your plan · \(plan.done) of \(plan.of) done"
                                  + (plan.late > 0 ? " · \(plan.late) late" : ""), systemImage: "list.bullet.clipboard")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(plan.late > 0 ? Color.orange : .secondary)
                                .padding(.horizontal, 4)
                        }
                        steps(round)
                        if next == nil, !round.steps.isEmpty {
                            Label("Round done. What you missed comes back on its own.", systemImage: "checkmark.seal")
                                .font(.subheadline.weight(.medium)).foregroundStyle(Theme.study).card()
                        }
                    } else if error == nil {
                        ProgressView().frame(maxWidth: .infinity).card()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
                .pageColumn()
            }
            .pageGlow(Theme.study)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { if coverClose == nil { ToolbarItem(placement: .cancellationAction) { Button("Close") { close() } } } }
            .bottomBar {
                if let round, !round.steps.isEmpty {
                    Button {
                        if let next { opened = next } else { Task { await load(again: true) } }
                    } label: {
                        HStack(spacing: 8) {
                            if loading { ProgressView().tint(.white) }
                            Text(next.map { "Start · \($0.title)" } ?? "One more round").lineLimit(1)
                        }
                        .font(.body.weight(.semibold)).foregroundStyle(.white)
                        .frame(maxWidth: .infinity).frame(height: 52)
                        .background(Theme.study, in: Capsule())
                    }
                    .buttonStyle(CardPress())
                    .disabled(loading)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                }
            }
        }
        .tint(Theme.study)
        .macWindowCover(item: $opened, onDismiss: finished) { step in
            stepView(step)
        }
        .onChange(of: opened) { _, step in if let step { lastOpened = step } }
        .task { await load() }
        .task(id: building) {
            // A lesson asked for just now: follow it until it's written, so its line says where to start.
            guard building else { return }
            while !Task.isCancelled, building {
                try? await Task.sleep(for: .seconds(5))
                guard let fresh = try? await env.api.studyNow(course: round?.course),
                      fresh.steps.map(\.kind) == round?.steps.map(\.kind) else { continue }
                round = fresh
            }
        }
    }

    private var building: Bool {
        round?.steps.contains { $0.kind == "lesson" && ($0.lesson == nil || $0.lesson?.status == "building") } ?? false
    }

    private var subtitle: String {
        guard let round else { return "Putting a round together…" }
        let left = round.steps.filter { !done.contains($0.id) }.reduce(0) { $0 + $1.minutes }
        if round.steps.isEmpty { return "Nothing left to do for this course right now." }
        return next == nil ? "All \(round.steps.count) steps done." : "About \(left) min, one step after another."
    }

    private func examLine(_ exam: StudyRound.Exam) -> some View {
        let when = exam.daysLeft == 0 ? "today" : exam.daysLeft == 1 ? "tomorrow" : "in \(exam.daysLeft) days"
        let state: String? = switch exam.status {
        case "short": "more to do than time left"
        case "tight": "tight"
        default: nil
        }
        return Label(([Self.capitalised(exam.what) + " " + when] + [state].compactMap { $0 }).joined(separator: " · "),
                     systemImage: "calendar.badge.clock")
            .font(.footnote.weight(.medium))
            .foregroundStyle(exam.status == "short" ? Color.orange : Theme.study)
            .padding(.horizontal, 4)
    }

    private func steps(_ round: StudyRound) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(round.steps.enumerated()), id: \.element.id) { i, step in
                if i > 0 { RowDivider(leading: 60) }
                Button { opened = step } label: { row(step, number: i + 1) }
                    .buttonStyle(RowPress())
            }
        }
        .card(padding: 0)
    }

    private func row(_ step: StudyRound.Step, number: Int) -> some View {
        let isDone = done.contains(step.id), isNext = step.id == next?.id
        return HStack(spacing: 14) {
            ZStack {
                Circle().fill(isDone ? Theme.study : isNext ? Theme.study.opacity(0.18) : Theme.chip)
                if isDone {
                    Image(systemName: "checkmark").font(.subheadline.weight(.bold)).foregroundStyle(.white)
                } else {
                    Image(systemName: Self.symbol(step.kind)).font(.subheadline.weight(.semibold))
                        .foregroundStyle(isNext ? Theme.study : .secondary)
                }
            }
            .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(step.title).font(.body.weight(isNext ? .semibold : .regular))
                    .foregroundStyle(isDone ? .secondary : .primary)
                    .multilineTextAlignment(.leading)
                Text(step.detail).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.leading)
            }
            Spacer(minLength: 8)
            Text("\(step.minutes) min").font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Step \(number): \(step.title), \(step.detail), \(step.minutes) minutes\(isDone ? ", done" : "")")
    }

    @ViewBuilder private func stepView(_ step: StudyRound.Step) -> some View {
        let id = round?.course ?? course ?? 0, name = round?.name
        switch step.kind {
        case "lesson":
            if let topic = step.topic {
                LessonView(topic: topic, course: id, courseName: name, resume: true)
            }
        case "review":
            StudySessionView(course: id, courseName: name, due: true, preset: StudyPreset(limit: step.count),
                             answered: { answered.insert(step.id) })
        case "mocks":
            if let course = courses.first(where: { $0.id == id }) {
                MocksCover(course: course)
            } else {
                PracticeExamView(course: id, courseName: name)
            }
        default:
            StudySessionView(course: id, courseName: name, focus: (step.topics ?? []).map(\.id),
                             preset: StudyPreset(count: step.count ?? 0, cards: step.cards ?? 0),
                             answered: { answered.insert(step.id) })
        }
    }

    /// A step's cover closed: done only if it was. A study session when its questions were answered all the way
    /// through; a lesson when it's finished (the server's next round no longer has it, else its line is brought up to
    /// date: "From step 4 of 15"); a mock when one was finished (the server's mock step changed).
    private func finished() {
        guard let step = lastOpened else { return }
        switch step.kind {
        case "review", "practice":
            if answered.contains(step.id) { withAnimation { _ = done.insert(step.id) } }
        default:
            Task {
                guard let fresh = try? await env.api.studyNow(course: round?.course) else { return }
                let same: (StudyRound.Step) -> Bool = step.kind == "lesson"
                    ? { $0.kind == "lesson" && $0.topic?.id == step.topic?.id }
                    : { $0.kind == step.kind && $0.title == step.title && $0.detail == step.detail }
                if let still = fresh.steps.first(where: same) {
                    if let i = round?.steps.firstIndex(where: { $0.id == step.id }) { round?.steps[i] = still }
                } else {
                    withAnimation { _ = done.insert(step.id) }
                }
            }
        }
    }

    private func load(again: Bool = false) async {
        loading = true
        defer { loading = false }
        do {
            let fresh = try await env.api.studyNow(course: course ?? (again ? round?.course : nil))
            withAnimation {
                round = fresh
                done = []
                answered = []
            }
            error = nil
            // A lesson left halfway comes first, before any warm-up: it opens at once, at its step (closing it shows the
            // round).
            if !again, let first = fresh.steps.first(where: { $0.kind == "lesson" }), first.topic != nil,
               let brief = first.lesson, brief.at > 0, brief.at < (brief.count ?? .max) {
                opened = first
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    static func symbol(_ kind: String) -> String {
        switch kind {
        case "review": "arrow.triangle.2.circlepath"
        case "lesson": "graduationcap"
        case "mocks": "doc.text.magnifyingglass"
        default: "rectangle.on.rectangle.angled"
        }
    }

    static func capitalised(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }
}

/// The mock exams' page as a cover of its own (Study now's mock step).
private struct MocksCover: View {
    let course: StudyCourse
    @Environment(\.dismiss) private var dismiss
    @Environment(\.coverClose) private var coverClose

    var body: some View {
        NavigationStack {
            MockExamsView(course: course)
                .toolbar {
                    if coverClose == nil {
                        ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                    }
                }
        }
        .tint(Theme.study)
    }
}
