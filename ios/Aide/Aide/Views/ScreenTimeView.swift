import FamilyControls
import SwiftUI

/// Settings → Screen Time (docs/API.md, "Screen Time"): allow it, the apps a lock usually leaves open, lock now, and
/// the weekly locks, each with its own apps if it wants (everything but a few at bedtime, only social apps while
/// studying). Coach sets locks in chat too. Ending one early takes a reason and a short wait. While a strict lock is
/// on, the page is locked until it's over.
struct ScreenTimeView: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    @State private var picking = false
    @State private var focusPicking = false
    @State private var alwaysPicking = false
    @State private var unlocking: Unlocking?
    @State private var adding = false

    @State private var countingPicker = false
    @State private var addingLimit = false
    @State private var unlockingLimit: ScreenLimit?
    @State private var addingList = false
    @State private var addingRation = false

    /// The sheet that ends a lock early: with a reason, or for a strict one an emergency pass.
    struct Unlocking: Identifiable {
        let lock: ScreenLock
        let pass: Bool
        var id: Int { lock.id }
    }

    var body: some View {
        list.breakReason(host: "locks")
    }

    private var list: some View {
        List {
            if let error = screenTime.lastError {
                Section { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.footnote) }
            }
            if let (lock, until) = screenTime.strictOn {
                strictPage(lock, until: until)
            } else {
                page
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.grouped)
        .navigationTitle("Locks")
        .navigationBarTitleDisplayMode(.inline)
        .familyActivityPicker(isPresented: $picking, selection: $screenTime.allowed)
        .familyActivityPicker(isPresented: $focusPicking, selection: $screenTime.focusAllowed)
        .familyActivityPicker(isPresented: $alwaysPicking, selection: $screenTime.alwaysOpen)
        .sheet(item: $unlocking) { item in
            UnlockSheet(name: item.lock.title, pass: item.pass,
                        after: item.lock.once ? "It ends for good." : "It's back next time, as usual.",
                        rule: item.lock.unlock,
                        restart: { reason in screenTime.requestRestartUnlock(item.lock, reason: reason, pass: item.pass) },
                        lockID: item.lock.id) { reason, password in
                await screenTime.unlock(item.lock, reason: reason, pass: item.pass, password: password)
            }
        }
        .sheet(item: $unlockingLimit) { limit in
            UnlockSheet(name: limit.title, pass: limit.strict, after: "It counts again tomorrow.") { reason, _ in
                await screenTime.unlock(limit, reason: reason, pass: limit.strict)
            }
        }
        .sheet(isPresented: $addingLimit) { NavigationStack { LimitEditor(limit: nil, apps: FamilyActivitySelection()) } }
        .sheet(isPresented: $addingList) { NavigationStack { ListEditor(list: nil) } }
        .sheet(isPresented: $addingRation) { NavigationStack { RationEditor(ration: nil) } }
        .familyActivityPicker(isPresented: $countingPicker, selection: $screenTime.counted)
        .sheet(isPresented: $adding) { NavigationStack { LockEditor(lock: nil, apps: LockApps(only: false, selection: screenTime.allowed)) } }
        .refreshable { await screenTime.sync() }
        .task { await screenTime.sync() }
    }

    /// A strict lock is on: nothing changes here until it's over.
    @ViewBuilder
    private func strictPage(_ lock: ScreenLock, until: Date) -> some View {
        Section {
            VStack(spacing: 10) {
                Image("Pebble-sleeping").resizable().scaledToFit().frame(width: 72, height: 72)
                if let broke = LockClock.date(lock.breakUntil), broke > Date() {
                    Text("On a break until \(Self.time(broke))").font(.title3.weight(.semibold))
                } else {
                    Text("Locked until \(Self.time(until))").font(.title3.weight(.semibold))
                }
                Text(lock.isSealed ? "\(lock.title) is sealed: nothing here changes until it's over."
                     : "\(lock.title) is strict: nothing here changes until it's over.")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
        }
        if let left = LockBook.freeLeft(lock) {
            Section {
                Label(left > 0 ? "\(left) min of free time left" : "Free time used up", systemImage: "hourglass")
            } footer: {
                Text(left > 0 ? "Its apps stay open until you've used them for \(left) min, then they lock until it's over."
                     : "Its apps are locked until it's over.")
            }
        } else if (lock.allowanceLeft ?? 0) > 0 {
            Section {
                Menu { BreakButtons(lock: lock, host: "locks") } label: { Label("Take a break", systemImage: "pause.circle") }
            } footer: {
                Text(Self.breaksLeft(lock) + " this time.")
            }
        }
        Section {
            WeekPreview()
        } header: {
            Text("This week")
        }
    }

    /// "2 breaks of 5 min left" for a lock whose breaks ask why, else "15 min of breaks left".
    static func breaksLeft(_ lock: ScreenLock) -> String {
        if let size = lock.breakMinutes {
            let left = lock.breaksLeft ?? 0
            return "\(left) break\(left == 1 ? "" : "s") of \(size) min left, each with a reason"
        }
        return "\(lock.allowanceLeft ?? 0) min of breaks left"
    }

    @ViewBuilder
    private var page: some View {
        if !screenTime.isAuthorized {
            Section {
                Button("Allow Screen Time") { Task { await screenTime.authorize() } }
            } footer: {
                Text(screenTime.authorization == .denied
                     ? "Screen Time is off for Aide. Turn it on in iOS Settings → Screen Time → Apps with Screen Time Access."
                     : "Locks keep you off your phone when you've decided to be: \"no phone for an hour\", nothing "
                        + "after 23:00. iOS asks for Face ID or your passcode once.")
            }
        }
        Section {
            if let (lock, until) = screenTime.current {
                LabeledContent {
                    Button("End early…") { unlocking = Unlocking(lock: lock, pass: false) }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Locked until \(Self.time(until))")
                        Text(lock.title).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                if let left = LockBook.freeLeft(lock) {
                    Text(left > 0 ? "\(left) min of free time left: its apps are open until it's used"
                         : "Free time used up").font(.subheadline).foregroundStyle(.secondary)
                } else if (lock.allowanceLeft ?? 0) > 0 {
                    LabeledContent {
                        Menu("Take a break") { BreakButtons(lock: lock, host: "locks") }
                    } label: {
                        Text(Self.breaksLeft(lock)).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            } else if let (lock, until) = screenTime.onBreak {
                LabeledContent {
                    Menu("Break") { BreakButtons(lock: lock, host: "locks") }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Open until \(Self.time(until))")
                        Text("\(lock.title) locks again then").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            } else {
                Menu {
                    ForEach([15, 30, 60, 120], id: \.self) { minutes in
                        Button(Self.length(minutes)) { Task { await screenTime.lockNow(minutes: minutes) } }
                    }
                    Menu {
                        ForEach([30, 60, 120, 240], id: \.self) { minutes in
                            Button(Self.length(minutes)) { Task { await screenTime.lockNow(minutes: minutes, strict: true) } }
                        }
                    } label: {
                        Label("Strict", systemImage: "lock.shield")
                    }
                    ForEach(screenTime.lists.filter { screenTime.listPick($0.id) != nil }) { list in
                        Menu {
                            ForEach([15, 30, 60, 120], id: \.self) { minutes in
                                Button(Self.length(minutes)) { Task { await screenTime.lockNow(minutes: minutes, list: list.id) } }
                            }
                        } label: {
                            Label(list.name, systemImage: "square.stack")
                        }
                    }
                } label: {
                    Label("Lock now", systemImage: "lock")
                }
                .disabled(!screenTime.isAuthorized)
            }
        } header: {
            Text("Now")
        }
        Section {
            NavigationLink { LocksWeekPage().macPageBack() } label: { WeekPreview() }
            // A lock whose list has nothing picked here is listed too (it vanished once saved, 2026-12-15), saying so.
            ForEach(screenTime.locks.filter { !$0.once }) { lock in
                NavigationLink { LockEditor(lock: lock, apps: screenTime.apps(for: lock), mac: screenTime.macParts[lock.id]).macPageBack() } label: { LockRow(lock: lock) }
            }
            ForEach(screenTime.onceGroups, id: \.first!.id) { group in
                LockRow(lock: group.first { $0.locked } ?? group[0], group: group)
            }
            Button { adding = true } label: { Label("Add a lock", systemImage: "plus") }
                .disabled(!screenTime.isAuthorized)
        } header: {
            Text("Locks")
        } footer: {
            Text("The week shows what locks this phone: tap it for the full size. Aide sets locks in chat too: "
                 + "\"lock my phone from 23:00 to 7:00 on weeknights\", \"no phone until 16:00\". A strict one doesn't "
                 + "end early, and locks this page while it's on.")
        }
        Section {
            ForEach(screenTime.limits) { limit in
                NavigationLink {
                    LimitEditor(limit: limit, apps: screenTime.limitApps[limit.id] ?? FamilyActivitySelection()).macPageBack()
                } label: {
                    LimitRow(limit: limit) { unlockingLimit = limit }
                }
            }
            Button { addingLimit = true } label: { Label("Add a limit", systemImage: "plus") }
                .disabled(!screenTime.isAuthorized)
        } header: {
            Text("Daily limits")
        } footer: {
            Text("Some apps get so much time a day, then they lock until midnight: Social, 30 minutes. Ending one "
                 + "early for the day takes a reason (a strict one doesn't end early). Aide sees them.")
        }
        Section {
            ForEach(screenTime.rations) { ration in
                NavigationLink { RationEditor(ration: ration).macPageBack() } label: { RationRow(ration: ration) }
            }
            Button { addingRation = true } label: { Label("Add a ration", systemImage: "plus") }
                .disabled(!screenTime.isAuthorized)
        } header: {
            Text("Rations")
        } footer: {
            Text("Some apps stay locked but for so many opens a day: Telegram, 3. Its lock screen has Open; an open "
                 + "lasts while you use the app and ends once it's been closed a few minutes. The Mac shares the count.")
        }
        Section {
            ForEach(screenTime.lists) { list in
                NavigationLink { ListEditor(list: list).macPageBack() } label: { ListRow(list: list) }
            }
            Button { addingList = true } label: { Label("Add a list", systemImage: "plus") }
        } header: {
            Text("App lists")
        } footer: {
            Text("Pick a set of apps once and use it in any lock, limit or ration: Work, Sleep. Each device has its "
                 + "own pick (the Mac's are in its Settings). For Work Focus: iOS Settings → Focus → Work → Add "
                 + "Filter → Aide, and choose a list.")
        }
        Section {
            PickRow(title: "Always open", value: screenTime.alwaysOpenCount == 0 ? "Nothing yet"
                    : "\(screenTime.alwaysOpenCount) app\(screenTime.alwaysOpenCount == 1 ? "" : "s")") { alwaysPicking = true }
                .disabled(!screenTime.isAuthorized || strictLimitHolds)
        } footer: {
            Text(strictLimitHolds ? "A strict limit is used up now: change these once it's over."
                 : "Never locked by any lock, limit, list or focus round: Messages, Phone, Maps. Pick apps, not "
                    + "categories: an app here stays open even inside a category a list blocks.")
        }
        Section {
            PickRow(title: "Stays open", value: screenTime.allowedCount == 0 ? "Nothing yet"
                    : "\(screenTime.allowedCount) app\(screenTime.allowedCount == 1 ? "" : "s")") { picking = true }
                .disabled(!screenTime.isAuthorized || screenTime.usualInUse)
        } header: {
            Text("Usually")
        } footer: {
            Text(screenTime.usualInUse ? "A lock that uses these is on now: change them once it's over."
                 : "For Lock now and the locks Aide sets: everything else is locked. Pick Aide too, so you can "
                    + "still end a lock early, and what you need on the way (Maps, your bank). Calls always work. "
                    + "Each lock can pick its own apps.")
        }
        Section {
            PickRow(title: "Stays open", value: screenTime.focusAllowedCount == 0 ? "Nothing yet"
                    : "\(screenTime.focusAllowedCount) app\(screenTime.focusAllowedCount == 1 ? "" : "s")") { focusPicking = true }
                .disabled(!screenTime.isAuthorized || screenTime.focusInUse)
        } header: {
            Text("During focus")
        } footer: {
            Text(screenTime.focusInUse ? "A focus round is on now: change these once it's over."
                 : "A focus session's rounds lock everything else, and its breaks open it again. Pick Aide, so the "
                    + "Study page stays open, and what you study with (Notes, Files, a dictionary). Until you pick, "
                    + "the usual ones above.")
        }
        Section {
            PickRow(title: "Counted", value: screenTime.countedCount == 0 ? "Nothing yet"
                    : "\(screenTime.countedCount) categor\(screenTime.countedCount == 1 ? "y" : "ies")") { countingPicker = true }
                .disabled(!screenTime.isAuthorized)
        } header: {
            Text("Share with Aide")
        } footer: {
            Text("Pick every category (the top row in the picker) and Aide sees how long you were on your "
                 + "phone each day, to the nearest 15 minutes. Which apps stays on this phone.")
        }
    }

    /// Always open can't change while a strict limit holds: that would open its apps early.
    private var strictLimitHolds: Bool { screenTime.limits.contains { $0.strict && screenTime.holds($0) } }

    static func length(_ minutes: Int) -> String {
        minutes < 60 ? "\(minutes) minutes" : "\(minutes / 60) hour\(minutes > 60 ? "s" : "")"
    }

    static func time(_ date: Date) -> String { LockClock.when(date) }
}

/// A row that opens something: its value and a chevron, so it reads as tappable.
private struct PickRow: View {
    let title: String
    let value: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title).foregroundStyle(Color.primary)
                Spacer()
                Text(value).foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
    }
}

/// Title, when, which apps, and who set it, with a switch for a weekly lock.
private struct LockRow: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    let lock: ScreenLock
    /// One-offs of the same name and list, said as one: `lock` is the one on now, else the first.
    var group: [ScreenLock] = []

    var body: some View {
        HStack {
            if group.count > 0 || lock.once {
                RoundedRectangle(cornerRadius: 2).fill(Theme.lockTint(lock.color, title: lock.title)).frame(width: 4)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(lock.title)
                Text(group.isEmpty ? lock.summary : LockClock.span(group)).font(.subheadline).foregroundStyle(.secondary)
                Text(appsLine).font(.caption).foregroundStyle(.secondary)
                if let note {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
                if let macLine {
                    Text(macLine).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if !lock.once {
                Toggle(lock.title, isOn: Binding(get: { lock.enabled }, set: set))
                    .labelsHidden()
                    .tint(Theme.toggle)
                    .disabled(lock.locked || closedHours)
            }
        }
        .opacity(lock.enabled ? 1 : 0.6)
        .passwordAlert("Turn off \(lock.title)", isPresented: $askingPassword) { password in
            Task { await screenTime.setEnabled(lock, false, password: password) }
        }
    }

    @State private var askingPassword = false

    /// Set hours, and now isn't one of them: nothing loosens it.
    private var closedHours: Bool { lock.unlock?.how == UnlockRule.hours && lock.unlock?.open != true }

    /// Turning off a lock with a friend's password asks for it first.
    private func set(_ on: Bool) {
        if !on && lock.unlock?.how == UnlockRule.password {
            askingPassword = true
        } else {
            Task { await screenTime.setEnabled(lock, on) }
        }
    }

    /// "Locks everything but 3 apps", "Locks 4 apps".
    private var appsLine: String {
        let text = screenTime.apps(for: lock).text
        guard text == "Nothing picked" else { return "Locks " + text.prefix(1).lowercased() + text.dropFirst() }
        if let list = screenTime.list(lock.list) {
            return list.mac.isEmpty ? "Locks nothing yet: \(list.name) has no apps picked"
                : "Mac only: \(list.name) has no apps on this phone"
        }
        return "Locks nothing yet: pick its apps"
    }

    /// A lock in two parts: what the Mac's does, beside this phone's (the lines above).
    private var macLine: String? {
        guard let mac = screenTime.macParts[lock.id] else { return nil }
        var parts = [mac.isStrict ? "strict" : "not strict"]
        if let allowance = mac.allowance, allowance > 0 { parts.append("\(allowance) min of free time") }
        if mac.locked, let until = LockClock.date(mac.until) {
            parts.append("on until \(ScreenTimeView.time(until))")
        } else if lock.locked {
            parts.append("open there now")
        }
        return "On the Mac: " + parts.joined(separator: ", ")
    }

    private var note: String? {
        var parts: [String] = lock.isStrict ? ["Strict"] : []
        if lock.locked, let until = LockClock.date(lock.until) {
            parts.append("On now, until \(ScreenTimeView.time(until))")
        } else if let broke = LockClock.date(lock.breakUntil), broke > Date() {
            parts.append("On a break until \(ScreenTimeView.time(broke))")
        } else if let open = LockClock.date(lock.openUntil) {
            parts.append("Ended early, back after \(ScreenTimeView.time(open))")
        }
        if let allowance = lock.allowance, allowance > 0 {
            parts.append(LockBook.countsFree(lock) ? "\(allowance) min of free time each time" : "\(allowance) min of breaks each time")
        }
        if let unlock = lock.unlock { parts.append(unlock.summary) }
        if let agent = lock.agent { parts.append("Set by \(agent.prefix(1).uppercased() + agent.dropFirst())") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// A weekly lock: its name, times and days. One that's on now can only be renamed.
private struct LockEditor: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    @Environment(\.dismiss) private var dismiss
    let lock: ScreenLock?

    @State private var title: String
    @State private var windows: [LockWindow]
    @State private var enabled: Bool
    @State private var strict: Bool
    @State private var isBusy = false
    /// Lock only `blocked`, or everything but `kept`. Each mode keeps its own pick, so switching loses nothing.
    @State private var only: Bool
    @State private var kept: FamilyActivitySelection
    @State private var blocked: FamilyActivitySelection
    @State private var picking = false
    /// An app list instead of its own apps.
    @State private var list: Int?
    /// This phone's pick for a list that has none here yet, saved in the list before the lock.
    @State private var listPicked = FamilyActivitySelection()
    @State private var listPicking = false
    @State private var color: String?
    @State private var way: WayOut
    @State private var warn: Int
    @State private var allowance: Int
    @State private var askingPassword = false
    @State private var askingDelete = false
    /// The Mac's part, when the lock is in two: its own strict and free time.
    let mac: ScreenLock?
    /// The Mac's rules follow this iPhone's until they're changed.
    @State private var macTouched: Bool
    @State private var more = false
    @State private var macStrict: Bool
    @State private var macAllowance: Int

    static let warns = [0, 1, 5, 10, 15, 30]
    static let allowances = [0, 5, 10, 15, 20, 30, 60]

    /// `windows`: a new lock's week, drawn on the week page.
    init(lock: ScreenLock?, apps: LockApps, windows: [LockWindow] = [], mac: ScreenLock? = nil) {
        self.lock = lock
        self.mac = mac
        _macTouched = State(initialValue: mac != nil)
        _macStrict = State(initialValue: mac?.isStrict ?? lock?.isStrict ?? false)
        _macAllowance = State(initialValue: mac?.allowance ?? lock?.allowance ?? 0)
        _way = State(initialValue: WayOut(lock?.unlock))
        _warn = State(initialValue: lock?.warn ?? 0)
        _allowance = State(initialValue: lock?.allowance ?? 0)
        _list = State(initialValue: lock?.list)
        _color = State(initialValue: lock?.color)
        _title = State(initialValue: lock?.title ?? "")
        _windows = State(initialValue: lock.map(LockClock.pieces) ?? windows)
        _enabled = State(initialValue: lock?.enabled ?? true)
        _strict = State(initialValue: lock?.isStrict ?? false)
        _only = State(initialValue: apps.only)
        _kept = State(initialValue: apps.only ? LockBook.allowed : apps.selection)
        _blocked = State(initialValue: apps.only ? apps.selection : FamilyActivitySelection())
    }

    private var apps: LockApps { LockApps(only: only, selection: only ? blocked : kept) }

    /// Three steps (2026-12-15, "I don't understand how making a lock works"): what it blocks (a list), when (the
    /// week), how hard on each device (strict, free time). The colour, the heads-up and the way out are under More.
    var body: some View {
        Form {
            Section {
                TextField("Name", text: $title)
            }
            .listRowBackground(Theme.row)
            whatSection
            whenSection
            hardSection(phone: true)
            if lock?.once != true { hardSection(phone: false) }
            moreSection
            if more { wayOutSection }
            if let lock {
                Section {
                    Button("Delete lock", role: .destructive) {
                        if lock.unlock?.how == UnlockRule.password { askingDelete = true } else { delete(lock, password: nil) }
                    }
                } footer: {
                    if closedHours { Text(hoursText) }
                }
                .listRowBackground(Theme.row)
                .disabled(isBusy || lock.locked || closedHours)
            }
            if let error = screenTime.lastError {
                Text(error).foregroundStyle(.red).listRowBackground(Theme.row)
            }
        }
        .onAppear {
            // A new lock starts on a list: the first with apps on this phone.
            if lock == nil, list == nil {
                list = (screenTime.lists.first { screenTime.listPick($0.id) != nil } ?? screenTime.lists.first)?.id
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.grouped)
        .familyActivityPicker(isPresented: $picking, selection: only ? $blocked : $kept)
        .familyActivityPicker(isPresented: $listPicking, selection: $listPicked)
        .onChange(of: list) { listPicked = FamilyActivitySelection() }
        .passwordAlert("Save the changes", isPresented: $askingPassword) { password in
            Task { await save(password: password) }
        }
        .passwordAlert("Delete \(lock?.title ?? "lock")", isPresented: $askingDelete) { password in
            if let lock { delete(lock, password: password) }
        }
        .navigationTitle(lock?.title ?? "New lock")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if lock == nil {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            ToolbarItem(placement: .confirmationAction) {
                if isBusy { ProgressView() } else {
                    Button("Save") {
                        if loosens && lock?.unlock?.how == UnlockRule.password { askingPassword = true } else { Task { await save() } }
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || windows.isEmpty
                              || way.problem(from: lock?.unlock) != nil || needsListApps)
                }
            }
        }
    }

    private var tint: Color { Theme.lockTint(color, title: title) }

    /// 1: what it blocks. A list, which has its iPhone and Mac halves; a lock with its own apps (Coach's, older
    /// ones) keeps them.
    private var whatSection: some View {
        Section {
            ListPicker(list: $list, allowOnly: true, ownApps: lock != nil && lock?.list == nil)
            if let chosen = screenTime.list(list), listEmptyHere {
                PickRow(title: chosen.isOnly ? "Stays open on this phone" : "Apps it blocks on this phone",
                        value: listPicked == FamilyActivitySelection() ? "Pick"
                            : LockApps(only: true, selection: listPicked).text) { listPicking = true }
            }
            if list == nil {
                Picker("Lock", selection: $only) {
                    Text("Everything except…").tag(false)
                    Text("Only some apps").tag(true)
                }
                .pickerStyle(.inline)
                .labelsHidden()
                PickRow(title: only ? "Apps to lock" : "Stays open", value: appsValue) { picking = true }
            }
            NavigationLink { ListEditor(list: nil) } label: {
                Label("New list", systemImage: "plus")
            }
        } header: {
            Text("1 · What it blocks")
        } footer: {
            Text(listEmptyHere ? listEmptyFooter
                 : list != nil ? (screenTime.list(list).map(listLine) ?? "")
                 : "Its own apps, on this iPhone only. A list is easier: it has the iPhone's and the Mac's apps.")
        }
        .listRowBackground(Theme.row)
        .disabled(lock?.locked == true)
    }

    /// "Blocks 8 apps and 1 category here, 38 apps and websites on the Mac."
    private func listLine(_ chosen: ScreenList) -> String {
        let here = screenTime.listPick(chosen.id).map { LockApps(only: true, selection: $0).text.lowercased() }
        let verb = chosen.isOnly ? "Keeps open" : "Blocks"
        let phone = here.map { "\(verb) \($0) on this iPhone" } ?? "Nothing on this iPhone yet"
        let mac = chosen.mac.isEmpty ? "nothing on the Mac yet" : "\(chosen.mac.count) apps and sites on the Mac"
        return "\(phone), \(mac). Change them under App lists."
    }

    /// 2: when.
    private var whenSection: some View {
        Section {
            NavigationLink {
                LockWeekPage(title: title.isEmpty ? "When" : title, windows: $windows,
                             others: screenTime.locks.filter { !$0.once && $0.id != lock?.id }.map(WeekGrid.Layer.init),
                             tint: tint, disabled: lock?.locked == true)
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(windows.isEmpty ? "Paint when it holds" : "Change the hours")
                    WeekGrid(editing: .constant(windows), tint: tint, hourHeight: 5, interactive: false)
                }
                .padding(.vertical, 4)
            }
            if lock != nil { Toggle("On", isOn: $enabled).tint(Theme.toggle).disabled(lock?.locked == true) }
        } header: {
            Text("2 · When")
        } footer: {
            if lock?.locked == true { Text("It's on now: change it once it's over, or end it early.") }
        }
        .listRowBackground(Theme.row)
        .disabled(closedHours)
    }

    /// 3: how hard, on this iPhone or on the Mac: strict, and free time.
    private func hardSection(phone: Bool) -> some View {
        let part = phone ? lock : (mac ?? lock)
        let on = part?.locked == true
        let strictOn = Binding(get: { phone || !macTouched ? strict : macStrict },
                               set: { if phone { strict = $0 } else { touchMac(); macStrict = $0 } })
        let free = Binding(get: { phone || !macTouched ? allowance : macAllowance },
                           set: { if phone { allowance = $0 } else { touchMac(); macAllowance = $0 } })
        let choices = phone ? allowanceChoices : macAllowanceChoices
        return Section {
            Toggle("Strict", isOn: strictOn).tint(Theme.toggle)
                .disabled(on && part?.isStrict == true)
            Picker("Free time", selection: free) {
                ForEach(choices, id: \.self) { m in Text(m == 0 ? "None" : "\(m) min").tag(m) }
            }
            .disabled(closedHours)
        } header: {
            Text(phone ? "3 · How hard · this iPhone" : "How hard · the Mac")
        } footer: {
            if phone {
                Text("Strict: it can't be ended early, and this page stays locked while it's on. Free time: minutes "
                     + "you can use its apps each time before it really locks.")
            } else {
                Text(macTouched && (macStrict, macAllowance) != (strict, allowance)
                     ? "The Mac has its own: the name, the hours and the list are the same. Ending it early on one "
                        + "leaves the other on."
                     : "The Mac follows this iPhone unless you change it here.")
            }
        }
        .listRowBackground(Theme.row)
    }

    /// The rest, folded: the colour, a heads-up, the way out.
    private var moreSection: some View {
        Section {
            Button {
                withAnimation { more.toggle() }
            } label: {
                HStack {
                    Text("More").foregroundStyle(.primary)
                    Spacer()
                    Text(more ? "" : "Colour, heads-up, way out").foregroundStyle(.secondary)
                    Image(systemName: more ? "chevron.up" : "chevron.down").foregroundStyle(.secondary)
                }
            }
            if more {
                ScrollView(.horizontal, showsIndicators: false) {
                    LockColorSwatches(color: $color, title: title, size: 26)
                }
                Picker("Heads-up before it starts", selection: $warn) {
                    ForEach(Set(Self.warns + [warn]).sorted(), id: \.self) { m in
                        Text(m == 0 ? "Off" : "\(m) min").tag(m)
                    }
                }
            }
        }
        .listRowBackground(Theme.row)
    }

    /// The Mac's own strict and free time: the lock in two parts, sharing the name, hours and list.
    /// The first change on the Mac's rows starts them from what this iPhone has.
    private func touchMac() {
        guard !macTouched else { return }
        macStrict = strict
        macAllowance = allowance
        macTouched = true
    }

    private var macChoice: ScreenTimeService.MacChoice {
        let mine = macTouched ? (macStrict, macAllowance) : (strict, allowance)
        if mine == (strict, allowance) { return mac == nil ? .unchanged : .same }
        return .own(strict: mine.0, allowance: mine.1)
    }

    /// While the Mac's part is on its free time can only shrink.
    private var macAllowanceChoices: [Int] {
        let all = Set(Self.allowances + [macAllowance, allowance]).sorted()
        guard let mac, mac.locked else { return all }
        return all.filter { $0 <= (mac.allowance ?? 0) }
    }

    private var appsValue: String {
        let text = apps.text
        return only ? text : text == "Everything" ? "Nothing" : text.replacingOccurrences(of: "Everything but ", with: "")
    }

    /// The chosen list has nothing picked on this phone (only the Mac's, or nothing at all).
    private var listEmptyHere: Bool { list != nil && screenTime.listPick(list) == nil }

    /// A new lock on such a list would hold nothing here: its apps are picked first ("work work", 2026-12-15).
    /// An old one may be the Mac's on purpose (Exams · Mac), so it can still be saved as it is.
    private var needsListApps: Bool { lock == nil && listEmptyHere && listPicked == FamilyActivitySelection() }

    private var listEmptyFooter: String {
        let chosen = screenTime.list(list)
        let name = chosen?.name ?? "The list"
        let mac = (chosen?.mac.isEmpty ?? true) ? "" : " (it has \(chosen?.mac.count ?? 0) on the Mac)"
        if listPicked != FamilyActivitySelection() {
            return "Saved in \(name) for this phone, so every lock using it gets them. The Mac keeps its own pick."
        }
        return "\(name) has no apps on this phone yet\(mac): pick them here, or this lock holds nothing on the "
            + "phone. They're saved in the list, for every lock that uses it."
    }

    private func save(password: String? = nil) async {
        isBusy = true
        defer { isBusy = false }
        if listEmptyHere, listPicked != FamilyActivitySelection(), let chosen = screenTime.list(list) {
            guard await screenTime.saveList(chosen, name: chosen.name, only: chosen.isOnly, apps: listPicked) else { return }
        }
        if await screenTime.save(lock, title: title.trimmingCharacters(in: .whitespaces), windows: windows,
                                 enabled: enabled, strict: strict, list: list, apps: apps, color: color, wayOut: way,
                                 warn: warn, allowance: allowance, password: password, mac: macChoice) {
            dismiss()
        }
    }

    private func delete(_ lock: ScreenLock, password: String?) {
        Task {
            isBusy = true
            if await screenTime.delete(lock, password: password) { dismiss() }
            isBusy = false
        }
    }

    /// Set hours, and now isn't one of them: nothing that loosens it.
    private var closedHours: Bool { lock?.unlock?.how == UnlockRule.hours && lock?.unlock?.open != true }

    private var hoursText: String {
        "Can be changed between \(lock?.unlock?.start ?? "") and \(lock?.unlock?.end ?? "")."
    }

    /// A change that loosens the lock: off, moved, a different way out, more allowance.
    private var loosens: Bool {
        guard let lock else { return false }
        return (lock.enabled && !enabled) || windows != LockClock.pieces(lock) || way.changed(from: lock.unlock)
            || allowance > (lock.allowance ?? 0)
    }

    /// While it's on the allowance can only shrink.
    private var allowanceChoices: [Int] {
        let all = Set(Self.allowances + [allowance]).sorted()
        guard lock?.locked == true else { return all }
        return all.filter { $0 <= (lock?.allowance ?? 0) }
    }

    private func minutesBinding(_ minutes: Binding<Int>) -> Binding<Date> {
        Binding(get: { Calendar.current.date(bySettingHour: minutes.wrappedValue / 60, minute: minutes.wrappedValue % 60,
                                             second: 0, of: Date()) ?? Date() },
                set: { date in
                    let c = Calendar.current.dateComponents([.hour, .minute], from: date)
                    minutes.wrappedValue = (c.hour ?? 0) * 60 + (c.minute ?? 0)
                })
    }

    /// How it can be ended early, beyond a reason.
    private var wayOutSection: some View {
        Section {
            Picker("Way out", selection: $way.kind) {
                ForEach(WayOut.Kind.allCases) { kind in Text(kind.title).tag(kind) }
            }
            switch way.kind {
            case .text:
                Picker("Length", selection: $way.length) {
                    ForEach(Set(WayOut.lengths + [way.length]).sorted(), id: \.self) { Text("\($0) characters").tag($0) }
                }
            case .password:
                SecureField(lock?.unlock?.how == UnlockRule.password ? "New password (blank keeps it)" : "Your friend types it",
                            text: $way.password)
                SecureField("Again", text: $way.again)
            case .hours:
                DatePicker("From", selection: minutesBinding($way.start), displayedComponents: .hourAndMinute)
                DatePicker("To", selection: minutesBinding($way.end), displayedComponents: .hourAndMinute)
            default:
                EmptyView()
            }
        } header: {
            Text("Way out")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(wayOutFooter)
                if let problem = way.problem(from: lock?.unlock) { Text(problem).foregroundStyle(.red) }
                if closedHours { Text(hoursText) }
            }
        }
        .listRowBackground(Theme.row)
        .disabled(closedHours)
    }

    private var wayOutFooter: String {
        switch way.kind {
        case .reason: "Ending it early takes a reason, which Aide sees."
        case .text: "To end it early you type out that many random characters, with no paste, as well as a reason."
        case .restart: "To end it early you restart the phone, then open Aide: it ends then."
        case .password: "To end it early, or loosen it, a friend types their password: you don't know it."
        case .hours: "It can be ended early or changed only between those hours."
        }
    }
}

/// Ending a lock or a limit early: say why, then wait a few seconds. Coach sees the reason.
private struct UnlockSheet: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    @Environment(\.dismiss) private var dismiss
    let name: String
    /// An emergency pass, for a strict one.
    var pass = false
    /// What happens after: "It ends for good."
    let after: String
    /// The lock's harder way out, if it has one (docs/API.md, `unlock`); nil for a reason alone.
    var rule: UnlockRule? = nil
    /// Restart first: asks to end it once the phone has restarted.
    var restart: ((String) -> Void)? = nil
    var lockID: Int? = nil
    /// The reason, and a friend's password where the way out is one.
    let unlock: (String, String?) async -> Bool

    static let wait = 10
    @State private var reason = ""
    @State private var left = UnlockSheet.wait
    @State private var isBusy = false
    /// The text to type out: new each time the sheet opens.
    @State private var code = ""
    @State private var typed = ""
    @State private var password = ""

    private var how: String? { rule?.how }

    private var reasonGiven: Bool { !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Set hours, and now isn't one of them.
    private var closed: Bool { how == UnlockRule.hours && rule?.open != true }

    private var ready: Bool {
        guard left == 0, reasonGiven, !closed else { return false }
        switch how {
        case UnlockRule.text: return UnlockText.matches(typed, code)
        case UnlockRule.password: return !password.isEmpty
        default: return true
        }
    }

    private var waitingForRestart: Bool { how == UnlockRule.restart && lockID.flatMap(RestartRequests.waiting) != nil }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(pass ? "What's the emergency?" : "Why now?", text: $reason, axis: .vertical)
                        .lineLimit(2...4)
                } footer: {
                    Text((pass ? "Uses one of your \(screenTime.passes?.left ?? 0) passes left this month. " : "")
                         + after + " Aide sees the reason.")
                }
                .listRowBackground(Theme.row)
                switch how {
                case UnlockRule.text:
                    Section {
                        Text(UnlockText.grouped(code)).font(.system(.body, design: .monospaced)).textSelection(.disabled)
                        TypedOnlyField(text: $typed).frame(height: 24)
                    } header: {
                        Text("Type this out")
                    } footer: {
                        Text(typed.isEmpty || UnlockText.matches(typed, code) ? "No pasting: type it key by key."
                             : "\(typed.filter { !$0.isWhitespace }.count) of \(code.count) typed, and not all of it matches yet.")
                    }
                    .listRowBackground(Theme.row)
                case UnlockRule.password:
                    Section {
                        SecureField("Your friend types the password", text: $password)
                    }
                    .listRowBackground(Theme.row)
                case UnlockRule.restart:
                    Section {
                        Text(waitingForRestart ? "Waiting for a restart. Restart your iPhone, then open Aide: it ends then."
                             : "Restart your iPhone, then open Aide: it ends then.")
                        if waitingForRestart, let lockID {
                            Button("Cancel the request") { RestartRequests.cancel(lockID); dismiss() }
                        }
                    }
                    .listRowBackground(Theme.row)
                case UnlockRule.hours:
                    if closed {
                        Section {
                            Text("It can be ended between \(rule?.start ?? "") and \(rule?.end ?? "").")
                        }
                        .listRowBackground(Theme.row)
                    }
                default:
                    EmptyView()
                }
                if let error = screenTime.lastError {
                    Text(error).foregroundStyle(.red).listRowBackground(Theme.row)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.grouped)
            .navigationTitle(pass ? "Emergency pass" : "End \(name) early")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Keep it") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if isBusy { ProgressView() } else {
                        Button(left > 0 ? "\(how == UnlockRule.restart ? "Ask" : "Unlock") (\(left))"
                               : how == UnlockRule.restart ? "Ask" : "Unlock") {
                            let why = reason.trimmingCharacters(in: .whitespacesAndNewlines)
                            if how == UnlockRule.restart {
                                restart?(why)
                                dismiss()
                                return
                            }
                            Task {
                                isBusy = true
                                if await unlock(why, how == UnlockRule.password ? password : nil) { dismiss() }
                                isBusy = false
                            }
                        }
                        .disabled(!ready)
                    }
                }
            }
            .onAppear {
                if how == UnlockRule.text, code.isEmpty { code = UnlockText.make(rule?.length ?? 300) }
            }
            .task {
                while left > 0 {
                    try? await Task.sleep(for: .seconds(1))
                    left -= 1
                }
            }
        }
        .presentationDetents(how == UnlockRule.text ? [.large] : [.medium, .large])
    }
}

