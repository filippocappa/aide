import BackgroundTasks
import SwiftUI
import UserNotifications
import WidgetKit

@main
struct AideApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    /// Owned by the delegate, so pushes that wake the app in the background reach the same objects.
    private var env: AppEnvironment { appDelegate.env }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(env)
                .environmentObject(env.settings)
                .environmentObject(env.sync)
                .environmentObject(env.chat)
                .environmentObject(env.digest)
                .environmentObject(env.voice)
                .environmentObject(env.dictation)
                .environmentObject(env.push)
                .environmentObject(env.health)
                .environmentObject(env.location)
                .environmentObject(env.screenTime)
                .tint(Theme.accent)
                .task {
                    await env.refreshAll()
                    await LectureRecorder.shared.recover() // a recording the app was ended in the middle of
                    await LectureUploads.shared.flush()
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        Task {
                            await env.refreshAll()
                            await PaymentInbox.flush(env.api)
                            await LectureUploads.shared.flush()
                        }
                    }
                    // Leaving the app: the widgets show what changed in it (check-ins, meals, objectives).
                    if phase == .background {
                        WidgetCenter.shared.reloadAllTimelines()
                        if env.chat.hasWaiting { Outbox.schedule() }
                    }
                }
                .onOpenURL { url in env.push.route = PushRoute(url: url) }
                #if DEBUG
                // Simulator screenshots: `-previewRoute aide://study/5/practice` follows that link once the app is up,
                // as a tap on an `open` card would (`simctl openurl` asks "Open in Aide?" first).
                .task {
                    guard env.settings.isPreview, let link = UserDefaults.standard.string(forKey: "previewRoute"),
                          let url = URL(string: link) else { return }
                    try? await Task.sleep(for: .seconds(2))
                    env.push.route = PushRoute(url: url)
                }
                #endif
        }
    }
}

