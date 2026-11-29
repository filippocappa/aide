import SwiftUI

/// A lock's week as alarm-style times: from, to, and the days it repeats on. The week grid paints freely; these are
/// the same pieces said the way an alarm is set, for the popover a drawn block opens and the editor's rows.
struct LockTime: Hashable, Identifiable {
    var id = UUID()
    /// Minutes after midnight; `to` in 1...1440, at or before `from` when it ends the next day.
    var from: Int
    var to: Int
    /// ISO days, 1 Monday to 7 Sunday: the days it starts on.
    var days: Set<Int>

    var overnight: Bool { to <= from }
    var valid: Bool { to != from && !days.isEmpty }

    /// The times as the week's pieces (one past midnight split onto the next day).
    static func windows(_ times: [LockTime]) -> [LockWindow] {
        var spans: [Int: [(Int, Int)]] = [:]
        for time in times where time.to != time.from {
            for day in time.days {
                if time.to > time.from {
                    spans[day, default: []].append((time.from, time.to))
                } else {
                    spans[day, default: []].append((time.from, 1440))
                    if time.to > 0 { spans[day % 7 + 1, default: []].append((0, time.to)) }
                }
            }
        }
        return LockWeek.pieces(spans)
    }

    /// The pieces as times, one per from and to with its days; nil when the week was painted in a way times can't
    /// say (a block over more than a day that isn't whole days).
    static func times(_ pieces: [LockWindow]) -> [LockTime]? {
        var out: [LockTime] = []
        func add(_ day: Int, _ from: Int, _ to: Int) {
            if let i = out.firstIndex(where: { $0.from == from && $0.to == to }) {
                out[i].days.insert(day)
            } else {
                out.append(LockTime(from: from, to: to, days: [day]))
            }
        }
        for stretch in LockClock.stretches(pieces) {
            let day = stretch.start / 1440 % 7 + 1
            let from = stretch.start % 1440
            if stretch.length >= 1440 {
                guard from == 0, stretch.length % 1440 == 0 else { return nil }
                for i in 0..<(stretch.length / 1440) { add((day - 1 + i) % 7 + 1, 0, 1440) }
                continue
            }
            let end = (stretch.start + stretch.length) % 1440
            add(day, from, end == 0 ? 1440 : end)
        }
        return out.sorted { ($0.from, $0.to) < ($1.from, $1.to) }
    }
}

/// From and to as two time fields, and "ends the next day" when it does.
struct LockTimeFields: View {
    @Binding var time: LockTime

