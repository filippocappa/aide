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

    var isStrict: Bool { strict == true }
    var isSealed: Bool { sealed == true }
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
    func counts(on date: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard enabled else { return false }
        let weekday = calendar.component(.weekday, from: date) // 1 = Sunday
        return days.isEmpty || days.contains(weekday == 1 ? 7 : weekday - 1)
    }
}
