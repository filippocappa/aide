import AppKit

/// Aide's browser extension (`Extension/`, #30): while a lock, a limit, the Focus filter or a ration holds websites,
/// the extension stops their pages before they load (or, inside a site, the parts a list names: youtube.com/shorts)
/// and shows Aide's page instead. Chrome, Arc, Brave, Edge, Vivaldi, Opera and Dia take it unpacked from
/// `chromiumFolder` and talk to Aide Guard's own binary (`runHost`); Safari takes it from the app extension in Aide.app.
/// No way around it: while websites are held, a browser without the extension running (or not allowed in private
/// windows), and a browser that can't have it (Firefox), is closed (`MacShield`).
enum MacExtension {
    static let hostName = "app.aide.guard"
    /// From the `key` in `Extension/manifest.json`: the same ID wherever it's loaded from.
    static let chromeID = "lpbfldoidjmeccjbmclgfphaiekkmgjf"
    static let safari = "com.apple.Safari"

    /// The Chromium browsers, with their folder in ~/Library/Application Support (where the host manifest goes).
    static let chromium: [String: String] = [
        "com.google.Chrome": "Google/Chrome",
        "com.google.Chrome.beta": "Google/Chrome Beta",
        "com.google.Chrome.canary": "Google/Chrome Canary",
        "org.chromium.Chromium": "Chromium",
        "com.brave.Browser": "BraveSoftware/Brave-Browser",
        "com.microsoft.edgemac": "Microsoft Edge",
        "company.thebrowser.Browser": "Arc/User Data",
        "company.thebrowser.dia": "Dia/User Data",
        "com.vivaldi.Vivaldi": "Vivaldi",
        "com.operasoftware.Opera": "com.operasoftware.Opera",
    ]

    /// Browsers the extension can't reach: closed while websites are held.
    static let others: Set<String> = [
        "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly", "app.zen-browser.zen",
        "io.gitlab.librewolf-community", "com.kagi.kagimacOS", "com.duckduckgo.macos.browser",
        "org.torproject.torbrowser", "com.apple.SafariTechnologyPreview", "ai.perplexity.comet", "com.openai.atlas",
        "com.operasoftware.OperaGX", "com.sigmaos.sigmaos.macos", "net.imput.helium",
    ]

    static func isBrowser(_ id: String) -> Bool { id == safari || chromium[id] != nil || others.contains(id) }
    static func takesExtension(_ id: String) -> Bool { id == safari || chromium[id] != nil }

    /// The unpacked extension for the Chromium browsers (Load unpacked), copied from the app at each start.
    static var chromiumFolder: URL {
        ExtensionFiles.home.appending(path: "Library/Application Support/Aide/Browser extension", directoryHint: .isDirectory)
    }

    // MARK: Setting up

