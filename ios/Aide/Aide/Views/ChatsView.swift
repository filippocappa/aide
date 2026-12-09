import SwiftUI

/// The team and the chats, behind ☰ on the home page's chat (`HomeView`, 2026-12-09; it was the home page itself):
/// the team's group chat, Aide and each specialist with the last line of its latest chat (tap: carry on with it),
/// then the latest chats of all of them. Long-press an agent for a new chat, past chats, routines, activity or its
/// profile. Anything picked here opens in the home page's chat, and the menu closes (`HomeView` sees
/// `chat.isChatOpen`). Digests, routines' and watches' posts and what's waiting for you are on Today.
struct ChatsView: View {
    @EnvironmentObject private var chat: ChatViewModel
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var digest: DigestViewModel
    @State private var pastChats: Agent?
    @State private var routinesFor: Agent?
    @State private var infoFor: Agent?
    /// Picked in Past chats; run once the sheet is gone, so the push isn't lost in its dismissal.
    @State private var choice: PastChatsSheet.Choice?
    /// An agent's Activity sheet.
    @State private var activity: ActivityScope?
    /// Picked in the Activity sheet; opened once it's gone.
    @State private var openAfterActivity: String?
    /// Picked on an agent's profile; run once the sheet is gone.
    @State private var infoAction: (Agent, AgentInfoSheet.Action)?
    /// A side chat to delete, once asked.
    @State private var doomed: Conversation?
    /// The Connectors page, from the sidebar's More.
    @State private var connectors = false
    /// The team's group chat, which `HomeView` pushes once the menu is gone.
    let openTeam: () -> Void
    /// On the phone (2026-12-09, after Meta's Muse) this is a sidebar the whole app slides aside for, not a sheet: the
    /// tabs on top, Settings, search and a new chat at the bottom. Nil: the sheet (the Mac).
    var drawer: Drawer? = nil

    struct Drawer {
        struct Item: Identifiable {
            let id: String
            let title: String
            let icon: String
            let selected: Bool
            let pick: () -> Void
        }
        let items: [Item]
        let settings: () -> Void
    }

    /// How many of the latest chats the menu lists; the rest are in each agent's Past chats.
    private static let recent = 12

