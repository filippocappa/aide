import Foundation

/// What the Watch app did and how each call to the server went, since nothing else can say it: a line each, no words of
/// yours in it, the last few hundred, only on the Watch. Read from the Mac with `devicectl device copy from
/// --domain-type appDataContainer --domain-identifier <id>.watchkitapp --source Documents/watch.log`.
enum WatchLog {
    private static let queue = DispatchQueue(label: "aide.watch.log")
    private static let file = URL.documentsDirectory.appending(path: "watch.log")
    private static let kept = 400

    static func note(_ what: String) {
        let line = "\(Date().formatted(.iso8601.time(includingFractionalSeconds: true).year().month().day())) \(what)"
        queue.async {
            var lines = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
            lines.append(line)
            try? lines.suffix(kept).joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        }
    }
}
