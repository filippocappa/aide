import Combine
import Foundation

@MainActor
final class ChatViewModel: ObservableObject {
    struct Message: Identifiable, Equatable {
        enum Role { case user, assistant }
        /// New for a message made here; one the chat already shows keeps its own (`keepingIDs`).
        var id = UUID()
        let role: Role
        let text: String
        var isError = false
        var attachments: [Attachment] = []
        /// Agents Aide asked for this reply.
        var consulted: [String] = []
        /// What Aide and those agents said to each other on the way.
        var team: [TeamMessage] = []
        /// Set when a routine posted it.
        var routine: RoutineTag?
        /// Photo ids sent with it, from the server.
        var photos: [String] = []
        /// Photos sent from here, shown before they're uploaded.
        var localPhotos: [Data] = []
        /// PDFs sent with it (#78): from the server, or (before then) the ones picked here, with no id yet.
        var files: [StudyFile] = []
        /// A voice call's row ("Call with Professor · 4:12"), not a message.
        var call: VoiceCall?
        /// The specialist who answered a message to Aide directly (the router's pick, #59).
        var routed: Routed?
        /// The specialist who wrote it on its own, in Aide's home chat.
        var by: String?
        /// The reply's id on the server, to rate it, and its rating: "up" or "down" (docs/API.md, "Rating a reply").
        var serverID: Int?
        var feedback: String?
        /// When it was said: the server's `ts` for history, now for one made here (the chat's time stamps).
        var at: Date? = .now
    }

    private static let conversationKey = "conversationID"
    private static let agentKey = "agentID"
    private static let wroteKey = "chatWroteAt"
    private static let wroteChatKey = "chatWroteIn"
    private static let homeKey = "homeChat"

    /// How long the chat you last wrote in stays the one the app opens on (the home, 2026-12-09). An agent posting in a
    /// chat (a routine, Coach's evening line) doesn't count: only what you wrote does.
    static let carryOn: TimeInterval = 3 * 3600

    private static func wroteRecently(in chat: String?) -> Bool {
        let defaults = UserDefaults.standard
        guard let chat, defaults.string(forKey: wroteChatKey) == chat,
              let at = defaults.object(forKey: wroteKey) as? Date else { return false }
        return Date().timeIntervalSince(at) < carryOn
    }

    private func wrote(in chat: String?) {
        guard let chat else { return }
        UserDefaults.standard.set(Date(), forKey: Self.wroteKey)
        UserDefaults.standard.set(chat, forKey: Self.wroteChatKey)
    }

    /// Aide's home chat (2026-12-09, after Meta's Muse): one endless chat the app opens on; the server summarises its
    /// old turns. Kept from the last time, so the app opens on it before the server answers.
    @Published private(set) var homeID: String? = UserDefaults.standard.string(forKey: homeKey) {
        didSet { UserDefaults.standard.set(homeID, forKey: Self.homeKey) }
    }
    var isHome: Bool { conversationID != nil && conversationID == homeID }
    /// The app opened on the chat you last wrote in (within `carryOn`), not on the home chat.
    let carriedOn: Bool

    @Published private(set) var messages: [Message] = []
    @Published private(set) var pending: [PendingAction] = [] {
        didSet { if pending != oldValue { watchLapse() } }
    }
    /// When each action on the card lapses: the queue's own time when loaded from it, else half an hour from when it
    /// came (the server's `PENDING_TTL`). The card stayed with 38 changes the server had already let go (2026-12-14).
    private var lapses: [Int: Date] = [:]
    private var lapseWatch: Task<Void, Never>?
    @Published private(set) var conversations: [Conversation] = []
    /// nil is a blank new chat: the server conversation is created when the first message is sent.
    @Published private(set) var conversationID: String? {
        didSet { UserDefaults.standard.set(conversationID, forKey: Self.conversationKey) }
    }
    /// Just Aide (2026-12-09): the specialists are skills inside it on the server, never shown, so any agent id the
    /// server sends (a reply's, an objective's, a memory's) shows as Aide through `agent(_:)`.
    @Published private(set) var agents: [Agent] = [.aide]
    /// Every agent the server has, Aide first: only for what Aide can reach (Connectors), the union of theirs.
    @Published private(set) var everyone: [Agent] = [.aide]
    /// The first answers are in (or failed): until then the chat list shows placeholders.
    @Published private(set) var agentsLoaded = false
    @Published private(set) var conversationsLoaded = false
    /// The agent the current chat belongs to.
    @Published private(set) var agentID: String {
        didSet { UserDefaults.standard.set(agentID, forKey: Self.agentKey) }
    }
    /// ChatView is showing; a push for this chat then lands in it instead of as a banner.
    var isOnScreen = false

    /// Errands whose card comes again further down the chat (a later post about the same one): the earlier cards
    /// fold to a line, so there's one card to act on.
    func errandsAgain(after message: Message) -> Set<Int> {
        guard let index = messages.firstIndex(where: { $0.id == message.id }) else { return [] }
        var ids = Set<Int>()
        for later in messages[(index + 1)...] {
            for case .errands(let errands) in later.attachments { ids.formUnion(errands.map(\.id)) }
        }
        return ids
    }
    /// A reply is on its way in the open chat.
    @Published private(set) var isSending = false
    /// Messages waiting to go, in every chat (`queued` is this chat's): written while a reply was on its way (#69), or
    /// while the server couldn't be reached (#80). Kept on the device (`ChatCache`), so they outlive the app.
    @Published private(set) var queue: [Outgoing] = [] {
        didSet { if queue != oldValue { cache.saveOutbox(queue) } }
    }
    /// The server can't be reached: the chats show what was kept (#79) and messages wait to be sent (#80).
    @Published private(set) var isOffline = false
    /// While offline: when what shows was last loaded from the server.
    @Published private(set) var shownFrom: Date?
    private var lastLoaded: Date?
    /// Which blank chat is open, for its waiting messages before it's made on the server.
    private var blankID = UUID()
    /// Waiting messages on their way out. They stay in `queue` (and on disk) until the server has answered.
    private var inFlight: Set<UUID> = []
    /// Those of them whose bubble `send` has put in the chat: not drawn a second time as waiting.
    private var handedOver: Set<UUID> = []
    /// Chats with a `send` of this app running.
    private var asking: [String: Int] = [:]
    /// Messages put back in line because the history didn't have them: once each.
    private var requeued: Set<UUID> = []
    private var flushing = false
    private var reconnect: Task<Void, Never>?
    /// Chats with a reply on its way, by conversation id, also after you've left them: the agent's card says so.
    @Published private(set) var working: [String: Working] = [:]
    /// Think harder is on in the open chat (`/v1/history`'s `smart`).
    @Published private(set) var smart = false
    struct Working: Equatable {
        let agent: String
        var status: String
    }
    @Published private(set) var isActing = false
    /// A new chat is waiting for its digest greeting.
    @Published private(set) var isOpening = false
    /// An existing chat's history is on its way: the page stays blank rather than flashing the empty state.
    @Published private(set) var isLoadingHistory = false
    /// The digest kind this chat was opened with, so Details shows the same one. Nil for chats opened later.
    @Published private(set) var openedDigest: String?
    @Published private(set) var loadError: String?
    /// A chat is on screen, pushed over the chat list. Opening or starting a chat sets it.
    var isChatOpen: Bool {
        get { chatOpen }
        set { if chatOpen != newValue { chatOpen = newValue } }
    }
    /// `isChatOpen`, published only when it changes: set again to what it was, it redrew every view observing the chat.
    @Published private(set) var chatOpen = false
    /// Photos and PDFs dropped on another page (the Mac, #78), for the composer of the chat that opens next.
    @Published var composerDrop: Dropped?
    /// The next chat to open starts with the keyboard up ("Ask Aide anything" on the Team tab).
    var typeOnOpen = false
    /// The team talk of the reply on its way, message by message as it streams in.
    @Published private(set) var liveTeam: [TeamMessage] = []
    /// The reply on its way, as it's written. Replaced by the finished reply.
    @Published private(set) var liveReply = "" {
        didSet { if liveReply.isEmpty { liveHolds = false } }
    }
    /// The reply on its way will be said in a card (a weather step ran): its words wait for the card, with the step
    /// still showing, instead of a bubble that the card then replaces (2026-12-10).
    @Published private(set) var liveHolds = false
    /// The weather playing over the whole screen for a few seconds (`WeatherScreen`): a weather reply just in (never
    /// one from the history), one played again from its card's menu, or each sky in turn (`playEverySky`), named.
    @Published var weatherShow: WeatherShow?

