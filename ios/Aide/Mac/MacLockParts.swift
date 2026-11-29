import AppKit
import SwiftUI
import UniformTypeIdentifiers

// The pieces of the Locks page (`MacScreenTimeView`) and the Screen page's Lock now (`MacScreenPage`): cards, the
// apps and websites a lock closes as icons, the grid to pick them, the words for a painted week.

/// An app on this Mac, found from its bundle ID (one that's gone keeps its ID as the name), or a website entry.
struct MacApp: Identifiable {
    enum Kind { case app(NSImage), site, allow }
    let id: String
    let name: String
    let kind: Kind

    init(_ id: String) {
        self.id = id
        if let site = MacSites.site(of: id) {
            name = MacSites.name(site)
            kind = .site
        } else if let site = MacSites.allowed(of: id) {
            name = MacSites.name(site)
            kind = .allow
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            name = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            kind = .app(NSWorkspace.shared.icon(forFile: url.path))
        } else {
            // Not on this Mac: a name from its ID ("org.telegram.desktop" is Telegram).
            let parts = id.split(separator: ".").map(String.init)
            let generic: Set<String> = ["desktop", "mac", "macos", "app", "osx", "client"]
            let word = parts.dropFirst().last { !generic.contains($0.lowercased()) } ?? id
            name = word.prefix(1).uppercased() + word.dropFirst()
            kind = .app(NSWorkspace.shared.icon(for: .application))
        }
    }

    var isApp: Bool { if case .app = kind { true } else { false } }

    static func sorted(_ ids: Set<String>) -> [MacApp] {
        ids.map(MacApp.init).sorted { a, b in
            a.isApp != b.isApp ? a.isApp : a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    /// "Safari, YouTube and 3 more" (the exceptions left out).
    static func names(_ ids: Set<String>, most: Int = 3) -> String {
        var seen = Set<String>()
        let names = sorted(ids).filter { if case .allow = $0.kind { false } else { true } }.map(\.name)
            .filter { seen.insert($0.lowercased()).inserted }
        if names.isEmpty { return "Nothing yet" }
        if names.count <= most { return names.formatted(.list(type: .and)) }
        return "\(names.prefix(most - 1).joined(separator: ", ")) and \(names.count - most + 1) more"
    }
}

/// An app's icon, or a website's globe, at a size.
struct MacAppIcon: View {
    let app: MacApp
    var size: CGFloat = 22

    var body: some View {
        switch app.kind {
        case .app(let image):
            Image(nsImage: image).resizable().interpolation(.high).frame(width: size, height: size)
        case .site, .allow:
            let allow = { if case .allow = app.kind { true } else { false } }()
            Image(systemName: allow ? "checkmark" : "globe")
                .font(.system(size: size * 0.5, weight: .semibold))
                .foregroundStyle(allow ? Color.green : Color.secondary)
                .frame(width: size * 0.86, height: size * 0.86)
                .background(Theme.chip, in: RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
                .frame(width: size, height: size)
        }
    }
}

/// A few icons in a row, then "+3".
struct MacAppIcons: View {
    let ids: Set<String>
    var size: CGFloat = 20
    var most = 7

    var body: some View {
        let apps = MacApp.sorted(ids).filter { if case .allow = $0.kind { false } else { true } }
        HStack(spacing: 3) {
            ForEach(apps.prefix(most)) { app in MacAppIcon(app: app, size: size).help(app.name) }
            if apps.count > most {
                Text("+\(apps.count - most)").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
    }
}

/// A white card on the grouped page.
struct MacCard<Content: View>: View {
    var padding: CGFloat = 16
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.row, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

/// A heading over cards, with a line of what they are.
struct MacCardsHeading: View {
    let title: String
    var detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.title3.weight(.bold))
            if let detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 4)
        .padding(.top, 8)
    }
}

/// The grid of cards: as many columns as fit.
struct MacCardGrid<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 270), spacing: 12, alignment: .top)], alignment: .leading,
                  spacing: 12) { content }
    }
}

