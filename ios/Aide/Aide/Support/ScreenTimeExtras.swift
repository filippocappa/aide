import Foundation
import SwiftUI
import UIKit
import UserNotifications

/// A lock's way out as the editor holds it (docs/API.md, "Screen Time", `unlock`).
struct WayOut: Equatable {
    enum Kind: String, CaseIterable, Identifiable {
        case reason, text, restart, password, hours
        var id: String { rawValue }
        var title: String {
            switch self {
            case .reason: "A reason"
            case .text: "Type out a text"
            case .restart: "Restart first"
            case .password: "A friend's password"
            case .hours: "Only at set hours"
            }
        }
    }

    static let lengths = [100, 300, 600, 1000]

    var kind: Kind = .reason
    var length = 300
    var password = ""
    var again = ""
    /// Minutes after midnight.
    var start = 18 * 60
    var end = 19 * 60

    init(_ rule: UnlockRule? = nil) {
        kind = rule.flatMap { Kind(rawValue: $0.how) } ?? .reason
        length = rule?.length ?? 300
        start = LockClock.minutes(rule?.start) ?? 18 * 60
        end = LockClock.minutes(rule?.end) ?? 19 * 60
    }

    /// What goes to the server: a password left blank keeps the one set.
    var rule: UnlockRule {
        switch kind {
        case .reason: UnlockRule(how: "reason")
        case .text: UnlockRule(how: UnlockRule.text, length: length)
        case .restart: UnlockRule(how: UnlockRule.restart)
        case .password: UnlockRule(how: UnlockRule.password, password: password.isEmpty ? nil : password)
        case .hours: UnlockRule(how: UnlockRule.hours, start: LockWeek.hhmm(start), end: LockWeek.hhmm(end))
        }
    }

    /// Different from what the lock has (nil: a reason).
    func changed(from old: UnlockRule?) -> Bool {
        let was = WayOut(old)
        if kind != was.kind { return true }
        switch kind {
        case .reason, .restart: return false
        case .text: return length != was.length
        case .password: return !password.isEmpty
        case .hours: return start != was.start || end != was.end
        }
    }

    /// Why it can't be saved yet, if so.
    func problem(from old: UnlockRule?) -> String? {
        switch kind {
        case .password:
            let had = old?.how == UnlockRule.password
            if password.isEmpty && !had { return "Ask your friend to type a password." }
            if password != again { return "The two passwords differ." }
        case .hours:
            if start == end { return "Pick hours that start and end at different times." }
        default: break
        }
        return nil
    }
}

/// The text to type out to end a lock early: letters and digits in groups of five, nothing that's easy to mix up.
enum UnlockText {
    static func make(_ length: Int) -> String {
        let alphabet = Array("abcdefghjkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        return String((0..<length).compactMap { _ in alphabet.randomElement() })
    }

    /// Groups of five with a space between, for reading.
    static func grouped(_ text: String) -> String {
        stride(from: 0, to: text.count, by: 5).map { i in
            String(text.dropFirst(i).prefix(5))
        }.joined(separator: " ")
    }

    /// Typed with or without the spaces is fine; anything else isn't.
    static func matches(_ typed: String, _ text: String) -> Bool {
        typed.filter { !$0.isWhitespace } == text
    }
}

/// A text field that takes no paste, no drop and no suggestion: only keys, one character at a time.
struct TypedOnlyField: UIViewRepresentable {
    @Binding var text: String

    func makeUIView(context: Context) -> NoPasteTextField {
        let field = NoPasteTextField()
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.smartDashesType = .no
        field.smartQuotesType = .no
        field.smartInsertDeleteType = .no
        field.textContentType = .none
        field.font = .monospacedSystemFont(ofSize: 17, weight: .regular)
        field.placeholder = "Type it here"
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateUIView(_ field: NoPasteTextField, context: Context) {
        if field.text != text { field.text = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: TypedOnlyField
        init(_ parent: TypedOnlyField) { self.parent = parent }

        /// A paste, a drop or a suggestion puts in more than a key does.
        func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange,
                       replacementString string: String) -> Bool {
            string.count <= 1
        }

        @objc func changed(_ field: UITextField) { parent.text = field.text ?? "" }
    }
}

final class NoPasteTextField: UITextField {
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(UIResponderStandardEditActions.paste(_:)) { return false }
        return super.canPerformAction(action, withSender: sender)
    }
}

/// Ending a lock early "after a restart" (docs/API.md, `unlock` how "restart"): the request waits on the phone, and
/// once the phone has restarted since, Aide's next sync sends the unlock with the reason.
enum RestartRequests {
    struct Request: Codable, Equatable {
        let lock: Int
        let reason: String
        let pass: Bool
        let at: Date
    }

    private static let key = "lockRestartRequests"

    static var pending: [Request] {
        get { UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([Request].self, from: $0) } ?? [] }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: key) }
    }

    static func add(lock: Int, reason: String, pass: Bool) {
        pending = pending.filter { $0.lock != lock } + [Request(lock: lock, reason: reason, pass: pass, at: Date())]
    }

    static func waiting(_ lock: Int) -> Request? { pending.first { $0.lock == lock } }

    static func cancel(_ lock: Int) { pending = pending.filter { $0.lock != lock } }

    /// When the phone last started up. The kernel's boot time, which counts the time the phone slept too (the
    /// process's uptime doesn't).
    static var bootTime: Date {
        var boot = timeval()
        var size = MemoryLayout<timeval>.stride
        guard sysctlbyname("kern.boottime", &boot, &size, nil, 0) == 0 else {
            return Date().addingTimeInterval(-ProcessInfo.processInfo.systemUptime)
        }
        return Date(timeIntervalSince1970: TimeInterval(boot.tv_sec) + TimeInterval(boot.tv_usec) / 1_000_000)
    }

    /// The requests the phone has restarted since.
    static func due() -> [Request] { pending.filter { bootTime > $0.at } }
}

