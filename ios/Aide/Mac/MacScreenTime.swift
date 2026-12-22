import AppKit
import Foundation

/// Screen Time locks on the Mac (docs/API.md, "Screen Time"; issue #30). Apple's Screen Time API is iOS-only, so
/// Aide enforces the locks itself: the same locks as the phone, read from the server and worked out here
/// (`LockClock`), so a lock starts and ends on time without asking the server again. The Mac gets no silent pushes,
/// so it fetches on open and after a chat turn (`AppEnvironment`, as the phone does), every minute while running, and
/// when the Mac wakes. What a lock covers is the Mac's own (apps by bundle ID, kept on this Mac, never on the server);
/// `MacShield` covers them while a lock holds. App lists ("App lists") carry their Mac apps on the server, so a lock,
/// limit or ration with a list covers the list's; a ration ("Rations") keeps its apps closed but for the day's opens,
/// shared with the phone; the Focus filter (`AideFocusFilter`) closes a list's apps while a Focus is on.
/// The app and Aide Guard (`MacGuard`) each have one: the Guard's enforces (`enforces`), the app's is for its pages
/// and enforces only while the Guard isn't running. Each tells the other after a change.
@MainActor
final class ScreenTimeService: ObservableObject {
    @Published private(set) var locks: [ScreenLock] = []
    /// The phone's part of each lock in two, by this Mac's part's id.
    @Published private(set) var phoneParts: [Int: ScreenLock] = [:]
    @Published private(set) var passes: EmergencyPasses?
    @Published private(set) var lastError: String?
    /// The lock on now that ends last, recomputed at every start and end.
    @Published private(set) var current: (lock: ScreenLock, until: Date)?
    /// A strict lock on now: only an emergency pass ends it early, and Quit is refused.
    @Published private(set) var strictOn: (lock: ScreenLock, until: Date)?
    /// The apps a lock without its own covers (Lock now, the ones Coach sets), by bundle ID. Unlike the phone's
    /// "everything but these", the Mac's are "only these": a lock that blocks everything blocks the work too.
    @Published private(set) var usualApps: Set<String> = MacLockApps.usual
    /// The apps each lock picked for itself, by lock id.
    @Published private(set) var lockApps: [Int: Set<String>] = MacLockApps.perLock
    /// What stays open in a focus session's rounds, by bundle ID; a round closes every other app (not websites).
    @Published private(set) var focusApps: Set<String> = MacLockApps.focus
    /// Daily app limits (docs/API.md, "Daily app limits"), the same as the phone's. Each device counts its own time:
    /// here, the time this Mac spent in the limit's Mac apps (`MacUsage`).
    @Published private(set) var limits: [ScreenLimit] = []
    /// The Mac apps each limit picked for itself, by limit id. None: the limit does nothing on this Mac.
    @Published private(set) var limitApps: [Int: Set<String>] = MacLockApps.perLimit {
        didSet { MacUsage.shared.limitApps = countedApps }
    }
    /// App lists (their Mac apps live on the server) and rations.
    @Published private(set) var lists: [ScreenList] = MacLockApps.lists {
        didSet { MacUsage.shared.limitApps = countedApps }
    }
    @Published private(set) var rations: [ScreenRation] = []
    /// Each ration's open going on now: it ends at this time unless its apps are used again before.
    @Published private(set) var rationOpenUntil: [Int: Date] = [:]
    /// The list the Focus filter locks while a Focus is on.
    @Published private(set) var focusFilterList: Int? = MacLockApps.focusFilterList
    /// Opens spent here that the server hasn't had yet (offline): sent at the next sync.
    private var unsentOpens: [(ration: Int, body: RationOpenBody)] = []
    /// The limits holding now on this Mac: reached here today, not ended early.
    @Published private(set) var heldLimits: Set<Int> = []
    private var limitHits: [Int: MacLimitHit] = MacLockApps.limitHits
    private var limitOpened: [Int: String] = [:]
    /// This process keeps the limits: it notices when one is reached and tells the server. Off in the app while the
    /// Guard runs: then the app reads the Guard's hits.
    var enforces = true {
        didSet { if enforces != oldValue { checkLimits() } }
    }

    private let api: APIClient
    private var poll: Task<Void, Never>?
    private var nextTick: Task<Void, Never>?
    /// A restart's unlock went: the locks once more.
    private var needsAnotherSync = false
    private var limitCheck: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    /// The day the server last answered (`KeptLocks`).
    private var keptDay = ""