    var body: some View {
        NavigationStack {
            ScrollView {
                if let drawer {
                    sidebar(drawer)
                } else {
                    sheetPage
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .bottom) { if let drawer { bottomBar(drawer) } }
            .sheet(item: $pastChats, onDismiss: runChoice) { agent in
                PastChatsSheet(agent: agent) { choice = $0; pastChats = nil }
            }
            .sheet(item: $routinesFor, onDismiss: runChoice) { agent in
                RoutinesSheet(agent: agent) { choice = $0; routinesFor = nil }
            }
            .sheet(item: $infoFor, onDismiss: runInfoAction) { agent in
                AgentInfoSheet(agent: agent) { infoAction = (agent, $0); infoFor = nil }
            }
            .sheet(item: $activity, onDismiss: afterActivity) { scope in
                ActivitySheet(agent: scope.agent) { id in openAfterActivity = id; activity = nil }
            }
            .confirmationDialog("Delete this chat?", isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } }),
                                titleVisibility: .visible, presenting: doomed) { c in
                Button("Delete", role: .destructive) { Task { await chat.delete(c) } }
            } message: { _ in
                Text("Its messages go from the app and the server. What \(chat.orchestrator.name) remembers stays.")
            }
            .refreshable { await load() }
            .task {
                await load()
                #if DEBUG
                await openForPreview()
                #endif
            }
        }
        .presentationDragIndicator(.visible)
    }

    /// The Mac's menu sheet: the team's group chat, each agent with its latest chat, then the latest chats.
    private var sheetPage: some View {
        VStack(alignment: .leading, spacing: 12) {
            TopBlock("Chats") {
                EmptyView()
            } trailing: {
                EmptyView()
            }
            VStack(spacing: 0) {
                TeamRow(agents: chat.agents, latest: chat.team.last,
                        name: { $0 == "user" ? "You" : chat.agent($0).name }, open: openTeam)
                if chat.agentsLoaded {
                    ForEach(chat.agents) { agent in
                        RowDivider(leading: 72)
                        row(agent)
                    }
                } else {
                    ForEach(0..<4, id: \.self) { _ in RowDivider(leading: 72); AgentRowPlaceholder() }
                }
            }
            .card(padding: 0)
            if !latest.isEmpty {
                heading("Recent")
                VStack(spacing: 0) {
                    ForEach(Array(latest.enumerated()), id: \.element.id) { index, conversation in
                        if index > 0 { RowDivider(leading: 50) }
                        RecentRow(conversation: conversation, agent: chat.agent(conversation.agent)) {
                            Task { await chat.open(conversation) }
                        }
                        .contextMenu { sideChatMenu(conversation) }
                    }
                }
                .card(padding: 0)
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
    }

    /// The phone's sidebar, laid out as Muse's (2026-12-09): Aide's name, the tabs, then the side chats, plain rows
    /// under small headings with a hairline between. No team list: Aide is the one you talk to, and the specialists'
    /// chats are side chats like any other (each with its Pebble).
    private func sidebar(_ drawer: Drawer) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(chat.orchestrator.name)
                .font(.title2.weight(.bold))
                .padding(.horizontal, 10)
                .padding(.top, 14)
                .padding(.bottom, 22)
            section("Tabs")
            items(drawer)
            Divider().overlay(Theme.line).padding(.vertical, 14).padding(.horizontal, 10)
            section("More")
            Button { connectors = true } label: {
                Label("Connectors", systemImage: "powerplug")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.primary)
                    .labelStyle(DrawerLabel())
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(RowPress(radius: 14))
            // A sheet, not a page in the sidebar: Muse's has the whole width.
            .sheet(isPresented: $connectors) { ConnectorsPage() }
            Divider().overlay(Theme.line).padding(.vertical, 14).padding(.horizontal, 10)
            section("Side chats")
            if sideChats.isEmpty {
                Text(loading ? "Loading…" : "Will appear here if you start one")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
            } else {
                ForEach(sideChats) { conversation in
                    SideChatRow(conversation: conversation, agent: chat.agent(conversation.agent)) {
                        Task { await chat.open(conversation) }
                    }
                    .contextMenu { sideChatMenu(conversation) } preview: {
                        SideChatPreview(conversation: conversation, agent: chat.agent(conversation.agent))
                    }
                }
            }
            if !archivedSideChats.isEmpty {
                NavigationLink {
                    ArchivedChatsPage(menu: sideChatMenu)
                } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "archivebox").font(.system(size: 20, weight: .medium)).frame(width: 30)
                        Text("Archived").font(.system(size: 17, weight: .medium))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text("\(archivedSideChats.count)").foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 50)
                    .contentShape(Rectangle())
                }
                .buttonStyle(RowPress(radius: 14))
                .padding(.top, 4)
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 16)
    }

    /// A sidebar heading in small capitals, as Muse's TABS and SIDE CHATS.
    private func section(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.caption.weight(.medium))
            .tracking(0.6)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.bottom, 8)
    }

    private var loading: Bool { settings.isConfigured && !chat.conversationsLoaded }

    private func heading(_ text: String) -> some View {
        Text(text)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
            .padding(.top, 8)
    }

    /// The sidebar's tabs, as Muse lists its own: a row each, the one showing filled in.
    private func items(_ drawer: Drawer) -> some View {
        VStack(spacing: 2) {
            ForEach(drawer.items) { item in
                Button(action: item.pick) {
                    Label(item.title, systemImage: item.icon)
                        .font(.system(size: 17, weight: item.selected ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .labelStyle(DrawerLabel())
                        .padding(.horizontal, 14)
                        .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                        .background(item.selected ? Theme.row : .clear, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(item.selected ? .isSelected : [])
            }
        }
    }

    /// Settings, search and a new chat at the sidebar's foot, as Muse has them: a round button, a search field, a
    /// round button.
    private func bottomBar(_ drawer: Drawer) -> some View {
        HStack(spacing: 10) {
            Button(action: drawer.settings) { DrawerGlyph(name: "gearshape") }
                .buttonStyle(.plain)
                .accessibilityLabel("Settings")
            Button { pastChats = chat.orchestrator } label: {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    Text("Search").foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .font(.body)
                .padding(.horizontal, 16)
                .frame(height: 48)
                .glass(in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Search chats")
            Button { Task { await chat.startChat(with: chat.orchestrator) } } label: { DrawerGlyph(name: "square.and.pencil") }
                .buttonStyle(.plain)
                .accessibilityLabel("New chat")
                .disabled(!settings.isConfigured)
        }
        .padding(.horizontal, 16)
        .padding(.top, 24)
        .padding(.bottom, 8)
        .background {
            LinearGradient(colors: [Theme.background.opacity(0), Theme.background], startPoint: .top, endPoint: .center)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
    }

    /// The latest chats of the whole team, newest first; the one on screen and Aide's home chat (its row is Aide's)
    /// aren't among them.
    private var latest: [Conversation] {
        let chats = chat.conversations.filter { conversation in
            !conversation.isArchived && conversation.routine == nil && conversation.id != chat.conversationID
                && !conversation.isHome && (conversation.id != "main" || conversation.preview != nil)
        }
        return Array(chats.prefix(Self.recent)) // the server lists them newest first
    }

    /// The sidebar's side chats (2026-12-09, as Muse's): only the chats you started with Aide. What the specialists
    /// write on their own is in the home chat now; a course's chat lives on its Study page.
    private var sideChats: [Conversation] {
        let mine = chat.conversations.filter { conversation in
            (conversation.agent ?? chat.orchestrator.id) == chat.orchestrator.id && conversation.course == nil
                && !conversation.isArchived && conversation.routine == nil && !conversation.isHome
                && conversation.id != chat.conversationID && (conversation.id != "main" || conversation.preview != nil)
        }
        // Pinned ones first, the rest newest first (as the server lists them); picked before the cut, or the team's
        // chats would crowd them out.
        return Array((mine.filter(\.isPinned) + mine.filter { !$0.isPinned }).prefix(Self.recent))
    }

    /// Aide's archived side chats, for the Archived page at the end of the list.
    private var archivedSideChats: [Conversation] {
        chat.archivedChats(with: chat.orchestrator).filter { $0.course == nil && !$0.isHome }
    }

    /// A side chat's long press, as Muse's: pin, archive, delete (asked first).
    @ViewBuilder private func sideChatMenu(_ c: Conversation) -> some View {
        Button(c.isPinned ? "Unpin" : "Pin", systemImage: c.isPinned ? "pin.slash" : "pin") {
            Task { await chat.setPinned(c, !c.isPinned) }
        }
        Button(c.isArchived ? "Unarchive" : "Archive", systemImage: c.isArchived ? "tray.and.arrow.up" : "archivebox") {
            Task { await chat.setArchived(c, !c.isArchived) }
        }
        Button("Delete…", systemImage: "trash", role: .destructive) { doomed = c }
    }

    private func mood(_ agent: Agent) -> String {
        !settings.isConfigured ? "sleeping" : chat.working(for: agent) != nil ? "thinking" : "awake"
    }

    private func row(_ agent: Agent) -> some View {
        // Aide's row is its home chat, where tapping it goes (`talk(to:)`).
        let chats = chat.chats(with: agent)
        let latest = agent.orchestrator ? chats.first(where: \.isHome) ?? chats.first : chats.first
        return AgentRow(agent: agent, latest: latest, working: chat.working(for: agent),
                 mood: mood(agent), loading: loading) {
            Task { await chat.talk(to: agent) }
        }
        .disabled(!settings.isConfigured)
        .contextMenu { menu(agent) }
    }

    @ViewBuilder private func menu(_ agent: Agent) -> some View {
        Button("New chat", systemImage: "square.and.pencil") { Task { await chat.startChat(with: agent) } }
        Button("Past chats", systemImage: "clock") { pastChats = agent }
        Button("Routines", systemImage: "alarm") { routinesFor = agent }
        Button("Activity", systemImage: "list.bullet.rectangle") { activity = .agent(agent) }
        Button("About \(agent.name)", systemImage: "info.circle") { infoFor = agent }
    }

    /// A button on an agent's profile, once the sheet is gone.
    private func runInfoAction() {
        guard let (agent, action) = infoAction else { return }
        infoAction = nil
        switch action {
        case .newChat: Task { await chat.startChat(with: agent) }
        case .starter(let text): Task { await chat.startChat(with: agent); await chat.send(text) }
        case .pastChats: pastChats = agent
        case .routines: routinesFor = agent
        case .activity: activity = .agent(agent)
        case .quiz, .quizByVoice, .practiceExam: break // only in a chat
        }
    }

    private func load() async {
        async let agents: Void = chat.loadAgents()
        async let team: Void = chat.loadTeam()
        async let routines: Void = chat.loadRoutines()
        await chat.loadConversations()
        await agents
        await team
        await routines
    }

    /// A line tapped in the Activity sheet: its chat. "team" is the team chat, "main" the old shared chat, which the
    /// app shows as Aide's latest.
    private func afterActivity() {
        guard let id = openAfterActivity else { return }
        openAfterActivity = nil
        switch id {
        case "team": openTeam()
        case "main": Task { await chat.talk(to: chat.orchestrator) }
        default: Task { await chat.open(id: id) }
        }
    }

    #if DEBUG
    /// Simulator screenshots: `-previewOpen team` opens the Team chat, `-previewOpen coach` Coach's latest chat,
    /// `-previewOpen digest` the latest briefing, `-previewOpen routines:coach` Coach's routines, `-previewOpen past:coach` its past chats, `-previewOpen new:coach` a blank one (nothing is sent until you write), `-previewOpen files:f_1,f_2` a Moodle
    /// notification's files.
    private func openForPreview() async {
        // On the phone, launched over the cable with `-voiceTest YES`: a voice chat with Aide, to try voice from the Mac.
        if UserDefaults.standard.bool(forKey: "voiceTest") {
            await chat.newChat(with: chat.orchestrator)
            await env.voice.toggle()
            return
        }
        guard settings.isPreview, let target = UserDefaults.standard.string(forKey: "previewOpen") else { return }
        if target == "team" { openTeam(); return }
        if target == "digest" { await digest.loadLatest(); digest.showLatest(); return }
        if target.hasPrefix("errand:"), let id = Int(target.dropFirst(7)) { env.browser = .errand(id, title: "Errand"); return }
        if target.hasPrefix("chat:") { await chat.open(id: String(target.dropFirst(5))); return }
        if target.hasPrefix("files:") { env.newFiles = NewFiles(ids: target.dropFirst(6).split(separator: ",").map(String.init)); return }
        if target.hasPrefix("info:") { infoFor = chat.agent(String(target.dropFirst(5))); return }
        if target.hasPrefix("routines:") { await chat.loadRoutines(); routinesFor = chat.agent(String(target.dropFirst(9))); return }
        if target.hasPrefix("past:") { await chat.loadConversations(); pastChats = chat.agent(String(target.dropFirst(5))); return }
        if target.hasPrefix("new:") { await chat.newChat(with: chat.agent(String(target.dropFirst(4)))); return }
        if target == "voice" { await chat.newChat(with: chat.orchestrator); await env.voice.toggle(); return }
        await chat.talk(to: chat.agent(target))
    }
    #endif

    private func runChoice() {
        guard let picked = choice else { return }
        choice = nil
        Task { await chat.run(picked) }
    }
}

/// A sidebar row's icon and title, the icons in one column.
private struct DrawerLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 14) {
            configuration.icon.font(.system(size: 22, weight: .medium)).frame(width: 30)
            configuration.title
        }
    }
}

/// A round glass button at the sidebar's foot.
private struct DrawerGlyph: View {
    let name: String

    var body: some View {
        Image(systemName: name)
            .font(.system(size: 18, weight: .medium))
            .foregroundStyle(.primary)
            .frame(width: 48, height: 48)
            .glass(in: Circle())
    }
}

/// The name, when, and the last line of an agent's latest chat (what it does, before you've talked; what it's doing
/// while it answers in a chat you left).
private struct AgentText: View {
    let agent: Agent
    let latest: Conversation?
    var working: String?
    var loading = false
    var lines = 2

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(agent.name).font(.headline).foregroundStyle(.primary)
                Spacer(minLength: 4)
                if let date = latest?.updatedAt.flatMap(Wire.parse) {
                    Text(ConversationRow.when(date)).font(.caption).foregroundStyle(.tertiary)
                }
            }
            if loading {
                VStack(alignment: .leading, spacing: 7) {
                    SkeletonBar(height: 11)
                    if lines > 1 { SkeletonBar(width: 150, height: 11) }
                }
                .padding(.vertical, 3)
                .shimmering()
            } else {
                Text(working.map { AttributedString($0) } ?? preview.markdown)
                    .font(.subheadline)
                    .foregroundStyle(working == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(agent.tint))
                    .lineLimit(lines, reservesSpace: lines > 1)
                    .multilineTextAlignment(.leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var preview: String {
        if let preview = latest?.preview, !preview.isEmpty { return preview }
        return agent.role.isEmpty ? "Say hi" : agent.role
    }
}

/// One specialist, a row in the team's card.
private struct AgentRow: View {
    let agent: Agent
    let latest: Conversation?
    var working: String?
    let mood: String
    var loading = false
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(alignment: .top, spacing: 12) {
                LivePebble(mood: mood, size: 44, figure: agent.figure)
                    .foregroundStyle(agent.tint)
                    .allowsHitTesting(false)
                AgentText(agent: agent, latest: latest, working: working, loading: loading)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPress())
        .accessibilityElement(children: .combine)
        .accessibilityHint(latest == nil ? "Starts a chat" : "Opens your latest chat")
    }
}

/// A specialist's row while the team is on its way: the same size, grey shapes for the figure and the words.
private struct AgentRowPlaceholder: View {
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Circle().fill(Color.secondary.opacity(0.16)).frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 8) {
                SkeletonBar(width: 80, height: 14)
                SkeletonBar(height: 11)
                SkeletonBar(width: 150, height: 11)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .shimmering()
        .accessibilityHidden(true)
    }
}

/// A side chat in the sidebar: a plain row, its agent's Pebble, the title and when.
private struct SideChatRow: View {
    let conversation: Conversation
    let agent: Agent
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 14) {
                PebbleMark(size: 22, figure: agent.figure)
                    .foregroundStyle(agent.tint)
                    .frame(width: 30)
                Text(conversation.title ?? conversation.preview ?? "New chat")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if conversation.isPinned {
                    Image(systemName: "pin.fill")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .accessibilityLabel("Pinned")
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPress(radius: 14))
        // A long press lifts the row rounded, as the press shows it, not as a square.
        #if os(iOS)
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 14, style: .continuous))
        #endif
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(conversation.title ?? "New chat"), with \(agent.name)")
    }
}