/// A limit: its title, how much a day, and today: reached at 14:20 (with End for today), ended early, or not today.
private struct LimitRow: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    let limit: ScreenLimit
    let endEarly: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(limit.title)
                Text(limit.summary).font(.subheadline).foregroundStyle(.secondary)
                Text(appsLine).font(.caption).foregroundStyle(.secondary)
                if let note {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if screenTime.holds(limit) {
                if limit.strict {
                    Image(systemName: "lock.fill").foregroundStyle(.secondary).accessibilityLabel("Held until midnight")
                } else {
                    Button("End…", action: endEarly).buttonStyle(.bordered)
                }
            } else {
                Toggle(limit.title, isOn: Binding(get: { limit.enabled },
                                                  set: { on in Task { await screenTime.setEnabled(limit, on) } }))
                    .labelsHidden()
                    .tint(Theme.toggle)
            }
        }
        .opacity(limit.enabled ? 1 : 0.6)
    }

    private var appsLine: String {
        let text = LockApps(only: true, selection: screenTime.limitPick(limit)).text
        let list = screenTime.list(limit.list).map { "\($0.name): " } ?? ""
        return text == "Nothing picked" ? "\(list)No apps on this phone yet: pick them" : "Counts \(list)" + text
    }

    private var note: String? {
        var parts: [String] = limit.strict ? ["Strict"] : []
        if screenTime.holds(limit) {
            let at = screenTime.reachedAt(limit).map { " at \($0.formatted(date: .omitted, time: .shortened))" } ?? ""
            parts.append("Reached\(at), locked until midnight")
        } else if screenTime.reachedAt(limit) != nil {
            parts.append("Ended early for today")
        } else if limit.enabled && !limit.counts() {
            parts.append("Not today")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// A daily limit: its name, how much a day, the days, the apps, strict. A strict one reached today can only be
/// tightened until tomorrow.
private struct LimitEditor: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    @Environment(\.dismiss) private var dismiss
    let limit: ScreenLimit?

    @State private var title: String
    @State private var minutes: Int
    @State private var days: Set<Int>
    @State private var enabled: Bool
    @State private var strict: Bool
    @State private var apps: FamilyActivitySelection
    @State private var picking = false
    @State private var isBusy = false
    @State private var list: Int?

    static let choices = [5, 10, 15, 20, 30, 45, 60, 90, 120, 180, 240]

    init(limit: ScreenLimit?, apps: FamilyActivitySelection) {
        self.limit = limit
        _list = State(initialValue: limit?.list)
        _title = State(initialValue: limit?.title ?? "Social")
        _minutes = State(initialValue: limit?.minutes ?? 30)
        _days = State(initialValue: Set(limit?.days ?? []))
        _enabled = State(initialValue: limit?.enabled ?? true)
        _strict = State(initialValue: limit?.strict ?? false)
        _apps = State(initialValue: apps)
    }

    /// Strict and used up today: nothing that loosens it until tomorrow.
    private var held: Bool { limit.map { $0.strict && screenTime.holds($0) } ?? false }

    private var amounts: [Int] {
        let all = Set(Self.choices + [minutes])
        return all.filter { !held || $0 <= (limit?.minutes ?? 0) }.sorted()
    }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $title)
            } footer: {
                Text("Aide sees this name, not the apps.")
            }
            .listRowBackground(Theme.row)
            Section {
                Picker("A day", selection: $minutes) {
                    ForEach(amounts, id: \.self) { m in Text(Self.amount(m)).tag(m) }
                }
                DayPicker(days: $days, tint: Theme.accent)
                    .disabled(held)
                if limit != nil { Toggle("On", isOn: $enabled).tint(Theme.toggle).disabled(held) }
            } footer: {
                Text(held ? "It's strict and used up today: it can only get tighter until tomorrow."
                     : "The days it counts on; none picked is every day. Time used earlier today counts too.")
            }
            .listRowBackground(Theme.row)
            Section {
                ListPicker(list: $list).disabled(held)
                if list == nil {
                    PickRow(title: "Apps", value: appsValue) { picking = true }
                        .disabled(held)
                }
            } footer: {
                Text(list != nil ? ListPicker.footer(screenTime, list)
                     : "Their time is added up; once it reaches the limit, they all lock until midnight. Picking a "
                        + "category (Social) covers apps you install later too.")
            }
            .listRowBackground(Theme.row)
            Section {
                Toggle("Strict", isOn: $strict).tint(Theme.toggle).disabled(held)
            } footer: {
                Text("Once it's used up, it doesn't end early, and can't be loosened until the next day.")
            }
            .listRowBackground(Theme.row)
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
                .listRowBackground(Theme.row)
                .disabled(isBusy || held)
            }
            if let error = screenTime.lastError {
                Text(error).foregroundStyle(.red).listRowBackground(Theme.row)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.grouped)
        .familyActivityPicker(isPresented: $picking, selection: $apps)
        .navigationTitle(limit?.title ?? "New limit")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if limit == nil {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            ToolbarItem(placement: .confirmationAction) {
                if isBusy { ProgressView() } else {
                    Button("Save") {
                        Task {
                            isBusy = true
                            if await screenTime.saveLimit(limit, title: title.trimmingCharacters(in: .whitespaces),
                                                          minutes: minutes, days: days.sorted(), enabled: enabled,
                                                          strict: strict, list: list, apps: apps) {
                                dismiss()
                            }
                            isBusy = false
                        }
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty
                              || (list == nil && apps == FamilyActivitySelection()))
                }
            }
        }
    }

    private var appsValue: String {
        let text = LockApps(only: true, selection: apps).text
        return text == "Nothing picked" ? "Pick" : text
    }

    /// "30 min", "1 h 30 min".
    static func amount(_ minutes: Int) -> String {
        let h = minutes / 60, m = minutes % 60
        return [h > 0 ? "\(h) h" : nil, m > 0 ? "\(m) min" : nil].compactMap { $0 }.joined(separator: " ")
    }
}