    init(api: APIClient) {
        self.api = api
        loadKept()
        poll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                await self?.sync()
            }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append(workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor [weak self] in await self?.sync() }
        })
        MacUsage.shared.limitApps = countedApps
        MacUsage.shared.onUse = { [weak self] entries, seconds in self?.used(entries, seconds) }
        #if !AIDE_GUARD
        observers.append(NotificationCenter.default.addObserver(forName: FocusFilterState.changed, object: nil,
                                                                queue: .main) { _ in
            Task { @MainActor [weak self] in
                self?.focusFilterList = MacLockApps.focusFilterList
                MacGuard.tell()
            }
        })
        #endif
        // The other side changed something: the picks again, then the server's locks.
        observers.append(MacGuard.listen { [weak self] in
            self?.reloadPicks()
            await self?.sync()
        })
        limitCheck = Task { [weak self] in
            while !Task.isCancelled {
                self?.checkLimits()
                try? await Task.sleep(for: .seconds(20))
            }
        }
        if !testLocks.isEmpty && locks.isEmpty { locks = testLocks }
        if !locks.isEmpty { tick() }
        for name in [Notification.Name.NSSystemClockDidChange, .NSSystemTimeZoneDidChange] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor [weak self] in self?.tick() }
            })
        }
    }

    /// What this Mac picked, read again (the other side may have changed it).
    func reloadPicks() {
        usualApps = MacLockApps.usual
        lockApps = MacLockApps.perLock
        focusApps = MacLockApps.focus
        limitApps = MacLockApps.perLimit
        focusFilterList = MacLockApps.focusFilterList
        if !enforces { limitHits = MacLockApps.limitHits }
    }

    /// Nothing to allow on the Mac: Aide enforces the locks itself.
    var isAuthorized: Bool { true }

    func apps(for lock: ScreenLock) -> Set<String> {
        #if DEBUG
        if lock.id < 0, let test = UserDefaults.standard.string(forKey: "shieldApps") {
            return Set(test.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        }
        #endif
        // A list locks only its Mac apps: nothing while it has none.
        if let mac = listApps(lock.list) { return mac }
        return lockApps[lock.id] ?? usualApps
    }

    func list(_ id: Int?) -> ScreenList? { id.flatMap { id in lists.first { $0.id == id } } }

    /// A list's Mac apps, nil for no list.
    func listApps(_ id: Int?) -> Set<String>? { list(id).map { Set($0.mac) } }

    /// What a lock holds, as `MacSites.covers` reads it: its apps and sites, and `MacSites.only` for an allow list.
    func entries(for lock: ScreenLock) -> Set<String> {
        var entries = apps(for: lock)
        if list(lock.list)?.isOnly == true { entries.insert(MacSites.only) }
        return entries
    }

    func entries(for list: ScreenList) -> Set<String> { Set(list.mac).union(list.isOnly ? [MacSites.only] : []) }

    /// `MacSites.covers`, with what an allow list never closes: the Mac's own (`MacLockApps.alwaysOpen`), anything
    /// that isn't an app you switch to, and the browsers the extension works in while the list has websites (it
    /// holds the rest of the web there).
    func holds(_ entries: Set<String>, over id: String) -> Bool {
        guard entries.contains(MacSites.only), MacSites.site(of: id) == nil else { return MacSites.covers(entries, id) }
        if entries.contains(id) || MacLockApps.alwaysOpen.contains(id) { return false }
        if MacExtension.takesExtension(id), entries.contains(where: MacSites.isWeb) { return false }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
        return running.isEmpty || running.contains { $0.activationPolicy == .regular }
    }

    /// What a limit counts here: its list's apps, else its own.
    func apps(for limit: ScreenLimit) -> Set<String> { listApps(limit.list) ?? limitApps[limit.id] ?? [] }

    func apps(for ration: ScreenRation) -> Set<String> { listApps(ration.list) ?? [] }

    /// Every limit's apps, for `MacUsage` to count.
    private var countedApps: [Int: Set<String>] {
        Dictionary(uniqueKeysWithValues: limits.map { ($0.id, apps(for: $0)) }.filter { !$0.1.isEmpty })
    }

    /// The lock or limit that covers an app now (the one that ends last), or nil: the app is free.
    func covering(_ bundleID: String?) -> MacHold? {
        guard let bundleID, !MacLockApps.never.contains(bundleID) else { return nil }
        let now = Date()
        let byLocks = locks.filter { $0.focus != nil ? focusCovers(bundleID) : holds(entries(for: $0), over: bundleID) }
            .compactMap { lock in holdsUntil(lock, at: now).map { MacHold(lock: lock, until: $0) } }
        let midnight = Self.midnight(after: now)
        let byLimits = limits.filter { heldLimits.contains($0.id) && MacSites.covers(apps(for: $0), bundleID) }
            .map { MacHold(limit: $0, until: midnight) }
        if let strongest = (byLocks + byLimits).max(by: { $0.until < $1.until }) { return strongest }
        if let list = list(focusFilterList), holds(entries(for: list), over: bundleID) {
            return MacHold(list: list, until: .distantFuture)
        }
        return rations.first { rationHolds($0, now) && MacSites.covers(apps(for: $0), bundleID) }
            .map { MacHold(ration: $0, until: midnight) }
    }

    /// What holds websites now, each with its list (sites and allows), for Aide's browser extension and the browsers
    /// it closes (`MacExtension`). A focus round never holds a website.
    func siteHolds(_ now: Date = Date()) -> [(hold: MacHold, entries: Set<String>)] {
        let midnight = Self.midnight(after: now)
        var out: [(hold: MacHold, entries: Set<String>)] = []
        for lock in locks where lock.focus == nil {
            if let until = holdsUntil(lock, at: now) { out.append((MacHold(lock: lock, until: until), entries(for: lock))) }
        }
        for limit in limits where heldLimits.contains(limit.id) {
            out.append((MacHold(limit: limit, until: midnight), apps(for: limit)))
        }
        if let list = list(focusFilterList) { out.append((MacHold(list: list, until: .distantFuture), entries(for: list))) }
        for ration in rations where rationHolds(ration, now) {
            out.append((MacHold(ration: ration, until: midnight), apps(for: ration)))
        }
        // An allow list holds the whole web but what's on it.
        return out.filter { $0.entries.contains { MacSites.site(of: $0) != nil || $0 == MacSites.only } }
    }

    /// The midnight that ends `now`'s day.
    private static func midnight(after now: Date) -> Date {
        let calendar = Calendar.current
        return calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now.addingTimeInterval(86400)
    }

    // MARK: Free time (a lock's allowance, docs/API.md "Screen Time")

    /// Free time used here that the server hasn't had yet, in seconds, by lock id. Kept on disk, so seconds under
    /// a minute aren't lost when Aide Guard restarts (a new Aide installed, a login).
    private var unsentFree: [Int: TimeInterval] = ScreenTimeService.stored("macUnsentFree") {
        didSet { Self.store(unsentFree, "macUnsentFree") }
    }
    /// The end of the time each lock's free time is counted for: a new time starts afresh.
    private var freeTime: [Int: Date] = ScreenTimeService.stored("macFreeTime").mapValues { Date(timeIntervalSince1970: $0) } {
        didSet { Self.store(freeTime.mapValues(\.timeIntervalSince1970), "macFreeTime") }
    }

    private static func stored(_ key: String) -> [Int: Double] {
        let raw = UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:]
        return Dictionary(uniqueKeysWithValues: raw.compactMap { k, v in Int(k).map { ($0, v) } })
    }

    private static func store(_ value: [Int: Double], _ key: String) {
        UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: value.map { (String($0.key), $0.value) }), forKey: key)
    }
    /// Each lock's free time in use here: since when (after half a minute without: each time they come back) and when last, for Pebble's heads-ups.
    private(set) var freeUse: [Int: (since: Date, last: Date)] = [:]
    private var sendingFree = false

    /// Seconds of free time left here, for a lock with an allowance: what the server last said less what's been
    /// used here since. nil: no allowance.
    func freeLeft(_ lock: ScreenLock) -> TimeInterval? {
        guard (lock.allowance ?? 0) > 0, lock.focus == nil, lock.breakMinutes == nil else { return nil }
        return max(Double(lock.allowanceLeft ?? 0) * 60 - (unsentFree[lock.id] ?? 0), 0)
    }

    /// When the lock opens, if it holds here now: it's on, and its free time is used up. While some is left, what it
    /// covers stays open and its use is counted (`used`).
    func holdsUntil(_ lock: ScreenLock, at now: Date = Date()) -> Date? {
        guard let until = LockClock.until(lock, at: now) else { return nil }
        if let free = freeLeft(lock), free > 0 { return nil }
        return until
    }

    /// Time this Mac spent on these apps and sites (`MacUsage`): out of the free time of each lock on now that covers
    /// them. Once it's used up the lock holds, and the shield looks again at once.
    private func used(_ entries: Set<String>, _ seconds: TimeInterval) {
        guard enforces else { return }
        let now = Date()
        for lock in locks where lock.focus == nil && (lock.allowance ?? 0) > 0 {
            guard let until = LockClock.until(lock, at: now) else { continue }
            if freeTime[lock.id] != until {
                freeTime[lock.id] = until
                unsentFree[lock.id] = 0
                freeUse[lock.id] = nil
            }
            let covered = self.entries(for: lock)
            guard let left = freeLeft(lock), left > 0, entries.contains(where: { holds(covered, over: $0) }) else { continue }
            unsentFree[lock.id, default: 0] += min(seconds, left)
            let since = freeUse[lock.id].flatMap { now.timeIntervalSince($0.last) < 30 ? $0.since : nil } ?? now
            freeUse[lock.id] = (since, now)
            if freeLeft(lock) == 0 { objectWillChange.send() }
        }
        sendFree()
    }

    /// Whole minutes of free time to the server, so the phone, the Locks page and Coach see what's left.
    private func sendFree() {
        guard !sendingFree, let (id, seconds) = unsentFree.first(where: { $0.value >= 60 }) else { return }
        sendingFree = true
        let minutes = Int(seconds / 60)
        Task {
            defer { sendingFree = false }
            do {
                let got = try await api.spentLock(id, minutes: minutes)
                unsentFree[id, default: 0] -= Double(minutes) * 60
                locks = locks.map { $0.id == got.id ? got : $0 }
                keep() // or a restart offline would give these minutes back
            } catch APIError.server(let code, _) where code == 400 || code == 404 {
                unsentFree[id] = 0  // over, or gone: nothing to count
            } catch {
                // Offline: kept, and counted here meanwhile.
            }
        }
    }

    // MARK: Rations (docs/API.md, "Rations")

    func rationHolds(_ ration: ScreenRation, _ now: Date = Date()) -> Bool {
        ration.enabled && (rationOpenUntil[ration.id] ?? .distantPast) <= now
    }

    func rationOpenNow(_ ration: ScreenRation) -> Bool { (rationOpenUntil[ration.id] ?? .distantPast) > Date() }

    /// Today's opens left: the server's count at the last sync, less the ones spent here it hasn't had.
    func opensLeft(_ ration: ScreenRation) -> Int {
        max(ration.leftToday - unsentOpens.filter { $0.ration == ration.id }.count, 0)
    }

    /// Spends one of today's opens here (the nudge's Open): told to the server first, so the phone's count agrees;
    /// offline, from what the Mac last knew. False when none are left.
    func openRation(_ ration: ScreenRation) async -> Bool {
        let body = RationOpenBody(key: UUID().uuidString, device: "mac", at: Date().formatted(.iso8601))
        do {
            let got = try await api.openRation(ration.id, body)
            rations = rations.map { $0.id == got.id ? got : $0 }
            lastError = nil
        } catch APIError.server(let code, let message) where code == 400 || code == 404 {
            lastError = message
            await sync()
            return false
        } catch {
            guard opensLeft(ration) > 0 else { return false }
            var granted = body
            granted.granted = true
            unsentOpens.append((ration.id, granted))
        }
        rationOpenUntil[ration.id] = Date().addingTimeInterval(Double(ration.gap) * 60)
        return true
    }

    /// One of a ration's apps or sites is in use now: its open goes on `gap` minutes more.
    func rationInUse(_ bundleID: String) {
        let now = Date()
        for ration in rations where (rationOpenUntil[ration.id] ?? .distantPast) > now
            && MacSites.covers(apps(for: ration), bundleID) {
            rationOpenUntil[ration.id] = now.addingTimeInterval(Double(ration.gap) * 60)
        }
    }

    /// Opens over (unused for `gap` minutes) close their apps again.
    private func endRationOpens() {
        let now = Date()
        // The app in front counts as use.
        if let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier { rationInUse(front) }
        let over = rationOpenUntil.filter { $0.value <= now }
        guard !over.isEmpty else { return }
        for id in over.keys { rationOpenUntil[id] = nil }
    }

    private func sendOpens() async {
        for open in unsentOpens {
            do {
                try await api.openRation(open.ration, open.body)
            } catch APIError.server(400, _), APIError.server(404, _) {
                // Gone or off: nothing to count.
            } catch {
                continue
            }
            unsentOpens.removeAll { $0.body.key == open.body.key }
        }
    }

    // MARK: App lists

    /// A list's name or Mac apps on the server (the phone sees the name; its own apps stay its own). Taking Mac apps
    /// out while a lock or limit using it holds is refused there.
    func saveList(_ list: ScreenList?, name: String, mac: Set<String>, only: Bool = false) async -> Bool {
        await change {
            if let list {
                _ = try await self.api.updateList(list.id, ScreenListBody(name: name == list.name ? nil : name,
                                                                          mac: mac.sorted(),
                                                                          only: only == list.isOnly ? nil : only))
            } else {
                _ = try await self.api.createList(ScreenListBody(name: name, mac: mac.sorted(), only: only ? true : nil))
            }
        }
    }

    func delete(_ list: ScreenList) async -> Bool {
        await change { try await self.api.deleteList(list.id) }
    }

    func listInUse(_ id: Int) -> Bool {
        locks.contains { $0.list == id && LockClock.until($0) != nil } || limits.contains { $0.list == id && holds($0) }
    }

    /// A strict lock or limit using the list holds now: its apps can be added, not taken out.
    func listHeldStrictly(_ id: Int) -> Bool {
        locks.contains { $0.list == id && $0.isStrict && LockClock.until($0) != nil }
            || limits.contains { $0.list == id && $0.strict && holds($0) }
    }

    func saveRation(_ ration: ScreenRation?, title: String, opens: Int, gap: Int, list: Int?) async -> Bool {
        await change {
            if let ration {
                _ = try await self.api.updateRation(ration.id, RationBody(title: title, opens: opens, gap: gap,
                                                                          list: list == ration.list ? nil : (list ?? 0)))
            } else {
                _ = try await self.api.createRation(RationBody(title: title, opens: opens, gap: gap, list: list))
            }
        }
    }

    func setEnabled(_ ration: ScreenRation, _ on: Bool) async {
        await change { _ = try await self.api.updateRation(ration.id, RationBody(enabled: on)) }
    }

    func delete(_ ration: ScreenRation) async -> Bool {
        await change { try await self.api.deleteRation(ration.id) }
    }

    /// A focus round covers every app you'd switch to (a regular app, or one not running) but the focus ones; never
    /// a website (the browser itself is an app) or a background helper.
    private func focusCovers(_ bundleID: String) -> Bool {
        guard MacSites.site(of: bundleID) == nil, !focusApps.contains(bundleID) else { return false }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        return running.isEmpty || running.contains { $0.activationPolicy == .regular }
    }

    /// The focus apps. Not during a round: that would be unlocking early.
    func setFocusApps(_ apps: Set<String>) {
        guard !focusInUse else { return }
        focusApps = apps
        MacLockApps.focus = apps
        MacGuard.tell()
    }

    var focusInUse: Bool { locks.contains { $0.focus != nil && LockClock.until($0) != nil } }

    /// The usual apps. Not while a lock that uses them is on: that would be unlocking early.
    func setUsualApps(_ apps: Set<String>) {
        guard !usualInUse else { return }
        usualApps = apps
        MacLockApps.usual = apps
        MacGuard.tell()
    }

    /// A lock's own apps, or nil for the usual ones. Not for a lock that's on.
    func setApps(_ apps: Set<String>?, for lock: ScreenLock) {
        guard LockClock.until(lock) == nil else { return }
        lockApps[lock.id] = apps == usualApps ? nil : apps
        MacLockApps.perLock = lockApps
        MacGuard.tell()
    }

    /// The server's locks as this Mac holds them: a lock in two parts only by its Mac part (the phone's kept aside,
    /// for the pages to say what it does there).
    private func take(_ all: [ScreenLock]) {
        locks = all.filter { $0.device != "phone" } + testLocks
        phoneParts = Dictionary(all.compactMap { lock in lock.device == "phone" ? lock.twin.map { ($0, lock) } : nil },
                                uniquingKeysWith: { a, _ in a })
    }

    // MARK: Kept on disk

    /// The server's last answer, so a restart while it can't be reached (the Mac's, Aide Guard's) still enforces.
    /// The next answer replaces it.
    private struct KeptLocks: Codable {
        let day: String
        let locks: [ScreenLock]
        let limits: [ScreenLimit]
        let rations: [ScreenRation]
    }

    private static let keptFile = URL.applicationSupportDirectory.appending(path: "Aide/locks.json")

    private func loadKept() {
        guard let data = try? Data(contentsOf: Self.keptFile),
              let kept = try? JSONDecoder().decode(KeptLocks.self, from: data) else { return }
        keptDay = kept.day
        take(kept.locks)
        limits = kept.limits
        rations = kept.rations
        // "Ended early for today" only on the day it was said.
        let today = MacUsage.key(Date())
        for limit in limits where limit.openToday && kept.day == today { limitOpened[limit.id] = today }
    }

    private func keep() {
        let kept = KeptLocks(day: keptDay, locks: locks.filter { $0.id >= 0 } + phoneParts.values, limits: limits,
                             rations: rations)
        guard let data = try? JSONEncoder().encode(kept) else { return }
        try? FileManager.default.createDirectory(at: Self.keptFile.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: Self.keptFile, options: .atomic)
    }

    /// The server's locks, then what holds now.
    func sync() async {
        await sendOpens()
        await sendHits()
        do {
            let list = try await api.locks()
            take(list.locks)
            passes = list.passes
            lastError = nil
            limits = list.limits ?? []
            if let got = list.lists {
                lists = got
                MacLockApps.lists = got
            }
            rations = list.rations ?? []
            rationOpenUntil = rationOpenUntil.filter { id, _ in rations.contains { $0.id == id && $0.enabled } }
            MacUsage.shared.limitApps = countedApps
            let today = MacUsage.key(Date())
            for limit in limits where limit.openToday { limitOpened[limit.id] = today }
            let knownLimits = Set(limits.map(\.id))
            if limitApps.keys.contains(where: { !knownLimits.contains($0) }) {
                limitApps = limitApps.filter { knownLimits.contains($0.key) }
                MacLockApps.perLimit = limitApps
            }
            checkLimits()
            await sendRestartUnlocks()
            if needsAnotherSync {
                needsAnotherSync = false
                if let again = try? await api.locks() { take(again.locks) }
            }
            // A lock gone from the server takes its apps with it.
            let known = Set(list.locks.map(\.id))
            if lockApps.keys.contains(where: { !known.contains($0) }) {
                lockApps = lockApps.filter { known.contains($0.key) }
                MacLockApps.perLock = lockApps
            }
            keptDay = today
            keep()
        } catch APIError.server(404, _) {
            return // an older server, without locks
        } catch {
            lastError = error.localizedDescription
        }
        tick()
    }

    /// What holds now, and a wake-up at the next start or end. The minute's fetch catches anything the server
    /// changed in between.
    private func tick() {
        let now = Date()
        let on = LockClock.current(locks, at: now)
        if on?.lock != current?.lock || on?.until != current?.until { current = on }
        let strict = LockClock.current(locks.filter(\.isStrict), at: now)
        if strict?.lock != strictOn?.lock || strict?.until != strictOn?.until { strictOn = strict }

        nextTick?.cancel()
        guard let next = LockClock.nextChange(locks, after: now) else { return }
        // A second past the change, so the lock's start (inclusive) or end (exclusive) has happened.
        let wait = next.timeIntervalSince(now) + 1
        nextTick = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait), clock: .continuous) // keeps counting while the Mac sleeps
            guard !Task.isCancelled else { return }
            self?.tick()
        }
    }

    /// Debug builds only: `-shieldTest 2` on launch (`-shieldStrict YES` for a strict one) adds a local 2-minute
    /// one-off over the usual apps (or `-shieldApps com.apple.iCal,com.apple.mail`, or a list's: `-shieldList 2`),
    /// never sent to the server, to try the shield without locking the phone.
    private var testLocks: [ScreenLock] = {
        #if DEBUG
        let minutes = UserDefaults.standard.integer(forKey: "shieldTest")
        guard minutes > 0 else { return [] }
        let strict = UserDefaults.standard.bool(forKey: "shieldStrict")
        let list = UserDefaults.standard.integer(forKey: "shieldList")
        let now = Date(), end = now.addingTimeInterval(Double(minutes) * 60)
        let iso = ISO8601DateFormatter()
        return [ScreenLock(id: -1, title: "Shield test", once: true, start: nil, end: nil, days: nil,
                           startsAt: iso.string(from: now), endsAt: iso.string(from: end), enabled: true,
                           strict: strict, agent: nil, locked: true, until: iso.string(from: end), openUntil: nil,
                           next: nil, summary: "Test", list: list > 0 ? list : nil)]
        #else
        return []
        #endif
    }()

    // MARK: Changes from the app (the same endpoints as the phone, so Coach sees the Mac's unlocks too)

    /// A one-off from now, for `minutes` or until `until` (at most 14 days); `sealed`: strict, and no pass ends it.
    func lockNow(minutes: Int? = nil, until: Date? = nil, strict: Bool = false, sealed: Bool = false,
                 list: Int? = nil) async {
        await change {
            _ = try await self.api.createLock(NewLock(title: self.list(list)?.name ?? "Distractions", minutes: minutes,
                                                      until: until.map { ISO8601DateFormatter().string(from: $0) },
                                                      sealed: sealed ? true : nil,
                                                      strict: strict || sealed ? true : nil, list: list))
        }
    }

    /// A weekly lock, new or changed, with the Mac apps it covers (a list's, its own, or nil: the usual ones). One
    /// that's on now only takes a new name, or strict (never back to not strict).
    /// `unlock`: its way out (nil: a reason; a new password rule carries the friend's new password); `password`: the
    /// friend's current one, when the lock has one and this loosens it.
    func save(_ lock: ScreenLock?, title: String, windows: [LockWindow], enabled: Bool,
              strict: Bool, list: Int? = nil, apps: Set<String>?,
              color: String? = nil, unlock: UnlockRule? = nil, warn: Int? = nil, allowance: Int? = nil,
              password: String? = nil, phone: PhoneChoice = .unchanged) async -> Bool {
        await change {
            var macPart = lock?.id
            if let lock {
                let on = lock.locked
                let moved = !on && windows != LockClock.pieces(lock)
                let rule = Self.ruleChange(from: lock.unlock, to: unlock)
                _ = try await self.api.updateLock(lock.id, LockPatch(title: title,
                                                                     enabled: on || enabled == lock.enabled ? nil : enabled,
                                                                     strict: on && !strict ? nil : strict,
                                                                     list: on || list == lock.list ? nil : (list ?? 0),
                                                                     windows: moved ? windows : nil,
                                                                     color: color == lock.color ? nil : (color ?? ""),
                                                                     unlock: rule,
                                                                     warn: (warn ?? 0) == (lock.warn ?? 0) ? nil : (warn ?? 0),
                                                                     allowance: (allowance ?? 0) == (lock.allowance ?? 0)
                                                                         ? nil : (allowance ?? 0),
                                                                     password: password?.isEmpty == false ? password : nil))
                if !on { self.setApps(apps, for: lock) }
            } else {
                let made = try await self.api.createLock(NewLock(title: title, strict: strict ? true : nil, list: list,
                                                                 windows: windows, color: color, unlock: unlock,
                                                                 warn: warn, allowance: allowance))
                self.lockApps[made.id] = apps == self.usualApps ? nil : apps
                MacLockApps.perLock = self.lockApps
                macPart = made.id
            }
            guard let id = macPart else { return }
            try await self.savePhonePart(id, twin: lock.flatMap { self.phoneParts[$0.id] }, phone,
                                         password: password?.isEmpty == false ? password : nil)
        }
    }

    /// What a saved lock does on the iPhone: as it was, the same as here (one lock), or its own strict and free time
    /// (a lock in two parts).
    enum PhoneChoice: Equatable {
        case unchanged, same
        case own(strict: Bool, allowance: Int)
    }

    private func savePhonePart(_ id: Int, twin: ScreenLock?, _ choice: PhoneChoice, password: String?) async throws {
        switch choice {
        case .unchanged:
            return
        case .same:
            if twin != nil { _ = try await api.joinLock(id, password: password) }
        case let .own(phoneStrict, phoneAllowance):
            let part: ScreenLock
            if let twin { part = twin } else { part = try await api.splitLock(id, device: "mac").twin }
            // While it's on the iPhone's part can only get stricter, as any lock.
            let strict: Bool? = phoneStrict == part.isStrict || (part.locked && !phoneStrict) ? nil : phoneStrict
            let allowance: Int? = phoneAllowance == (part.allowance ?? 0) ? nil : phoneAllowance
            if strict != nil || allowance != nil {
                _ = try await api.updateLock(part.id, LockPatch(strict: strict, allowance: allowance, password: password))
            }
        }
    }

    /// The way out to send, or nil when it's the same (a password rule with no new password is unchanged).
    private static func ruleChange(from old: UnlockRule?, to new: UnlockRule?) -> UnlockRule? {
        guard let new else { return old == nil ? nil : UnlockRule(how: "reason") }
        if new.how == UnlockRule.password, old?.how == UnlockRule.password, (new.password ?? "").isEmpty { return nil }
        var compare = new
        compare.open = old?.open
        return compare == old ? nil : new
    }

    /// A lock that uses the usual apps is on: they can't change until it's over.
    var usualInUse: Bool {
        locks.contains { lock in
            lock.focus == nil && lockApps[lock.id] == nil && lock.list == nil && LockClock.until(lock) != nil
        }
    }

    func setEnabled(_ lock: ScreenLock, _ on: Bool) async {
        await change { _ = try await self.api.updateLock(lock.id, LockPatch(enabled: on)) }
    }

    func unlock(_ lock: ScreenLock, reason: String, pass: Bool = false, password: String? = nil) async -> Bool {
        if lock.id < 0 {
            testLocks.removeAll { $0.id == lock.id }
            locks.removeAll { $0.id == lock.id }
            tick()
            return true
        }
        return await change { _ = try await self.api.unlock(lock.id, reason: reason, pass: pass, password: password) }
    }

    func delete(_ lock: ScreenLock, password: String? = nil) async -> Bool {
        await change { try await self.api.deleteLock(lock.id, password: password?.isEmpty == false ? password : nil) }
    }

    /// A break out of the lock's allowance (0 ends the one going): the lock comes back with its `breakUntil`, so
    /// the shield opens what it covers until then.
    func takeBreak(_ lock: ScreenLock, minutes: Int, reason: String? = nil) async -> Bool {
        await change {
            let got = try await self.api.takeBreak(lock.id, minutes: minutes, reason: reason)
            self.locks = self.locks.map { $0.id == got.id ? got : $0 }
        }
    }

    /// Unlocks waiting for a restart (`MacWayOut`): sent once the Mac has started since, while the lock still holds;
    /// forgotten once it doesn't. Only by the side that enforces, after a fetch.
    private func sendRestartUnlocks() async {
        guard enforces, !MacWayOut.waiting.isEmpty, let boot = MacWayOut.bootTime else { return }
        for wait in MacWayOut.waiting {
            guard let lock = locks.first(where: { $0.id == wait.lock }), LockClock.until(lock) != nil else {
                MacWayOut.forget(wait.lock)
                continue
            }
            guard boot > wait.at else { continue }
            MacWayOut.forget(wait.lock)
            _ = try? await api.unlock(lock.id, reason: wait.reason + " (after a restart)", pass: lock.isStrict)
            needsAnotherSync = true
        }
    }

    // MARK: Daily limits on this Mac

    /// The time this Mac spent today in a limit's apps.
    func usedToday(_ limit: ScreenLimit) -> TimeInterval {
        MacUsage.shared.limitSeconds(limit.id, apps: apps(for: limit))
    }

    /// Reached here today (when), or nil.
    func reachedHere(_ limit: ScreenLimit) -> Date? {
        guard let hit = limitHits[limit.id], hit.date == MacUsage.key(Date()) else { return nil }
        return hit.at
    }

    func holds(_ limit: ScreenLimit) -> Bool { heldLimits.contains(limit.id) }

    /// A limit whose apps have had their minutes today is reached: told to the server (so the phone and Coach see
    /// it) and held until midnight, unless it's been ended early for today.
    private func checkLimits() {
        endRationOpens()
        let now = Date()
        let today = MacUsage.key(now)
        var reached = false
        if !enforces { limitHits = MacLockApps.limitHits }
        for limit in limits where enforces && limit.enabled && limit.counts(on: now) && limitHits[limit.id]?.date != today {
            let apps = apps(for: limit)
            guard !apps.isEmpty,
                  MacUsage.shared.limitSeconds(limit.id, apps: apps, on: now) >= Double(limit.minutes) * 60 else { continue }
            limitHits[limit.id] = MacLimitHit(date: today, at: now)
            reached = true
        }
        if reached {
            limitHits = limitHits.filter { $0.value.date >= MacUsage.key(now.addingTimeInterval(-7 * 86400)) }
            MacLockApps.limitHits = limitHits
            MacGuard.tell()
            Task { await sendHits() }
        }
        let held = Set(limits.filter { limit in
            limit.enabled && limit.counts(on: now) && limitHits[limit.id]?.date == today && limitOpened[limit.id] != today
        }.map(\.id))
        if held != heldLimits { heldLimits = held }
    }

    /// Limits reached here that the server hasn't had (offline then): kept with the hit, sent until it answers.
    private func sendHits() async {
        guard enforces else { return }
        let waiting = limitHits.filter { $0.value.sent != true }
        guard !waiting.isEmpty else { return }
        let hits = waiting.map { UsageUpload.Hit(id: $0.key, date: $0.value.date, at: $0.value.at.formatted(.iso8601)) }
        guard (try? await api.uploadUsage(UsageUpload(days: [], limits: hits))) != nil else { return }
        for (id, hit) in waiting where limitHits[id]?.date == hit.date { limitHits[id]?.sent = true }
        MacLockApps.limitHits = limitHits
    }

    /// A limit's Mac apps. Not while it holds: that would be ending it early.
    func setApps(_ apps: Set<String>, for limit: ScreenLimit) {
        guard !holds(limit) else { return }
        limitApps[limit.id] = apps.isEmpty ? nil : apps
        MacLockApps.perLimit = limitApps
        checkLimits()
        MacGuard.tell()
    }

    /// A limit, new or changed, with its Mac apps.
    func saveLimit(_ limit: ScreenLimit?, title: String, minutes: Int, days: [Int], enabled: Bool, strict: Bool,
                   list: Int? = nil, apps: Set<String>) async -> Bool {
        await change {
            if let limit {
                _ = try await self.api.updateLimit(limit.id, LimitPatch(title: title, minutes: minutes, days: days,
                                                                        enabled: enabled, strict: strict,
                                                                        list: list == limit.list ? nil : (list ?? 0)))
                self.setApps(apps, for: limit)
            } else {
                let made = try await self.api.createLimit(NewLimit(title: title, minutes: minutes, days: days,
                                                                   strict: strict, list: list))
                self.limitApps[made.id] = apps.isEmpty ? nil : apps
                MacLockApps.perLimit = self.limitApps
            }
        }
    }

    func setEnabled(_ limit: ScreenLimit, _ on: Bool) async {
        await change { _ = try await self.api.updateLimit(limit.id, LimitPatch(enabled: on)) }
    }

    func delete(_ limit: ScreenLimit) async -> Bool {
        await change { try await self.api.deleteLimit(limit.id) }
    }

    /// Ends a lock early, or a limit reached today until midnight (on the phone too).
    func unlock(_ hold: MacHold, reason: String, pass: Bool = false, password: String? = nil) async -> Bool {
        if let lock = hold.lock { return await unlock(lock, reason: reason, pass: pass, password: password) }
        guard let limit = hold.limit else { return false }
        // Reached here but the server hasn't heard yet: tell it first, or it refuses to end what isn't reached.
        if !limit.reachedToday, let at = reachedHere(limit) {
            try? await api.uploadUsage(UsageUpload(days: [], limits: [.init(id: limit.id, date: MacUsage.key(at),
                                                                              at: at.formatted(.iso8601))]))
        }
        let ok = await change { _ = try await self.api.unlockLimit(limit.id, reason: reason, pass: pass) }
        if ok {
            limitOpened[limit.id] = MacUsage.key(Date())
            checkLimits()
        }
        return ok
    }

    /// One change on the server, then the list again. False (with `lastError`) if the server said no.
    @discardableResult
    private func change(_ work: () async throws -> Void) async -> Bool {
        do {
            try await work()
        } catch {
            lastError = error.localizedDescription
            return false
        }
        await sync()
        MacGuard.tell()
        return true
    }
}