/// A side chat lifted by a long press: the row on a rounded card (the row itself has no background to lift).
private struct SideChatPreview: View {
    let conversation: Conversation
    let agent: Agent

    var body: some View {
        HStack(spacing: 14) {
            PebbleMark(size: 22, figure: agent.figure).foregroundStyle(agent.tint).frame(width: 30)
            Text(conversation.title ?? conversation.preview ?? "New chat")
                .font(.system(size: 17, weight: .medium))
                .lineLimit(1)
        }
        .padding(.horizontal, 16)
        .frame(width: 300, height: 52, alignment: .leading)
        .background(Theme.row)
    }
}

/// A sidebar page's top: a round back button and the title, as Muse's pages inside its sidebar.
private struct SidebarPageTitle: View {
    let title: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack(spacing: 12) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .glass(in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Back")
            Text(title).font(.title2.weight(.bold))
        }
        .padding(.top, 6)
        .padding(.bottom, 10)
    }
}

/// What the team can reach (2026-12-09: out of each agent's Identity, where the list made it long), laid out as Muse's
/// Connectors: the accounts first, each with its app's icon and a line on what the team does with it, then the rest in
/// cards by kind, the tools that are Aide's own last; each row with the Pebbles of the agents that use it. A sheet, so
/// it has the whole width.
struct ConnectorsPage: View {
    @EnvironmentObject private var chat: ChatViewModel
    @Environment(\.dismiss) private var dismiss

