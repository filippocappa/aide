import Foundation

/// Practice rounds with no server (docs/API.md, "Practice rounds offline"). A round is multiple choice only, so the
/// device can take one by itself: each course's rounds come down with their keys whenever the Study page loads (kept
/// with the other replies, `OfflineRounds.key`), and when the server doesn't answer, a round starts from them, each
/// answer is checked against its key here, and the score is worked out as the server would. What's handed in waits
/// in `waiting` (a file, so it outlives the app) and goes up when the server answers again: a round taken wholly on
/// the device with `POST /v1/quizzes/offline`, one started on the server before it stopped with its own `finish`.
@MainActor
final class OfflineRounds: ObservableObject {
    static let shared = OfflineRounds()

    /// The key a course's rounds are kept under (`APIClient.cached`).
    static func key(_ course: Int) -> String { APIClient.offlineRoundsKey(course) }

    /// Rounds handed in on the device and not on the server yet, oldest first.
    @Published private(set) var waiting: [Handed] = []
    private var sending = false
    private let file: URL

    struct Handed: Codable, Identifiable, Equatable {
        /// The device's own id for the attempt ("o_…"), so the server records it once.
        let id: String
        let course: Int
        let mock: String
        /// A round started on the server before it stopped answering: finished there, with `finish`.
        var quiz: String?
        /// The questions as asked, by qkey (an offline round's; a server round's go by number).
        var questions: [String] = []
        /// Letters by question number, blank ones left out.
        let answers: [String: String]
        let seconds: [String: Double]
        let startedAt: Date
        let finishedAt: Date
    }

