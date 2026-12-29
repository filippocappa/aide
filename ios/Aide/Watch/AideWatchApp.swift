import SwiftUI

/// Aide on the Watch (#58): a home (`HomePage`) with the chat at the top and a tile per section, each its own page
/// one tap in, with the chevron back. The server and token come from the phone (`PhoneLink`).
@main
struct AideWatchApp: App {
    @StateObject private var settings: AppSettings
    @StateObject private var store: WatchStore
    @Environment(\.scenePhase) private var scenePhase
    /// Empty: the home.
    @State private var path: [WatchPage] = []

    init() {
        let settings = AppSettings()
        _settings = StateObject(wrappedValue: settings)
        _store = StateObject(wrappedValue: WatchStore(settings: settings))
        PhoneLink.shared.start(settings: settings)
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if settings.isConfigured {
                    NavigationStack(path: $path) {
                        HomePage { path = [$0] }
                            .navigationDestination(for: WatchPage.self) { page in
                                switch page {
                                case .chat: ChatPage()
                                case .calendar: CalendarPage()
                                case .reminders: RemindersPage()
                                case .habits: HabitsPage()
                                case .limits: LimitsPage()
                                }
                            }
                    }
                } else {
                    NotConnectedView()
                }
            }
            .environmentObject(settings)
            .environmentObject(store)
            .environmentObject(store.dictation)
            .tint(.accentColor)
            .task(id: settings.isConfigured) { await read() }
            .task { if UserDefaults.standard.bool(forKey: "relayTest") { await store.awake { await store.testRelay() } } }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await read() } } else { store.sendCounts() }
            }
            // The complications' links: aide://watch/today, …/habits, …/talk.
            .onOpenURL { url in
                switch url.lastPathComponent {
                case "talk": talk()
                case "today": path = [.calendar]
                case let page: if let asked = WatchPage(rawValue: page) { path = [asked] }
                }
            }
        }
    }

    /// The chat, already listening.
    private func talk() {
        path = [.chat]
        Task { await store.listen() }
    }

    /// The home's tiles, and the chat: something may have been said or confirmed on the phone meanwhile.
    private func read() async {
        async let day: Void = store.refresh()
        async let chat: Void = store.loadChat()
        _ = await (day, chat)
    }
}

enum WatchPage: String, Hashable {
    case chat, calendar, reminders, habits, limits
}

/// Before the phone has handed over the server: what to do.
struct NotConnectedView: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Image("Pebble")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 44, height: 44)
                    .foregroundStyle(Color.accentColor)
                Text("Open Aide on your iPhone")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text("It hands this Watch the server and token. Nothing to type here.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Try again") { PhoneLink.shared.askForConfig() }
            }
            .padding(.horizontal, 4)
        }
    }
}
