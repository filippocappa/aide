import AppKit
import SwiftUI

/// A lock's harder way out on the Mac (docs/API.md, "Screen Time", `unlock`), asked in Pebble's form and in the
/// End early sheet before the unlock goes to the server: type out a long random text (no pasting, no typos), restart
/// the Mac first (the unlock waits here and goes once the Mac's back up), a friend's password (the server checks it),
/// or only in set hours (the server checks those too; here the button waits for them).
enum MacWayOut {
    /// Random characters in groups of five: no letters that look alike.
    static func challenge(_ length: Int) -> String {
        let letters = Array("abcdefghjkmnpqrstuvwxyz23456789")
        let picked = (0..<max(length, 1)).map { _ in letters.randomElement()! }
        return stride(from: 0, to: picked.count, by: 5)
            .map { String(picked[$0..<min($0 + 5, picked.count)]) }
            .joined(separator: " ")
    }

    /// Now is in the rule's hours (the end before the start: overnight), in the server's time zone.
    static func inHours(_ rule: UnlockRule, at now: Date = Date()) -> Bool {
        guard rule.how == UnlockRule.hours, let start = LockClock.minutes(rule.start), let end = LockClock.minutes(rule.end)
        else { return true }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Rome") ?? .current
        let parts = calendar.dateComponents([.hour, .minute], from: now)
        let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        return start < end ? (start <= minute && minute < end) : (minute >= start || minute < end)
    }

    /// Why the lock can't be ended, changed or deleted right now, or nil: an hours rule outside its hours.
    static func shut(_ lock: ScreenLock?) -> String? {
        guard let rule = lock?.unlock, rule.how == UnlockRule.hours, !inHours(rule) else { return nil }
        return "Only between \(rule.start ?? "") and \(rule.end ?? "")"
    }

    // MARK: Restart first

    /// An unlock waiting for the Mac to restart: sent once it's back up, if the lock still holds.
    struct Waiting: Codable, Equatable {
        let lock: Int
        let reason: String
        let at: Date
    }

    private static let key = "restartUnlocks"

    /// In the app's defaults, so the Guard (which enforces) and the app see the same.
    static var waiting: [Waiting] {
        get {
            guard let data = MacGuard.defaults.data(forKey: key) else { return [] }
            return (try? JSONDecoder().decode([Waiting].self, from: data)) ?? []
        }
        set {
            if newValue.isEmpty { MacGuard.defaults.removeObject(forKey: key) }
            else { MacGuard.defaults.set(try? JSONEncoder().encode(newValue), forKey: key) }
        }
    }

    static func wait(_ lock: ScreenLock, reason: String) {
        waiting = waiting.filter { $0.lock != lock.id } + [Waiting(lock: lock.id, reason: reason, at: Date())]
        MacGuard.tell()
    }

    static func isWaiting(_ lock: ScreenLock?) -> Bool { lock.map { id in waiting.contains { $0.lock == id.id } } ?? false }

    static func forget(_ lock: Int) {
        waiting = waiting.filter { $0.lock != lock }
        MacGuard.tell()
    }

    /// When the Mac last started.
    static var bootTime: Date? {
        var time = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &time, &size, nil, 0) == 0 else { return nil }
        return Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000)
    }

    /// Asks macOS to restart (its own dialog, so unsaved work is asked about).
    static func restart() {
        var error: NSDictionary?
        NSAppleScript(source: "tell application \"loginwindow\" to «event aevtrrst»")?.executeAndReturnError(&error)
    }
}

/// The step a lock's way out adds under the reason: the text to type, the friend's password, the restart, or the
/// hours. `done` says when it's satisfied (always, for a restart: that comes after).
struct WayOutStep: View {
    let rule: UnlockRule
    /// Pebble's small form, or the sheet.
    var compact = false
    @Binding var password: String
    @Binding var done: Bool

    @State private var target = ""
    @State private var typed = ""
    @State private var refused = 0
    @FocusState private var focused: Bool

    private var goal: String { target.filter { !$0.isWhitespace } }
    private var progress: Int { typed.filter { !$0.isWhitespace }.count }

    var body: some View {
        Group {
            switch rule.how {
            case UnlockRule.text: text
            case UnlockRule.password: friend
            case UnlockRule.restart: restart
            case UnlockRule.hours: hours
            default: EmptyView()
            }
        }
        .onAppear {
            if target.isEmpty { target = MacWayOut.challenge(rule.length ?? 300) }
            update()
        }
        .onChange(of: password) { _, _ in update() }
    }

