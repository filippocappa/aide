import AVFoundation
import SwiftUI

/// Dictation into the message box: tap the microphone, talk, tap again, and what you said lands in the box to edit
/// and send yourself. Nothing is sent to the agent. The server writes it down (`POST /v1/transcribe`, docs/API.md,
/// "Voice": an audio model on OpenRouter, Italian and English mixed included), so it works the same with live calls
/// off and on the Mac. The Watch's Talk page records with it too, and sends what was said (`WatchStore`).
@MainActor
final class Dictation: ObservableObject {
    enum State: Equatable { case idle, recording, transcribing }
    @Published private(set) var state = State.idle
    /// What the microphone hears, 20 times a second: its own object, so only the views that draw it redraw, not
    /// every view that asks whether dictation is on (the whole chat did, and the waveform stuttered).
    let meter = Meter()

    @Observable @MainActor
    final class Meter {
        /// 0…1 microphone loudness while recording.
        fileprivate(set) var level: CGFloat = 0
        /// How long it's been recording.
        fileprivate(set) var elapsed: TimeInterval = 0
        /// The waveform in the message box (#87): one bar of loudness, 0…1, every `barEvery`, oldest first, the
        /// last `barsKept`. Kept after stopping, for the box while it's written down; emptied at the next start.
        fileprivate(set) var bars: [CGFloat] = []
        /// How many bars since the start, those gone off the front included: bar `count - 1` is the newest.
        fileprivate(set) var count = 0
        /// When recording started: bar `i` is due at `started + (i + 1) * barEvery`, so the waveform slides at a
        /// steady pace whenever the timer fires.
        fileprivate(set) var started = Date.distantPast
        /// When it stopped: the waveform stands still from then.
        fileprivate(set) var stopped: Date?
    }

    static let barEvery: TimeInterval = 0.1
    static let barsKept = 96
    /// The message box that started this recording, the one that shows the waveform.
    private(set) var box: UUID?
    @Published var error: String?

    /// Set by AppEnvironment: a WAV recording to text, on the server.
    var transcribe: ((Data) async throws -> String)?

