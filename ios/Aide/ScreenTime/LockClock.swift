import Foundation

/// When a lock holds, worked out on the device so it starts and ends on time without asking the server. Plain
/// Foundation, so the phone (and its extensions) and the Mac share it; the phone's DeviceActivity side is in LockBook.
enum LockClock {
    /// When a lock ends, said short: "18:00" today, "Fri 18:00" this week, "Fri 11 Dec 18:00" further on.
    static func when(_ date: Date, now: Date = Date()) -> String {
        if Calendar.current.isDate(date, inSameDayAs: now) { return date.formatted(date: .omitted, time: .shortened) }
        if date.timeIntervalSince(now) < 6 * 86400 { return date.formatted(.dateTime.weekday(.abbreviated).hour().minute()) }
        return date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())
    }

    static func date(_ iso: String?) -> Date? {
        guard let iso else { return nil }
        return ISO8601DateFormatter().date(from: iso)
    }

    static func minutes(_ hhmm: String?) -> Int? {
        let parts = (hhmm ?? "").split(separator: ":").compactMap { Int($0) }
        return parts.count == 2 ? parts[0] * 60 + parts[1] : nil
    }

    /// When the lock opens, if it holds at `now`: on, in its time, and not unlocked early this time (a one-off
    /// unlocked early is gone from the server).
    static func until(_ lock: ScreenLock, at now: Date = Date()) -> Date? {
        // A break out of its allowance: open until it ends, then it holds again.
        if let broke = date(lock.breakUntil), broke > now { return nil }
        if lock.once {
            guard let start = date(lock.startsAt), let end = date(lock.endsAt), start <= now, now < end else { return nil }
            return end
        }
        for (from, to) in times(of: lock, around: now, weeks: -1...0) where from <= now && now < to {
            if let opened = date(lock.openUntil), opened >= to { return nil }
            return to
        }
        return nil
    }

    /// The lock that holds at `now` and ends last: the one the shield names.
    static func current(_ locks: [ScreenLock], at now: Date = Date()) -> (lock: ScreenLock, until: Date)? {
        locks.compactMap { lock in until(lock, at: now).map { (lock, $0) } }.max { $0.1 < $1.1 }
    }

    /// The next moment after `now` when any lock starts or ends, within a week: when to look again.
    static func nextChange(_ locks: [ScreenLock], after now: Date = Date()) -> Date? {
        var moments: [Date] = []
        for lock in locks {
            if let broke = date(lock.breakUntil) { moments.append(broke) }
            if lock.once {
                moments += [date(lock.startsAt), date(lock.endsAt)].compactMap { $0 }
            } else {
                for (from, to) in times(of: lock, around: now, weeks: -1...1) { moments += [from, to] }
            }
        }
        return moments.filter { $0 > now }.min()
    }

    /// The next `count` times the lock starts after `now` (a one-off: its start, if still to come).
    static func nextStarts(_ lock: ScreenLock, after now: Date = Date(), count: Int) -> [Date] {
        if lock.once { return [date(lock.startsAt)].compactMap { $0 }.filter { $0 > now } }
        return Array(times(of: lock, around: now, weeks: 0...2).map(\.0).filter { $0 > now }.prefix(count))
    }

    // MARK: The week

    static let week = 7 * 1440

    /// A schedule's pieces: its windows, or worked out from its start, end and days (an older server).
    /// A one-off's pieces on the week grid, for the seven days from today's midnight (so each weekday is one date):
    /// what falls outside them isn't drawn. A schedule's are `pieces`.
    static func coming(_ lock: ScreenLock, now: Date = Date(), calendar: Calendar = .current) -> [LockWindow] {
        guard lock.once, let start = date(lock.startsAt), let end = date(lock.endsAt) else { return [] }
        let today = calendar.startOfDay(for: now)
        var day = max(calendar.startOfDay(for: start), today)
        var pieces: [LockWindow] = []
        while day < end, let next = calendar.date(byAdding: .day, value: 1, to: day),
              day < calendar.date(byAdding: .day, value: 7, to: today)! {
            let a = max(start, day), b = min(end, next)
            if b > a {
                let from = calendar.dateComponents([.hour, .minute], from: a)
                let to = b == next ? 24 * 60 : calendar.component(.hour, from: b) * 60 + calendar.component(.minute, from: b)
                let weekday = (calendar.component(.weekday, from: day) + 5) % 7 + 1
                pieces.append(LockWindow(day: weekday, start: LockWeek.hhmm((from.hour ?? 0) * 60 + (from.minute ?? 0)),
                                         end: LockWeek.hhmm(to)))
            }
            day = next
        }
        return pieces
    }

    /// One-offs of the same name said in a line: "Mon–Wed 09:00–12:00, 13:30–21:00 · Thu 09:00–11:00".
    static func span(_ locks: [ScreenLock], calendar: Calendar = .current) -> String {
        var days: [Date: [(Date, String)]] = [:]
        for lock in locks {
            guard let start = date(lock.startsAt), let end = date(lock.endsAt) else { continue }
            let to = calendar.isDate(start, inSameDayAs: end) ? end.formatted(date: .omitted, time: .shortened)
                : end.formatted(.dateTime.weekday(.abbreviated).hour().minute())
            days[calendar.startOfDay(for: start), default: []]
                .append((start, start.formatted(date: .omitted, time: .shortened) + "–" + to))
        }
        // Days in a row with the same times go together.
        var runs: [(first: Date, last: Date, times: String)] = []
        for day in days.keys.sorted() {
            let times = days[day]!.sorted { $0.0 < $1.0 }.map(\.1).joined(separator: ", ")
            if let last = runs.last, last.times == times,
               calendar.date(byAdding: .day, value: 1, to: last.last) == day {
                runs[runs.count - 1].last = day
            } else {
                runs.append((day, day, times))
            }
        }
        let name = { (day: Date) in day.formatted(.dateTime.weekday(.abbreviated)) }
        return runs.map { run in
            (run.first == run.last ? name(run.first) : name(run.first) + "–" + name(run.last)) + " " + run.times
        }.joined(separator: " · ")
    }

    static func pieces(_ lock: ScreenLock) -> [LockWindow] {
        guard !lock.once else { return [] }
        if let windows = lock.windows, !windows.isEmpty { return windows }
        guard let start = minutes(lock.start), let end = minutes(lock.end), start != end else { return [] }
        let days = lock.days?.isEmpty == false ? lock.days! : Array(1...7)
        return days.flatMap { day -> [LockWindow] in
            if end > start { return [LockWindow(day: day, start: lock.start!, end: lock.end!)] }
            var pieces = [LockWindow(day: day, start: lock.start!, end: "24:00")]
            if end > 0 { pieces.append(LockWindow(day: day % 7 + 1, start: "00:00", end: lock.end!)) }
            return pieces
        }
    }

    /// The pieces as stretches of the week: (start, length) in minutes from Monday 00:00, touching ones joined
    /// (Sunday night into Monday too), in order.
    static func stretches(_ pieces: [LockWindow]) -> [(start: Int, length: Int)] {
        let spans = pieces.compactMap { piece -> (Int, Int)? in
            guard let a = minutes(piece.start), let b = minutes(piece.end), b > a else { return nil }
            return ((piece.day - 1) * 1440 + a, (piece.day - 1) * 1440 + b)
        }.sorted { $0.0 < $1.0 }
        var joined: [(Int, Int)] = []
        for (a, b) in spans {
            if let last = joined.last, a <= last.1 { joined[joined.count - 1].1 = max(last.1, b) } else { joined.append((a, b)) }
        }
        if joined.count > 1, joined[0].0 == 0, joined[joined.count - 1].1 == week {
            let first = joined.removeFirst()
            joined[joined.count - 1].1 = week + first.1
        }
        return joined.map { (start: $0.0, length: $0.1 - $0.0) }
    }

    /// A schedule's stretches in the weeks `weeks` away from `now`'s, as dates (wall-clock times, so a DST change
    /// keeps them where they are).
    private static func times(of lock: ScreenLock, around now: Date, weeks: ClosedRange<Int>) -> [(Date, Date)] {
        guard !lock.once, lock.enabled else { return [] }
        var calendar = Calendar.current
        #if os(macOS)
        // The server's time zone, as `MacWayOut.inHours`: changing the Mac's in System Settings doesn't move a lock.
        calendar.timeZone = TimeZone(identifier: "Europe/Rome") ?? .current
        #endif
        let today = calendar.startOfDay(for: now)
        // Calendar's weekday is 1 = Sunday; ISO's 1 = Monday.
        let iso = (calendar.component(.weekday, from: today) + 5) % 7 + 1
        guard let monday = calendar.date(byAdding: .day, value: 1 - iso, to: today) else { return [] }
        func wall(_ week: Int, _ minute: Int) -> Date? {
            guard let day = calendar.date(byAdding: .day, value: 7 * week + minute / 1440, to: monday) else { return nil }
            return calendar.date(bySettingHour: minute % 1440 / 60, minute: minute % 60, second: 0, of: day)
        }
        let stretches = stretches(pieces(lock))
        return weeks.flatMap { week in
            stretches.compactMap { stretch -> (Date, Date)? in
                guard let from = wall(week, stretch.start), let to = wall(week, stretch.start + stretch.length) else { return nil }
                return (from, to)
            }
        }.sorted { $0.0 < $1.0 }
    }

    /// The times of day DeviceActivity watches for a schedule, each repeating daily (the monitor checks the day):
    /// a stretch under a day as it is (over midnight when it ends the next day), a longer one cut at each midnight,
    /// a whole day being 00:00–23:59. Never shorter than 15 minutes, DeviceActivity's floor: a short first piece
    /// runs on into the next day's (the same stretch), a short last one starts earlier (also the stretch).
    static func dailyTimes(_ lock: ScreenLock) -> [(start: Int, end: Int)] {
        var times: [(start: Int, end: Int)] = []
        for stretch in stretches(pieces(lock)) {
            let first = stretch.start % 1440
            if stretch.length < 1440 {
                times.append((first, (first + stretch.length) % 1440))
                continue
            }
            var at = stretch.start
            let stop = stretch.start + stretch.length
            while at < stop {
                let midnight = (at / 1440 + 1) * 1440
                let to = min(midnight, stop)
                let a = at % 1440, length = to - at
                if a == 0 && length == 1440 {
                    times.append((0, 1439))
                } else if length >= 15 {
                    times.append((a, to % 1440))
                } else if at == stretch.start {
                    times.append((a, (a + 15) % 1440))
                } else {
                    times.append(((to % 1440 + 1440 - 15) % 1440, to % 1440))
                }
                at = to
            }
        }
        var seen = Set<Int>()
        return times.filter { seen.insert($0.start * 10000 + $0.end).inserted }.sorted { ($0.start, $0.end) < ($1.start, $1.end) }
    }
}

