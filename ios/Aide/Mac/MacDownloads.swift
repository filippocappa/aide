import Darwin
import Foundation

/// yt-dlp (or youtube-dl) started in a Terminal while a lock holds the site it downloads from (#30): the way round a
/// held youtube.com that needs no browser. `MacShield` looks every 2 s while websites are held, reads each
/// download's arguments for its links, and stops it (with what it started, ffmpeg) when a hold covers one. A bare
/// video id or a search has no link: that's YouTube. Other sites, and any download outside a hold, are left alone.
enum MacDownloads {
    struct Download {
        let pid: pid_t
        /// The links it was given; empty: a bare video id, a search or a batch file, taken as YouTube's.
        let urls: [URL]
    }

    /// The names it runs under: the script, the standalone build, and the Python module (`python -m yt_dlp`).
    private static let tools: Set<String> = ["yt-dlp", "yt-dlp_macos", "yt-dlp_macos_legacy", "youtube-dl"]
    private static let modules: Set<String> = ["yt_dlp", "youtube_dl"]

    /// The downloads running now under this user.
    static func running() -> [Download] {
        let size = proc_listallpids(nil, 0)
        guard size > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(size) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return [] }
        var found: [Download] = []
        for pid in pids.prefix(Int(count)) where pid > 0 {
            // The short name first: only a download or a Python is worth reading the arguments of.
            let name = processName(pid)
            guard tools.contains(name) || name.lowercased().hasPrefix("python") else { continue }
            guard let args = arguments(pid), isDownload(args) else { continue }
            found.append(Download(pid: pid, urls: links(in: args)))
        }
        return found
    }

    /// Stops it and what it started (ffmpeg merging or fetching a stream): asked first, made to a moment later.
    static func stop(_ pid: pid_t) {
        let family = [pid] + children(of: pid)
        for member in family { kill(member, SIGTERM) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            for member in family where kill(member, 0) == 0 { kill(member, SIGKILL) }
        }
    }

    static func isDownload(_ args: [String]) -> Bool {
        for (i, arg) in args.enumerated() {
            if tools.contains((arg as NSString).lastPathComponent) { return true }
            if arg == "-m", i + 1 < args.count, modules.contains(args[i + 1]) { return true }
        }
        return false
    }

    /// The links among its arguments, with or without the scheme ("youtu.be/…", "www.youtube.com/watch?v=…").
    static func links(in args: [String]) -> [URL] {
        args.dropFirst().compactMap { arg -> URL? in
            guard !arg.hasPrefix("-") else { return nil }
            if arg.hasPrefix("http://") || arg.hasPrefix("https://") { return URL(string: arg) }
            let host = arg.split(separator: "/", maxSplits: 1).first.map(String.init) ?? ""
            guard host.contains("."), !host.hasPrefix("."), arg.contains("/"),
                  !arg.hasPrefix("/"), !arg.hasPrefix("~"), !arg.hasPrefix(".") else { return nil }
            return URL(string: "https://" + arg)
        }.filter { $0.host() != nil }
    }

    private static func processName(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        return length > 0 ? String(cString: buffer) : ""
    }

    /// argv, from the kernel (`KERN_PROCARGS2`: argc, the executable's path, padding, then each argument). Only a
    /// process of this user's answers.
    private static func arguments(_ pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var i = MemoryLayout<Int32>.size
        while i < size, buffer[i] != 0 { i += 1 } // the executable's path
        while i < size, buffer[i] == 0 { i += 1 } // its padding
        var args: [String] = []
        while args.count < argc, i < size {
            let start = i
            while i < size, buffer[i] != 0 { i += 1 }
            args.append(String(decoding: buffer[start..<i], as: UTF8.self))
            i += 1
        }
        return args
    }

    private static func children(of pid: pid_t) -> [pid_t] {
        var kids = [pid_t](repeating: 0, count: 64)
        let count = kids.withUnsafeMutableBytes { proc_listchildpids(pid, $0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return [] }
        let direct = Array(kids.prefix(Int(count))).filter { $0 > 0 }
        return direct + direct.flatMap(children(of:))
    }
}
