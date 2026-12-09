import SwiftUI
import UniformTypeIdentifiers

/// The Study tab: Professor's line (the next review sessions and exam; tap: its chat), what's up next, what to
/// review, and the courses, each with its notebook, lectures and files (docs/API.md, "Study", "Notebook", "Quizzes
/// and review sessions").
struct StudyView: View {
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.tabActive) private var tabActive
    @EnvironmentObject private var push: PushService
    @EnvironmentObject private var chat: ChatViewModel
    #if os(iOS)
    @ObservedObject private var recorder = LectureRecorder.shared
    #endif
    @State private var overview: StudyOverview?
    @State private var reviews: [ReviewSession] = []
    @State private var error: String?
    @State private var path = NavigationPath()
    @State private var plan: ExamPlan?
    @State private var practice: StudyCourse?
    @State private var studying: StudyTarget?
    @State private var result: String?
    /// A lesson opened from an `open` card in chat.
    @State private var lesson: LinkedLesson?
    @State private var focusing: FocusTarget?
    /// A course's summary or formula sheet, opened from its card.
    @State private var openSheet: StudyFile?
    /// Study now's round (nil for the nearest exam's course).
    @State private var studyNow: StudyNowTarget?
    @State private var studyPlans: [StudyPlan] = []
    /// Study now's round as it stands, for the card's minutes and what it starts with.
    @State private var nowRound: StudyRound?
    /// Each course's practice rounds (those with any), and what they show of the mistakes.
    @State private var rounds: [Int: [MockExam]] = [:]
    @State private var roundMisses: [Int: QuizMisses] = [:]
    /// A practice round being taken.
    @State private var takingRound: RoundTarget?

    private struct RoundTarget: Identifiable {
        let course: StudyCourse
        let mock: MockExam
        var id: String { mock.id }
    }

    private struct LinkedLesson: Identifiable {
        let course: StudyCourse
        let topic: LessonTopicRef
        var id: String { topic.id }
    }

    private var courses: [StudyCourse] { overview?.courses ?? [] }
    /// The courses still to pass: what the cards at the top are for.
    private var active: [StudyCourse] { courses.filter { $0.passed == nil } }
    private var professor: Agent { chat.agent("professor") }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    TopBlock("Study", overline: Date.now.formatted(.dateTime.weekday(.wide).day().month(.wide))) {
                        EmptyView()
                    } trailing: {
                        #if os(iOS)
                        Button { env.showMoodle = true } label: { CornerIcon(systemImage: "building.columns") }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Moodle")
                        #endif
                    }
                    ForEach(active.filter { !shownRounds($0.id).isEmpty }) { course in
                        PracticeRoundsCard(course: course, rounds: rounds[course.id] ?? [], misses: roundMisses[course.id]) {
                            takingRound = RoundTarget(course: course, mock: $0)
                        } mistakes: {
                            path.append(MistakesPage(course: course))
                        }
                    }
                    if overview != nil {
                        AgentLine(agent: professor, text: line) { push.route = .agent(professor.id) }
                    }
                    if let error { ErrorCard(text: error) }
                    if let session = env.focus { FocusCard(session: session) }
                    #if os(iOS)
                    if recorder.isActive {
                        RecordingCard()
                    } else if let now = overview?.now {
                        RecordNowCard(now: now, transcription: overview?.transcription)
                    }
                    LectureUploadsCard()
                    #else
                    if let now = overview?.now {
                        Label("\(now.name.prefix(1).uppercased() + now.name.dropFirst()) is on now",
                              systemImage: "dot.radiowaves.left.and.right")
                            .font(.subheadline.weight(.medium)).foregroundStyle(Theme.toggle).card()
                    }
                    #endif
                    if roundsCourses.isEmpty { studyNowCard }
                    plansCards
                    if !reviews.isEmpty {
                        UpNextCard(sessions: Array(reviews.prefix(3)), name: name) { session in
                            studying = StudyTarget(course: session.course, name: name(session.course), topics: session.topics)
                        } focus: { session in
                            focusing = FocusTarget(course: session.course, name: name(session.course),
                                                   topicTitle: session.topics.isEmpty ? nil : session.topics.joined(separator: ", "),
                                                   review: session.id)
                        } open: { session in
                            if let course = courses.first(where: { $0.id == session.course }) { path = NavigationPath([course]) }
                        }
                    }
                    if let plan = unplanned, !(plan.today.isEmpty && plan.targets.isEmpty) {
                        TodayPlanCard(plan: plan) { block in
                            start(block)
                        } focus: { block in
                            focusing = FocusTarget(course: block.course, name: block.name, topic: block.topic?.id,
                                                   topicTitle: block.topic?.title)
                        } open: {
                            path.append(ExamPlanPage())
                        }
                    }
                    if !dueCourses.isEmpty {
                        DueTodayCard(courses: dueCourses) { course in
                            studying = StudyTarget(course: course.id, name: course.title, due: true)
                        }
                    }
                    if overview == nil, error == nil {
                        ForEach(0..<3, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Theme.row).frame(height: 116)
                        }
                    } else if !courses.isEmpty {
                        HStack(alignment: .firstTextBaseline) {
                            Text("Courses").font(.title3.weight(.bold))
                            Spacer()
                            if plan != nil {
                                Button { path.append(ExamPlanPage()) } label: {
                                    HStack(spacing: 3) {
                                        Text("Exam plan"); Image(systemName: "chevron.right").font(.caption2.weight(.bold))
                                    }
                                    .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.study)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 4).padding(.top, 8)
                        ForEach(active + courses.filter { $0.passed != nil }) { course in // passed ones last
                            NavigationLink(value: course) {
                                CourseCard(course: course, next: reviews.first { $0.course == course.id })
                            }
                            .buttonStyle(CardPress())
                            // Outside the link, so a tap opens the sheet and not the course (the card leaves it room).
                            .overlay(alignment: .bottomLeading) {
                                if let sheets = course.sheets, !sheets.isEmpty {
                                    SheetsButton(sheets: sheets) { openSheet = $0 }.padding(16)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
            .previewAnchor()
            .pageGlow(Theme.study)
            .navigationDestination(for: StudyCourse.self) { CourseView(course: $0).macPageBack() }
            .navigationDestination(for: ExamPlanPage.self) { _ in ExamPlanView().macPageBack() }
            .navigationDestination(for: PlanMocksPage.self) { MockExamsView(course: $0.course).macPageBack() }
            .navigationDestination(for: MistakesPage.self) { MissesView(course: $0.course).macPageBack() }
            #if os(iOS)
            .toolbar(.hidden, for: .navigationBar) // Moodle sits on the title's line
            #else
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Moodle", systemImage: "building.columns") { env.showMoodle = true }
                }
            }
            #endif
            .macWindowCover(item: $takingRound, onDismiss: { Task { await load() } }) { t in
                PracticeExamView(course: t.course.id, courseName: t.course.name, mock: t.mock)
            }
            .macWindowCover(item: $practice, onDismiss: { Task { await load() } }) { course in
                PracticeExamView(course: course.id, courseName: course.name)
            }
            .macWindowCover(item: $studying, onDismiss: { Task { await load() } }) { target in
                StudySessionView(course: target.course, courseName: target.name, focus: target.topics,
                             afterFocus: target.afterFocus, due: target.due)
            }
            .macWindowCover(item: $lesson, onDismiss: { Task { await load() } }) { l in
                LessonView(topic: l.topic, course: l.course.id, courseName: l.course.title)
            }
            .macWindowCover(item: $studyNow, onDismiss: { Task { await load() } }) { target in
                StudyNowView(course: target.course, courses: courses)
            }
            .sheet(item: Binding(get: { result.map(QuizID.init) }, set: { result = $0?.id })) { QuizResultSheet(id: $0.id) }
            .sheet(item: $focusing, onDismiss: { Task { await env.refreshFocus() } }) { FocusStartSheet(target: $0) }
            .sheet(item: $openSheet) { PDFSheet(file: $0) }
            .task {
                seed()
                await env.refreshFocus()
                await load()
                openPreview()
                await follow()
            }
            .onChange(of: env.studyLink) { _, link in if link != nil { Task { await follow() } } }
            .onChange(of: tabActive) { _, shown in if shown { Task { await load() } } }
            .refreshable { await load() }
        }
    }

    private struct QuizID: Identifiable { let id: String }

    /// The courses' own study plans, the nearest exam first.
    /// Courses whose practice rounds aren't all done: the card at the top is what to do for them.
    private var roundsCourses: Set<Int> {
        Set(active.map(\.id).filter { shownRounds($0).contains { ($0.taken ?? 0) == 0 } })
    }

    /// A course's rounds as the top of the page shows them: none before its study plan's first day, so a course is
    /// practised when its turn comes (still on its own page: Practice → Mock exams), unless one is already started.
    private func shownRounds(_ course: Int) -> [MockExam] {
        let list = rounds[course] ?? []
        if list.contains(where: { $0.going != nil || ($0.taken ?? 0) > 0 }) { return list }
        guard let plan = studyPlans.first(where: { $0.course == course }), let first = plan.days.first?.date else {
            return list // no plan: nothing to wait for
        }
        return first <= plan.today ? list : []
    }

    @ViewBuilder private var plansCards: some View {
        ForEach(studyPlans.filter { p in !roundsCourses.contains(p.course) && active.contains { $0.id == p.course } }) { p in
            StudyPlanCard(plan: p) { fresh in
                if let fresh { studyPlans = studyPlans.map { $0.id == p.id ? fresh : $0 } }
                else { studyPlans.removeAll { $0.id == p.id } }
            }
        }
    }

    /// Study now, once a course has a notebook: the nearest exam's round.
    @ViewBuilder private var studyNowCard: some View {
        if courses.contains(where: { ($0.notebook?.topics ?? 0) > 0 }) {
            let target: PlanTarget? = plan?.targets.first { $0.needMin > 0 }
            if let target, let rest = restUntil(target.course) {
                RestDayCard(course: target.name, starts: rest) { studyNow = StudyNowTarget() }
            } else {
                StudyNowCard(target: target, round: nowRound) { studyNow = StudyNowTarget() }
            }
        }
    }

    /// The day the course's study plan starts, while nothing in it is for today or late: a day off from it, so Study
    /// now isn't pushed (it stays a tap away).
    private func restUntil(_ course: Int) -> Date? {
        guard let p = studyPlans.first(where: { $0.course == course }), p.late == 0,
              !p.days.contains(where: { $0.date <= p.today && !$0.done }),
              let next = p.days.first(where: { !$0.done && $0.date > p.today }) else { return nil }
        return Wire.day(next.date)
    }

    /// A piece of today's plan, started: a topic to learn opens its lesson; practice, mocks and review open the
    /// Study page on the topic (or the whole course).
    private func start(_ block: PlanBlock) {
        let name = courses.first { $0.id == block.course }?.name ?? block.name
        switch block.phase {
        case "learn":
            if let topic = block.topic, let course = courses.first(where: { $0.id == block.course }) {
                lesson = LinkedLesson(course: course, topic: topic)
            } else {
                studying = StudyTarget(course: block.course, name: name)
            }
        case "mocks":
            if let course = courses.first(where: { $0.id == block.course }) { path.append(PlanMocksPage(course: course)) }
        default:
            studying = StudyTarget(course: block.course, name: name, topics: block.topic.map { [$0.id] } ?? [])
        }
    }

    /// The page's one line: the next review sessions and the next exam.
    private var line: String {
        var parts: [String] = []
        if let start = reviews.first.flatMap({ Wire.parse($0.start) }) {
            let same = reviews.filter { Wire.parse($0.start).map { Calendar.current.isDate($0, inSameDayAs: start) } ?? false }.count
            parts.append("\(same == 1 ? "A review session" : "\(same) review sessions") \(StudyDay.phrase(start)).")
        }
        let exams = courses.compactMap { c in c.nextExam.flatMap { e in Wire.parse(e.date).map { (e.title, $0) } } }
        if let (title, date) = exams.min(by: { $0.1 < $1.1 }), StudyDay.days(to: date) < 14 {
            parts.append("\(title.prefix(1).uppercased() + title.dropFirst()) \(StudyDay.phrase(date)).")
        }
        if parts.isEmpty {
            parts.append(courses.isEmpty ? "Courses come from the timetable calendar." : "Nothing planned. Practise whenever you like.")
        }
        return parts.joined(separator: " ")
    }

    /// The exam plan less the courses with a study plan of their own: those say what to do in their own card (and
    /// Study now follows them), and the hours' "Practise · Business law 2 h 38" beside them said something else.
    private var unplanned: ExamPlan? {
        guard var plan else { return nil }
        let planned = Set(studyPlans.map(\.course))
        plan.today.removeAll { planned.contains($0.course) }
        plan.targets.removeAll { planned.contains($0.course) }
        return plan
    }

    /// Courses with something in today's Due today deck, the most due first.
    private var dueCourses: [StudyCourse] {
        active.filter { ($0.notebook?.deck ?? 0) > 0 }
            .sorted { ($0.notebook?.due ?? 0, $0.notebook?.deck ?? 0) > ($1.notebook?.due ?? 0, $1.notebook?.deck ?? 0) }
    }

    private func name(_ course: Int) -> String {
        courses.first { $0.id == course }?.title ?? reviews.first { $0.course == course }?.name ?? "Course"
    }

    /// The page as the server last had it, kept on the device: shown at once (the tab is made anew each time it
    /// opens), then `load` brings it up to date.
    private func seed() {
        guard overview == nil, let (kept, _) = env.api.cached("study", as: StudyOverview.self) else { return }
        overview = kept
        reviews = env.api.cached("study-reviews", as: ReviewSessionList.self)?.0.sessions ?? []
        plan = env.api.cached("study-plan", as: ExamPlan.self)?.0
        studyPlans = env.api.cached("study-plans", as: StudyPlans.self)?.0.plans ?? []
        nowRound = env.api.cached("study-now", as: StudyRound.self)?.0
    }

    /// The five asked at once; only the overview's failure says so (the page keeps what it had).
    private func load() async {
        async let fresh = env.api.study()
        async let freshReviews = try? env.api.reviewSessions()
        async let freshPlan = try? env.api.examPlan() // an older server has none
        async let freshPlans = try? env.api.studyPlans()
        async let freshRound = try? env.api.studyNow()
        do {
            overview = try await fresh
            error = nil
        } catch {
            if overview == nil { self.error = error.localizedDescription }
        }
        if let r = await freshReviews { reviews = r }
        if let p = await freshPlan { plan = p }
        if let p = await freshPlans { studyPlans = p }
        if let r = await freshRound { nowRound = r }
        await loadRounds()
        if overview != nil, error == nil { await SheetCache.shared.download(env.api, courses: courses) } // for offline
    }

    /// The courses' practice rounds, for the card at the top; with no server, as they last came. Each course's
    /// rounds come down with their keys too, to take one with no server (`OfflineRounds`).
    private func loadRounds() async {
        await OfflineRounds.shared.flush(env.api) // rounds handed in while Aide was down
        for course in active {
            let list: [MockExam]
            if let mocks = try? await env.api.mocks(course: course.id) {
                list = mocks.filter { $0.round == true }
                if !list.isEmpty {
                    roundMisses[course.id] = try? await env.api.quizMisses(course: course.id)
                    _ = try? await env.api.offlineRounds(course: course.id)
                }
            } else if let kept = env.api.cached("mocks-\(course.id)", as: MockExamList.self)?.0.mocks {
                list = kept.filter { $0.round == true }
            } else {
                continue
            }
            rounds[course.id] = list
        }
    }


    /// Opens what an `open` card in chat asked for (`env.studyLink`): a course's page, its practice exam, a study
    /// session (on one topic, or all) or a topic's lesson.
    private func follow() async {
        guard let link = env.studyLink else { return }
        env.studyLink = nil
        if !courses.contains(where: { $0.id == link.course }) { await load() }
        guard let course = courses.first(where: { $0.id == link.course }) else { return }
        switch link.page {
        case .course: path = NavigationPath([course])
        case .practice: practice = course
        case .quiz: studying = StudyTarget(course: course.id, name: course.title, topics: link.topic.map { [$0] } ?? [],
                                           afterFocus: link.focus)
        case .due: studying = StudyTarget(course: course.id, name: course.title, due: true)
        case .now: studyNow = StudyNowTarget(course: course.id)
        case .lesson:
            guard let topic = link.topic else { return }
            lesson = LinkedLesson(course: course, topic: LessonTopicRef(id: topic, title: link.title ?? "Lesson"))
        }
    }

    /// Simulator screenshots: `-previewOpen course:5` opens that course, `date:5` its first date's editor,
    /// `practice:5` its practice exam (with
    /// `-previewExam start`, already started), `result:x_…` a finished one.
    private func openPreview() {
        #if DEBUG
        guard env.settings.isPreview, let target = UserDefaults.standard.string(forKey: "previewOpen") else { return }
        let parts = target.split(separator: ":").map(String.init)
        guard parts.count == 2 else { return }
        if parts[0] == "result" { result = parts[1]; return }
        guard let course = courses.first(where: { String($0.id) == parts[1] }) else { return }
        if parts[0] == "course" || parts[0] == "date" { path = NavigationPath([course]) }
        if parts[0] == "practice" { practice = course }
        if parts[0] == "study" { studying = StudyTarget(course: course.id, name: course.title) }
        #endif
    }
}