    var body: some View {
        HStack(spacing: 8) {
            field($time.from, end: false)
            Text("to").foregroundStyle(.secondary)
            field($time.to, end: true)
            if time.to == time.from {
                Text("same time").font(.caption).foregroundStyle(.orange)
            } else if time.overnight {
                Text("next day").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func field(_ minutes: Binding<Int>, end: Bool) -> some View {
        DatePicker("", selection: Binding(
            get: {
                let m = minutes.wrappedValue % 1440
                return Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date()) ?? Date()
            },
            set: { date in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                let m = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
                minutes.wrappedValue = end && m == 0 ? 1440 : m
            }), displayedComponents: .hourAndMinute)
            .labelsHidden()
            .datePickerStyle(.field)
            .fixedSize()
    }
}

/// The week's days as round toggles, Monday first, like an alarm's Repeat.
struct LockDayChips: View {
    @Binding var days: Set<Int>
    var size: CGFloat = 28
    var tint: Color = Theme.accent

    var body: some View {
        HStack(spacing: 5) {
            ForEach(1...7, id: \.self) { day in
                let on = days.contains(day)
                Button {
                    if on { days.remove(day) } else { days.insert(day) }
                } label: {
                    Text(WeekGrid.dayName(day))
                        .font(.system(size: size * 0.42, weight: .semibold))
                        .foregroundStyle(on ? Theme.onAccent : .primary)
                        .frame(width: size, height: size)
                        .background(on ? AnyShapeStyle(tint) : AnyShapeStyle(Theme.chip), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(WeekGrid.dayName(day, long: true))
            }
        }
    }
}

/// Every day, Weekdays, Weekends: quick picks for the days.
struct LockDayPresets: View {
    @Binding var days: Set<Int>

    var body: some View {
        HStack(spacing: 10) {
            preset("Every day", Set(1...7))
            preset("Weekdays", Set(1...5))
            preset("Weekends", [6, 7])
        }
        .font(.caption.weight(.medium))
    }

    private func preset(_ title: String, _ set: Set<Int>) -> some View {
        Button(title) { days = set }
            .buttonStyle(.plain)
            .foregroundStyle(days == set ? Theme.accent : .secondary)
    }
}

/// What a new lock from the week grid starts with when it goes on to the full editor.
struct MacLockDraft {
    var windows: [LockWindow]
    var title = ""
    var strict = false
    var list: Int?
    var color: String?
}

/// A lock's colour square; a click opens the swatches.
struct MacLockColorButton: View {
    @Binding var color: String?
    let title: String
    var size: CGFloat = 14
    @State private var picking = false

    var body: some View {
        Button { picking = true } label: {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(Theme.lockTint(color, title: title))
                .frame(width: size, height: size)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Colour")
        .popover(isPresented: $picking, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Colour").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                LockColorSwatches(color: Binding(get: { color }, set: { color = $0; picking = false }), title: title)
            }
            .padding(14)
        }
    }
}

/// The popover a block drawn on the Locks page's week opens: a name, from and to, the days it repeats on, what it
/// closes and Strict; Add makes it, More options goes on to the full editor with it.
struct MacQuickLock: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    /// The week as it's set here, for the grid to show behind.
    let onChange: ([LockWindow]) -> Void
    let more: (MacLockDraft) -> Void
    let done: () -> Void

    @State private var time: LockTime
    @State private var title = ""
    /// 0: Distractions; else a list's id.
    @State private var pick = 0
    @State private var strict = false
    @State private var color: String?
    @State private var busy = false
    @FocusState private var naming: Bool

    init(windows: [LockWindow], onChange: @escaping ([LockWindow]) -> Void,
         more: @escaping (MacLockDraft) -> Void, done: @escaping () -> Void) {
        _time = State(initialValue: LockTime.times(windows)?.first ?? LockTime(from: 9 * 60, to: 10 * 60, days: [1]))
        self.onChange = onChange
        self.more = more
        self.done = done
    }

    private var windows: [LockWindow] { LockTime.windows([time]) }
    private var suggested: String { LockWords.name(windows, taken: Set(screenTime.locks.map(\.title))) }
    private var name: String {
        let typed = title.trimmingCharacters(in: .whitespaces)
        return typed.isEmpty ? suggested : typed
    }
    private var apps: Set<String> {
        pick == 0 ? screenTime.usualApps : (screenTime.listApps(pick) ?? [])
    }
    private var draft: MacLockDraft {
        MacLockDraft(windows: windows, title: title, strict: strict, list: pick == 0 ? nil : pick, color: color)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                MacLockColorButton(color: $color, title: name)
                TextField("Name", text: $title, prompt: Text(suggested))
                    .textFieldStyle(.plain)
                    .font(.title3.weight(.bold))
                    .focused($naming)
            }
            section("Time") { LockTimeFields(time: $time) }
            section("Repeat", trailing: { LockDayPresets(days: $time.days) }) {
                LockDayChips(days: $time.days, tint: Theme.lockTint(color, title: name))
                Text(time.days.isEmpty ? "Pick the days it holds." : "\(LockWords.when(windows)) · \(LockWords.hours(windows))")
                    .font(.caption).foregroundStyle(time.days.isEmpty ? .orange : .secondary)
            }
            section("Closes") {
                HStack(spacing: 10) {
                    Picker("Closes", selection: $pick) {
                        Text("Distractions").tag(0)
                        ForEach(screenTime.lists) { Text($0.name).tag($0.id) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    MacAppIcons(ids: apps, size: 18, most: 5)
                    Spacer(minLength: 0)
                }
                if apps.isEmpty {
                    Text("Nothing in it yet: add apps on the Lists tab.").font(.caption).foregroundStyle(.orange)
                }
            }
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Strict")
                    Text("No Open anyway: only an emergency pass ends it.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Strict", isOn: $strict).labelsHidden().toggleStyle(.switch).controlSize(.small)
            }
            if let error = screenTime.lastError {
                Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                Button("More options…") { more(draft) }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                MacProminentButton(title: busy ? "Adding…" : "Add \(name)", systemImage: "plus",
                                   enabled: !busy && time.valid) {
                    Task { await add() }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 360)
        .onAppear { onChange(windows) }
        .onChange(of: time) { onChange(windows) }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        section(title, trailing: { EmptyView() }, content: content)
    }

    private func section<Trailing: View, Content: View>(_ title: String, @ViewBuilder trailing: () -> Trailing,
                                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                trailing()
            }
            content()
        }
    }

    private func add() async {
        busy = true
        defer { busy = false }
        if await screenTime.save(nil, title: name, windows: windows, enabled: true, strict: strict,
                                 list: pick == 0 ? nil : pick, apps: nil, color: color) {
            done()
        }
    }
}

/// The editor's When as alarm rows: each time with its days, a row to take out, and Add a time. Changes write the
/// week (`windows`); painting the grid reads them again.
struct MacLockTimeRows: View {
    @Binding var windows: [LockWindow]
    var tint: Color
    var disabled = false
    @State private var times: [LockTime] = []

    var body: some View {
        Group {
            if LockTime.times(windows) == nil {
                Text("Painted freely on the week: change it there, or Clear and add times here.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach($times) { $time in
                        HStack(spacing: 14) {
                            LockTimeFields(time: $time)
                            Spacer(minLength: 8)
                            LockDayChips(days: $time.days, size: 24, tint: tint)
                            Button {
                                times.removeAll { $0.id == time.id }
                                write()
                            } label: {
                                Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Take this time out")
                        }
                    }
                    Button {
                        let last = times.last
                        times.append(LockTime(from: last?.from ?? 9 * 60, to: last?.to ?? 12 * 60,
                                              days: last == nil ? Set(1...5) : []))
                    } label: {
                        Label("Add a time", systemImage: "plus.circle").font(.subheadline)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.accent)
                }
            }
        }
        .disabled(disabled)
        .onAppear { read() }
        .onChange(of: windows) { if LockTime.windows(times) != windows { read() } }
        .onChange(of: times) { write() }
    }

    private func read() { times = LockTime.times(windows) ?? [] }

    /// A row with no days yet (just added) writes nothing until it has some.
    private func write() {
        let next = LockTime.windows(times.filter(\.valid))
        if next != windows { windows = next }
    }
}