    fileprivate struct Reach: Identifiable {
        let id: String
        let name: String
        var agents: [Agent]
        var readOnly: Bool
    }

    /// The accounts, then the groups; anything else is Aide's own.
    private static let accounts = ["mail", "calendar", "reminders", "health"]
    private static let groups: [(String, [String])] = [
        ("Getting around", ["maps", "transit", "weather"]),
        ("The web", ["web", "browser", "youtube"]),
        ("University", ["university", "study"]),
    ]

    private var reaches: [Reach] {
        var found: [Reach] = []
        for agent in chat.agents {
            for c in agent.connectors {
                if let i = found.firstIndex(where: { $0.id == c.id }) {
                    found[i].agents.append(agent)
                    found[i].readOnly = found[i].readOnly && c.readOnly
                } else {
                    found.append(Reach(id: c.id, name: c.name, agents: [agent], readOnly: c.readOnly))
                }
            }
        }
        return found
    }

    var body: some View {
        let all = reaches
        let grouped = Set(Self.accounts + Self.groups.flatMap(\.1))
        let accounts = Self.accounts.compactMap { id in all.first { $0.id == id } }
        let own = all.filter { !grouped.contains($0.id) }
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Connectors")
                    .font(.largeTitle.weight(.bold))
                    .padding(.top, 4)
                Text("What the team can reach. Anything that sends, changes or deletes waits for your OK.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                if !accounts.isEmpty {
                    heading("Accounts")
                    card(accounts) { AccountRow(reach: $0) }
                }
                ForEach(Self.groups, id: \.0) { group in
                    let rows = group.1.compactMap { id in all.first { $0.id == id } }
                    if !rows.isEmpty {
                        heading(group.0)
                        card(rows) { ReachRow(reach: $0) }
                    }
                }
                if !own.isEmpty {
                    heading("Built into \(chat.orchestrator.name)")
                    card(own) { ReachRow(reach: $0) }
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 30)
            .pageColumn()
        }
        // The list scrolls on under the close button, faded out as the other pages' tops.
        .topBar {
            HStack {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .glass(in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 6)
        }
        .background(Theme.background)
    }