/// The card that adds one: "+ New lock".
struct MacNewCard: View {
    let title: String
    var minHeight: CGFloat = 120
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: "plus").font(.title2.weight(.semibold))
                Text(title).font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(hovering ? .primary : .secondary)
            .frame(maxWidth: .infinity, minHeight: minHeight)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.secondary.opacity(hovering ? 0.5 : 0.28), style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
            }
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// A card's look for a whole card that opens something: the row colour, lighter on hover.
struct MacTappableCard: ViewModifier {
    var minHeight: CGFloat = 120
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .topLeading)
            .background(Theme.row, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.primary.opacity(hovering ? 0.14 : 0), lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .onHover { hovering = $0 }
    }
}

extension View {
    func macTappableCard(minHeight: CGFloat = 120) -> some View { modifier(MacTappableCard(minHeight: minHeight)) }
}

/// A capsule button in the page's colour (slate on light, sand on dark).
struct MacProminentButton: View {
    let title: String
    var systemImage: String?
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemImage { Image(systemName: systemImage) }
                Text(title)
            }
            .font(.body.weight(.semibold))
            .foregroundStyle(Theme.onAccent)
            .padding(.horizontal, 18)
            .frame(height: 34)
            .frame(maxWidth: .infinity)
            .background(Theme.accent.opacity(enabled ? 1 : 0.35), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

/// A labelled glass capsule for a page's corner: "Lock now", "Locks".
struct MacCornerCapsule: View {
    let title: String
    let systemImage: String

    var body: some View {
        Label(title, systemImage: systemImage)
            .font(.body.weight(.semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .frame(height: 36)
            .contentShape(Capsule())
            .glass(in: Capsule())
    }
}

/// The apps and websites of a lock or a list, as tiles to take out, a tile to add apps, and a box for websites.
struct MacAppGrid: View {
    let apps: Set<String>
    var locked = false
    /// Websites too (not for focus: a round closes apps).
    var sites = true
    let set: (Set<String>) -> Void
    @State private var site = ""
    @State private var allow = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 88, maximum: 120), spacing: 8)], alignment: .leading,
                      spacing: 8) {
                ForEach(MacApp.sorted(apps)) { app in
                    MacAppTile(app: app, locked: locked) { set(apps.subtracting([app.id])) }
                }
                if !locked {
                    Button { pick() } label: {
                        VStack(spacing: 6) {
                            Image(systemName: "plus").font(.title3.weight(.semibold)).frame(height: 34)
                            Text("Add apps").font(.caption.weight(.medium))
                        }
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 76)
                        .background {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(Color.secondary.opacity(0.3), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            if sites && !locked {
                webField("globe", text: $site, prompt: "Add a website: youtube.com, or only a part: youtube.com/shorts") {
                    MacSites.entry($0)
                }
                // An exception inside a site on the list: youtube.com/watch while youtube.com is.
                if apps.contains(where: { MacSites.site(of: $0) != nil }) {
                    webField("checkmark", text: $allow, prompt: "Keep a part open: youtube.com/watch") {
                        MacSites.allowPrefix + $0
                    }
                }
            }
        }
    }

    private func webField(_ symbol: String, text: Binding<String>, prompt: String,
                          entry: @escaping (String) -> String) -> some View {
        let add = {
            guard let found = MacSites.site(typed: text.wrappedValue) else { return }
            set(apps.union([entry(found)]))
            text.wrappedValue = ""
        }
        return HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 18)
            TextField(prompt, text: text, prompt: Text(prompt))
                .textFieldStyle(.plain)
                .onSubmit(add)
            if MacSites.site(typed: text.wrappedValue) != nil {
                Button("Add", action: add).buttonStyle(.borderless).fontWeight(.semibold)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(Theme.chip.opacity(0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func pick() {
        let panel = NSOpenPanel()
        panel.title = "Apps to close"
        panel.prompt = "Add"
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

/// One app or website in the grid: its icon and name, an × on hover.
private struct MacAppTile: View {
    let app: MacApp
    let locked: Bool
    let remove: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 6) {
            MacAppIcon(app: app, size: 34)
            Text(label)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, minHeight: 76)
        .background(Theme.chip.opacity(hovering ? 0.9 : 0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(alignment: .topTrailing) {
            if hovering && !locked {
                Button(action: remove) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.secondary)
                }
                .buttonStyle(.plain)
                .padding(4)
                .help("Take out \(app.name)")
            }
        }
        .onHover { hovering = $0 }
        .help(label)
    }

    private var label: String {
        if case .allow = app.kind { return "Open: " + app.name }
        return app.name
    }
}

/// Words for a painted week.
enum LockWords {
    /// "Weekdays 09:00–12:00 · Sun–Thu 23:00–07:00".
    static func when(_ pieces: [LockWindow]) -> String {
        var groups: [(key: String, days: [Int])] = []
        for stretch in LockClock.stretches(pieces) {
            let day = stretch.start / 1440 % 7 + 1
            let from = stretch.start % 1440
            let to = (stretch.start + stretch.length) % 1440
            let key = stretch.length >= 1440 ? "all day" : "\(LockWeek.hhmm(from))–\(LockWeek.hhmm(to == 0 ? 1440 : to))"
            if let i = groups.firstIndex(where: { $0.key == key }) { groups[i].days.append(day) } else { groups.append((key, [day])) }
        }
        if groups.isEmpty { return "Not painted yet" }
        return groups.map { "\(days($0.days.sorted())) \($0.key)" }.joined(separator: " · ")
    }

    static func days(_ days: [Int]) -> String {
        if days == Array(1...7) { return "Every day" }
        if days == Array(1...5) { return "Weekdays" }
        if days == [6, 7] { return "Weekends" }
        var parts: [String] = []
        var i = 0
        while i < days.count {
            var j = i
            while j + 1 < days.count && days[j + 1] == days[j] + 1 { j += 1 }
            parts.append(j - i >= 2 ? "\(WeekGrid.dayName(days[i], long: true))–\(WeekGrid.dayName(days[j], long: true))"
                         : (i...j).map { WeekGrid.dayName(days[$0], long: true) }.joined(separator: ", "))
            i = j + 1
        }
        return parts.joined(separator: ", ")
    }

    /// "12 h a week".
    static func hours(_ pieces: [LockWindow]) -> String {
        let minutes = LockClock.stretches(pieces).reduce(0) { $0 + $1.length }
        if minutes < 60 { return "\(minutes) min a week" }
        return "\(Int((Double(minutes) / 60).rounded())) h a week"
    }

    /// A name from when it starts: "Mornings", "Nights"; another if that one's taken.
    static func name(_ pieces: [LockWindow], taken: Set<String>) -> String {
        guard let first = LockClock.stretches(pieces).first else { return "New lock" }
        let hour = first.start % 1440 / 60
        let base = hour >= 21 || hour < 5 ? "Nights" : hour < 12 ? "Mornings" : hour < 17 ? "Afternoons" : "Evenings"
        let lower = Set(taken.map { $0.lowercased() })
        if !lower.contains(base.lowercased()) { return base }
        return (2...20).map { "\(base) \($0)" }.first { !lower.contains($0.lowercased()) } ?? base
    }
}

/// Lock now: what to close (Distractions or a list), for how long, strict or not. On the Screen page's corner and the
/// Locks page's.
struct MacLockNowPanel: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    var endEarly: ((ScreenLock) -> Void)?
    let done: () -> Void
    /// 0: Distractions; else a list's id.
    @AppStorage("lockNowPick") private var pick = 0
    /// Minutes, or `untilChoice`: to a day and time.
    @AppStorage("lockNowMinutes") private var minutes = 60
    @State private var until = Self.firstUntil()
    @State private var strict = false
    @State private var sealed = false
    /// Sealed asks once more: nothing ends it.
    @State private var confirming = false
    @State private var busy = false

    private static let untilChoice = -1
    private var byDate: Bool { minutes == Self.untilChoice }

    /// Tomorrow at this hour, on the hour.
    private static func firstUntil() -> Date {
        let next = Date().addingTimeInterval(86400)
        return Calendar.current.date(bySetting: .minute, value: 0, of: next) ?? next
    }

    private var range: ClosedRange<Date> {
        let now = Date()
        return now.addingTimeInterval(16 * 60)...now.addingTimeInterval(14 * 86400 - 60)
    }

    /// "Lock Work until Fri 18:00" or "for 1 hour".
    private var buttonTitle: String {
        if busy { return "Locking…" }
        let how = byDate ? "until \(LockClock.when(until))" : "for \(MacScreenTimeView.length(minutes))"
        if sealed { return confirming ? "Yes, seal it" : "Seal \(chosen.name) \(how)" }
        return "Lock \(chosen.name) \(how)"
    }

    /// How long the date is from now: "4 days 20 h".
    private var span: String {
        let minutes = max(0, Int(until.timeIntervalSinceNow / 60))
        let days = minutes / 1440, hours = (minutes % 1440) / 60
        if days == 0 { return hours == 0 ? "\(minutes) min" : "\(hours) h \(minutes % 60) min" }
        return hours == 0 ? "\(days) day\(days == 1 ? "" : "s")" : "\(days) day\(days == 1 ? "" : "s") \(hours) h"
    }

    private struct Choice: Identifiable {
        let id: Int
        let name: String
        let apps: Set<String>
    }

    private var choices: [Choice] {
        [Choice(id: 0, name: "Distractions", apps: screenTime.usualApps)]
            + screenTime.lists.map { Choice(id: $0.id, name: $0.name, apps: Set($0.mac)) }
    }

    private var chosen: Choice { choices.first { $0.id == pick } ?? choices[0] }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let (lock, until) = screenTime.current {
                on(lock, until: until)
            } else {
                form
            }
        }
        .padding(18)
        .frame(width: 380)
    }

    private func on(_ lock: ScreenLock, until: Date) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Locked until \(MacScreenTimeView.time(until))", systemImage: "lock.fill").font(.headline)
            Text("\(lock.title) closes \(MacApp.names(screenTime.apps(for: lock))).")
                .font(.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let endEarly, screenTime.strictOn == nil {
                Button("End early…") { done(); endEarly(lock) }
            } else if let (strictLock, _) = screenTime.strictOn {
                Text(strictLock.isSealed ? "Sealed: nothing ends it early."
                     : "Strict: only an emergency pass ends it, on the Locks page.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var form: some View {
        Text("Lock now").font(.title3.weight(.bold))
        VStack(alignment: .leading, spacing: 4) {
            ForEach(choices) { choice in
                Button { pick = choice.id } label: {
                    HStack(spacing: 10) {
                        Image(systemName: pick == choice.id ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(pick == choice.id ? Theme.accent : .secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(choice.name).fontWeight(.medium)
                            Text(MacApp.names(choice.apps)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 8)
                        MacAppIcons(ids: choice.apps, size: 18, most: 4)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(pick == choice.id ? Theme.chip : .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        Picker("For", selection: $minutes) {
            ForEach([15, 30, 60, 120, 240], id: \.self) { m in
                Text(m < 60 ? "\(m) min" : "\(m / 60) h").tag(m)
            }
            Text("Until…").tag(Self.untilChoice)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        if byDate {
            HStack(spacing: 10) {
                DatePicker("Until", selection: $until, in: range, displayedComponents: [.date, .hourAndMinute])
                    .labelsHidden()
                    .datePickerStyle(.field)
                Spacer()
                Text(span).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            .onAppear { until = min(max(until, range.lowerBound), range.upperBound) }
        }
        switchRow("Strict", "No Open anyway: only an emergency pass ends it.", isOn: $strict)
        if strict {
            switchRow("Sealed", "No emergency pass either: nothing ends it early.", isOn: $sealed)
        }
        if chosen.apps.isEmpty {
            Text("\(chosen.name) has nothing in it yet: add apps on the Locks page, under Lists.")
                .font(.caption).foregroundStyle(.orange)
        }
        if confirming {
            Text("Nothing will open \(chosen.name) before \(byDate ? LockClock.when(until) : "it's over"): not you, "
                 + "not a pass, not Coach.")
                .font(.callout.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
        }
        MacProminentButton(title: buttonTitle, systemImage: sealed ? "lock.shield.fill" : "lock.fill",
                           enabled: !busy && !chosen.apps.isEmpty) {
            if sealed && !confirming {
                confirming = true
                return
            }
            Task {
                busy = true
                await screenTime.lockNow(minutes: byDate ? nil : minutes, until: byDate ? until : nil,
                                         strict: strict, sealed: strict && sealed, list: pick == 0 ? nil : pick)
                busy = false
                done()
            }
        }
        .onChange(of: strict) { _, on in if !on { sealed = false } }
        .onChange(of: sealed) { confirming = false }
        .onChange(of: until) { confirming = false }
        .onChange(of: minutes) { confirming = false }
        .onChange(of: pick) { confirming = false }
    }

    private func switchRow(_ title: String, _ detail: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Toggle(title, isOn: isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }
}