    struct WeatherShow {
        let kind: WeatherScreen.Kind
        var frost = false
        var name: String?
        let at = Date()

        init(kind: WeatherScreen.Kind, frost: Bool = false, name: String? = nil) {
            self.kind = kind; self.frost = frost; self.name = name
        }

        init(_ weather: DigestWeather) {
            self.init(kind: WeatherScreen.kind(for: weather), frost: WeatherScreen.frosty(weather))
        }
    }

    /// Every sky the screen can play, one after the other, each named (from a weather card's menu: 2026-12-10).
    func playEverySky() {
        let skies: [(WeatherScreen.Kind, Bool, String)] = [(.rain, false, "Rain"), (.storm, false, "Storm"),
            (.snow, false, "Snow"), (.sun, false, "Sun"), (.clouds, false, "Clouds"), (.fog, false, "Fog"),
            (.clouds, true, "Frost"), (.night, false, "Clear night")]
        Task {
            for (kind, frost, name) in skies {
                weatherShow = WeatherShow(kind: kind, frost: frost, name: name)
                try? await Task.sleep(for: .seconds(WeatherScreen.length - 0.8))
            }
        }
    }
    /// What the agent is doing for the reply on its way ("Searching the web for …"), while a tool runs.
    @Published private(set) var liveStep: String? {
        didSet { if liveStep == nil { liveStepKind = nil; livePage = nil } }
    }
    /// The step's kind (docs/API.md, `step`): which icon goes with it.
    @Published private(set) var liveStepKind: String?
    /// The page Aide is browsing, as it shows now (a `page` event), until the reply starts.
    @Published private(set) var livePage: Data?
    @Published private(set) var routines: [Routine] = []
    /// The course notebook being written, when this is the course's chat: the progress bar (docs/API.md, "Notebook").
    @Published private(set) var writing: NotebookProgress?
    /// What Professor is doing meanwhile, under the bar: "Writing The IS-LM model, Crowding out".
    @Published private(set) var writingStep: String?
    /// The course whose chat this is (docs/API.md, "Notebook"), for its practice exams.
    var course: (id: Int, name: String?)? {
        guard let id = conversationID, let row = conversations.first(where: { $0.id == id }),
              let course = row.course else { return nil }
        return (course, row.title)
    }
    private var notebookWatch: Task<Void, Never>?

    /// Called after the server may have changed reminders or events.
    /// The agent's Live Activity for a reply on its way (the lock screen shows it once you leave the app).
    var live: LiveActivities?
    var onServerChange: (() async -> Void)?

    private let api: APIClient
    private let cache: ChatCache

    /// Which of the published values changed (the perf log's `~chat.messages` and the like): everything observing the
    /// chat is worked out again at each, the whole app's frame included.
    var changes: some Publisher<String, Never> {
        Publishers.MergeMany([
            $homeID.dropFirst().map { _ in "homeID" }.eraseToAnyPublisher(),
            $messages.dropFirst().map { _ in "messages" }.eraseToAnyPublisher(),
            $pending.dropFirst().map { _ in "pending" }.eraseToAnyPublisher(),
            $conversations.dropFirst().map { _ in "conversations" }.eraseToAnyPublisher(),
            $conversationID.dropFirst().map { _ in "conversationID" }.eraseToAnyPublisher(),
            $agents.dropFirst().map { _ in "agents" }.eraseToAnyPublisher(),
            $everyone.dropFirst().map { _ in "everyone" }.eraseToAnyPublisher(),
            $agentsLoaded.dropFirst().map { _ in "agentsLoaded" }.eraseToAnyPublisher(),
            $conversationsLoaded.dropFirst().map { _ in "conversationsLoaded" }.eraseToAnyPublisher(),
            $agentID.dropFirst().map { _ in "agentID" }.eraseToAnyPublisher(),
            $isSending.dropFirst().map { _ in "isSending" }.eraseToAnyPublisher(),
            $queue.dropFirst().map { _ in "queue" }.eraseToAnyPublisher(),
            $isOffline.dropFirst().map { _ in "isOffline" }.eraseToAnyPublisher(),
            $shownFrom.dropFirst().map { _ in "shownFrom" }.eraseToAnyPublisher(),
            $working.dropFirst().map { _ in "working" }.eraseToAnyPublisher(),
            $smart.dropFirst().map { _ in "smart" }.eraseToAnyPublisher(),
            $isActing.dropFirst().map { _ in "isActing" }.eraseToAnyPublisher(),
            $isOpening.dropFirst().map { _ in "isOpening" }.eraseToAnyPublisher(),
            $isLoadingHistory.dropFirst().map { _ in "isLoadingHistory" }.eraseToAnyPublisher(),
            $openedDigest.dropFirst().map { _ in "openedDigest" }.eraseToAnyPublisher(),
            $loadError.dropFirst().map { _ in "loadError" }.eraseToAnyPublisher(),
            $chatOpen.dropFirst().map { _ in "chatOpen" }.eraseToAnyPublisher(),
            $composerDrop.dropFirst().map { _ in "composerDrop" }.eraseToAnyPublisher(),
            $liveTeam.dropFirst().map { _ in "liveTeam" }.eraseToAnyPublisher(),
            $liveReply.dropFirst().map { _ in "liveReply" }.eraseToAnyPublisher(),
            $liveHolds.dropFirst().map { _ in "liveHolds" }.eraseToAnyPublisher(),
            $weatherShow.dropFirst().map { _ in "weatherShow" }.eraseToAnyPublisher(),
            $liveStep.dropFirst().map { _ in "liveStep" }.eraseToAnyPublisher(),
            $liveStepKind.dropFirst().map { _ in "liveStepKind" }.eraseToAnyPublisher(),
            $livePage.dropFirst().map { _ in "livePage" }.eraseToAnyPublisher(),
            $routines.dropFirst().map { _ in "routines" }.eraseToAnyPublisher(),
            $writing.dropFirst().map { _ in "writing" }.eraseToAnyPublisher(),
            $writingStep.dropFirst().map { _ in "writingStep" }.eraseToAnyPublisher()
        ])
    }

    init(api: APIClient, cache: ChatCache? = nil) {
        self.api = api
        self.cache = cache ?? .shared
        // The app opens on the chat you last wrote in if that was in the last three hours, else on Aide's home chat
        // (`openHome`; the one kept from last time meanwhile, or a blank chat with Aide before there is one).
        let last = UserDefaults.standard.string(forKey: Self.conversationKey)
        carriedOn = Self.wroteRecently(in: last)
        if carriedOn {
            conversationID = last
            agentID = UserDefaults.standard.string(forKey: Self.agentKey) ?? Agent.aide.id
        } else {
            conversationID = UserDefaults.standard.string(forKey: Self.homeKey)
            agentID = Agent.aide.id
        }
        queue = self.cache.loadOutbox()
        self.cache.trimPhotos()
    }