    private func heading(_ text: String) -> some View {
        Text(text)
            .font(.headline)
            .padding(.leading, 12)
            .padding(.top, 26)
            .padding(.bottom, 10)
            .accessibilityAddTraits(.isHeader)
    }

    private func card<Row: View>(_ rows: [Reach], @ViewBuilder row: @escaping (Reach) -> Row) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, reach in
                if index > 0 { Divider().overlay(Theme.line).padding(.leading, 16) }
                row(reach)
            }
        }
        .background(Theme.row, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

/// An account as Muse's featured rows: the name, what the team does with it, the app's icon big on the right.
private struct AccountRow: View {
    let reach: ConnectorsPage.Reach

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(reach.name).font(.body.weight(.medium))
                Text(ConnectorLogo.about(reach.id, readOnly: reach.readOnly))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ConnectorPebbles(agents: reach.agents).padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            ConnectorLogo(id: reach.id, size: 62)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .accessibilityElement(children: .combine)
    }
}

/// A connector as Muse's list rows: the icon, the name, who uses it on the right.
private struct ReachRow: View {
    let reach: ConnectorsPage.Reach

    var body: some View {
        HStack(spacing: 14) {
            ConnectorLogo(id: reach.id, size: 34)
            VStack(alignment: .leading, spacing: 1) {
                Text(reach.name)
                if reach.readOnly {
                    Text("Read only").font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            ConnectorPebbles(agents: reach.agents)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 58)
        .accessibilityElement(children: .combine)
    }
}

/// The agents that use a connector, as their Pebbles.
private struct ConnectorPebbles: View {
    let agents: [Agent]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(agents) { AgentMark(agent: $0, size: 20) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Used by " + ListFormatter.localizedString(byJoining: agents.map(\.name)))
    }
}

/// Aide's archived side chats, inside the sidebar as Muse's Archived page: a back button, the title, plain rows; a
/// long press to unarchive or delete; a tap opens one (a new message brings it back).
private struct ArchivedChatsPage<Menu: View>: View {
    @EnvironmentObject private var chat: ChatViewModel
    @ViewBuilder let menu: (Conversation) -> Menu

    private var archived: [Conversation] {
        chat.archivedChats(with: chat.orchestrator).filter { $0.course == nil && !$0.isHome }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                SidebarPageTitle(title: "Archived")
                Text("Side chats untouched for two weeks move here, or ones you archive. A new message brings one back.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .padding(.bottom, 14)
                if archived.isEmpty {
                    Text("Nothing archived.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
                ForEach(archived) { conversation in
                    SideChatRow(conversation: conversation, agent: chat.agent(conversation.agent)) {
                        Task { await chat.open(conversation) }
                    }
                    .contextMenu { menu(conversation) } preview: {
                        SideChatPreview(conversation: conversation, agent: chat.agent(conversation.agent))
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 16)
        }
        .toolbar(.hidden, for: .navigationBar)
        .background(Theme.background)
    }
}

/// One of the latest chats in the menu: whose it is (Pebble in its colour), its title and when.
private struct RecentRow: View {
    let conversation: Conversation
    let agent: Agent
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                PebbleMark(size: 22, figure: agent.figure)
                    .foregroundStyle(agent.tint)
                    .frame(width: 26)
                Text(conversation.title ?? conversation.preview ?? "New chat")
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let date = conversation.updatedAt.flatMap(Wire.parse) {
                    Text(ConversationRow.when(date)).font(.caption).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPress())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(conversation.title ?? "New chat"), with \(agent.name)")
    }
}

/// The way into the team's group chat, the first row: everyone stacked, with the latest message.
private struct TeamRow: View {
    let agents: [Agent]
    let latest: TeamMessage?
    let name: (String) -> String
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(alignment: .top, spacing: 12) {
                HStack(spacing: -14) {
                    ForEach(agents) { agent in
                        PebbleMark(size: 22, figure: agent.figure).foregroundStyle(agent.tint)
                    }
                }
                .frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Team chat").font(.headline).foregroundStyle(.primary)
                        Spacer(minLength: 4)
                        if let date = latest?.ts.flatMap(Wire.parse) {
                            Text(ConversationRow.when(date)).font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                    Text(latest.map { "\(name($0.from)): \($0.text)" } ?? "Talk to all of them at once")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2, reservesSpace: true)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPress())
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the team chat")
    }
}

/// One agent's chats by when they were last used (Pinned, Today, This week, Earlier), the Archive folded at the end
/// (#81), New chat in the corner. Swipe right to pin, left to archive or delete (asked first); on the Mac the same from
/// a right-click. Search looks through the titles and every message, archived chats too, on the server.
struct PastChatsSheet: View {
    enum Choice { case new(Agent), open(Conversation), openID(String) }

    @EnvironmentObject private var chat: ChatViewModel
    let agent: Agent
    let choose: (Choice) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var results: [Conversation]?
    @State private var searchError: String?
    @State private var showArchive = false
    @State private var doomed: Conversation?

    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    struct Group { let title: String; let chats: [Conversation] }

    /// Pinned first, then by the day each was last used.
    static func groups(_ chats: [Conversation], now: Date = Date(), calendar: Calendar = .current) -> [Group] {
        let week = calendar.date(byAdding: .day, value: -6, to: calendar.startOfDay(for: now)) ?? now
        var pinned: [Conversation] = [], today: [Conversation] = [], thisWeek: [Conversation] = [], earlier: [Conversation] = []
        for c in chats {
            let used = c.updatedAt.flatMap(Wire.parse)
            if c.isPinned { pinned.append(c) }
            else if let used, calendar.isDate(used, inSameDayAs: now) { today.append(c) }
            else if let used, used >= week { thisWeek.append(c) }
            else { earlier.append(c) }
        }
        return [Group(title: "Pinned", chats: pinned), Group(title: "Today", chats: today),
                Group(title: "This week", chats: thisWeek), Group(title: "Earlier", chats: earlier)]
            .filter { !$0.chats.isEmpty }
    }

    var body: some View {
        NavigationStack {
            List {
                if searching {
                    found
                } else {
                    let chats = chat.chats(with: agent)
                    let archived = chat.archivedChats(with: agent)
                    if chats.isEmpty {
                        Text(archived.isEmpty ? "No chats with \(agent.name) yet." : "Every chat with \(agent.name) is in the Archive.")
                            .foregroundStyle(.secondary)
                            .listRowBackground(Theme.row)
                    }
                    ForEach(Self.groups(chats), id: \.title) { group in
                        Section(group.title) {
                            ForEach(group.chats) { c in row(c) }
                        }
                    }
                    if !archived.isEmpty {
                        Section {
                            Button {
                                withAnimation(.easeInOut(duration: 0.25)) { showArchive.toggle() }
                            } label: {
                                HStack {
                                    Label("Archive", systemImage: "archivebox")
                                    Spacer()
                                    Text("\(archived.count)").foregroundStyle(.secondary)
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                        .rotationEffect(.degrees(showArchive ? 90 : 0))
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(Theme.row)
                            .accessibilityHint(showArchive ? "Hides the archived chats" : "Shows the archived chats")
                            if showArchive { ForEach(archived) { c in row(c) } }
                        } footer: {
                            Text("Chats untouched for two weeks move here. A new message brings one back.")
                        }
                    }
                }
            }
            .confirmationDialog("Delete this chat?", isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } }),
                                titleVisibility: .visible, presenting: doomed) { c in
                Button("Delete", role: .destructive) { Task { await chat.delete(c) } }
            } message: { _ in
                Text("Its messages go from the app and the server. What \(agent.name) remembers stays.")
            }
            .listSectionSpacing(.compact)
            .contentMargins(.top, 4, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .background(Theme.grouped)
            #if os(iOS)
            .navigationTitle(agent.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("New chat", systemImage: "square.and.pencil") { choose(.new(agent)) }
                        .tint(agent.tint)
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Search chats with \(agent.name)")
            #else
            // A Mac sheet shows no title, toolbar or search drawer: the title sits by the close button, and the search
            // and New chat in a row of their own, in the middle.
            .macSheetTitle(agent.name)
            .safeAreaInset(edge: .top, spacing: 0) { macSearchRow }
            #endif
            .task(id: query) { await search() }
            #if DEBUG
            .onAppear { if let words = UserDefaults.standard.string(forKey: "previewSearch") { query = words } }
            #endif
        }
        .presentationDetents([.large])
        .presentationBackground(Theme.grouped)
    }

    #if os(macOS)
    private var macSearchRow: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search chats with \(agent.name)", text: $query)
                    .textFieldStyle(.plain)
                if searching {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(Theme.chip, in: Capsule())
            Button { choose(.new(agent)) } label: {
                Label("New chat", systemImage: "square.and.pencil")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14)
                    .frame(height: 34)
                    .foregroundStyle(agent.orchestrator ? Theme.onAccent : .white)
                    .background(agent.tint, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: 560)
        .padding(.horizontal, 20)
        .padding(.top, 4)
        .padding(.bottom, 8)
    }
    #endif

    @ViewBuilder private var found: some View {
        if let error = searchError {
            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                .listRowBackground(Theme.row)
        } else if let results {
            if results.isEmpty {
                Text("No chats with \(agent.name) mention that.").foregroundStyle(.secondary)
                    .listRowBackground(Theme.row)
            }
            ForEach(results) { c in row(c) }
        } else {
            HStack { Spacer(); ProgressView(); Spacer() }.listRowBackground(Color.clear)
        }
    }

    private func row(_ c: Conversation) -> some View {
        Button { choose(.open(c)) } label: { ConversationRow(conversation: c, highlight: searching ? query : nil) }
            .listRowBackground(Theme.row)
            .swipeActions(edge: .leading) {
                if c.id != "main" {
                    Button(c.isPinned ? "Unpin" : "Pin", systemImage: c.isPinned ? "pin.slash" : "pin") {
                        Task { await chat.setPinned(c, !c.isPinned) }
                    }
                    .tint(.orange)
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button("Delete", systemImage: "trash") { doomed = c }
                    .tint(.red)
                if c.id != "main" {
                    Button(c.isArchived ? "Unarchive" : "Archive", systemImage: c.isArchived ? "tray.and.arrow.up" : "archivebox") {
                        Task { await chat.setArchived(c, !c.isArchived) }
                    }
                    .tint(.indigo)
                }
            }
            .contextMenu {
                if c.id != "main" {
                    Button(c.isPinned ? "Unpin" : "Pin", systemImage: c.isPinned ? "pin.slash" : "pin") {
                        Task { await chat.setPinned(c, !c.isPinned) }
                    }
                    Button(c.isArchived ? "Unarchive" : "Archive", systemImage: c.isArchived ? "tray.and.arrow.up" : "archivebox") {
                        Task { await chat.setArchived(c, !c.isArchived) }
                    }
                }
                Button("Delete…", systemImage: "trash", role: .destructive) { doomed = c }
            }
    }

    /// A moment after the typing stops, so each letter doesn't ask the server.
    private func search() async {
        let words = query.trimmingCharacters(in: .whitespaces)
        results = nil
        searchError = nil
        guard !words.isEmpty else { return }
        try? await Task.sleep(for: .milliseconds(300))
        guard !Task.isCancelled else { return }
        do {
            let found = try await chat.search(words, with: agent)
            if !Task.isCancelled { results = found }
        } catch {
            if !Task.isCancelled { searchError = error.localizedDescription }
        }
    }
}

extension ChatViewModel {
    func run(_ choice: PastChatsSheet.Choice) async {
        switch choice {
        case .new(let agent): await startChat(with: agent)
        case .open(let conversation): await open(conversation)
        case .openID(let id): await open(id: id)
        }
    }
}

/// One chat: the title, when it was last used, and a preview (in search results, the line that matched).
struct ConversationRow: View {
    let conversation: Conversation
    /// In search results: the words looked for, shown in bold in the line that matched.
    var highlight: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                if conversation.routine != nil {
                    Image(systemName: "alarm").font(.caption).foregroundStyle(.secondary)
                        .accessibilityLabel("Routine")
                }
                Text(conversation.title ?? "New chat")
                    .font(.body.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
                Spacer(minLength: 8)
                if let date = conversation.updatedAt.flatMap(Wire.parse) {
                    Text(Self.when(date)).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let match = conversation.match, let highlight {
                Text(Self.bold(highlight, in: match)).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            } else if let preview = conversation.preview, !preview.isEmpty {
                Text(preview.markdown).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.vertical, 3)
        .multilineTextAlignment(.leading) // a Mac button centres its label's lines
        .accessibilityElement(children: .combine)
    }

    /// `text` with each place it has `words` (any case) in bold and full colour.
    static func bold(_ words: String, in text: String) -> AttributedString {
        var out = AttributedString(text)
        var from = out.startIndex
        while let hit = out[from...].range(of: words, options: [.caseInsensitive, .diacriticInsensitive]) {
            out[hit].inlinePresentationIntent = .stronglyEmphasized
            out[hit].foregroundColor = .primary
            from = hit.upperBound
        }
        return out
    }

    /// 14:05 today, "Yesterday", the weekday this week, else the date.
    static func when(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        if let days = calendar.dateComponents([.day], from: date, to: now).day, days < 7 {
            return date.formatted(.dateTime.weekday(.wide))
        }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }
}

/// Text written in a word at a time, the first time it's shown (`reveal`); laid out in full from the start,
/// so nothing below it moves. Reduce Motion shows it at once.
private struct RevealText: View {
    let text: AttributedString
    let reveal: Bool
    let done: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var start: Date?
    @State private var finished = false

    /// Quick: 25 ms a word, and never more than 0.8 s for the whole note.
    private var perWord: Double { min(0.025, 0.8 / Double(max(1, stops.count))) }

    /// Where each word ends, as character offsets.
    private var stops: [Int] {
        let chars = Array(String(text.characters))
        return chars.indices.filter { $0 == chars.count - 1 || (chars[$0] != " " && chars[$0 + 1] == " ") }.map { $0 + 1 }
    }

    var body: some View {
        if let start, !finished {
            TimelineView(.animation) { context in
                Text(shown(Int(context.date.timeIntervalSince(start) / perWord) + 1))
            }
            .task {
                try? await Task.sleep(for: .seconds(Double(stops.count) * perWord))
                finished = true
            }
        } else {
            Text(text)
                .onAppear {
                    guard reveal, start == nil else { return }
                    done()
                    if !reduceMotion { start = Date() }
                }
        }
    }

    /// The first `words` words, the rest there but clear.
    private func shown(_ words: Int) -> AttributedString {
        let stops = stops
        guard words < stops.count else { return text }
        var out = text
        let from = out.characters.index(out.startIndex, offsetBy: stops[max(0, words - 1)])
        out[from..<out.endIndex].foregroundColor = .clear
        return out
    }
}

/// The top of the Team tab: the time of day with Settings' gear in the corner, the latest briefing's note in full
/// (tap: its Details), and chips for how many habits are done today and what's waiting for your OK; each chip opens
/// Today there.
struct Greeting: View {
    @EnvironmentObject private var env: AppEnvironment
    @EnvironmentObject private var chat: ChatViewModel
    @EnvironmentObject private var digest: DigestViewModel
    @Environment(\.scenePhase) private var scenePhase
    @Binding var waiting: Int
    @State private var habits: [Habit]?

    var body: some View {
        TimelineView(.everyMinute) { context in
            TopBlock(Self.title(at: context.date),
                     overline: context.date.formatted(.dateTime.weekday(.wide).day().month(.wide)),
                     overlineAccessory: statusLine) {
                briefing
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Chip(title: habitsLine, systemImage: "checkmark.circle.fill", iconColor: .green) { open(.habits) }
                        if waiting > 0 {
                            Chip(title: "\(waiting) waiting", systemImage: "tray.full.fill", style: .prominent) { open(.top) }
                        }
                    }
                    .padding(.horizontal, 20)
                }
                .padding(.horizontal, -20)
                .padding(.top, 2)
            } trailing: {
                EmptyView()
            }
        }
        .task { await load() }
        .onChange(of: env.showToday) { _, shown in if !shown { Task { await load() } } } // ticked something there
        .onChange(of: scenePhase) { _, phase in if phase == .active { Task { await load() } } }
    }

    @ViewBuilder private var briefing: some View {
        if let latest = digest.latest {
            Button { digest.showLatest() } label: {
                RevealText(text: latest.greeting.markdown, reveal: digest.isNew(latest)) { digest.markSeen(latest) }
                    .id(latest.greeting)
                    .transition(.opacity)
                    .font(.body)
                    .lineSpacing(2)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(CardPress())
            .accessibilityHint("Opens the briefing")
            .animation(.easeOut(duration: 0.3), value: latest.greeting)
        } else if !digest.latestLoaded {
            VStack(alignment: .leading, spacing: 8) {
                SkeletonBar(height: 14)
                SkeletonBar(height: 14)
                SkeletonBar(width: 180, height: 14)
            }
            .shimmering()
        }
    }

    static func title(at date: Date) -> String {
        switch Calendar.current.component(.hour, from: date) {
        case 5..<12: "Good morning"
        case 12..<18: "Good afternoon"
        default: "Good evening"
        }
    }

    /// The server's status at the top, after the date (the Mac has it after the window's title instead).
    private var statusLine: AnyView? {
        #if os(iOS)
        AnyView(HStack(spacing: 6) {
            ServerStatusLine(status: env.server)
            if chat.isOffline, let updated = OfflineLine.updated(chat.shownFrom) { // what shows was kept (#79)
                Text(updated).font(.caption).foregroundStyle(.secondary)
            }
        })
        #else
        nil
        #endif
    }

    /// "3 of 5 habits". Counted habits (a daily limit) aren't in it: they're never "done" during the day.
    private var habitsLine: String {
        guard let habits else { return "Habits" }
        let ticked = habits.filter { !$0.isLimit }
        guard !ticked.isEmpty else { return habits.isEmpty ? "No habits yet" : "Habits" }
        let done = ticked.filter { $0.doneToday || ($0.isWeekly && $0.thisWeek >= ($0.cadence.perWeek ?? 1)) }.count
        return done == ticked.count ? "All \(ticked.count) habits" : "\(done) of \(ticked.count) habits"
    }

    private func open(_ focus: TodayFocus) {
        env.todayFocus = focus
        env.showToday = true
    }

    private func load() async {
        async let latest: Void = digest.loadLatest()
        async let approvals = try? env.api.approvals()
        habits = (try? await env.api.habits()) ?? habits
        if let a = await approvals { waiting = a.waiting }
        await latest
    }
}

/// While the server can't be reached (#79): "Offline · updated 14:32", what shows being what was kept on the device.
struct OfflineLine: View {
    let since: Date?

    var body: some View {
        Label(Self.text(since), systemImage: "wifi.slash")
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.regularMaterial, in: Capsule())
    }

    /// "updated 14:32", or with the day when it isn't today. Nil when nothing was ever loaded.
    static func updated(_ date: Date?) -> String? {
        guard let date else { return nil }
        let when = Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
        return "updated \(when)"
    }

    static func text(_ date: Date?) -> String {
        ["Offline", updated(date)].compactMap { $0 }.joined(separator: " · ")
    }
}