    private func update() {
        switch rule.how {
        case UnlockRule.text: done = !goal.isEmpty && typed.filter { !$0.isWhitespace } == goal
        case UnlockRule.password: done = password.count >= 4
        case UnlockRule.hours: done = MacWayOut.inHours(rule)
        default: done = true
        }
    }

    private var font: Font { .system(size: compact ? 11 : 12, design: .monospaced) }

    /// The text, the part typed so far faded; one wrong letter or a paste and the field doesn't take it.
    private var text: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView {
                shown
                    .font(font)
                    .textSelection(.disabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(height: compact ? 64 : 110)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            TextField("", text: $typed, prompt: Text("Type it out, spaces optional"), axis: .vertical)
                .textFieldStyle(.plain)
                .font(font)
                .lineLimit(compact ? 1...2 : 2...4)
                .autocorrectionDisabled()
                .focused($focused)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .modifier(Shake(times: CGFloat(refused)))
                .animation(.default, value: refused)
                .onChange(of: typed) { old, new in
                    let was = old.filter { !$0.isWhitespace }.lowercased()
                    let now = new.filter { !$0.isWhitespace }.lowercased()
                    // A paste (more than one at once) or a wrong letter isn't taken.
                    if now.count > was.count + 1 || !goal.hasPrefix(now) {
                        typed = old
                        refused += 1
                        return
                    }
                    update()
                }
            Text("\(progress) of \(goal.count)")
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
        }
    }

    private var shown: Text {
        // Where the typed letters end in the grouped text.
        var count = 0
        var split = target.startIndex
        for index in target.indices {
            if count == progress { split = index; break }
            if !target[index].isWhitespace { count += 1 }
            split = target.index(after: index)
        }
        return Text(target[..<split]).foregroundColor(.secondary.opacity(0.5))
            + Text(target[split...]).foregroundColor(.primary)
    }

    private var friend: some View {
        VStack(alignment: .leading, spacing: 4) {
            SecureField("", text: $password, prompt: Text("Your friend types the password"))
                .textFieldStyle(.plain)
                .font(.system(size: 13, design: .rounded))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.primary.opacity(0.07), in: Capsule())
            Text("The one they set for this lock.")
                .font(.system(size: 10, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
        }
    }

    private var restart: some View {
        Label("It opens once this Mac has restarted.", systemImage: "restart")
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .foregroundStyle(.secondary)
    }

    private var hours: some View {
        Label(MacWayOut.inHours(rule) ? "Between \(rule.start ?? "") and \(rule.end ?? ""): it can end now."
              : "Only between \(rule.start ?? "") and \(rule.end ?? "").", systemImage: "clock")
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .foregroundStyle(.secondary)
    }
}

/// A shake of the field: that wasn't taken.
private struct Shake: GeometryEffect {
    var times: CGFloat
    var animatableData: CGFloat {
        get { times }
        set { times = newValue }
    }

    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: 5 * sin(times * .pi * 3), y: 0))
    }
}

/// An unlock that waits for a restart: what it says, Restart now, and Never mind.
struct RestartWaiting: View {
    let lock: ScreenLock
    var compact = false
    let changed: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(lock.title) opens once this Mac has restarted.")
                .font(.system(size: compact ? 11 : 12, weight: .medium, design: .rounded))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                NudgeButton("Never mind") {
                    MacWayOut.forget(lock.id)
                    changed()
                }
                NudgeButton("Restart now", prominent: true) { MacWayOut.restart() }
            }
        }
    }
}

/// Heads-ups from Pebble (the Mac's side of `warn`): a lock with one, its minutes before it starts, and a minute
/// before a break out of the allowance ends; a lock's free time, what's left each time its apps come into use (after
/// half a minute without) and at 10, 5 and 1 minute left. Each once; it goes by itself after a minute, or on OK.
@MainActor
final class MacHeadsUp {
    private let screenTime: ScreenTimeService
    private let card = NudgeCard()
    private var said: Set<String> = []
    private var leaving: Task<Void, Never>?

    init(screenTime: ScreenTimeService) { self.screenTime = screenTime }

    func stop() { card.close() }

