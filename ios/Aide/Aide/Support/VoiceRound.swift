#if os(iOS)
import AudioToolbox
import AVFoundation
import UIKit

/// A lesson hands-free (2026-12-01): each step read aloud, then its multiple-choice checks: the question and its
/// options, a beep, the answer said out loud ("B", "la seconda", the option's words, "non lo so"), whether it was right
/// and why, and on to the next step. Everything said is ElevenLabs' (docs/API.md "Lessons": `/speech` with
/// `part=check|right|wrong|blank|unclear`); an answer is written down by `/v1/transcribe` and matched to an option on
/// the server (`/check/spoken`, no model call). "Ripeti" or "repeat" asks the question again, "stop" or "basta" ends it.
/// The screen stays on meanwhile (recording can't start with the phone locked).
@MainActor
final class VoiceRound: NSObject, ObservableObject, AVAudioPlayerDelegate {
    enum State: Equatable {
        case idle
        case loading
        case reading
        case asking
        case listening
        case marking
        case right
        case wrong
        case done
        case failed(String)
    }

    @Published private(set) var state = State.idle
    /// The step being gone through (its number), its title, and the check (its number, nil while reading).
    @Published private(set) var step = 0
    @Published private(set) var stepTitle = ""
    @Published private(set) var check: Int?
    @Published private(set) var question = ""
    /// What was heard last, as written down.
    @Published private(set) var heard = ""
    /// The microphone's level while listening, 0–1.
    @Published private(set) var level: CGFloat = 0
    @Published private(set) var score = (right: 0, asked: 0)

    private var lesson: Lesson?
    private var api: APIClient?
    private var job: Task<Void, Never>?
    private var player: AVAudioPlayer?
    private var finished: CheckedContinuation<Void, Never>?
    private var made: [String: Task<Data, Error>] = [:]
    private var recorder: AVAudioRecorder?
    private var file: URL { FileManager.default.temporaryDirectory.appendingPathComponent("voice-round.wav") }

    var running: Bool {
        switch state {
        case .idle, .done, .failed: false
        default: true
        }
    }

