import SwiftUI

/// The Team tab, the app's home (2026-12-09, after Meta's Muse: you open the app and you're in the chat, with no list
/// to choose from first). It's the chat itself: Aide's, or whichever was picked last. ☰ opens the team and the latest
/// chats (`ChatsView`), ✎ a side chat with Aide. At launch the chat you last wrote in carries on if that was in the
/// last three hours (`ChatViewModel.carryOn`); otherwise Aide's home chat, one endless chat, with the day's greeting
/// at its end until you've written today. The router hands each message in Aide's
/// chat to the specialist it's for, so there's rarely a reason to open another agent's chat.
struct HomeView: View {
    @EnvironmentObject private var chat: ChatViewModel
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var env: AppEnvironment
    /// The phone's sidebar (`ContentView`): ☰ slides the app aside for it. Nil: the menu is a sheet (the Mac).
    @Environment(\.openDrawer) private var openDrawer
    /// How far a drag from the left edge has pulled the app aside so far (the sidebar follows the finger).
    @Environment(\.drawerPull) private var drawerPull
    /// Things waiting for your OK: the tab's badge, and a chip in the greeting.
    @Binding var waiting: Int
    @State private var showMenu = false
    @State private var showTeam = false
    /// The team chat, picked in the menu: pushed once the menu is gone.
    @State private var teamAfterMenu = false
    /// Picked with "Open chat" in the team chat; opened once that screen is gone.
    @State private var openAfterTeam: String?
    @State private var started = false

    var body: some View {
        NavigationStack {
            ChatView(home: ChatView.Home(menu: openMenu, waiting: $waiting))
                // From the left edge, as Muse's: the app follows the finger and the sidebar opens past a third of the
                // way or on a flick. Only on the chat itself (a pushed page's own back swipe is left alone).
                .simultaneousGesture(edgeSwipe, including: openDrawer == nil ? .subviews : .all)
                .navigationDestination(isPresented: $showTeam) {
                    TeamChatView { id in openAfterTeam = id; showTeam = false }
                }
        }
        .sheet(isPresented: $showMenu, onDismiss: menuClosed) {
            ChatsView(openTeam: { teamAfterMenu = true; showMenu = false })
        }
        .task(id: settings.isConfigured) { await start() }
        // A chat picked in the menu (or opened by a link while it's up): the menu makes way for it.
        .onChange(of: chat.isChatOpen) { _, open in if open, showMenu { showMenu = false } }
        .onChange(of: env.showTeam, initial: true) { _, show in
            guard show else { return }
            env.showTeam = false
            showMenu = false
            showTeam = true
        }
        .onChange(of: showTeam) { _, shown in
            guard !shown, let id = openAfterTeam else { return }
            openAfterTeam = nil
            Task {
                try? await Task.sleep(for: .milliseconds(450)) // let the team chat slide away first
                await chat.open(id: id)
            }
        }
    }

    private var edgeSwipe: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .onChanged { value in
                guard value.startLocation.x < 30, !showTeam,
                      abs(value.translation.width) > abs(value.translation.height) else { return }
                drawerPull?(max(0, value.translation.width))
            }
            .onEnded { value in
                guard value.startLocation.x < 30, !showTeam else { return }
                if value.translation.width > 40, value.predictedEndTranslation.width > 120 {
                    openMenu()
                    drawerPull?(0)
                } else {
                    withAnimation(.spring(duration: 0.3, bounce: 0.08)) { drawerPull?(0) }
                }
            }
    }

    /// `chat.isChatOpen` is true while the chat is on screen; off while the menu is up, so a pick in it shows.
    private func openMenu() {
        chat.isChatOpen = false
        if let openDrawer { openDrawer() } else { showMenu = true }
    }

    private func menuClosed() {
        chat.isChatOpen = true
        if teamAfterMenu {
            teamAfterMenu = false
            showTeam = true
        }
    }

    /// Which chat the app opens on is decided before anything loads (`ChatViewModel.init`: the one you last wrote in,
    /// if that was in the last three hours, else Aide's home chat, `openHome`).
    private func start() async {
        guard settings.isConfigured, !started else { return }
        started = true
        chat.isChatOpen = true
        #if DEBUG
        // Simulator screenshots with `-previewOpen`: the menu runs them (`ChatsView.openForPreview`).
        if settings.isPreview, UserDefaults.standard.string(forKey: "previewOpen") != nil { showMenu = true; return }
        // On the phone over the cable, `-homeMenu YES` opens the menu (to look at it, with no taps).
        if UserDefaults.standard.bool(forKey: "homeMenu") { openMenu(); return }
        #endif
        // Aide's id on this server, if it isn't the usual one.
        await chat.loadAgents()
        if !chat.carriedOn { await chat.openHome() }
    }
}

/// Opens the phone's sidebar (`ContentView`); nil where there's none.
private struct OpenDrawerKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

/// Moves the app aside by a drag from the left edge, before the sidebar opens; nil where there's none.
private struct DrawerPullKey: EnvironmentKey {
    static let defaultValue: ((CGFloat) -> Void)? = nil
}

extension EnvironmentValues {
    var openDrawer: (() -> Void)? {
        get { self[OpenDrawerKey.self] }
        set { self[OpenDrawerKey.self] = newValue }
    }

    var drawerPull: ((CGFloat) -> Void)? {
        get { self[DrawerPullKey.self] }
        set { self[DrawerPullKey.self] = newValue }
    }
}
