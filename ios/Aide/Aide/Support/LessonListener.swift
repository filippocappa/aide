import AVFoundation
import Foundation
import MediaPlayer

/// The whole lesson to listen to (docs/API.md, "Lessons": `GET /v1/lessons/{id}/audio`): one recording made on the
/// server, the hook and goals, then each step and its checks (the question, a pause to think, the answer). Kept on the
/// device once fetched, so it plays offline (on the tram); it goes on with the screen locked or the lesson closed, with
/// the lock screen's controls (a chapter back or forward, scrubbing). One at a time, for the whole app.
@MainActor
final class LessonListener: ObservableObject {
    static let shared = LessonListener()

    /// The lesson being listened to (its id and language), its title, the recording.
    @Published private(set) var lesson: String?
    @Published private(set) var lang: String?
    @Published private(set) var title = ""
    @Published private(set) var audio: LessonAudio?
    @Published private(set) var playing = false
    /// Made or fetched for the first time.
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    @Published private(set) var position: Double = 0
    @Published var rate: Float = 1.25 {
        didSet { if playing { player?.rate = rate }; nowPlaying() }
    }

    static let rates: [Float] = [1, 1.25, 1.5, 1.75]

    private var player: AVPlayer?
    private var ticks: Any?
    private var ended: NSObjectProtocol?
    private var job: Task<Void, Never>?
    private var commands = false

    var active: Bool { lesson != nil }
    var duration: Double { audio?.durationS ?? 0 }

    func isOn(_ lesson: String, lang: String?) -> Bool { self.lesson == lesson && self.lang == lang }

    /// The chapter playing now (an index in `audio.chapters`).
    var chapter: Int {
        guard let chapters = audio?.chapters else { return 0 }
        return max(0, (chapters.lastIndex { $0.startS <= position + 0.25 }) ?? 0)
    }

    /// Starts the lesson (from `step`'s chapter, or the start), or plays or pauses it when it's already on. Paused,
    /// it asks the server first: the recording may have been made again meanwhile (the lesson's text or the voice
    /// changed), and then the new one plays from the same chapter.
    func listen(_ lesson: String, lang: String?, title: String, from step: Int?, api: APIClient) {
        if isOn(lesson, lang: lang), let current = audio {
            if playing {
                pause()
                return
            }
            let at = current.chapters.isEmpty ? nil : current.chapters[chapter].step
            loading = true
            job = Task {
                let fresh = try? await Self.fetch(lesson, lang: lang, api: api)
                guard !Task.isCancelled, isOn(lesson, lang: lang) else { return }
                loading = false
                if let (audio, file) = fresh, audio.id != current.id {
                    release()
                    start(audio, file: file, step: at)
                } else {
                    play()
                }
            }
            return
        }
        stop()
        self.lesson = lesson
        self.lang = lang
        self.title = title
        loading = true
        job = Task {
            do {
                let (audio, file) = try await Self.fetch(lesson, lang: lang, api: api)
                guard !Task.isCancelled, isOn(lesson, lang: lang) else { return }
                start(audio, file: file, step: step)
            } catch {
                guard !Task.isCancelled, isOn(lesson, lang: lang) else { return }
                loading = false
                self.error = Self.describe(error)
            }
        }
    }

    func toggle() { playing ? pause() : play() }

    func play() {
        guard let player else { return }
        session()
        if let audio, position >= audio.durationS - 0.5 { seek(to: 0) }
        player.playImmediately(atRate: rate)
        playing = true
        nowPlaying()
    }

    func pause() {
        player?.pause()
        playing = false
        nowPlaying()
    }