/// Painting a schedule's week: pieces per day joined, a rectangle of days and times added or taken away. Shared by
/// the week grid on the phone and the Mac.
enum LockWeek {
    /// Each day's spans (minutes after midnight, joined, in order), by ISO weekday.
    static func spans(_ pieces: [LockWindow]) -> [Int: [(Int, Int)]] {
        var days: [Int: [(Int, Int)]] = [:]
        for piece in pieces {
            guard let a = LockClock.minutes(piece.start), let b = LockClock.minutes(piece.end), b > a else { continue }
            days[piece.day, default: []].append((a, b))
        }
        return days.mapValues(join)
    }

    static func pieces(_ spans: [Int: [(Int, Int)]]) -> [LockWindow] {
        spans.keys.sorted().flatMap { day in
            join(spans[day] ?? []).map { LockWindow(day: day, start: hhmm($0.0), end: hhmm($0.1)) }
        }
    }

    /// The pieces with days `days` from `from` to `to` (minutes) painted (`add`) or rubbed out.
    static func paint(_ pieces: [LockWindow], days: ClosedRange<Int>, from: Int, to: Int, add: Bool) -> [LockWindow] {
        guard to > from else { return pieces }
        var spans = spans(pieces)
        for day in days {
            let old = spans[day] ?? []
            if add {
                spans[day] = join(old + [(from, to)])
            } else {
                spans[day] = old.flatMap { a, b -> [(Int, Int)] in
                    guard b > from, a < to else { return [(a, b)] }
                    return [(a, from), (to, b)].filter { $0.1 > $0.0 }
                }
            }
        }
        return Self.pieces(spans.filter { !$0.value.isEmpty })
    }

    /// Whether the pieces cover `minute` on `day`.
    static func covers(_ pieces: [LockWindow], day: Int, minute: Int) -> Bool {
        (spans(pieces)[day] ?? []).contains { $0.0 <= minute && minute < $0.1 }
    }

    static func hhmm(_ minutes: Int) -> String { String(format: "%02d:%02d", minutes / 60, minutes % 60) }

    private static func join(_ spans: [(Int, Int)]) -> [(Int, Int)] {
        var joined: [(Int, Int)] = []
        for (a, b) in spans.sorted(by: { $0.0 < $1.0 }) {
            if let last = joined.last, a <= last.1 { joined[joined.count - 1].1 = max(last.1, b) } else { joined.append((a, b)) }
        }
        return joined
    }
}