/// "Its own apps" or one of the app lists.
private struct ListPicker: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    @Binding var list: Int?
    /// Allow lists ("only these stay open") work in locks; limits and rations count what's on a list, so not those.
    var allowOnly = false
    /// "Its own apps": limits and rations, and a lock that already has them. A new lock takes a list.
    var ownApps = true

    var body: some View {
        Picker("List", selection: $list) {
            if ownApps || list == nil { Text("Its own apps").tag(Int?.none) }
            ForEach(screenTime.lists.filter { allowOnly || !$0.isOnly || $0.id == list }) { list in
                Text(list.isOnly ? "\(list.name) (only these open)" : list.name).tag(Int?.some(list.id))
            }
        }
    }

    @MainActor
    static func footer(_ screenTime: ScreenTimeService, _ id: Int?) -> String {
        let name = screenTime.list(id)?.name ?? "The list"
        guard let picked = screenTime.listPick(id) else {
            return "\(name) has no apps on this phone yet: pick them under App lists. Until then it locks and counts "
                + "nothing here."
        }
        if screenTime.list(id)?.isOnly == true {
            return "\(name) keeps \(LockApps(only: true, selection: picked).text.lowercased()) open on this phone and "
                + "locks everything else. The Mac uses its own pick of the same list."
        }
        return "\(name) blocks \(LockApps(only: true, selection: picked).text.lowercased()) on this phone, and "
            + "nothing else (change them under App lists). The Mac uses its own pick of the same list."
    }
}