    /// At each of the shield's looks (every 2 s).
    func look(now: Date = Date()) {
        for lock in screenTime.locks where lock.focus == nil && lock.enabled {
            // The phone's own locks (a list with nothing on this Mac) say so on the phone, not here.
            guard !screenTime.entries(for: lock).isEmpty || screenTime.list(lock.list)?.isOnly == true else { continue }
            if let warn = lock.warn, warn > 0, let start = LockClock.nextStarts(lock, after: now, count: 1).first,
               now >= start.addingTimeInterval(-Double(warn) * 60), LockClock.until(lock, at: now) == nil {
                let key = "warn \(lock.id) \(start.timeIntervalSince1970)"
                if said.insert(key).inserted {
                    let minutes = max(Int((start.timeIntervalSince(now) / 60).rounded()), 1)
                    let what = Self.names(screenTime.entries(for: lock))
                    say(title: "\(lock.title) in \(minutes) min",
                        body: screenTime.list(lock.list)?.isOnly == true
                            ? "At \(MacHold.time(start)) only what's on \(screenTime.list(lock.list)?.name ?? "its list") stays open."
                            : "At \(MacHold.time(start)) \(what.isEmpty ? "its apps" : what) close. Time to wrap up.")
                }
            }
            if let left = screenTime.freeLeft(lock), left > 0, let use = screenTime.freeUse[lock.id],
               now.timeIntervalSince(use.last) < 15, let until = LockClock.until(lock, at: now) {
                free(lock, left: left, since: use.since, until: until)
            }
            if let end = LockClock.date(lock.breakUntil), end > now, end.timeIntervalSince(now) <= 60 {
                let key = "break \(lock.id) \(end.timeIntervalSince1970)"
                if said.insert(key).inserted {
                    let left = lock.allowanceLeft ?? 0
                    say(title: "Break's over in a minute",
                        body: "\(lock.title) holds again at \(MacHold.time(end))."
                            + (left > 0 ? " \(left) min of breaks left." : ""))
                }
            }
        }
        if said.count > 200 { said = [] }
    }

    /// "45 min of free time left": when its apps come into use, then at 10, 5 and 1 minute left (a mark already past
    /// when it's said isn't said again).
    private func free(_ lock: ScreenLock, left: TimeInterval, since: Date, until: Date) {
        let minutes = Int((left / 60).rounded(.up))
        let marks = [10, 5, 1]
        let end = Int(until.timeIntervalSince1970)
        let what = Self.names(screenTime.entries(for: lock))
        let them = screenTime.list(lock.list)?.isOnly == true ? "everything" : what.isEmpty ? "its apps" : what
        if said.insert("free \(lock.id) \(Int(since.timeIntervalSince1970))").inserted {
            for mark in marks where mark >= minutes { said.insert("free \(lock.id) \(end) \(mark)") }
            say(title: "\(minutes) min of free time left",
                body: "\(lock.title) holds till \(MacHold.time(until)). \(them.prefix(1).uppercased() + them.dropFirst()) "
                    + "stay open until you've used \(minutes == 1 ? "that minute" : "those \(minutes) min"), then close.")
            return
        }
        guard let mark = marks.last(where: { minutes <= $0 }),
              said.insert("free \(lock.id) \(end) \(mark)").inserted else { return }
        for other in marks where other > mark { said.insert("free \(lock.id) \(end) \(other)") }
        say(title: mark == 1 ? "A minute of free time left" : "\(mark) min of free time left",
            body: "Then \(them) close till \(MacHold.time(until)) (\(lock.title)).")
    }

    /// "Safari, youtube.com and 2 more" (the Guard has no app picker to ask).
    private static func names(_ entries: Set<String>) -> String {
        let named = entries.filter { $0 != MacSites.only && MacSites.allowed(of: $0) == nil }.sorted().map { entry in
            MacSites.site(of: entry).map(MacSites.name)
                ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: entry)
                    .map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
                ?? entry
        }
        guard !named.isEmpty else { return "" }
        if named.count <= 3 { return ListFormatter.localizedString(byJoining: named) }
        return named.prefix(2).joined(separator: ", ") + " and \(named.count - 2) more"
    }

    private func say(title: String, body: String) {
        card.show(.headsUp(title), title: title, body: body, mood: "awake", actions: [NudgeAction("OK", "ok", prominent: true)],
                  above: nil)
        leaving?.cancel()
        leaving = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled else { return }
            self?.card.close()
        }
    }
}