/// Days as the Study pages say them.
enum StudyDay {
    private static var calendar: Calendar { .current }

    static func days(to date: Date) -> Int {
        calendar.dateComponents([.day], from: calendar.startOfDay(for: .now), to: calendar.startOfDay(for: date)).day ?? 0
    }

    /// "Today", "Tomorrow", "Monday" within the week, else "Tue 10 Nov".
    static func word(_ date: Date) -> String {
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInTomorrow(date) { return "Tomorrow" }
        let days = days(to: date)
        if days > 0, days < 7 { return date.formatted(.dateTime.weekday(.wide)) }
        return date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
    }

    private static func relative(_ date: Date) -> Bool { calendar.isDateInToday(date) || calendar.isDateInTomorrow(date) }

    /// "today", "tomorrow", "on Monday".
    static func phrase(_ date: Date) -> String { relative(date) ? word(date).lowercased() : "on \(word(date))" }

    /// "Tomorrow, 09:00"; lowercased within a sentence.
    static func when(_ date: Date, inSentence: Bool = false) -> String {
        let day = inSentence && relative(date) ? word(date).lowercased() : word(date)
        return "\(day), \(date.formatted(date: .omitted, time: .shortened))"
    }
}

/// A study session to open: the course, and the topics to start on (none: all).
/// Study now on a day the plan leaves free: a quiet line, not the big button. A tap still starts a round.
private struct RestDayCard: View {
    let course: String
    let starts: Date?
    let start: () -> Void

    var body: some View {
        Button(action: start) {
            HStack(spacing: 14) {
                Image(systemName: "moon.zzz")
                    .font(.headline).foregroundStyle(.secondary)
                    .frame(width: 36, height: 36).background(Color.secondary.opacity(0.12), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text("Nothing planned today").font(.headline).foregroundStyle(.primary)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
                Text("Study anyway").font(.footnote.weight(.medium)).foregroundStyle(Theme.study)
            }
            .card()
        }
        .buttonStyle(CardPress())
    }

    private var detail: String {
        let name = course.prefix(1).uppercased() + course.dropFirst()
        guard let starts else { return "\(name)'s plan starts later" }
        return "\(name)'s plan starts \(starts.formatted(.dateTime.weekday(.wide).day().month(.abbreviated)))"
    }
}

/// Study now, opened (nil course: the nearest exam's).
struct StudyNowTarget: Identifiable {
    let id = UUID()
    var course: Int?
}

/// Study now on the Study tab: one tap to the next round for the nearest exam, as long as its steps are (a lesson
/// is done whole, so a round with one is longer than the ~25 minutes of the rest).
private struct StudyNowCard: View {
    let target: PlanTarget?
    var round: StudyRound?
    let start: () -> Void

