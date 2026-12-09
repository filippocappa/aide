import SwiftUI

/// The Team tab, the app's home (2026-12-09, after Meta's Muse: you open the app and you're in the chat, with no list
/// to choose from first). It's the chat itself: Aide's, or whichever was picked last. ☰ opens the team and the latest
/// chats (`ChatsView`), ✎ a new chat with Aide. At launch the last chat carries on if it was used in the last
/// three hours; otherwise a new chat with Aide opens on the day's greeting. The router hands each message in Aide's
/// chat to the specialist it's for, so there's rarely a reason to open another agent's chat.
struct HomeView: View {
    @EnvironmentObject private var chat: ChatViewModel
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var env: AppEnvironment
    /// Things waiting for your OK: the tab's badge, and a chip in the greeting.
    @Binding var waiting: Int
    @State private var showMenu = false
    @State private var showTeam = false
    /// The team chat, picked in the menu: pushed once the menu is gone.
    @State private var teamAfterMenu = false
    /// Picked with "Open chat" in the team chat; opened once that screen is gone.
    @State private var openAfterTeam: String?
    @State private var started = false

    /// How long the last chat stays the one the app opens on.
    private static let carryOn: TimeInterval = 3 * 3600

    var body: some View {
        NavigationStack {
            ChatView(home: ChatView.Home(menu: openMenu, waiting: $waiting))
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

    /// `chat.isChatOpen` is true while the chat is on screen; off while the menu is up, so a pick in it shows.
    private func openMenu() {
        chat.isChatOpen = false
        showMenu = true
    }

    private func menuClosed() {
        chat.isChatOpen = true
        if teamAfterMenu {
            teamAfterMenu = false
            showTeam = true
        }
    }

    /// The chat the app opens on: the last one if it's recent, else a new one with Aide. A chat opened meanwhile (a
    /// notification's tap that launched the app) is left as it is.
    private func start() async {
        guard settings.isConfigured, !started else { return }
        started = true
        chat.isChatOpen = true
        #if DEBUG
        // Simulator screenshots with `-previewOpen`: the menu runs them (`ChatsView.openForPreview`).
        if settings.isPreview, UserDefaults.standard.string(forKey: "previewOpen") != nil { showMenu = true; return }
        #endif
        let before = (chat.conversationID, chat.agentID)
        async let agents: Void = chat.loadAgents()
        await chat.loadConversations()
        await agents
        guard (chat.conversationID, chat.agentID) == before, chat.messages.isEmpty else { return }
        if let id = chat.conversationID,
           let used = chat.conversations.first(where: { $0.id == id })?.updatedAt.flatMap(Wire.parse),
           Date().timeIntervalSince(used) < Self.carryOn {
            await chat.open(id: id)
        } else {
            await chat.newChat(with: chat.orchestrator)
        }
    }
}