/// APNs callbacks: the device token, silent sync pushes, and taps on notifications.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    @MainActor var env: AppEnvironment { .shared }

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().setNotificationCategories(NudgeBook.categories) // #84
        // HealthKit's background wake-ups only reach observers set up during launch.
        Task { if !env.settings.isPreview { await env.health.startObserving() } }
        // A significant move relaunches the app in the background only if monitoring starts again at launch.
        if !env.settings.isPreview { env.location.start() }
        // A Live Activity the server starts wakes the app in the background to hand over its token.
        if !env.settings.isPreview { env.live.start() }
        // Messages written offline go out in the background too, once the server answers (#80).
        Outbox.register(env)
        // The Control Center's meal buttons open the app and run here.
        MealLog.open = { [env] way in env.push.route = .meal(way) }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        env.push.didRegister(token: deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        env.push.didFailToRegister(error)
    }

    /// Silent pushes. `sync`: bring Apple Reminders up to date, so the alarms are set before they're due, set the
    /// Screen Time locks, and write the habit counts and meals logged through Aide to Health.
    /// `location`: a tram alert wants to know how far the stop is.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        if PushRoute.isLocation(userInfo), env.settings.isConfigured {
            Task { completionHandler(await env.location.sendFresh() ? .newData : .failed) }
            return
        }
        guard PushRoute.isSync(userInfo), env.settings.isConfigured else { return completionHandler(.noData) }
        Task {
            await env.sync.sync()
            await env.screenTime.sync()
            await env.refreshVoice() // live calls turned on or off on another device: Talk shows or hides
            await env.health.writeLogged()
            await env.health.writeMeals()
            await env.health.writeWeights()
            WidgetCenter.shared.reloadTimelines(ofKind: "Today")
            completionHandler(env.sync.lastError == nil ? .newData : .failed)
        }
    }

    /// Show banners while the app is open too, except for what's already on screen: a message for the chat on screen
    /// (it's loaded into it), or an errand whose chat or live view is open.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification)
        async -> UNNotificationPresentationOptions {
        let userInfo = notification.request.content.userInfo
        let route = PushRoute(userInfo: userInfo)
        let conversation = (userInfo["aide"] as? [String: Any])?["conversation_id"] as? String
        return await MainActor.run {
            let chat = env.chat
            switch route {
            case .conversation(let id) where chat.isOnScreen && chat.conversationID == id:
                Task { await chat.loadHistory() }
                return []
            case .errand(let id) where BrowserLive.watching[id] != nil
                || (chat.isOnScreen && conversation != nil && chat.conversationID == conversation):
                return []
            default:
                return [.banner, .list, .sound]
            }
        }
    }

    /// A tap. Not the `async` variant: its generated thunk calls UIKit's completion handler off the main
    /// thread, which UIKit asserts against (the crash in #17). Here the handler runs on the main actor.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let userInfo = response.notification.request.content.userInfo
        if userInfo["nudge"] != nil {
            // A nudge (#84): the answer kept and sent; Back to it (or a tap on an off-task one) opens the course.
            let action = response.actionIdentifier
            Task { @MainActor in
                if let answer = NudgeBook.answer(userInfo, action: action), answer.answer == "back",
                   let url = (userInfo["url"] as? String).flatMap(URL.init(string:)) {
                    env.push.route = PushRoute(url: url)
                }
                await env.screenTime.sendNudges()
                completionHandler()
            }
            return
        }
        let route = PushRoute(userInfo: userInfo)
        Task { @MainActor in
            env.push.route = route
            completionHandler()
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var push: PushService
    @EnvironmentObject private var digest: DigestViewModel
    @ObservedObject private var recorder = LectureRecorder.shared
    @State private var tab = Tab.chat
    /// The Health tab's half (`HealthView`): Food for `aide://food` and the meal buttons.
    @AppStorage("healthHalf") private var healthHalf = HealthHalf.body
    /// Things waiting for your OK, on the Team tab's badge.
    @State private var waiting = 0

    /// Team, Study, Health (Body and Food), Screen and Settings (2026-11-29: Screen was Health's third half, Settings a
    /// sheet from a gear in Team's corner). `env.showSettings` still asks for Settings: it switches to the tab. Money
    /// is off (the user doesn't use it; `MoneyView` and its routes are kept, the tab isn't shown).
    enum Tab { case chat, study, health, screen, settings, money }

    var body: some View {
        TabView(selection: $tab) {
            ChatsView(waiting: $waiting)
                .tabItem { Label("Team", systemImage: "person.3") }
                .tag(Tab.chat)
                .badge(waiting)
            StudyView()
                .tabItem { Label("Study", systemImage: "book") }
                .tag(Tab.study)
            HealthView()
                .tabItem { Label("Health", systemImage: "heart.text.square") }
                .tag(Tab.health)
            ScreenTab()
                .tabItem { Label("Screen", systemImage: "hourglass") }
                .tag(Tab.screen)
            SettingsView()
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(Tab.settings)
        }
        // Settings asked for (a link, Siri, onboarding): its tab.
        .onChange(of: env.showSettings) { _, show in
            if show { tab = .settings; env.showSettings = false }
        }
        .onAppear {
            // Not set up yet: Settings first.
            if !settings.isConfigured { tab = .settings }
            #if DEBUG
            // Simulator screenshots: `-previewTab today`, `health`, `food`, `screen`, `study`, `money` or `settings`
            // (Team otherwise).
            if settings.isPreview, let name = UserDefaults.standard.string(forKey: "previewTab") {
                tab = switch name {
                case "health", "food": .health
                case "screen": .screen
                case "study": .study
                case "settings": .settings
                default: .chat
                }
                if name == "today" { env.showToday = true }
                switch name {
                case "food": healthHalf = .food
                case "health": healthHalf = .body
                default: break
                }
            }
            #endif
        }
        // The badge, before the Team tab's strip first loads; the strip and Today keep it current after that.
        .task(id: settings.isConfigured) {
            if settings.isConfigured, let a = try? await env.api.approvals() { waiting = a.waiting }
        }
        // onReceive also sees a route set before this view existed (a tap that launched the app).
        .onReceive(push.$route.compactMap { $0 }) { route in
            push.route = nil
            guard settings.isConfigured else { return }
            let onToday: Bool
            switch route {
            case .today, .digest, .note, .objectives: tab = .chat; onToday = true
            case .health: tab = .health; healthHalf = .body; env.showToday = false; return
            case .food: tab = .health; healthHalf = .food; env.showToday = false; return
            case .meal(let way): tab = .health; healthHalf = .food; env.showToday = false; env.mealLog = way; return
            case .screen: tab = .screen; env.showToday = false; return
            case .money: tab = .chat; env.showToday = false; return // Money is off
            case .study(let link): tab = .study; env.showToday = false; env.studyLink = link; return
            case .record:
                tab = .study; env.showToday = false
                Task { await recorder.start() } // already recording: just the recorder
                return
            case .settings(let page):
                Task {
                    if env.showToday {
                        env.showToday = false
                        try? await Task.sleep(for: .milliseconds(450)) // let Today slide away first
                    }
                    env.settingsPage = page
                    tab = .settings
                }
                return
            case .chats: tab = .chat; env.showToday = false; return
            case .moodle: onToday = false // a sheet over any tab, once Today is out of the way
            default: tab = .chat; onToday = false
            }
            Task {
                if onToday {
                    env.showToday = true
                } else if env.showToday {
                    env.showToday = false
                    try? await Task.sleep(for: .milliseconds(450)) // let Today slide away first
                }
                await env.open(route)
            }
        }
        .sheet(isPresented: $env.showMoodle) {
            NavigationStack {
                MoodleView()
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { env.showMoodle = false } } }
            }
        }
        .sheet(item: $env.newFiles) { NewFilesSheet(ids: $0.ids) }
        .sheet(isPresented: $recorder.showSheet) { RecorderSheet() }
        .sheet(isPresented: $env.showToday) { TodayView(waiting: $waiting) }
        .sheet(isPresented: Binding(get: { digest.isPresented && !env.showToday }, set: { digest.isPresented = $0 })) {
            DigestSheet()
        }
        .stage(item: $env.browser)
    }
}

/// A background refresh while messages wait to be sent (#80): iOS runs it when it sees fit (often within the hour),
/// it sends what it can, and asks again while anything is left.
enum Outbox {
    static var id: String { (Bundle.main.bundleIdentifier ?? "aide") + ".outbox" }

    @MainActor
    static func register(_ env: AppEnvironment) {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: nil) { task in
            let work = Task { @MainActor in
                await env.chat.sendWaiting()
                if env.chat.hasWaiting { schedule() }
                task.setTaskCompleted(success: !env.chat.hasWaiting)
            }
            task.expirationHandler = { work.cancel() }
        }
    }

    static func schedule() {
        let request = BGAppRefreshTaskRequest(identifier: id)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 5 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }
}