    init(file: URL? = nil) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Aide", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        self.file = file ?? base.appending(path: "offline-rounds.json")
        if let data = try? Data(contentsOf: self.file),
           let kept = try? JSONDecoder().decode([Handed].self, from: data) {
            waiting = kept
        }
    }

    // MARK: The rounds kept

    private var downloaded: Date?

    /// Brings every course's rounds down (a passed course's go), so they're on the device without the Study page being opened: each time
    /// the app comes forward, at most every 30 minutes, and only once Aide answered.
    func download(_ api: APIClient) async {
        if let downloaded, Date.now.timeIntervalSince(downloaded) < 1800 { return }
        guard let overview = try? await api.study() else { return }
        for course in overview.courses {
            // A passed course's rounds (and their keys) leave the device: they're on the server, and done with.
            if course.passed != nil { api.forget(Self.key(course.id)); continue }
            guard (try? await api.offlineRounds(course: course.id)) != nil else { return }
        }
        downloaded = .now
    }

    /// The course's rounds as they last came down, each with its keys.
    func rounds(course: Int, api: APIClient) -> [Quiz] {
        api.cached(Self.key(course), as: OfflineRoundList.self)?.0.rounds ?? []
    }

    /// The practice round `mock` as it last came down.
    func round(course: Int, mock: String, api: APIClient) -> Quiz? {
        rounds(course: course, api: api).first { $0.mock == mock }
    }

    /// Every question with its key the course's kept rounds have (the redos too), by qkey: what a round started on
    /// the server is checked against once the server stops answering.
    func keys(course: Int, api: APIClient) -> [String: QuizQuestion] {
        var out: [String: QuizQuestion] = [:]
        for round in rounds(course: course, api: api) {
            for q in round.questions where q.key != nil { if let k = q.qkey { out[k] = q } }
        }
        return out
    }

    /// The round as it's taken on the device: its own id and start, no keys showing.
    static func taking(_ round: Quiz) -> Quiz {
        var quiz = round
        quiz.id = "o_" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(16)
        quiz.startedAt = Wire.utc(.now)
        quiz.finishedAt = nil
        quiz.score = nil
        quiz.checked = []
        quiz.it?.id = quiz.id
        quiz.questions = round.questions.map { q in
            var bare = q
            bare.key = nil
            bare.explanation = nil
            bare.answer = nil
            bare.correct = nil
            return bare
        }
        return quiz
    }

    /// `question` answered, as `check` brings it back: with the kept key and why.
    static func checked(_ question: QuizQuestion, against keyed: QuizQuestion, answer: QuizAnswer?) -> QuizQuestion {
        var out = question
        if case .letter(let letter)? = answer { out.answer = letter } else { out.answer = nil }
        out.key = keyed.key
        out.explanation = keyed.explanation
        out.correct = out.answer != nil && out.answer == keyed.key
        out.weakPrerequisite = nil
        return out
    }

    /// The round handed in, as the results show it: every answer against its key, scored as the server scores a
    /// round (the redos left out, the topics weakest first), nothing to mark.
    static func finished(_ quiz: Quiz, keys: [String: QuizQuestion], answers: [Int: QuizAnswer]) -> Quiz {
        var out = quiz
        let scoring = quiz.scoring ?? QuizScoring(right: 1, wrong: -0.25, blank: 0)
        var right = 0, wrong = 0, blank = 0
        var points = 0.0, most = 0.0
        var topics: [String: (title: String, right: Int, wrong: Int, blank: Int)] = [:]
        out.questions = quiz.questions.map { q in
            guard let keyed = q.qkey.flatMap({ keys[$0] }) else { return q }
            let done = checked(q, against: keyed, answer: answers[q.n])
            if q.redo != true {
                var t = topics[q.topic.id] ?? (q.topic.title, 0, 0, 0)
                if done.answer == nil {
                    blank += 1; t.blank += 1; points += scoring.blank ?? 0
                } else if done.correct == true {
                    right += 1; t.right += 1; points += scoring.right
                } else {
                    wrong += 1; t.wrong += 1; points += scoring.wrong
                }
                most += scoring.right
                topics[q.topic.id] = t
            }
            return done
        }
        let byTopic = topics.map { QuizTopicScore(id: $0.key, title: $0.value.title, right: $0.value.right,
                                                  wrong: $0.value.wrong, blank: $0.value.blank) }
            .sorted { (Double($0.right) / Double(max($0.total, 1)), $0.title) < (Double($1.right) / Double(max($1.total, 1)), $1.title) }
        out.score = QuizScore(points: points, max: most, right: right, wrong: wrong, blank: blank, topics: byTopic,
                              grading: false)
        out.finishedAt = Wire.utc(.now)
        out.checked = []
        return out
    }

    // MARK: Waiting to be sent

    /// Keeps a round handed in on the device, and tries to send it at once.
    func hand(_ handed: Handed, api: APIClient) {
        waiting.append(handed)
        save()
        Task { await flush(api) }
    }

    /// Sends what's waiting, oldest first; stops at the first that can't reach the server (the rest wait too).
    func flush(_ api: APIClient) async {
        guard !sending, !waiting.isEmpty else { return }
        sending = true
        defer { sending = false }
        for item in waiting {
            do {
                if let quiz = item.quiz {
                    let answers = Dictionary(uniqueKeysWithValues: item.answers.compactMap { n, letter in
                        Int(n).map { ($0, QuizAnswer.letter(letter)) }
                    })
                    let seconds = Dictionary(uniqueKeysWithValues: item.seconds.compactMap { n, s in Int(n).map { ($0, s) } })
                    _ = try await api.finishQuiz(quiz, answers: answers, seconds: seconds, finishedAt: item.finishedAt)
                } else {
                    _ = try await api.sendOfflineRound(OfflineRoundBody(
                        clientId: item.id, course: item.course, mock: item.mock, questions: item.questions,
                        answers: item.answers, seconds: item.seconds, startedAt: Wire.utc(item.startedAt),
                        finishedAt: Wire.utc(item.finishedAt)))
                }
                drop(item)
            } catch APIError.server(let status, _) where status == 404 || status == 409 {
                drop(item) // there already (a finish that came through unanswered), or nothing left of it to record
            } catch {
                return // offline or the server's down: they wait for the next try
            }
        }
    }

    private func drop(_ item: Handed) {
        waiting.removeAll { $0.id == item.id }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(waiting) { try? data.write(to: file, options: .atomic) }
    }
}