/// A list: its name, and how many apps it has here and on the Mac.
private struct ListRow: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    let list: ScreenList

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(list.name)
            Text(line).font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private var line: String {
        let here = screenTime.listPick(list.id).map { (list.isOnly ? "Keeps open " : "Blocks ")
            + LockApps(only: true, selection: $0).text.lowercased() } ?? "Nothing picked here"
        return list.mac.isEmpty ? here : "\(here) · \(list.mac.count) on the Mac"
    }
}

/// A list's name and this phone's pick of it: the apps it blocks. While a strict lock or limit using it holds, apps
/// can't be taken out (any other can be unlocked with a reason anyway).
private struct ListEditor: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    @Environment(\.dismiss) private var dismiss
    let list: ScreenList?

    @State private var name: String
    @State private var only: Bool
    @State private var apps: FamilyActivitySelection
    @State private var picking = false
    @State private var isBusy = false

    init(list: ScreenList?) {
        self.list = list
        _name = State(initialValue: list?.name ?? "")
        _only = State(initialValue: list?.isOnly ?? false)
        _apps = State(initialValue: list.flatMap { LockBook.listApps[$0.id] } ?? FamilyActivitySelection())
    }

    private var inUse: Bool { list.map { screenTime.listInUse($0.id) } ?? false }
    private var original: FamilyActivitySelection { list.flatMap { screenTime.listApps[$0.id] } ?? FamilyActivitySelection() }
    /// Taking apps out while a strict lock or limit holds would unlock them early, which takes a pass.
    private var removes: Bool {
        guard list.map({ screenTime.listHeldStrictly($0.id) }) == true else { return false }
        // An allow list is the other way round: apps added to it, or turning it off, loosen it.
        if list?.isOnly == true {
            return !only || !apps.applicationTokens.isSubset(of: original.applicationTokens)
                || !apps.categoryTokens.isSubset(of: original.categoryTokens)
                || !apps.webDomainTokens.isSubset(of: original.webDomainTokens)
        }
        return !original.applicationTokens.isSubset(of: apps.applicationTokens)
            || !original.categoryTokens.isSubset(of: apps.categoryTokens)
            || !original.webDomainTokens.isSubset(of: apps.webDomainTokens)
    }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $name)
            } footer: {
                if let users = list.map({ screenTime.listUsers($0.id) }), !users.isEmpty {
                    Text("Used by " + users.joined(separator: " · ") + ". Aide sees this name, not the apps.")
                } else {
                    Text("Aide sees this name, not the apps.")
                }
            }
            .listRowBackground(Theme.row)
            Section {
                Toggle("Only these stay open", isOn: $only).tint(Theme.toggle)
                PickRow(title: only ? "Apps that stay open" : "Apps it blocks", value: appsValue) { picking = true }
                let others = screenTime.lists.filter { $0.id != list?.id && screenTime.listPick($0.id) != nil }
                if !only && !others.isEmpty {
                    Menu {
                        ForEach(others) { other in
                            Button(other.name) { add(screenTime.listPick(other.id)) }
                        }
                    } label: {
                        Label("Add apps from another list", systemImage: "plus.square.on.square")
                    }
                }
            } header: {
                Text("On this iPhone")
            } footer: {
                Text(removes ? (list?.isOnly == true
                                ? "A strict lock or limit using it is on now: you can take apps off it, not add them or turn this off."
                                : "A strict lock or limit using it is on now: you can add apps, not take them out.")
                     : only ? "Everything else is locked while a lock uses it: pick Aide, the phone's apps you need on "
                        + "the way, and a browser for any site to open. Locks use it; limits and rations don't."
                     : "Pick what to block: everything else stays open. A category (Social, Games) covers apps you "
                        + "install later too, and Social holds Messages: keep that under Always open.")
            }
            .listRowBackground(Theme.row)
            if let list {
                Section {
                    let mac = MacEntryNames(list.mac)
                    if !mac.apps.isEmpty { MacEntriesRow(title: "Apps", names: mac.apps) }
                    if !mac.sites.isEmpty { MacEntriesRow(title: "Websites", names: mac.sites) }
                    if !mac.allowed.isEmpty { MacEntriesRow(title: "Except", names: mac.allowed) }
                    if mac.apps.isEmpty && mac.sites.isEmpty {
                        Text("Nothing yet").foregroundStyle(.secondary)
                    }
                } header: {
                    Text("On the Mac")
                } footer: {
                    Text("The Mac's half of the list: change it in the Mac app, Screen → Locks → Lists.")
                }
                .listRowBackground(Theme.row)
            }
            if let list {
                Section {
                    Button("Delete list", role: .destructive) {
                        Task {
                            isBusy = true
                            if await screenTime.delete(list) { dismiss() }
                            isBusy = false
                        }
                    }
                } footer: {
                    Text("What uses it goes back to its own apps.")
                }
                .listRowBackground(Theme.row)
                .disabled(isBusy || inUse)
            }
            if let error = screenTime.lastError {
                Text(error).foregroundStyle(.red).listRowBackground(Theme.row)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.grouped)
        .familyActivityPicker(isPresented: $picking, selection: $apps)
        .navigationTitle(list?.name ?? "New list")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if list == nil {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            ToolbarItem(placement: .confirmationAction) {
                if isBusy { ProgressView() } else {
                    Button("Save") {
                        Task {
                            isBusy = true
                            if await screenTime.saveList(list, name: name.trimmingCharacters(in: .whitespaces), only: only, apps: apps) {
                                dismiss()
                            }
                            isBusy = false
                        }
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || removes)
                }
            }
        }
    }

    private var appsValue: String {
        let text = LockApps(only: true, selection: apps).text
        return text == "Nothing picked" ? "Pick" : text
    }

    /// Another list's apps added to this one's (Save keeps them).
    private func add(_ other: FamilyActivitySelection?) {
        guard let other else { return }
        apps.applicationTokens.formUnion(other.applicationTokens)
        apps.categoryTokens.formUnion(other.categoryTokens)
        apps.webDomainTokens.formUnion(other.webDomainTokens)
    }
}

