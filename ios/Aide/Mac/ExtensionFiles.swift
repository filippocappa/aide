import Foundation

/// What Aide and its browser extension (`Extension/`) tell each other, as small files in
/// ~/Library/Application Support/Aide/extension/: Aide writes `rules.json` (what holds on websites now), and each
/// browser's side writes `beats/<browser bundle ID>.json` (it's there, whether it runs in private windows, the page
/// it last stopped). Chrome, Arc and Brave reach them through Aide Guard's binary as their native messaging host
/// (`MacExtension.runHost`), Safari through the app extension's handler (`SafariExtension/`), which is sandboxed: hence
/// files, under a path its entitlements open, and the real home folder rather than its container.
enum ExtensionFiles {
    static var home: URL {
        if let dir = getpwuid(getuid())?.pointee.pw_dir { return URL(filePath: String(cString: dir), directoryHint: .isDirectory) }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    static var folder: URL { home.appending(path: "Library/Application Support/Aide/extension", directoryHint: .isDirectory) }
    static var rulesURL: URL { folder.appending(path: "rules.json") }
    static var beats: URL { folder.appending(path: "beats", directoryHint: .isDirectory) }

    /// What holds on websites now: a list each, its sites and the pages it lets through (`MacSites`).
    struct Rules: Codable, Equatable {
        var holds: [Hold] = []
    }

    struct Hold: Codable, Equatable {
        var title: String
        /// When it ends, in milliseconds since 1970 (for the extension's JavaScript); nil: with the Focus.
        var until: Double?
        var strict: Bool
        /// "lock", "limit", "focus" or "ration".
        var kind: String
        /// "youtube.com", "youtube.com/shorts", "youtube.com/" (the home page).
        var block: [String]
        var allow: [String]
        /// An allow list: every page but `allow`'s is held (`block` is empty).
        var only: Bool? = nil
    }

    /// A browser's side, written every few seconds while the extension runs there.
    struct Beat: Codable, Equatable {
        var browser: String
        /// The browser's process (Chromium: the host's parent); nil from Safari.
        var pid: Int32?
        /// Seconds since 1970.
        var at: Double
        /// The extension may run in private windows: nil when the browser doesn't say.
        var incognito: Bool?
        /// The extension went away (Chromium: the host's pipe closed: turned off, removed, the browser quit).
        var gone: Bool?
        var version: String?
        /// A page the extension stopped, and when: Pebble says why on the Mac.
        var tried: String?
        var triedAt: Double?
        /// The site the focused window's tab shows ("https://youtube.com/", never the page), when it was last said
        /// (extension 1.3+): what Aide counts there when the browser won't answer its own question (`MacBrowser`).
        var front: String?
        var frontAt: Double?
    }

    static func readRules() -> Data? { try? Data(contentsOf: rulesURL) }

    /// Written only when it changed, all at once.
    @discardableResult
    static func write(_ rules: Rules) -> Bool {
        guard let data = try? JSONEncoder.sorted.encode(rules), data != readRules() else { return false }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return (try? data.write(to: rulesURL, options: .atomic)) != nil
    }

    static func write(_ beat: Beat) {
        guard let data = try? JSONEncoder.sorted.encode(beat) else { return }
        try? FileManager.default.createDirectory(at: beats, withIntermediateDirectories: true)
        try? data.write(to: beats.appending(path: beat.browser + ".json"), options: .atomic)
    }

    static func readBeat(_ browser: String) -> Beat? {
        (try? Data(contentsOf: beats.appending(path: browser + ".json"))).flatMap { try? JSONDecoder().decode(Beat.self, from: $0) }
    }

    static func readBeats() -> [String: Beat] {
        let files = (try? FileManager.default.contentsOfDirectory(at: beats, includingPropertiesForKeys: nil)) ?? []
        var out: [String: Beat] = [:]
        for file in files where file.pathExtension == "json" {
            if let data = try? Data(contentsOf: file), let beat = try? JSONDecoder().decode(Beat.self, from: data) {
                out[beat.browser] = beat
            }
        }
        return out
    }

    /// The reply both sides send the extension: `{"type": "rules", "rules": {...}}`.
    static func rulesMessage(_ data: Data?) -> [String: Any] {
        let rules = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? ["holds": []]
        return ["type": "rules", "rules": rules, "at": Date().timeIntervalSince1970 * 1000]
    }

    /// A message from the extension, applied to the browser's beat: "hello", "beat", "front", "tried" (with "url");
    /// each may carry "front" (the site in front, "" for none).
    static func apply(_ message: [String: Any], to beat: inout Beat) {
        beat.at = Date().timeIntervalSince1970
        beat.gone = nil
        if let incognito = message["incognito"] as? Bool { beat.incognito = incognito }
        if let version = message["version"] as? String { beat.version = version }
        if let front = message["front"] as? String {
            beat.front = front.isEmpty ? nil : String(front.prefix(300))
            beat.frontAt = beat.at
        }
        if message["type"] as? String == "tried", let url = message["url"] as? String {
            beat.tried = String(url.prefix(2000))
            beat.triedAt = beat.at
        }
    }
}

extension JSONEncoder {
    static var sorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}