/// What a lock, a limit, the Focus filter or a ration holding now is, for the shield and the unlock sheet.
struct MacHold: Equatable {
    var lock: ScreenLock?
    var limit: ScreenLimit?
    /// The Focus filter's list: it holds while the Focus is on.
    var list: ScreenList?
    /// A ration: its nudge spends an open instead of asking why.
    var ration: ScreenRation?
    let until: Date

    init(lock: ScreenLock, until: Date) { self.lock = lock; self.until = until }
    init(limit: ScreenLimit, until: Date) { self.limit = limit; self.until = until }
    init(list: ScreenList, until: Date) { self.list = list; self.until = until }
    init(ration: ScreenRation, until: Date) { self.ration = ration; self.until = until }

    var title: String { lock?.title ?? limit?.title ?? list?.name ?? ration?.title ?? "" }
    var isStrict: Bool { lock?.isStrict ?? limit?.strict ?? false }
    /// No pass ends it either.
    var isSealed: Bool { lock?.isSealed ?? false }
    var agent: String? { lock?.agent }
    /// A time as the shield and the glance say it: 07:00 today, else with the day.
    static func time(_ date: Date) -> String { LockClock.when(date) }

    /// What ending it early does.
    var afterUnlock: String {
        if limit != nil { return "Open until midnight; it counts again tomorrow." }
        return lock?.once == true ? "Ends the lock for good." : "It's back next time."
    }
}