/// A list's Mac entries as people say them: "Discord, Steam" and "instagram.com, youtube.com/shorts", not
/// "com.hnc.Discord, site:instagram.com" (the phone can't ask macOS for an app's name, so a few are known and the
/// rest come from the bundle ID's last part).
struct MacEntryNames {
    var apps: [String] = []
    var sites: [String] = []
    var allowed: [String] = []

    init(_ entries: [String]) {
        for entry in entries where entry != MacSites.only {
            if let site = MacSites.site(of: entry) {
                sites.append(site)
            } else if let allow = MacSites.allowed(of: entry) {
                allowed.append(allow)
            } else {
                let name = Self.app(entry)
                if !apps.contains(name) { apps.append(name) }
            }
        }
        apps.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    static let known: [String: String] = [
        "com.hnc.Discord": "Discord", "app.swiftcord": "Swiftcord", "com.valvesoftware.steam": "Steam",
        "org.prismlauncher.PrismLauncher": "Prism Launcher", "com.dinopoloclub.minimotorways.macos": "Mini Motorways",
        "com.apple.Chess": "Chess", "com.apple.games": "Games", "com.apple.TV": "TV", "com.apple.Music": "Music",
        "com.apple.Safari": "Safari", "com.apple.MobileSMS": "Messages", "com.apple.mail": "Mail",
        "com.teleparty.Teleparty-For-Safari": "Teleparty", "net.whatsapp.WhatsApp": "WhatsApp",
        "desktop.WhatsApp": "WhatsApp", "one.ayugram.AyuGramDesktop": "AyuGram", "ru.keepcoder.Telegram": "Telegram",
        "org.telegram.desktop": "Telegram", "BrawlhallaAir": "Brawlhalla", "com.google.Chrome": "Chrome",
        "company.thebrowser.Browser": "Arc", "com.spotify.client": "Spotify", "com.tinyspeck.slackmacgap": "Slack",
        "com.netflix.Netflix": "Netflix", "tv.twitch.studio": "Twitch Studio",
    ]

    /// "com.example.CoolApp" → "Cool App"; a platform word at the end ("macos", "desktop") is skipped.
    static func app(_ id: String) -> String {
        if let name = known[id] { return name }
        let skip: Set<String> = ["mac", "macos", "osx", "desktop", "client", "app", "helper"]
        let parts = id.split(separator: ".").map(String.init)
        var last = parts.last { !skip.contains($0.lowercased()) } ?? id
        for suffix in ["Desktop", "ForMac", "Mac", "Air"] where last.count > suffix.count && last.hasSuffix(suffix) {
            last = String(last.dropLast(suffix.count))
        }
        // CamelCase and dashes to words; an all-lowercase id gets a capital.
        var words = ""
        for (i, c) in last.enumerated() {
            if c == "-" || c == "_" { words.append(" "); continue }
            let previous = i > 0 ? last[last.index(last.startIndex, offsetBy: i - 1)] : " "
            if i > 0, c.isUppercase, previous.isLowercase { words.append(" ") }
            words.append(c)
        }
        return words.prefix(1).uppercased() + words.dropFirst()
    }
}

/// One kind of a list's Mac entries: a small title over the names.
private struct MacEntriesRow: View {
    let title: String
    let names: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("\(title) · \(names.count)").font(.subheadline.weight(.medium))
            Text(names.joined(separator: ", ")).font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

/// A ration: its title, how many opens a day, and today's count (every device's), or Open now.
private struct RationRow: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    let ration: ScreenRation

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(ration.title)
                Text(today).font(.subheadline).foregroundStyle(.secondary)
                Text(appsLine).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle(ration.title, isOn: Binding(get: { ration.enabled },
                                               set: { on in Task { await screenTime.setEnabled(ration, on) } }))
                .labelsHidden()
                .tint(Theme.toggle)
        }
        .opacity(ration.enabled ? 1 : 0.6)
    }

    private var today: String {
        if screenTime.rationOpenNow(ration) { return "\(ration.summary) · open now" }
        let left = screenTime.opensLeft(ration)
        return "\(ration.summary) · \(left == 0 ? "none" : "\(left)") left today"
    }

    private var appsLine: String {
        let text = LockApps(only: true, selection: screenTime.rationPick(ration)).text
        let list = screenTime.list(ration.list).map { "\($0.name): " } ?? ""
        return text == "Nothing picked" ? "\(list)No apps on this phone yet: pick them" : "\(list)" + text
    }
}

