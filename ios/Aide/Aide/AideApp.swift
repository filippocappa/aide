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
                #if os(iOS)
                // Never smaller than one step under iOS's default text: on the smallest Text Size the chat read at
                // 14 pt; at the default (Large) 16 felt a little big (2026-12-10), so Medium, 15 pt. Larger still grows.
                .dynamicTypeSize(.medium...)
                #endif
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
        // A page's title 22 pt bold, as Muse's (2026-12-09), not iOS's 34; the type under it is Muse's sizes too.
        UINavigationBar.appearance().largeTitleTextAttributes = [.font: UIFont.systemFont(ofSize: 22, weight: .bold)]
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
        if let link = PushRoute.webLink(userInfo: userInfo) {
            Task { @MainActor in
                await UIApplication.shared.open(link)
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
    /// Things waiting for your OK, on the Today tab's badge.
    @State private var waiting = 0
    /// The You tab's page.
    @AppStorage("youPart") private var you = YouPart.health
    @EnvironmentObject private var chat: ChatViewModel
    /// The sidebar (2026-12-09, after Meta's Muse): ☰ on the chat slides the whole app aside for it.
    @State private var drawer = false
    /// Our tab bar, and whether a page has hidden it.
    @StateObject private var capsule = TabCapsuleState()
    @State private var keyboard = false
    /// The tabs made so far (each the first time it's shown).
    @State private var visited: Set<Tab> = [.chat]

    /// Chat, Today, Goals, Study and You (2026-12-09, after Meta's Muse: Chat is the home; Today was a sheet over
    /// Team; You holds Health with Body and Food, Screen and Settings, which were tabs of their own).
    /// `env.showSettings` and `env.showToday` still ask for those: they switch tabs. Money is off (the user doesn't use
    /// it; `MoneyView` and its routes are kept, the tab isn't shown).
    enum Tab: CaseIterable { case chat, today, goals, study, you }

    var body: some View {
        SideDrawer(open: drawer, close: closeDrawer) {
            ChatsView(drawer: drawerItems)
        } main: {
            tabs.environment(\.openDrawer, openDrawer)
        }
        // Something picked in the sidebar opened a chat: the app comes back on it.
        .onChange(of: chat.isChatOpen) { _, open in
            if open, drawer { tab = .chat; closeDrawer() }
        }
        // Settings asked for (a link, Siri, onboarding): its page in You.
        .onChange(of: env.showSettings) { _, asked in
            if asked { show(.settings); env.showSettings = false }
        }
        // Today asked for (the greeting's chips, a link): its tab, or Goals for the habits.
        .onChange(of: env.showToday) { _, asked in
            if asked { tab = env.todayFocus == .habits ? .goals : .today; env.showToday = false }
        }
        .onAppear {
            // Not set up yet: Settings first.
            if !settings.isConfigured { show(.settings) }
            #if DEBUG
            // Simulator screenshots: `-previewTab today`, `health`, `food`, `screen`, `study`, `money` or `settings`
            // (Team otherwise).
            if settings.isPreview, let name = UserDefaults.standard.string(forKey: "previewTab") {
                switch name {
                case "health", "food": show(.health)
                case "screen": show(.screen)
                case "settings": show(.settings)
                case "study": tab = .study
                case "today": tab = .today
                case "goals": tab = .goals
                default: tab = .chat
                }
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
            switch route {
            case .today, .digest, .note: tab = .today
            case .objectives: tab = .goals
            case .health: show(.health); healthHalf = .body; return
            case .food: show(.health); healthHalf = .food; return
            case .meal(let way): show(.health); healthHalf = .food; env.mealLog = way; return
            case .screen: show(.screen); return
            case .money: tab = .chat; return // Money is off
            case .study(let link): tab = .study; env.studyLink = link; return
            case .record:
                tab = .study
                Task { await recorder.start() } // already recording: just the recorder
                return
            case .settings(let page): env.settingsPage = page; show(.settings); return
            case .chats: tab = .chat; return
            case .moodle: break // a sheet over any tab
            default: tab = .chat
            }
            Task { await env.open(route) }
        }
        .sheet(isPresented: $env.showMoodle) {
            NavigationStack {
                MoodleView()
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { env.showMoodle = false } } }
            }
        }
        .sheet(item: $env.newFiles) { NewFilesSheet(ids: $0.ids) }
        .sheet(isPresented: $recorder.showSheet) { RecorderSheet() }
        .sheet(isPresented: $digest.isPresented) { DigestSheet() }
        .stage(item: $env.browser)
    }

    /// The system's tab bar is hidden for our own capsule (`TabCapsule`); each tab keeps room for it at the bottom
    /// unless a page has the whole screen or the keyboard is up.
    /// The tabs in a plain container, not a TabView (2026-12-09): with the system's bar hidden for our capsule, a
    /// TabView gave each tab the window's own bottom edge, and the chat's box sat under the capsule. A tab is made the
    /// first time it's shown and kept (as a TabView keeps it); `tabActive` tells it when it's shown again, so Today
    /// and Study reload as they did on each appear.
    private var tabs: some View {
        ZStack {
            ForEach(Tab.allCases, id: \.self) { t in
                if visited.contains(t) {
                    page(t)
                        // The chat keeps its box above the bar itself (`tabRoom`); lists scroll clear of it.
                        .contentMargins(.bottom, t == .chat ? 0 : capsuleRoom, for: .scrollContent)
                        .environment(\.tabActive, tab == t)
                        .opacity(tab == t ? 1 : 0)
                        .allowsHitTesting(tab == t)
                        .accessibilityHidden(tab != t)
                        .zIndex(tab == t ? 1 : 0)
                }
            }
        }
        .onChange(of: tab, initial: true) { _, now in visited.insert(now) }
        .environment(\.tabRoom, capsuleRoom)
        .overlay(alignment: .bottom) {
            if capsuleRoom > 0 {
                TabCapsule(tab: tab, waiting: waiting) { picked in
                    if picked == tab, picked == .chat, !chat.isHome { Task { await chat.openHome() } }
                    tab = picked
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: capsuleRoom)
        .environment(\.tabCapsule, capsule)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in keyboard = true }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboard = false }
    }

    @ViewBuilder private func page(_ t: Tab) -> some View {
        switch t {
        case .chat: HomeView(waiting: $waiting)
        case .today: TodayView(waiting: $waiting, part: .day)
        case .goals: TodayView(waiting: $waiting, part: .goals)
        case .study: StudyView()
        case .you: YouView(part: $you)
        }
    }

    private var capsuleRoom: CGFloat { capsule.hidden || keyboard ? 0 : TabCapsule.room }

    private var drawerItems: ChatsView.Drawer {
        let items: [(Tab, String, String)] = [(.chat, "Chat", "bubble.left"), (.today, "Today", "sun.max"),
                                              (.goals, "Goals", "scope"), (.study, "Study", "book"),
                                              (.you, "You", "person.crop.circle")]
        return ChatsView.Drawer(
            items: items.map { item in
                .init(id: item.1, title: item.1, icon: item.2, selected: tab == item.0) {
                    tab = item.0
                    if item.0 == .chat { Task { await chat.openHome() } } else { closeDrawer() }
                }
            },
            settings: { show(.settings); closeDrawer() })
    }

    private func openDrawer() {
        withAnimation(.spring(duration: 0.38, bounce: 0.12)) { drawer = true }
    }

    private func closeDrawer() {
        withAnimation(.spring(duration: 0.34, bounce: 0.08)) {
            drawer = false
        }
        chat.isChatOpen = true
    }

    private func show(_ part: YouPart) {
        you = part
        tab = .you
    }
}

