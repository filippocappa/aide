import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Settings → This Mac → Screen Time (#30): the phone's locks (docs/API.md, "Screen Time"), with what they cover on
/// this Mac. Lock now (Strict switched on or off), the apps a lock usually covers, and the weekly locks, each with its
/// own apps if it wants. A lock made here holds on the phone too, over the phone's own apps. While a strict lock is
/// on, the page is locked: only an emergency pass is left, as on the phone.
struct MacScreenTimeView: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    @State private var minutes = 60
    @State private var strict = false
    @State private var unlocking: Unlocking?
    @State private var editing: Editing?
    @State private var editingLimit: EditingLimit?
    @State private var editingList: EditingList?
    @State private var editingRation: EditingRation?

    struct EditingList: Identifiable {
        let list: ScreenList?
        var id: Int { list?.id ?? 0 }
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
        /// A new lock's week, drawn on the overview.
        var windows: [LockWindow] = []
        var id: Int { lock?.id ?? 0 }
    }

    var body: some View {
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
        .navigationTitle("Screen Time")
        .sheet(item: $unlocking) { item in MacUnlockSheet(hold: item.hold, pass: item.pass) }
        .sheet(item: $editingLimit) { item in
            NavigationStack {
                MacLimitEditor(limit: item.limit, apps: item.limit.flatMap { screenTime.limitApps[$0.id] } ?? [])
            }
        }
        .sheet(item: $editingList) { item in NavigationStack { MacListEditor(list: item.list) } }
        .sheet(item: $editingRation) { item in NavigationStack { MacRationEditor(ration: item.ration) } }
        .sheet(item: $editing) { item in
            NavigationStack {
                MacLockEditor(lock: item.lock, apps: item.lock.map { screenTime.lockApps[$0.id] } ?? nil,
                              windows: item.windows)
            }
        }
        .task { await screenTime.sync() }
    }

    // MARK: A strict lock is on

    @ViewBuilder
    private func strictPage(_ lock: ScreenLock, until: Date) -> some View {
        Section {
            VStack(spacing: 10) {
                LivePebble(mood: "sleeping", size: 72).foregroundStyle(Theme.accent)
                Text("Locked until \(Self.time(until))").font(.title3.weight(.semibold))
                Text("\(lock.title) is strict: nothing here changes until it's over.")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
        }
        let left = screenTime.passes?.left
        Section {
            Button {
                unlocking = Unlocking(lock: lock, pass: true)
            } label: {
                Label("Use an emergency pass", systemImage: "cross.case")
            }
            .disabled(left == 0)
        } header: {
            Text("Emergency")
        } footer: {
            Text(passesText(left))
        }
        if let used = screenTime.passes?.used, !used.isEmpty {
            Section("Used this month") {
                ForEach(used, id: \.self) { pass in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(pass.reason)
                        Text("\(pass.title) · \(LockClock.date(pass.at).map { $0.formatted(.dateTime.day().month().hour().minute()) } ?? "")")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func passesText(_ left: Int?) -> String {
        guard let passes = screenTime.passes, let left else { return "An emergency pass ends it early." }
        let renews = (try? Date(passes.renews, strategy: .iso8601.year().month().day()))
            .map { $0.formatted(.dateTime.day().month(.abbreviated)) } ?? passes.renews
        if left == 0 { return "No passes left this month: they come back on \(renews)." }
        return "\(left) of \(passes.month) left this month (they come back on \(renews)). A pass ends this lock now; "
            + "Coach sees why."
    }

    // MARK: The page

    @ViewBuilder
    private var page: some View {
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
            } else {
                Picker("For", selection: $minutes) {
                    ForEach([15, 30, 60, 120, 240], id: \.self) { Text(Self.length($0)).tag($0) }
                }
                Toggle("Strict", isOn: $strict)
                Button {
                    Task { await screenTime.lockNow(minutes: minutes, strict: strict) }
                } label: {
                    Label(strict ? "Lock now, strict" : "Lock now", systemImage: strict ? "lock.shield" : "lock")
                }
                .disabled(screenTime.usualApps.isEmpty)
                ForEach(screenTime.lists.filter { !$0.mac.isEmpty }) { list in
                    Button {
                        Task { await screenTime.lockNow(minutes: minutes, strict: strict, list: list.id) }
                    } label: {
                        Label("Lock \(list.name) now", systemImage: "square.stack")
                    }
                }
            }
        } header: {
            Text("Now")
        } footer: {
            if screenTime.current == nil {
                Text(strict ? "Strict: no Open anyway. It ends early only with an emergency pass "
                                + "(\(screenTime.passes?.month ?? 3) a month), and this page is locked until it's over."
                            : "Locks the usual apps below, on the phone too (its own apps there). Open anyway takes a "
                                + "reason and a 10 s wait.")
            }
        }
        Section {
            AppList(apps: screenTime.usualApps, locked: screenTime.usualInUse) { screenTime.setUsualApps($0) }
        } header: {
            Text("Usually locked")
        } footer: {
            Text(screenTime.usualInUse ? "A lock that uses these is on now: change them once it's over."
                 : "For Lock now and the locks Coach sets. Only these are closed, and a website's tab in Safari, "
                    + "Chrome, Arc, Brave or Edge; everything else stays open. Finder, System Settings and Aide never are.")
        }
        Section {
            AppList(apps: screenTime.focusApps, locked: screenTime.focusInUse, sites: false) { screenTime.setFocusApps($0) }
        } header: {
            Text("Open during focus")
        } footer: {
            Text(screenTime.focusInUse ? "A focus round is on now: change these once it's over."
                 : "A focus session's rounds close every other app on this Mac (Aide stays open, for the Study page); "
                    + "breaks open them again. Start one from a course in Study.")
        }
        Section {
            let weekly = screenTime.locks.filter { !$0.once && $0.id >= 0 }
            WeekGrid(layers: weekly.filter(\.enabled).map(WeekGrid.Layer.init), hourHeight: 13,
                     onDraw: { editing = Editing(lock: nil, windows: $0) },
                     onSelect: { id in editing = weekly.first { $0.id == id }.map { Editing(lock: $0) } })
                .padding(.vertical, 4)
            ForEach(weekly) { lock in
                Button { editing = Editing(lock: lock) } label: { MacLockRow(lock: lock) }
                    .buttonStyle(.plain)
            }
            ForEach(screenTime.locks.filter { $0.once && !$0.locked && $0.id >= 0 }) { lock in
                MacLockRow(lock: lock)
            }
            Button { editing = Editing(lock: nil) } label: { Label("Add a lock", systemImage: "plus") }
        } header: {
            Text("Locks")
        } footer: {
            Text("The phone's locks: each holds on both, over the apps each picked. Coach sets these in chat too: "
                 + "\"no Mac or phone after 23:00\".")
        }
        Section {
            ForEach(screenTime.limits) { limit in
                Button { editingLimit = EditingLimit(limit: limit) } label: {
                    MacLimitRow(limit: limit) {
                        unlocking = Unlocking(limit: limit, pass: limit.strict)
                    }
                }
                .buttonStyle(.plain)
            }
            Button { editingLimit = EditingLimit(limit: nil) } label: { Label("Add a limit", systemImage: "plus") }
        } header: {
            Text("Daily limits")
        } footer: {
            Text("So many minutes a day in some apps, then they're closed until midnight. Each device counts its own "
                 + "time: here, this Mac's time in the apps picked here; on the phone, the phone's.")
        }
        Section {
            ForEach(screenTime.rations) { ration in
                Button { editingRation = EditingRation(ration: ration) } label: { MacRationRow(ration: ration) }
                    .buttonStyle(.plain)
            }
            Button { editingRation = EditingRation(ration: nil) } label: { Label("Add a ration", systemImage: "plus") }
        } header: {
            Text("Rations")
        } footer: {
            Text("Some apps stay closed but for so many opens a day, shared with the phone: Telegram, 3. Pebble offers "
                 + "the open when you try one; it lasts while you use the app and ends a few minutes after you stop.")
        }
        Section {
            ForEach(screenTime.lists) { list in
                Button { editingList = EditingList(list: list) } label: { MacListRow(list: list) }
                    .buttonStyle(.plain)
            }
            Button { editingList = EditingList(list: nil) } label: { Label("Add a list", systemImage: "plus") }
        } header: {
            Text("App lists")
        } footer: {
            Text("A set of apps and websites, named once, for any lock, limit or ration: Work, Sleep. The phone has "
                 + "its own pick of each. For Work Focus: System Settings → Focus → Work → Add Filter → Aide, and "
                 + "choose a list" + (screenTime.list(screenTime.focusFilterList).map { " (now: \($0.name))" } ?? "") + ".")
        }
        MacExtensionSection()
    }

    static func length(_ minutes: Int) -> String {
        minutes < 60 ? "\(minutes) minutes" : "\(minutes / 60) hour\(minutes > 60 ? "s" : "")"
    }

    static func time(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }
}

/// Mac apps by bundle ID: each with its icon and name, − to take it out, and Add Apps… (the Applications folder).
private struct AppList: View {
    let apps: Set<String>
    var locked = false
    /// A website row too.
    var sites = true
    let set: (Set<String>) -> Void
    @State private var site = ""
    @State private var allow = ""

    var body: some View {
        ForEach(MacApp.sorted(apps)) { app in
            HStack(spacing: 10) {
                Image(nsImage: app.icon).resizable().frame(width: 22, height: 22)
                Text(app.name)
                Spacer()
                Button {
                    set(apps.subtracting([app.id]))
                } label: {
                    Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(sites ? "Don't lock \(app.name)" : "Close \(app.name) in focus too")
                .disabled(locked)
            }
        }
        Button { pick() } label: { Label("Add Apps…", systemImage: "plus") }
            .disabled(locked)
        if sites {
            webRow("globe", text: $site, prompt: "Add a website: youtube.com, or a part: youtube.com/shorts") {
                MacSites.entry($0)
            }
            // An exception inside a site on the list: youtube.com/watch while youtube.com is.
            if apps.contains(where: { MacSites.site(of: $0) != nil }) {
                webRow("checkmark.circle", text: $allow, prompt: "Keep a part open: youtube.com/watch") {
                    MacSites.allowPrefix + $0
                }
            }
        }
    }

    /// A website typed in: the whole site, a part of it (youtube.com/shorts), or its home page (youtube.com/).
    private func webRow(_ symbol: String, text: Binding<String>, prompt: String,
                        entry: @escaping (String) -> String) -> some View {
        let add = {
            guard let found = MacSites.site(typed: text.wrappedValue) else { return }
            set(apps.union([entry(found)]))
            text.wrappedValue = ""
        }
        return HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 22)
            TextField(prompt, text: text, prompt: Text(prompt))
                .textFieldStyle(.plain)
                .onSubmit(add)
            if MacSites.site(typed: text.wrappedValue) != nil {
                Button("Add", action: add)
            }
        }
        .disabled(locked)
    }

    private func pick() {
        let panel = NSOpenPanel()
        panel.title = "Apps to lock"
        panel.prompt = "Lock"
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = URL(filePath: "/Applications")
        guard panel.runModal() == .OK else { return }
        let picked = panel.urls.compactMap { Bundle(url: $0)?.bundleIdentifier }
            .filter { !MacLockApps.never.contains($0) }
        set(apps.union(picked))
    }
}

/// An app on this Mac, found from its bundle ID (one that's gone keeps its ID as the name).
private struct MacApp: Identifiable {
    let id: String
    let name: String
    let icon: NSImage

    init(_ id: String) {
        self.id = id
        if let site = MacSites.site(of: id) {
            name = MacSites.name(site)
            icon = NSImage(systemSymbolName: "globe", accessibilityDescription: site) ?? NSImage()
        } else if let site = MacSites.allowed(of: id) {
            name = "Open: " + MacSites.name(site)
            icon = NSImage(systemSymbolName: "checkmark.circle", accessibilityDescription: site) ?? NSImage()
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            icon = NSWorkspace.shared.icon(forFile: url.path)
        } else {
            name = id
            icon = NSWorkspace.shared.icon(for: .application)
        }
    }

    static func sorted(_ ids: Set<String>) -> [MacApp] {
        ids.map(MacApp.init).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}

/// Title, when, what it covers here, and who set it, with a switch for a weekly lock.
private struct MacLockRow: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    let lock: ScreenLock

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(lock.title)
                Text(lock.summary).font(.subheadline).foregroundStyle(.secondary)
                Text(appsLine).font(.caption).foregroundStyle(.secondary)
                if let note {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if !lock.once {
                Toggle(lock.title, isOn: Binding(get: { lock.enabled },
                                                 set: { on in Task { await screenTime.setEnabled(lock, on) } }))
                    .labelsHidden()
                    .disabled(lock.locked)
            }
        }
        .contentShape(Rectangle())
        .opacity(lock.enabled ? 1 : 0.6)
    }

    private var appsLine: String {
        let apps = MacApp.sorted(screenTime.apps(for: lock)).map(\.name)
        if apps.isEmpty { return "Locks nothing on this Mac" }
        let names = apps.count <= 3 ? apps.formatted(.list(type: .and)) : "\(apps.prefix(2).joined(separator: ", ")) and \(apps.count - 2) more"
        return "Locks " + names + (screenTime.lockApps[lock.id] == nil ? " (the usual)" : "")
    }

    private var note: String? {
        var parts: [String] = lock.isStrict ? ["Strict"] : []
        if lock.locked, let until = LockClock.date(lock.until) {
            parts.append("On now, until \(MacScreenTimeView.time(until))")
        } else if let open = LockClock.date(lock.openUntil) {
            parts.append("Ended early, back after \(MacScreenTimeView.time(open))")
        }
        if let agent = lock.agent { parts.append("Set by \(agent.prefix(1).uppercased() + agent.dropFirst())") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// A weekly lock: its name, times, days, the Mac apps it covers, Strict. One that's on now can only be renamed (or
/// made strict).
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

    /// `windows`: a new lock's week, drawn on the overview.
    init(lock: ScreenLock?, apps: Set<String>?, windows: [LockWindow] = []) {
        self.lock = lock
        _list = State(initialValue: lock?.list)
        _title = State(initialValue: lock?.title ?? "")
        _windows = State(initialValue: lock.map(LockClock.pieces) ?? windows)
        _enabled = State(initialValue: lock?.enabled ?? true)
        _strict = State(initialValue: lock?.isStrict ?? false)
        _ownApps = State(initialValue: apps != nil)
        _apps = State(initialValue: apps ?? [])
    }

    private var on: Bool { lock?.locked == true }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $title)
            }
            Section {
                WeekGrid(layers: screenTime.locks.filter { !$0.once && $0.id >= 0 && $0.id != lock?.id }.map(WeekGrid.Layer.init),
                         editing: $windows, tint: Theme.tint(for: title.isEmpty ? "lock" : title), hourHeight: 15,
                         disabled: on)
                    .padding(.vertical, 4)
                if lock != nil { Toggle("On", isOn: $enabled).disabled(on) }
            } header: {
                HStack {
                    Text("When")
                    Spacer()
                    if !windows.isEmpty && !on {
                        Button("Clear") { windows = [] }.buttonStyle(.borderless).font(.caption)
                    }
                }
            } footer: {
                Text(on ? "It's on now: change it once it's over, or end it early."
                     : "Painted blocks that touch, across midnight too, hold as one: Sunday 23:00 to Monday 07:00 is "
                        + "one night. The other locks are behind, faint.")
            }
            Section {
                MacListPicker(list: $list)
                if list == nil {
                    Picker("On this Mac", selection: $ownApps) {
                        Text("The usual apps").tag(false)
                        Text("Its own apps").tag(true)
                    }
                    if ownApps {
                        AppList(apps: apps) { apps = $0 }
                    }
                }
            } header: {
                Text("Apps")
            } footer: {
                Text(list != nil ? MacListPicker.footer(screenTime, list)
                     : ownApps ? "Only these are closed on this Mac while it holds. The phone keeps its own pick."
                     : "The usual apps from the Screen Time page. The phone keeps its own pick.")
            }
            .disabled(on)
            Section {
                Toggle("Strict", isOn: $strict)
            } footer: {
                Text(on && lock?.isStrict == false
                     ? "It's on now: making it strict locks the Screen Time page until it's over."
                     : "No Open anyway: once it's on, it ends early only with an emergency pass (3 a month), not with "
                        + "a reason or through Coach, on the phone and here.")
            }
            .disabled(on && lock?.isStrict == true)
            if let lock {
                Section {
                    Button("Delete lock", role: .destructive) {
                        Task {
                            isBusy = true
                            if await screenTime.delete(lock) { dismiss() }
                            isBusy = false
                        }
                    }
                }
                .disabled(isBusy || on)
            }
            if let error = screenTime.lastError {
                Text(error).foregroundStyle(.red)
            }
        }
        .macSheetTitle(lock?.title ?? "New lock")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if isBusy { ProgressView().controlSize(.small) } else {
                    Button("Save") { Task { await save() } }
                        .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || windows.isEmpty)
                }
            }
        }
    }

    private func save() async {
        isBusy = true
        defer { isBusy = false }
        if await screenTime.save(lock, title: title.trimmingCharacters(in: .whitespaces), windows: windows,
                                 enabled: enabled, strict: strict, list: list,
                                 apps: ownApps ? apps : nil) {
            dismiss()
        }
    }
}

