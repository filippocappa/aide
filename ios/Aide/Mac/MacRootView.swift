import SwiftUI

/// Which page is showing and the sidebar; the menu bar's Go menu, the panel, Peek and the glance set them too.
@MainActor
final class MacNavigation: ObservableObject {
    static let shared = MacNavigation()

    /// `-macSection study` at launch opens there (screenshots of each page); the old section names still work. Only
    /// the launch argument: the old sidebar kept its section in the defaults, and the window opens on the chat, as the
    /// phone's.
    @Published var tab: AppTab = {
        UserDefaults.standard.removeObject(forKey: "macSection")
        guard let name = UserDefaults.standard.string(forKey: "macSection") else { return .chat } // the argument
        let place = AppTab(rawValue: name) ?? (name == "objectives" ? .goals : .chat)
        place.choose()
        return place.tab
    }() { didSet { PerfLog.shared.screen = tab.rawValue } }
    /// The sidebar beside the page in a wide window (☰, ⌃⌘S), remembered.
    @Published var sidebarShown = UserDefaults.standard.object(forKey: "macSidebarShown") as? Bool ?? true {
        didSet { UserDefaults.standard.set(sidebarShown, forKey: "macSidebarShown") }
    }
    /// In a narrow window the sidebar slides over the page instead, as the phone's; open while it does.
    @Published var sidebarOver = false
    /// Whether the window is wide enough for the sidebar beside the page (`MacRootView` keeps it current).
    var wide = true

    func toggleSidebar() {
        withAnimation(.snappy(duration: 0.3)) {
            if wide { sidebarShown.toggle() } else { sidebarOver.toggle() }
        }
    }

    /// The pages to jump to from the menu bar panel and Peek (the chat has its own way in there).
    static let shortcuts = AppTab.mac.filter { $0 != .chat }

    /// A page, or a place on one (Goals, Habits, Food: #94) with its half chosen.
    func go(_ page: AppTab) {
        page.choose()
        tab = page.tab
        if sidebarOver { withAnimation(.snappy(duration: 0.3)) { sidebarOver = false } }
    }
}