    var body: some View {
        Button(action: start) {
            HStack(spacing: 14) {
                Image(systemName: "play.fill")
                    .font(.title3.weight(.semibold)).foregroundStyle(.white)
                    .frame(width: 44, height: 44).background(Theme.study, in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text("Study now").font(.headline).foregroundStyle(.primary)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .card()
        }
        .buttonStyle(CardPress())
    }

    private var detail: String {
        var exam: String?
        if let target {
            let when = target.daysLeft == 0 ? "today" : target.daysLeft == 1 ? "tomorrow" : "in \(target.daysLeft) days"
            exam = "\(target.name.prefix(1).uppercased() + target.name.dropFirst()): \(target.what) \(when)"
        }
        guard let round, !round.steps.isEmpty else {
            return exam.map { "What's due, then what comes next for \($0)" } ?? "What's due, then what comes next"
        }
        // The main step: the first that isn't the warm-up of what's due.
        let main = round.steps.first { $0.title != "Warm up" } ?? round.steps[0]
        var line = "About \(Self.duration(round.minutes)): \(main.title)"
        if main.kind == "lesson", round.steps.last?.kind == "practice" { line += ", then a recall" }
        return exam.map { line + " · " + $0 } ?? line
    }

    static func duration(_ minutes: Int) -> String {
        guard minutes >= 60 else { return "\(minutes) min" }
        let h = minutes / 60, m = (minutes % 60) / 5 * 5
        return m == 0 ? "\(h) h" : "\(h) h \(m)"
    }
}

struct StudyTarget: Identifiable {
    let id = UUID()
    let course: Int
    var name: String?
    var topics: [String] = []
    /// The check after a focus session (its id).
    var afterFocus: String?
    /// The Due today deck (spaced repetition) instead of choosing.
    var due = false
}

struct ErrorCard: View {
    let text: String
    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.red).card()
    }
}

/// The next review sessions as a timeline; the first one a tap from its quiz or its course.
private struct UpNextCard: View {
    let sessions: [ReviewSession]
    let name: (Int) -> String
    let quiz: (ReviewSession) -> Void
    let focus: (ReviewSession) -> Void
    let open: (ReviewSession) -> Void

    private var first: Date? { sessions.first.flatMap { Wire.parse($0.start) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Up next · \(first.map(StudyDay.word) ?? "")".uppercased())
                .font(.caption.weight(.semibold)).tracking(0.4).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(sessions.enumerated()), id: \.element.id) { index, session in
                    row(session, index: index)
                }
            }
            if let session = sessions.first {
                HStack(spacing: 10) {
                    Button { quiz(session) } label: {
                        Label("Quiz me", systemImage: "rectangle.on.rectangle.angled")
                            .frame(maxWidth: .infinity).padding(.vertical, 11)
                            .foregroundStyle(.white).background(Theme.study, in: Capsule())
                    }
                    Button { focus(session) } label: {
                        Label("Focus", systemImage: "timer")
                            .frame(maxWidth: .infinity).padding(.vertical, 11)
                            .foregroundStyle(.primary).background(Theme.chip, in: Capsule())
                    }
                    Button { open(session) } label: {
                        Text("Course")
                            .frame(maxWidth: .infinity).padding(.vertical, 11)
                            .foregroundStyle(.primary).background(Theme.chip, in: Capsule())
                    }
                }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(CardPress())
            }
        }
        .card()
    }

    private func row(_ session: ReviewSession, index: Int) -> some View {
        let start = Wire.parse(session.start)
        let otherDay = start.map { s in first.map { !Calendar.current.isDate(s, inSameDayAs: $0) } ?? false } ?? false
        let last = index == sessions.count - 1
        return HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .trailing, spacing: 1) {
                Text(start?.formatted(date: .omitted, time: .shortened) ?? "").font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                if otherDay, let start {
                    Text(start.formatted(.dateTime.weekday(.abbreviated))).font(.caption2)
                }
            }
            .foregroundStyle(index == 0 ? Theme.study : .secondary)
            .frame(width: 50, alignment: .trailing)
            VStack(spacing: 0) {
                Circle().fill(index == 0 ? Theme.study : Theme.line).frame(width: 10, height: 10).padding(.top, 5)
                if !last { Rectangle().fill(Theme.line).frame(width: 2).frame(maxHeight: .infinity) }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("\(session.label): \(name(session.course))").font(.body.weight(index == 0 ? .semibold : .regular))
                Text(([ "\(session.minutes) min"] + session.topics).joined(separator: " · "))
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
            .padding(.bottom, last ? 0 : 16)
            Spacer(minLength: 0)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Spaced repetition's deck for today: per course, what's due and the new ones it brings in (docs/API.md,
/// "Practice exams", spaced repetition).
private struct DueTodayCard: View {
    let courses: [StudyCourse]
    let start: (StudyCourse) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.title3.weight(.semibold)).foregroundStyle(Theme.study)
                    .frame(width: 44, height: 44).background(Theme.study.opacity(0.14), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text("Review").font(.headline)
                    Text(courses.count == 1 ? Self.counts(courses[0]) + " · " + courses[0].title
                         : "What you've learnt, back before you forget it")
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
                if courses.count == 1 {
                    Chip(title: "Start", style: .prominent, tint: Theme.study) { start(courses[0]) }
                }
            }
            if courses.count > 1 {
                ForEach(courses) { course in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(course.title).font(.subheadline.weight(.medium)).lineLimit(1)
                            Text(Self.counts(course)).font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Chip(title: "Start", tint: Theme.study) { start(course) }
                    }
                }
            }
        }
        .card()
    }

    /// "12 to go over, 3 new" (new ones only come from topics already started: docs/API.md, "Due today").
    static func counts(_ course: StudyCourse) -> String {
        let due = course.notebook?.due ?? 0, new = course.notebook?.new ?? 0
        return [due > 0 ? "\(due) to go over" : nil, new > 0 ? "\(new) new" : nil].compactMap { $0 }.joined(separator: ", ")
    }
}

/// A course on the Study tab: its exam, a dot per topic for how well it's known, and its next review.
private struct CourseCard: View {
    let course: StudyCourse
    let next: ReviewSession?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(course.title).font(.headline).foregroundStyle(.primary).multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                if let passed = course.passed {
                    PassedTag(passed: passed)
                } else if let exam = course.nextExam, let date = Wire.parse(exam.date) {
                    ExamTag(date: date)
                }
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            if course.passed == nil, let mastery = course.notebook?.mastery, !mastery.isEmpty { MasteryDots(topics: mastery) }
            Text(detail).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.leading)
            if let start = next.flatMap({ Wire.parse($0.start) }) {
                Label("Next review \(StudyDay.when(start, inSentence: true))", systemImage: "calendar")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            // The Study page lays its Sheets button over this room (a button inside the link would open the course).
            if !(course.sheets ?? []).isEmpty { Color.clear.frame(height: SheetsButton.height) }
        }
        .card()
    }

    private var detail: String {
        var parts: [String] = []
        if course.passed != nil {
            // Done with: what's there to read again, not how well it's known.
            if let n = course.notebook?.topics, n > 0 { parts.append(n == 1 ? "1 topic" : "\(n) topics") }
            if let n = course.files, n > 0 { parts.append(n == 1 ? "1 file" : "\(n) files") }
            if parts.isEmpty { return "Done" }
        } else if let nb = course.notebook {
            let mastery = nb.mastery ?? []
            let known = mastery.reduce(0) { $0 + $1.known }, learning = mastery.reduce(0) { $0 + $1.learning }
            let unseen = mastery.reduce(0) { $0 + $1.unseen }
            if nb.writing == true {
                parts.append("Notes being written")
            } else if nb.topics == 0 && (nb.proposals ?? 0) == 0 {
                parts.append("Topics being drafted") // started, with nothing to show or answer yet
            } else {
                parts.append(nb.topics == 1 ? "1 topic" : "\(nb.topics) topics")
                if known + learning > 0 {
                    parts += ["\(known) known", "\(learning) learning", "\(unseen) not tried"]
                    if let due = nb.due, due > 0 { parts.append("\(due) due today") }
                } else if let q = nb.questions, q > 0 {
                    parts.append("\(q) questions, none tried yet")
                }
            }
            if let p = nb.proposals, p > 0 { parts.append(p == 1 ? "1 to answer" : "\(p) to answer") }
        } else {
            if let n = course.lectures, n > 0 { parts.append(n == 1 ? "1 lecture" : "\(n) lectures") }
            if let n = course.files, n > 0 { parts.append(n == 1 ? "1 file" : "\(n) files") }
            parts.append("no notebook yet")
        }
        let text = parts.joined(separator: " · ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}

/// A course's summaries and formula sheets on its Study card: one opens straight away, more are a menu, shortest first.
private struct SheetsButton: View {
    static let height: CGFloat = 30
    let sheets: [StudyFile]
    let open: (StudyFile) -> Void

    var body: some View {
        if sheets.count == 1, let only = sheets.first {
            Button { open(only) } label: { label }.buttonStyle(.plain)
        } else {
            Menu {
                ForEach(sheets) { sheet in
                    Button { open(sheet) } label: {
                        Text(sheet.title)
                        if let pages = sheet.pages { Text(pages == 1 ? "1 page" : "\(pages) pages") }
                    }
                }
            } label: { label }
            .menuStyle(.button).buttonStyle(.plain)
            #if os(macOS)
            .menuIndicator(.hidden).fixedSize()
            #endif
        }
    }

    private var label: some View {
        Label(sheets.count == 1 ? "Sheet" : "Sheets · \(sheets.count)", systemImage: "doc.text")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(Theme.study)
            .padding(.horizontal, 11).frame(height: Self.height)
            .background(Theme.study.opacity(0.15), in: Capsule())
            .contentShape(Capsule())
    }
}

extension StudyFile {
    /// The name without ".pdf".
    var title: String { name.lowercased().hasSuffix(".pdf") ? String(name.dropLast(4)) : name }
}

/// A passed course's capsule: "Passed · 21"; on its page, whether it's recorded yet.
struct PassedTag: View {
    let passed: CoursePassed
    var long = false

    var body: some View {
        let grade = passed.grade.map { " · \($0)" } ?? ""
        Label("Passed\(grade)" + (long && passed.from == "user" ? " · to be recorded on Esse3" : ""),
              systemImage: "checkmark.seal.fill")
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.study)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(Theme.study.opacity(0.15), in: Capsule())
            .fixedSize()
    }
}

/// The exam's day as a small capsule: orange within the week.
struct ExamTag: View {
    let date: Date
    /// "Macroeconomics exam": the whole line, on the course's page.
    var title: String?
    /// A course date with no time: the day alone.
    var allDay = false

    var body: some View {
        let soon = StudyDay.days(to: date) < 7
        Label(title.map { "\($0.prefix(1).uppercased() + $0.dropFirst()) · \(allDay ? StudyDay.word(date) : StudyDay.when(date))" }
                ?? "Exam \(StudyDay.phrase(date).replacingOccurrences(of: "on ", with: ""))",
              systemImage: "calendar")
            .font(.caption.weight(.semibold))
            .foregroundStyle(soon ? Color.orange : .secondary)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(soon ? Color.orange.opacity(0.15) : Theme.chip, in: Capsule())
            .fixedSize()
    }
}

extension TopicMastery.Level {
    var color: Color {
        switch self {
        case .known: Theme.study
        case .learning: Theme.study.opacity(0.42)
        case .unseen: Color.primary.opacity(0.12)
        }
    }
}

/// A dot per topic: known, being learnt, not tried.
struct MasteryDots: View {
    let topics: [TopicMastery]

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 12, maximum: 12), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(topics) { Circle().fill($0.level.color).frame(width: 12, height: 12) }
        }
        .accessibilityElement()
        .accessibilityLabel(label)
    }

    private var label: String {
        let known = topics.filter { $0.level == .known }.count, learning = topics.filter { $0.level == .learning }.count
        return "\(known) topics known, \(learning) being learnt, \(topics.count - known - learning) not tried"
    }
}