/// A ration: its name, opens a day, how long closed ends an open, and its apps (a list's, or its own).
private struct RationEditor: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    @Environment(\.dismiss) private var dismiss
    let ration: ScreenRation?

    @State private var title: String
    @State private var opens: Int
    @State private var gap: Int
    @State private var list: Int?
    @State private var apps: FamilyActivitySelection
    @State private var picking = false
    @State private var isBusy = false

    static let gaps = [2, 3, 5, 10, 15, 30]

    init(ration: ScreenRation?) {
        self.ration = ration
        _title = State(initialValue: ration?.title ?? "Telegram")
        _opens = State(initialValue: ration?.opens ?? 3)
        _gap = State(initialValue: ration?.gap ?? 3)
        _list = State(initialValue: ration?.list)
        _apps = State(initialValue: ration.flatMap { LockBook.rationApps[$0.id] } ?? FamilyActivitySelection())
    }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $title)
            }
            .listRowBackground(Theme.row)
            Section {
                Stepper("\(opens) open\(opens == 1 ? "" : "s") a day", value: $opens, in: 1...20)
                Picker("Closed for", selection: $gap) {
                    ForEach(Set(Self.gaps + [gap]).sorted(), id: \.self) { m in Text("\(m) minutes").tag(m) }
                }
            } footer: {
                Text("An open lasts while you use the app; it ends once the app has been closed this long, so a "
                     + "quick look elsewhere doesn't spend another. The phone and the Mac share the day's opens.")
            }
            .listRowBackground(Theme.row)
            Section {
                ListPicker(list: $list)
                if list == nil {
                    PickRow(title: "Apps", value: appsValue) { picking = true }
                }
            } footer: {
                Text(list != nil ? ListPicker.footer(screenTime, list)
                     : "Locked but for the opens. A lock or a daily limit that holds still wins.")
            }
            .listRowBackground(Theme.row)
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
                .listRowBackground(Theme.row)
                .disabled(isBusy)
            }
            if let error = screenTime.lastError {
                Text(error).foregroundStyle(.red).listRowBackground(Theme.row)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.grouped)
        .familyActivityPicker(isPresented: $picking, selection: $apps)
        .navigationTitle(ration?.title ?? "New ration")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if ration == nil {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            ToolbarItem(placement: .confirmationAction) {
                if isBusy { ProgressView() } else {
                    Button("Save") {
                        Task {
                            isBusy = true
                            if await screenTime.saveRation(ration, title: title.trimmingCharacters(in: .whitespaces),
                                                           opens: opens, gap: gap, list: list, apps: apps) {
                                dismiss()
                            }
                            isBusy = false
                        }
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty
                              || (list == nil && apps == FamilyActivitySelection()))
                }
            }
        }
    }

    private var appsValue: String {
        let text = LockApps(only: true, selection: apps).text
        return text == "Nothing picked" ? "Pick" : text
    }
}