/// The tabs as Muse has them (2026-12-09): one glass capsule of big, bold icons with no labels, the one showing
/// bright on a soft pill, the others dimmed. Today carries how many things wait for your OK.
private struct TabCapsule: View {
    /// The height kept for it at the bottom of each tab.
    static let room: CGFloat = 62

    let tab: ContentView.Tab
    let waiting: Int
    let pick: (ContentView.Tab) -> Void

    private static let items: [(ContentView.Tab, String, String)] = [
        (.chat, "Chat", "bubble.left.fill"), (.today, "Today", "sun.max.fill"), (.goals, "Goals", "scope"),
        (.study, "Study", "book.fill"), (.you, "You", "person.crop.circle.fill"),
    ]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Self.items, id: \.1) { item in
                let selected = tab == item.0
                Button { pick(item.0) } label: {
                    Image(systemName: item.2)
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                        .overlay(alignment: .topTrailing) {
                            if item.0 == .today, waiting > 0 {
                                Text("\(min(waiting, 99))")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .frame(minWidth: 17, minHeight: 17)
                                    .background(Color.red, in: Capsule())
                                    .offset(x: 10, y: -8)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background {
                            if selected { Capsule().fill(Color.white.opacity(0.1)) }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item.0 == .today && waiting > 0 ? "\(item.1), \(waiting) waiting" : item.1)
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            }
        }
        .padding(5)
        .glass(in: Capsule())
        .padding(.horizontal, 22)
        .padding(.bottom, -6)
        .sensoryFeedback(.selection, trigger: tab)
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

/// The sidebar and the app over it (2026-12-09, after Meta's Muse): ☰ slides the whole app aside, a tap or a drag to
/// the left on it brings it back. The drag lives here, so a finger moving redraws only this, not the tabs or the
/// sidebar (their views are built once by `ContentView`); it's measured on the screen, not on the app as it moves
/// (that fed back into itself and stuttered); and the app has no shadow, which is costly to draw while moving.
private struct SideDrawer<Side: View, Main: View>: View {
    let open: Bool
    let close: () -> Void
    @ViewBuilder let side: Side
    @ViewBuilder let main: Main
    @GestureState private var drag: CGFloat = 0
    /// A drag from the chat's left edge while closed (`HomeView`): the app follows the finger before it opens.
    @State private var pull: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            let width = min(geo.size.width * 0.84, 360)
            let shift = open ? max(0, width + drag) : min(width, pull)
            let shown = Double(shift / width)
            ZStack(alignment: .leading) {
                Theme.background.ignoresSafeArea()
                side
                    .frame(width: width)
                    .opacity(shown)
                    .offset(x: (shift - width) * 0.2)
                    .allowsHitTesting(open)
                    .accessibilityHidden(!open)
                main
                    .mask { RoundedRectangle(cornerRadius: shift > 0 ? 44 : 0, style: .continuous).ignoresSafeArea() }
                    .overlay {
                        RoundedRectangle(cornerRadius: 44, style: .continuous)
                            .strokeBorder(.white.opacity(0.12 * shown), lineWidth: 1)
                            .ignoresSafeArea()
                            .allowsHitTesting(false)
                    }
                    .offset(x: shift)
                    .environment(\.drawerPull) { pull = $0 }
                // Over the app while it's aside: taps and drags close it. Not moved with it, so the drag is steady.
                if open {
                    // Laid out at the right edge, not offset: an offset view is hit where it was laid out.
                    Color.black.opacity(0.0001 + 0.12 * shown)
                        .frame(width: max(0, geo.size.width - shift))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                        .ignoresSafeArea()
                        .onTapGesture(perform: close)
                        .gesture(DragGesture(minimumDistance: 6, coordinateSpace: .global)
                            .updating($drag) { value, state, _ in state = min(0, value.translation.width) }
                            .onEnded { value in
                                if value.predictedEndTranslation.width < -width / 3 { close() }
                            })
                        .accessibilityLabel("Close the sidebar")
                        .accessibilityAddTraits(.isButton)
                }
            }
            .animation(.interactiveSpring(response: 0.3, dampingFraction: 0.86), value: drag)
            .onChange(of: open) { _, isOpen in if isOpen { pull = 0 } }
        }
    }
}