    var agent: Agent { agent(agentID) }
    var orchestrator: Agent { agents.first { $0.orchestrator } ?? .aide }

    /// An unknown id (an agent the server dropped) shows as Aide.
    func agent(_ id: String?) -> Agent {
        agents.first { $0.id == id } ?? orchestrator
    }

    func loadAgents() async {
        defer { agentsLoaded = true }
        // Offline: the ones last seen. An older server: Aide alone.
        guard let list = (try? await api.agents()) ?? api.cached("agents", as: AgentList.self)?.0.agents,
              !list.isEmpty else { return }
        everyone = list
        let aide = list.filter(\.orchestrator)
        agents = aide.isEmpty ? [.aide] : aide
    }

    // MARK: Conversations

    /// The open chat, when it's a digest greeting opened here that you never answered: safe to delete. Never just any
    /// chat with one message from Aide: a routine's or a course's chat looks the same, and the server deletes the
    /// routine with its chat.
    private var unansweredDigest: String? {
        guard openedDigest != nil, let id = conversationID, !isHome, !isSending, queued.isEmpty,
              messages.count == 1, messages[0].role == .assistant, messages[0].routine == nil else { return nil }
        let row = conversations.first { $0.id == id }
        return row?.routine == nil && row?.course == nil ? id : nil
    }

    /// A new chat opens with Pebble's digest greeting (docs/API.md, "Opening a chat with it"): the morning
    /// one before 17:00, the evening one after. A digest-only chat you never answered is cleared away first,
    /// so tapping New chat repeatedly doesn't pile them up. If the server can't, it's a blank chat as before.
    func startNewChat(digest kind: String? = nil) async {
        let unanswered = unansweredDigest
        reset()
        agentID = orchestrator.id
        isChatOpen = true
        if let unanswered { try? await api.deleteConversation(unanswered) }
        isOpening = true
        defer { isOpening = false }
        let kind = kind ?? Self.digestKind()
        guard let conversation = try? await api.createConversation(digest: kind),
              conversationID == nil, messages.isEmpty
        else { return }
        conversationID = conversation.id
        openedDigest = kind
        await loadHistory()
    }

    /// A blank chat with a specialist (or Aide, without the digest greeting). The server conversation is created
    /// with the first message.
    func newChat(with agent: Agent) async {
        let unanswered = unansweredDigest
        reset()
        agentID = agent.id
        isChatOpen = true
        if let unanswered { try? await api.deleteConversation(unanswered) }
    }

    /// New chats start blank, Aide's too. The digest greeting opens a chat only from its notification.
    func startChat(with agent: Agent) async {
        await newChat(with: agent)
    }

    /// Carry on with the agent's latest chat, or start one if there's none yet. Aide's is its home chat.
    func talk(to agent: Agent) async {
        if agent.orchestrator { return await openHome() }
        if let latest = chats(with: agent).first { await open(latest) } else { await startChat(with: agent) }
    }

    /// Opens Aide's home chat: the one kept from last time at once, then the server's (made the first time). An older
    /// server without home chats: a blank chat with Aide, as before.
    func openHome() async {
        if let id = homeID {
            if id != conversationID || messages.isEmpty { await open(id: id) }
        } else if conversationID != nil {
            await newChat(with: orchestrator)
        }
        isChatOpen = true
        PerfLog.mark("home chat shown")
        guard let row = try? await api.homeConversation(agent: orchestrator.id), row.id != homeID else { return }
        let wasHome = conversationID == nil || conversationID == homeID
        homeID = row.id
        if wasHome { await open(id: row.id) } // still on the old one (deleted) or the blank chat: the new one
    }

    /// The agent's chats, newest first, not the archived ones (#81). Not routine chats: their posts are notes on
    /// Today, which opens them. The old shared chat ("main", from before the app had chats of its own) only while it
    /// has something in it.
    func chats(with agent: Agent) -> [Conversation] {
        allChats(with: agent).filter { !$0.isArchived }
    }

    /// The agent's archived chats, newest first: untouched for two weeks, or archived by hand (#81).
    func archivedChats(with agent: Agent) -> [Conversation] {
        allChats(with: agent).filter(\.isArchived)
    }

    private func allChats(with agent: Agent) -> [Conversation] {
        // By the chat's own agent: a specialist's old chats (and course chats) aren't Aide's side chats.
        conversations.filter { ($0.agent ?? orchestrator.id) == agent.id && $0.routine == nil && ($0.id != "main" || $0.preview != nil) }
    }

    /// Pins a chat (out of the Archive) or unpins it: shown at once, put back when the server says no.
    func setPinned(_ conversation: Conversation, _ on: Bool) async {
        await change(conversation, pinned: on, archived: nil)
    }

    /// Archives a chat (unpinned) or brings it back.
    func setArchived(_ conversation: Conversation, _ on: Bool) async {
        await change(conversation, pinned: nil, archived: on)
    }

    private func change(_ conversation: Conversation, pinned: Bool?, archived: Bool?) async {
        guard let index = conversations.firstIndex(where: { $0.id == conversation.id }) else { return }
        let before = conversations[index]
        if let pinned {
            conversations[index].pinned = pinned
            if pinned { conversations[index].archived = false }
        }
        if let archived {
            conversations[index].archived = archived
            if archived { conversations[index].pinned = false }
        }
        do {
            let row = try await api.changeConversation(conversation.id, pinned: pinned, archived: archived)
            if let i = conversations.firstIndex(where: { $0.id == row.id }) {
                conversations[i].pinned = row.pinned
                conversations[i].archived = row.archived
            }
        } catch {
            if let i = conversations.firstIndex(where: { $0.id == conversation.id }) { conversations[i] = before }
        }
    }

    /// `agent`'s chats that have `query` in their title or messages, newest first.
    func search(_ query: String, with agent: Agent) async throws -> [Conversation] {
        try await api.searchConversations(query).filter { self.agent($0.agent).id == agent.id && $0.routine == nil }
    }

    /// The digest that fits the time of day: "daily" (morning) before 17:00, "evening" after.
    static func digestKind(at now: Date = Date()) -> String {
        Calendar.current.component(.hour, from: now) < 17 ? "wake" : "evening"
    }

    private func reset() {
        openedDigest = nil
        conversationID = nil
        blankID = UUID()
        messages = []
        pending = []
        smart = false
        leaveTurn()
        stopWatchingNotebook()
    }

    /// Another chat is opening: the reply on its way (if any) carries on, shown on its agent's card, not here.
    private func leaveTurn() {
        liveTeam = []
        liveReply = ""
        liveStep = nil
        isSending = conversationID.map { working[$0] != nil } ?? false
    }

    /// What the agent is doing in one of its chats right now ("Asking Secretary…"), nil when it isn't.
    func working(for agent: Agent) -> String? {
        working.values.first { self.agent($0.agent).id == agent.id }?.status
    }

    /// The chat opened with the digest: its first message is Aide's (every other chat starts with yours).
    /// A course's chat can open with Professor too (a notebook proposal in a chat of its own): not a digest.
    var startsWithDigest: Bool {
        messages.first?.role == .assistant && conversations.first(where: { $0.id == conversationID })?.course == nil
    }

    /// This chat's messages waiting to go.
    var queued: [Outgoing] { queue.filter { isHere($0) && !handedOver.contains($0.id) } }

    /// The waiting message belongs to the open chat.
    private func isHere(_ item: Outgoing) -> Bool {
        if let conversationID { return item.chat == conversationID }
        return item.chat == nil && item.blank == blankID
    }

