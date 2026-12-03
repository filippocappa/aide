import AVFoundation
import SwiftUI

/// Dictation into the message box: tap the microphone, talk, tap again, and what you said lands in the box to edit
/// and send yourself. Nothing is sent to the agent. The server writes it down (`POST /v1/transcribe`, docs/API.md,
/// "Voice": an audio model on OpenRouter, Italian and English mixed included), so it works the same with live calls
/// off and on the Mac.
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

    /// 16 kHz mono 16-bit WAV is 32 KB a second: the server takes up to 10 MB, so stop before five minutes.
    static let longest: TimeInterval = 290

    private var recorder: AVAudioRecorder?
    private var timer: Timer?
    private var file: URL { FileManager.default.temporaryDirectory.appendingPathComponent("dictation.wav") }

    var isActive: Bool { state != .idle }

    /// Starts recording. False: the microphone isn't allowed (`error` says so) or wouldn't start.
    @discardableResult
    func start(in box: UUID? = nil) async -> Bool {
        guard state == .idle else { return false }
        error = nil
        guard await AVAudioApplication.requestRecordPermission() else {
            #if os(iOS)
            error = "Allow the microphone for Aide in iOS Settings."
            #else
            error = "Allow the microphone for Aide in System Settings → Privacy & Security."
            #endif
            return false
        }
        do {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            #endif
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000,
                                           AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                                           AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
            let recorder = try AVAudioRecorder(url: file, settings: settings)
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
        ticks = 0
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

    private func writeDown() async -> String? {
        state = .transcribing
        defer {
            state = .idle
            try? FileManager.default.removeItem(at: file)
        }
        guard let transcribe, let wav = try? Data(contentsOf: file) else { return nil }
        do {
            let text = try await transcribe(wav).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { error = "Didn't catch anything." }
            return text.isEmpty ? nil : text
        } catch {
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
        let power = recorder.averagePower(forChannel: 0)
        meter.level = CGFloat(min(1, max(0, (power + 50) / 50)))
        if Int(recorder.currentTime) != Int(meter.elapsed) { meter.elapsed = recorder.currentTime } // the clock
        loudest = max(loudest, Self.bar(power))
        ticks += 1
        if Double(ticks) * 0.05 >= Self.barEvery - 0.001 { // the timer ticks every 50 ms: a bar every two
            meter.bars.append(loudest)
            if meter.bars.count > Self.barsKept { meter.bars.removeFirst(meter.bars.count - Self.barsKept) }
            meter.count += 1
            loudest = 0
            ticks = 0
        }
    }

    private var loudest: CGFloat = 0
    private var ticks = 0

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
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}
