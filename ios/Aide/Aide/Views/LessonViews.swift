import AVFoundation
import NaturalLanguage
import SwiftUI

/// A lesson (docs/API.md, "Lessons"): a topic taught a step at a time, Brilliant's way. The hook and goals, then each
/// step: read it (or listen: ElevenLabs on the server, else the device's voice), Got it (→) or Not quite (another
/// way to see it), ← back; Ask Professor about any step. Each step ends with its two questions (the multiple
/// choice, then the written one). At the end you explain the topic back in your own words and Professor says what stuck.
/// Professor writes the lesson the first time it's opened (a minute or so), on the Claude plan when it's on.
struct LessonView: View {
    let course: Int
    var courseName: String?
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @Environment(\.coverClose) private var coverClose
    @State private var topic: LessonTopicRef
    @State private var lesson: Lesson?
    @State private var error: String?
    @State private var practising: StudyTarget?
    /// "it" to read lessons in Italian (translated once, kept); "en": as written. One choice for every lesson.
    @AppStorage("lessonLang") private var lessonLang = "en"

    /// Straight to the step it was left at, when it's half done (Study now), instead of the start.
    var resume = false

    init(topic: LessonTopicRef, course: Int, courseName: String? = nil, resume: Bool = false) {
        self.course = course
        self.courseName = courseName
        self.resume = resume
        _topic = State(initialValue: topic)
    }