    /// Takes a waiting message back out of the queue (to edit it, or not send it at all), with its photos and PDFs.
    @discardableResult
    func unqueue(_ id: UUID) -> (text: String, photos: [PickedPhoto], files: [PickedFile])? {
        guard let index = queue.firstIndex(where: { $0.id == id }), !inFlight.contains(id) else { return nil }
        let item = queue[index]
        let (photos, files) = contents(of: item)
        queue.remove(at: index)
        return (item.text, photos, files)
    }

    /// Sends a message the server said no to again.
    func retry(_ id: UUID) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue[index].failed = nil
        sendNextQueued()
        Task { await flushOutbox() }
    }

    /// A waiting message as a chat row, greyed out by the view.
    func row(for item: Outgoing) -> Message {
        Message(role: .user, text: item.text,
                localPhotos: item.photos.compactMap { try? Data(contentsOf: cache.outboxURL($0)) },
                files: item.files.map { StudyFile(id: $0, name: URL(filePath: $0).lastPathComponent) })
    }

    /// The photos and PDFs kept for a waiting message, read back (PDFs as copies, since the kept ones go once it's sent).
    private func contents(of item: Outgoing) -> ([PickedPhoto], [PickedFile]) {
        (item.photos.compactMap { (try? Data(contentsOf: cache.outboxURL($0))).flatMap(PickedPhoto.init(jpeg:)) },
         item.files.compactMap { PickedFile.copy(of: cache.outboxURL($0)) })
    }

    /// A message to wait, its photos and PDFs kept on the device: for the open chat, or `chat` (`blank` when it isn't
    /// made yet) with `agent`.
    private func outgoing(_ text: String, photos: [PickedPhoto], files: [PickedFile], id: UUID, writtenAt: Date,
                          chat: String?? = nil, blank: UUID? = nil, agent: String? = nil) -> Outgoing {
        let chat = chat ?? conversationID
        return Outgoing(id: id, chat: chat, blank: chat == nil ? (blank ?? blankID) : nil, agent: agent ?? agentID, text: text,
                 photos: photos.compactMap { cache.keepPhoto($0.jpeg) }, files: files.compactMap { cache.keepFile($0.url) },
                 writtenAt: writtenAt)
    }

    /// Sends this chat's next waiting message once nothing is on its way.
    private func sendNextQueued() {
        guard !isSending, !isOpening, !isOffline,
              let next = queue.first(where: { isHere($0) && $0.failed == nil && !inFlight.contains($0.id) }) else { return }
        let (photos, files) = contents(of: next)
        if next.text.isEmpty && photos.isEmpty && files.isEmpty { // its photos or PDFs are gone from the device
            markFailed(next.id, "Its attachments couldn't be read.")
            return
        }
        inFlight.insert(next.id)
        Task {
            await send(next.text, photos: photos, files: files, id: next.id, writtenAt: next.writtenAt)
            inFlight.remove(next.id)
            handedOver.remove(next.id)
            sendNextQueued() // the next, or this one again if it was put back in line
        }
    }

    private func markFailed(_ id: UUID, _ reason: String) {
        if let i = queue.firstIndex(where: { $0.id == id }) { queue[i].failed = reason }
    }

    // MARK: Offline (#79, #80)

    /// The server didn't answer: what was kept shows, and it's asked again every so often until it does.
    private func wentOffline() {
        if !isOffline {
            isOffline = true
            shownFrom = lastLoaded ?? shownFrom
        }
        guard reconnect == nil else { return }
        reconnect = Task { [weak self] in
            var wait = 5.0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(wait))
                guard let self, !Task.isCancelled else { return }
                if (try? await self.api.health()) != nil {
                    self.reconnect = nil
                    self.cameOnline()
                    return
                }
                wait = min(wait * 1.5, 60)
            }
        }
    }

    /// The server answered. Back from offline: the list and the open chat load again, and what waited
    /// goes out (`loadConversations` sends it).
    private func cameOnline() {
        lastLoaded = .now
        guard isOffline else { return }
        isOffline = false
        shownFrom = nil
        reconnect?.cancel()
        reconnect = nil
        Task {
            await loadConversations()
            if isChatOpen { await loadHistory() }
        }
    }

    /// Sends what waited (#80), oldest first: the open chat's as usual, the other chats' here, one at a time, each with
    /// its key, so one sent twice is answered once. From the app coming forward, the server coming back, and on the
    /// phone a background task.
    func flushOutbox() async {
        sendNextQueued()
        guard !flushing, !isOffline else { return }
        flushing = true
        defer { flushing = false }
        var sent = false
        var tried: Set<UUID> = [] // one still being answered stays in line: not asked again in this round
        while !isOffline, let next = queue.first(where: { item in
            !isHere(item) && item.failed == nil && !inFlight.contains(item.id) && !tried.contains(item.id)
                && item.chat.map { chat in
                    working[chat] == nil && !queue.contains { $0.chat == chat && inFlight.contains($0.id) }
                } ?? true
        }) {
            tried.insert(next.id)
            await sendAway(next)
            sent = true
        }
        if sent { await loadConversations() }
    }

    /// Sends what waited and waits for it: a background task's work.
    func sendWaiting() async {
        await loadConversations()
        while flushing, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(300)) }
        await flushOutbox()
        // The open chat's goes through `send` in a task of its own: a background refresh waits for that too.
        while flushing || !inFlight.isEmpty, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(300)) }
    }

    /// Whether anything waits to be sent (a background task is scheduled for it).
    var hasWaiting: Bool { queue.contains { $0.failed == nil } }

    /// A waiting message from a chat that isn't open: the reply lands in the chat's history, the card says it's on its way.
    private func sendAway(_ item: Outgoing) async {
        inFlight.insert(item.id)
        defer { inFlight.remove(item.id) }
        var turn: String?
        var open: String? // its chat, to settle if it's the one on screen by the end
        do {
            var chat = item.chat
            if chat == nil { // a new chat, written offline
                let made = try await api.createConversation(agent: agent(item.agent).orchestrator ? nil : item.agent).id
                for i in queue.indices where queue[i].chat == nil && queue[i].blank == item.blank {
                    queue[i].chat = made
                    queue[i].blank = nil
                }
                chat = made
            }
            guard let chat else { return }
            open = chat
            let (photos, files) = contents(of: item)
            var ids: [String] = []
            for photo in photos { ids.append(try await api.uploadPhoto(photo.jpeg)) }
            var fileIDs: [String] = []
            for file in files { fileIDs.append(try await api.uploadChatPDF(file.url, name: file.name, conversationID: chat).id) }
            turn = chat
            working[chat] = Working(agent: item.agent, status: "Thinking…")
            let reply = try await api.chatLive(item.text, photos: ids, files: fileIDs, conversationID: chat,
                                               clientID: item.id, writtenAt: item.writtenAt, onTeam: { _ in })
            working[chat] = nil
            queue.removeAll { $0.id == item.id }
            live?.agentFinished(conversation: chat, reply: reply.reply)
        } catch APIError.transport {
            if let turn { working[turn] = nil }
            wentOffline()
        } catch APIError.server(let status, _) where status == 409 { // still being answered: it stays until it is
            if let turn { working[turn] = nil }
        } catch {
            if let turn { working[turn] = nil }
            markFailed(item.id, error.localizedDescription)
        }
        if let open { await settle(open) }
    }

    /// A message sent from outside the chat now on screen: whatever "reply on its way" the chat took from it ends,
    /// the history loads and what waits behind it goes.
    private func settle(_ chat: String) async {
        guard conversationID == chat, asking[chat] == nil else { return }
        isSending = false
        liveStep = nil
        await loadHistory()
        sendNextQueued()
    }

    /// Keeps the histories of the chats that matter offline: each agent's newest that aren't archived, course chats,
    /// and chats with messages waiting. The rest are dropped from the device.
    private func pruneCache() {
        var keep: Set<String> = ["main"]
        var perAgent: [String: Int] = [:]
        for chat in conversations where !chat.isArchived {
            if chat.course != nil { keep.insert(chat.id); continue }
            let agent = chat.agent ?? ""
            if perAgent[agent, default: 0] < ChatCache.chatsPerAgent {
                keep.insert(chat.id)
                perAgent[agent, default: 0] += 1
            }
        }
        keep.formUnion(queue.compactMap(\.chat))
        cache.keepHistories(keep)
    }

    func open(_ conversation: Conversation) async {
        await open(id: conversation.id)
    }

    func open(id: String) async {
        let again = id == conversationID
        if !again { openedDigest = nil; smart = false } // the chat's own, once its history comes
        let listed = conversations.contains { $0.id == id }
        agentID = conversations.first { $0.id == id }?.agent ?? orchestrator.id
        conversationID = id
        // The chat as it was last kept here (#79) at once, the server's in its place when it answers: a chat waiting
        // behind slow calls opened blank for seconds (#95). Nothing kept: blank until then.
        if let (kept, _) = api.cached(APIClient.historyKey(id), as: HistoryResponse.self) {
            smart = kept.smart ?? smart
            messages = Self.keepingIDs(Self.messages(kept), from: again ? messages : [])
        } else {
            messages = []
        }
        pending = []
        leaveTurn()
        isChatOpen = true
        isLoadingHistory = true
        defer { isLoadingHistory = false }
        if !listed { // e.g. from a notification
            await loadConversations()
            guard conversationID == id else { return } // another chat opened meanwhile
            agentID = conversations.first { $0.id == id }?.agent ?? orchestrator.id
        }
        await loadHistory()
        watchNotebook()
        sendNextQueued()
    }

    // MARK: Notebook progress

    /// While the course's notebook is being written, asks how far it is every few seconds. When it's done the bar
    /// goes and the history reloads, for Professor's message with the result. Nothing for other chats, or an older
    /// server.
    func watchNotebook() {
        stopWatchingNotebook()
        guard let id = conversationID, let course = conversations.first(where: { $0.id == id })?.course else { return }
        notebookWatch = Task { [weak self] in
            while !Task.isCancelled {
                guard let status = try? await self?.api.notebook(course: course),
                      let self, self.conversationID == id, !Task.isCancelled else { return }
                guard let proposal = status.writing else {
                    self.writingStep = nil
                    if self.writing != nil {
                        self.writing = nil
                        await self.loadHistory()
                    }
                    return
                }
                self.writing = proposal.progress ?? NotebookProgress(done: 0, total: 0)
                self.writingStep = status.step
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    private func stopWatchingNotebook() {
        notebookWatch?.cancel()
        notebookWatch = nil
        writing = nil
        writingStep = nil
    }

    func loadConversations() async {
        defer { conversationsLoaded = true }
        do {
            conversations = try await api.conversations()
            cameOnline()
            pruneCache()
            if hasWaiting { Task { await flushOutbox() } }
        } catch APIError.transport {
            if conversations.isEmpty, let (kept, saved) = api.cached("conversations", as: ConversationList.self) {
                conversations = kept.conversations
                lastLoaded = lastLoaded ?? saved
            }
            wentOffline()
        } catch APIError.server(let status, _) where status == 404 {
            conversations = [] // server without conversations yet
        } catch {
            // One bad answer (a 500, a token refused): the list stays as it was, else as it was last kept.
            if conversations.isEmpty, let (kept, _) = api.cached("conversations", as: ConversationList.self) {
                conversations = kept.conversations
            }
        }
    }

    // MARK: Routines

    /// Aide's are every routine (a specialist's too: they're Aide's to the user).
    func routines(of agent: Agent) -> [Routine] { agent.orchestrator ? routines : routines.filter { $0.agent == agent.id } }

    /// An older server has no routines: the list stays empty.
    func loadRoutines() async {
        routines = (try? await api.routines()) ?? []
    }

    /// Creates the routine (no id) or saves changes to it. Throws so the editor can show what went wrong.
    func save(_ draft: RoutineDraft, id: Int?) async throws {
        if let id {
            var changes = draft
            changes.agent = nil
            let saved = try await api.updateRoutine(id, changes)
            if let i = routines.firstIndex(where: { $0.id == id }) { routines[i] = saved }
        } else {
            routines.append(try await api.createRoutine(draft))
            await loadConversations() // it came with its own chat
        }
    }

    func setEnabled(_ routine: Routine, _ enabled: Bool) async {
        let draft = RoutineDraft(title: routine.title, prompt: routine.prompt, time: routine.time, days: routine.days,
                                 enabled: enabled, watch: routine.isWatch)
        try? await save(draft, id: routine.id)
    }

    func delete(_ routine: Routine) async {
        routines.removeAll { $0.id == routine.id }
        try? await api.deleteRoutine(routine.id)
        await loadRoutines()
    }

    /// Gives the routine a webhook, or a new secret (the old one stops working). The secret comes back this once.
    func makeHook(_ routine: Routine) async throws -> RoutineHookMade {
        let made = try await api.makeRoutineHook(routine.id)
        if let i = routines.firstIndex(where: { $0.id == routine.id }) { routines[i] = made.routine }
        return made
    }

    func dropHook(_ routine: Routine) async throws {
        let changed = try await api.dropRoutineHook(routine.id)
        if let i = routines.firstIndex(where: { $0.id == routine.id }) { routines[i] = changed }
    }

    /// A server path as the full address (on this app's server URL).
    func address(_ path: String) -> String? { api.address(path) }

    /// Runs it now; returns the chat it posted in, or nil when a watch found nothing to say.
    func run(_ routine: Routine) async throws -> String? {
        let result = try await api.runRoutine(routine.id)
        if let i = routines.firstIndex(where: { $0.id == routine.id }) { routines[i] = result.routine }
        guard result.spoke != false else { return nil }
        await loadConversations()
        return result.conversationId ?? result.routine.conversationId
    }

    func delete(_ conversation: Conversation) async {
        do {
            try await api.deleteConversation(conversation.id)
            cache.remove(APIClient.historyKey(conversation.id))
            if conversation.id == conversationID { reset() }
            await loadConversations()
        } catch {
            messages.append(Message(role: .assistant, text: error.localizedDescription, isError: true))
        }
    }

    func loadHistory() async {
        guard !isSending, !isActing, let id = conversationID else { return }
        do {
            let history = try await api.history(limit: 200, conversationID: id)
            guard !isSending, !isActing, id == conversationID else { return }
            smart = history.smart ?? false
            var loaded = Self.messages(history)
            if let running = history.working { // a turn this app lost track of (it was closed): wait for it
                let asked = Message(role: .user, text: running.text, photos: running.photos ?? [],
                                    files: (running.files ?? []).map { StudyFile(id: $0, name: "PDF") })
                loaded.append(asked)
                messages = loaded
                isSending = true
                working[id] = Working(agent: running.agent, status: running.step ?? "Still working…")
                liveStep = running.step
                Task { await recover(turn: id, asked: asked, reason: "The reply didn't come.") }
                return
            }
            // Keep the existing rows when nothing changed, so a refresh doesn't replay the pop-in animation.
            // Attachments count: a reminder ticked elsewhere should show as ticked.
            func content(_ list: [Message]) -> [String] {
                list.map {
                    "\($0.role == .user ? "u" : "a")|\($0.text)|\($0.attachments.hashValue)|\($0.team.count)"
                        + "|\(max($0.photos.count, $0.localPhotos.count))|\($0.files.count)|\($0.call?.id ?? 0)"
                        + "|\($0.serverID ?? 0)|\($0.feedback ?? "")"
                }
            }
            if content(loaded) != content(messages.filter { !$0.isError }) {
                messages = Self.keepingIDs(loaded, from: messages)
            }
            loadError = nil
            cameOnline()
            await loadPending(id)
        } catch APIError.transport(let reason) {
            // Offline: the chat as it was last seen here (#79), or why there's nothing.
            if let (kept, saved) = api.cached(APIClient.historyKey(id), as: HistoryResponse.self) {
                if messages.isEmpty {
                    smart = kept.smart ?? false
                    messages = Self.messages(kept)
                }
                lastLoaded = lastLoaded ?? saved // shown since it opened (`open`): from then
            }
            loadError = messages.isEmpty ? reason : nil
            wentOffline()
        } catch {
            loadError = error.localizedDescription
        }
    }

    /// `loaded` with the ids of the rows already shown that it repeats (the same reply on the server, else the same
    /// words in order), so the chat keeps those rows and their laid-out text and builds only what changed. With new ids
    /// for all, the server's copy replacing the one kept here laid out every message again: a 300-400 ms freeze at
    /// launch (#95, 2026-12-17).
    static func keepingIDs(_ loaded: [Message], from shown: [Message]) -> [Message] {
        guard !shown.isEmpty else { return loaded }
        func words(_ m: Message) -> String { "\(m.role == .user ? "u" : "a")|\(m.call?.id ?? 0)|\(m.text)" }
        var byServer: [Int: UUID] = [:]
        var byWords: [String: [UUID]] = [:]
        for m in shown {
            if let s = m.serverID { byServer[s] = m.id }
            byWords[words(m), default: []].append(m.id)
        }
        var used = Set<UUID>()
        return loaded.map { m in
            var m = m
            if let s = m.serverID, let id = byServer[s], !used.contains(id) {
                m.id = id
            } else if let id = byWords[words(m)]?.first(where: { !used.contains($0) }) {
                m.id = id
            }
            used.insert(m.id)
            return m
        }
    }

    /// The history's messages, each call's row where it started.
    static func messages(_ history: HistoryResponse) -> [Message] {
        var calls = (history.calls ?? []).compactMap { call in call.started.map { (call, $0) } }
        var list: [Message] = []
        for message in history.messages {
            let at = message.ts.flatMap(Wire.parse)
            while let first = calls.first, let at, first.1 <= at {
                list.append(Message(role: .assistant, text: "", call: first.0))
                calls.removeFirst()
            }
            list.append(Message(role: message.role == "user" ? .user : .assistant, text: message.text,
                                attachments: message.attachments, consulted: message.consulted, team: message.team,
                                routine: message.routine, photos: message.photos, files: message.files,
                                routed: message.routed, by: message.by, serverID: message.id, feedback: message.feedback,
                                at: at))
        }
        list += calls.map { Message(role: .assistant, text: "", call: $0.0) }
        return list
    }

    // MARK: Voice calls

    /// This chat's id on the server, made now for a blank new chat: a call needs one before anything is said.
    func openConversation() async -> String? {
        if let conversationID { return conversationID }
        guard !isSending else { return nil }
        conversationID = try? await newConversationID()
        return conversationID
    }

    /// What a call did to this chat (docs/API.md, "Voice calls").
    func callEvent(_ event: LiveCall.Event) {
        switch event {
        case .team(let message):
            liveTeam.append(message)
        case .turn(let turn):
            appendTurn(turn)
            liveTeam = [] // the reply carries them all
            Task { await onServerChange?() }
        case .answered(let ids, _, let result):
            answered(ids: ids, result: result)
            Task { await onServerChange?() }
        case .ended:
            liveTeam = []
            Task { // the server keeps the call when it closes: its row, the title, the card's last line
                try? await Task.sleep(for: .seconds(1))
                await loadHistory()
                await loadConversations()
            }
        default:
            break
        }
    }

    /// A request said in a call and its reply, as a typed turn shows them; Confirm works as usual.
    func appendTurn(_ turn: LiveCall.Turn) {
        messages.append(Message(role: .user, text: turn.text))
        messages.append(Message(role: .assistant, text: turn.reply.reply, attachments: turn.reply.attachments,
                                consulted: turn.reply.consulted, team: turn.reply.team))
        pending = turn.reply.pending
    }

    /// A spoken yes or no to queued actions: off the Confirm card, and the result as after a tap.
    func answered(ids: [Int], result: String?) {
        pending.removeAll { ids.contains($0.id) }
        if let result, !result.isEmpty { messages.append(Message(role: .assistant, text: result)) }
    }

    /// The stream was lost after the message went out (the app in the background, the network gone), but the server
    /// carries on with the turn and saves it; its history says `working` meanwhile. Asks every few seconds until the
    /// reply is in. The agent's Live Activity is left to the server, which ends it with the reply (docs/API.md, "Chat").
    ///
    /// `park` is the message again, when it was sent from here: if the server isn't heard from at all, it may never
    /// have got it, so it waits to be sent again with the same key (#80) instead of being given up on.
    private func recover(turn: String, asked: Message, reason: String, key: UUID? = nil,
                         writtenAt: Date = .now, park: (() -> Outgoing)? = nil) async {
        working[turn]?.status = "Still working…"
        var misses = 0
        var reached = false
        var history: HistoryResponse?
        while history == nil || history?.working != nil {
            if history != nil || misses > 0 { try? await Task.sleep(for: .seconds(3)) }
            do {
                history = try await api.history(limit: 200, conversationID: turn)
                misses = 0
                reached = true
                if let step = history?.working?.step {
                    working[turn]?.status = step
                    if (conversationID ?? "main") == turn { liveStep = step }
                }
            } catch {
                misses += 1
                if !reached, misses >= 3, let park { // ~10 s and not a word from the server: it waits
                    working[turn] = nil
                    live?.agentFinished(conversation: turn, reply: "Waiting to send", failed: true)
                    if !queue.contains(where: { $0.id == key }) { queue.insert(park(), at: 0) }
                    handedOver = handedOver.filter { $0 != key }
                    if (conversationID ?? "main") == turn {
                        messages.removeAll { $0.id == asked.id }
                        liveTeam = []
                        liveReply = ""
                        liveStep = nil
                        isSending = false
                    }
                    wentOffline()
                    return
                }
                if misses >= 20 { break } // a minute without the server: give up
            }
        }
        working[turn] = nil
        let here = (conversationID ?? "main") == turn
        let list = history?.messages ?? []
        let answered = list.last?.role == "assistant"
            && list.dropLast().last.map { $0.role == "user" && $0.text == asked.text } == true
        guard let history, answered else {
            // Whether the server has the message at all (not an earlier one with the same words).
            let has = list.contains { row in
                row.role == "user" && row.text == asked.text
                    && (row.ts.flatMap(Wire.parse).map { $0 > writtenAt.addingTimeInterval(-120) } ?? true)
            }
            if let key, let park, let history, history.working == nil, !has, !requeued.contains(key) {
                // It never got there: in line again, with the same key.
                requeued.insert(key)
                working[turn] = nil
                if !queue.contains(where: { $0.id == key }) { queue.insert(park(), at: 0) }
                handedOver.remove(key)
                if here {
                    messages.removeAll { $0.id == asked.id }
                    liveTeam = []
                    liveReply = ""
                    liveStep = nil
                    isSending = false
                    sendNextQueued()
                } else {
                    Task { await flushOutbox() }
                }
                return
            }
            if let key, let history, history.working == nil {
                if has {
                    queue.removeAll { $0.id == key }
                } else if queue.contains(where: { $0.id == key }) { // waits for Try again
                    markFailed(key, reason)
                    handedOver.remove(key)
                    if here { messages.removeAll { $0.id == asked.id } }
                }
            } else if key != nil {
                wentOffline() // gave up while it was still at it: it stays in line
            }
            live?.agentFinished(conversation: turn, reply: reason, failed: true)
            guard here else { return }
            messages.append(Message(role: .assistant, text: reason, isError: true, team: liveTeam))
            liveTeam = []
            liveReply = ""
            liveStep = nil
            isSending = false
            sendNextQueued()
            return
        }
        live?.agentFinished(conversation: turn, reply: list.last?.text ?? "")
        // Answered: it leaves the line. A turn found running after a restart has no key: the first waiting there with
        // those words is it.
        if let key {
            queue.removeAll { $0.id == key }
        } else if let i = queue.firstIndex(where: { $0.chat == turn && $0.text == asked.text && $0.failed == nil }) {
            queue.remove(at: i)
        }
        if here {
            liveTeam = []
            liveReply = ""
            liveStep = nil
            isSending = false
            messages = Self.messages(history)
            sendNextQueued()
        } else {
            await loadConversations()
        }
        await onServerChange?()
    }

    // MARK: Messages

    /// Sends a message; the reply shows as it's written. `onDraft` gets the draft each time it grows, and true
    /// when it started over (text written before a tool call is dropped). Photos and PDFs go up first; the text
    /// may then be empty. A PDF goes up for its chat (#78), so a new chat is made before it.
    ///
    /// `id` is the message's key (`client_id`), the same however often it's sent; `writtenAt` is when it was written,
    /// for one that waited (#80). While offline it waits, kept on the device, and goes when the server is back.
    func send(_ raw: String, photos: [PickedPhoto] = [], files: [PickedFile] = [], voice: Bool = false,
              id: UUID = UUID(), writtenAt: Date = .now, onDraft: ((String, Bool) -> Void)? = nil) async {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !photos.isEmpty || !files.isEmpty else { return }
        // One that waited is still in `queue` and stays there until the server has answered.
        let waited = queue.first { $0.id == id }
        if let waited, !isHere(waited) { return } // another chat opened meanwhile
        // A reply is on its way: this one goes after it (#69). Or the server can't be reached: it goes when it's back.
        guard !isSending, !isOpening, !isOffline else {
            if waited != nil { return }
            queue.append(outgoing(text, photos: photos, files: files, id: id, writtenAt: writtenAt))
            wrote(in: conversationID)
            if isOffline { wentOffline() }
            return
        }
        let asked = Message(role: .user, text: text, localPhotos: photos.map(\.jpeg),
                            files: files.map { StudyFile(id: $0.id.uuidString, name: $0.name, pages: $0.pages) })
        messages.append(asked)
        if waited != nil { handedOver.insert(id) }
        isSending = true
        liveReply = ""
        liveStep = nil
        let speaker = agentID
        let blank = blankID
        var chat = conversationID // the chat it's for, once made
        var started: String? // the turn's chat, once known
        defer {
            if let started { asking[started] = asking[started].flatMap { $0 > 1 ? $0 - 1 : nil } }
        }
        let park = { [unowned self] in
            outgoing(text, photos: photos, files: files, id: id, writtenAt: writtenAt, chat: .some(started),
                     agent: speaker)
        }
        do {
            var ids: [String] = []
            for photo in photos { ids.append(try await api.uploadPhoto(photo.jpeg)) }
            if conversationID == nil {
                conversationID = try await newConversationID()
                chat = conversationID
                // What was queued in the blank chat belongs to the one just made.
                for i in queue.indices where queue[i].chat == nil && queue[i].blank == blankID {
                    queue[i].chat = conversationID
                    queue[i].blank = nil
                }
            }
            var fileIDs: [String] = []
            for file in files {
                fileIDs.append(try await api.uploadChatPDF(file.url, name: file.name,
                                                           conversationID: conversationID ?? "main").id)
            }
            let turn = conversationID ?? "main"
            wrote(in: conversationID)
            // You may leave the chat while the reply is on its way: from then on it only updates the agent's card,
            // and the reply lands in the chat's history (shown when you open it again).
            let here = { [weak self] in (self?.conversationID ?? "main") == turn }
            started = turn
            asking[turn, default: 0] += 1
            working[turn] = Working(agent: speaker, status: "Thinking…")
            live?.agentStarted(conversation: turn, agent: agent)
            let reply = try await api.chatLive(text, photos: ids, files: fileIDs, conversationID: conversationID, voice: voice,
                                               clientID: id, writtenAt: writtenAt, onText: { [weak self] delta, restart in
                guard let self else { return }
                working[turn]?.status = "Writing…"
                live?.agentUpdate(conversation: turn, status: "writing")
                guard here() else { return }
                if !liveHolds { liveStep = nil }
                liveReply = restart ? delta : liveReply + delta
                onDraft?(liveReply, restart)
            }, onTeam: { [weak self] message in
                guard let self else { return }
                if message.from == speaker, message.to != "user", message.to != "team" {
                    // Only Aide shows (2026-12-10): a consult inside it is just more thinking.
                    working[turn]?.status = "Thinking it through…"
                    live?.agentUpdate(conversation: turn, status: "asking", detail: "Thinking it through")
                }
                if here() { liveTeam.append(message) }
            }, onStep: { [weak self] who, label, kind in
                guard let self else { return }
                let said = label // whoever inside Aide took the step, it's Aide's
                working[turn]?.status = said
                if here() {
                    liveStep = said
                    liveStepKind = kind
                    if kind == "weather" { liveHolds = true }
                }
            }, onPage: { [weak self] jpeg in
                guard let self, here(), liveStep != nil else { return }
                livePage = jpeg
            })
            working[turn] = nil
            queue.removeAll { $0.id == id }
            live?.agentFinished(conversation: turn, reply: reply.reply)
            if here(), messages.contains(where: { $0.id == asked.id }) {
                messages.append(Message(role: .assistant, text: reply.reply, attachments: reply.attachments,
                                        consulted: reply.consulted, team: reply.team.isEmpty ? liveTeam : reply.team,
                                        routed: reply.routed, serverID: reply.messageId))
                for case .weather(let days) in reply.attachments {
                    if let first = days.first { weatherShow = WeatherShow(first) }
                }
                pending = reply.pending
                if let id = reply.conversationId { conversationID = id }
                liveTeam = []
                liveReply = ""
                liveStep = nil
                isSending = false
                if writing == nil { watchNotebook() } // "yes" to a proposal starts the writing
                // Sent again, the answer may already have been in the history: the server's copy shows it once.
                if waited != nil { await loadHistory() }
                sendNextQueued()
                Task { _ = try? await api.history(limit: 200, conversationID: turn) } // kept for offline, with the reply
            } else if here() { // left and came back while it was on its way: the history has it all now
                liveTeam = []
                liveReply = ""
                liveStep = nil
                isSending = false
                await loadHistory()
                sendNextQueued()
            } else {
                await loadConversations() // the card's last line
            }
            await onServerChange?()
        } catch APIError.transport(let reason) where started != nil {
            await recover(turn: started ?? "main", asked: asked, reason: reason, key: id, writtenAt: writtenAt, park: park)
        } catch APIError.server(let status, let reason) where status == 409 && started != nil { // still being answered
            await recover(turn: started ?? "main", asked: asked, reason: reason, key: id, writtenAt: writtenAt, park: park)
        } catch APIError.transport {
            // It never reached the server (a photo, the new chat or a PDF couldn't go up): it waits, first in line.
            if messages.contains(where: { $0.id == asked.id }) {
                messages.removeAll { $0.id == asked.id }
                liveTeam = []
                isSending = false
            }
            handedOver.remove(id)
            if !queue.contains(where: { $0.id == id }) {
                queue.insert(outgoing(text, photos: photos, files: files, id: id, writtenAt: writtenAt,
                                      chat: .some(chat), blank: blank, agent: speaker), at: 0)
            }
            wentOffline()
        } catch {
            let turn = started ?? conversationID ?? "main"
            working[turn] = nil
            live?.agentFinished(conversation: turn, reply: error.localizedDescription, failed: true)
            // One that waited isn't dropped: it shows as not sent, with Try again.
            let kept = queue.contains { $0.id == id }
            if kept {
                markFailed(id, error.localizedDescription)
                handedOver.remove(id)
            }
            guard (conversationID ?? "main") == turn else { return } // you've left: the card stops saying so
            if kept {
                messages.removeAll { $0.id == asked.id }
            } else {
                messages.append(Message(role: .assistant, text: error.localizedDescription, isError: true, team: liveTeam))
            }
            liveTeam = []
            liveReply = ""
            liveStep = nil
            isSending = false
            sendNextQueued()
        }
    }

    /// A server without conversations yet answers 404; chat then falls back to the one shared conversation.
    private func newConversationID() async throws -> String? {
        do {
            return try await api.createConversation(agent: agent.orchestrator ? nil : agentID).id
        } catch APIError.server(let status, _) where status == 404 || status == 405 {
            return nil
        }
    }

    // By id: what the card shows, not every chat's queue.
    func confirm() async {
        let ids = pending.map(\.id)
        await resolve { try await self.api.confirm(ids: ids) }
    }
    func cancel() async {
        let ids = pending.map(\.id)
        await resolve { try await self.api.cancel(ids: ids) }
    }

    /// This chat's actions still waiting, from the queue: `/v1/history` doesn't carry them, so a chat opened again
    /// (the app restarted, 2026-12-14) lost its Confirm card while its 38 changes waited in Activity. Not an
    /// errand's order or a timed drop: those are confirmed on their own cards.
    private func loadPending(_ id: String) async {
        #if DEBUG
        // Screenshots: `-previewMail YES` shows an email waiting for Send. The server doesn't know its id.
        if UserDefaults.standard.bool(forKey: "previewMail") {
            pending = [PendingAction(id: -1, summary: "Send email", mail: .sample)]
            return
        }
        #endif
        guard let queue = try? await api.approvals(), id == conversationID, !isActing else { return }
        let now = Date()
        let mine = queue.actions.filter { $0.conversationId == id && $0.detail == nil }
            .filter { a in a.expiresAt.flatMap(Wire.parse).map { $0 > now } ?? true }
        for a in mine { if let at = a.expiresAt.flatMap(Wire.parse) { lapses[a.id] = at } }
        let shown = mine.map { PendingAction(id: $0.id, summary: $0.summary, mail: $0.mail) }
        if shown != pending { pending = shown } else { watchLapse() }
    }

    /// Looks at the queue again just after the first action on the card lapses, so the card goes with it.
    private func watchLapse() {
        lapseWatch?.cancel()
        let now = Date()
        lapses = lapses.filter { id, _ in pending.contains { $0.id == id } }
        for a in pending where lapses[a.id] == nil { lapses[a.id] = now.addingTimeInterval(30 * 60) }
        guard let first = lapses.values.min(), let id = conversationID else { return }
        lapseWatch = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(first.timeIntervalSinceNow, 0) + 5))
            guard !Task.isCancelled, let self, id == self.conversationID else { return }
            await self.loadPending(id)
        }
    }

    private func resolve(_ call: () async throws -> ActionResult) async {
        guard !isActing else { return }
        isActing = true
        do {
            let result = try await call()
            messages.append(Message(role: .assistant, text: result.result))
            pending = result.pending
            isActing = false
            await onServerChange?()
            // What ran may post in this chat a moment later (an Esse3 sign-up's card): load it then.
            try? await Task.sleep(for: .seconds(1.5))
            await loadHistory()
        } catch {
            messages.append(Message(role: .assistant, text: error.localizedDescription, isError: true))
            isActing = false
        }
    }

    /// 👍 or 👎 on a reply, or taken back (nil): shown at once, put back when the server says no. The turn is kept on
    /// the server for the developer to read (docs/API.md, "Rating a reply").
    func rate(_ message: Message, _ rating: String?, note: String? = nil) async {
        guard let serverID = message.serverID,
              let index = messages.firstIndex(where: { $0.id == message.id }) else { return }
        let before = messages[index].feedback
        messages[index].feedback = rating
        do {
            try await api.rate(messageID: serverID, conversationID: conversationID, rating: rating, note: note)
        } catch {
            if let i = messages.firstIndex(where: { $0.id == message.id }) { messages[i].feedback = before }
        }
    }

    // MARK: Answering with a reaction (#60)

    /// What 👍 and 👎 do on a reply: rate it, or answer it.
    enum Answer { case confirm, yesNo }

    /// A 👍 or 👎 on its own right after a reply: an answer to it, drawn as a badge on the reply, not as a bubble.
    /// `on` is the badge per reply, `folded` the answers not drawn.
    static func reactions(_ messages: [Message]) -> (on: [UUID: String], folded: Set<UUID>) {
        var on: [UUID: String] = [:]
        var folded = Set<UUID>()
        for (previous, message) in zip(messages, messages.dropFirst())
        where previous.role == .assistant && previous.call == nil && message.role == .user
            && message.photos.isEmpty && message.localPhotos.isEmpty && message.files.isEmpty {
            let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text == "👍" || text == "👎" {
                on[previous.id] = text
                folded.insert(message.id)
            }
        }
        return (on, folded)
    }

    /// On the latest reply, while nothing is on its way: 👍/👎 are Confirm and Cancel when something waits for them,
    /// yes and no when the reply asks something. Else (nil) they rate it.
    func answer(for message: Message) -> Answer? {
        guard message.role == .assistant, !message.isError, message.call == nil, !isSending, !isActing,
              let last = messages.last(where: { $0.call == nil }), last.id == message.id else { return nil }
        if !pending.isEmpty { return .confirm }
        let lastPart = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: "\n\n").last ?? ""
        return lastPart.contains("?") ? .yesNo : nil
    }

    /// 👍 or 👎 as the answer: Confirm or Cancel, the same as the card's buttons; else sent as a message on its own,
    /// which the server reads as yes or no.
    func answer(_ message: Message, yes: Bool) async {
        switch answer(for: message) {
        case .confirm: await (yes ? confirm() : cancel())
        case .yesNo: await send(yes ? "👍" : "👎")
        case nil: break
        }
    }

    /// Puts back a small change an agent made at once (#61); what changed shows on the next load.
    func undo(_ id: Int) async throws -> UndoResult {
        let result = try await api.undo(id)
        if result.ok { await onServerChange?() }
        return result
    }

    /// 👎 on the latest reply that can be rated, with what went wrong ("/report …").
    func reportLast(_ note: String) async {
        guard let last = messages.last(where: { $0.role == .assistant && $0.serverID != nil }) else { return }
        await rate(last, "down", note: note.isEmpty ? nil : note)
    }

    /// The chat as plain text, for "/copy": who said what, in order.
    var transcriptText: String {
        messages.filter { !$0.text.isEmpty }.map { message in
            "\(message.role == .user ? "You" : agent.name): \(message.text)"
        }.joined(separator: "\n\n")
    }

    /// Think harder on or off for this chat; flipped back when the server says no.
    func setSmart(_ on: Bool) async {
        smart = on
        do {
            try await api.think(conversationID: conversationID, on: on)
        } catch {
            smart = !on
            messages.append(Message(role: .assistant, text: error.localizedDescription, isError: true))
        }
    }
}
