import AppKit
import SwiftUI

/// The Locks page (#30; Screen → Locks, and Settings → This Mac → Screen Time): the phone's locks (docs/API.md,
/// "Screen Time"), with what they close on this Mac. Four tabs, so it's never one long form:
/// - Schedule: the week with every lock painted on it (drag to draw a new one), then a card per lock.
/// - Limits: daily limits and rations.
/// - Lists: what a lock closes. Distractions (Lock now's and Coach's, kept on this Mac), the app lists (named on the
///   server, shared with the phone), and what stays open in a focus round.
/// - Browsers: the extension in each browser (`MacExtensionSection`).
/// A lock made here holds on the phone too, over the phone's own apps. While a strict lock is on, the page is locked
/// until it's over, as on the phone.
struct MacScreenTimeView: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    @AppStorage("locksTab") private var tab = Tab.schedule
    @State private var unlocking: Unlocking?
    @State private var editing: Editing?
    @State private var editingLimit: EditingLimit?
    @State private var editingList: EditingList?
    @State private var editingRation: EditingRation?
    @State private var lockingNow = false
    /// A block drawn on the week: its popover, pointing at it.
    @State private var drawn: Drawn?
    /// The drawn lock as the popover has it now, shown on the week behind.
    @State private var draft: [LockWindow] = []

    struct Drawn: Identifiable {
        let id = UUID()
        let windows: [LockWindow]
        let rect: CGRect
    }

    enum Tab: String, CaseIterable {
        case schedule, limits, lists, browsers

        var title: String {
            switch self {
            case .schedule: "Schedule"
            case .limits: "Limits"
            case .lists: "Lists"
            case .browsers: "Browsers"
            }
        }
    }

    /// A list to change: an app list (nil: a new one), Distractions, or what stays open in focus.
    struct EditingList: Identifiable {
        enum Kind { case list(ScreenList?), distractions, focus }
        let kind: Kind
        var id: String {
            switch kind {
            case .list(let list): "list\(list?.id ?? 0)"
            case .distractions: "distractions"
            case .focus: "focus"
            }
        }
    }

    struct EditingRation: Identifiable {
        let ration: ScreenRation?
        var id: Int { ration?.id ?? 0 }
    }

    struct Unlocking: Identifiable {
        let hold: MacHold
        let pass: Bool
        var id: String { hold.lock.map { "lock\($0.id)" } ?? "limit\(hold.limit?.id ?? 0)" }

        init(lock: ScreenLock, pass: Bool) { hold = MacHold(lock: lock, until: Date()); self.pass = pass }
        init(limit: ScreenLimit, pass: Bool) { hold = MacHold(limit: limit, until: Date()); self.pass = pass }
    }

    /// A limit to change, or a new one (nil).
    struct EditingLimit: Identifiable {
        let limit: ScreenLimit?
        var id: Int { limit?.id ?? 0 }
    }

    /// A lock to change, or a new one (nil).
    struct Editing: Identifiable {
        let lock: ScreenLock?
        /// A new lock as the week's popover had it.
        var draft = MacLockDraft(windows: [])
        var id: Int { lock?.id ?? 0 }
    }

    private var weekly: [ScreenLock] { screenTime.locks.filter { !$0.once && $0.id >= 0 } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                TopBlock("Locks", overline: "This Mac and your phone") {
                    if screenTime.strictOn == nil {
                        Picker("Show", selection: Binding(get: { tab }, set: { t in withAnimation(.snappy) { tab = t } })) {
                            ForEach(Tab.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                } trailing: {
                    if screenTime.strictOn == nil {
                        Button { lockingNow = true } label: {
                            MacCornerCapsule(title: screenTime.current == nil ? "Lock now" : "Locked",
                                             systemImage: screenTime.current == nil ? "lock" : "lock.fill")
                        }
                        .buttonStyle(.plain)
                        .popover(isPresented: $lockingNow, arrowEdge: .bottom) {
                            MacLockNowPanel(endEarly: { unlocking = Unlocking(lock: $0, pass: false) }) {
                                lockingNow = false
                            }
                        }
                    }
                }
                if let error = screenTime.lastError {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.footnote)
                }
                if let (lock, until) = screenTime.strictOn {
                    strictPage(lock, until: until)
                } else {
                    switch tab {
                    case .schedule: schedule
                    case .limits: limitsTab
                    case .lists: listsTab
                    case .browsers: MacExtensionSection()
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 32)
            .pageColumn(1040)
        }
        .overlay {
            // A click anywhere outside the week's popover or Lock now's closes it (the popover doesn't by itself
            // for clicks on this page, and a click on the week would otherwise do nothing).
            if drawn != nil || lockingNow {
                Color.black.opacity(0.001)
                    .contentShape(Rectangle())
                    .onTapGesture { drawn = nil; lockingNow = false }
            }
        }
        .background(Theme.grouped)
        .navigationTitle("Locks")
        .sheet(item: $unlocking) { item in MacUnlockSheet(hold: item.hold, pass: item.pass) }
        .sheet(item: $editingLimit) { item in
            NavigationStack {
                MacLimitEditor(limit: item.limit, apps: item.limit.flatMap { screenTime.limitApps[$0.id] } ?? [])
            }
        }
        .sheet(item: $editingList) { item in NavigationStack { MacListEditor(kind: item.kind) } }
        .sheet(item: $editingRation) { item in NavigationStack { MacRationEditor(ration: item.ration) } }
        .sheet(item: $editing) { item in
            NavigationStack {
                MacLockEditor(lock: item.lock, apps: item.lock.map { screenTime.lockApps[$0.id] } ?? nil,
                              phone: item.lock.flatMap { screenTime.phoneParts[$0.id] },
                              draft: item.draft)
            }
        }
        .task { await screenTime.sync() }
    }

    // MARK: Schedule

    @ViewBuilder
    private var schedule: some View {
        // Right now (#93): a line per device, what's locked and until when, the way out beside this Mac's.
        MacCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("Right now").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(screenTime.deviceNow) { now in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Image(systemName: now.symbol).font(.body.weight(.semibold))
                            .foregroundStyle(now.held ? Color.primary : .secondary).frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(Text(now.name).foregroundStyle(.secondary))  \(Text(now.state).fontWeight(.semibold))")
                            if let detail = now.detail {
                                Text(detail).font(.subheadline).foregroundStyle(.secondary)
                                    .multilineTextAlignment(.leading)
                            }
                        }
                        Spacer(minLength: 8)
                        if now.id == "mac", let (lock, _) = screenTime.current {
                            Button("End early…") { unlocking = Unlocking(lock: lock, pass: false) }
                        }
                    }
                }
            }
        }
        MacCard {
            // The schedules that are on, and the one-offs of the coming week (but the phone's: a list with nothing on the Mac).
            WeekGrid(layers: (weekly.filter(\.enabled) + screenTime.locks.filter { lock in
                        lock.once && lock.id >= 0 && screenTime.lists.first { $0.id == lock.list }?.mac.isEmpty != true
                     }).map(WeekGrid.Layer.init).filter { !$0.pieces.isEmpty }, hourHeight: 17,
                     onDrawAt: { windows, rect in drawn = Drawn(windows: windows, rect: rect) },
                     onSelect: { id in editing = weekly.first { $0.id == id }.map { Editing(lock: $0) } },
                     draft: draft)
                .popover(item: $drawn, attachmentAnchor: .rect(.rect(drawn?.rect ?? .zero)), arrowEdge: .trailing) { item in
                    MacQuickLock(windows: item.windows, onChange: { draft = $0 }, more: { more in
                        drawn = nil
                        editing = Editing(lock: nil, draft: more)
                    }, done: { drawn = nil })
                }
                .onChange(of: drawn == nil) { _, gone in if gone { draft = [] } }
        }
        MacCardsHeading(title: "Your locks",
                        detail: "Click one to change it. Aide makes them in chat too: \"no Mac after 23:00\".")
        MacCardGrid {
            ForEach(weekly) { lock in
                Button { editing = Editing(lock: lock) } label: { MacLockCard(lock: lock) }
                    .buttonStyle(.plain)
            }
            MacNewCard(title: "New lock", minHeight: 132) { editing = Editing(lock: nil) }
        }
        let once = screenTime.locks.filter { $0.once && !$0.locked && $0.id >= 0 }
        if !once.isEmpty {
            MacCardsHeading(title: "Coming up")
            MacCardGrid {
                ForEach(once) { lock in MacLockCard(lock: lock) }
            }
        }
    }

    // MARK: Limits

    @ViewBuilder
    private var limitsTab: some View {
        MacCardsHeading(title: "Daily limits",
                        detail: "So many minutes a day, then closed until midnight. Each device counts its own time.")
        MacCardGrid {
            ForEach(screenTime.limits) { limit in
                Button { editingLimit = EditingLimit(limit: limit) } label: {
                    MacLimitRow(limit: limit) { unlocking = Unlocking(limit: limit, pass: limit.strict) }
                        .macTappableCard(minHeight: 112)
                }
                .buttonStyle(.plain)
            }
            MacNewCard(title: "New limit", minHeight: 112) { editingLimit = EditingLimit(limit: nil) }
        }
        MacCardsHeading(title: "Rations",
                        detail: "Closed but for so many opens a day, shared with the phone. Pebble offers one when you try.")
        MacCardGrid {
            ForEach(screenTime.rations) { ration in
                Button { editingRation = EditingRation(ration: ration) } label: {
                    MacRationRow(ration: ration).macTappableCard(minHeight: 112)
                }
                .buttonStyle(.plain)
            }
            MacNewCard(title: "New ration", minHeight: 112) { editingRation = EditingRation(ration: nil) }
        }
    }

    // MARK: Lists

    @ViewBuilder
    private var listsTab: some View {
        MacCardsHeading(title: "What a lock closes",
                        detail: "Pick one of these in a lock, a limit or a ration. Websites close as a tab, apps quit.")
        MacCardGrid {
            Button { editingList = EditingList(kind: .distractions) } label: {
                MacListCard(name: "Distractions", apps: screenTime.usualApps,
                            note: "Lock now's, and the locks Aide sets")
            }
            .buttonStyle(.plain)
            ForEach(screenTime.lists) { list in
                Button { editingList = EditingList(kind: .list(list)) } label: {
                    MacListCard(name: list.name, apps: Set(list.mac), note: usedBy(list), only: list.isOnly)
                }
                .buttonStyle(.plain)
            }
            MacNewCard(title: "New list", minHeight: 112) { editingList = EditingList(kind: .list(nil)) }
        }
        MacCardsHeading(title: "Focus sessions",
                        detail: "A focus round closes every other app; breaks open them again. Start one from a course in Study.")
        MacCardGrid {
            Button { editingList = EditingList(kind: .focus) } label: {
                MacListCard(name: "Open during focus", apps: screenTime.focusApps, note: "Aide stays open too")
            }
            .buttonStyle(.plain)
        }
        let filter = screenTime.list(screenTime.focusFilterList)?.name
        Text("Work Focus: System Settings → Focus → Work → Add Filter → Aide, and choose a list"
             + (filter.map { " (now: \($0))." } ?? "."))
            .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 4)
    }

    /// "Used by Nights and Social".
    private func usedBy(_ list: ScreenList) -> String? {
        let names = screenTime.locks.filter { $0.list == list.id && !$0.once }.map(\.title)
            + screenTime.limits.filter { $0.list == list.id }.map(\.title)
            + screenTime.rations.filter { $0.list == list.id }.map(\.title)
        return names.isEmpty ? nil : "Used by " + names.formatted(.list(type: .and))
    }

    // MARK: A strict lock is on

    @ViewBuilder
    private func strictPage(_ lock: ScreenLock, until: Date) -> some View {
        MacCard {
            VStack(spacing: 10) {
                LivePebble(mood: "sleeping", size: 72).foregroundStyle(Theme.accent)
                Text("Locked until \(Self.time(until))").font(.title3.weight(.semibold))
                Text("\(lock.title) is \(lock.isSealed ? "sealed" : "strict"): nothing here changes until it's over.")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
        }
    }

    static func length(_ minutes: Int) -> String {
        minutes < 60 ? "\(minutes) minutes" : "\(minutes / 60) hour\(minutes > 60 ? "s" : "")"
    }

    static func time(_ date: Date) -> String { LockClock.when(date) }
}

