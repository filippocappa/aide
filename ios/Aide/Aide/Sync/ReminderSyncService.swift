import CoreLocation
import EventKit
import Foundation

struct ReminderList: Identifiable, Hashable {
    let id: String
    let title: String
}

/// What the phone looked like after the last successful sync, per EKReminder (keyed by external identifier).
/// Anything newer than this is a phone-side change; anything missing from the list was deleted.
struct SnapshotEntry: Codable, Equatable {
    var serverID: String
    var modifiedAt: Date
    /// Created from a server reminder: the server doesn't know its apple_id (or its list) yet.
    var needsReport: Bool
    /// The list it was in. Nil for entries from before every list synced.
    var list: String?
}

struct SyncState: Codable, Equatable {
    var cursor: String?
    /// Unused since every list syncs; kept so older saved state still decodes.
    var listID: String?
    var entries: [String: SnapshotEntry] = [:]
    /// Deletions held back because one pass would have deleted too many at once (#35).
    var held: HeldDeletes?
    /// Whose lists they are, and since when one's been missing. Nil in state from before it was kept.
    var lists: ListWatch?
}

/// Tells a list deleted on the phone from one that's only away (#35). A list the phone can't see counts as deleted
/// only when its account is still there with other lists, and it has been missing for a day of that: an account signed
/// out, or access lost, shows none of its lists, and the wait starts again when it's back. A list whose account was
/// never seen (gone before this was kept) never counts.
struct ListWatch: Codable, Equatable {
    /// Each list's account (EKSource), by the list's title, as last seen.
    var accounts: [String: String] = [:]
    /// The lists missing now while their account shows others, and when that was first seen.
    var missing: [String: Date] = [:]

    static let goneAfter: TimeInterval = 24 * 3600

    /// One look at the phone's lists (title and account). `used`: the lists the snapshot's reminders were in.
    /// Returns those of them taken as deleted.
    mutating func look(_ seen: [(title: String, account: String)], used: Set<String>, now: Date) -> Set<String> {
        let titles = Set(seen.map { $0.title }), visible = Set(seen.map { $0.account })
        accounts = accounts.filter { used.contains($0.key) && !titles.contains($0.key) }
        for list in seen where !list.account.isEmpty { accounts[list.title] = list.account }
        missing = missing.filter { used.contains($0.key) && !titles.contains($0.key) }
        var gone: Set<String> = []
        for title in used.subtracting(titles) {
            guard let account = accounts[title], visible.contains(account) else {
                missing[title] = nil
                continue
            }
            let since = missing[title] ?? now
            missing[title] = since
            if now.timeIntervalSince(since) >= Self.goneAfter { gone.insert(title) }
        }
        return gone
    }
}

struct HeldDeletes: Codable, Equatable {
    var ids: Set<String>
    var since: Date
}

/// Which snapshot entries missing from a fetch go up as deleted (#35). A fetch can miss reminders that are still
/// there (an iCloud list briefly unavailable), and the server deletes for good, so: nothing in a list the phone
/// can't see right now, unless the list itself was deleted (`gone`, from `ListWatch`), and a pass that would delete
/// many at once is held until a later pass sees the same.
struct DeletePlan: Equatable {
    /// Sent as deleted now.
    var send: Set<String>
    /// Missing but kept: their list is absent, or they're held.
    var kept: Set<String>
    var held: HeldDeletes?

    static let massCount = 5
    /// A held deletion goes up only on a pass at least this much later (not the same sync's quick extra passes).
    static let confirmAfter: TimeInterval = 60

    static func make(entries: [String: SnapshotEntry], seen: Set<String>, lists: Set<String>,
                     gone: Set<String> = [], held: HeldDeletes?, now: Date) -> DeletePlan {
        let missing = Set(entries.keys).subtracting(seen)
        // An entry from before lists were recorded can't be checked; the mass rule still covers it.
        let eligible = missing.filter { entries[$0]?.list.map { lists.contains($0) || gone.contains($0) } ?? true }
        let mass = eligible.count > massCount && eligible.count * 3 > entries.count
        guard mass else { return DeletePlan(send: eligible, kept: missing.subtracting(eligible), held: nil) }

        var send: Set<String> = []
        var nextHeld: HeldDeletes?
        if let held, now.timeIntervalSince(held.since) >= confirmAfter {
            send = eligible.intersection(held.ids)
            let rest = eligible.subtracting(send)
            nextHeld = rest.isEmpty ? nil : HeldDeletes(ids: rest, since: now)
        } else {
            nextHeld = HeldDeletes(ids: eligible, since: held?.since ?? now)
        }
        return DeletePlan(send: send, kept: missing.subtracting(send), held: nextHeld)
    }
}