/// A course: what's waiting for an answer, practice, how well each topic is known, review sessions, lectures and files.
struct CourseView: View {
    let course: StudyCourse
    @EnvironmentObject private var env: AppEnvironment
    #if os(iOS)
    @ObservedObject private var recorder = LectureRecorder.shared
    #endif
    @EnvironmentObject private var push: PushService
    @State private var notebook: NotebookStatus?
    @State private var bank: QuizBank?
    @State private var writer: NotesWriter?
    /// What was just set going, with its symbol: figures being looked for, exercises being written.
    @State private var note: (text: String, symbol: String)?
    @State private var lectures: [Lecture] = []
    @State private var files: [StudyFile] = []
    @State private var reviews: [ReviewSession] = []
    @State private var error: String?
    @State private var busy: String?
    @State private var showPractice = false
    @State private var studying: StudyTarget?
    @State private var learning = false
    @State private var studyingNow = false
    @State private var studyPlan: StudyPlan?
    @State private var planLoaded = false
    @State private var confirmStart = false
    @State private var importing: Import?
    @State private var openFile: StudyFile?
    @State private var page: Page?
    @State private var allReviews = false
    @State private var dates: CourseDates?
    @State private var editing: DateEdit?
    @State private var focusing: FocusTarget?

    /// The date editor: a new date, or one of the course's.
    enum DateEdit: Identifiable {
        case new, item(CourseDate)
        var id: String { if case .item(let d) = self { d.id } else { "new" } }
    }

    enum Import: Identifiable {
        case pdf, recording
        var id: Self { self }
    }

    enum Page: Hashable {
        case introduction(String), topic(NotebookTopic), formulas, exercises, mocks, lectures, files
    }

    private var topics: [NotebookTopic] { notebook?.topics ?? [] }
    private var written: [NotebookTopic] { topics.filter { $0.written == true } }
    /// Passed: the page keeps the notes, the files and Ask Professor; studying, dates and reviews go.
    private var passed: Bool { course.passed != nil }
    /// An Esse3 session still booked or waiting to be signed up for: a passed course's dates stay while one is, to
    /// record the grade or to cancel the one no longer needed.
    private var signups: Bool {
        dates?.items.contains { d in
            d.past != true && (d.signup?.state == "booked" || d.signup?.auto == true || d.signup?.busy != nil)
        } == true
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                TopBlock(course.title) {
                    Text(summary).foregroundStyle(.secondary)
                    if let passed = course.passed {
                        PassedTag(passed: passed, long: true)
                    } else if let exam = course.nextExam, let date = Wire.parse(exam.date) {
                        ExamTag(date: date, title: exam.title, allDay: exam.allDay == true)
                    }
                }
                if let error { ErrorCard(text: error) }
                if let busy {
                    HStack(spacing: 10) { ProgressView(); Text(busy).foregroundStyle(.secondary) }.card()
                }
                if let note {
                    Label(note.text, systemImage: note.symbol).font(.footnote).foregroundStyle(.secondary).card()
                }
                if let session = env.focus, session.courseId == course.id { FocusCard(session: session) }
                #if os(iOS)
                if recorder.isActive, recorder.session?.course == course.id { RecordingCard() }
                #endif
                if !sheets.isEmpty { sheetsCard }
                if !passed, notebook?.started == true, !written.isEmpty { practiceChips }
                if !passed { planCard }
                if !passed || signups, dates != nil {
                    CourseDatesCard(dates: dates, add: { editing = .new }, read: { Task { await readDates() } },
                                    open: { editing = .item($0) }, chat: { Task { await openChat() } })
                }
                ForEach(notebook?.proposals ?? []) { ProposalCard(proposal: $0, act: act).card() }
                if let pause = writer?.paused, pause.course == nil || pause.course == course.id {
                    WriterPauseCard(pause: pause) { writer = $0 }.card()
                }
                if let writing = notebook?.writing {
                    WritingRow(progress: writing.progress, step: notebook?.step).card()
                } else if notebook?.busy == true {
                    // A job with no proposal yet: the outline at the start, or new material and figures later.
                    WritingRow(title: topics.isEmpty ? "Reading the course's files" : "Working on the notebook",
                               systemImage: "books.vertical", progress: nil, step: notebook?.step).card()
                }
                knowledge
                if !passed, !reviews.isEmpty { reviewsCard }
                moreCard
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .previewAnchor()
        .pageGlow(Theme.study)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $page) { destination($0).macPageBack() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Add a PDF", systemImage: "doc.badge.plus") { importing = .pdf }
                    #if os(iOS)
                    Button("Record a lecture", systemImage: "record.circle") {
                        Task { await LectureRecorder.shared.start(course: course.id, name: course.name) }
                    }
                    .disabled(recorder.isActive)
                    #endif
                    Button("Add a recording", systemImage: "waveform.badge.plus") { importing = .recording }
                    if !topics.isEmpty {
                        Button("Find figures in the slides", systemImage: "photo.on.rectangle") {
                            Task { await findFigures() }
                        }
                    }
                    // Written once from the notes: the + menu, not the practice row (the row is for studying).
                    if notebook?.started == true, !written.isEmpty {
                        if (notebook?.exercises ?? 0) == 0 {
                            Button("Write exercises", systemImage: "pencil.and.ruler") { Task { await writeExercises() } }
                                .disabled(notebook?.busy == true)
                        }
                        if (notebook?.mocks ?? 0) == 0 {
                            Button("Write a mock exam", systemImage: "doc.text.magnifyingglass") { Task { await writeMock() } }
                                .disabled(notebook?.busy == true)
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .disabled(busy != nil)
            }
        }
        .fileImporter(isPresented: Binding(get: { importing != nil }, set: { if !$0 { importing = nil } }),
                      allowedContentTypes: importing == .recording ? [.audio, .mpeg4Audio, .mp3, .wav] : [.pdf]) { result in
            let kind = importing
            guard case .success(let url) = result, let kind else { return }
            Task { await upload(url, kind: kind) }
        }
        // PDFs and recordings dragged in from Finder (or Files on an iPad) go up the same way, one after another.
        .dropZone(DropSpec(title: "Drop to add to \(course.title)", detail: "PDFs and lecture recordings",
                           symbol: "books.vertical", accepts: [.pdf, .audio],
                           refusal: "Only PDFs and recordings can go here"),
                  enabled: busy == nil) { dropped in
            Task {
                for file in dropped.files { await upload(file.url, kind: .pdf) }
                for url in dropped.others { await upload(url, kind: .recording) }
            }
        }
        .sheet(item: $openFile) { PDFSheet(file: $0) }
        .sheet(item: $focusing, onDismiss: { Task { await env.refreshFocus() } }) { FocusStartSheet(target: $0) }
        .sheet(item: $editing) { edit in
            switch edit {
            case .new: CourseDateEditor(course: course.id, item: nil) { dates = $0 }
            case .item(let item): CourseDateEditor(course: course.id, item: item) { dates = $0 }
            }
        }
        .task(id: dates?.reading == true) {
            // While Professor reads the dates again, follow it.
            while !Task.isCancelled, dates?.reading == true {
                try? await Task.sleep(for: .seconds(4))
                if let fresh = try? await env.api.courseDates(course: course.id) { dates = fresh }
            }
        }
        .macWindowCover(isPresented: $learning, onDismiss: { Task { await load() } }) {
            LearnPathView(course: course)
        }
        .macWindowCover(isPresented: $studyingNow, onDismiss: { Task { await load() } }) {
            StudyNowView(course: course.id, courses: [course])
        }
        .macWindowCover(isPresented: $showPractice, onDismiss: { Task { await load() } }) {
            PracticeExamView(course: course.id, courseName: course.name)
        }
        .macWindowCover(item: $studying, onDismiss: { Task { await load() } }) { target in
            StudySessionView(course: target.course, courseName: target.name, focus: target.topics,
                             afterFocus: target.afterFocus, due: target.due)
        }
        .confirmationDialog("Start the notebook?", isPresented: $confirmStart, titleVisibility: .visible) {
            Button("Start") { Task { await start() } }
        } message: {
            Text("Professor reads the course's files, writes an Introduction on the exam and proposes the topics. "
                 + "You OK the topics before anything is written. Writing them all costs about $1–1.50.")
        }
        .task { await load() }
        .refreshable { await load() }
        .task(id: "\(notebook?.writing?.id ?? "")\(notebook?.busy == true)") {
            // While Professor works, follow the progress; the result lands in the course's chat too.
            func working() -> Bool { notebook?.writing != nil || notebook?.busy == true }
            guard working() else { return }
            while !Task.isCancelled, working() {
                try? await Task.sleep(for: .seconds(4))
                if let fresh = try? await env.api.notebookPage(course: course.id) { notebook = fresh }
                if let fresh = try? await env.api.notesWriter() { writer = fresh }
            }
        }
    }

