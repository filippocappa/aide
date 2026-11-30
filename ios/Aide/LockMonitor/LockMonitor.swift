import DeviceActivity
import Foundation

/// Turns each lock on and off on time with the app closed (docs/API.md, "Screen Time"). A schedule is watched
/// every day at each of its times of day, so this checks whether the lock holds (its windows, whether it was unlocked
/// early) before shielding, and again before opening. Daily limits
/// ("Daily app limits") lock their apps when their threshold fires and open them when the next day starts; the
/// usage estimate ("Screen time estimates") keeps the day's highest step for the app to send. A lock's free time
/// (its allowance, counted from use) keeps its apps open: an event a minute of their use, shielded when it's used
/// up. A ration's open
/// ("Rations") is watched for a minute of use, which keeps it open `gap` minutes more; its interval's end, with no
/// use meanwhile, locks the apps again. Nudges (#84) are `NudgeBook`'s.
final class LockMonitor: DeviceActivityMonitor {
    override func intervalDidStart(for activity: DeviceActivityName) {
        super.intervalDidStart(for: activity)
        if NudgeBook.isNudge(activity.rawValue) { return }
        if LockBook.rationID(of: activity.rawValue) != nil { return }
        if let id = LockBook.limitID(of: activity.rawValue) {
            LockBook.openLimit(id) // a new day
            return
        }
        guard let id = LockBook.id(of: activity), let lock = LockBook.locks.first(where: { $0.id == id }) else { return }
        // A lock with free time left keeps its apps open (`shield`); a new time counts afresh (`LockBook.freeUse`).
        // A moment ahead: the call can come a little before the minute it's for.
        if LockClock.until(lock, at: Date().addingTimeInterval(60)) != nil { LockBook.shield(id) }
    }

    override func intervalDidEnd(for activity: DeviceActivityName) {
        super.intervalDidEnd(for: activity)
        if let id = LockBook.breakID(of: activity.rawValue) {
            LockBook.endBreak(id) // the allowance's break is over: it holds again
        } else if let id = LockBook.rationID(of: activity.rawValue) {
            LockBook.endRationOpen(id)
        } else if let id = LockBook.limitID(of: activity.rawValue) {
            LockBook.openLimit(id)
        } else if let id = LockBook.id(of: activity) {
            // A lock watched at several times of day may still hold from another of them, or run on past midnight.
            if let lock = LockBook.locks.first(where: { $0.id == id }),
               LockClock.until(lock, at: Date().addingTimeInterval(60)) != nil { return }
            LockBook.open(id)
        }
    }

    override func eventDidReachThreshold(_ event: DeviceActivityEvent.Name, activity: DeviceActivityName) {
        super.eventDidReachThreshold(event, activity: activity)
        if NudgeBook.isNudge(activity.rawValue) { return NudgeBook.fired(event, in: activity) }
        let now = Date()
        let today = LockBook.day(now)
        if let id = LockBook.rationID(of: event.rawValue) {
            // Still in use: open `gap` minutes more, watched afresh.
            if LockBook.rationInUse(id, at: now), let ration = LockBook.rations.first(where: { $0.id == id }) {
                LockBook.keepRationOpen(ration, at: now)
            }
            return
        }
        if let (id, minutes) = LockBook.freeEvent(of: event) {
            LockBook.usedFree(id, minutes: minutes, at: now) // shields the lock once its free time is used
            return
        }
        if let minutes = LockBook.usageMinutes(of: event) {
            var usage = LockBook.usage
            usage[today] = max(usage[today] ?? 0, minutes)
            // A few weeks is plenty: the app sends the last 7 days.
            for key in usage.keys where key < LockBook.day(now.addingTimeInterval(-30 * 86400)) { usage[key] = nil }
            LockBook.usage = usage
            return
        }
        guard let id = LockBook.limitID(of: event.rawValue),
              let limit = LockBook.limits.first(where: { $0.id == id }),
              limit.counts(on: now), LockBook.limitOpened[id] != today else { return }
        var hits = LockBook.limitHits
        if hits[id]?.date != today {
            hits[id] = LockBook.Hit(date: today, at: ISO8601DateFormatter().string(from: now))
            LockBook.limitHits = hits
        }
        LockBook.shieldLimit(id)
    }
}