    func stop() {
        job?.cancel()
        job = nil
        release()
        lesson = nil
        lang = nil
        audio = nil
        playing = false
        loading = false
        error = nil
        position = 0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    /// To chapter `i` (clamped).
    func go(to i: Int) {
        guard let chapters = audio?.chapters, !chapters.isEmpty else { return }
        seek(to: chapters[min(max(i, 0), chapters.count - 1)].startS)
    }

    /// Back: to this chapter's start, or the one before when it has only just begun.
    func back() {
        guard let chapters = audio?.chapters, !chapters.isEmpty else { return }
        go(to: position - chapters[chapter].startS < 3 ? chapter - 1 : chapter)
    }

    func forward() {
        guard let chapters = audio?.chapters else { return }
        if chapter + 1 < chapters.count { go(to: chapter + 1) }
    }

    func seek(to seconds: Double) {
        position = max(0, min(seconds, duration))
        player?.seek(to: CMTime(seconds: position, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        nowPlaying()
    }

    // MARK: Fetching and keeping

    /// The recording's description and file: from the server (fetched once per recording, then kept), or, offline,
    /// the last one kept for this lesson.
    private static func fetch(_ lesson: String, lang: String?, api: APIClient) async throws -> (LessonAudio, URL) {
        let folder = try folder()
        let kept = folder.appendingPathComponent("\(lesson)-\(lang ?? "as-written").json")
        let audio: LessonAudio
        do {
            audio = try await api.lessonAudio(lesson, lang: lang)
        } catch APIError.transport(let why) {
            guard let data = try? Data(contentsOf: kept), let old = try? JSONDecoder().decode(LessonAudio.self, from: data),
                  FileManager.default.fileExists(atPath: file(old, in: folder).path) else { throw APIError.transport(why) }
            return (old, file(old, in: folder))
        }
        let mp3 = file(audio, in: folder)
        if !FileManager.default.fileExists(atPath: mp3.path) {
            let data = try await api.lessonAudioFile(audio.url)
            try data.write(to: mp3, options: .atomic)
        }
        // The one before for this lesson goes (its text changed).
        if let data = try? Data(contentsOf: kept), let old = try? JSONDecoder().decode(LessonAudio.self, from: data),
           old.id != audio.id {
            try? FileManager.default.removeItem(at: file(old, in: folder))
        }
        try? JSONEncoder().encode(audio).write(to: kept, options: .atomic)
        return (audio, mp3)
    }

    private static func folder() throws -> URL {
        let url = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("LessonAudio", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func file(_ audio: LessonAudio, in folder: URL) -> URL {
        folder.appendingPathComponent("\(audio.id).mp3")
    }

    private static func describe(_ error: Error) -> String {
        if case APIError.server(let status, let message) = error {
            switch status {
            case 503: return "Listening needs ElevenLabs on the server, and it isn't set up."
            case 402: return "ElevenLabs' credits are used up this month."
            default: return message
            }
        }
        return error.localizedDescription
    }

    // MARK: Playing

    /// The player let go, the lesson kept.
    private func release() {
        player?.pause()
        if let ticks { player?.removeTimeObserver(ticks) }
        ticks = nil
        if let ended { NotificationCenter.default.removeObserver(ended) }
        ended = nil
        player = nil
        playing = false
    }

    private func start(_ audio: LessonAudio, file: URL, step: Int?) {
        self.audio = audio
        loading = false
        error = nil
        let player = AVPlayer(url: file)
        player.automaticallyWaitsToMinimizeStalling = false
        self.player = player
        ticks = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) {
            [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.player === player else { return }
                let before = self.chapter
                self.position = time.seconds.isFinite ? time.seconds : 0
                if self.chapter != before { self.nowPlaying() }
            }
        }
        ended = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem,
                                                       queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.player === player else { return }
                self.playing = false
                self.position = self.duration
                self.nowPlaying()
            }
        }
        remoteCommands()
        if let step, let i = audio.chapters.firstIndex(where: { $0.step == step }) { go(to: i) }
        play()
    }

    private func session() {
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif
    }

    /// The lock screen's (and Control Center's, the Mac's Now Playing) title, place and rate.
    private func nowPlaying() {
        guard let audio, !audio.chapters.isEmpty else { return }
        let i = chapter
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: audio.chapters[i].title,
            MPMediaItemPropertyAlbumTitle: title,
            MPMediaItemPropertyArtist: "Professor",
            MPMediaItemPropertyPlaybackDuration: audio.durationS,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? Double(rate) : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(rate),
            MPNowPlayingInfoPropertyChapterNumber: i,
            MPNowPlayingInfoPropertyChapterCount: audio.chapters.count,
        ]
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
        #endif
    }

    private func remoteCommands() {
        guard !commands else { return }
        commands = true
        let center = MPRemoteCommandCenter.shared()
        func on(_ command: MPRemoteCommand, _ action: @escaping @MainActor (LessonListener, MPRemoteCommandEvent) -> Void) {
            command.isEnabled = true
            command.addTarget { [weak self] event in
                Task { @MainActor in
                    guard let self, self.player != nil else { return }
                    action(self, event)
                }
                return .success
            }
        }
        on(center.playCommand) { me, _ in me.play() }
        on(center.pauseCommand) { me, _ in me.pause() }
        on(center.togglePlayPauseCommand) { me, _ in me.toggle() }
        on(center.nextTrackCommand) { me, _ in me.forward() }
        on(center.previousTrackCommand) { me, _ in me.back() }
        on(center.changePlaybackPositionCommand) { me, event in
            if let event = event as? MPChangePlaybackPositionCommandEvent { me.seek(to: event.positionTime) }
        }
    }
}