    /// From step `from` (1-based) to the end. `done(step)`: called after each step, its number (for the lesson's
    /// progress and the page).
    func start(_ lesson: Lesson, from: Int, api: APIClient, done: @escaping (Int) -> Void) {
        stop()
        self.lesson = lesson
        self.api = api
        score = (0, 0)
        UIApplication.shared.isIdleTimerDisabled = true
        job = Task { [weak self] in
            guard let self else { return }
            guard await AVAudioApplication.requestRecordPermission() else {
                state = .failed("Allow the microphone for Aide in iOS Settings to answer out loud.")
                return
            }
            do {
                try session()
                for s in lesson.steps where s.n >= from {
                    try await run(s)
                    done(s.n)
                }
                state = .done
            } catch is CancellationError {
            } catch {
                state = .failed(Self.describe(error))
            }
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    func stop() {
        job?.cancel()
        job = nil
        player?.stop()
        player = nil
        finished?.resume()
        finished = nil
        recorder?.stop()
        recorder = nil
        made.values.forEach { $0.cancel() }
        made = [:]
        if running { state = .idle }
        UIApplication.shared.isIdleTimerDisabled = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: A step

    private func run(_ s: LessonStep) async throws {
        step = s.n
        stepTitle = s.title
        check = nil
        question = ""
        let checks = s.checks.filter(\.isChoice)
        state = made[key(s.n, "body", nil)] == nil ? .loading : .reading
        prefetch(s.n, "body", nil)
        for c in checks { prefetch(s.n, "check", c.n) }
        try await say(s.n, "body", nil)
        if let next = lesson?.steps.first(where: { $0.n == s.n + 1 }) { prefetch(next.n, "body", nil) }
        for c in checks { try await ask(s, c) }
    }

    private func ask(_ s: LessonStep, _ c: LessonCheck) async throws {
        guard let lesson, let api else { return }
        check = c.n
        question = c.question
        heard = ""
        prefetch(s.n, "right", c.n)
        prefetch(s.n, "wrong", c.n)
        state = .asking
        try await say(s.n, "check", c.n)
        var tries = 0
        while true {
            try Task.checkCancellation()
            let said = try await listen()
            heard = said
            let plain = said.lowercased()
            if ["stop", "basta", "fermati", "fine"].contains(where: { plain.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) == $0 }) {
                throw CancellationError()
            }
            if plain.contains("ripet") || plain.contains("repeat") || plain.contains("di nuovo") || plain.contains("again") {
                state = .asking
                try await say(s.n, "check", c.n)
                continue
            }
            state = .marking
            var result: LessonCheckResult?
            if !said.isEmpty {
                do {
                    result = try await api.checkLessonSpoken(lesson.id, step: s.n, check: c.n, spoken: said, lang: lesson.lang)
                } catch APIError.server(let status, _) where status == 422 {
                    result = nil
                }
            }
            guard let result else {
                tries += 1
                if tries >= 3 {  // still not clear: the answer, and on
                    state = .wrong
                    score.asked += 1
                    try await say(s.n, "blank", c.n)
                    return
                }
                state = .asking
                try await say(s.n, "unclear", nil)
                continue
            }
            score.asked += 1
            if result.correct == true { score.right += 1 }
            state = result.correct == true ? .right : .wrong
            try await say(s.n, result.blank == true ? "blank" : result.correct == true ? "right" : "wrong", c.n)
            return
        }
    }

    // MARK: Speaking

    private func key(_ step: Int, _ part: String, _ check: Int?) -> String { "\(step)|\(part)|\(check ?? 0)" }

    private func prefetch(_ step: Int, _ part: String, _ check: Int?) {
        let k = key(step, part, check)
        guard made[k] == nil, let lesson, let api else { return }
        made[k] = Task { try await api.lessonSpeech(lesson.id, step: step, part: part, check: check, lang: lesson.lang) }
    }

    /// Plays a piece and waits for its end.
    private func say(_ step: Int, _ part: String, _ check: Int?) async throws {
        prefetch(step, part, check)
        guard let fetch = made[key(step, part, check)] else { return }
        let data = try await fetch.value
        try Task.checkCancellation()
        if state == .loading { state = .reading }
        let player = try AVAudioPlayer(data: data)
        player.delegate = self
        player.enableRate = true
        player.rate = LessonVoice.rate
        self.player = player
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            finished = done
            if !player.play() { finished = nil; done.resume() }
        }
        self.player = nil
        try Task.checkCancellation()
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.finished?.resume()
            self.finished = nil
        }
    }

    // MARK: Listening

    /// Records until a pause after the answer (or nothing said in 8 s, or 15 s in all), then writes it down.
    private func listen() async throws -> String {
        guard let api else { return "" }
        state = .listening
        AudioServicesPlaySystemSound(1113)
        try? await Task.sleep(for: .milliseconds(350))  // the beep isn't recorded
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000,
                                       AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                                       AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
        let recorder = try AVAudioRecorder(url: file, settings: settings)
        recorder.isMeteringEnabled = true
        guard recorder.record(forDuration: 15) else { throw CocoaError(.fileWriteUnknown) }
        self.recorder = recorder
        var floor: Float = -50, spoke: TimeInterval = 0, quiet: TimeInterval = 0, waited: TimeInterval = 0
        let tick: TimeInterval = 0.05
        while recorder.isRecording {
            try await Task.sleep(for: .milliseconds(50))
            recorder.updateMeters()
            let power = recorder.averagePower(forChannel: 0)
            level = CGFloat(max(0, min(1, (power + 50) / 40)))
            waited += tick
            if waited < 0.3 { floor = max(floor, power); continue }  // the room's own noise
            let voice = power > max(floor + 10, -42)
            if voice { spoke += tick; quiet = 0 } else { quiet += tick }
            if spoke >= 0.25, quiet >= 1.3 { break }  // said, then a pause
            if spoke < 0.25, waited >= 8 { break }  // nothing said
        }
        recorder.stop()
        self.recorder = nil
        level = 0
        AudioServicesPlaySystemSound(1114)
        try Task.checkCancellation()
        guard spoke >= 0.25, let wav = try? Data(contentsOf: file) else { return "" }
        state = .marking
        let text = try await api.transcribe(wav: wav, language: lesson?.lang ?? "en")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func session() throws {
        let s = AVAudioSession.sharedInstance()
        try s.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP, .allowBluetooth])
        try s.setActive(true)
    }

    private static func describe(_ error: Error) -> String {
        if case APIError.server(let status, let message) = error {
            switch status {
            case 503: return "Voice rounds need ElevenLabs on the server, and it isn't set up."
            case 402: return "ElevenLabs' credits are used up this month."
            default: return message
            }
        }
        return error.localizedDescription
    }
}
#endif