extension ScreenTimeService {
    /// A lock whose list has apps on the Mac and none picked here: the Mac's, nothing on this phone.
    func macOnly(_ lock: ScreenLock) -> Bool {
        guard let id = lock.list, let list = list(id) else { return false }
        return !list.mac.isEmpty && listPick(id) == nil
    }

    /// The week as this phone holds it: the schedules that are on, and the one-offs of the coming seven days.
    var weekLayers: [WeekGrid.Layer] {
        locks.filter { $0.id >= 0 && !macOnly($0) && ($0.once || $0.enabled) }
            .map(WeekGrid.Layer.init).filter { !$0.pieces.isEmpty }
    }

    /// One-offs of the same name and list as one row each, the soonest first (the Exams locks: eleven pieces, two
    /// rows); this phone's before the Mac's.
    var onceGroups: [[ScreenLock]] {
        let once = locks.filter { $0.once && $0.id >= 0 && $0.focus == nil }
        let groups = Dictionary(grouping: once) { "\($0.title)|\($0.list ?? -1)" }.values
            .map { $0.sorted { ($0.startsAt ?? "") < ($1.startsAt ?? "") } }
        return groups.sorted { a, b in
            macOnly(a[0]) != macOnly(b[0]) ? !macOnly(a[0]) : (a[0].startsAt ?? "") < (b[0].startsAt ?? "")
        }
    }
}