/// A limit reached on this Mac: the local day, and when.
struct MacLimitHit: Codable {
    let date: String
    let at: Date
    /// The server has it.
    var sent: Bool? = nil
}

/// What the Mac's locks cover, kept in the app's defaults (the Guard reads them, `MacGuard.defaults`): the phone's
/// picks are tokens that mean nothing here.
enum MacLockApps {
    /// Never covered: Aide and its Guard (the shield and unlocking live there), Finder and System Settings.
    static let never: Set<String> = [MacGuard.appID, MacGuard.guardID, "com.apple.finder", "com.apple.systempreferences",
                                     "com.apple.loginwindow"]

    /// Never closed by an allow list either: the parts of macOS you'd switch to without meaning an app.
    static let alwaysOpen: Set<String> = [
        "com.apple.dock", "com.apple.Spotlight", "com.apple.controlcenter", "com.apple.notificationcenterui",
        "com.apple.systemuiserver", "com.apple.SecurityAgent", "com.apple.ScreenSaver.Engine",
        "com.apple.UserNotificationCenter", "com.apple.CoreServicesUIAgent", "com.apple.AirPlayUIAgent",
        "com.apple.wifi.WiFiAgent", "com.apple.BluetoothUIServer", "com.apple.FolderActionsDispatcher",
        "com.apple.screencaptureui", "com.apple.screenshot.launcher", "com.apple.Passwords", "com.apple.keychainaccess",
        "com.apple.SoftwareUpdate", "com.apple.installer", "com.apple.coreservices.uiagent", "com.apple.WindowManager",
    ]

