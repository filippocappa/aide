import Foundation

/// A Screen Time lock (docs/API.md, "Screen Time"), as the server sends it. Dates are ISO strings with an offset.
struct ScreenLock: Codable, Identifiable, Hashable {
    let id: Int
    let title: String
    /// A one-off, from `startsAt` to `endsAt`; else a schedule, `start` to `end` on `days`.
    let once: Bool
    /// HH:MM local; an `end` before the `start` is the next morning.
    let start: String?
    let end: String?
    /// ISO weekdays it starts on, [] every day. nil on a one-off.
    let days: [Int]?
    let startsAt: String?
    let endsAt: String?
    var enabled: Bool
    /// Ends early only with an emergency pass; while it's on, the Screen Time page is locked. nil from an older server.
    let strict: Bool?
    /// Who set it ("coach"); nil: you, in the app.
    let agent: String?
    /// On now, until `until`.
    let locked: Bool
    let until: String?
    /// Unlocked early this time, open until then.
    let openUntil: String?
    let next: String?
    let summary: String
    /// A focus session's round (its id, `f_…`): everything but the apps allowed for focus. nil for any other lock.
    var focus: String? = nil
    /// The app list it locks (`ScreenList`), else each device's own pick.
    var list: Int? = nil
    /// A schedule's pieces of the week (since 2026-11-29; a plain one's worked out by the server). nil on a one-off,
    /// or from an older server: then `start`, `end` and `days`.
    var windows: [LockWindow]? = nil

    /// Strict with no emergency pass either: it holds to its end (a one-off from Lock now's Until). nil from an older
    /// server.
    var sealed: Bool? = nil
    /// The colour picked for it (`#RRGGBB`); nil: its name's.
    var color: String? = nil
    /// A harder way out than a reason; nil: a reason is enough.
    var unlock: UnlockRule? = nil
    /// Minutes before it starts for a heads-up; nil: none.
    var warn: Int? = nil
    /// Minutes of breaks each time it holds, and what's left this time (the next, while it isn't on).
    var allowance: Int? = nil
    var allowanceLeft: Int? = nil
    /// The allowance only as breaks this long, each with a reason (never free time), and the whole breaks left this
    /// time; nil: no such rule.
    var breakMinutes: Int? = nil
    var breaksLeft: Int? = nil
    /// A break out of the allowance: open until then, then it holds again.
    var breakUntil: String? = nil
    /// A lock in two parts (since 2026-12-15): the only device this part holds on, "mac" or "phone", and the other
    /// part's id. They share the name, hours, list and colour; each has its own strict, free time and way out. nil:
    /// one lock on every device.
    var device: String? = nil
    var twin: Int? = nil

    var isStrict: Bool { strict == true }
    /// Turning it off, moving it or deleting it takes the friend's password (or waits for its hours).
    var isGuarded: Bool { unlock?.how == UnlockRule.password || unlock?.how == UnlockRule.hours }
    var isSealed: Bool { sealed == true }
}

/// A lock's way out besides a reason (docs/API.md, "Screen Time"): type out `length` random characters, restart
/// the device first, a friend's password, or only between `start` and `end`. Sent with `password` (a new one) when
/// it's set; the server never sends a password back.
struct UnlockRule: Codable, Hashable {
    static let text = "text", restart = "restart", password = "password", hours = "hours"

    var how: String
    var length: Int? = nil
    var start: String? = nil
    var end: String? = nil
    /// "hours": now is one of them.
    var open: Bool? = nil
    var password: String? = nil

    /// How it reads: "Type out 300 characters".
    var summary: String {
        switch how {
        case Self.text: "Type out \(length ?? 300) random characters"
        case Self.restart: "Restart the device first"
        case Self.password: "A friend's password"
        case Self.hours: "Only between \(start ?? "") and \(end ?? "")"
        default: "A reason"
        }
    }
}

/// A piece of a schedule's week (docs/API.md, "Screen Time"): a day (ISO, 1 = Monday) from `start` to `end` within it
/// ("24:00" is midnight at its end). Pieces that touch, across midnight too, hold as one stretch.
struct LockWindow: Codable, Hashable {
    var day: Int
    var start: String
    var end: String
}

/// An app list (docs/API.md, "App lists"): a name for a set of apps, picked once on each device and used by any
/// lock, limit or ration. The server has the name and the Mac's apps; the phone's pick stays on the phone
/// (`LockBook.listApps`).
struct ScreenList: Codable, Identifiable, Hashable {
    let id: Int
    var name: String
    /// The Mac's bundle IDs and "site:youtube.com" entries.
    var mac: [String]
    /// Only what's on it stays open; everything else is locked. nil from an older server.
    var only: Bool? = nil
    /// The phone picked apps for it, as the phone last said; nil: not said yet.
    var phone: Bool? = nil

    var isOnly: Bool { only == true }
}

/// A ration (docs/API.md, "Rations"): its apps stay locked but for `opens` a day, each open lasting while they're
/// used and ending once they've been closed `gap` minutes. The day's opens are shared with the Mac.
struct ScreenRation: Codable, Identifiable, Hashable {
    let id: Int
    let title: String
    let opens: Int
    let gap: Int
    /// The app list it covers, else each device's own pick.
    var list: Int?
    let enabled: Bool
    /// As of the last sync: the server's count, every device's.
    let usedToday: Int
    let leftToday: Int
    let summary: String
}

extension Calendar {
    /// The calendar locks and limits take their days and times from. On the Mac it's in the server's time zone:
    /// changing the Mac's in System Settings doesn't move a lock or start a limit's day again.
    static var locks: Calendar {
        var calendar = Calendar.current
        #if os(macOS)
        calendar.timeZone = TimeZone(identifier: "Europe/Rome") ?? .current
        #endif
        return calendar
    }
}

/// A daily app limit (docs/API.md, "Daily app limits"): its apps get `minutes` a day, then lock until midnight. Which
/// apps lives on this phone only (`LockBook.limitApps`); the server has the title the user typed.
struct ScreenLimit: Codable, Identifiable, Hashable {
    let id: Int
    let title: String
    let minutes: Int
    /// ISO weekdays it counts on; empty, every day.
    let days: [Int]
    let enabled: Bool
    let strict: Bool
    /// When it was reached today (ISO), from the phone's last upload.
    let reached: String?
    let reachedToday: Bool
    /// Ended early for today: open until midnight.
    let openToday: Bool
    let summary: String
    /// The app list it counts, else this device's own pick.
    var list: Int? = nil

    /// Whether it counts on the day of `date`.
    func counts(on date: Date = Date(), calendar: Calendar = .locks) -> Bool {
        guard enabled else { return false }
        let weekday = calendar.component(.weekday, from: date) // 1 = Sunday
        return days.isEmpty || days.contains(weekday == 1 ? 7 : weekday - 1)
    }
}