#if os(iOS)
import SwiftUI

/// The voice round on screen: where it is, what was heard, Stop. Opened over the lesson.
struct VoiceRoundView: View {
    @ObservedObject var round: VoiceRound
    let total: Int
    let close: () -> Void

    var body: some View {
        VStack(spacing: 28) {
            VStack(spacing: 6) {
                Text("VOICE ROUND · STEP \(round.step) OF \(total)")
                    .font(.caption.weight(.semibold)).tracking(0.5).foregroundStyle(Theme.study)
                Text(round.stepTitle).font(.title2.bold()).multilineTextAlignment(.center)
            }
            .padding(.top, 24)
            Spacer(minLength: 0)
            ZStack {
                Circle().fill(color.opacity(0.14))
                    .frame(width: 170, height: 170)
                    .scaleEffect(round.state == .listening ? 1 + round.level * 0.35 : 1)
                    .animation(.easeOut(duration: 0.1), value: round.level)
                if round.state == .loading || round.state == .marking {
                    ProgressView().controlSize(.large)
                } else {
                    Image(systemName: symbol).font(.system(size: 56, weight: .semibold)).foregroundStyle(color)
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            Text(status).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
            if round.check != nil, !round.question.isEmpty {
                MathText.text(round.question).font(.body).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).lineLimit(5)
            }
            if !round.heard.isEmpty {
                Text("Heard: “\(round.heard)”").font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).lineLimit(2)
            }
            Spacer(minLength: 0)
            Text("Answer with the letter, “la seconda”, the option's words or “non lo so”. Say “ripeti” to hear the question again, “stop” to end.")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button { round.stop(); close() } label: {
                Text(round.running ? "Stop" : "Close").font(.headline)
                    .frame(maxWidth: .infinity).padding(.vertical, 14)
                    .background(Theme.study.opacity(0.16), in: Capsule())
                    .foregroundStyle(Theme.study)
            }
            .buttonStyle(CardPress())
        }
        .padding(.horizontal, 24).padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background.ignoresSafeArea())
        .sensoryFeedback(trigger: round.state) { _, new in
            switch new {
            case .right: .success
            case .wrong: .error
            case .listening: .impact(weight: .light)
            default: nil
            }
        }
    }

    private var symbol: String {
        switch round.state {
        case .reading, .idle, .loading, .marking: "speaker.wave.2.fill"
        case .asking: "questionmark.bubble.fill"
        case .listening: "mic.fill"
        case .right: "checkmark.circle.fill"
        case .wrong: "xmark.circle.fill"
        case .done: "flag.checkered"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    private var color: Color {
        switch round.state {
        case .right: .green
        case .wrong: .orange
        case .failed: .orange
        case .listening: .red
        default: Theme.study
        }
    }

    private var status: String {
        switch round.state {
        case .idle: "Stopped"
        case .loading: "Getting the step ready…"
        case .reading: "Reading the step"
        case .asking: "Question \(round.check ?? 1)"
        case .listening: "Your turn: answer out loud"
        case .marking: "Checking…"
        case .right: "Right"
        case .wrong: "Not quite"
        case .done: "Done: \(round.score.right) of \(round.score.asked) right"
        case .failed(let why): why
        }
    }
}
#endif
