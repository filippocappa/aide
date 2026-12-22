import AppIntents
import SwiftUI

/// Settings, laid out like the iPhone's own: Aide's connection on top, then a short list where each row says how
/// things stand and opens a page of its own.
struct SettingsView: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var sync: ReminderSyncService
    @EnvironmentObject private var push: PushService
    @EnvironmentObject private var health: HealthService
    @EnvironmentObject private var location: LocationService
    @EnvironmentObject private var screenTime: ScreenTimeService
    #if os(iOS)
    @EnvironmentObject private var phoneCalendar: PhoneCalendarService
    #endif
    @EnvironmentObject private var env: AppEnvironment
    @StateObject private var connection = ConnectionCheck()
    @State private var path = NavigationPath()
    /// A page of the app (the sidebar's gear), under Pebble's header, not a window or sheet of its own.
    var asPage = false
    @AppStorage("perfLog") private var perfLog = PerfLog.onByDefault
    @AppStorage("perfHUD") private var perfHUD = false
    #if os(macOS)
    @State private var openAtLogin = false
    @AppStorage(MacPeek.enabledKey) private var peekOn = true
    @ObservedObject private var peek = MacPeek.shared
    #endif

    var body: some View {
        let _ = PerfLog.body("SettingsView")
        NavigationStack(path: $path) {
            Form {
                Section {
                    NavigationLink { ConnectionSettingsView(connection: connection).macPageBack() } label: { ConnectionHeader(connection: connection) }
                }
                Section("Aide") {
                    row("Digests", "sun.horizon.fill", .orange) { DigestSettingsView() }
                    row("Memory", "brain.head.profile", .pink) { MemoryView() }
                    row("Voice", "waveform", .purple, value: settings.voiceLanguage == "it-IT" ? "Italiano" : "English") {
                        VoiceSettingsView()
                    }
                    row("Standing look", "binoculars.fill", .teal) { StandingSettingsView() }
                    row("Claude plan", "sparkles", Color(red: 0.85, green: 0.47, blue: 0.34)) { NotesWriterView() }
                    row("Browser", "safari.fill", .blue) { BrowserSettingsView() }
                    row("Passwords", "key.fill", .gray) { PasswordsView() }
                    row("Nutrition targets", "fork.knife", .green) { NutritionTargetsView() }
                    row("Bedtime", "bed.double.fill", .indigo) { BedtimeView() }
                    row("Videos", "play.rectangle.fill", .red) { VideosView() }
                }
                #if os(iOS)
                Section("This iPhone") {
                    row("Notifications", "bell.badge.fill", .red, value: notificationsValue, off: push.authorization != .authorized && push.authorization != .provisional) {
                        NotificationSettingsView()
                    }
                    row("Reminders", "checklist", .blue, value: remindersValue, off: !sync.hasAccess) { ReminderSettingsView() }
                    row("Calendars", "calendar", .orange, value: calendarsValue, off: !phoneCalendar.hasAccess) { PhoneCalendarSettingsView() }
                    row("Apple Health", "heart.fill", .pink, value: healthValue, off: health.isAvailable && !health.hasAsked) {
                        HealthSettingsView()
                    }
                    row("Location and trams", "tram.fill", .green, value: locationValue, off: !location.isOn) { LocationSettingsView() }
                    row("Screen Time", "hourglass", .indigo, value: screenTimeValue, off: !screenTime.isAuthorized) {
                        ScreenTimeView()
                    }
                    // Payments: off with Money (2026-11-29); its page still opens from aide://settings/payments.
                }
                #else
                Section {
                    row("Screen Time", "hourglass", .indigo, value: macScreenTimeValue) { MacScreenTimeView() }
                    row("Course folders", "folder.fill", .blue,
                        value: MacCourseFolders.shared.root == nil ? "Off" : MacCourseFolders.shared.root!.lastPathComponent) {
                        MacCourseFoldersView()
                    }
                    Toggle(isOn: Binding(get: { openAtLogin }, set: { on in
                        MacLoginItem.set(on)
                        openAtLogin = MacLoginItem.isOn
                    })) {
                        Label { Text("Open at login") } icon: { SettingsIcon(systemName: "power", color: .gray) }
                    }
                    .onAppear { openAtLogin = MacLoginItem.isOn }
                    Toggle(isOn: $peekOn) {
                        Label { Text("Peek with \(MacPeek.shortcut)") } icon: {
                            SettingsIcon(systemName: "rectangle.inset.filled.on.rectangle", color: .teal)
                        }
                    }
                    .onChange(of: peekOn) { _, on in MacPeek.shared.setEnabled(on) }
                    if peekOn && peek.needsAccess {
                        Button("Let Aide see fn ⌥ in Accessibility…") { peek.openAccessSettings() }
                    }
                } header: {
                    Text("This Mac")
                } footer: {
                    Text((MacGuard.isOn
                          ? "Aide Guard counts this Mac's screen time and holds its locks and limits, with Aide open or not. "
                          : "Aide Guard is off in System Settings → General → Login Items, so Aide counts this Mac's "
                            + "screen time and holds its locks and limits only while it runs. ")
                         + "Hold \(MacPeek.shortcut) to see Aide over any app, full-screen ones too; tap it to keep it open. "
                         + "Peek needs Aide on in Privacy & Security → Accessibility.")
                }
                #endif
                Section {
                    row("Moodle", "graduationcap.fill", .orange) { MoodleView() }
                    row("Obsidian", "doc.richtext.fill", .indigo) { ObsidianView() }
                    Picker(selection: $settings.studyRevealNow) {
                        Text("Right away").tag(true)
                        Text("At the end").tag(false)
                    } label: {
                        Label { Text("Practice answers") } icon: { SettingsIcon(systemName: "checkmark.circle.fill", color: .purple) }
                    }
                } header: {
                    Text("Study")
                } footer: {
                    Text("In a practice exam: each answer shown as you check it, or all of them when you finish.")
                }
                Section {
                    Toggle(isOn: $perfLog) {
                        Label { Text("Performance log") } icon: { SettingsIcon(systemName: "speedometer", color: .gray) }
                    }
                    if perfLog {
                        Toggle(isOn: $perfHUD) {
                            Label { Text("Frame rate overlay") } icon: { SettingsIcon(systemName: "gauge.with.needle", color: .gray) }
                        }
                    }
                } header: {
                    Text("Performance")
                } footer: {
                    Text("Each second the app is open: frames, stutters, CPU, memory and which screens redrew, written on "
                         + "this device for Claude to read. From the next launch.")
                }
                Section {
                } footer: {
                    Text("Aide \(Self.version) · built \(Self.buildTime)")
                        .frame(maxWidth: .infinity)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.grouped)
            .navigationTitle("Settings")
            .modifier(SettingsTop(on: asPage))
            .task(id: settings.serverURL + settings.token) {
                if connection.state != .unset { try? await Task.sleep(for: .milliseconds(700)) } // typing
                guard !Task.isCancelled else { return }
                await connection.check(env.api, configured: settings.isConfigured)
            }
            .task { await health.refreshStatus() }
            // A page by name: `aide://settings/<page>` from an `open` card in chat (`env.settingsPage`), and
            // Simulator screenshots (`-previewSettings digests`).
            .navigationDestination(for: String.self) { page in
                Group { switch page {
                case "digests": DigestSettingsView()
                case "memory": MemoryView()
                case "voice": VoiceSettingsView()
                case "standing": StandingSettingsView()
                case "plan": NotesWriterView()
                case "browser": BrowserSettingsView()
                case "passwords": PasswordsView()
                case "nutrition": NutritionTargetsView()
                case "bedtime": BedtimeView()
                case "videos": VideosView()
                case "moodle": MoodleView()
                case "obsidian": ObsidianView()
                #if os(iOS)
                case "notifications": NotificationSettingsView()
                case "reminders": ReminderSettingsView()
                case "health": HealthSettingsView()
                case "location": LocationSettingsView()
                case "screentime": ScreenTimeView()
                case "payments": PaymentSetupView()
                #else
                case "screentime": MacScreenTimeView()
                #endif
                default: ConnectionSettingsView(connection: connection)
                } }.macPageBack()
            }
            .onAppear { follow() }
            .onChange(of: env.settingsPage) { _, page in if page != nil { follow() } }
            #if DEBUG
            .onAppear {
                if settings.isPreview, path.isEmpty, let page = UserDefaults.standard.string(forKey: "previewSettings") {
                    path.append(page)
                }
            }
            #endif
        }
    }

    /// The pages a link can open on this device; another one (the Mac has no Notifications page) opens Settings.
    #if os(iOS)
    static let pages: Set<String> = ["digests", "memory", "voice", "standing", "plan", "browser", "passwords", "nutrition", "bedtime", "videos",
                                     "moodle", "obsidian", "notifications", "reminders", "health", "location", "screentime",
                                     "payments", "connection"]
    #else
    static let pages: Set<String> = ["digests", "memory", "voice", "standing", "plan", "browser", "passwords", "nutrition", "bedtime", "videos",
                                     "moodle", "obsidian", "screentime", "connection"]
    #endif

    /// Opens the page an `open` card in chat asked for (`env.settingsPage`), from Settings' top.
    private func follow() {
        guard let page = env.settingsPage else { return }
        env.settingsPage = nil
        path = NavigationPath()
        if Self.pages.contains(page) { path.append(page) }
    }

    private func row<Destination: View>(_ title: String, _ icon: String, _ color: Color, value: String? = nil, off: Bool = false,
                                        @ViewBuilder destination: @escaping () -> Destination) -> some View {
        NavigationLink(destination: { destination().macPageBack() }) {
            LabeledContent {
                if let value { Text(value).foregroundStyle(off ? Color.orange : .secondary) }
            } label: {
                Label { Text(title) } icon: { SettingsIcon(systemName: icon, color: color) }
            }
        }
    }

    #if os(iOS)
    private var screenTimeValue: String {
        guard screenTime.isAuthorized else { return "Not set up" }
        if let (_, until) = screenTime.strictOn { return "Strict until \(ScreenTimeView.time(until))" }
        if let (_, until) = screenTime.current { return "Locked until \(ScreenTimeView.time(until))" }
        let weekly = screenTime.locks.filter { !$0.once && $0.enabled }.count
        return weekly == 0 ? "On" : "\(weekly) lock\(weekly == 1 ? "" : "s")"
    }
    #else
    private var macScreenTimeValue: String {
        if let (_, until) = screenTime.strictOn { return "Strict until \(MacScreenTimeView.time(until))" }
        if let (_, until) = screenTime.current { return "Locked until \(MacScreenTimeView.time(until))" }
        let weekly = screenTime.locks.filter { !$0.once && $0.enabled }.count
        return weekly == 0 ? "Off" : "\(weekly) lock\(weekly == 1 ? "" : "s")"
    }
    #endif

    private var notificationsValue: String {
        switch push.authorization {
        case .notDetermined: "Not set up"
        case .denied: "Off"
        default: "On"
        }
    }

    #if os(iOS)
    private var calendarsValue: String {
        if phoneCalendar.hasAccess { return "On" }
        return phoneCalendar.authorization == .notDetermined ? "Not set up" : "Off"
    }
    #endif

    private var remindersValue: String {
        if sync.hasAccess { return sync.lists.first { $0.id == settings.reminderListID }?.title ?? "On" }
        return sync.authorization == .notDetermined ? "Not set up" : "Off"
    }

    private var healthValue: String? {
        if !health.isAvailable { return nil }
        if !health.hasAsked { return "Not set up" }
        return "On"
    }

    private var locationValue: String {
        switch location.authorization {
        case .authorizedAlways: "Always"
        case .authorizedWhenInUse: "While using"
        case .notDetermined: "Not set up"
        default: "Off"
        }
    }

    private static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–"
    }

    /// When this binary was linked, to tell a fresh build from an old install.
    static var buildTime: String {
        guard let path = Bundle.main.executablePath,
              let date = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        else { return "–" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

/// The coloured rounded square in front of a settings row, as in the iPhone's Settings.
struct SettingsIcon: View {
    let systemName: String
    let color: Color

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 30, height: 30)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

/// Opens iOS Settings at Aide's page, where a permission turned off can be turned back on.
private struct OpenSettingsButton: View {
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button("Open iOS Settings") {
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        }
    }
}

struct ErrorRow: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle").foregroundStyle(.red).font(.footnote)
    }
}