    /// Until the app picker (#30, step 2), Safari.
    static var usual: Set<String> {
        get { Set(MacGuard.defaults.stringArray(forKey: "macLockUsual") ?? ["com.apple.Safari"]) }
        set { MacGuard.defaults.set(newValue.sorted(), forKey: "macLockUsual") }
    }

    /// Open in a focus round: notes, the PDFs, a calculator, a dictionary (Aide itself always is).
    static var focus: Set<String> {
        get {
            Set(MacGuard.defaults.stringArray(forKey: "macFocusApps")
                ?? ["com.apple.Notes", "com.apple.Preview", "md.obsidian", "com.apple.TextEdit", "com.apple.calculator",
                    "com.apple.Dictionary"])
        }
        set { MacGuard.defaults.set(newValue.sorted(), forKey: "macFocusApps") }
    }

    /// The app lists as last synced, for the Focus filter's choices.
    static var lists: [ScreenList] {
        get { MacGuard.defaults.data(forKey: "macScreenLists").flatMap { try? JSONDecoder().decode([ScreenList].self, from: $0) } ?? [] }
        set { MacGuard.defaults.set(try? JSONEncoder().encode(newValue), forKey: "macScreenLists") }
    }

    static var focusFilterList: Int? {
        get { MacGuard.defaults.object(forKey: "macFocusFilterList") as? Int }
        set { MacGuard.defaults.set(newValue, forKey: "macFocusFilterList") }
    }