/// A lock as a card: its colour and name, when, what it closes as icons, and a switch for a weekly one.
private struct MacLockCard: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    let lock: ScreenLock

    var body: some View {
        let tint = Theme.lockTint(lock.color, title: lock.title)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 3, style: .continuous).fill(tint).frame(width: 10, height: 10)
                Text(lock.title).font(.headline).lineLimit(1)
                Spacer(minLength: 6)
                if !lock.once {
                    Toggle(lock.title, isOn: Binding(get: { lock.enabled },
                                                     set: { on in Task { await screenTime.setEnabled(lock, on) } }))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .disabled(lock.locked)
                }
            }
            Text(when).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                MacAppIcons(ids: screenTime.apps(for: lock), size: 18, most: 6)
                Text(closes).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if let note {
                Text(note).font(.caption.weight(.medium)).foregroundStyle(lock.locked ? tint : .secondary)
            }
        }
        .macTappableCard(minHeight: 132)
        .opacity(lock.enabled ? 1 : 0.55)
    }

    private var when: String {
        if lock.once, let start = LockClock.date(lock.startsAt), let end = LockClock.date(lock.endsAt) {
            return "\(MacScreenTimeView.time(start)) – \(MacScreenTimeView.time(end))"
        }
        return LockWords.when(LockClock.pieces(lock))
    }

    private var closes: String {
        if let list = screenTime.list(lock.list) { return list.name }
        if screenTime.lockApps[lock.id] == nil { return "Distractions" }
        return MacApp.names(screenTime.apps(for: lock), most: 2)
    }

    private var note: String? {
        var parts: [String] = lock.isStrict ? ["Strict"] : []
        if lock.locked, let until = LockClock.date(lock.until) {
            parts.append("On now, until \(MacScreenTimeView.time(until))")
        } else if let open = LockClock.date(lock.openUntil) {
            parts.append("Ended early, back after \(MacScreenTimeView.time(open))")
        }
        if let agent = lock.agent { parts.append("Set by \(agent.prefix(1).uppercased() + agent.dropFirst())") }
        if let phone = screenTime.phoneParts[lock.id] {
            // A lock in two parts: this is the Mac's; the iPhone's has its own strict and free time (set there).
            let free = (phone.allowance ?? 0) > 0 ? ", \(phone.allowance ?? 0) min free" : ""
            parts.append("iPhone: \(phone.isStrict ? "strict" : "not strict")\(free)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// A list as a card: its name, its icons, the names.
private struct MacListCard: View {
    let name: String
    let apps: Set<String>
    var note: String?
    /// An allow list: these stay open, everything else closes.
    var only = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(name).font(.headline)
                if only {
                    Text("Allow list")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Theme.accent.opacity(0.18), in: Capsule())
                }
            }
            if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
            Spacer(minLength: 0)
            if apps.isEmpty {
                Text(only ? "Empty: everything closes" : "Empty: nothing closes yet")
                    .font(.subheadline).foregroundStyle(.orange)
            } else {
                MacAppIcons(ids: apps, size: 22, most: 8)
                Text(MacApp.names(apps, most: 4)).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .macTappableCard(minHeight: 112)
    }
}

/// A lock: its name, the week it holds, what it closes, Strict. A new one drawn on the overview comes with its week
/// and a name from when it starts ("Mornings"). One that's on now can only be renamed (or made strict).
private struct MacLockEditor: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    @Environment(\.dismiss) private var dismiss
    let lock: ScreenLock?

    @State private var title: String
    @State private var windows: [LockWindow]
    @State private var enabled: Bool
    @State private var strict: Bool
    @State private var ownApps: Bool
    @State private var apps: Set<String>
    @State private var isBusy = false
    @State private var list: Int?
    @State private var color: String?
    @State private var confirmDelete = false
    @State private var endingEarly: MacScreenTimeView.Unlocking?
    /// Its way out: "reason", or one of `UnlockRule`'s, with what each takes.
    @State private var wayOut: String
    @State private var textLength: Int
    @State private var newPassword = ""
    @State private var newPasswordAgain = ""
    @State private var hoursFrom: Date
    @State private var hoursTo: Date
    @State private var warn: Int
    @State private var allowance: Int
    /// The friend's current password, to loosen a lock that has one.
    @State private var friendPassword = ""
    /// The iPhone's part, when the lock is in two: its own strict and free time. Until they're changed the
    /// iPhone's rows follow this Mac's.
    let phone: ScreenLock?
    @State private var phoneTouched: Bool
    @State private var phoneStrict: Bool
    @State private var phoneAllowance: Int
    @State private var more = false

    /// `draft`: a new lock as the week's popover had it.
    init(lock: ScreenLock?, apps: Set<String>?, phone: ScreenLock? = nil, draft: MacLockDraft = MacLockDraft(windows: [])) {
        self.lock = lock
        self.phone = phone
        _phoneTouched = State(initialValue: phone != nil)
        _phoneStrict = State(initialValue: phone?.isStrict ?? false)
        _phoneAllowance = State(initialValue: phone?.allowance ?? 0)
        let rule = lock?.unlock
        _wayOut = State(initialValue: rule?.how ?? "reason")
        _textLength = State(initialValue: rule?.length ?? 300)
        _hoursFrom = State(initialValue: Self.clock(rule?.start ?? "18:00"))
        _hoursTo = State(initialValue: Self.clock(rule?.end ?? "20:00"))
        _warn = State(initialValue: lock?.warn ?? 0)
        _allowance = State(initialValue: lock?.allowance ?? 0)
        _list = State(initialValue: lock?.list ?? draft.list)
        _color = State(initialValue: lock?.color ?? draft.color)
        _title = State(initialValue: lock?.title ?? draft.title)
        _windows = State(initialValue: lock.map(LockClock.pieces) ?? draft.windows)
        _enabled = State(initialValue: lock?.enabled ?? true)
        _strict = State(initialValue: lock?.isStrict ?? draft.strict)
        _ownApps = State(initialValue: apps != nil)
        _apps = State(initialValue: apps ?? [])
    }

    /// The lock as it is now (ended early since the editor opened: free to change).
    private var live: ScreenLock? { lock.flatMap { lock in screenTime.locks.first { $0.id == lock.id } } ?? lock }
    /// Holding, or on a break from it (which still counts as on).
    private var on: Bool { live?.locked == true || onBreak != nil }
    private var onBreak: Date? { LockClock.date(live?.breakUntil).flatMap { $0 > Date() ? $0 : nil } }
    /// Its hours rule is shut now: what loosens it waits.
    private var shut: String? { MacWayOut.shut(live) }
    private var hasPassword: Bool { live?.unlock?.how == UnlockRule.password }

    private static func clock(_ hhmm: String) -> Date {
        let minutes = LockClock.minutes(hhmm) ?? 18 * 60
        return Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date()) ?? Date()
    }

    private static func hhmm(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    /// The way out as picked, nil for a reason. A password rule carries a new password only when one was typed.
    private var rule: UnlockRule? {
        switch wayOut {
        case UnlockRule.text: UnlockRule(how: wayOut, length: textLength)
        case UnlockRule.restart: UnlockRule(how: wayOut)
        case UnlockRule.password: UnlockRule(how: wayOut, password: newPassword.isEmpty ? nil : newPassword)
        case UnlockRule.hours: UnlockRule(how: wayOut, start: Self.hhmm(hoursFrom), end: Self.hhmm(hoursTo))
        default: nil
        }
    }

    /// What the way-out card can't save yet.
    private var ruleProblem: String? {
        guard wayOut == UnlockRule.password else {
            if wayOut == UnlockRule.hours, Self.hhmm(hoursFrom) == Self.hhmm(hoursTo) { return "The hours start and end at different times." }
            return nil
        }
        if hasPassword && newPassword.isEmpty && newPasswordAgain.isEmpty { return nil }
        if newPassword.count < 4 { return "Your friend types a password of at least 4 characters." }
        if newPassword != newPasswordAgain { return "The two passwords aren't the same." }
        return nil
    }
    private var suggested: String {
        LockWords.name(windows, taken: Set(screenTime.locks.filter { $0.id != lock?.id }.map(\.title)))
    }
    private var name: String {
        let typed = title.trimmingCharacters(in: .whitespaces)
        return typed.isEmpty ? suggested : typed
    }
    private var tint: Color { Theme.lockTint(color, title: name) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if on, let live { holdingNow(live) }
                closesCard
                MacCard {
                    HStack {
                        Text("2 · When").font(.headline)
                        Spacer()
                        if !windows.isEmpty && !on {
                            Button("Clear") { windows = [] }.buttonStyle(.borderless)
                        }
                    }
                    MacLockTimeRows(windows: $windows, tint: tint, disabled: on)
                    WeekGrid(layers: screenTime.locks.filter { !$0.once && $0.id >= 0 && $0.id != lock?.id }
                                .map(WeekGrid.Layer.init),
                             editing: $windows, tint: tint, hourHeight: 26, disabled: on)
                }
                hardCard
                moreCard
                if more {
                    wayOutCard
                }
                if hasPassword {
                    MacCard {
                        Text("Friend's password").font(.headline)
                        SecureField("", text: $friendPassword, prompt: Text("Your friend types it"))
                            .textFieldStyle(.roundedBorder)
                        Text("Needed to loosen it: switch it off, change its week or what it closes, its way out or "
                             + "allowance, or delete it. A new name, a heads-up or Strict don't need it.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let error = screenTime.lastError {
                    Text(error).foregroundStyle(.red).font(.footnote)
                }
                if let lock {
                    HStack {
                        Button(confirmDelete ? "Delete \(lock.title)? Click again" : "Delete lock", role: .destructive) {
                            guard confirmDelete else { confirmDelete = true; return }
                            Task {
                                isBusy = true
                                if await screenTime.delete(lock, password: friendPassword) { dismiss() }
                                isBusy = false
                            }
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.red)
                        .opacity(on || shut != nil ? 0.35 : 1)
                        .disabled(isBusy || on || shut != nil)
                        if let shut, !on {
                            Text("\(shut) can it be deleted.").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(.horizontal, 4)
                }
            }
            .padding(24)
        }
        .background(Theme.grouped)
        .macSheetTitle(lock == nil ? "New lock" : "Lock")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if isBusy { ProgressView().controlSize(.small) } else {
                    Button("Save") { Task { await save() } }
                        .disabled(windows.isEmpty || ruleProblem != nil)
                        .keyboardShortcut("s", modifiers: .command)
                }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                MacLockColorButton(color: $color, title: name, size: 18)
                TextField("Name", text: $title, prompt: Text(suggested))
                    .textFieldStyle(.plain)
                    .font(.system(size: 28, weight: .bold))
                if lock != nil {
                    // Switching it on is always fine; off waits for its hours.
                    Toggle("On", isOn: $enabled).toggleStyle(.switch)
                        .disabled(on || (shut != nil && enabled && lock?.enabled == true))
                        .opacity(on ? 0.35 : 1)
                }
            }
            Text(on ? "On now: its week and what it closes change once it's over."
                 : windows.isEmpty ? "Add a time, or drag on the week to paint when it holds."
                 : "\(LockWords.when(windows)) · \(LockWords.hours(windows))")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.leading, 30)
        }
        .padding(.horizontal, 4)
    }

    /// What it closes: Distractions, a list, or apps of its own.
    private var closesCard: some View {
        MacCard {
            Text("1 · What it closes").font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    chip("Distractions", selected: list == nil && !ownApps) { list = nil; ownApps = false }
                    ForEach(screenTime.lists) { item in
                        chip(item.name, selected: list == item.id) { list = item.id; ownApps = false }
                    }
                    chip("Its own apps", selected: list == nil && ownApps) { list = nil; ownApps = true }
                }
            }
            if list == nil && ownApps {
                MacAppGrid(apps: apps) { apps = $0 }
            } else {
                let shown = list.flatMap { screenTime.listApps($0) } ?? screenTime.usualApps
                if shown.isEmpty {
                    Text("Nothing in it yet: add apps on the Lists tab.").font(.subheadline).foregroundStyle(.orange)
                } else {
                    HStack(spacing: 10) {
                        MacAppIcons(ids: shown, size: 26, most: 10)
                        Text(MacApp.names(shown, most: 4)).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Text("Change what's in it on the Lists tab. The phone closes its own pick.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .disabled(on)
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(selected ? Theme.onAccent : .primary)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(selected ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(Theme.chip), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func holdingNote(_ lock: ScreenLock) -> String {
        if onBreak != nil, let size = lock.breakMinutes {
            return "It holds again after the break: \(lock.breaksLeft ?? 0) breaks of \(size) min left."
        }
        if onBreak != nil {
            return "It holds again after the break" + (lock.allowanceLeft.map { ": \($0) min of breaks left." } ?? ".")
        }
        if let size = lock.breakMinutes {
            return "\(lock.breaksLeft ?? 0) breaks of \(size) min left: open something it covers, and Pebble asks why."
        }
        if let shut = MacWayOut.shut(lock) { return "\(shut) can it end early, be switched off or deleted." }
        if lock.isSealed { return "Sealed: nothing ends it early. Switching it off or deleting it waits till it's over." }
        if lock.isStrict { return "Strict: it doesn't end early. Switching it off or deleting it waits till it's over." }
        return "To switch it off or delete it, end it early first."
    }

    /// It's holding: nothing here changes until it's over or ended early, and this says how.
    private func holdingNow(_ lock: ScreenLock) -> some View {
        let until = LockClock.until(lock)
        return MacCard {
            HStack(spacing: 12) {
                Image(systemName: "lock.fill").font(.title3).foregroundStyle(tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(onBreak.map { "On a break until \(LockClock.when($0))" }
                         ?? ("Holding now" + (until.map { ", until \(LockClock.when($0))" } ?? ""))).font(.headline)
                    Text(holdingNote(lock))
                        .font(.subheadline).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if onBreak != nil {
                    Button("End break") { Task { _ = await screenTime.takeBreak(lock, minutes: 0) } }
                } else {
                    if lock.breakMinutes == nil, let left = lock.allowanceLeft, left > 0 {
                        Menu("Break") {
                            ForEach([5, 10, 15, 30, 60].filter { $0 < left } + [left], id: \.self) { minutes in
                                Button(minutes == left ? "All \(left) min left" : "\(minutes) min") {
                                    Task { _ = await screenTime.takeBreak(lock, minutes: minutes) }
                                }
                            }
                        }
                        .fixedSize()
                    }
                    if !lock.isSealed, !lock.isStrict, MacWayOut.shut(lock) == nil {
                        Button("End early…") {
                            endingEarly = MacScreenTimeView.Unlocking(lock: lock, pass: false)
                        }
                    }
                }
            }
        }
        .sheet(item: $endingEarly) { item in MacUnlockSheet(hold: item.hold, pass: item.pass) }
    }

    private func save() async {
        isBusy = true
        defer { isBusy = false }
        if await screenTime.save(live, title: name, windows: windows, enabled: enabled, strict: strict, list: list,
                                 apps: list == nil && ownApps ? apps : nil, color: color, unlock: rule,
                                 warn: warn, allowance: allowance, password: friendPassword, phone: phoneChoice) {
            dismiss()
        }
    }

    /// How it can end early (not at all when strict): a reason (with a 10 s wait), a long text, a restart, a friend's
    /// password, or only in set hours. A friend's password and the hours guard switching it off, changing and
    /// deleting it too.
    private var wayOutCard: some View {
        let ruleLocked = on && live?.unlock != nil // while it holds, a way out can be added, not changed
        return MacCard {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Way out").font(.headline)
                    Text(strict ? "Strict: it doesn't end early, but this still guards switching it off and changing it."
                         : "What ending it early takes.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Picker("Way out", selection: $wayOut) {
                    Text("A reason").tag("reason")
                    Text("Type out a text").tag(UnlockRule.text)
                    Text("Restart first").tag(UnlockRule.restart)
                    Text("A friend's password").tag(UnlockRule.password)
                    Text("Only at set hours").tag(UnlockRule.hours)
                }
                .labelsHidden()
                .fixedSize()
            }
            switch wayOut {
            case UnlockRule.text:
                HStack {
                    Text("Random characters to type, no pasting")
                    Spacer()
                    Picker("Length", selection: $textLength) {
                        ForEach([50, 100, 200, 300, 500, 1000, 2000], id: \.self) { Text("\($0)").tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
                .font(.subheadline)
            case UnlockRule.restart:
                Text("Ending it early waits until this Mac (or the phone) has restarted.")
                    .font(.subheadline).foregroundStyle(.secondary)
            case UnlockRule.password:
                Text(hasPassword ? "Set. Your friend can type a new one here to change it."
                     : "Hand the Mac to a friend: they type a password you don't know. Ending it early, switching it "
                       + "off, changing or deleting it then takes them.")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                SecureField("", text: $newPassword, prompt: Text(hasPassword ? "New password (optional)" : "Password"))
                    .textFieldStyle(.roundedBorder)
                SecureField("", text: $newPasswordAgain, prompt: Text("Again"))
                    .textFieldStyle(.roundedBorder)
            case UnlockRule.hours:
                HStack(spacing: 8) {
                    Text("Only between")
                    DatePicker("From", selection: $hoursFrom, displayedComponents: .hourAndMinute).labelsHidden()
                    Text("and")
                    DatePicker("To", selection: $hoursTo, displayedComponents: .hourAndMinute).labelsHidden()
                    Spacer()
                }
                .font(.subheadline)
                Text("Outside them it can't be ended early, switched off, changed or deleted.")
                    .font(.caption).foregroundStyle(.secondary)
            default:
                Text("Say why, then wait 10 seconds. Aide sees the reason.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            if let ruleProblem {
                Text(ruleProblem).font(.caption).foregroundStyle(.orange)
            } else if ruleLocked {
                Text("It's on now: its way out changes once it's over.").font(.caption).foregroundStyle(.orange)
            }
        }
        .disabled(ruleLocked)
    }

    /// 3: how hard, on this Mac and on the iPhone: strict, and free time.
    private var hardCard: some View {
        let phoneOn = phone?.locked == true
        return MacCard {
            Text("3 · How hard").font(.headline)
            hardRow("This Mac", strict: $strict, allowance: $allowance,
                    strictLocked: on && lock?.isStrict == true, most: on ? (live?.allowance ?? 0) : nil)
            Divider()
            hardRow("iPhone",
                    strict: Binding(get: { phoneTouched ? phoneStrict : strict },
                                    set: { touchPhone(); phoneStrict = $0 }),
                    allowance: Binding(get: { phoneTouched ? phoneAllowance : allowance },
                                       set: { touchPhone(); phoneAllowance = $0 }),
                    strictLocked: phoneOn && phone?.isStrict == true,
                    most: phoneOn ? (phone?.allowance ?? 0) : nil)
            Text("Strict: no Open anyway, it doesn't end early. Free time: minutes you can take out of it each time "
                 + "it holds, a few at a time. The iPhone follows this Mac unless you change it.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func hardRow(_ device: String, strict: Binding<Bool>, allowance: Binding<Int>, strictLocked: Bool,
                         most: Int?) -> some View {
        HStack(spacing: 16) {
            Text(device).font(.subheadline.weight(.semibold)).frame(width: 80, alignment: .leading)
            Toggle("Strict", isOn: strict).toggleStyle(.switch).disabled(strictLocked)
            Spacer()
            Text("Free time").font(.subheadline).foregroundStyle(.secondary)
            Picker("Free time", selection: allowance) {
                Text("None").tag(0)
                ForEach(Set([5, 10, 15, 20, 30, 45, 60, 90, 120, allowance.wrappedValue]).sorted()
                            .filter { $0 > 0 && (most == nil || $0 <= most!) }, id: \.self) {
                    Text("\($0) min").tag($0)
                }
            }
            .labelsHidden().fixedSize()
        }
    }

    /// The first change on the iPhone's row starts it from what this Mac has.
    private func touchPhone() {
        guard !phoneTouched else { return }
        phoneStrict = strict
        phoneAllowance = allowance
        phoneTouched = true
    }

    private var phoneChoice: ScreenTimeService.PhoneChoice {
        let mine = phoneTouched ? (phoneStrict, phoneAllowance) : (strict, allowance)
        if lock?.once == true { return .unchanged }
        if mine == (strict, allowance) { return phone == nil ? .unchanged : .same }
        return .own(strict: mine.0, allowance: mine.1)
    }

    /// The rest, folded: a heads-up, and the way out.
    private var moreCard: some View {
        MacCard {
            Button {
                withAnimation(.snappy) { more.toggle() }
            } label: {
                HStack {
                    Text("More").font(.headline)
                    Spacer()
                    if !more {
                        Text(moreLine).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.down").rotationEffect(.degrees(more ? 180 : 0))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if more {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Heads-up").font(.subheadline.weight(.semibold))
                        Text("Pebble says so before it starts.").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("Heads-up", selection: $warn) {
                        Text("None").tag(0)
                        ForEach(Set([1, 5, 10, 15, 30, 60, warn]).sorted().filter { $0 > 0 }, id: \.self) {
                            Text("\($0) min before").tag($0)
                        }
                    }
                    .labelsHidden().fixedSize()
                }
            }
        }
    }

    private var moreLine: String {
        let heads = warn > 0 ? "Heads-up \(warn) min" : "No heads-up"
        let way = switch wayOut {
        case UnlockRule.text: "type a text"
        case UnlockRule.restart: "restart first"
        case UnlockRule.password: "a friend's password"
        case UnlockRule.hours: "only at set hours"
        default: "a reason"
        }
        return "\(heads) · way out: \(way)"
    }
}

/// Ending a lock or a limit early from the page: say why, then wait 10 s (a strict one: an emergency pass). Coach sees
/// the reason.
struct MacUnlockSheet: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    @Environment(\.dismiss) private var dismiss
    let hold: MacHold
    var pass = false

    @State private var reason = ""
    @State private var left = 10
    @State private var isBusy = false
    @State private var password = ""
    @State private var stepDone = false
    @State private var asked = 0
    @FocusState private var focused: Bool

    private var rule: UnlockRule? { hold.lock?.unlock }
    /// The 10 s wait, when the way out isn't already work of its own.
    private var waits: Bool { rule == nil || rule?.how == UnlockRule.hours }
    private var trimmed: String { reason.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var ready: Bool { (!waits || left == 0) && !trimmed.isEmpty && !isBusy && (rule == nil || stepDone) }

    /// A small dialog, not the usual sheet (a grouped form most of the window's size put the label on the left, the
    /// words on the right of one line and empty space below): a box to write in, the note, Keep it and Unlock.
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(pass ? "Emergency pass" : "End \(hold.title) early")
                .font(.system(size: 15, weight: .semibold, design: .rounded))
            if let lock = hold.lock, MacWayOut.isWaiting(lock) {
                RestartWaiting(lock: lock) { asked += 1; dismiss() }
                    .id(asked)
            } else {
                form
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear { focused = true }
        .task {
            while left > 0 {
                try? await Task.sleep(for: .seconds(1))
                left -= 1
            }
        }
    }

    @ViewBuilder
    private var form: some View {
            TextField("", text: $reason, prompt: Text(pass ? "What's the emergency?" : "Why do you need it now?"),
                      axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13, design: .rounded))
                .lineLimit(3...6)
                .focused($focused)
                .onSubmit { if ready { unlock() } }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            if let rule {
                WayOutStep(rule: rule, password: $password, done: $stepDone)
            }
            Group {
                if let error = screenTime.lastError {
                    Text(error).foregroundStyle(.red)
                } else {
                    Text((pass ? "Uses one of your \(screenTime.passes?.left ?? 0) passes left this month. " : "")
                         + hold.afterUnlock + " Aide sees the reason.")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Spacer()
                NudgeButton("Keep it") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if isBusy {
                    ProgressView().controlSize(.small).frame(width: 100)
                } else {
                    NudgeButton(waits && left > 0 ? "Unlock in \(left)"
                                : rule?.how == UnlockRule.restart ? "After a restart" : "Unlock",
                                prominent: true, enabled: ready) { unlock() }
                }
            }
    }

    private func unlock() {
        if let lock = hold.lock, rule?.how == UnlockRule.restart {
            MacWayOut.wait(lock, reason: trimmed)
            asked += 1
            return
        }
        Task {
            isBusy = true
            if await screenTime.unlock(hold, reason: trimmed, pass: pass, password: rule == nil ? nil : password) {
                dismiss()
            }
            isBusy = false
        }
    }
}

/// A daily limit: its minutes and days, this Mac's time in its apps today, and whether it holds.
private struct MacLimitRow: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    let limit: ScreenLimit
    let endEarly: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(limit.title).font(.headline).lineLimit(1)
                Spacer(minLength: 6)
                if screenTime.holds(limit) {
                    if limit.strict {
                        Image(systemName: "lock.fill").foregroundStyle(.secondary).help("Held until midnight")
                    } else {
                        Button("End early…", action: endEarly).controlSize(.small)
                    }
                } else {
                    Toggle(limit.title, isOn: Binding(get: { limit.enabled },
                                                      set: { on in Task { await screenTime.setEnabled(limit, on) } }))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                }
            }
            Text(limit.summary).font(.subheadline).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                MacAppIcons(ids: screenTime.apps(for: limit), size: 18, most: 6)
                Text(appsLine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if let note {
                Text(note).font(.caption.weight(.medium)).foregroundStyle(screenTime.holds(limit) ? Theme.accent : .secondary)
            }
        }
        .opacity(limit.enabled ? 1 : 0.55)
    }

    private var appsLine: String {
        if let list = screenTime.list(limit.list) { return list.name }
        let apps = screenTime.apps(for: limit)
        return apps.isEmpty ? "Nothing on this Mac: it counts only on the phone" : MacApp.names(apps, most: 2)
    }

    private var note: String? {
        var parts: [String] = limit.strict ? ["Strict"] : []
        if screenTime.holds(limit) {
            let at = screenTime.reachedHere(limit).map { " at \($0.formatted(date: .omitted, time: .shortened))" } ?? ""
            parts.append("Used up\(at), closed until midnight")
        } else if limit.openToday {
            parts.append("Ended early for today")
        } else if limit.enabled, limit.counts(on: Date()), !screenTime.apps(for: limit).isEmpty {
            let used = Int(screenTime.usedToday(limit) / 60)
            parts.append("\(used) of \(limit.minutes) min today on this Mac")
        } else if limit.enabled, !limit.counts(on: Date()) {
            parts.append("Not today")
        }
        if limit.reachedToday, screenTime.reachedHere(limit) == nil, !limit.openToday {
            parts.append("Used up on the phone")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// A daily limit: its name, minutes, days, the Mac apps it counts, Strict. A strict one used up today can only be
/// tightened (the server says no otherwise).
private struct MacLimitEditor: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    @Environment(\.dismiss) private var dismiss
    let limit: ScreenLimit?

    @State private var title: String
    @State private var minutes: Int
    @State private var days: Set<Int>
    @State private var enabled: Bool
    @State private var strict: Bool
    @State private var apps: Set<String>
    @State private var isBusy = false
    @State private var list: Int?

    private static let choices = [5, 10, 15, 20, 30, 45, 60, 90, 120, 180, 240, 360]

    init(limit: ScreenLimit?, apps: Set<String>) {
        self.limit = limit
        _list = State(initialValue: limit?.list)
        _title = State(initialValue: limit?.title ?? "Social")
        _minutes = State(initialValue: limit?.minutes ?? 30)
        _days = State(initialValue: Set(limit?.days ?? []))
        _enabled = State(initialValue: limit?.enabled ?? true)
        _strict = State(initialValue: limit?.strict ?? false)
        _apps = State(initialValue: apps)
    }

    private var held: Bool { limit.map { screenTime.holds($0) } ?? false }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $title)
            }
            Section {
                Picker("A day", selection: $minutes) {
                    ForEach(Set(Self.choices + [minutes]).sorted(), id: \.self) { Text(MacScreenTimeView.length($0)).tag($0) }
                }
                DayPicker(days: $days, tint: Theme.accent)
                if limit != nil { Toggle("On", isOn: $enabled) }
            } footer: {
                Text("None of the days picked is every day. The same limit counts on the phone, over the phone's own apps.")
            }
            Section {
                MacListPicker(list: $list).disabled(held)
                if list == nil {
                    MacAppGrid(apps: apps, locked: held) { apps = $0 }
                        .padding(.vertical, 4)
                }
            } header: {
                Text("What it counts on this Mac")
            } footer: {
                Text(list != nil ? MacListPicker.footer(screenTime, list)
                     : held ? "Used up today: its apps change tomorrow, or end it early."
                     : "This Mac's time in these, added up (a website in any browser, in front or playing on the side). "
                        + "Once it reaches the limit the apps are closed and the website's tab too, until midnight.")
            }
            Section {
                Toggle("Strict", isOn: $strict)
            } footer: {
                Text("Once it's used up, it doesn't end early, and it can't be loosened or deleted until tomorrow.")
            }
            if let limit {
                Section {
                    Button("Delete limit", role: .destructive) {
                        Task {
                            isBusy = true
                            if await screenTime.delete(limit) { dismiss() }
                            isBusy = false
                        }
                    }
                }
                .disabled(isBusy)
            }
            if let error = screenTime.lastError {
                Text(error).foregroundStyle(.red)
            }
        }
        .macSheetTitle(limit?.title ?? "New limit")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if isBusy { ProgressView().controlSize(.small) } else {
                    Button("Save") { Task { await save() } }
                        .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }

    private func save() async {
        isBusy = true
        defer { isBusy = false }
        if await screenTime.saveLimit(limit, title: title.trimmingCharacters(in: .whitespaces), minutes: minutes,
                                      days: days.sorted(), enabled: enabled, strict: strict, list: list, apps: apps) {
            dismiss()
        }
    }
}

/// "Its own apps" or one of the app lists.
private struct MacListPicker: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    @Binding var list: Int?

    var body: some View {
        Picker("List", selection: $list) {
            Text("Its own apps").tag(Int?.none)
            ForEach(screenTime.lists) { list in Text(list.name).tag(Int?.some(list.id)) }
        }
    }

    @MainActor
    static func footer(_ screenTime: ScreenTimeService, _ id: Int?) -> String {
        guard let list = screenTime.list(id) else { return "" }
        if list.mac.isEmpty {
            return "\(list.name) has nothing on this Mac yet: add apps on the Lists tab. Until then it counts nothing here."
        }
        return "\(list.name): \(MacApp.names(Set(list.mac), most: 4)) (change them on the Lists tab). The phone uses "
            + "its own pick of the same list."
    }
}

/// What a lock closes, to change: an app list (named on the server, so the phone sees the name and another Mac the
/// apps), Distractions (this Mac's, for Lock now and Coach's locks), or the apps a focus round leaves open.
private struct MacListEditor: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    @Environment(\.dismiss) private var dismiss
    let kind: MacScreenTimeView.EditingList.Kind

    @State private var name: String
    @State private var apps: Set<String>
    @State private var only: Bool
    @State private var isBusy = false
    @State private var confirmDelete = false

    init(kind: MacScreenTimeView.EditingList.Kind) {
        self.kind = kind
        _only = State(initialValue: false)
        switch kind {
        case .list(let list):
            _name = State(initialValue: list?.name ?? "")
            _apps = State(initialValue: Set(list?.mac ?? []))
            _only = State(initialValue: list?.isOnly ?? false)
        case .distractions:
            _name = State(initialValue: "Distractions")
            _apps = State(initialValue: MacLockApps.usual)
        case .focus:
            _name = State(initialValue: "Open during focus")
            _apps = State(initialValue: MacLockApps.focus)
        }
    }

    private var list: ScreenList? { if case .list(let list) = kind { list } else { nil } }
    private var isList: Bool { if case .list = kind { true } else { false } }

    /// On now: can't change (a list held strictly can only grow).
    private var frozen: Bool {
        switch kind {
        case .list: false
        case .distractions: screenTime.usualInUse
        case .focus: screenTime.focusInUse
        }
    }
    /// Loosens a list held strictly: takes something out (an allow list: adds something, or stops being one).
    private var removes: Bool {
        guard let list, screenTime.listHeldStrictly(list.id) else { return false }
        let old = Set(list.mac)
        if list.isOnly { return !only || !apps.isSubset(of: old) }
        return !old.isSubset(of: apps)
    }

    private var about: String {
        switch kind {
        case .list:
            "A lock, a limit or a ration can close this. The phone has its own pick of it, in its Screen Time page."
        case .distractions:
            "What Lock now closes, and the locks Aide sets for you. Kept on this Mac; the phone has its own."
        case .focus:
            "A focus round closes every other app on this Mac (Aide stays open, for the Study page)."
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    if isList {
                        TextField("Name", text: $name, prompt: Text("Name: Social, Games…"))
                            .textFieldStyle(.plain)
                            .font(.system(size: 28, weight: .bold))
                    } else {
                        Text(name).font(.system(size: 28, weight: .bold))
                    }
                    Text(about).font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 4)
                if isList {
                    MacCard {
                        Toggle(isOn: $only) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Allow list")
                                Text(only ? "Only these stay open while it holds: every other app and website closes."
                                     : "These close while it holds.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .toggleStyle(.phoneSwitch)
                    }
                }
                MacCard {
                    MacAppGrid(apps: apps, locked: frozen, sites: !isFocus) { apps = $0 }
                    if frozen {
                        Text("A lock that uses these is on now: change them once it's over.")
                            .font(.caption).foregroundStyle(.orange)
                    } else if removes {
                        Text(list?.isOnly == true ? "A strict lock using it is on now: you can take out, not add."
                             : "A strict lock or limit using it is on now: you can add, not take out.")
                            .font(.caption).foregroundStyle(.orange)
                    } else if only {
                        Text("Add the apps and websites to keep (youtube.com/@channel keeps one channel's videos). "
                             + "Browsers with Aide's extension stay open for the websites on it; Finder, System "
                             + "Settings and Aide never close.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if !isFocus {
                        Text("Apps quit; a website closes as a tab, before it loads with the browser extension "
                             + "(youtube.com/@channel: one channel and its videos). Finder, System Settings and Aide "
                             + "never close.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let error = screenTime.lastError {
                    Text(error).foregroundStyle(.red).font(.footnote)
                }
                if let list {
                    Button(confirmDelete ? "Delete \(list.name)? What uses it goes back to its own apps. Click again"
                           : "Delete list", role: .destructive) {
                        guard confirmDelete else { confirmDelete = true; return }
                        Task {
                            isBusy = true
                            if await screenTime.delete(list) { dismiss() }
                            isBusy = false
                        }
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.red)
                    .disabled(isBusy || screenTime.listInUse(list.id))
                    .padding(.horizontal, 4)
                }
            }
            .padding(24)
        }
        .background(Theme.grouped)
        .macSheetTitle(isList ? (list == nil ? "New list" : "List") : name)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if isBusy { ProgressView().controlSize(.small) } else {
                    Button("Save") { Task { await save() } }
                        .disabled((isList && name.trimmingCharacters(in: .whitespaces).isEmpty) || removes || frozen)
                        .keyboardShortcut("s", modifiers: .command)
                }
            }
        }
    }

    private var isFocus: Bool { if case .focus = kind { true } else { false } }

    private func save() async {
        switch kind {
        case .list(let list):
            isBusy = true
            if await screenTime.saveList(list, name: name.trimmingCharacters(in: .whitespaces), mac: apps,
                                         only: only) { dismiss() }
            isBusy = false
        case .distractions:
            screenTime.setUsualApps(apps)
            dismiss()
        case .focus:
            screenTime.setFocusApps(apps)
            dismiss()
        }
    }
}

/// A ration: its title, today's opens (every device's), or open now.
private struct MacRationRow: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    let ration: ScreenRation

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(ration.title).font(.headline).lineLimit(1)
                Spacer(minLength: 6)
                Toggle(ration.title, isOn: Binding(get: { ration.enabled },
                                                   set: { on in Task { await screenTime.setEnabled(ration, on) } }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }
            Text(today).font(.subheadline).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                MacAppIcons(ids: screenTime.apps(for: ration), size: 18, most: 6)
                Text(appsLine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .opacity(ration.enabled ? 1 : 0.55)
    }

    private var today: String {
        if screenTime.rationOpenNow(ration) { return "\(ration.summary) · open now" }
        let left = screenTime.opensLeft(ration)
        return "\(ration.summary) · \(left == 0 ? "none" : "\(left)") left today"
    }

    private var appsLine: String {
        let apps = screenTime.apps(for: ration)
        let list = screenTime.list(ration.list)?.name
        if apps.isEmpty { return list.map { "\($0): nothing on this Mac yet" } ?? "Pick a list for its Mac apps" }
        return list ?? MacApp.names(apps, most: 2)
    }
}

/// A ration: its name, opens a day, how long unused ends an open, and its list (the Mac's apps come from a list).
private struct MacRationEditor: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    @Environment(\.dismiss) private var dismiss
    let ration: ScreenRation?

    @State private var title: String
    @State private var opens: Int
    @State private var gap: Int
    @State private var list: Int?
    @State private var isBusy = false

    private static let gaps = [2, 3, 5, 10, 15, 30]

    init(ration: ScreenRation?) {
        self.ration = ration
        _title = State(initialValue: ration?.title ?? "Telegram")
        _opens = State(initialValue: ration?.opens ?? 3)
        _gap = State(initialValue: ration?.gap ?? 3)
        _list = State(initialValue: ration?.list)
    }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $title)
            }
            Section {
                Stepper("\(opens) open\(opens == 1 ? "" : "s") a day", value: $opens, in: 1...20)
                Picker("Ends after", selection: $gap) {
                    ForEach(Set(Self.gaps + [gap]).sorted(), id: \.self) { Text("\($0) minutes unused").tag($0) }
                }
            } footer: {
                Text("An open lasts while you use the app (in front, or its website in a tab); it ends once it's gone "
                     + "unused this long. The phone and the Mac share the day's opens.")
            }
            Section {
                Picker("List", selection: $list) {
                    Text("None on this Mac").tag(Int?.none)
                    ForEach(screenTime.lists) { list in Text(list.name).tag(Int?.some(list.id)) }
                }
            } footer: {
                Text(list != nil ? MacListPicker.footer(screenTime, list)
                     : "Without a list it covers nothing on this Mac; the phone uses its own pick.")
            }
            if let ration {
                Section {
                    Button("Delete ration", role: .destructive) {
                        Task {
                            isBusy = true
                            if await screenTime.delete(ration) { dismiss() }
                            isBusy = false
                        }
                    }
                }
                .disabled(isBusy)
            }
            if let error = screenTime.lastError {
                Text(error).foregroundStyle(.red)
            }
        }
        .macSheetTitle(ration?.title ?? "New ration")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if isBusy { ProgressView().controlSize(.small) } else {
                    Button("Save") {
                        Task {
                            isBusy = true
                            if await screenTime.saveRation(ration, title: title.trimmingCharacters(in: .whitespaces),
                                                           opens: opens, gap: gap, list: list) {
                                dismiss()
                            }
                            isBusy = false
                        }
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}

/// What holds right now on one device, in a plain sentence (#93), as the phone's Rules page says it.
struct DeviceNow: Identifiable {
    let id: String
    let symbol: String
    let name: String
    let state: String
    let detail: String?
    let held: Bool
}

extension ScreenTimeService {
    /// The Mac, then the iPhone: the Locks page's first lines.
    var deviceNow: [DeviceNow] { [macNow, phoneNow] }

    private var macNow: DeviceNow {
        let used = limits.filter { holds($0) }.map(\.title)
        let usedLine = used.isEmpty ? nil : "\(Self.names(used)) used up for today"
        if let (lock, until) = current {
            var parts = [lock.title, MacApp.names(apps(for: lock), most: 2)]
            if lock.isStrict { parts.append("strict") }
            if let free = freeLeft(lock) {
                let left = Int(free / 60)
                parts.append(left > 0 ? "\(left) min of free time left" : "free time used up")
            }
            return DeviceNow(id: "mac", symbol: "laptopcomputer", name: "Mac",
                             state: "Locked until \(MacScreenTimeView.time(until))",
                             detail: ([parts.joined(separator: " · ")] + [usedLine].compactMap { $0 }).joined(separator: "\n"),
                             held: true)
        }
        if let usedLine {
            return DeviceNow(id: "mac", symbol: "laptopcomputer", name: "Mac", state: usedLine,
                             detail: "Those apps open again at midnight", held: true)
        }
        return DeviceNow(id: "mac", symbol: "laptopcomputer", name: "Mac", state: "Nothing locked",
                         detail: Self.next(locks), held: false)
    }

    /// Each lock as the phone holds it: its phone part for a lock in two parts, else the lock itself unless its list
    /// has nothing picked on the phone.
    private var phoneLocks: [ScreenLock] {
        locks.compactMap { lock in
            if lock.device == "mac" { return phoneParts[lock.id] }
            if let list = list(lock.list), list.phone == false { return nil }
            return lock
        }
    }

    private var phoneNow: DeviceNow {
        let mine = phoneLocks
        if let (lock, until) = mine.compactMap({ lock in LockClock.until(lock).map { (lock, $0) } }).max(by: { $0.1 < $1.1 }) {
            var parts = [lock.title]
            if let list = list(lock.list) { parts.append(list.isOnly ? "all but \(list.name)" : list.name) }
            if lock.isStrict { parts.append("strict") }
            if let allowance = lock.allowance, allowance > 0 {
                let left = lock.allowanceLeft ?? allowance
                parts.append(left > 0 ? "\(left) min of free time left" : "free time used up")
            }
            return DeviceNow(id: "phone", symbol: "iphone", name: "iPhone",
                             state: "Locked until \(MacScreenTimeView.time(until))",
                             detail: parts.joined(separator: " · "), held: true)
        }
        return DeviceNow(id: "phone", symbol: "iphone", name: "iPhone", state: "Nothing locked",
                         detail: Self.next(mine), held: false)
    }

    /// "Next: Bedtime, Thu 23:00", the soonest start of a lock that's on.
    private static func next(_ locks: [ScreenLock]) -> String? {
        guard let (lock, at) = locks.filter(\.enabled)
            .compactMap({ lock in LockClock.date(lock.next).flatMap { $0 > Date() ? (lock, $0) : nil } })
            .min(by: { $0.1 < $1.1 }) else { return nil }
        return "Next: \(lock.title), \(MacScreenTimeView.time(at))"
    }

    private static func names(_ names: [String]) -> String {
        names.count <= 1 ? names.joined() : names.dropLast().joined(separator: ", ") + " and " + names.last!
    }
}