/// A button with a spinner beside its title while it works.
struct BusyButton: View {
    let title: String
    let busy: Bool
    let action: () async -> Void

    var body: some View {
        Button {
            Task { await action() }
        } label: {
            HStack {
                Text(title)
                if busy { Spacer(); ProgressView() }
            }
        }
        .disabled(busy)
    }
}

// MARK: Connection

/// Whether the server answers with this URL and token. Checked when Settings opens and when either changes.
@MainActor
final class ConnectionCheck: ObservableObject {
    enum State: Equatable { case unset, checking, connected(version: String), failed(String) }
    @Published private(set) var state = State.unset

    func check(_ api: APIClient, configured: Bool) async {
        guard configured else { state = .unset; return }
        if case .connected = state {} else { state = .checking }
        do {
            let health = try await api.health()
            _ = try await api.history(limit: 1) // health needs no token, this one does
            state = .connected(version: health.version)
        } catch is CancellationError {
        } catch {
            state = .failed(error.localizedDescription)
        }
    }
}

private struct ConnectionHeader: View {
    @ObservedObject var connection: ConnectionCheck
    @EnvironmentObject private var settings: AppSettings

    var body: some View {
        HStack(spacing: 14) {
            LivePebble(mood: mood, size: 54)
                .frame(width: 60, height: 60)
            VStack(alignment: .leading, spacing: 3) {
                Text("Aide").font(.title3.weight(.semibold))
                HStack(spacing: 6) {
                    Circle().fill(dot).frame(width: 8, height: 8)
                    Text(status).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .padding(.vertical, 6)
    }

    private var host: String { URL(string: settings.serverURL)?.host()?.components(separatedBy: ".").first ?? "the server" }

    private var mood: String {
        switch connection.state {
        case .connected: "happy"
        case .checking: "thinking"
        case .unset, .failed: "sleeping"
        }
    }

    private var dot: Color {
        switch connection.state {
        case .connected: Theme.toggle
        case .checking: .secondary
        case .unset: .orange
        case .failed: .red
        }
    }

    private var status: String {
        switch connection.state {
        case .unset: "Not set up: add the server and token"
        case .checking: "Connecting…"
        case .connected: "Connected to \(host)"
        case .failed: "Can't reach \(host)"
        }
    }
}

private struct ConnectionSettingsView: View {
    @ObservedObject var connection: ConnectionCheck
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var env: AppEnvironment
    @State private var exit = false

    var body: some View {
        Form {
            Section {
                LabeledContent("Status") {
                    switch connection.state {
                    case .unset: Text("Not set up")
                    case .checking: ProgressView()
                    case .connected(let version): Text("Connected, server \(version)").foregroundStyle(Theme.toggle)
                    case .failed: Text("Not connected").foregroundStyle(.red)
                    }
                }
                .contentShape(Rectangle())
                .onLongPressGesture(minimumDuration: 3) { exit = true }
                .sheet(isPresented: $exit) { EmergencyExit() }
                if case .failed(let text) = connection.state { ErrorRow(text: text) }
                BusyButton(title: "Check again", busy: connection.state == .checking) {
                    await connection.check(env.api, configured: settings.isConfigured)
                }
                .disabled(!settings.isConfigured)
            }
            Section {
                TextField("https://cappa.….ts.net", text: $settings.serverURL)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("Server address")
            } footer: {
                Text("Aide runs on your computer and is reached over Tailscale, so keep the Tailscale app on.")
            }
            Section {
                SecureField("Token", text: $settings.token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("API token")
            } footer: {
                Text("AIDE_API_TOKEN from the server's .env. Kept in the Keychain.")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.grouped)
        .navigationTitle("Connection")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: Voice

private struct VoiceSettingsView: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var env: AppEnvironment
    /// Live calls on the server (docs/API.md, "Voice calls"): nil until it answers.
    @State private var status: VoiceStatus?
    @State private var saving = false
    @State private var failed = false

    var body: some View {
        Form {
            Section {
                Picker("I speak", selection: $settings.voiceLanguage) {
                    Text("English").tag("en-US")
                    Text("Italiano").tag("it-IT")
                }
            } footer: {
                Text("For the live preview of your words. Aide understands both, even mixed.")
            }
            if status?.engine != nil || status == nil {
                Section {
                    Toggle(isOn: liveCalls) {
                        HStack {
                            Text("Live calls")
                            if status?.loading == true || saving {
                                Spacer()
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .tint(Theme.toggle)
                    .disabled(status == nil || saving)
                } footer: {
                    Text(liveCallsFooter)
                }
            }
            Section {
                Label("Tap the microphone in the message box to dictate: what you say is written in the box, to edit and send.", systemImage: "mic")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Read replies aloud", isOn: $settings.speakReplies).tint(Theme.toggle)
            } footer: {
                Text(liveCalls.wrappedValue || status == nil
                     ? "Tap Talk in a chat to talk to Aide. It answers out loud and keeps listening until you tap stop."
                     : "With live calls off there's no Talk in chats, only the microphone to dictate. Turn them on above to talk to Aide.")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.grouped)
        .navigationTitle("Voice")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private var liveCallsFooter: String {
        if failed { return "Couldn't reach the server. Try again in a moment." }
        if status?.loading == true { return "Loading the voice on the server, about a minute." }
        if let by = status?.heldBy, status?.enabled != false {
            return "Let go on the server while \(by) runs, to leave it the memory. Talk uses the turn-at-a-time voice "
                + "until a couple of minutes after it stops, then the voice loads again by itself."
        }
        let what = "Talking is like a phone call: Aide answers as soon as you've finished, says what it's doing while it works, and stops when you talk over it. Say “bye” to hang up."
        if status?.engine == "local" {
            return what + " Off, chats have no Talk, only dictation, and the server lets its voice models go (about 3 GB of memory). For every device."
        }
        return what + " Off, chats have no Talk, only dictation. For every device."
    }

    private var liveCalls: Binding<Bool> {
        Binding(get: { status?.enabled ?? status?.live ?? false }, set: { on in Task { await set(on) } })
    }

    private func load() async {
        status = try? await env.api.voiceStatus()
        // Still loading after it was turned on: ask again until it's ready.
        while status?.loading == true, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3))
            if let fresh = try? await env.api.voiceStatus() { status = fresh }
        }
        if let status { env.voiceChanged(status) }
    }

    private func set(_ on: Bool) async {
        saving = true
        failed = false
        defer { saving = false }
        guard let fresh = try? await env.api.setLiveCalls(on) else {
            failed = true
            return
        }
        status = fresh
        env.voiceChanged(fresh)
        if fresh.loading == true {
            saving = false
            await load()
        }
    }
}

// MARK: Standing look

/// The standing look (#91): on or off for every device, and whether it's still in its trial.
private struct StandingSettingsView: View {
    @EnvironmentObject private var env: AppEnvironment
    /// nil until the server answers; `missing` when it runs without it.
    @State private var status: StandingStatus?
    @State private var missing = false
    @State private var saving = false
    @State private var failed = false

    var body: some View {
        Form {
            if missing {
                Section { Text("This server doesn't run the standing look.").foregroundStyle(.secondary) }
            } else {
                Section {
                    Toggle(isOn: Binding(get: { status?.enabled ?? false },
                                         set: { on in Task { await set(enabled: on) } })) {
                        HStack {
                            Text("Standing look")
                            if saving {
                                Spacer()
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .tint(Theme.toggle)
                    .disabled(status == nil || saving)
                } footer: {
                    Text(failed ? "Couldn't reach the server. Try again in a moment." : about)
                }
                if let status, status.trial {
                    Section {
                        Button("Start telling me") { Task { await set(mode: "on") } }
                            .disabled(saving)
                    } header: {
                        Text("Trial")
                    } footer: {
                        Text("For now Aide only notes what it would tell you, so you can go over it together before it writes to you. Start telling me ends the trial.")
                    }
                } else if let status, status.enabled {
                    Section {
                        LabeledContent("Messages left today", value: "\(status.postsLeft ?? 0)")
                        LabeledContent("Notifications left today", value: "\(status.pushesLeft ?? 0)")
                        if let last = status.lastLook.flatMap(Wire.parse) {
                            LabeledContent("Last look", value: last.formatted(date: .abbreviated, time: .shortened))
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.grouped)
        .navigationTitle("Standing look")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
    }

    private var about: String {
        let times = status?.times.isEmpty == false ? status!.times.joined(separator: ", ") : "a few times a day"
        return "At \(times) Aide looks over your calendar, new mail, reminders, last night's sleep, Esse3 and recent chats together, and tells you in the home chat what nobody asked about: a clash, a mail that moves a date, something you said you'd do. At most two messages a day, one of them a notification, and never in quiet hours. For every device."
    }

    private func load() async {
        do {
            status = try await env.api.standingStatus()
            missing = status == nil
        } catch {
            failed = true
        }
    }

    private func set(enabled: Bool? = nil, mode: String? = nil) async {
        saving = true
        failed = false
        defer { saving = false }
        guard let fresh = try? await env.api.setStanding(enabled: enabled, mode: mode) else {
            failed = true
            return
        }
        status = fresh
    }
}

// MARK: Notifications

private struct NotificationSettingsView: View {
    @EnvironmentObject private var push: PushService
    @EnvironmentObject private var env: AppEnvironment
    @State private var testing = false
    @State private var result: (ok: Bool, text: String)?
    /// nil: not loaded, or an older server.
    @State private var live: LiveSettings?

    var body: some View {
        Form {
            Section {
                switch push.authorization {
                case .denied:
                    LabeledContent("Notifications", value: "Off")
                    OpenSettingsButton()
                case .notDetermined:
                    Button("Allow notifications") { Task { await push.refresh() } }
                default:
                    LabeledContent("Notifications", value: "On")
                    LabeledContent("This iPhone", value: push.isRegistered ? "Registered" : "Not registered")
                }
                if let error = push.lastError { ErrorRow(text: error) }
            } footer: {
                Text("Digests, notes from Aide's watches and routines, tram alerts, and reminders that haven't reached Apple Reminders yet.")
            }
            if push.authorization == .authorized || push.authorization == .provisional {
                Section {
                    BusyButton(title: "Send a test notification", busy: testing) {
                        testing = true
                        result = await push.sendTest()
                        testing = false
                    }
                    .disabled(!push.isRegistered)
                    if let result {
                        Label(result.text, systemImage: result.ok ? "checkmark.circle" : "xmark.octagon")
                            .foregroundStyle(result.ok ? Color.green : Color.red)
                            .font(.footnote)
                    }
                }
            }
            if let live {
                Section {
                    Toggle("Next event", isOn: Binding(get: { live.events }, set: { on in Task { await set(events: on) } }))
                        .tint(Theme.toggle)
                    if let locks = live.locks {
                        Toggle("Screen Time locks", isOn: Binding(get: { locks }, set: { on in Task { await set(locks: on) } }))
                            .tint(Theme.toggle)
                    }
                    if let bedtime = live.bedtime {
                        Toggle("Bedtime", isOn: Binding(get: { bedtime }, set: { on in Task { await set(bedtime: on) } }))
                            .tint(Theme.toggle)
                    }
                    if let focus = live.focus {
                        Toggle("Focus sessions", isOn: Binding(get: { focus }, set: { on in Task { await set(focus: on) } }))
                            .tint(Theme.toggle)
                    }
                } header: {
                    Text("Lock Screen")
                } footer: {
                    Text("10 minutes before an event on your Work calendar, a countdown to it on the Lock Screen and in "
                         + "the Dynamic Island, with where it is. Not when a tram alert is taking you there: the tram's shows then."
                         + (live.locks == nil ? "" : " While a lock holds, the time left until it opens.")
                         + (live.bedtime == nil ? "" : " In the evening, the time left to bedtime (else a notification).")
                         + (live.focus == nil ? "" : " In a focus session, the round or break and the time left, with a sound at each switch."))
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.grouped)
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .task { live = try? await env.api.liveSettings() }
    }

    /// One switch at a time; the other is left out, so the server keeps it.
    private func set(events: Bool? = nil, locks: Bool? = nil, bedtime: Bool? = nil, focus: Bool? = nil) async {
        guard let before = live else { return }
        live?.events = events ?? before.events
        live?.locks = locks ?? before.locks
        live?.bedtime = bedtime ?? before.bedtime
        live?.focus = focus ?? before.focus
        do {
            live = try await env.api.updateLiveSettings(LiveSettings(events: events ?? before.events, locks: locks,
                                                                     bedtime: bedtime, focus: focus))
        } catch {
            live = before
        }
    }
}

// MARK: Reminders

private struct ReminderSettingsView: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var sync: ReminderSyncService

    var body: some View {
        Form {
            if sync.hasAccess {
                Section {
                    Picker("New reminders go to", selection: $settings.reminderListID) {
                        Text("Default list").tag("")
                        ForEach(sync.lists) { Text($0.title).tag($0.id) }
                    }
                } footer: {
                    Text("Aide sees every list and can add to any of them (\"milk to Groceries\"). A reminder without a list goes here.")
                }
                Section {
                    BusyButton(title: "Sync now", busy: sync.isSyncing) { await sync.sync() }
                        .disabled(!settings.isConfigured)
                    if let last = sync.lastSync {
                        LabeledContent("Last sync", value: last.formatted(date: .omitted, time: .shortened))
                    }
                    if let error = sync.lastError { ErrorRow(text: error) }
                } footer: {
                    Text("Each reminder gets an alarm at its due time, so the iPhone notifies you even with Aide closed.")
                }
            } else {
                Section {
                    if sync.authorization == .notDetermined {
                        Button("Allow access to Reminders") { Task { await sync.requestAccess() } }
                    } else {
                        LabeledContent("Access", value: "Off")
                        OpenSettingsButton()
                    }
                } footer: {
                    Text("Aide keeps your reminders in Apple Reminders, so they show up everywhere and ring on time.")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.grouped)
        .navigationTitle("Reminders")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: settings.reminderListID) { _, _ in Task { await sync.sync() } }
    }
}

// MARK: Apple Health

private struct HealthSettingsView: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var health: HealthService
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.openURL) private var openURL
    /// What the server has, newest first; nil until loaded.
    @State private var days: [HealthDayReading]?

    var body: some View {
        Form {
            if !health.isAvailable {
                Section { Text("Apple Health isn't available on this device.").foregroundStyle(.secondary) }
            } else if !health.hasAsked {
                Section {
                    Button("Allow Apple Health") { Task { await health.requestAccess() } }
                } footer: {
                    Text("Aide gets one summary a day: sleep, heart rate, HRV, steps and workouts.")
                }
            } else {
                Section {
                    LabeledContent("Last sent", value: health.lastUpload?.formatted(date: .abbreviated, time: .shortened) ?? "Not yet")
                    BusyButton(title: "Send now", busy: health.isUploading) { await health.upload() }
                        .disabled(!settings.isConfigured)
                    if let error = health.lastError { ErrorRow(text: error) }
                } footer: {
                    Text("One summary a day: sleep, heart rate, HRV, steps and workouts. What Aide may read is in the Health app, Sharing → Apps.")
                }
                Section {
                    step(1, "Open Shortcuts → Automation → New → Sleep → Waking Up.")
                    step(2, "Choose Run Immediately.")
                    step(3, "Add Aide's \"I'm up\".")
                    ShortcutsLink()
                } header: {
                    Text("Wake-up briefing")
                } footer: {
                    Text("Without it, the briefing comes with the first health upload of the morning.")
                }
            }
            if let days, health.isAvailable {
                Section {
                    ForEach(HealthMeasure.all) { measure in
                        HealthReadingRow(measure: measure, latest: days.lazy.compactMap { day in
                            measure.value(day).map { (day.date, $0) }
                        }.first)
                    }
                    Button("Change in the Health app") {
                        if let url = URL(string: "x-apple-health://") { openURL(url) }
                    }
                } header: {
                    Text("What Aide reads")
                } footer: {
                    Text("The latest of each that reached Aide in the last 30 days. iOS doesn't tell apps what they may read, "
                         + "so one with nothing yet may be turned off: Health app → your picture → Apps → Aide.")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.grouped)
        .navigationTitle("Apple Health")
        .navigationBarTitleDisplayMode(.inline)
        .task { await health.refreshStatus() }
        .task(id: health.lastUpload) { days = try? await env.api.healthDays() }
    }

    private func step(_ n: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(n)").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            Text(text).font(.subheadline)
        }
    }
}

/// One thing Aide reads from Apple Health, and how to show it from a day's summary.
private struct HealthMeasure: Identifiable {
    let name: String
    let icon: String
    let color: Color
    let value: (HealthDayReading) -> String?
    var id: String { name }

    static let all: [HealthMeasure] = [
        .init(name: "Sleep", icon: "bed.double.fill", color: .teal) { day in
            day.sleep.map { s in
                let time = "\(s.asleepMin / 60) h \(s.asleepMin % 60) min"
                return s.deepMin == nil ? time : time + ", with stages"
            }
        },
        .init(name: "Resting heart rate", icon: "heart.fill", color: .red) { $0.restingHr.map { "\($0) bpm" } },
        .init(name: "Heart rate variability", icon: "waveform.path.ecg", color: .red) { $0.hrvMs.map { "\(Int($0.rounded())) ms" } },
        .init(name: "Breathing rate", icon: "lungs.fill", color: .cyan) {
            $0.respiratoryRate.map { "\($0.formatted(.number.precision(.fractionLength(1)))) per min" }
        },
        .init(name: "Wrist temperature", icon: "thermometer.medium", color: .orange) {
            $0.wristTempC.map { "\($0.formatted(.number.precision(.fractionLength(1)))) °C" }
        },
        .init(name: "Steps", icon: "figure.walk", color: .orange) { $0.steps.map { $0.formatted() } },
        .init(name: "Active energy", icon: "flame.fill", color: .pink) { $0.activeKcal.map { "\($0) kcal" } },
        .init(name: "Exercise", icon: "figure.run", color: .green) { $0.exerciseMin.map { "\($0) min" } },
        .init(name: "Workouts", icon: "dumbbell.fill", color: .green) { day in
            day.workouts?.first.map { w in
                let type = w.type.replacingOccurrences(of: "_", with: " ")
                let name = type.prefix(1).uppercased() + type.dropFirst()
                return w.minutes.map { "\(name), \($0) min" } ?? name
            }
        },
    ]
}

private struct HealthReadingRow: View {
    let measure: HealthMeasure
    /// The newest day that had it, and its value.
    let latest: (date: String, value: String)?

    var body: some View {
        LabeledContent {
            if let latest {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(latest.value).foregroundStyle(.primary)
                    Text(Self.day(latest.date)).font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("Nothing yet").foregroundStyle(.orange)
            }
        } label: {
            Label { Text(measure.name) } icon: { SettingsIcon(systemName: measure.icon, color: measure.color) }
        }
    }

    private static func day(_ date: String) -> String {
        guard let d = Wire.day(date) else { return date }
        let calendar = Calendar.current
        if calendar.isDateInToday(d) { return "Today" }
        if calendar.isDateInYesterday(d) { return "Yesterday" }
        return d.formatted(.dateTime.day().month(.abbreviated))
    }
}

// MARK: Location and trams

private struct LocationSettingsView: View {
    @EnvironmentObject private var location: LocationService

    var body: some View {
        Form {
            Section {
                LabeledContent("Location", value: access)
                if location.canAsk {
                    Button(location.authorization == .notDetermined ? "Share location" : "Allow always") {
                        location.requestAccess()
                    }
                } else if !location.isAlways {
                    OpenSettingsButton()
                }
                if location.isOn {
                    LabeledContent("Last sent", value: location.lastSent?.formatted(date: .abbreviated, time: .shortened) ?? "Not yet")
                }
                if let error = location.lastError { ErrorRow(text: error) }
            } footer: {
                Text("With Always, the iPhone sends where it is when you move about 500 m or a tram alert is about to fire, also with Aide closed.")
            }
            Section {
                NavigationLink("Tram alerts") { TransitAlertsView().macPageBack() }
            } footer: {
                Text("When to leave for your GTT tram, also for calendar events with a place: the walk from where you are to the stop, plus two minutes.")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.grouped)
        .navigationTitle("Location and trams")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var access: String {
        switch location.authorization {
        case .authorizedAlways: "Always"
        case .authorizedWhenInUse: "While using the app"
        case .notDetermined: "Not shared"
        default: "Off"
        }
    }
}

/// The emergency pass, kept out of the way (2026-11-30: a button on the Locks page made it too easy; the user knows it
/// exists, not where, and asks Claude when they need it). It ends a strict lock, limit or focus round early, on every
/// device: what the emergency is, 300 random characters typed out key by key (no pasting), a minute's wait, and one of
/// the month's passes (docs/API.md, "Screen Time"). A sealed lock has none.
private struct EmergencyExit: View {
    @EnvironmentObject private var screenTime: ScreenTimeService
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.dismiss) private var dismiss

    private enum Held: Hashable {
        case lock(ScreenLock), limit(ScreenLimit)

        var title: String {
            switch self {
            case .lock(let lock): lock.focus != nil ? "Focus round" : lock.title
            case .limit(let limit): limit.title
            }
        }
    }

    static let length = 300
    static let wait = 60

    @State private var picked: Held?
    @State private var reason = ""
    @State private var password = ""
    @State private var typedDone = false
    @State private var left = EmergencyExit.wait
    @State private var isBusy = false
    @State private var error: String?
    #if os(iOS)
    @State private var code = UnlockText.make(EmergencyExit.length)
    @State private var typed = ""
    #endif

    /// What a pass could end now: strict, not sealed, holding (a break going doesn't count as open).
    private var held: [Held] {
        let locks = screenTime.locks.filter { $0.isStrict && !$0.isSealed }.filter { lock in
            var holding = lock
            holding.breakUntil = nil
            return LockClock.until(holding) != nil
        }
        let limits = screenTime.limits.filter { $0.strict && screenTime.holds($0) }
        return locks.map(Held.lock) + limits.map(Held.limit)
    }

    private var passesLeft: Int { screenTime.passes?.left ?? 0 }
    private var trimmed: String { reason.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var needsPassword: Bool {
        if case .lock(let lock) = picked { return lock.unlock?.how == UnlockRule.password }
        return false
    }
    private var typedOut: Bool {
        #if os(iOS)
        UnlockText.matches(typed, code)
        #else
        typedDone
        #endif
    }
    private var ready: Bool {
        picked != nil && passesLeft > 0 && trimmed.count >= 10 && typedOut && left == 0 && !isBusy
            && (!needsPassword || !password.isEmpty)
    }

    var body: some View {
        NavigationStack {
            Form {
                if held.isEmpty {
                    Section { Text("Nothing strict is holding now.").foregroundStyle(.secondary) }
                } else {
                    Section {
                        Picker("End", selection: $picked) {
                            Text("Choose").tag(Held?.none)
                            ForEach(held, id: \.self) { item in Text(item.title).tag(Held?.some(item)) }
                        }
                    } footer: {
                        Text(passesLine)
                    }
                    Section {
                        TextField("What's the emergency?", text: $reason, axis: .vertical).lineLimit(2...4)
                    } footer: {
                        Text("Aide sees it.")
                    }
                    Section {
                        typing
                    } header: {
                        Text("Type this out")
                    }
                    if needsPassword {
                        Section { SecureField("Your friend types the password", text: $password) }
                    }
                    if let error = error ?? screenTime.lastError {
                        Section { Text(error).foregroundStyle(.red) }
                    }
                }
            }
            .navigationTitle("Emergency")
            .navigationBarTitleDisplayMode(.inline)
            .macSheetTitle("Emergency")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Keep it") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if isBusy { ProgressView() } else {
                        Button(left > 0 ? "End it (\(left))" : "End it") { Task { await end() } }.disabled(!ready)
                    }
                }
            }
        }
        #if os(macOS)
        .frame(width: 480, height: 620)
        #endif
        .task {
            if picked == nil, held.count == 1 { picked = held[0] }
            while left > 0 {
                try? await Task.sleep(for: .seconds(1))
                left -= 1
            }
        }
    }

    @ViewBuilder private var typing: some View {
        #if os(iOS)
        Text(UnlockText.grouped(code)).font(.system(.footnote, design: .monospaced)).textSelection(.disabled)
        TypedOnlyField(text: $typed).frame(height: 24)
        #else
        WayOutStep(rule: UnlockRule(how: UnlockRule.text, length: Self.length), password: .constant(""), done: $typedDone)
        #endif
    }

    private var passesLine: String {
        guard let passes = screenTime.passes else { return "Uses one of the month's passes." }
        let used = passes.used.map { "\($0.title): \($0.reason)" }
        return "\(passes.left) of \(passes.month) passes left this month." + (used.isEmpty ? "" : " Used: " + used.joined(separator: "; "))
    }

    private func end() async {
        guard let picked else { return }
        isBusy = true
        defer { isBusy = false }
        error = nil
        var done = false
        switch picked {
        case .lock(let lock):
            if let focus = lock.focus {
                do {
                    _ = try await env.api.endFocus(focus, reason: trimmed, pass: true)
                    done = true
                } catch {
                    self.error = error.localizedDescription
                }
                await env.refreshFocus()
                await screenTime.sync()
            } else {
                done = await screenTime.unlock(lock, reason: trimmed, pass: true, password: needsPassword ? password : nil)
            }
        case .limit(let limit):
            #if os(iOS)
            done = await screenTime.unlock(limit, reason: trimmed, pass: true)
            #else
            done = await screenTime.unlock(MacHold(limit: limit, until: Date()), reason: trimmed, pass: true)
            #endif
        }
        if done { dismiss() }
    }
}

/// Settings as a page of the app: Pebble's header and the page's title over the list, in its column, in place of the
/// navigation bar (which would say Settings twice).
private struct SettingsTop: ViewModifier {
    let on: Bool

    func body(content: Content) -> some View {
        if on {
            content
                .topBar {
                    TopBlock("Settings") { EmptyView() } trailing: { EmptyView() }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 4)
                        .pageColumn(820)
                }
                .pebbleHeader()
        } else {
            content
        }
    }
}