    /// Out of it: on the Mac it's a card in Aide's window, which `dismiss` doesn't close (`coverClose`).
    private func close() {
        if let coverClose { coverClose() } else { dismiss() }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let lesson, lesson.ready {
                    LessonRun(lesson: lesson, courseName: courseName, resume: resume,
                              next: { ref in withAnimation { self.lesson = nil; topic = ref } },
                              rewrite: { Task { await open(again: true) } },
                              restart: { Task { await open(restart: true) } },
                              practise: { practising = StudyTarget(course: course, name: courseName, topics: [topic.id]) },
                              close: { close() })
                        .id(lesson.id + (lesson.startedAt ?? "new"))
                } else {
                    waiting
                }
            }
            .navigationBarTitleDisplayMode(.inline)
        }
        .tint(Theme.study)
        .task(id: topic.id) { await open() }
        .task(id: lesson?.building == true) {
            // While Professor writes it, follow it.
            while !Task.isCancelled, lesson?.building == true {
                try? await Task.sleep(for: .seconds(3))
                if let fresh = try? await env.api.lesson(topic: topic.id, lang: lessonLang == "it" ? "it" : nil) {
                    withAnimation { lesson = fresh }
                }
            }
        }
        .macWindowCover(item: $practising) { target in
            StudySessionView(course: target.course, courseName: target.name, focus: target.topics,
                             afterFocus: target.afterFocus, due: target.due)
        }
    }

    private var waiting: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                TopBlock(topic.title, overline: courseName)
                if let lesson, lesson.status == "failed" {
                    ErrorCard(text: "Professor couldn't write this lesson. \(lesson.error ?? "")")
                    Chip(title: "Try again", systemImage: "arrow.clockwise", style: .prominent, tint: Theme.study) {
                        Task { await open() }
                    }
                } else if let error {
                    ErrorCard(text: error)
                    Chip(title: "Try again", systemImage: "arrow.clockwise") { Task { await open() } }
                } else if lesson?.building == true {
                    building
                } else {
                    ProgressView().frame(maxWidth: .infinity).card()
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
        .pageGlow(Theme.study)
        .toolbar { if coverClose == nil { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { close() } } } }
    }

    private var building: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ProgressView()
                Text("Professor is turning the notes into a lesson").font(.headline)
            }
            Text("Short steps to read, each with two questions to check you've got it. It takes a minute or so the first time, then it's kept.")
                .font(.subheadline).foregroundStyle(.secondary)
            if let until = lesson?.waiting.flatMap(Wire.parse) {
                Label("The Claude plan is at its limit: it goes on around \(until.formatted(date: .omitted, time: .shortened)), or in the course chat you can finish it on OpenRouter.",
                      systemImage: "hourglass")
                    .font(.footnote).foregroundStyle(.orange)
            }
        }
        .card()
    }

    private func open(again: Bool = false, restart: Bool = false) async {
        if again { withAnimation { lesson = nil } }
        do {
            let fresh = try await env.api.startLesson(topic: topic.id, again: again, restart: restart,
                                                      lang: lessonLang == "it" ? "it" : nil)
            withAnimation { lesson = fresh }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

extension LessonTopicRef: Identifiable {}

// MARK: Going through it

private struct LessonRun: View {
    @State var lesson: Lesson
    var courseName: String?
    var resume = false
    let next: (LessonTopicRef) -> Void
    let rewrite: () -> Void
    let restart: () -> Void
    let practise: () -> Void
    let close: () -> Void
    @Environment(\.coverClose) private var coverClose
    @EnvironmentObject private var env: AppEnvironment
    @StateObject private var voice = LessonVoice()
    @ObservedObject private var listener = LessonListener.shared
    #if os(iOS)
    @StateObject private var round = VoiceRound()
    @State private var rounding = false
    #endif

    /// `checkpoint(p)`: the two questions at the end of chapter `p` (`chapters`).
    enum Phase: Hashable { case intro, step(Int), checkpoint(Int), explain, result }
    @State private var phase = Phase.intro

    // The step on screen.
    @State private var anotherWay = false
    @State private var busy = false
    /// A chapter whose questions sent the user back to a step: Got it goes back to them.
    @State private var reviewing: Int?
    /// Focus for the arrow keys (the Mac, a keyboard on the iPad).
    @FocusState private var keys: Bool

    // A chapter's questions: picked once on the way in, kept while going back and forth.
    @State private var picked: [Pick] = []
    @State private var pickedChapter: Int?
    @State private var checkIndex = 0
    @State private var result: LessonCheckResult?
    @State private var written = ""
    @State private var asks: [LessonQA] = []
    @State private var asking = false
    @State private var question = ""
    @State private var error: String?
    @FocusState private var typing: Bool

    // The end.
    @State private var explanation = ""
    /// The steps whose key idea is shown under Explain it back (the titles are the cues).
    @State private var cuesOpen: Set<Int> = []

    // The language: the one chosen for lessons; translating while it's being done.
    @AppStorage("lessonLang") private var lessonLang = "en"
    @State private var translating = false

    private var steps: [LessonStep] { lesson.steps }
    private var chapters: [Range<Int>] { Self.chapters(steps.count) }

    /// A question: a step's number and its check's (looked up in the steps as shown, so EN | IT keeps to it).
    struct Pick: Hashable { let step: Int; let check: Int }

    private func question(_ pick: Pick) -> (step: LessonStep, check: LessonCheck)? {
        guard steps.indices.contains(pick.step - 1) else { return nil }
        let s = steps[pick.step - 1]
        return s.checks.first { $0.n == pick.check }.map { (s, $0) }
    }

    private var asked: (step: LessonStep, check: LessonCheck)? {
        checkIndex < picked.count ? question(picked[checkIndex]) : nil
    }

    /// The steps in chapters, each ending with its questions: a chapter a step, so every step stops for its two
    /// questions (chapters of 4–5 asked too seldom: nothing between steps 6 and 10, 2026-11-30).
    static func chapters(_ count: Int) -> [Range<Int>] {
        (0..<max(count, 0)).map { $0..<$0 + 1 }
    }

    /// A chapter's two questions: one from each half of it, the first step not yet answered right in that half
    /// (else its last), each step's multiple choice (else its written one). A one-step chapter asks both of its checks.
    static func picks(_ chapter: ArraySlice<LessonStep>) -> [Pick] {
        func question(_ s: LessonStep) -> LessonCheck? { s.checks.first(where: \.isChoice) ?? s.checks.first }
        let all = Array(chapter)
        let halves = all.count >= 2 ? [Array(all[..<(all.count / 2)]), Array(all[(all.count / 2)...])] : [all]
        var out: [Pick] = halves.compactMap { half in
            let step = half.first { s in question(s).map { s.answers[String($0.n)]?.correct != true } ?? false }
                ?? half.last { question($0) != nil }
            return step.flatMap { s in question(s).map { Pick(step: s.n, check: $0.n) } }
        }
        if out.count == 1, let only = all.first(where: { $0.n == out[0].step }),
           let other = only.checks.first(where: { $0.n != out[0].check }) {
            out.append(Pick(step: only.n, check: other.n))
        }
        return out
    }

    /// On the Mac a lesson reads like a page: larger type, the buttons under the text's column, the column
    /// growing with the window (`lessonColumn`). `column` is the phone's (an iPad's) widest.
    #if os(macOS)
    private static let column: CGFloat = 860
    private static let reading = Font.title3
    private static let stepTitle = Font.title.bold()
    #else
    private static let column: CGFloat = 860
    private static let reading = Font.body
    private static let stepTitle = Font.title2.bold()
    #endif

    var body: some View {
        VStack(spacing: 0) {
            if listener.active { listening }
            if case .step(let i) = phase { bar(i) }
            if case .checkpoint(let p) = phase { bar(chapters[p].upperBound) }
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Color.clear.frame(height: 0).id("top")
                        switch phase {
                        case .intro: intro
                        case .step(let i): step(steps[i])
                        case .checkpoint(let p): checkpoint(p)
                        case .explain: explain
                        case .result: outcome
                        }
                        if let error { ErrorCard(text: error) }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    #if os(macOS)
                    .padding(.top, 28)
                    #endif
                    .lessonColumn(Self.column)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: phase) { scroll.scrollTo("top", anchor: .top); keys = true }
                .onChange(of: anotherWay) { if anotherWay { later { scroll.scrollTo("again", anchor: .top) } } }
                .onChange(of: result) { if result != nil { later { scroll.scrollTo("end", anchor: .bottom) } } }
                .onChange(of: checkIndex) { later { scroll.scrollTo("check", anchor: .top) } }
                .onChange(of: asks.count) { later { scroll.scrollTo("end", anchor: .bottom) } }
            }
        }
        .pageGlow(Theme.study)
        .toolbar {
            if coverClose == nil {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark") { voice.stop(); close() }
                }
            }
            #if os(iOS)
            ToolbarItem(placement: .principal) {
                Text(lesson.topic.title).font(.subheadline.weight(.semibold)).lineLimit(1)
            }
            #endif
        }
        .macSheetTitle(lesson.topic.title)
        .bottomBar { bottom.padding(.horizontal, 16).padding(.vertical, 8).lessonColumn(Self.column) }
        .sensoryFeedback(trigger: result) { _, new in
            guard let correct = new?.correct else { return nil }
            return correct ? .success : .error
        }
        .onAppear {
            // Opened to go on (Study now): the step it was left at, not the start.
            if resume, phase == .intro, !lesson.finished, lesson.at > 0, lesson.at < steps.count { phase = .step(lesson.at) }
        }
        .onDisappear { voice.stop() }
        #if os(iOS)
        .fullScreenCover(isPresented: $rounding, onDismiss: { Task { await roundEnded() } }) {
            VoiceRoundView(round: round, total: steps.count) { rounding = false }
        }
        #endif
        .lessonKeys($keys) { press in key(press) }
        .onChange(of: typing) { if !typing { keys = true } }
        .task { if lessonLang == "it", lesson.lang != "it" { await show("it") } }
    }

    // MARK: Language

    /// EN | IT: the lesson as written, or in Italian (translated the first time, ~20 s, then kept).
    private var langSwitch: some View {
        let shown = translating ? "it" : (lesson.lang ?? "en")
        return HStack(spacing: 0) {
            ForEach(["en", "it"], id: \.self) { code in
                Button { switchTo(code) } label: {
                    ZStack {
                        if translating && code == "it" {
                            ProgressView().controlSize(.small).tint(.white)
                        } else {
                            Text(code.uppercased()).font(.caption.weight(.bold))
                                .foregroundStyle(shown == code ? Color.white : Theme.study)
                        }
                    }
                    .frame(width: 34, height: 28)
                    .background(shown == code ? Theme.study : .clear, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(code == "it" ? "Italian" : "English")
            }
        }
        .padding(3)
        .background(Theme.study.opacity(0.14), in: Capsule())
        .disabled(translating || busy)
        .animation(.snappy, value: shown)
    }

    private func switchTo(_ code: String) {
        guard code != (lesson.lang ?? "en") else { return }
        lessonLang = code
        voice.stop()
        Task { await show(code) }
    }

    private func show(_ code: String) async {
        translating = code == "it"
        defer { translating = false }
        do {
            let fresh = code == "it" ? try await env.api.translateLesson(lesson.id, lang: "it")
                : try await env.api.lesson(topic: lesson.topic.id)
            var kept = fresh
            kept.next = fresh.next ?? lesson.next
            withAnimation(.snappy) { lesson = kept }
            error = nil
        } catch {
            if code == "it" { lessonLang = "en" }
            self.error = error.localizedDescription
        }
    }

    private func later(_ action: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { withAnimation(.snappy) { action() } }
    }

    /// The steps as segments: done, this one, to come.
    private func bar(_ i: Int) -> some View {
        HStack(spacing: 4) {
            ForEach(steps.indices, id: \.self) { n in
                Capsule().fill(n < i ? Theme.study : n == i ? Theme.study.opacity(0.5) : Theme.chip)
                    .frame(height: 5)
            }
        }
        .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 8)
        .lessonColumn(Self.column)
        .animation(.snappy, value: i)
    }

    // MARK: Listening

    /// The whole lesson read aloud, from the step on screen (the start from the intro).
    private func listen() {
        voice.stop()
        var step: Int?
        if case .step(let i) = phase { step = i + 1 }
        listener.listen(lesson.id, lang: lesson.lang, title: lesson.topic.title, from: step, api: env.api)
    }

    /// While the whole lesson plays (this one or another): where it is, a chapter back or on, the speed, stop.
    private var listening: some View {
        let chapters = listener.audio?.chapters ?? []
        let here = chapters.indices.contains(listener.chapter) ? chapters[listener.chapter] : nil
        let other = !listener.isOn(lesson.id, lang: lesson.lang)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: "headphones").font(.body.weight(.semibold)).foregroundStyle(Theme.study)
                Menu {
                    ForEach(chapters.indices, id: \.self) { i in
                        Button(chapters[i].step == 0 ? "Introduction" : "\(chapters[i].step). \(chapters[i].title)") {
                            listener.go(to: i)
                        }
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(other ? listener.title.uppercased()
                             : here.map { $0.step == 0 ? "INTRODUCTION" : "STEP \($0.step) OF \(steps.count)" } ?? "LISTENING")
                            .font(.caption2.weight(.semibold)).tracking(0.5).foregroundStyle(Theme.study).lineLimit(1)
                        Text(listener.loading ? "Making the audio: the first time takes up to half a minute"
                             : listener.error ?? here?.title ?? "")
                            .font(.subheadline.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
                            .multilineTextAlignment(.leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain)
                .disabled(chapters.isEmpty)
                if listener.loading {
                    ProgressView().controlSize(.small)
                } else if listener.audio != nil {
                    Menu {
                        ForEach(LessonListener.rates, id: \.self) { r in
                            Button { listener.rate = r } label: {
                                if r == listener.rate { Label(Self.rateText(r), systemImage: "checkmark") } else { Text(Self.rateText(r)) }
                            }
                        }
                    } label: {
                        Text(Self.rateText(listener.rate)).font(.caption.weight(.bold).monospacedDigit())
                            .foregroundStyle(Theme.study)
                    }
                    .menuStyle(.button).buttonStyle(.plain).fixedSize()
                    .accessibilityLabel("Speed")
                    listenButton("backward.end.fill", "Back a step") { listener.back() }
                    listenButton(listener.playing ? "pause.fill" : "play.fill", listener.playing ? "Pause" : "Play") {
                        voice.stop()
                        listener.toggle()
                    }
                    listenButton("forward.end.fill", "Next step") { listener.forward() }
                }
                listenButton("xmark", "Stop listening") { listener.stop() }
            }
            if listener.duration > 0 {
                ProgressView(value: min(listener.position, listener.duration), total: listener.duration)
                    .tint(Theme.study)
            }
        }
        .padding(12)
        .background(Theme.study.opacity(0.1), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 16).padding(.bottom, 8)
        .lessonColumn(Self.column)
    }

    private func listenButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.body.weight(.semibold)).foregroundStyle(Theme.study)
                .frame(width: 32, height: 32).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private static func rateText(_ r: Float) -> String {
        r == r.rounded() ? "\(Int(r))×" : "\(String(format: "%g", r))×"
    }

    // MARK: Intro

    private var intro: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack { Spacer(); langSwitch }
            TopBlock(lesson.topic.title, overline: courseName) {
                Text("\(steps.count) steps · about \(max(3, steps.count * 3)) min")
                    .font(.subheadline.weight(.medium)).foregroundStyle(Theme.study)
            }
            if let hook = lesson.hook, !hook.isEmpty {
                NoteText(markdown: hook).font(.title3)
            }
            if !lesson.goals.isEmpty {
                DetailCard("By the end") {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(lesson.goals, id: \.self) { goal in
                            Label { MathText.text(goal) } icon: {
                                Image(systemName: "target").foregroundStyle(Theme.study)
                            }
                        }
                    }
                }
            }
            if !listener.isOn(lesson.id, lang: lesson.lang) {
                VStack(alignment: .leading, spacing: 6) {
                    Chip(title: "Listen to the whole lesson", systemImage: "headphones", tint: Theme.study) { listen() }
                    Text("Every step read aloud, and its questions: a pause to think, then the answer. It goes on with the screen locked, and is kept for offline.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            #if os(iOS)
            VStack(alignment: .leading, spacing: 6) {
                Chip(title: "Voice round", systemImage: "waveform.and.mic", tint: Theme.study) { startRound(from: 1) }
                Text("Hands-free: each step read aloud, then its questions; you answer out loud and hear if it's right.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            #endif
            if lesson.stale == true {
                VStack(alignment: .leading, spacing: 10) {
                    Label("The notes changed since this lesson was written.", systemImage: "arrow.triangle.2.circlepath")
                        .font(.subheadline)
                    Chip(title: "Write it again", systemImage: "sparkles") { rewrite() }
                }
                .card()
            }
            if let explained = lesson.explained, lesson.finished {
                Button { withAnimation(.snappy) { phase = .result } } label: {
                    HStack {
                        VerdictBadge(verdict: explained.verdict)
                        Text("How it went last time").foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                    }
                    .card()
                }
                .buttonStyle(CardPress())
            }
        }
    }

    // MARK: A step

    private func step(_ s: LessonStep) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("STEP \(s.n) OF \(steps.count)").font(.caption.weight(.semibold)).tracking(0.5)
                        .foregroundStyle(Theme.study)
                    Text(s.title).font(Self.stepTitle)
                }
                .layoutPriority(1)  // the title wraps only when it must, not to make room for the switch
                Spacer()
                langSwitch
                #if os(iOS)
                roundButton(from: s.n)
                #endif
                speaker(s, "body", size: 40)
            }
            if let note = voice.note {
                Label(note, systemImage: "speaker.slash").font(.footnote).foregroundStyle(.secondary)
            }
            NoteText(markdown: s.body).font(Self.reading)
                .askingProfessor(course: nil, source: AskSource(lesson: lesson.id, step: s.n)) // #64
            if anotherWay {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("ANOTHER WAY TO SEE IT").font(.caption2.weight(.semibold)).tracking(0.5)
                            .foregroundStyle(Theme.study)
                        Spacer()
                        speaker(s, "again", size: 32)
                    }
                    NoteText(markdown: s.again).font(Self.reading)
                        .askingProfessor(course: nil, source: AskSource(lesson: lesson.id, step: s.n))
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.study.opacity(0.1), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .id("again")
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            askThread(s)
        }
    }

    #if os(iOS)
    /// A voice round from this step (`VoiceRound`): hands-free, answered out loud.
    private func roundButton(from step: Int) -> some View {
        Button { startRound(from: step) } label: {
            Image(systemName: "waveform.and.mic").font(.body.weight(.semibold)).foregroundStyle(Theme.study)
                .frame(width: 40, height: 40)
                .background(Theme.study.opacity(0.14), in: Circle())
        }
        .buttonStyle(CardPress())
        .accessibilityLabel("Voice round: answer out loud")
    }

    private func startRound(from step: Int) {
        voice.stop()
        listener.stop()
        rounding = true
        let id = lesson.id
        round.start(lesson, from: step, api: env.api) { done in
            guard done > lesson.at else { return }
            Task { _ = try? await env.api.lessonProgress(id, at: done) }
        }
    }

    /// After a voice round: the lesson again (its answers), at the step it reached.
    private func roundEnded() async {
        let reached = round.step
        round.stop()
        await show(lesson.lang ?? "en")
        if reached > 0, reached <= steps.count { withAnimation(.snappy) { phase = .step(reached - 1) } }
    }
    #endif

    /// Reads the step (or its other way) aloud; tapped while it reads, stops.
    private func speaker(_ s: LessonStep, _ part: String, size: CGFloat) -> some View {
        let key = LessonVoice.key(s.n, part, lesson.lang)
        let on = voice.playing == key
        return Button {
            let text = part == "again" ? s.again : LessonVoice.readable(s)
            listener.pause()
            voice.toggle(text, from: source(s.n, part),
                         next: part == "body" && s.n < steps.count ? source(s.n + 1, "body") : nil)
        } label: {
            ZStack {
                if on && voice.loading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: on ? "stop.fill" : "speaker.wave.2.fill")
                        .font((size < 40 ? Font.footnote : .body).weight(.semibold)).foregroundStyle(Theme.study)
                }
            }
            .frame(width: size, height: size)
            .background(Theme.study.opacity(0.14), in: Circle())
        }
        .buttonStyle(CardPress())
        .accessibilityLabel(on ? "Stop reading" : "Read it to me")
    }

    private func source(_ step: Int, _ part: String) -> LessonVoice.Source {
        LessonVoice.Source(api: env.api, lesson: lesson.id, step: step, part: part, lang: lesson.lang)
    }

    // MARK: A chapter's questions

    private func checkpoint(_ p: Int) -> some View {
        let chapter = chapters[p]
        return VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(picked.count > 1 ? "QUESTION \(checkIndex + 1) OF \(picked.count)" : "QUESTION")
                    .font(.caption.weight(.semibold)).tracking(0.5).foregroundStyle(Theme.study)
                Text(chapters.count == 1 ? "What you've just read"
                     : chapter.count == 1 ? "Step \(chapter.lowerBound + 1): \(steps[chapter.lowerBound].title)"
                     : "Steps \(chapter.lowerBound + 1)–\(chapter.upperBound)")
                    .font(Self.stepTitle)
            }
            if let asked {
                check(asked.step, asked.check).id("check")
            }
        }
    }

    @ViewBuilder private func askThread(_ s: LessonStep) -> some View {
        ForEach(Array(asks.enumerated()), id: \.offset) { _, qa in
            VStack(alignment: .leading, spacing: 10) {
                Text(qa.q).font(.subheadline.weight(.medium))
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Theme.chip, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                VStack(alignment: .leading, spacing: 6) {
                    Label("Professor", systemImage: "graduationcap.fill").font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.study)
                    NoteText(markdown: qa.a)
                }
                .card()
            }
        }
        if asking {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .bottom, spacing: 8) {
                    TextField("Ask about this step", text: $question, axis: .vertical)
                        .lineLimit(1...5)
                        .focused($typing)
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(Theme.row, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        .overlay { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.line) }
                        .onSubmit { Task { await ask(s, question) } }
                    Button { Task { await ask(s, question) } } label: {
                        Image(systemName: "arrow.up").font(.body.weight(.bold)).foregroundStyle(.white)
                            .frame(width: 38, height: 38)
                            .background(Theme.study, in: Circle())
                    }
                    .buttonStyle(CardPress())
                    .disabled(busy || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if busy, !question.isEmpty || asks.isEmpty {
                    HStack(spacing: 10) { ProgressView(); Text("Professor is answering…").foregroundStyle(.secondary) }
                        .font(.subheadline)
                }
            }
            .transition(.opacity)
        } else {
            HStack(spacing: 8) {
                Chip(title: asks.isEmpty ? "Ask Professor" : "Ask more", systemImage: "questionmark.bubble") {
                    withAnimation(.snappy) { asking = true }
                    typing = true
                }
                Spacer()
            }
        }
    }

    private func check(_ s: LessonStep, _ c: LessonCheck) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("From step \(s.n): \(s.title)", systemImage: "text.book.closed")
                .font(.caption.weight(.semibold)).foregroundStyle(Theme.study).lineLimit(1)
            MathText.text(c.question, style: .title3).font(.title3.weight(.medium)).lineSpacing(3)
            if c.isChoice {
                VStack(spacing: 10) {
                    ForEach(c.options ?? [], id: \.letter) { option in
                        Button { Task { await answer(s, c, option.letter) } } label: {
                            LessonOptionRow(option: option, mark: mark(option))
                        }
                        .buttonStyle(.plain)
                        .disabled(result != nil || busy)
                    }
                }
            } else {
                TextField("Your answer, in your own words", text: $written, axis: .vertical)
                    .lineLimit(3...8)
                    .padding(14)
                    .background(Theme.row, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay { RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.line) }
                    .disabled(result != nil || busy)
                if busy {
                    HStack(spacing: 10) { ProgressView(); Text("Professor is reading it…").foregroundStyle(.secondary) }
                }
            }
            if let result { verdict(result) }
        }
        .padding(.top, 6)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    private func mark(_ option: QuizOption) -> OptionRow.Mark {
        guard let result else { return .plain }
        if option.letter == result.key { return .key }
        return option.letter == result.answer ? .wrong : .plain
    }

    private func verdict(_ r: LessonCheckResult) -> some View {
        let right = r.correct == true, partly = !right && (r.awarded ?? 0) > 0, unmarked = r.correct == nil
        let color: Color = unmarked ? .secondary : right ? Theme.study : partly ? .yellow : .orange
        return VStack(alignment: .leading, spacing: 10) {
            Label(unmarked ? "Compare it with the answer" : right ? "Right" : partly ? "Partly right" : "Not quite",
                  systemImage: unmarked ? "text.magnifyingglass" : right ? "checkmark.circle.fill"
                  : partly ? "circle.lefthalf.filled" : "xmark.circle.fill")
                .font(.headline).foregroundStyle(color)
            if let feedback = r.feedback, !feedback.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    if !right, r.type == "choice" {
                        Text("WHY NOT \(r.answer)").font(.caption2.weight(.semibold)).tracking(0.5)
                            .foregroundStyle(.secondary)
                    }
                    MathText.text(feedback).font(.subheadline).lineSpacing(2)
                }
            }
            if !right, r.type == "choice", let key = r.key {
                let explained = [r.explanation, r.keyWhy].compactMap { $0 }.first { !$0.isEmpty }
                VStack(alignment: .leading, spacing: 6) {
                    Text("THE ANSWER IS \(key)").font(.caption2.weight(.semibold)).tracking(0.5)
                        .foregroundStyle(.secondary)
                    if let text = r.keyText, !text.isEmpty {
                        MathText.text(text).font(.subheadline.weight(.semibold)).lineSpacing(2)
                    }
                    if let explained { MathText.text(explained).font(.subheadline).lineSpacing(3) }
                }
                .padding(.top, 2)
            }
            if let expected = r.expected, !expected.isEmpty, !right {
                VStack(alignment: .leading, spacing: 4) {
                    Text("A GOOD ANSWER HAS").font(.caption2.weight(.semibold)).tracking(0.5).foregroundStyle(.secondary)
                    MathText.text(expected).font(.subheadline).lineSpacing(2)
                }
            }
            if !right, let weak = r.weakPrerequisite { WeakBasis(topic: weak) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    // MARK: Explaining it back

    private var explain: some View {
        VStack(alignment: .leading, spacing: 16) {
            TopBlock("Explain it back", overline: lesson.topic.title) {
                Text("In your own words, as if to a friend who missed the lesson. The best way to find what didn't stick. Tap the microphone on the keyboard to say it instead.")
                    .foregroundStyle(.secondary)
            }
            TextField("What this topic is about, and how it works…", text: $explanation, axis: .vertical)
                .lineLimit(6...16)
                .focused($typing)
                .padding(14)
                .background(Theme.row, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.line) }
                .disabled(busy)
            if busy {
                HStack(spacing: 10) { ProgressView(); Text("Professor is reading it…").foregroundStyle(.secondary) }.card()
            }
            if !steps.isEmpty { cues }
        }
    }

    /// The lesson's steps as cues, for a lesson read over an hour or two: the titles to jog the memory, a tap for the
    /// step's key idea (or all of them), to say more about each or just read again.
    private var cues: some View {
        let all = cuesOpen.count == steps.count
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("To jog your memory").font(.title3.weight(.bold))
                Spacer()
                Button(all ? "Hide all" : "Show all") {
                    withAnimation(.snappy) { cuesOpen = all ? [] : Set(steps.map(\.n)) }
                }
                .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.study).buttonStyle(.plain)
            }
            .padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(steps) { s in
                    if s.n > 1 { RowDivider(leading: 16) }
                    let open = cuesOpen.contains(s.n)
                    Button {
                        withAnimation(.snappy) {
                            if open { cuesOpen.remove(s.n) } else { cuesOpen.insert(s.n) }
                        }
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text("\(s.n)").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.study)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(s.title).foregroundStyle(.primary)
                                if open {
                                    MathText.text(s.keyIdea).font(.subheadline).foregroundStyle(.secondary)
                                        .lineSpacing(2)
                                        .transition(.opacity)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .multilineTextAlignment(.leading)
                            Image(systemName: open ? "chevron.up" : "chevron.down")
                                .font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(RowPress())
                }
            }
            .card(padding: 0)
            Text("Tap a step for its key idea. Try to recall it first; reading it is still worth it.")
                .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 4)
        }
    }

    // MARK: How it went

    private var outcome: some View {
        let explained = lesson.explained
        return VStack(alignment: .leading, spacing: 16) {
            Image(systemName: "checkmark.seal.fill").font(.system(size: 54)).foregroundStyle(Theme.study)
                .padding(.top, 16)
            TopBlock(headline(explained?.verdict), overline: lesson.topic.title) {
                if let feedback = explained?.feedback, !feedback.isEmpty {
                    MathText.text(feedback).foregroundStyle(.secondary)
                } else {
                    Text("All \(steps.count) steps done.").foregroundStyle(.secondary)
                }
            }
            if let explained {
                if !explained.got.isEmpty { points("What you got", explained.got, "checkmark.circle.fill", Theme.study) }
                if !explained.missing.isEmpty { points("To work on", explained.missing, "exclamationmark.circle.fill", .orange) }
                let review = explained.review.filter { $0 >= 1 && $0 <= steps.count }
                if !review.isEmpty {
                    DetailCard("Look at again", padding: 0) {
                        ForEach(Array(review.enumerated()), id: \.offset) { i, n in
                            if i > 0 { RowDivider(leading: 16) }
                            Button { open(step: n - 1) } label: {
                                HStack {
                                    Text("\(n)").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.study)
                                        .frame(width: 24)
                                    Text(steps[n - 1].title).foregroundStyle(.primary)
                                    Spacer()
                                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 16).padding(.vertical, 12)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(RowPress())
                        }
                    }
                }
            }
            DetailCard("The key ideas", padding: 0) {
                ForEach(steps) { s in
                    if s.n > 1 { RowDivider(leading: 16) }
                    Button { open(step: s.n - 1) } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text("\(s.n)").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.study).frame(width: 24)
                            MathText.text(s.keyIdea).foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .multilineTextAlignment(.leading)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(RowPress())
                }
            }
        }
    }

    private func headline(_ verdict: String?) -> String {
        switch verdict {
        case "solid": "You've got it"
        case "partly": "Nearly there"
        case "not_yet": "Not yet"
        default: "Lesson done"
        }
    }

    private func points(_ title: String, _ items: [String], _ symbol: String, _ color: Color) -> some View {
        DetailCard(title) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(items, id: \.self) { item in
                    Label { MathText.text(item) } icon: { Image(systemName: symbol).foregroundStyle(color) }
                }
            }
        }
    }

    // MARK: The bottom bar

    @ViewBuilder private var bottom: some View {
        switch phase {
        case .intro:
            VStack(spacing: 8) {
                if lesson.finished {
                    big("Go through it again", filled: true) { restart() }
                } else if lesson.at > 0, lesson.at < steps.count {
                    big("Go on from step \(lesson.at + 1)", filled: true) { open(step: lesson.at) }
                    small("Start over") { open(step: 0) }
                } else if lesson.at >= steps.count {
                    big("Explain it back", filled: true) { withAnimation(.snappy) { phase = .explain } }
                } else {
                    big("Start", filled: true) { open(step: 0) }
                }
            }
        case .step(let i):
            stepBar(steps[i], i)
        case .checkpoint(let p):
            checkpointBar(p)
        case .explain:
            VStack(spacing: 8) {
                big(busy ? "Reading…" : "Check my understanding", filled: true) { Task { await finish(explaining: true) } }
                    .disabled(busy || explanation.trimmingCharacters(in: .whitespacesAndNewlines).count < 20)
                small("Skip") { Task { await finish(explaining: false) } }.disabled(busy)
            }
        case .result:
            VStack(spacing: 8) {
                if let next = lesson.next {
                    big("Next: \(next.title)", filled: true) { self.next(next) }
                    HStack(spacing: 8) {
                        big("Practise this topic", filled: false) { practise() }
                        big("Done", filled: false) { close() }
                    }
                } else {
                    big("Practise this topic", filled: true) { practise() }
                    big("Done", filled: false) { close() }
                }
            }
        }
    }

    @ViewBuilder private func stepBar(_ s: LessonStep, _ i: Int) -> some View {
        if asking, !asks.isEmpty || !question.isEmpty || busy {
            big("Back to the step", filled: false) { withAnimation(.snappy) { asking = false; typing = false } }
        } else {
            HStack(spacing: 10) {
                round("chevron.left", label: i == 0 ? "Back to the start" : "Previous step") { back() }
                    .help("Previous step (←)")
                pill(anotherWay ? "Still not clear" : "Not quite", anotherWay ? "questionmark" : "arrow.uturn.left", .orange,
                     filled: false) {
                    voice.stop()
                    if anotherWay {
                        withAnimation(.snappy) { asking = true }
                        Task { await ask(s, "I still don't get it. Explain it differently, step by step, with a simple example.") }
                    } else {
                        withAnimation(.snappy) { anotherWay = true }
                    }
                }
                pill(reviewing != nil ? "Back to the questions" : anotherWay ? "Got it now" : "Got it",
                     reviewing != nil ? "arrow.uturn.forward" : "checkmark", Theme.study, filled: true) { forward() }
                    .help("Next (→)")
            }
        }
    }

    @ViewBuilder private func checkpointBar(_ p: Int) -> some View {
        let pick = asked
        if let result {
            HStack(spacing: 10) {
                if result.correct != true, let pick {
                    big("Step \(pick.step.n) again", filled: false) { review(pick.step.n - 1, from: p) }
                }
                big("Continue", filled: true) { forward() }
            }
        } else if let pick, !pick.check.isChoice {
            HStack(spacing: 10) {
                round("chevron.left", label: "Back to the step") { back() }
                big(busy ? "Reading…" : "Check", filled: true) { Task { await answer(pick.step, pick.check, written) } }
                    .disabled(busy || written.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } else {
            HStack(spacing: 10) {
                round("chevron.left", label: "Back to the step") { back() }.help("Back to the step (←)")
                big("Skip", filled: false) { nextQuestion() }.disabled(busy)
            }
        }
    }

    private func round(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.body.weight(.semibold)).foregroundStyle(Theme.study)
                .frame(width: 52, height: 52)
                .background(Theme.chip, in: Circle())
        }
        .buttonStyle(CardPress())
        .disabled(busy)
        .accessibilityLabel(label)
    }

    private func big(_ title: String, filled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).lineLimit(1)
                .font(.body.weight(.semibold)).foregroundStyle(filled ? .white : Theme.study)
                .frame(maxWidth: .infinity).frame(height: 52)
                .background(filled ? Theme.study : Theme.study.opacity(0.14), in: Capsule())
        }
        .buttonStyle(CardPress())
    }

    private func small(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).font(.subheadline.weight(.medium)).foregroundStyle(Theme.study)
            .frame(height: 30)
    }

    /// Filled: the step's main answer, in its colour; else a quiet one, its colour only on the symbol.
    private func pill(_ title: String, _ symbol: String, _ color: Color, filled: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label { Text(title).foregroundStyle(filled ? Color.white : Color.primary) } icon: {
                Image(systemName: symbol).foregroundStyle(filled ? Color.white : color)
            }
            .font(.body.weight(.semibold))
            .frame(maxWidth: .infinity).frame(height: 52)
            .background(filled ? color : Theme.chip, in: Capsule())
        }
        .buttonStyle(CardPress())
        .disabled(busy)
    }

    // MARK: Moving

    private func open(step i: Int) {
        voice.stop()
        withAnimation(.snappy) {
            anotherWay = false; asks = []; asking = false; question = ""; error = nil
            phase = .step(i)
        }
    }

    /// Got it, → or Return: the next step, the chapter's questions at its end, the explanation back after the last.
    private func forward() {
        switch phase {
        case .intro:
            if !lesson.finished, lesson.at >= steps.count {
                withAnimation(.snappy) { phase = .explain }
            } else {
                open(step: lesson.finished ? 0 : lesson.at)
            }
        case .step(let i):
            if let p = reviewing {
                reviewing = nil
                voice.stop()
                withAnimation(.snappy) { phase = .checkpoint(p) }
                return
            }
            save(at: max(lesson.at, i + 1))
            if let p = chapters.firstIndex(where: { $0.upperBound == i + 1 }), enter(p) { return }
            if i + 1 < steps.count { open(step: i + 1) } else { done() }
        case .checkpoint:
            if result != nil { nextQuestion() }
        default:
            break
        }
    }

    /// ← : the step before (the intro before the first); from the questions, the chapter's last step.
    private func back() {
        reviewing = nil
        switch phase {
        case .step(let i):
            if i > 0 { open(step: i - 1) } else { voice.stop(); withAnimation(.snappy) { phase = .intro } }
        case .checkpoint(let p):
            open(step: chapters[p].upperBound - 1)
        default:
            break
        }
    }

    /// Into chapter `p`'s questions: picked the first time, as they were when it's come back to. False: none to ask.
    private func enter(_ p: Int) -> Bool {
        if pickedChapter != p {
            let found = Self.picks(steps[chapters[p]])
            guard !found.isEmpty else { return false }
            picked = found
            pickedChapter = p
            checkIndex = 0; result = nil; written = ""
        }
        voice.stop()
        withAnimation(.snappy) { phase = .checkpoint(p) }
        return true
    }

    private func nextQuestion() {
        guard case .checkpoint(let p) = phase else { return }
        if checkIndex + 1 < picked.count {
            withAnimation(.snappy) { result = nil; written = ""; checkIndex += 1 }
            return
        }
        pickedChapter = nil
        let next = chapters[p].upperBound
        if next < steps.count { open(step: next) } else { done() }
    }

    /// A question missed: its step again, Got it back to the questions.
    private func review(_ i: Int, from p: Int) {
        open(step: i)
        withAnimation(.snappy) { anotherWay = true }
        reviewing = p
    }

    private func done() {
        voice.stop()
        withAnimation(.snappy) { phase = lesson.finished ? .result : .explain }
    }

    /// ← → and Return move; A–D (or 1–4) answer a multiple choice. Not while typing: the field has the keys then.
    private func key(_ press: KeyPress) -> KeyPress.Result {
        guard !typing, !busy else { return .ignored }
        switch press.key {
        case .rightArrow, .return:
            if case .checkpoint = phase, result == nil { return .ignored }
            guard phase != .explain, phase != .result else { return .ignored }
            forward()
            return .handled
        case .leftArrow:
            back()
            return .handled
        default:
            guard case .checkpoint = phase, result == nil, let pick = asked else { return .ignored }
            guard pick.check.isChoice, let options = pick.check.options else { return .ignored }
            let typed = press.characters.uppercased()
            let index = Int(typed).map { $0 - 1 } ?? options.firstIndex { $0.letter == typed }
            guard let index, options.indices.contains(index) else { return .ignored }
            Task { await answer(pick.step, pick.check, options[index].letter) }
            return .handled
        }
    }

    private func save(at: Int) {
        guard at != lesson.at else { return }
        lesson.at = at
        let id = lesson.id
        Task { _ = try? await env.api.lessonProgress(id, at: at) }
    }

    // MARK: Calls

    private func answer(_ s: LessonStep, _ c: LessonCheck, _ given: String) async {
        let given = given.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !given.isEmpty else { return }
        busy = true
        defer { busy = false }
        do {
            let got = try await env.api.checkLesson(lesson.id, step: s.n, check: c.n, answer: given, lang: lesson.lang)
            withAnimation(.snappy) { result = got }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func ask(_ s: LessonStep, _ text: String) async {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let answer = try await env.api.askLesson(lesson.id, step: s.n, question: text, history: asks)
            withAnimation(.snappy) {
                asks.append(LessonQA(q: text, a: answer))
                question = ""
            }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func finish(explaining: Bool) async {
        busy = true
        defer { busy = false }
        typing = false
        let text = explaining ? explanation.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        do {
            lesson = try await env.api.finishLesson(lesson.id, explanation: text, lang: lesson.lang)
            error = nil
            withAnimation(.snappy) { phase = .result }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// A choice in a lesson's check: its maths drawn (`inline=true`), marked once it's answered.
private struct LessonOptionRow: View {
    let option: QuizOption
    let mark: OptionRow.Mark

    var body: some View {
        HStack(spacing: 12) {
            Text(option.letter)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(mark == .plain ? Color.primary : .white)
                .frame(width: 28, height: 28)
                .background(badge, in: Circle())
            MathText.text(option.text).frame(maxWidth: .infinity, alignment: .leading).lineSpacing(2)
                .multilineTextAlignment(.leading)
            if mark == .key { Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Theme.study) }
            if mark == .wrong { Image(systemName: "xmark").fontWeight(.semibold).foregroundStyle(.orange) }
        }
        .padding(14)
        .background(mark == .plain ? Theme.row : badge.opacity(0.1), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(mark == .plain ? Theme.line : badge, lineWidth: mark == .plain ? 1 : 1.5)
        }
        .contentShape(Rectangle())
    }

    private var badge: Color {
        switch mark {
        case .plain: Theme.chip
        case .chosen, .key: Theme.study
        case .wrong: .orange
        }
    }
}

/// How the explanation back went, as a small coloured capsule.
struct VerdictBadge: View {
    let verdict: String?

    var body: some View {
        let (title, color): (String, Color) = switch verdict {
        case "solid": ("Got it", Theme.study)
        case "partly": ("Nearly", .yellow)
        case "not_yet": ("Not yet", .orange)
        default: ("Done", Theme.study)
        }
        Text(title).font(.caption.weight(.semibold)).foregroundStyle(color)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(color.opacity(0.15), in: Capsule())
    }
}

// MARK: Learn the course

/// A course's lessons in order: the one to learn next on top, then every written topic with how far its lesson got.
struct LearnPathView: View {
    let course: StudyCourse
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @Environment(\.coverClose) private var coverClose
    @State private var path: LessonPath?
    @State private var error: String?
    @State private var learning: LessonTopicRef?
    /// A topic tapped while what it builds on isn't known yet: asked first, never refused (#66).
    @State private var asking: LessonPathTopic?

    private var next: LessonPathTopic? { path?.topics.first { $0.id == path?.next } }

    private func open(_ t: LessonPathTopic) {
        if t.missing?.isEmpty == false, t.lesson?.finished != true { asking = t } else { learning = LessonTopicRef(id: t.id, title: t.title) }
    }

    private func names(_ topics: [QuizTopicRef]) -> String {
        topics.count < 2 ? topics.first?.title ?? "" : topics.dropLast().map(\.title).joined(separator: ", ") + " and " + topics.last!.title
    }

    /// Out of it: on the Mac it's a card in Aide's window, which `dismiss` doesn't close (`coverClose`).
    private func close() {
        if let coverClose { coverClose() } else { dismiss() }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    TopBlock("Learn", overline: course.title) {
                        Text("A lesson per topic, in order: read a short step, check you've got it, then on. Explain it back at the end.")
                            .foregroundStyle(.secondary)
                    }
                    if let error { ErrorCard(text: error) }
                    if let path {
                        if path.topics.isEmpty {
                            Text("No topics written yet. Lessons come from the notebook's topic pages.")
                                .foregroundStyle(.secondary).card()
                        } else {
                            if let next { upNext(next) } else { allDone }
                            topics(path.topics)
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
            .toolbar { if coverClose == nil { ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { close() } } } }
            .refreshable { await load() }
        }
        .tint(Theme.study)
        .task { await load() }
        .confirmationDialog(asking.map { "\($0.title) builds on \(names($0.missing ?? []))" } ?? "",
                            isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }),
                            titleVisibility: .visible, presenting: asking) { t in
            if let first = t.missing?.first {
                Button("Start \(first.title)") { learning = LessonTopicRef(id: first.id, title: first.title) }
            }
            Button("Go ahead with \(t.title)") { learning = LessonTopicRef(id: t.id, title: t.title) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("It isn't known yet, and this lesson leans on it.")
        }
        .macWindowCover(item: $learning, onDismiss: { Task { await load() } }) { topic in
            LessonView(topic: topic, course: course.id, courseName: course.title)
        }
    }

    private func upNext(_ t: LessonPathTopic) -> some View {
        Button { open(t) } label: {
            VStack(alignment: .leading, spacing: 10) {
                Text("UP NEXT").font(.caption.weight(.semibold)).tracking(0.5).foregroundStyle(.white.opacity(0.85))
                Text(t.title).font(.title2.bold()).foregroundStyle(.white).multilineTextAlignment(.leading)
                if let summary = t.summary {
                    MathText.text(summary).font(.subheadline).foregroundStyle(.white.opacity(0.85))
                        .lineLimit(3).multilineTextAlignment(.leading)
                }
                HStack {
                    Text(action(t)).font(.subheadline.weight(.semibold))
                    Image(systemName: "arrow.right")
                }
                .foregroundStyle(Theme.study)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.white, in: Capsule())
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .background(Theme.study, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
        .buttonStyle(CardPress())
    }

    private var allDone: some View {
        Label("Every topic's lesson is done. Go through any of them again, or practise.", systemImage: "checkmark.seal.fill")
            .foregroundStyle(Theme.study).card()
    }

    private func action(_ t: LessonPathTopic) -> String {
        guard let l = t.lesson else { return "Start" }
        if l.ready, l.at > 0, !l.finished, let count = l.count { return "Go on · step \(min(l.at + 1, count)) of \(count)" }
        return "Start"
    }

    private func topics(_ items: [LessonPathTopic]) -> some View {
        DetailCard("Topics", padding: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { i, t in
                if i > 0 { RowDivider(leading: 56) }
                Button { open(t) } label: {
                    HStack(spacing: 12) {
                        mark(t, i + 1).frame(width: 30)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(t.title).foregroundStyle(.primary).multilineTextAlignment(.leading)
                            Text(detail(t)).font(.footnote).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let verdict = t.lesson?.verdict { VerdictBadge(verdict: verdict) }
                        Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(RowPress())
            }
        }
    }

    @ViewBuilder private func mark(_ t: LessonPathTopic, _ n: Int) -> some View {
        if let l = t.lesson, l.finished {
            Image(systemName: "checkmark.circle.fill").font(.title3).foregroundStyle(Theme.study)
        } else if let l = t.lesson, l.building {
            ProgressView()
        } else if let l = t.lesson, l.at > 0, let count = l.count {
            ZStack {
                Circle().stroke(Theme.chip, lineWidth: 3)
                Circle().trim(from: 0, to: CGFloat(l.at) / CGFloat(max(count, 1)))
                    .stroke(Theme.study, style: StrokeStyle(lineWidth: 3, lineCap: .round)).rotationEffect(.degrees(-90))
            }
            .frame(width: 22, height: 22)
        } else {
            Text("\(n)").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                .frame(width: 26, height: 26).background(Theme.chip, in: Circle())
        }
    }

    private func detail(_ t: LessonPathTopic) -> String {
        var known = t.known + t.learning + t.unseen > 0 ? " · \(t.known) of \(t.known + t.learning + t.unseen) known" : ""
        if let missing = t.missing, !missing.isEmpty, t.lesson?.finished != true { known += " · after \(names(missing))" }
        guard let l = t.lesson else { return "Not written yet" + known }
        if l.building { return "Being written" }
        if l.status == "failed" { return "Couldn't be written · tap to try again" }
        let count = l.count ?? 0
        if l.finished { return "Done" + (l.stale == true ? " · the notes changed" : "") + known }
        if l.at > 0 { return "\(l.at) of \(count) steps" + known }
        return "\(count) steps · ready" + known
    }

    private func load() async {
        do {
            path = try await env.api.lessonPath(course: course.id)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: Reading it aloud

extension View {
    /// The lesson's keys on the Mac: focusable without a ring, so ← → reach it with nothing else focused. (The phone
    /// is left as it is: a focusable page there can take taps.)
    @ViewBuilder
    func lessonKeys(_ focus: FocusState<Bool>.Binding, _ action: @escaping (KeyPress) -> KeyPress.Result) -> some View {
        #if os(macOS)
        focusable()
            .focusEffectDisabled()
            .focused(focus)
            .onKeyPress(action: action)
            .onAppear { focus.wrappedValue = true }
        #else
        self
        #endif
    }
}

/// Reads a step aloud: ElevenLabs on the server (`GET /v1/lessons/{id}/speech`, made once and kept there), else the
/// best voice installed for its language (the step's `say`, the maths in words, when it has one). Once something has
/// been listened to, the next step's audio is fetched while this one plays.
@MainActor
final class LessonVoice: NSObject, ObservableObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    struct Source {
        let api: APIClient
        let lesson: String
        let step: Int
        let part: String
        let lang: String?
    }

    /// What's being read (or fetched to be): `key(step, part, lang)`.
    @Published private(set) var playing: String?
    @Published private(set) var loading = false
    /// Why the device's voice reads instead of ElevenLabs (its credits used up, it failed); nil when it's set up
    /// and working, or simply not set up.
    @Published private(set) var note: String?

    private let synthesizer = AVSpeechSynthesizer()
    private var player: AVAudioPlayer?
    private var job: Task<Void, Never>?
    private var made: [String: Data] = [:]
    private var order: [String] = []
    private var fetching: [String: Task<Data, Error>] = [:]
    /// The server has no ElevenLabs (503): the device's voice from then on.
    private var serverOff = false

    var speaking: Bool { playing != nil }

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// How fast a step is read: a little quicker than the voice's own pace.
    static let rate: Float = 1.25

    static func key(_ step: Int, _ part: String, _ lang: String?) -> String { "\(step)|\(part)|\(lang ?? "")" }

    func toggle(_ text: String, from source: Source, next: Source? = nil) {
        let key = Self.key(source.step, source.part, source.lang)
        if playing == key { stop() } else { speak(text, from: source, next: next) }
    }

    func speak(_ text: String, from source: Source, next: Source? = nil) {
        stop()
        let key = Self.key(source.step, source.part, source.lang)
        playing = key
        guard !serverOff else { onDevice(text); return }
        loading = made[key] == nil
        job = Task {
            do {
                let data = try await audio(source)
                guard !Task.isCancelled, playing == key else { return }
                try play(data)
                note = nil
                if let next { _ = try? await audio(next) }
            } catch {
                guard !Task.isCancelled, playing == key else { return }
                loading = false
                if case APIError.server(let status, let message) = error {
                    if status == 503 { serverOff = true } else {
                        note = status == 402 ? "ElevenLabs' credits are used up this month: the device's voice reads instead."
                            : "ElevenLabs didn't answer (\(message)): the device's voice reads instead."
                    }
                } else {
                    note = "ElevenLabs couldn't be reached: the device's voice reads instead."
                }
                onDevice(text)
            }
        }
    }

    func stop() {
        job?.cancel()
        job = nil
        player?.stop()
        player = nil
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        playing = nil
        loading = false
    }

    /// The MP3, from what this lesson already fetched (the last few), or from the server; one fetch per step at once.
    private func audio(_ s: Source) async throws -> Data {
        let key = Self.key(s.step, s.part, s.lang)
        if let data = made[key] { return data }
        let fetch = fetching[key] ?? Task { try await s.api.lessonSpeech(s.lesson, step: s.step, part: s.part, lang: s.lang) }
        fetching[key] = fetch
        defer { fetching[key] = nil }
        let data = try await fetch.value
        made[key] = data
        order.removeAll { $0 == key }
        order.append(key)
        if order.count > 6 { made[order.removeFirst()] = nil }
        return data
    }

    private func play(_ data: Data) throws {
        sessionForSpeech()
        let player = try AVAudioPlayer(data: data)
        player.delegate = self
        player.enableRate = true
        player.rate = Self.rate
        self.player = player
        loading = false
        if !player.play() { playing = nil }
    }

    private func onDevice(_ text: String) {
        let spoken = Self.spoken(text)
        guard !spoken.isEmpty else { playing = nil; return }
        sessionForSpeech()
        let utterance = AVSpeechUtterance(string: spoken)
        utterance.voice = VoiceController.bestVoice(for: Self.language(of: spoken))
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * 1.12)
        synthesizer.speak(utterance)
    }

    private func sessionForSpeech() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let done = ObjectIdentifier(player)
        Task { @MainActor in
            if let current = self.player, ObjectIdentifier(current) == done { self.player = nil; self.playing = nil }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in if self.player == nil, !self.loading { self.playing = nil } }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    }

    /// The text without figures, formulas on their own lines or LaTeX commands.
    /// A step as it's read: its text, with its first formula on its own line read as `say` (the formula in words)
    /// and the others left out, as the server reads it (speech.py).
    static func readable(_ s: LessonStep) -> String {
        guard let say = s.say?.trimmingCharacters(in: .whitespacesAndNewlines), !say.isEmpty,
              let formula = s.body.range(of: #"\$\$[\s\S]*?\$\$"#, options: .regularExpression) else { return s.body }
        return s.body.replacingCharacters(in: formula, with: "\n" + say + "\n")
    }

    static func spoken(_ text: String) -> String {
        var s = text.replacingOccurrences(of: #"!\[[^\]]*\]\([^)]*\)"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\$\$[\s\S]*?\$\$"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\\\(|\\\)|\$"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\\[A-Za-z]+"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"[{}_^]"#, with: " ", options: .regularExpression)
        return VoiceController.spokenText(s)
    }
    /// The language to read in: Italian or English, from the text.
    static func language(of text: String) -> String {
        let code = NLLanguageRecognizer.dominantLanguage(for: text)?.rawValue ?? "en"
        let system = AVSpeechSynthesisVoice.currentLanguageCode()
        if system.hasPrefix(code) { return system }
        return code == "it" ? "it-IT" : code == "en" ? "en-GB" : code
    }
}


extension View {
    /// A lesson's column: on the Mac 60% of the window, 700–1080 pt (a fixed 700 left most of a big window
    /// empty, 2026-12-01); elsewhere `pageColumn`.
    @ViewBuilder func lessonColumn(_ width: CGFloat) -> some View {
        #if os(macOS)
        frame(maxWidth: .infinity, alignment: .leading)
            .containerRelativeFrame(.horizontal) { w, _ in min(w, max(700, min(w * 0.6, 1080))) }
            .frame(maxWidth: .infinity)
        #else
        pageColumn(width)
        #endif
    }
}
