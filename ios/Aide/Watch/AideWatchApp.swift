import SwiftUI

/// Aide on the Watch (#58): Today (the next event, reminders to tick), habits (tick, +1) and Talk to Aide, three
/// pages one above the other. The server and token come from the phone (`PhoneLink`).
@main
struct AideWatchApp: App {
    @StateObject private var settings: AppSettings
    @StateObject private var store: WatchStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var page = WatchPage.today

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
                    NavigationStack {
                        TabView(selection: $page) {
                            TodayPage().tag(WatchPage.today)
                            HabitsPage().tag(WatchPage.habits)
                            TalkPage().tag(WatchPage.talk)
                        }
                        .tabViewStyle(.verticalPage)
                    }
                } else {
                    NotConnectedView()
                }
            }
            .environmentObject(settings)
            .environmentObject(store)
            .tint(.accentColor)
            .task(id: settings.isConfigured) { await store.refresh() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { Task { await store.refresh() } }
            }
            // The complications' links: aide://watch/today, …/habits, …/talk.
            .onOpenURL { url in
                if let asked = WatchPage(rawValue: url.lastPathComponent) { page = asked }
            }
        }
    }
}

enum WatchPage: String {
    case today, habits, talk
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