enum SyncError: LocalizedError {
    case noList, fetchFailed

    var errorDescription: String? {
        switch self {
        case .noList: "No Reminders list to sync. Make one in the Reminders app."
        case .fetchFailed: "Couldn't read Apple Reminders."
        }
    }
}

/// Mirrors the server's reminders into Apple Reminders, every list (docs/API.md, "Reminders"). Each reminder
/// carries its list by name; one without a list, or in a list the phone doesn't have, goes to the default list.
@MainActor
final class ReminderSyncService: ObservableObject {
    @Published private(set) var authorization: EKAuthorizationStatus
    @Published private(set) var isSyncing = false
    @Published private(set) var lastSync: Date?
    @Published private(set) var lastError: String?
    @Published private(set) var lists: [ReminderList] = []

    private let store = EKEventStore()
    private let api: APIClient
    private let settings: AppSettings
    private var state: SyncState
    private var resyncRequested = false

    private static let stateURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("reminder-sync-state.json")
    }()

    init(api: APIClient, settings: AppSettings) {
        self.api = api
        self.settings = settings
        authorization = EKEventStore.authorizationStatus(for: .reminder)
        state = (try? Data(contentsOf: Self.stateURL)).flatMap { try? JSONDecoder().decode(SyncState.self, from: $0) }
            ?? SyncState()
        reloadLists()
    }

    var hasAccess: Bool { authorization == .fullAccess }

    func requestAccess() async {
        _ = try? await store.requestFullAccessToReminders()
        authorization = EKEventStore.authorizationStatus(for: .reminder)
        reloadLists()
    }

    func reloadLists() {
        guard hasAccess else { lists = []; return }
        lists = store.calendars(for: .reminder).map { ReminderList(id: $0.calendarIdentifier, title: $0.title) }
    }

    // MARK: Sync

    /// Safe to call from anywhere, any time; overlapping calls fold into one extra pass.
    func sync() async {
        guard settings.isConfigured else { return }
        if authorization == .notDetermined { await requestAccess() }
        guard hasAccess else { return }
        if isSyncing { resyncRequested = true; return }

        isSyncing = true
        defer { isSyncing = false }

        var passes = 0
        repeat {
            resyncRequested = false
            passes += 1
            do {
                let again = try await syncPass()
                lastError = state.held.map {
                    "Holding \($0.ids.count) deletions from Apple Reminders until the next sync sees them gone too."
                }
                lastSync = Date()
                // Reminders just created on the phone must report their apple_id back.
                if again { resyncRequested = true }
            } catch {
                lastError = error.localizedDescription
                return
            }
        } while resyncRequested && passes < 3
    }

    /// Ticks a reminder off on the phone, then syncs so the server hears about it.
    /// One that hasn't reached the phone yet gets there with a sync first. Returns whether it worked.
    @discardableResult
    func setCompleted(_ reminder: Reminder, _ done: Bool) async -> Bool {
        guard hasAccess else { return false }
        var found = localReminder(for: reminder)
        if found == nil { await sync(); found = localReminder(for: reminder) }
        guard let ek = found else { return false }
        ek.isCompleted = done
        do {
            try store.save(ek, commit: true)
        } catch {
            lastError = error.localizedDescription
            return false
        }
        await sync()
        return true
    }

    private func localReminder(for reminder: Reminder) -> EKReminder? {
        let appleID = reminder.appleId ?? state.entries.first { $0.value.serverID == reminder.id }?.key
        return appleID.flatMap(findReminder)
    }

    /// One round trip. The state is worked on as a copy and kept only when the whole pass worked, so a throw
    /// leaves the last good snapshot. Returns whether a reminder still has to report back (another pass).
    private func syncPass() async throws -> Bool {
        guard let fallback = resolveCalendar() else { throw SyncError.noList }
        let calendars = store.calendars(for: .reminder)
        var state = self.state

        let local = try await fetchReminders()
        var localByID: [String: EKReminder] = [:]
        for r in local {
            let ext: String? = r.calendarItemExternalIdentifier
            if let ext { localByID[ext] = r }
        }

        // Phone → server
        var changes: [ReminderChange] = []
        for (ext, r) in localByID {
            let entry = state.entries[ext]
            if entry == nil && r.isCompleted { continue } // don't import the lists' history
            let modified = r.lastModifiedDate ?? r.creationDate ?? Date()
            let edited = modified.timeIntervalSince(entry?.modifiedAt ?? .distantPast) > 0.5
            let moved = entry?.list != r.calendar?.title
            if let entry, !entry.needsReport, !edited, !moved { continue }
            var c = change(from: r, appleID: ext, serverID: entry?.serverID)
            // Moved to another list since the last sync: that's newer than anything the server has.
            if let entry, entry.list != nil, moved, !edited { c.modifiedAt = Wire.utc(Date()) }
            changes.append(c)
        }
        var watch = state.lists ?? ListWatch()
        let gone = watch.look(calendars.map { ($0.title, $0.source?.sourceIdentifier ?? "") },
                              used: Set(state.entries.values.compactMap(\.list)), now: Date())
        state.lists = watch
        let deletes = DeletePlan.make(entries: state.entries, seen: Set(localByID.keys),
                                      lists: Set(calendars.map(\.title)), gone: gone, held: state.held, now: Date())
        for ext in deletes.send {
            guard let entry = state.entries[ext] else { continue }
            changes.append(ReminderChange(
                id: entry.serverID, appleId: ext, title: "", notes: "", dueAt: nil,
                completed: false, modifiedAt: Wire.utc(Date()), deleted: true))
        }
        state.held = deletes.held

        let response = try await api.syncReminders(cursor: state.cursor, changes: changes,
                                                   lists: calendars.map(\.title), defaultList: fallback.title)

        for c in changes where !c.deleted { state.entries[c.appleId]?.needsReport = false; state.entries[c.appleId]?.list = c.list }

        // Server → phone
        var touched: [(ek: EKReminder, serverID: String, serverAppleID: String?, serverList: String?)] = []
        do {
            for server in response.reminders {
                let known = server.appleId
                    ?? state.entries.first(where: { $0.value.serverID == server.id })?.key
                var ek = known.flatMap { localByID[$0] ?? findReminder($0) }

                if server.deleted {
                    if let ek { try store.remove(ek, commit: false) }
                    state.entries = state.entries.filter { $0.value.serverID != server.id }
                    continue
                }
                // Missing from this fetch but not deleted (its list is away, or the delete is held): making it
                // again would be a duplicate. Report it when it's back, so the server's newer version comes down.
                if ek == nil, let known, deletes.kept.contains(known) {
                    state.entries[known]?.needsReport = true
                    continue
                }
                if ek == nil {
                    if server.completed { continue } // don't resurrect finished history
                    ek = EKReminder(eventStore: store)
                }
                guard let ek else { continue }
                let calendar = list(named: server.list, in: calendars) ?? fallback
                let moved = ek.calendar?.calendarIdentifier != calendar.calendarIdentifier
                if moved { ek.calendar = calendar }
                if apply(server, to: ek) || moved || ek.isNew { try store.save(ek, commit: false) }
                touched.append((ek, server.id, server.appleId, server.list))
            }
            try store.commit()
        } catch {
            store.reset() // nothing half-staged for the next pass's commit
            throw error
        }

        // Record what the phone looks like now, so our own writes don't echo back as phone changes.
        for t in touched {
            let ext: String? = t.ek.calendarItemExternalIdentifier
            guard let ext else { continue }
            let list = t.ek.calendar?.title
            state.entries[ext] = SnapshotEntry(
                serverID: t.serverID, modifiedAt: t.ek.lastModifiedDate ?? Date(),
                needsReport: t.serverAppleID != ext || t.serverList != list, list: list)
        }
        state.cursor = response.cursor
        self.state = state
        try persist()
        return state.entries.contains { $0.value.needsReport && !deletes.kept.contains($0.key) }
    }

    // MARK: EventKit helpers

    private func resolveCalendar() -> EKCalendar? {
        if !settings.reminderListID.isEmpty, let c = store.calendar(withIdentifier: settings.reminderListID) {
            return c
        }
        return store.defaultCalendarForNewReminders()
    }

    /// A list by name, any case, that can take reminders.
    private func list(named name: String?, in calendars: [EKCalendar]) -> EKCalendar? {
        guard let name else { return nil }
        return calendars.first { $0.allowsContentModifications && $0.title.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Every reminder in every list.
    private func fetchReminders() async throws -> [EKReminder] {
        let predicate = store.predicateForReminders(in: nil)
        return try await withCheckedThrowingContinuation { cont in
            store.fetchReminders(matching: predicate) { result in
                if let result { cont.resume(returning: result) } else { cont.resume(throwing: SyncError.fetchFailed) }
            }
        }
    }

    private func findReminder(_ appleID: String) -> EKReminder? {
        store.calendarItems(withExternalIdentifier: appleID).compactMap { $0 as? EKReminder }.first
    }

    private func dueDate(of r: EKReminder) -> Date? {
        r.dueDateComponents.flatMap { Calendar.current.date(from: $0) }
    }

    private func change(from r: EKReminder, appleID: String, serverID: String?) -> ReminderChange {
        ReminderChange(
            id: serverID, appleId: appleID, title: r.title ?? "", notes: r.notes ?? "",
            dueAt: dueDate(of: r).map(Wire.local), completed: r.isCompleted,
            modifiedAt: Wire.utc(r.lastModifiedDate ?? Date()), deleted: false, list: r.calendar?.title,
            location: Self.place(of: r))
    }

    /// The location alarms this sync looks after (#56): arriving or leaving, at a point. Reminders' "getting in or
    /// out of the car" has no point, so it's left alone.
    private static func placeAlarms(of r: EKReminder) -> [EKAlarm] {
        (r.alarms ?? []).filter {
            ($0.proximity == .enter || $0.proximity == .leave) && $0.structuredLocation?.geoLocation != nil
        }
    }

    /// The reminder's place, from its first location alarm.
    static func place(of r: EKReminder) -> ReminderPlace? {
        guard let alarm = placeAlarms(of: r).first, let spot = alarm.structuredLocation,
              let geo = spot.geoLocation else { return nil }
        let name = spot.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        return ReminderPlace(name: (name?.isEmpty ?? true) ? "Location" : name!,
                             lat: geo.coordinate.latitude, lon: geo.coordinate.longitude,
                             radiusM: spot.radius > 0 ? spot.radius : nil,
                             proximity: alarm.proximity == .leave ? "leave" : "arrive")
    }

    /// Whether the alarm already says what `p` says (to the metre).
    private static func matches(_ alarm: EKAlarm, _ p: ReminderPlace) -> Bool {
        guard let spot = alarm.structuredLocation, let geo = spot.geoLocation else { return false }
        let point = CLLocation(latitude: p.lat, longitude: p.lon)
        return geo.distance(from: point) < 1
            && (spot.title ?? "") == p.name
            && abs(spot.radius - (p.radiusM ?? 0)) < 1
            && alarm.proximity == (p.leaving ? .leave : .enter)
    }

    /// One location alarm for the server's place, so Apple Reminders alerts on arriving or leaving with the app
    /// closed. Kept on a completed reminder (Reminders doesn't alert for those), so ticking it back keeps the place.
    /// Returns whether it changed anything.
    private static func applyPlace(_ want: ReminderPlace?, to r: EKReminder) -> Bool {
        let current = placeAlarms(of: r)
        if let want {
            if current.count == 1, matches(current[0], want) { return false }
        } else if current.isEmpty {
            return false
        }
        current.forEach(r.removeAlarm)
        if let want {
            let spot = EKStructuredLocation(title: want.name)
            spot.geoLocation = CLLocation(latitude: want.lat, longitude: want.lon)
            spot.radius = want.radiusM ?? 0  // 0: the system's own
            let alarm = EKAlarm(relativeOffset: 0)
            alarm.structuredLocation = spot
            alarm.proximity = want.leaving ? .leave : .enter
            r.addAlarm(alarm)
        }
        return true
    }

    /// Makes `r` match the server's version. Returns whether anything changed.
    private func apply(_ s: Reminder, to r: EKReminder) -> Bool {
        var changed = false
        if r.title != s.title { r.title = s.title; changed = true }
        if (r.notes ?? "") != s.notes { r.notes = s.notes.isEmpty ? nil : s.notes; changed = true }
        if r.isCompleted != s.completed { r.isCompleted = s.completed; changed = true }

        let due = s.dueDate
        let localDue = dueDate(of: r)
        let sameDue = (due == nil && localDue == nil)
            || (due != nil && localDue != nil && abs(due!.timeIntervalSince(localDue!)) < 1)
        if !sameDue {
            r.dueDateComponents = due.map {
                Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: $0)
            }
            changed = true
        }

        // One absolute alarm at the due time, so Apple notifies even with the app closed.
        // A date-only due (no time of day) the user set on the phone keeps no alarm.
        let dateOnly = sameDue && r.dueDateComponents != nil && r.dueDateComponents?.hour == nil
        let wantAlarm = due != nil && !s.completed && !dateOnly
        let absolute = (r.alarms ?? []).filter { $0.absoluteDate != nil }
        let alarmOK = wantAlarm
            ? absolute.count == 1 && abs(absolute[0].absoluteDate!.timeIntervalSince(due!)) < 1
            : absolute.isEmpty
        if !alarmOK {
            absolute.forEach(r.removeAlarm)
            if wantAlarm, let due { r.addAlarm(EKAlarm(absoluteDate: due)) }
            changed = true
        }
        if Self.applyPlace(s.location, to: r) { changed = true }
        return changed
    }

    private func persist() throws {
        try JSONEncoder().encode(state).write(to: Self.stateURL, options: .atomic)
    }
}