/// The week of locks in a row of the page: big enough to read, each lock's name on its blocks, a legend under it.
/// The Screen tab's card has a smaller one.
struct WeekPreview: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    var hourHeight: CGFloat = 9

    var body: some View {
        let layers = screenTime.weekLayers
        VStack(alignment: .leading, spacing: 8) {
            WeekGrid(layers: layers, hourHeight: hourHeight, interactive: false)
            let names = layers.reduce(into: [(String, Color)]()) { names, layer in
                if !names.contains(where: { $0.0 == layer.title }) { names.append((layer.title, layer.color)) }
            }
            if !names.isEmpty {
                FlowLegend(items: names)
            }
        }
        .padding(.vertical, 4)
    }
}

/// The locks' names with their colours, wrapping.
private struct FlowLegend: View {
    let items: [(String, Color)]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { entries }
            VStack(alignment: .leading, spacing: 4) { entries }
        }
        .font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var entries: some View {
        ForEach(items, id: \.0) { item in
            HStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 2).fill(item.1).frame(width: 10, height: 10)
                Text(item.0)
            }
        }
    }
}

/// One lock's week to paint, filling the screen (a drag in a scrolling form would fight the scrolling).
private struct LockWeekPage: View {
    let title: String
    @Binding var windows: [LockWindow]
    let others: [WeekGrid.Layer]
    let tint: Color
    let disabled: Bool

    var body: some View {
        GeometryReader { geo in
            WeekGrid(layers: others, editing: $windows, tint: tint, hourHeight: max((geo.size.height - 60) / 24, 12),
                     disabled: disabled)
                .padding(.horizontal)
                .padding(.top, 8)
        }
        .background(Theme.grouped)
        .tabCapsuleHidden() // the tab bar hid 21:00 to midnight
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !disabled && !windows.isEmpty {
                ToolbarItem(placement: .topBarTrailing) { Button("Clear") { windows = [] } }
            }
        }
    }
}

/// Every weekly lock on one week: tap one to change it, drag on empty time to draw a new one.
private struct LocksWeekPage: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    @State private var opened: ScreenLock?
    @State private var drawn: Drawn?

    struct Drawn: Identifiable {
        let id = UUID()
        let windows: [LockWindow]
    }

    var body: some View {
        let weekly = screenTime.locks.filter { !$0.once && $0.enabled }
        GeometryReader { geo in
            WeekGrid(layers: screenTime.weekLayers, hourHeight: max((geo.size.height - 60) / 24, 12),
                     onDraw: { drawn = Drawn(windows: $0) },
                     onSelect: { id in opened = weekly.first { $0.id == id } })
                .padding(.horizontal)
                .padding(.top, 8)
        }
        .background(Theme.grouped)
        .tabCapsuleHidden()
        .navigationTitle("Week")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $opened) { lock in
            LockEditor(lock: lock, apps: screenTime.apps(for: lock), mac: screenTime.macParts[lock.id]).macPageBack()
        }
        .sheet(item: $drawn) { drawn in
            NavigationStack {
                LockEditor(lock: nil, apps: LockApps(only: false, selection: screenTime.allowed), windows: drawn.windows)
            }
        }
    }
}
