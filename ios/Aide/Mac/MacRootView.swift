import SwiftUI

/// Where something outside the window (the menu bar panel, Peek, a glance) opens it: a tab, or a part of one.
enum MacPlace: String, CaseIterable, Hashable {
    case chat, today, goals, habits, study, health, food, screen, settings, waiting, you

    var tab: AppTab {
        switch self {
        case .chat: .chat
        case .today, .waiting: .today
        case .goals, .habits: .goals
        case .study: .study
        case .health, .food, .screen, .settings, .you: .you
        }
    }

    init(_ tab: AppTab) {
        switch tab {
        case .chat: self = .chat
        case .today: self = .today
        case .goals: self = .goals
        case .study: self = .study
        case .you: self = .you
        }
    }

    var title: String { tab.title }
    var icon: String { tab.icon }

    /// The tabs to jump to from the menu bar panel and Peek (the chat has its own way in there).
    static let shortcuts: [MacPlace] = [.today, .goals, .study, .you]
}

/// Which tab is showing and the sidebar; the menu bar's Go menu, the panel and Peek set them too.
@MainActor
final class MacNavigation: ObservableObject {
    static let shared = MacNavigation()

    /// `-macSection study` at launch opens there (screenshots of each page); the old section names still work. Only
    /// the launch argument: the old sidebar kept its section in the defaults, and the window opens on the chat, as the
    /// phone's.
    @Published var tab: AppTab = {
        UserDefaults.standard.removeObject(forKey: "macSection")
        guard let name = UserDefaults.standard.string(forKey: "macSection") else { return .chat } // the argument
        if let tab = AppTab(rawValue: name) { return tab }
        return MacPlace(rawValue: name)?.tab ?? (name == "objectives" ? .goals : .chat)
    }()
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

    func show(_ tab: AppTab) { go(MacPlace(tab)) }

    func go(_ place: MacPlace) {
        let defaults = UserDefaults.standard
        switch place {
        case .health: defaults.set(YouPart.health.rawValue, forKey: "youPart"); defaults.set(HealthHalf.body.rawValue, forKey: "healthHalf")
        case .food: defaults.set(YouPart.health.rawValue, forKey: "youPart"); defaults.set(HealthHalf.food.rawValue, forKey: "healthHalf")
        case .screen: defaults.set(YouPart.screen.rawValue, forKey: "youPart")
        case .settings: defaults.set(YouPart.settings.rawValue, forKey: "youPart")
        case .habits: AppEnvironment.shared.todayFocus = .habits
        default: break
        }
        tab = place.tab
        if sidebarOver { withAnimation(.snappy(duration: 0.3)) { sidebarOver = false } }
    }
}

/// The Mac's window as the phone's app in a bigger window (#89, 2026-12-14): the same five tabs and pages, Pebble's
/// header on each, and the phone's sidebar (`ChatsView`'s drawer: the tabs, Connectors, side chats, Settings, search
/// and a new chat) beside the page in a wide window, or sliding over it in a narrow one. ☰ (and ⌃⌘S) shows or hides
/// it; while it's hidden the phone's tab capsule sits at the bottom.
struct MacRootView: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var push: PushService
    @EnvironmentObject private var digest: DigestViewModel
    @EnvironmentObject private var chat: ChatViewModel
    @ObservedObject private var nav = MacNavigation.shared
    /// Things waiting for your OK, on Today's badge.
    @State private var waiting = 0
    @AppStorage("youPart") private var you = YouPart.health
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
            case .objectives: nav.go(.goals)
            case .health: nav.go(.health); return
            case .food, .meal: nav.go(.food); return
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
        // Settings asked for (a link, onboarding): its page in You.
        .onChange(of: env.showSettings) { _, asked in
            if asked { nav.go(.settings); env.showSettings = false }
        }
        // Today asked for (the greeting's chips, a link): its tab, or Goals for the habits.
        .onChange(of: env.showToday) { _, asked in
            if asked { nav.go(env.todayFocus == .habits ? .goals : .today); env.showToday = false }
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
                nav.show(picked)
            },
            settings: { nav.go(.settings) }))
            .background(Theme.background)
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
            ForEach(AppTab.allCases, id: \.self) { t in
                if visited.contains(t) {
                    tabPage(t)
                        // The chat keeps its box above the bar itself (`tabRoom`); lists scroll clear of it.
                        .contentMargins(.bottom, t == .chat ? 0 : capsuleRoom, for: .scrollContent)
                        .environment(\.tabActive, nav.tab == t)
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
                    nav.show(picked)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: capsuleRoom)
        // Photos and PDFs dropped on a page with no drop of its own start a chat with Aide carrying them (#78).
        // The chat, Food and a course page take theirs themselves.
        .dropZone(DropSpec(title: "Drop to start a chat with Aide", agent: chat.orchestrator),
                  enabled: settings.isConfigured && !(nav.tab == .you && you == .settings), onDrop: askAide)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private func tabPage(_ t: AppTab) -> some View {
        switch t {
        case .chat: HomeView(waiting: $waiting)
        case .today: TodayView(waiting: $waiting, part: .day)
        case .goals: TodayView(waiting: $waiting, part: .goals)
        case .study: StudyView()
        case .you: YouView(part: $you)
        }
    }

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