    static var perLimit: [Int: Set<String>] {
        get { ids(MacGuard.defaults.dictionary(forKey: "macLimitApps")) }
        set { MacGuard.defaults.set(strings(newValue), forKey: "macLimitApps") }
    }

    static var limitHits: [Int: MacLimitHit] {
        get {
            guard let data = MacGuard.defaults.data(forKey: "macLimitHits"),
                  let hits = try? JSONDecoder().decode([String: MacLimitHit].self, from: data) else { return [:] }
            return Dictionary(uniqueKeysWithValues: hits.compactMap { key, value in Int(key).map { ($0, value) } })
        }
        set {
            let hits = Dictionary(uniqueKeysWithValues: newValue.map { (String($0.key), $0.value) })
            MacGuard.defaults.set(try? JSONEncoder().encode(hits), forKey: "macLimitHits")
        }
    }

    private static func ids(_ stored: [String: Any]?) -> [Int: Set<String>] {
        let stored = stored as? [String: [String]] ?? [:]
        return Dictionary(uniqueKeysWithValues: stored.compactMap { key, value in Int(key).map { ($0, Set(value)) } })
    }

    private static func strings(_ value: [Int: Set<String>]) -> [String: [String]] {
        Dictionary(uniqueKeysWithValues: value.map { (String($0.key), $0.value.sorted()) })
    }

    static var perLock: [Int: Set<String>] {
        get {
            let stored = MacGuard.defaults.dictionary(forKey: "macLockApps") as? [String: [String]] ?? [:]
            return Dictionary(uniqueKeysWithValues: stored.compactMap { key, value in Int(key).map { ($0, Set(value)) } })
        }
        set {
            MacGuard.defaults.set(Dictionary(uniqueKeysWithValues: newValue.map { (String($0.key), $0.value.sorted()) }),
                                      forKey: "macLockApps")
        }
    }
}