/// The Mac's window as the phone's app in a bigger window (#89, 2026-12-14): the same pages, Pebble's header on each,
/// and the phone's sidebar (`ChatsView`'s drawer: the pages, Connectors, side chats, Settings, search and a new chat)
/// beside the page in a wide window, or sliding over it in a narrow one. The sidebar has the phone's five pages
/// (`AppTab.mac`, #94). ☰ (and ⌃⌘S) shows or hides it; while it's hidden the tab capsule sits at the bottom.
struct MacRootView: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var push: PushService
    @EnvironmentObject private var digest: DigestViewModel
    @EnvironmentObject private var chat: ChatViewModel
    @ObservedObject private var nav = MacNavigation.shared
    /// Another app in front: what moves by itself in the window holds still meanwhile (`offscreen`).
    @Environment(\.controlActiveState) private var activeState
    private var behind: Bool { activeState == .inactive }
    /// Things waiting for your OK, on Today's badge.
    @State private var waiting = 0
    /// The window's size: a Mac sheet comes up at its smallest, so sheets take theirs from the window (`MacSheetSize`).
    @State private var windowSize = CGSize(width: 1180, height: 780)
    /// The tabs made so far (each the first time it's shown, then kept, as on the phone).
    @State private var visited: Set<AppTab> = [.chat]
    /// Our tab bar, and whether a page has hidden it.
    @StateObject private var capsule = TabCapsuleState()

    static let sidebarWidth: CGFloat = 300
    /// Narrower than this, the sidebar slides over the page.
    static let besideFrom: CGFloat = 760

    private var wide: Bool { windowSize.width >= Self.besideFrom }
    private var beside: Bool { wide && nav.sidebarShown }
    private var capsuleRoom: CGFloat { beside || capsule.hidden ? 0 : TabCapsule.room + 10 }

    var body: some View {
        let _ = PerfLog.body("MacRootView")
        ZStack(alignment: .leading) {
            Theme.background.ignoresSafeArea()
            HStack(spacing: 0) {
                if beside {
                    sidebar
                        .frame(width: Self.sidebarWidth)
                        .transition(.move(edge: .leading).combined(with: .opacity))
                    Rectangle().fill(Theme.line).frame(width: 1).ignoresSafeArea()
                }
                page
            }
            if !wide && nav.sidebarOver { overSidebar }
        }
        .environment(\.openDrawer) {
            nav.toggleSidebar()
            chat.isChatOpen = true // the chat stays on screen beside it (`HomeView` turned it off for the phone's)
        }
        .environment(\.macWindowSize, windowSize)
        // Text with no font of its own: the Mac's bigger body (`MacFonts.swift`).
        .font(.body)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            windowSize = size
            nav.wide = size.width >= Self.besideFrom
            if nav.wide { nav.sidebarOver = false }
        }
        // The page's glow runs up under the title; no band of the toolbar's own with a hard edge under it.
        .modifier(SoftTitleBar())
        .overlay { MacCoverLayer(windowSize: windowSize) }
        .overlay(alignment: .top) { PerfOverlay() }
        .toolbar {
            if #available(macOS 26, *) {
                ToolbarItem(placement: .navigation) { MacWindowTitle(server: env.server) }
                    .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(placement: .navigation) { MacWindowTitle(server: env.server) }
            }
        }
        .onAppear {
            if !settings.isConfigured { nav.go(.settings) }
        }
        .task(id: settings.isConfigured) {
            if settings.isConfigured, let a = try? await env.api.approvals() { waiting = a.waiting }
        }
        // A chat picked in the sidebar (or opened by a link, a drop, Peek): the Chat tab shows it.
        .onChange(of: chat.conversationID) { _, id in
            if id != nil, nav.tab != .chat { nav.go(.chat) }
            if nav.sidebarOver { withAnimation(.snappy(duration: 0.3)) { nav.sidebarOver = false } }
        }
        // As on the phone (`ContentView`): links and notifications open their place.
        .onReceive(push.$route.compactMap { $0 }) { route in
            push.route = nil
            guard settings.isConfigured else { return }
            switch route {
            case .today, .digest, .note: nav.go(.today)
            case .objectives: nav.go(.goals); return
            case .health: nav.go(.health); return
            case .food: nav.go(.food); return
            case .meal(let way): nav.go(.food); env.mealLog = way; return
            case .screen: nav.go(.screen); return
            case .money: nav.go(.chat); return // Money is off
            case .study(let link): nav.go(.study); env.studyLink = link; return
            case .record: nav.go(.study); return // recording is the phone's
            case .settings(let page): env.settingsPage = page; nav.go(.settings); return
            case .chats: nav.go(.chat); return
            case .moodle: break // a sheet over any tab
            default: nav.go(.chat)
            }
            Task { await env.open(route) }
        }
        // Settings asked for (a link, onboarding): its page.
        .onChange(of: env.showSettings) { _, asked in
            if asked { nav.go(.settings); env.showSettings = false }
        }
        // Today asked for (the greeting's chips, a link): its tab (the habits are on its Day).
        .onChange(of: env.showToday) { _, asked in
            if asked { nav.go(.today); env.showToday = false }
        }
        .sheet(isPresented: $env.showMoodle) {
            NavigationStack {
                MoodleView()
            }
            .macSheet(windowSize)
        }
        .sheet(item: $env.newFiles) { NewFilesSheet(ids: $0.ids).macSheet(windowSize) }
        .sheet(isPresented: $digest.isPresented) { DigestSheet().macSheet(windowSize) }
        .stage(item: $env.browser, root: true)
    }

    // MARK: The sidebar

    private var sidebar: some View {
        ChatsView(drawer: ChatsView.Drawer(
            items: AppTab.drawerItems(selected: nav.tab, waiting: waiting) { picked in
                if picked == .chat, nav.tab == .chat, !chat.isHome { Task { await chat.openHome() } }
                nav.go(picked)
            },
            settings: { nav.go(.settings) }))
            .background(Theme.background)
            .environment(\.offscreen, behind)
    }

    /// A narrow window: the sidebar over the page, a click beside it closes it.
    private var overSidebar: some View {
        ZStack(alignment: .leading) {
            Color.black.opacity(0.25)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { nav.toggleSidebar() }
                .accessibilityLabel("Close the sidebar")
                .accessibilityAddTraits(.isButton)
            sidebar
                .frame(width: min(Self.sidebarWidth, windowSize.width * 0.84))
                .overlay(alignment: .trailing) { Rectangle().fill(Theme.line).frame(width: 1).ignoresSafeArea() }
                .shadow(color: .black.opacity(0.3), radius: 16)
        }
        .transition(.move(edge: .leading).combined(with: .opacity))
    }

    // MARK: The tabs

    /// The tabs in a plain container, as `ContentView`'s: each made the first time it's shown and kept; `tabActive`
    /// tells it when it's shown again, so Today and Study reload.
    private var page: some View {
        ZStack {
            ForEach(AppTab.mac + [.settings], id: \.self) { t in
                if visited.contains(t) {
                    tabPage(t)
                        // The chat keeps its box above the bar itself (`tabRoom`); lists scroll clear of it.
                        .contentMargins(.bottom, t == .chat ? 0 : capsuleRoom, for: .scrollContent)
                        .environment(\.tabActive, nav.tab == t)
                        .environment(\.offscreen, nav.tab != t || behind)
                        .opacity(nav.tab == t ? 1 : 0)
                        .allowsHitTesting(nav.tab == t)
                        .accessibilityHidden(nav.tab != t)
                        .zIndex(nav.tab == t ? 1 : 0)
                }
            }
        }
        .onChange(of: nav.tab, initial: true) { _, now in visited.insert(now) }
        .environment(\.tabRoom, capsuleRoom)
        .environment(\.tabCapsule, capsule)
        .overlay(alignment: .bottom) {
            if capsuleRoom > 0 {
                TabCapsule(tab: nav.tab, waiting: waiting) { picked in
                    if picked == nav.tab, picked == .chat, !chat.isHome { Task { await chat.openHome() } }
                    nav.go(picked)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: capsuleRoom)
        // Photos and PDFs dropped on a page with no drop of its own start a chat with Aide carrying them (#78).
        // The chat, Food and a course page take theirs themselves.
        .dropZone(DropSpec(title: "Drop to start a chat with Aide", agent: chat.orchestrator),
                  enabled: settings.isConfigured && nav.tab != .settings && !foodShown, onDrop: askAide)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func tabPage(_ t: AppTab) -> some View {
        switch t {
        case .chat: HomeView(waiting: $waiting)
        case .today, .goals, .habits: TodayView(waiting: $waiting) // places on Today: never a page of their own
        case .study: StudyView()
        case .health, .food: HealthView()
        case .screen: MacScreenPage() // this Mac's own time, Lock now and the Locks page
        case .settings: SettingsView(asPage: true)
        }
    }

    @AppStorage("healthHalf") private var healthHalf = HealthHalf.body
    /// Food takes its own drops (a photo logs a meal).
    private var foodShown: Bool { nav.tab == .health && healthHalf == .food }

    private func askAide(_ dropped: Dropped) {
        nav.go(.chat)
        Task {
            await chat.newChat(with: chat.orchestrator)
            chat.composerDrop = dropped
        }
    }
}

/// The window toolbar over the page: no background of its own, and the page fading out softly under it instead of a
/// band with a line at its bottom.
struct SoftTitleBar: ViewModifier {
    func body(content: Content) -> some View {
        // The system's title is gone for good (`MacWindowTitle` has "Aide" and the status); setting the window's
        // `titleVisibility` alone didn't hold, the system "Aide" came back after it (2026-11-21).
        if #available(macOS 26, *) {
            content
                .toolbar(removing: .title)
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
                .scrollEdgeEffectStyle(.soft, for: .top)
        } else if #available(macOS 15, *) {
            content
                .toolbar(removing: .title)
                .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        } else {
            content
        }
    }
}

/// The window's title: the server's status, a coloured line and a word (`ServerStatusLine`), and the offline line.
/// No "Aide" since #89: Pebble's name tag says it under the toolbar, and in a narrow window it ran into the
/// traffic lights.
private struct MacWindowTitle: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var chat: ChatViewModel
    let server: ServerStatus

    var body: some View {
        HStack(spacing: 8) {
            if settings.isConfigured { ServerStatusLine(status: server) }
            if chat.isOffline, let updated = OfflineLine.updated(chat.shownFrom) { // the chats show what was kept (#79)
                Text(updated).font(.caption).foregroundStyle(.secondary)
            }
        }
        .fixedSize()
        .padding(.leading, 4)
    }
}