    /// The extension's files where Chrome loads them from, and the host manifest in each Chromium browser that's
    /// here, pointing at this binary. Only from /Applications (an Xcode build would point the browsers at
    /// DerivedData).
    static func install() {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath().path,
              executable.hasPrefix("/Applications/") else { return }
        let fm = FileManager.default
        let support = ExtensionFiles.home.appending(path: "Library/Application Support", directoryHint: .isDirectory)
        let manifest: [String: Any] = [
            "name": hostName,
            "description": "Aide Guard: what Screen Time holds on websites",
            "path": hostPath(executable),
            "type": "stdio",
            "allowed_origins": ["chrome-extension://\(chromeID)/"],
        ]
        if let data = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys]) {
            for folder in chromium.values {
                let base = support.appending(path: folder, directoryHint: .isDirectory)
                guard fm.fileExists(atPath: base.path) else { continue }
                let hosts = base.appending(path: "NativeMessagingHosts", directoryHint: .isDirectory)
                let file = hosts.appending(path: hostName + ".json")
                guard (try? Data(contentsOf: file)) != data else { continue }
                try? fm.createDirectory(at: hosts, withIntermediateDirectories: true)
                try? data.write(to: file, options: .atomic)
            }
        }
        copyExtension()
    }

    /// The Guard's binary, whichever of the two installed it (the app finds it inside its bundle).
    private static func hostPath(_ executable: String) -> String {
        if executable.contains("/AideGuard.app/") { return executable }
        return Bundle.main.bundleURL.appending(path: "Contents/Library/LoginItems/AideGuard.app/Contents/MacOS/AideGuard").path
    }

    /// `Extension/` from the bundle into `chromiumFolder`, when it differs (Chrome reloads it at its next start).
    private static func copyExtension() {
        let fm = FileManager.default
        let source = Bundle.main.url(forResource: "Extension", withExtension: nil)
            ?? Bundle.main.bundleURL.appending(path: "Contents/Library/LoginItems/AideGuard.app/Contents/Resources/Extension")
        guard let files = try? fm.contentsOfDirectory(atPath: source.path) else { return }
        let target = chromiumFolder
        try? fm.createDirectory(at: target, withIntermediateDirectories: true)
        for name in files {
            let from = source.appending(path: name), to = target.appending(path: name)
            guard let data = try? Data(contentsOf: from), (try? Data(contentsOf: to)) != data else { continue }
            try? data.write(to: to, options: .atomic)
        }
    }

    // MARK: Is it there

    /// A running browser's state while websites are held: fine, or why it has to close.
    enum State: Equatable {
        case fine
        case starting
        /// Safari's extension gone quiet while Safari sits in the background: macOS lets it sleep then. Not trusted
        /// (Aide Guard reads Safari's tabs itself meanwhile), but no reason to close Safari.
        case asleep
        case missing
        case noPrivate
        case cantHave
    }

    static func state(of app: NSRunningApplication, beats: [String: ExtensionFiles.Beat], now: Date = Date()) -> State {
        watchWakes()
        guard let id = app.bundleIdentifier else { return .fine }
        if others.contains(id) { return .cantHave }
        guard takesExtension(id) else { return .fine }
        let launched = app.launchDate ?? .distantPast
        guard let beat = beats[id], beat.gone != true, beat.at >= launched.timeIntervalSince1970 - 5 else {
            // A browser just opened: its extension starts with it (Safari's takes longer).
            return now.timeIntervalSince(launched) < (id == safari ? 40 : 25) ? .starting : .missing
        }
        // Chromium's host beats every 10 s while the extension runs; Safari's side wakes at least every minute. A
        // Mac asleep stopped them all: counted from when it woke, or every beat looked minutes old on waking.
        let age = now.timeIntervalSince1970 - max(beat.at, woke.timeIntervalSince1970)
        if id == safari {
            // Safari's beats come about once a minute, so 150 s of quiet is allowed (45 s, Chromium's, warned on
            // every ordinary gap: 2026-12-15 19:01). Past it: Safari puts its extensions to sleep while it's in the
            // background (2026-12-15: quiet from 18:14:56, then closed at 18:18 under Macro). Missing only once
            // Safari has been in front 150 s and still no beat.
            if age > 150 {
                guard app.isActive else { return .asleep }
                return now.timeIntervalSince(max(safariForward, woke)) > 150 ? .missing : .asleep
            }
        } else {
            if age > 45 { return .missing }
            if let pid = beat.pid, pid != app.processIdentifier { return .missing }
        }
        return beat.incognito == false ? .noPrivate : .fine
    }

    /// When this Mac last woke from sleep (or this process started): beats aren't missed before it.
    nonisolated(unsafe) static var woke = Date()
    private static let wakeWatch = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in woke = Date() }
    /// When Safari last came forward: its extension wakes with it, so a quiet one is counted from then.
    nonisolated(unsafe) static var safariForward = Date.distantPast
    private static let safariWatch = NSWorkspace.shared.notificationCenter.addObserver(
        forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if app?.bundleIdentifier == safari { safariForward = Date() }
    }
    /// Starts watching for wakes and Safari coming forward (once; the check itself starts it too).
    static func watchWakes() { _ = wakeWatch; _ = safariWatch }

    /// The first hour after this Mac first had the extension: time to turn it on before browsers without it close.
    static var settingUp: Bool { (0..<3600).contains(Date().timeIntervalSince(firstHad)) }

    /// When this Mac first had the extension, kept once in the defaults the app and the Guard share: by its folder's
    /// date alone, deleting the folder gave the hour again each time. An install from before that takes the oldest of
    /// what it left on disk.
    private static let firstHad: Date = {
        let key = "macExtensionSince"
        if let kept = MacGuard.defaults.object(forKey: key) as? Date { return kept }
        let made = [ExtensionFiles.folder, ExtensionFiles.beats, chromiumFolder].compactMap { folder in
            (try? FileManager.default.attributesOfItem(atPath: folder.path))?[.creationDate] as? Date
        }
        let first = made.min() ?? Date()
        MacGuard.defaults.set(first, forKey: key)
        return first
    }()

    /// How many of a Chromium browser's profiles Aide has heard the extension from, of those it has; nil when it's all
    /// of them, or can't be told. Each profile needs the extension turned on. Only for the Browsers tab: a page in a
    /// profile without it is left to `MacShield`'s look at the front tab, since a beat can't say which windows it's for.
    static func profiles(of id: String) -> (on: Int, all: Int)? {
        guard let folder = chromium[id] else { return nil }
        let state = ExtensionFiles.home.appending(path: "Library/Application Support/\(folder)/Local State")
        guard let data = try? Data(contentsOf: state),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let known = (json["profile"] as? [String: Any])?["info_cache"] as? [String: Any] else { return nil }
        let on = ExtensionFiles.profiles(of: id)
        return on > 0 && on < known.count ? (on, known.count) : nil
    }

    /// What Pebble says under the headline.
    static func note(_ state: State, browser: String) -> String? {
        switch state {
        case .missing: "Turn on Aide's extension in \(browser) to use it now"
        case .noPrivate: "Allow Aide's extension in \(browser)'s private windows"
        case .cantHave: "\(browser) can't have Aide's extension: use Safari or Chrome"
        case .fine, .starting, .asleep: nil
        }
    }

    // MARK: Stray copies of the Safari extension

    /// When the last look for stray copies ran (`dropStraySafariCopies`).
    nonisolated(unsafe) private static var strayLook = Date.distantPast

    /// Builds of Aide outside /Applications (Xcode's, or one a session left in a temporary folder) register their own
    /// copy of the Safari extension. Safari may then talk to one of them: its native messages fail ("Other version in
    /// use"), the beats stop, and while websites are held Safari gets closed (2026-12-15). Aide Guard, run from the
    /// installed Aide, unregisters every copy but its own: at start, then every 5 minutes at most.
    static func dropStraySafariCopies() {
        guard Date().timeIntervalSince(strayLook) > 300 else { return }
        strayLook = Date()
        // AideGuard.app sits in Aide.app/Contents/Library/LoginItems.
        let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        guard app.path.hasPrefix("/Applications/"), app.pathExtension == "app" else { return }
        let ours = app.appending(path: "Contents/PlugIns/AideSafari.appex")
        guard let id = Bundle(url: ours)?.bundleIdentifier else { return }
        DispatchQueue.global(qos: .utility).async {
            let listing = pluginkit(["-m", "-v", "-A", "-D", "-i", id])
            let paths = listing.split(separator: "\n").compactMap { line in
                line.split(separator: "\t").last.map { String($0).trimmingCharacters(in: .whitespaces) }
            }.filter { $0.hasSuffix(".appex") }
            let own = ours.resolvingSymlinksInPath().path
            for path in paths where URL(filePath: path).resolvingSymlinksInPath().path != own {
                NSLog("Aide Guard: unregistering a stray Safari extension at \(path)")
                _ = pluginkit(["-r", path])
            }
        }
    }

    private static func pluginkit(_ arguments: [String]) -> String {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/pluginkit")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: The host (Chromium's native messaging)

    /// True when Chrome started this binary as its native messaging host (its first argument is the extension's
    /// origin): then it's the host and nothing else.
    static var isHost: Bool { CommandLine.arguments.dropFirst().contains { $0.hasPrefix("chrome-extension://") } }

    /// Native messaging: each message a 32-bit length in the Mac's byte order, then JSON. Tells the extension the
    /// rules at hello and whenever they change, and beats for the browser every 10 s while the pipe is open.
    static func runHost() -> Never {
        let queue = DispatchQueue(label: "aide.extension-host")
        let parent = browserApp()
        var beat = ExtensionFiles.Beat(browser: browserID(parent), pid: parent?.processIdentifier,
                                       at: Date().timeIntervalSince1970)
        var sent: Data?
        var greeted = false

        func send(_ object: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
            var length = UInt32(data.count)
            let header = Data(bytes: &length, count: 4)
            FileHandle.standardOutput.write(header + data)
        }
        func sendRules(force: Bool) {
            let rules = ExtensionFiles.readRules()
            guard force || rules != sent else { return }
            sent = rules
            send(ExtensionFiles.rulesMessage(rules))
        }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        var ticks = 0
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler {
            guard greeted else { return }
            sendRules(force: false)
            ticks += 1
            if ticks % 10 == 0 {
                beat.at = Date().timeIntervalSince1970
                ExtensionFiles.write(beat)
            }
        }
        timer.resume()

        Thread.detachNewThread {
            let input = FileHandle.standardInput
            while true {
                let header = input.readData(ofLength: 4)
                guard header.count == 4 else { break }
                let length = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
                guard length > 0, length < 1 << 20 else { break }
                let body = input.readData(ofLength: Int(length))
                guard body.count == Int(length),
                      let message = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { break }
                queue.sync {
                    ExtensionFiles.apply(message, to: &beat)
                    ExtensionFiles.write(beat)
                    if message["type"] as? String == "hello" {
                        if !greeted { ExtensionFiles.dropOldBeats() }
                        greeted = true
                        sendRules(force: true)
                    }
                }
            }
            // The extension went away (turned off, removed, the browser quit).
            queue.sync {
                beat.at = Date().timeIntervalSince1970
                beat.gone = true
                ExtensionFiles.write(beat)
            }
            exit(0)
        }
        dispatchMain()
    }

    /// The app that started the host: its parent, or the first app further up (a browser may start it from a
    /// helper process).
    private static func browserApp() -> NSRunningApplication? {
        var pid = getppid()
        for _ in 0..<6 where pid > 1 {
            if let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier != nil { return app }
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.stride
            var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            guard sysctl(&name, 4, &info, &size, nil, 0) == 0, size > 0 else { break }
            pid = info.kp_eproc.e_ppid
        }
        return nil
    }

    /// The browser that started the host: its main app (a helper's bundle ID is the browser's plus ".helper…").
    private static func browserID(_ parent: NSRunningApplication?) -> String {
        guard let id = parent?.bundleIdentifier else { return "chromium" }
        if chromium[id] != nil { return id }
        return chromium.keys.filter { id.hasPrefix($0 + ".") }.max(by: { $0.count < $1.count }) ?? id
    }
}