    #if os(watchOS)
    /// The Watch sends it through the phone, a few dozen KB at a time, so AAC: 3 KB a second. With no container
    /// (ADTS, what a file called .aac gets): an .m4a carries ~28 KB of padding, 1.5 s on that link (2026-12-29).
    static let longest: TimeInterval = 120
    static let type = "audio/aac"
    private static let format: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16000,
                                                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 24000]
    #else
    /// 16 kHz mono 16-bit WAV is 32 KB a second: the server takes up to 10 MB, so stop before five minutes.
    static let longest: TimeInterval = 290
    static let type = "audio/wav"
    private static let format: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000,
                                                AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                                                AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
    #endif
    /// The last recording wasn't written down (the server couldn't be reached): it's kept, for `retry()`.
    private(set) var unwritten = false

    private var recorder: AVAudioRecorder?
    private var timer: Timer?
    private var file: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(Self.type == "audio/wav" ? "dictation.wav" : "dictation.aac")
    }

    var isActive: Bool { state != .idle }

    /// Starts recording. False: the microphone isn't allowed (`error` says so) or wouldn't start.
    @discardableResult
    func start(in box: UUID? = nil) async -> Bool {
        guard state == .idle else { return false }
        error = nil
        unwritten = false
        guard await AVAudioApplication.requestRecordPermission() else {
            #if os(iOS)
            error = "Allow the microphone for Aide in iOS Settings."
            #elseif os(watchOS)
            error = "Allow the microphone for Aide in this Watch's Settings → Privacy & Security."
            #else
            error = "Allow the microphone for Aide in System Settings → Privacy & Security."
            #endif
            return false
        }
        do {
            #if !os(macOS)
            let session = AVAudioSession.sharedInstance()
            #if os(iOS)
            try session.setCategory(.record, mode: .measurement)
            #else
            try session.setCategory(.record, mode: .default) // the system's own gain: the wrist is far from the mouth
            #endif
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            #endif
            let recorder = try AVAudioRecorder(url: file, settings: Self.format)
            recorder.isMeteringEnabled = true
            guard recorder.record(forDuration: Self.longest) else { throw CocoaError(.fileWriteUnknown) }
            self.recorder = recorder
        } catch {
            self.error = "The microphone didn't start."
            deactivate()
            return false
        }
        state = .recording
        meter.elapsed = 0
        meter.bars = []
        meter.count = 0
        meter.started = Date()
        meter.stopped = nil
        loudest = 0
        self.box = box
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common) // on while something scrolls too
        self.timer = timer
        return true
    }

    /// What was said when it reached `longest` by itself, as if you'd tapped stop then.
    var onLimit: ((String) -> Void)?

    /// Stops and writes it down. The text, or nil when nothing was said or it failed (`error` says which).
    func stop() async -> String? {
        guard state == .recording, let recorder else { return nil }
        let seconds = recorder.currentTime
        finishRecording()
        guard seconds >= 0.4 else { // a tap, not a sentence
            state = .idle
            return nil
        }
        return await writeDown()
    }

    /// Stops without writing anything down.
    func cancel() {
        guard state == .recording else { return }
        finishRecording()
        state = .idle
        try? FileManager.default.removeItem(at: file)
    }

    /// Writes down the recording that couldn't be, as `stop()` would have.
    func retry() async -> String? {
        guard state == .idle, unwritten else { return nil }
        error = nil
        return await writeDown()
    }

    private func writeDown() async -> String? {
        state = .transcribing
        unwritten = false
        defer {
            state = .idle
            if !unwritten { try? FileManager.default.removeItem(at: file) }
        }
        guard let transcribe, let recording = try? Data(contentsOf: file) else { return nil }
        do {
            let text = try await transcribe(recording).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { error = "Didn't catch anything." }
            return text.isEmpty ? nil : text
        } catch {
            unwritten = true
            self.error = "Couldn't write it down. Try again."
            return nil
        }
    }

    private func tick() {
        guard let recorder else { return }
        guard recorder.isRecording else { // it reached `longest` and stopped by itself
            finishRecording()
            Task { if let text = await writeDown() { onLimit?(text) } }
            return
        }
        recorder.updateMeters()
        #if DEBUG && targetEnvironment(simulator)
        // `-fakeVoice YES`: a voice for looking at the meters where there's none.
        let t = recorder.currentTime
        let power = UserDefaults.standard.bool(forKey: "fakeVoice")
            ? Float(-30 + 14 * sin(t * 7) * sin(t * 1.9) + 5 * sin(t * 23)) : recorder.averagePower(forChannel: 0)
        #else
        let power = recorder.averagePower(forChannel: 0)
        #endif
        meter.level = CGFloat(min(1, max(0, (power + 50) / 50)))
        if Int(recorder.currentTime) != Int(meter.elapsed) { meter.elapsed = recorder.currentTime } // the clock
        loudest = max(loudest, Self.bar(power))
        // As many bars as are due by the clock, not by the ticks: after a tick that never came (a busy moment) the
        // waveform would stay a bar behind, and move in steps from then on.
        let due = Int((Date().timeIntervalSince(meter.started) + 0.002) / Self.barEvery)
        guard due > meter.count else { return }
        let missing = min(due - meter.count, Self.barsKept)
        meter.bars.append(contentsOf: Array(repeating: loudest, count: missing))
        if meter.bars.count > Self.barsKept { meter.bars.removeFirst(meter.bars.count - Self.barsKept) }
        meter.count = due
        loudest = 0
    }

    private var loudest: CGFloat = 0

    /// A bar's height from the meter's dB: a quiet room (about -45 dB and under) flat, a voice up to the top.
    static func bar(_ power: Float) -> CGFloat {
        let x = CGFloat(min(1, max(0, (power + 45) / 38)))
        return x < 0.06 ? 0 : min(1, x * x * 1.2 + x * 0.25)
    }

    private func finishRecording() {
        timer?.invalidate()
        timer = nil
        meter.stopped = Date()
        recorder?.stop()
        recorder = nil
        meter.level = 0
        deactivate()
    }

    private func deactivate() {
        #if !os(macOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}