/// Ending a lock or a limit early from the page: say why, then wait 10 s (a strict one: an emergency pass). Coach sees
/// the reason.
private struct MacUnlockSheet: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    @Environment(\.dismiss) private var dismiss
    let hold: MacHold
    var pass = false

    @State private var reason = ""
    @State private var left = 10
    @State private var isBusy = false
    @FocusState private var focused: Bool

    private var trimmed: String { reason.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var ready: Bool { left == 0 && !trimmed.isEmpty && !isBusy }

    /// A small dialog, not the usual sheet (a grouped form most of the window's size put the label on the left, the
    /// words on the right of one line and empty space below): a box to write in, the note, Keep it and Unlock.
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(pass ? "Emergency pass" : "End \(hold.title) early")
                .font(.system(size: 15, weight: .semibold, design: .rounded))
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
            Group {
                if let error = screenTime.lastError {
                    Text(error).foregroundStyle(.red)
                } else {
                    Text((pass ? "Uses one of your \(screenTime.passes?.left ?? 0) passes left this month. " : "")
                         + hold.afterUnlock + " Coach sees the reason.")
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
                    NudgeButton(left > 0 ? "Unlock in \(left)" : "Unlock", prominent: true, enabled: ready) { unlock() }
                }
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

    private func unlock() {
        Task {
            isBusy = true
            if await screenTime.unlock(hold, reason: trimmed, pass: pass) { dismiss() }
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
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(limit.title)
                Text(limit.summary).font(.subheadline).foregroundStyle(.secondary)
                Text(appsLine).font(.caption).foregroundStyle(.secondary)
                if let note {
                    Text(note).font(.caption).foregroundStyle(screenTime.holds(limit) ? Theme.accent : .secondary)
                }
            }
            Spacer()
            if screenTime.holds(limit) {
                Button(limit.strict ? "Use a pass…" : "End early…", action: endEarly)
                    .disabled(limit.strict && screenTime.passes?.left == 0)
            } else {
                Toggle(limit.title, isOn: Binding(get: { limit.enabled },
                                                  set: { on in Task { await screenTime.setEnabled(limit, on) } }))
                    .labelsHidden()
            }
        }
        .contentShape(Rectangle())
        .opacity(limit.enabled ? 1 : 0.6)
    }

    private var appsLine: String {
        let apps = MacApp.sorted(screenTime.apps(for: limit)).map(\.name)
        if apps.isEmpty { return "No apps on this Mac yet: it counts only on the phone" }
        let names = apps.count <= 3 ? apps.formatted(.list(type: .and)) : "\(apps.prefix(2).joined(separator: ", ")) and \(apps.count - 2) more"
        return "Counts " + names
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
                    AppList(apps: apps, locked: held) { apps = $0 }
                }
            } header: {
                Text("Apps and websites on this Mac")
            } footer: {
                Text(list != nil ? MacListPicker.footer(screenTime, list)
                     : held ? "Used up today: its apps change tomorrow, or end it early."
                     : "This Mac's time in these, added up (a website in any browser, in front or playing on the side). "
                        + "Once it reaches the limit the apps are closed and the website's tab too, until midnight.")
            }
            Section {
                Toggle("Strict", isOn: $strict)
            } footer: {
                Text("Once it's used up, it ends early only with an emergency pass (3 a month), and it can't be "
                     + "loosened or deleted until tomorrow.")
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
        let apps = MacApp.sorted(Set(list.mac)).map(\.name)
        if apps.isEmpty {
            return "\(list.name) has no apps on this Mac yet: add them under App lists. Until then it locks and counts "
                + "nothing here."
        }
        let names = apps.count <= 4 ? apps.formatted(.list(type: .and))
            : "\(apps.prefix(3).joined(separator: ", ")) and \(apps.count - 3) more"
        return "\(list.name): \(names) (change them under App lists). The phone uses its own pick of the same list."
    }
}