    /// The course's study plan, or the offer to make one while an exam is ahead.
    @ViewBuilder private var planCard: some View {
        if let studyPlan {
            StudyPlanCard(plan: studyPlan, startsOpen: true) { self.studyPlan = $0 }
        } else if planLoaded, course.nextExam != nil, !written.isEmpty {
            MakeStudyPlanCard(course: course.id) { studyPlan = $0 }
        }
    }

    /// "11 topics · 59 questions · 33 files".
    private var summary: String {
        var parts: [String] = []
        if !written.isEmpty { parts.append(written.count == 1 ? "1 topic" : "\(written.count) topics") }
        let questions = bank?.questions ?? written.reduce(0) { $0 + ($1.questions ?? 0) }
        if questions > 0, !passed { parts.append("\(questions) questions") }
        if !lectures.isEmpty { parts.append(lectures.count == 1 ? "1 lecture" : "\(lectures.count) lectures") }
        if !files.isEmpty { parts.append(files.count == 1 ? "1 file" : "\(files.count) files") }
        return parts.isEmpty ? (notebook == nil ? " " : "Nothing here yet") : parts.joined(separator: " · ")
    }

    // MARK: Practice

    /// Quiz me, the practice exam, the formula sheet, the exercises and the mock exams, in a row.
    private var practiceChips: some View {
        let exercises = notebook?.exercises ?? 0, mocks = notebook?.mocks ?? 0
        let questions = written.contains { ($0.questions ?? 0) > 0 }
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Chip(title: "Study now", systemImage: "play.fill", style: .prominent, tint: Theme.study) { studyingNow = true }
                Chip(title: "Learn", systemImage: "graduationcap") { learning = true }
                if env.focus?.isOn != true {
                    Chip(title: "Focus", systemImage: "timer") {
                        focusing = FocusTarget(course: course.id, name: course.title)
                    }
                }
                if let bank, (bank.due ?? 0) + (bank.new ?? 0) > 0 {
                    Chip(title: (bank.due ?? 0) > 0 ? "\(bank.due ?? 0) due" : "\(bank.new ?? 0) new",
                         systemImage: "arrow.triangle.2.circlepath") {
                        studying = StudyTarget(course: course.id, name: course.title, due: true)
                    }
                }
                if questions {
                    Chip(title: "Quiz me", systemImage: "rectangle.on.rectangle.angled") {
                        studying = StudyTarget(course: course.id, name: course.title)
                    }
                    Chip(title: "Practice exam", systemImage: "checklist") { showPractice = true }
                }
                if (notebook?.formulas ?? 0) > 0 {
                    Chip(title: "Formulas", systemImage: "function") { page = .formulas }
                }
                if exercises > 0 {
                    Chip(title: "Exercises", systemImage: "pencil.and.ruler") { page = .exercises }
                }
                if mocks > 0 {
                    Chip(title: "Mock exams", systemImage: "doc.text.magnifyingglass") { page = .mocks }
                }
            }
            .padding(.horizontal, 16)
        }
        .padding(.horizontal, -16)
    }

    // MARK: How well you know it

    /// Each topic's questions and flashcards by how their last answer went, from the bank or the Study brief.
    private func mastery(_ topic: NotebookTopic) -> TopicMastery? {
        if let t = bank?.topics.first(where: { $0.id == topic.id }) {
            return TopicMastery(id: t.id, title: t.title, known: t.known ?? 0, learning: t.learning ?? 0, unseen: t.unseen ?? 0,
                                due: t.due, retention: t.retention)
        }
        return course.notebook?.mastery?.first { $0.id == topic.id }
    }

    @ViewBuilder private var knowledge: some View {
        if let notebook, notebook.started == true {
            let rows = passed ? [] : written.compactMap(mastery)
            DetailCard(written.isEmpty || passed ? "Notebook" : "How well you know it", note: passed ? nil : notebook.exam,
                       padding: 0) {
                if !rows.isEmpty {
                    MasteryBar(topics: rows).padding(16)
                    RowDivider(leading: 16)
                }
                if let intro = notebook.introduction, !intro.isEmpty {
                    Button { page = .introduction(intro) } label: {
                        LinkRow(title: "Introduction", detail: "The exam, how it's marked, the dates", icon: "graduationcap")
                    }
                    .buttonStyle(RowPress())
                }
                ForEach(topics) { topic in
                    RowDivider(leading: 16)
                    if topic.written == true {
                        Button { page = .topic(topic) } label: {
                            CourseTopicRow(topic: topic, mastery: passed ? nil : mastery(topic))
                        }
                            .buttonStyle(RowPress())
                    } else {
                        CourseTopicRow(topic: topic, mastery: nil)
                    }
                }
            }
        } else if notebook != nil {
            DetailCard("Notebook", note: "Notes by topic, built from this course's files and lectures, with exam-style "
                       + "questions and flashcards.") {
                Chip(title: "Start the notebook", systemImage: "book", style: .prominent, tint: Theme.study) { confirmStart = true }
                    .disabled(files.isEmpty && lectures.isEmpty)
            }
        }
    }

    private var reviewsCard: some View {
        DetailCard("Review sessions", note: "In your calendar. Professor offers a quiz on the topics when one starts. "
                   + "Press and hold one to focus on it now, or to cancel it.", padding: 0) {
            ForEach(Array((allReviews ? reviews : Array(reviews.prefix(3))).enumerated()), id: \.element.id) { index, session in
                if index > 0 { RowDivider() }
                StatusRow(Wire.parse(session.start).map { StudyDay.when($0) } ?? "Review",
                          detail: (["\(session.minutes) min"] + session.topics).joined(separator: " · ")) {
                    Image(systemName: "calendar").font(.title3).foregroundStyle(Theme.study)
                }
                .contextMenu {
                    Button("Focus on it now", systemImage: "timer") {
                        focusing = FocusTarget(course: course.id, name: course.title,
                                               topicTitle: session.topics.isEmpty ? nil : session.topics.joined(separator: ", "),
                                               review: session.id)
                    }
                    .disabled(env.focus?.isOn == true)
                    Button("Cancel the session", systemImage: "calendar.badge.minus", role: .destructive) {
                        Task { await cancel(session) }
                    }
                }
            }
            if reviews.count > 3, !allReviews {
                RowDivider()
                Button { withAnimation { allReviews = true } } label: {
                    Text("\(reviews.count - 3) more").font(.subheadline.weight(.medium)).foregroundStyle(Theme.study)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.vertical, 13)
                        .contentShape(Rectangle())
                }
                .buttonStyle(RowPress())
            }
        }
    }

    /// The course's summaries and formula sheets, shortest first: what to read before the exam (kept on the device).
    private var sheets: [StudyFile] {
        let list = files.isEmpty ? (course.sheets ?? []) : files.filter { $0.sheet == true }
        return list.sorted { ($0.pages ?? 0, $0.name.lowercased()) < ($1.pages ?? 0, $1.name.lowercased()) }
    }

    private var sheetsCard: some View {
        DetailCard("Sheets", padding: 0) {
            ForEach(Array(sheets.enumerated()), id: \.element.id) { i, sheet in
                if i > 0 { RowDivider(leading: 56) }
                Button { openFile = sheet } label: {
                    LinkRow(title: sheet.title, value: sheet.pages.map { $0 == 1 ? "1 page" : "\($0) pages" }, icon: "doc.text")
                }
                .buttonStyle(RowPress())
            }
        }
    }

    private var moreCard: some View {
        VStack(spacing: 0) {
            Button { Task { await openChat() } } label: {
                LinkRow(title: "Ask Professor", icon: "bubble.left.and.text.bubble.right")
            }
            .buttonStyle(RowPress())
            if !lectures.isEmpty {
                RowDivider(leading: 56)
                Button { page = .lectures } label: { LinkRow(title: "Lectures", value: "\(lectures.count)", icon: "waveform") }
                    .buttonStyle(RowPress())
            }
            if !files.isEmpty {
                RowDivider(leading: 56)
                Button { page = .files } label: { LinkRow(title: "Files", value: "\(files.count)", icon: "doc.richtext") }
                    .buttonStyle(RowPress())
            }
        }
        .card(padding: 0)
    }

    @ViewBuilder private func destination(_ page: Page) -> some View {
        switch page {
        case .introduction(let markdown):
            NotePage(title: "Introduction", markdown: markdown)
                .askingProfessor(course: course.id, source: AskSource(notebook: "introduction"))
        case .topic(let topic): TopicPageView(topic: topic, course: course)
        case .formulas:
            LoadedNotePage(title: "Formulas", subtitle: "Every topic's formulas, in the notebook's order") {
                try await env.api.formulas(course: course.id)
            }
            .askingProfessor(course: course.id, source: AskSource(notebook: "formulas"))
        case .exercises: ExercisesView(course: course, topics: topics)
        case .mocks: MockExamsView(course: course)
        case .lectures: CourseLecturesView(lectures: lectures)
        case .files: CourseFilesView(files: $files)
        }
    }

    // MARK: Actions

    private func load() async {
        do {
            async let nb = env.api.notebookPage(course: course.id)
            async let ls = env.api.lectures(course: course.id)
            async let fs = env.api.files(course: course.id)
            (notebook, lectures, files) = try await (nb, ls, fs)
            if let plans = try? await env.api.studyPlans(course: course.id) { // an older server has none
                studyPlan = plans.first
                planLoaded = true
            }
            reviews = (try? await env.api.reviewSessions(course: course.id)) ?? [] // an older server has none
            dates = try? await env.api.courseDates(course: course.id)
            #if DEBUG
            if env.settings.isPreview, UserDefaults.standard.string(forKey: "previewOpen") == "date:\(course.id)",
               editing == nil, let first = dates?.items.first(where: {
                   $0.past != true && $0.archived != true && CourseDatesCard.shown.contains($0.kind) }) {
                editing = .item(first)
            }
            #endif
            if notebook?.started == true { bank = try? await env.api.quizBank(course: course.id) }
            writer = try? await env.api.notesWriter()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func act(_ proposal: NotebookProposal, apply: Bool) async {
        do {
            if apply {
                _ = try await env.api.applyProposal(proposal.id, items: nil)
            } else {
                _ = try await env.api.declineProposal(proposal.id)
            }
            await load()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func readDates() async {
        do {
            dates = try await env.api.readCourseDates(course: course.id)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func findFigures() async {
        do {
            notebook = try await env.api.findFigures(course: course.id)
            note = ("Professor is looking at every slide. New figures go into the topics, and a note comes in the "
                    + "course chat.", "photo.on.rectangle")
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func writeExercises() async {
        do {
            notebook = try await env.api.writeExercises(course: course.id)
            note = ("Professor is writing exercises for every topic. The result comes in the course chat.", "pencil.and.ruler")
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func writeMock() async {
        do {
            notebook = try await env.api.writeMock(course: course.id)
            note = ("Professor is writing a mock exam like the real one. It comes in the course chat.",
                    "doc.text.magnifyingglass")
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func start() async {
        do {
            notebook = try await env.api.startNotebook(course: course.id)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// The course's chat, asked for when it has none yet.
    static func chat(for course: StudyCourse, api: APIClient) async throws -> String {
        if let chat = course.chat { return chat }
        return try await api.courseChat(course.id)
    }

    /// The course chat.
    private func openChat() async {
        do {
            push.route = .conversation(try await Self.chat(for: course, api: env.api))
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func cancel(_ session: ReviewSession) async {
        do {
            try await env.api.cancelReviewSession(session.id)
            withAnimation { reviews.removeAll { $0.id == session.id } }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func upload(_ url: URL, kind: Import) async {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        busy = kind == .pdf ? "Uploading \(url.lastPathComponent)…" : "Uploading the recording…"
        defer { busy = nil }
        do {
            switch kind {
            case .pdf:
                _ = try await env.api.uploadPDF(url, name: url.lastPathComponent, course: course.id)
            case .recording:
                let made = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .now
                _ = try await env.api.uploadRecording(url, type: Self.audioType(url), course: course.id, recordedAt: made)
            }
            await load()
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// The Content-Type the server takes for a recording, by its extension.
    static func audioType(_ url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "mp3": "audio/mpeg"
        case "wav": "audio/wav"
        case "aac": "audio/aac"
        case "mp4": "audio/mp4"
        default: "audio/m4a"
        }
    }
}

/// A row in a card that opens something: an icon in Professor's colour, the title, a count, the chevron.
private struct LinkRow: View {
    let title: String
    var detail: String?
    var value: String?
    let icon: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).font(.body.weight(.medium)).foregroundStyle(Theme.study).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.primary)
                if let detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 4)
            if let value { Text(value).foregroundStyle(.secondary) }
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .contentShape(Rectangle())
    }
}

/// The course's questions and flashcards in one bar, known, being learnt and not tried, with the counts under it.
private struct MasteryBar: View {
    let topics: [TopicMastery]

    var body: some View {
        let known = topics.reduce(0) { $0 + $1.known }, learning = topics.reduce(0) { $0 + $1.learning }
        let unseen = topics.reduce(0) { $0 + $1.unseen }, total = max(1, known + learning + unseen)
        VStack(alignment: .leading, spacing: 10) {
            GeometryReader { g in
                HStack(spacing: 2) {
                    ForEach([(known, TopicMastery.Level.known), (learning, .learning), (unseen, .unseen)], id: \.1) { count, level in
                        if count > 0 {
                            Rectangle().fill(level.color).frame(width: max(4, g.size.width * Double(count) / Double(total) - 2))
                        }
                    }
                }
                .clipShape(Capsule())
            }
            .frame(height: 10)
            HStack(spacing: 14) {
                legend(known, "known", .known)
                legend(learning, "learning", .learning)
                legend(unseen, "not tried", .unseen)
            }
            .font(.footnote)
        }
    }

    private func legend(_ count: Int, _ label: String, _ level: TopicMastery.Level) -> some View {
        HStack(spacing: 5) {
            Circle().fill(level.color).frame(width: 8, height: 8)
            Text("\(count)").fontWeight(.semibold).monospacedDigit()
            Text(label).foregroundStyle(.secondary)
        }
    }
}

private struct CourseTopicRow: View {
    let topic: NotebookTopic
    let mastery: TopicMastery?

    var body: some View {
        HStack(spacing: 12) {
            Circle().fill(mastery?.level.color ?? Color.primary.opacity(0.12)).frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 2) {
                Text(topic.title).foregroundStyle(topic.written == true ? .primary : .secondary)
                    .multilineTextAlignment(.leading)
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            if topic.written == true {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    private var detail: String {
        guard topic.written == true else { return "Not written yet" }
        var parts: [String] = []
        if let q = topic.questions, q > 0 { parts.append(q == 1 ? "1 question" : "\(q) questions") }
        if let c = topic.cards, c > 0 { parts.append(c == 1 ? "1 flashcard" : "\(c) flashcards") }
        if let m = mastery, m.known + m.learning > 0 { parts.append("\(m.known) of \(m.total) known") }
        return parts.isEmpty ? "Notes" : parts.joined(separator: " · ")
    }
}

/// A course's lectures, each opening its notes.
private struct CourseLecturesView: View {
    let lectures: [Lecture]

    var body: some View {
        List(lectures) { lecture in
            NavigationLink {
                LectureView(lecture: lecture).macPageBack()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(lecture.title ?? "Lecture").lineLimit(2)
                    Text(lecture.subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Lectures")
    }
}

/// A course's files, each opening as a PDF.
private struct CourseFilesView: View {
    @Binding var files: [StudyFile]
    @EnvironmentObject private var env: AppEnvironment
    @State private var open: StudyFile?
    @State private var error: String?

    var body: some View {
        List {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.footnote)
            }
            Section {
                ForEach(files) { file in
                    Button { open = file } label: {
                        HStack {
                            Image(systemName: file.sheet == true ? "doc.text" : "doc.richtext")
                                .foregroundStyle(file.sheet == true ? Theme.study : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(file.name).foregroundStyle(.primary).lineLimit(2)
                                Text(detail(file)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .contextMenu { sheetButton(file) }
                    .swipeActions { sheetButton(file).tint(Theme.study) }
                }
            } footer: {
                Text("Summaries and formula sheets are the course's Sheets, at the top of its page and kept on the device. Hold a file to add it or take it out.")
            }
        }
        .navigationTitle("Files")
        .sheet(item: $open) { PDFSheet(file: $0) }
    }

    private func sheetButton(_ file: StudyFile) -> some View {
        let on = file.sheet != true
        return Button(on ? "Add to Sheets" : "Remove from Sheets", systemImage: on ? "doc.text" : "minus.circle") {
            Task { await setSheet(file, on) }
        }
    }

    private func setSheet(_ file: StudyFile, _ on: Bool) async {
        do {
            let changed = try await env.api.setSheet(file.id, on)
            if let i = files.firstIndex(where: { $0.id == file.id }) { files[i].sheet = changed.sheet ?? on }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func detail(_ file: StudyFile) -> String {
        [file.sheet == true ? "Sheet" : nil, file.section.flatMap { $0.isEmpty ? nil : $0 }, file.pages.map { "\($0) pages" },
         file.scanned == true ? "scan" : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

/// A course's exercises, a set per topic, each opening with its solutions folded.
struct ExercisesView: View {
    let course: StudyCourse
    /// The notebook's topics: the written ones without a set can have one written.
    let topics: [NotebookTopic]
    @EnvironmentObject private var env: AppEnvironment
    @State private var sets: [ExerciseSet]?
    @State private var error: String?
    @State private var note: String?

    var body: some View {
        List {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.footnote)
            }
            if let note {
                Label(note, systemImage: "pencil.and.ruler").font(.footnote).foregroundStyle(.secondary)
            }
            if let sets {
                Section {
                    ForEach(sets) { set in
                        NavigationLink {
                            LoadedNotePage(title: set.topic.title, subtitle: detail(set)) {
                                try await env.api.exercises(set.id)
                            }
                            .askingProfessor(course: course.id, source: AskSource(topic: set.topic.id))
                            .macPageBack()
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(set.topic.title)
                                Text(detail(set)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions {
                            Button("Write again") { Task { await write([set.topic.id]) } }.tint(Theme.toggle)
                        }
                    }
                } footer: {
                    Text("Try each before opening its solution. Swipe a topic to have its exercises written again.")
                }
                if !missing.isEmpty {
                    Section {
                        Button { Task { await write(missing.map(\.id)) } } label: {
                            Label("Write exercises for \(missing.count) more topic\(missing.count == 1 ? "" : "s")",
                                  systemImage: "plus")
                        }
                    } footer: {
                        Text(missing.map(\.title).joined(separator: " · "))
                    }
                }
            } else if error == nil {
                SkeletonSections(sections: 1, rows: 4, mark: false)
            }
        }
        .navigationTitle("Exercises")
        .task { await load() }
        .refreshable { await load() }
    }

    private var missing: [NotebookTopic] {
        let have = Set((sets ?? []).map(\.topic.id))
        return topics.filter { $0.written == true && !have.contains($0.id) }
    }

    private func detail(_ set: ExerciseSet) -> String {
        let count = set.count ?? 0
        var parts = ["\(count) exercise\(count == 1 ? "" : "s")"]
        if let own = set.fromMaterial, own > 0 { parts.append("\(own) from the course's sheets") }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        do {
            sets = try await env.api.exerciseSets(course: course.id)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func write(_ topics: [String]) async {
        do {
            _ = try await env.api.writeExercises(course: course.id, topics: topics)
            note = "Professor is writing them. The result comes in the course chat."
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// A course's mock exams (docs/API.md, "Mock exams"): each opens to be taken like the real exam.
struct MockExamsView: View {
    let course: StudyCourse
    @EnvironmentObject private var env: AppEnvironment
    @State private var mocks: [MockExam]?
    @State private var misses: QuizMisses?
    @State private var taking: MockExam?
    @State private var error: String?
    @State private var note: String?

    var body: some View {
        List {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.footnote)
            }
            if let note {
                Label(note, systemImage: "doc.text.magnifyingglass").font(.footnote).foregroundStyle(.secondary)
            }
            if let misses, misses.answers > 0 {
                Section {
                    NavigationLink {
                        MissesView(course: course)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Label("Mistakes", systemImage: "xmark.circle")
                            Text("\(misses.right) of \(misses.answers) right · \(misses.stillWrong) still to get right")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text("From the practice rounds: the topics and the questions you miss most.")
                }
            }
            if let mocks {
                let papers = mocks.filter { $0.source != nil }, written = mocks.filter { $0.source == nil }
                if !papers.isEmpty {
                    Section {
                        ForEach(papers) { row($0) }
                    } header: {
                        Text("From the course")
                    } footer: {
                        Text("The course's own papers, copied as they are, with the answers worked out. Also in "
                             + "Obsidian, under Past exams.")
                    }
                }
                if !written.isEmpty {
                    Section {
                        ForEach(written) { row($0) }
                    } header: {
                        if !papers.isEmpty { Text("Written by Aide") }
                    } footer: {
                        Text("Like the real exam: its questions, time and scoring. Also in Obsidian, with the answers "
                             + "at the end, to do on paper.")
                    }
                }
                Section {
                    Button { Task { await write() } } label: {
                        Label(mocks.isEmpty ? "Write a mock exam" : "Write another", systemImage: "plus")
                    }
                } footer: {
                    Text("A new one asks other questions, over every topic.")
                }
            } else if error == nil {
                SkeletonSections(sections: 1, rows: 2, mark: false)
            }
        }
        .navigationTitle("Mock exams")
        .task { await load() }
        .refreshable { await load() }
        .macWindowCover(item: $taking, onDismiss: { Task { await load() } }) { mock in
            PracticeExamView(course: course.id, courseName: course.name, mock: mock)
        }
    }

    private func row(_ mock: MockExam) -> some View {
        Button { taking = mock } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(mock.title).foregroundStyle(.primary)
                    Text(detail(mock)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if let best = mock.best {
                    Text("\(best.points) / \(mock.points.points)").font(.subheadline).monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func detail(_ mock: MockExam) -> String {
        var parts = [mock.open > 0 ? "\(mock.mcq) multiple choice, \(mock.open) open" : "\(mock.count) questions"]
        if let minutes = mock.minutes { parts.append("\(minutes) min") }
        if let taken = mock.taken, taken > 0 { parts.append(taken == 1 ? "taken once" : "taken \(taken) times") }
        if let going = mock.going { parts.append("going: \(going.answered) of \(going.count) answered") }
        return parts.joined(separator: " · ")
    }

    private func load() async {
        do {
            mocks = try await env.api.mocks(course: course.id)
            misses = try? await env.api.quizMisses(course: course.id)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func write() async {
        do {
            _ = try await env.api.writeMock(course: course.id)
            note = "Professor is writing it. It comes in the course chat, and here."
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct TopicRow: View {
    let topic: NotebookTopic

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(topic.position). \(topic.title)")
            if let summary = topic.summary, !summary.isEmpty {
                Text(summary.markdown).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
    }
}

/// A proposal from Professor: what it would write, with Apply and Not now.
private struct ProposalCard: View {
    let proposal: NotebookProposal
    let act: (NotebookProposal, Bool) async -> Void
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(proposal.kind == "outline" ? "The topics, to write" : "New material", systemImage: "sparkles")
                .font(.headline)
            if let material = proposal.material, !material.isEmpty {
                Text("From " + material.joined(separator: ", ")).font(.subheadline).foregroundStyle(.secondary)
            }
            ForEach(proposal.items ?? []) { item in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(item.n). \(item.title)").font(.subheadline.weight(.semibold))
                        + Text(item.topic == nil ? "  new" : "").font(.caption.weight(.semibold)).foregroundColor(Theme.toggle)
                    if let add = item.add, !add.isEmpty {
                        Text(add.markdown).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Button {
                    run(true)
                } label: {
                    Text("Apply").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .foregroundStyle(Theme.onAccent)
                Button {
                    run(false)
                } label: {
                    Text("Not now").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            .disabled(working)
            .padding(.top, 4)
            Text("For only some of them, or with a note, answer in the chat.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private func run(_ apply: Bool) {
        working = true
        Task {
            await act(proposal, apply)
            working = false
        }
    }
}

private struct WritingRow: View {
    var title = "Writing the notes"
    var systemImage = "pencil.and.scribble"
    let progress: NotebookProgress?
    /// What Professor is doing now, from the server.
    var step: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: systemImage).font(.headline)
            if let progress, progress.total > 0 {
                ProgressView(value: Double(progress.done), total: Double(progress.total)).tint(Theme.toggle)
                Text("\(progress.done) of \(progress.total) topics").font(.caption).foregroundStyle(.secondary)
            } else {
                ProgressView().frame(maxWidth: .infinity, alignment: .leading)
            }
            if let step, !step.isEmpty {
                Text(step).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    .contentTransition(.numericText()).animation(.default, value: step)
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: Who writes the notes (docs/API.md, "Who writes the notes")

/// Settings → Claude plan: what runs on it (through Claude Code on the server) instead of OpenRouter, the notes
/// and the background work each on its own switch, and the plan's use.
struct NotesWriterView: View {
    @EnvironmentObject private var env: AppEnvironment
    @State private var writer: NotesWriter?
    @State private var error: String?

    var body: some View {
        Form {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.footnote)
            }
            if let writer {
                if let paused = writer.paused {
                    Section { WriterPauseCard(pause: paused) { self.writer = $0 } }
                }
                Section {
                    Picker("Write notes with", selection: Binding(get: { writer.engine }, set: { new in
                        Task { await set(new) }
                    })) {
                        Text("Your Claude plan").tag("claude")
                        Text("OpenRouter").tag("openrouter")
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    .disabled(writer.available == false)
                } header: {
                    Text("Notes")
                } footer: {
                    Text(writer.available == false
                         ? "Claude Code isn't installed on the server, so everything goes through OpenRouter."
                         : "Lecture notes, notebook pages and the slide scan. With your plan, Sonnet writes and Haiku "
                           + "reads, with no extra cost; when its limit is reached, Professor asks whether to wait or "
                           + "finish on OpenRouter (paid).")
                }
                if writer.background != nil {
                    Section {
                        Toggle("On your Claude plan", isOn: Binding(get: { writer.backgroundOnPlan }, set: { on in
                            Task { await setBackground(on ? "claude" : "openrouter") }
                        }))
                        .tint(Theme.toggle)
                        .disabled(writer.available == false)
                    } header: {
                        Text("Background work")
                    } footer: {
                        Text("Routines and watches, digests, mail drafts, chat titles and objectives. When the plan's "
                             + "limit is reached they carry on through OpenRouter (paid) until it resets, without "
                             + "asking. Chat always uses OpenRouter.")
                    }
                }
                if let usage = writer.usage {
                    Section("Your plan") {
                        if let w = usage.fiveHour { UsageRow(title: "5-hour window", window: w) }
                        if let w = usage.sevenDay { UsageRow(title: "This week", window: w) }
                    }
                }
                if let until = writer.openrouterUntil.flatMap(Wire.parse) {
                    Section {
                        Text("On OpenRouter until \(until.formatted(date: .omitted, time: .shortened)), when the plan resets.")
                            .foregroundStyle(.secondary)
                    }
                }
            } else if error == nil {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Your Claude plan")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        do { writer = try await env.api.notesWriter(); error = nil } catch { self.error = error.localizedDescription }
    }

    private func set(_ engine: String) async {
        do { writer = try await env.api.setNotesWriter(engine); error = nil } catch { self.error = error.localizedDescription }
    }

    private func setBackground(_ engine: String) async {
        do { writer = try await env.api.setBackgroundWorker(engine); error = nil } catch { self.error = error.localizedDescription }
    }
}

private struct UsageRow: View {
    let title: String
    let window: PlanWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int(((window.used ?? 0) * 100).rounded()))% used").foregroundStyle(.secondary)
            }
            ProgressView(value: min(max(window.used ?? 0, 0), 1)).tint((window.used ?? 0) > 0.85 ? .orange : Theme.toggle)
            if let resets = window.resets {
                Text("Resets \(resets.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

/// A notes job paused on the plan's limit: wait for the reset, or finish on OpenRouter until then.
struct WriterPauseCard: View {
    let pause: WriterPause
    let answered: (NotesWriter) -> Void
    @EnvironmentObject private var env: AppEnvironment
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Your Claude plan's limit is reached", systemImage: "pause.circle").font(.headline)
            Text(detail).font(.subheadline).foregroundStyle(.secondary)
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            HStack {
                Button("Wait for reset") { Task { await decide("wait") } }
                    .buttonStyle(.bordered)
                Button("Finish on OpenRouter") { Task { await decide("openrouter") } }
                    .buttonStyle(.borderedProminent).tint(Theme.toggle)
            }
            .disabled(busy)
        }
        .padding(.vertical, 4)
    }

    private var detail: String {
        let when = pause.resets.map { " It resets \($0.formatted(.relative(presentation: .named)))." } ?? ""
        return "The notes being written are paused." + when + " OpenRouter is paid."
    }

    private func decide(_ use: String) async {
        busy = true
        defer { busy = false }
        do { answered(try await env.api.decideWriter(use)) } catch { self.error = error.localizedDescription }
    }
}

/// What a course's practice rounds show: each topic's answers right, weakest first, and the questions missed most,
/// each opening to its answer, why, and the hint (docs/API.md, "Practice rounds").
struct MissesView: View {
    let course: StudyCourse
    @EnvironmentObject private var env: AppEnvironment
    @State private var misses: QuizMisses?
    @State private var error: String?

    var body: some View {
        List {
            if let error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.footnote)
            }
            if let misses {
                Section {
                    LabeledContent("Answers right", value: "\(misses.right) of \(misses.answers)")
                    LabeledContent("Questions still to get right", value: "\(misses.stillWrong)")
                    if let per = misses.perQuestion {
                        LabeledContent("Time a question", value: "\(paceText(per)) on average")
                    }
                }
                Section("By topic, weakest first") {
                    ForEach(misses.topics) { topic in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(topic.title)
                                Spacer()
                                if let per = topic.perQuestion {
                                    Text(paceText(per)).monospacedDigit().foregroundStyle(.tertiary)
                                }
                                Text("\(topic.right) of \(topic.answers)").monospacedDigit().foregroundStyle(.secondary)
                            }
                            ProgressView(value: Double(topic.right), total: Double(max(1, topic.answers)))
                                .tint(rate(topic) >= 0.75 ? Theme.study : rate(topic) >= 0.5 ? .yellow : .orange)
                        }
                    }
                }
                if !misses.missed.isEmpty {
                    Section {
                        ForEach(misses.missed) { MissedRow(item: $0) }
                    } header: {
                        Text("Missed most")
                    } footer: {
                        Text("A question missed comes back at the start of the next rounds until you get it right.")
                    }
                }
            } else if error == nil {
                SkeletonSections(sections: 2, rows: 3, mark: false)
            }
        }
        .navigationTitle("Mistakes")
        .task { await load() }
        .refreshable { await load() }
    }

    private func rate(_ topic: QuizMisses.Topic) -> Double { Double(topic.right) / Double(max(1, topic.answers)) }

    private func load() async {
        do {
            misses = try await env.api.quizMisses(course: course.id)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct MissedRow: View {
    let item: QuizMisses.Missed
    @State private var open = false
    @State private var hintOpen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.snappy) { open.toggle() }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.text.markdown).foregroundStyle(.primary).lineLimit(open ? nil : 3)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 6) {
                        Text("Missed \(item.missed) of \(item.asked)").foregroundStyle(.orange)
                        if item.lastRight { Label("right last time", systemImage: "checkmark").foregroundStyle(Theme.study) }
                        Text("· \(item.topic.title)").foregroundStyle(.secondary).lineLimit(1)
                    }
                    .font(.caption.weight(.medium))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                VStack(alignment: .leading, spacing: 8) {
                    Text("\(item.key)) \(item.keyText)".markdown).font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.study)
                    if !item.explanation.isEmpty {
                        Text(item.explanation.markdown).font(.subheadline).foregroundStyle(.secondary)
                    }
                    HintFold(hint: item.hint, open: $hintOpen)
                }
                .multilineTextAlignment(.leading)
                .transition(.opacity)
            }
        }
        .padding(.vertical, 2)
    }
}

struct MistakesPage: Hashable { let course: StudyCourse }

/// A course's practice rounds, first on the Study page: the next one to start (or carry on) a tap away, how many are
/// done, every round with how it went, and the Mistakes page.
struct PracticeRoundsCard: View {
    let course: StudyCourse
    let rounds: [MockExam]
    let misses: QuizMisses?
    let open: (MockExam) -> Void
    let mistakes: () -> Void
    @State private var showAll = false

    private var done: Int { rounds.filter(isDone).count }
    private var next: MockExam? { rounds.first { $0.going != nil } ?? rounds.first { !isDone($0) } }
    private func isDone(_ r: MockExam) -> Bool { (r.taken ?? 0) > 0 }

    /// "Round 1: Incorporation, shares, bonds" as "Round 1" and the rest.
    private func parts(_ r: MockExam) -> (String, String?) {
        guard let cut = r.title.range(of: ": ") else { return (r.title, nil) }
        return (String(r.title[..<cut.lowerBound]), String(r.title[cut.upperBound...]))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Label("Practice rounds", systemImage: "target")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.study)
                Text(course.title).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 8)
                Button {
                    withAnimation(.snappy) { showAll.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Text("\(done) of \(rounds.count) done")
                        Image(systemName: showAll ? "chevron.up" : "chevron.down").font(.caption2.weight(.bold))
                    }
                    .font(.caption.weight(.semibold)).monospacedDigit().foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            HStack(spacing: 3) {
                ForEach(rounds) { r in
                    Capsule().fill(isDone(r) ? Theme.study : r.going != nil ? Theme.study.opacity(0.55) : Theme.study.opacity(0.18))
                        .frame(height: r.id == next?.id ? 7 : 5)
                }
            }
            .frame(height: 7)
            if let next {
                upNext(next)
            } else {
                Label("Every round done. The mistakes are what's left to go over.", systemImage: "checkmark.seal.fill")
                    .font(.subheadline.weight(.medium)).foregroundStyle(Theme.study)
            }
            if let misses, misses.answers > 0 {
                chip(misses.stillWrong > 0 ? "Mistakes · \(misses.stillWrong) to fix" : "Mistakes",
                     symbol: "xmark.circle", action: mistakes)
            }
            if showAll {
                VStack(spacing: 0) {
                    ForEach(Array(rounds.enumerated()), id: \.element.id) { index, r in
                        if index > 0 { Divider().opacity(0.5) }
                        row(r)
                    }
                }
                .transition(.opacity)
            }
        }
        .card()
    }

    private func upNext(_ r: MockExam) -> some View {
        let (head, rest) = parts(r)
        return HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(r.going != nil ? "CARRY ON" : "NEXT")
                    .font(.caption2.weight(.bold)).tracking(0.8).foregroundStyle(.secondary)
                Text(head).font(.title2.weight(.bold))
                if let rest { Text(rest).font(.subheadline.weight(.medium)).foregroundStyle(.secondary) }
                Text(detail(r)).font(.caption).foregroundStyle(.tertiary).padding(.top, 2)
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 8)
            Button { open(r) } label: {
                Label(r.going != nil ? "Carry on" : "Start", systemImage: "play.fill")
                    .font(.body.weight(.semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 22).frame(height: 46)
                    .background(Theme.study, in: Capsule())
            }
            .buttonStyle(CardPress())
            .keyboardShortcut(.defaultAction)
        }
    }

    private func detail(_ r: MockExam) -> String {
        if let going = r.going { return "\(going.answered) of \(going.count) answered" }
        var bits = ["\(r.count) questions"]
        if let minutes = r.minutes { bits.append("\(minutes) min") }
        return bits.joined(separator: " · ")
    }

    private func row(_ r: MockExam) -> some View {
        let (head, rest) = parts(r)
        return Button { open(r) } label: {
            HStack(spacing: 10) {
                Image(systemName: isDone(r) ? "checkmark.circle.fill" : r.going != nil ? "circle.lefthalf.filled"
                      : r.id == next?.id ? "play.circle" : "circle")
                    .foregroundStyle(isDone(r) || r.going != nil || r.id == next?.id ? Theme.study : .secondary)
                    .frame(width: 20)
                Text(head).fontWeight(.semibold).foregroundStyle(.primary)
                if let rest { Text(rest).foregroundStyle(.secondary).lineLimit(1) }
                Spacer(minLength: 8)
                if let going = r.going {
                    Text("\(going.answered)/\(going.count)").foregroundStyle(Theme.study)
                } else if let s = r.last?.score {
                    Text("\(s.right)/\(s.right + s.wrong + s.blank)").foregroundStyle(.secondary)
                }
            }
            .font(.subheadline).monospacedDigit()
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
