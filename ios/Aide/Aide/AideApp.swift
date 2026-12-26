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
                .environmentObject(env.phoneCalendar)
                .environmentObject(env.chat)
                .environmentObject(env.digest)
                .environmentObject(env.voice)
                .environmentObject(env.dictation)
                .environmentObject(env.push)
                .environmentObject(env.health)
                .environmentObject(env.location)
                .environmentObject(env.screenTime)
                .tint(Theme.accent)
                .overlay(alignment: .top) { PerfOverlay() }
                #if os(iOS)
                // Never smaller than one step under iOS's default text: on the smallest Text Size the chat read at
                // 14 pt; at the default (Large) 16 felt a little big (2026-12-10), so Medium, 15 pt. Larger still grows.
                .dynamicTypeSize(.medium...)
                #endif
                .task {
                    PerfLog.watch("env", env)
                    PerfLog.watch("chat", values: env.chat.changes)
                    PerfLog.watch("digest", env.digest)
                    PerfLog.watch("push", env.push)
                    PerfLog.watch("settings", env.settings)
                    PerfLog.watch("recorder", LectureRecorder.shared)
                    await PerfLog.measure("first refreshAll", always: true) { await env.refreshAll() }
                    // The phone's own calendars (Birthdays, subscribed) for the server: asked once, then sent.
                    env.phoneCalendar.startObserving()
                    await env.phoneCalendar.requestAccessIfNeeded()
                    await env.phoneCalendar.sendIfDue()
                    await LectureRecorder.shared.recover() // a recording the app was ended in the middle of
                    await LectureUploads.shared.flush()
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        Task {
                            await PerfLog.measure("refreshAll") { await env.refreshAll() }
                            await env.phoneCalendar.sendIfDue()
                            await PaymentInbox.flush(env.api)
                            await LectureUploads.shared.flush()
                        }
                    }
                    // Leaving the app: the widgets show what changed in it (check-ins, meals, objectives).
                    if phase == .background {
                        WidgetCenter.shared.reloadAllTimelines()
                        if env.chat.hasWaiting || env.phoneCalendar.hasAccess { Outbox.schedule() }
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
        PerfLog.shared.start() // Settings → Performance: the log from the first frame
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
        // The Watch app (#58): its server and token, and the requests it makes through the phone.
        WatchLink.shared.start(settings: env.settings)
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
            await env.phoneCalendar.sendIfChanged()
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
    @State private var tab = AppTab.chat
    /// iOS 26: the bar's tab under Settings, which has none of its own.
    @State private var barTab = AppTab.chat
    /// Things waiting for your OK, on the Today tab's badge.
    @State private var waiting = 0
    /// Not observed: every change in the chat (a word of a streamed reply, a step) worked out this view again, and
    /// with it every tab, the sidebar and each tab's header (2026-12-14). It's only told what to do here.
    private var chat: ChatViewModel { env.chat }
    /// The sidebar (2026-12-09, after Meta's Muse): ☰ on the chat slides the whole app aside for it.
    @State private var drawer = false
    /// Our tab bar, and whether a page has hidden it.
    @StateObject private var capsule = TabCapsuleState()
    @State private var keyboard = false
    /// The tabs made so far (each the first time it's shown).
    @State private var visited: Set<AppTab> = [.chat]

    /// Chat, Today, Study, Health and Screen (2026-12-09, after Meta's Muse: Chat is the home; Today was a sheet over
    /// Team; since 2026-12-20, #94, Goals is Today's Week, Health's switch holds Body and Food, and Screen is a tab;
    /// Settings is a page from the sidebar's gear, with no tab of its own). `env.showSettings` and `env.showToday` still ask for those: they switch tabs.
    /// Money is off (the user doesn't use it; `MoneyView` and its routes are kept, the tab isn't shown). The tabs are
    /// `AppTab`, shared with the Mac.

    var body: some View {
        let _ = PerfLog.body("ContentView")
        SideDrawer(open: drawer, close: closeDrawer) {
            ChatsView(drawer: drawerItems)
                .environment(\.offscreen, !drawer)
        } main: {
            pages.environment(\.openDrawer, openDrawer)
        }
        // Something picked in the sidebar opened a chat: the app comes back on it.
        .onReceive(chat.$chatOpen.removeDuplicates()) { open in
            if open, drawer { tab = .chat; closeDrawer() }
        }
        // Settings asked for (a link, Siri, onboarding): its page.
        .onChange(of: env.showSettings) { _, asked in
            if asked { tab = .settings; env.showSettings = false }
        }
        // Today asked for (the greeting's chips, a link): its tab (the habits are on its Day).
        .onChange(of: env.showToday) { _, asked in
            if asked { go(.today); env.showToday = false }
        }
        .onAppear {
            // Not set up yet: Settings first.
            if !settings.isConfigured { tab = .settings }
            #if DEBUG
            // Simulator screenshots: `-previewTab today`, `goals` (Today's Week), `health`, `food`, `screen`, `study`
            // or `settings` (the chat otherwise).
            if settings.isPreview, let name = UserDefaults.standard.string(forKey: "previewTab") {
                go(AppTab(rawValue: name) ?? .chat)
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
            case .objectives: go(.goals); return
            case .health: go(.health); return
            case .food: go(.food); return
            case .meal(let way): go(.food); env.mealLog = way; return
            case .screen: tab = .screen; return
            case .money: tab = .chat; return // Money is off
            case .study(let link): tab = .study; env.studyLink = link; return
            case .record:
                tab = .study
                Task { await recorder.start() } // already recording: just the recorder
                return
            case .settings(let page): env.settingsPage = page; tab = .settings; return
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

    /// The tabs: the system's bar on iOS 26, our capsule before it.
    @ViewBuilder private var pages: some View {
        if #available(iOS 26, *) { systemTabs } else { tabs }
    }

    /// iOS 26 (#92, 2026-12-21): the system's tab bar, as Lapis has it. Its Liquid Glass comes with the lens that
    /// follows a finger sliding along the bar, which our capsule only imitated. A TabView keeps each tab once made,
    /// the bar's room is the pages' safe area (the chat's box is a `safeAreaBar`, so `tabRoom` stays 0), and a pushed
    /// chat hides it with `.tabCapsuleHidden()` (`.toolbar(.hidden, for: .tabBar)`). Settings, a page from the
    /// sidebar's gear, is drawn over the tab you were on: as a `Tab` with `.hidden()` it isn't among UIKit's tabs, and
    /// selecting it threw ("Attempt to select tab … that is not in the current tabs"): the app crashed, 2026-12-25.
    @available(iOS 26, *)
    private var systemTabs: some View {
        TabView(selection: tabSelection) {
            ForEach(AppTab.phone, id: \.self) { t in
                Tab(t.title, systemImage: t.icon, value: t) { barPage(t) }
                    .badge(t == .today ? waiting : 0)
            }
        }
        .onChange(of: tab, initial: true) { _, now in
            if now != .settings { barTab = now }
            PerfLog.shared.screen = now.rawValue
        }
        .environment(\.tabCapsule, capsule)
    }

    /// A tab's page, with Settings over it while that's open.
    private func barPage(_ t: AppTab) -> some View {
        let covered = tab == .settings && t == barTab
        return ZStack {
            systemPage(t)
                .opacity(covered ? 0 : 1)
                .allowsHitTesting(!covered)
                .accessibilityHidden(covered)
            if covered { systemPage(.settings) }
        }
    }

    private func systemPage(_ t: AppTab) -> some View {
        page(t)
            .environment(\.tabActive, tab == t)
            // Behind the open sidebar too: Pebble in the header holds still meanwhile.
            .environment(\.offscreen, tab != t || drawer)
    }

    /// The bar's picks (never Settings, which isn't one of its tabs); Chat tapped again while a side chat shows goes
    /// back to the home chat.
    private var tabSelection: Binding<AppTab> {
        Binding(get: { tab == .settings ? barTab : tab }, set: { picked in
            if picked == tab, picked == .chat, !chat.isHome { Task { await chat.openHome() } }
            tab = picked
        })
    }

    /// Before iOS 26: the system's tab bar is hidden for our own capsule (`TabCapsule`); each tab keeps room for it at the bottom
    /// unless a page has the whole screen or the keyboard is up.
    /// The tabs in a plain container, not a TabView (2026-12-09): with the system's bar hidden for our capsule, a
    /// TabView gave each tab the window's own bottom edge, and the chat's box sat under the capsule. A tab is made the
    /// first time it's shown and kept (as a TabView keeps it); `tabActive` tells it when it's shown again, so Today
    /// and Study reload as they did on each appear.
    private var tabs: some View {
        ZStack {
            ForEach(AppTab.phone + [.settings], id: \.self) { t in
                if visited.contains(t) {
                    page(t)
                        // The chat keeps its box above the bar itself (`tabRoom`); lists scroll clear of it.
                        // A tab out of sight keeps its room while the keyboard is up: changing it laid out every
                        // tab made so far, frame by frame, as the keyboard came (a 300 ms freeze, 2026-12-14).
                        .contentMargins(.bottom, t == .chat ? 0 : tab == t ? capsuleRoom : shelfRoom, for: .scrollContent)
                        .environment(\.tabActive, tab == t)
                        // Behind the open sidebar too: Pebble in the header holds still meanwhile.
                        .environment(\.offscreen, tab != t || drawer)
                        .opacity(tab == t ? 1 : 0)
                        .allowsHitTesting(tab == t)
                        .accessibilityHidden(tab != t)
                        .zIndex(tab == t ? 1 : 0)
                }
            }
        }
        .onChange(of: tab, initial: true) { _, now in
            visited.insert(now)
            PerfLog.shared.screen = now.rawValue
        }
        .environment(\.tabRoom, capsuleRoom)
        .overlay(alignment: .bottom) {
            // Animated here alone, not over the tabs: the pages under it needn't move frame by frame.
            ZStack {
                if capsuleRoom > 0 {
                    TabCapsule(tab: tab, waiting: waiting) { picked in
                        if picked == tab, picked == .chat, !chat.isHome { Task { await chat.openHome() } }
                        tab = picked
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: capsuleRoom)
        }
        .environment(\.tabCapsule, capsule)
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in keyboard = true }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in keyboard = false }
    }

    @ViewBuilder private func page(_ t: AppTab) -> some View {
        switch t {
        case .chat: HomeView(waiting: $waiting)
        case .today, .goals, .habits: TodayView(waiting: $waiting) // places on Today: never a tab of their own
        case .study: StudyView()
        case .health, .food: HealthView()
        case .screen: ScreenTab()
        case .settings: SettingsView(asPage: true)
        }
    }

    /// A tab, or a place on one (Goals, Habits, Food) with its half chosen.
    private func go(_ place: AppTab) {
        place.choose()
        tab = place.tab
    }

    private var capsuleRoom: CGFloat { capsule.hidden || keyboard ? 0 : TabCapsule.room }
    /// The room a tab out of sight keeps: the keyboard is the shown tab's.
    private var shelfRoom: CGFloat { capsule.hidden ? 0 : TabCapsule.room }

    private var drawerItems: ChatsView.Drawer {
        ChatsView.Drawer(
            items: AppTab.drawerItems(selected: tab, waiting: waiting) { picked in
                tab = picked
                if picked == .chat { Task { await chat.openHome() } } else { closeDrawer() }
            },
            settings: { tab = .settings; closeDrawer() })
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
                await env.phoneCalendar.sendIfChanged()
                if env.chat.hasWaiting || env.phoneCalendar.hasAccess { schedule() }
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
    @State private var pull = DrawerPull()

    var body: some View {
        GeometryReader { geo in
            let width = min(geo.size.width * 0.84, 360)
            let shift = open ? max(0, width + drag) : min(width, pull.value)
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
                    .environment(\.drawerPull, pull)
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
            .onChange(of: open) { _, isOpen in if isOpen { pull.value = 0 } }
        }
    }
}