/// A list: its name and its Mac apps.
private struct MacListRow: View {
    let list: ScreenList

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(list.name)
            Text(line).font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var line: String {
        let apps = MacApp.sorted(Set(list.mac)).map(\.name)
        if apps.isEmpty { return "Nothing on this Mac yet" }
        return apps.count <= 4 ? apps.formatted(.list(type: .and))
            : "\(apps.prefix(3).joined(separator: ", ")) and \(apps.count - 3) more"
    }
}

/// A list's name and Mac apps, kept on the server (so the phone sees the name, and another Mac the apps).
private struct MacListEditor: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    @Environment(\.dismiss) private var dismiss
    let list: ScreenList?

    @State private var name: String
    @State private var apps: Set<String>
    @State private var isBusy = false

    init(list: ScreenList?) {
        self.list = list
        _name = State(initialValue: list?.name ?? "")
        _apps = State(initialValue: Set(list?.mac ?? []))
    }

    private var inUse: Bool { list.map { screenTime.listInUse($0.id) } ?? false }
    private var removes: Bool {
        (list.map { screenTime.listHeldStrictly($0.id) } ?? false) && !Set(list?.mac ?? []).isSubset(of: apps)
    }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $name)
            }
            Section {
                AppList(apps: apps) { apps = $0 }
            } header: {
                Text("Apps and websites on this Mac")
            } footer: {
                Text(removes ? "A strict lock or limit using it is on now: you can add apps, not take them out."
                     : "A website is closed as a tab in Safari and the Chromium browsers. The phone has its own pick "
                        + "of this list, in its Screen Time page.")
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
                .disabled(isBusy || inUse)
            }
            if let error = screenTime.lastError {
                Text(error).foregroundStyle(.red)
            }
        }
        .macSheetTitle(list?.name ?? "New list")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if isBusy { ProgressView().controlSize(.small) } else {
                    Button("Save") {
                        Task {
                            isBusy = true
                            if await screenTime.saveList(list, name: name.trimmingCharacters(in: .whitespaces), mac: apps) {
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
}

/// A ration: its title, today's opens (every device's), or open now.
private struct MacRationRow: View {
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
        }
        .contentShape(Rectangle())
        .opacity(ration.enabled ? 1 : 0.6)
    }

    private var today: String {
        if screenTime.rationOpenNow(ration) { return "\(ration.summary) · open now" }
        let left = screenTime.opensLeft(ration)
        return "\(ration.summary) · \(left == 0 ? "none" : "\(left)") left today"
    }

    private var appsLine: String {
        let apps = MacApp.sorted(screenTime.apps(for: ration)).map(\.name)
        let list = screenTime.list(ration.list)?.name
        if apps.isEmpty { return list.map { "\($0): nothing on this Mac yet" } ?? "Pick a list for its Mac apps" }
        return apps.count <= 3 ? apps.formatted(.list(type: .and)) : "\(apps.prefix(2).joined(separator: ", ")) and \(apps.count - 2) more"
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