/// The only notifications a lock makes on the phone, all local: a heads-up before it starts (the lock's `warn`), and
/// one a minute before a break ends. Set again after each sync, the old ones removed first.
enum LockHeadsUp {
    private static let warnPrefix = "lockwarn-"
    private static let breakPrefix = "lockbreak-"

    /// Upcoming starts per lock to schedule: the app may not open for a few days.
    private static let ahead = 3

    static func schedule(_ locks: [ScreenLock], now: Date = Date()) async {
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests()
        let old = pending.map(\.identifier).filter { $0.hasPrefix(warnPrefix) || $0.hasPrefix(breakPrefix) }
        center.removePendingNotificationRequests(withIdentifiers: old)
        var requests: [UNNotificationRequest] = []
        for lock in locks where lock.enabled || lock.once {
            if let end = LockClock.date(lock.breakUntil), end.timeIntervalSince(now) > 61 {
                requests.append(request(id: "\(breakPrefix)\(lock.id)-\(Int(end.timeIntervalSince1970))",
                                        at: end.addingTimeInterval(-60), title: "Break ends in a minute",
                                        body: "\(lock.title) locks again at \(end.formatted(date: .omitted, time: .shortened))."))
            }
            guard let warn = lock.warn, warn > 0 else { continue }
            for start in LockClock.nextStarts(lock, after: now, count: ahead) {
                let at = start.addingTimeInterval(-Double(warn) * 60)
                guard at > now else { continue }
                requests.append(request(id: "\(warnPrefix)\(lock.id)-\(Int(start.timeIntervalSince1970))", at: at,
                                        title: "\(lock.title) starts in \(warn) min",
                                        body: "Apps lock at \(start.formatted(date: .omitted, time: .shortened))."))
            }
        }
        for request in requests.sorted(by: { $0.identifier < $1.identifier }).prefix(40) {
            try? await center.add(request)
        }
    }

    private static func request(id: String, at: Date, title: String, body: String) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let fields = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: at)
        return UNNotificationRequest(identifier: id, content: content,
                                     trigger: UNCalendarNotificationTrigger(dateMatching: fields, repeats: false))
    }
}

/// A lock's allowance as buttons: take a break of 5, 10 or what's left, or end the one going. A lock with
/// `breakMinutes` offers only breaks of that length, each asking why (`breakReason(host:)` on the page).
struct BreakButtons: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    let lock: ScreenLock
    /// The page it's on, whose `breakReason(host:)` asks why.
    var host = "screen"

    /// What's left of the allowance this time, as the breaks on offer.
    static func options(_ left: Int) -> [Int] { Array(Set([5, 10, left].filter { $0 > 0 && $0 <= left })).sorted() }

    var body: some View {
        if let end = LockClock.date(lock.breakUntil), end > Date() {
            Button("End break") { Task { await screenTime.takeBreak(lock, minutes: 0) } }
        } else if let size = lock.breakMinutes {
            if let left = lock.breaksLeft, left > 0 {
                Button("\(size) min break · \(left) left") { screenTime.askingBreak = (lock, host) }
            }
        } else if let left = lock.allowanceLeft, left > 0 {
            ForEach(Self.options(left), id: \.self) { minutes in
                Button("\(minutes) min break") { Task { await screenTime.takeBreak(lock, minutes: minutes) } }
            }
        }
    }
}

/// Asks why before one of a lock's breaks (`breakMinutes`), for `BreakButtons` on this page.
private struct BreakReason: ViewModifier {
    @EnvironmentObject private var screenTime: ScreenTimeService
    let host: String
    @State private var reason = ""

    func body(content: Content) -> some View {
        let asking = screenTime.askingBreak?.host == host ? screenTime.askingBreak?.lock : nil
        content.alert("Why the break?", isPresented: Binding(get: { asking != nil },
                                                              set: { if !$0 { screenTime.askingBreak = nil } })) {
            TextField("Reason", text: $reason)
            Button("Open \(asking?.breakMinutes ?? 0) min") {
                let text = reason.trimmingCharacters(in: .whitespacesAndNewlines)
                reason = ""
                guard let lock = asking, let size = lock.breakMinutes, !text.isEmpty else { return }
                Task { await screenTime.takeBreak(lock, minutes: size, reason: text) }
            }
            Button("Cancel", role: .cancel) { reason = "" }
        } message: {
            Text("Then it holds again. Coach sees why.")
        }
    }
}

extension View {
    func breakReason(host: String) -> some View { modifier(BreakReason(host: host)) }
}

/// Asks for a friend's password before a change that loosens a lock guarded by one.
extension View {
    func passwordAlert(_ title: String, isPresented: Binding<Bool>, action: @escaping (String) -> Void) -> some View {
        modifier(PasswordAlert(title: title, isPresented: isPresented, action: action))
    }
}

private struct PasswordAlert: ViewModifier {
    let title: String
    @Binding var isPresented: Bool
    let action: (String) -> Void
    @State private var password = ""

    func body(content: Content) -> some View {
        content.alert(title, isPresented: $isPresented) {
            SecureField("Password", text: $password)
            Button("Cancel", role: .cancel) { password = "" }
            Button("Continue") {
                action(password)
                password = ""
            }
        } message: {
            Text("This lock's way out is a friend's password. Ask them to type it.")
        }
    }
}
