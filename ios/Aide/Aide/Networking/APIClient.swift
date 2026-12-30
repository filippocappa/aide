import Foundation

enum APIError: LocalizedError, Equatable {
    case notConfigured
    case unauthorized
    case server(status: Int, message: String)
    case transport(String)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .notConfigured: "Add the server URL and API token in Settings."
        case .unauthorized: "The server rejected the API token. Check it in Settings."
        case .server(let status, let message): status == 502 ? "\(message) (try again)" : message
        case .transport(let m): m
        case .badResponse: "The server sent something the app couldn't read."
        }
    }
}

/// Where the app keeps what the server last said, by key: the offline chats and photos (#79). The extensions have none.
@MainActor
protocol ResponseStore: AnyObject {
    func save(_ data: Data, as key: String)
    func load(_ key: String) -> (Data, Date)?
    func remove(_ key: String)
}

/// Talks to docs/API.md. Reads its configuration on every call so Settings changes apply immediately.
@MainActor
final class APIClient {
    private let config: () -> APIConfig?
    private let session: URLSession
    /// The chat list, the Team chat, the agents, each history and the photos, kept as they come (#79).
    var store: ResponseStore?
    /// Photos by id: what this app uploaded and what it fetched, so each is loaded once per launch.
    private var photos: [String: Data] = [:]
    /// Study PDFs and page images by path; dropped first under memory pressure.
    private let fileCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.totalCostLimit = 150_000_000
        return cache
    }()

    init(session: URLSession = .shared, config: @escaping () -> APIConfig?) {
        self.session = session
        self.config = config
    }

    // MARK: Endpoints

    func health() async throws -> HealthResponse {
        try await send("GET", "/v1/health", auth: false, timeout: 6)
    }

    /// What's going on on cappa (docs/API.md, "Host status"): served by tailscaled, not Aide, so it answers while
    /// Aide is down. A static file with no Cache-Control: the query keeps URLSession from answering from its cache.
    func hostStatus() async throws -> HostStatus {
        try await send("GET", "/aide-status/host.json",
                       query: [URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970)))],
                       auth: false, timeout: 6)
    }

    /// A reply can take 5–30 s, so the timeout is generous.
    func chat(_ text: String, conversationID: String? = nil) async throws -> ChatReply {
        try await send("POST", "/v1/chat", body: ChatRequest(text: text, conversationId: conversationID), timeout: 120)
    }

    /// The chat, streamed: `onTeam` gets each message Aide and the agents send each other while Aide works,
    /// `onText` each piece of the reply as it's written, true when the draft starts over (docs/API.md, "Chat"),
    /// `onStep` what a tool is doing (agent, label, kind), `onPage` a picture of the page Aide is browsing (JPEG).
    /// A server without streaming answers plain JSON: same reply, nothing live. `photos` are uploaded ids.
    func chatLive(_ text: String, photos: [String] = [], files: [String] = [], conversationID: String? = nil, voice: Bool = false,
                  clientID: UUID? = nil, writtenAt: Date? = nil,
                  onOpen: @escaping @MainActor () -> Void = {},
                  onText: @escaping @MainActor (String, Bool) -> Void = { _, _ in },
                  onTeam: @escaping @MainActor (TeamMessage) -> Void,
                  onStep: @escaping @MainActor (String, String, String?) -> Void = { _, _, _ in },
                  onPage: @escaping @MainActor (Data) -> Void = { _ in }) async throws -> ChatReply {
        let body = try JSONEncoder.api.encode(ChatRequest(text: text, conversationId: conversationID, stream: true,
                                                          photos: photos.isEmpty ? nil : photos,
                                                          files: files.isEmpty ? nil : files,
                                                          voice: voice ? true : nil,
                                                          clientId: clientID?.uuidString,
                                                          writtenAt: writtenAt.map(Wire.local)))
        return try await stream("/v1/chat", body: body, onOpen: onOpen, onEvent: { event in
            switch event {
            case .team(let message): onTeam(message)
            case .text(let delta, let restart): onText(delta, restart)
            case .step(let agent, let text, let kind): onStep(agent, text, kind)
            case .page(let jpeg): onPage(jpeg)
            default: break
            }
        }) { event in
            if case .reply(let reply) = event { return reply }
            return nil
        }
    }

    /// POSTs `body` asking for `text/event-stream`, hands each event to `onEvent` until `final` picks the last one.
    /// A server that answers plain JSON instead gets that decoded as the result. `onOpen`: the server has it and the
    /// answer has begun.
    private func stream<T: Decodable>(_ path: String, body: Data, onOpen: @MainActor () -> Void = {},
                                      onEvent: @escaping @MainActor (EventStream.Event) -> Void,
                                      final: (EventStream.Event) -> T?) async throws -> T {
        var req = try request("POST", path, query: [], auth: true, timeout: 120, body: body)
        req.setValue("text/event-stream, application/json", forHTTPHeaderField: "Accept")
        do {
            let (bytes, response) = try await session.bytes(for: req)
            guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
            let type = http.value(forHTTPHeaderField: "Content-Type") ?? ""
            guard (200..<300).contains(http.statusCode), type.hasPrefix("text/event-stream") else {
                var data = Data()
                for try await byte in bytes { data.append(byte) }
                return try decode(data, http)
            }
            onOpen()
            var stream = EventStream()
            for try await line in bytes.lines {
                guard let event = try stream.feed(line) else { continue }
                if let result = final(event) { return result }
                onEvent(event)
            }
            throw APIError.transport("The server stopped before answering.")
        } catch let error as URLError {
            throw APIError.transport(Self.describe(error))
        }
    }

    func team(limit: Int = 100) async throws -> [TeamMessage] {
        let list: TeamList = try await remembered("team", "/v1/team", query: [URLQueryItem(name: "limit", value: String(limit))])
        return list.messages
    }

    /// Writes in the Team chat, streamed: `onEvent` gets each agent starting to write and each new message.
    func postTeam(_ text: String, onEvent: @escaping @MainActor (EventStream.Event) -> Void) async throws -> TeamReply {
        let body = try JSONEncoder.api.encode(TeamPost(text: text, stream: true))
        return try await stream("/v1/team", body: body, onEvent: onEvent) { event in
            if case .done(let reply) = event { return reply }
            return nil
        }
    }

    func routines(agent: String? = nil) async throws -> [Routine] {
        let query = agent.map { [URLQueryItem(name: "agent", value: $0)] } ?? []
        let list: RoutineList = try await send("GET", "/v1/routines", query: query)
        return list.routines
    }

    func createRoutine(_ draft: RoutineDraft) async throws -> Routine {
        try await send("POST", "/v1/routines", body: draft)
    }

    func updateRoutine(_ id: Int, _ draft: RoutineDraft) async throws -> Routine {
        try await send("PATCH", "/v1/routines/\(id)", body: draft)
    }

    func deleteRoutine(_ id: Int) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/routines/\(id)", body: EmptyBody())
    }

    /// Runs it now and returns once its message is posted, which can take 30 s.
    func runRoutine(_ id: Int) async throws -> RoutineRun {
        try await send("POST", "/v1/routines/\(id)/run", body: EmptyBody(), timeout: 120)
    }

    /// Gives the routine a webhook, or a new secret for it (the old one stops working): the secret is in this answer only.
    func makeRoutineHook(_ id: Int) async throws -> RoutineHookMade {
        try await send("POST", "/v1/routines/\(id)/hook", body: EmptyBody())
    }

    func dropRoutineHook(_ id: Int) async throws -> Routine {
        let gone: RoutineHookGone = try await send("DELETE", "/v1/routines/\(id)/hook", body: EmptyBody())
        return gone.routine
    }

    /// A path on the server as a full address, for something outside the app to call (a routine's webhook).
    func address(_ path: String) -> String? {
        guard let cfg = config() else { return nil }
        return cfg.baseURL.absoluteString.trimmingSuffix("/") + path
    }

    func confirm() async throws -> ActionResult {
        try await send("POST", "/v1/confirm", body: EmptyBody(), timeout: 120)
    }

    func cancel() async throws -> ActionResult {
        try await send("POST", "/v1/cancel", body: EmptyBody())
    }

    /// Only these queued actions; the rest keep waiting.
    func confirm(ids: [Int]) async throws -> ActionResult {
        try await send("POST", "/v1/confirm", body: ActionIDs(ids: ids), timeout: 120)
    }

    /// An errand's send, and its later ones like it (nothing to pay, nothing guessed) without asking.
    func confirm(ids: [Int], rest: Bool) async throws -> ActionResult {
        try await send("POST", "/v1/confirm", body: ConfirmIDs(ids: ids, rest: rest), timeout: 120)
    }

    func cancel(ids: [Int]) async throws -> ActionResult {
        try await send("POST", "/v1/cancel", body: ActionIDs(ids: ids))
    }

    // MARK: Activity and approvals

    /// `kinds`: only those kinds of line (e.g. the team's notes, `["routine", "watch"]`).
    func activity(agent: String? = nil, kinds: [String] = [], before: Int? = nil,
                  limit: Int = 100, grouped: Bool = false) async throws -> ActivityPage {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if grouped { query.append(URLQueryItem(name: "grouped", value: "true")) }
        if let agent { query.append(URLQueryItem(name: "agent", value: agent)) }
        if !kinds.isEmpty { query.append(URLQueryItem(name: "kind", value: kinds.joined(separator: ","))) }
        if let before { query.append(URLQueryItem(name: "before", value: String(before))) }
        return try await send("GET", "/v1/activity", query: query)
    }

    func approvals() async throws -> Approvals {
        try await send("GET", "/v1/approvals")
    }

    // MARK: Mail drafts

    /// Sends it at once: the tap is the confirmation. `body` is the edited text, or nil as drafted.
    func sendDraft(_ id: Int, body: String?) async throws -> MailDraft {
        let sent: DraftSent = try await send("POST", "/v1/mail/drafts/\(id)/send", body: DraftBody(body: body), timeout: 60)
        return sent.draft
    }

    func dismissDraft(_ id: Int) async throws {
        let _: OKResponse = try await send("POST", "/v1/mail/drafts/\(id)/dismiss", body: EmptyBody())
    }

    /// The smarter model for the rest of the chat, or (`on` false) the usual one again.
    func think(conversationID: String? = nil, on: Bool = true) async throws {
        let _: OKResponse = try await send("POST", "/v1/think", body: ThinkBody(conversationId: conversationID, on: on))
    }

    private struct ThinkBody: Encodable { let conversationId: String?; let on: Bool }

    /// 👍 or 👎 on a reply (docs/API.md, "Rating a reply"); `rating` nil takes it back.
    /// Puts back a small change an agent made at once (#61).
    func undo(_ id: Int) async throws -> UndoResult {
        try await send("POST", "/v1/undo/\(id)")
    }

    func rate(messageID: Int, conversationID: String?, rating: String?, note: String? = nil) async throws {
        let _: OKResponse = try await send("POST", "/v1/feedback", body: RateBody(
            conversationId: conversationID, messageId: messageID, rating: rating, note: note))
    }

    private struct RateBody: Encodable {
        let conversationId: String?
        let messageId: Int
        let rating: String?
        let note: String?

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encodeIfPresent(conversationId, forKey: .conversationId)
            try c.encode(messageId, forKey: .messageId)
            try c.encode(rating, forKey: .rating) // null takes the rating back
            try c.encodeIfPresent(note, forKey: .note)
        }
        private enum CodingKeys: String, CodingKey { case conversationId, messageId, rating, note }
    }

    func history(limit: Int = 50, conversationID: String? = nil) async throws -> HistoryResponse {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let conversationID { query.append(URLQueryItem(name: "conversation_id", value: conversationID)) }
        return try await remembered(Self.historyKey(conversationID), "/v1/history", query: query)
    }

    static func historyKey(_ conversationID: String?) -> String { "history-\(conversationID ?? "main")" }

    func conversations() async throws -> [Conversation] {
        let list: ConversationList = try await remembered("conversations", "/v1/conversations")
        return list.conversations
    }

    /// The agent's home chat (docs/API.md, `GET /v1/conversations/home`): made the first time it's asked for. Kept for
    /// offline, so the app opens on it without the server.
    func homeConversation(agent: String) async throws -> Conversation {
        try await remembered("home-\(agent)", "/v1/conversations/home", query: [URLQueryItem(name: "agent", value: agent)])
    }

    /// Pins or archives a chat, or takes it back (docs/API.md, "Pinned and archived"): its row as it is now.
    func changeConversation(_ id: String, pinned: Bool? = nil, archived: Bool? = nil) async throws -> Conversation {
        try await send("PATCH", "/v1/conversations/\(id)", body: ConversationChange(pinned: pinned, archived: archived))
    }

    /// What the server said for `key` the last time it answered (`remembered`), and when: shown while it can't be
    /// reached. Nil when there's nothing kept, or it no longer reads.
    func cached<T: Decodable>(_ key: String, as type: T.Type = T.self) -> (T, Date)? {
        let start = Self.now()
        guard let (data, saved) = store?.load(key), let value = try? JSONDecoder.api.decode(T.self, from: data) else {
            return nil
        }
        let ms = Self.ms(since: start)
        if ms >= 4 { Self.timings?("cache read", ["key": key, "bytes": data.count, "ms": ms]) }
        return (value, saved)
    }

    /// Drops what's kept for `key` (a passed course's practice rounds: no use on the device any more).
    func forget(_ key: String) { store?.remove(key) }

    /// The chats whose title or messages have `query`, each with the line that matched.
    func searchConversations(_ query: String) async throws -> [Conversation] {
        let list: ConversationList = try await send("GET", "/v1/conversations",
                                                    query: [URLQueryItem(name: "q", value: query)])
        return list.conversations
    }

    /// With a digest kind the chat opens with that digest's greeting. The server may have to make the
    /// digest first, which can take 30 s.
    func createConversation(digest: String? = nil, agent: String? = nil) async throws -> Conversation {
        try await send("POST", "/v1/conversations", body: NewConversation(digest: digest, agent: agent), timeout: 60)
    }

    func agents() async throws -> [Agent] {
        let list: AgentList = try await remembered("agents", "/v1/agents")
        return list.agents
    }

    /// Speech to text on the server (docs/API.md, "Voice"): a WAV recording in, what was said out.
    func transcribe(wav: Data, language: String) async throws -> String {
        try await transcribe(wav, type: "audio/wav", language: language)
    }

    /// `type`: `audio/wav`, or `audio/mp4` for the Watch's AAC.
    func transcribe(_ recording: Data, type: String, language: String) async throws -> String {
        var req = try request("POST", "/v1/transcribe", query: [URLQueryItem(name: "language", value: language)],
                              auth: true, timeout: 30, body: nil)
        req.httpBody = recording
        req.setValue(type, forHTTPHeaderField: "Content-Type")
        let reply: Transcript = try await perform(req)
        return reply.text
    }

    /// Uploads a JPEG (docs/API.md, "Photos") and returns its id. It's kept here too, so it shows without a download.
    func uploadPhoto(_ jpeg: Data) async throws -> String {
        var req = try request("POST", "/v1/photos", query: [], auth: true, timeout: 60, body: nil)
        req.httpBody = jpeg
        req.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        let reply: PhotoUpload = try await perform(req)
        photos[reply.id] = jpeg
        store?.save(jpeg, as: "photo-\(reply.id)")
        return reply.id
    }

    /// A photo's bytes, from memory after the first time, and from the device's own copy when it was seen before
    /// (a photo never changes): so a chat's photos show offline too (#79).
    func photo(_ id: String) async throws -> Data {
        if let data = photos[id] { return data }
        if let (data, _) = store?.load("photo-\(id)") {
            photos[id] = data
            return data
        }
        var req = try request("GET", "/v1/photos/\(id)", query: [], auth: true, timeout: 30, body: nil)
        req.setValue("image/*", forHTTPHeaderField: "Accept")
        let (data, http) = try await fetch(req)
        try check(data, http)
        photos[id] = data
        store?.save(data, as: "photo-\(id)")
        return data
    }

    /// A place card's photo (docs/API.md, Chat, attachments, `places`), through the server; kept like a chat photo.
    func placePhoto(_ name: String) async throws -> Data {
        let key = "place-" + name.replacingOccurrences(of: "/", with: "_")
        if let data = photos[key] { return data }
        if let (data, _) = store?.load(key) {
            photos[key] = data
            return data
        }
        var req = try request("GET", "/v1/places/photo", query: [URLQueryItem(name: "name", value: name)], auth: true,
                              timeout: 30, body: nil)
        req.setValue("image/*", forHTTPHeaderField: "Accept")
        let (data, http) = try await fetch(req)
        try check(data, http)
        photos[key] = data
        store?.save(data, as: key)
        return data
    }

    func deleteConversation(_ id: String) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/conversations/\(id)", body: EmptyBody())
    }

    func memory() async throws -> [MemoryItem] {
        let list: MemoryList = try await send("GET", "/v1/memory")
        return list.items
    }

    func addMemory(_ text: String, agent: String? = nil) async throws -> MemoryItem {
        try await send("POST", "/v1/memory", body: MemoryRequest(text: text, agent: agent))
    }

    func deleteMemory(_ id: Int) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/memory/\(id)", body: EmptyBody())
    }

    func persona() async throws -> Persona {
        try await send("GET", "/v1/persona")
    }

    /// Empty text: back to the default.
    func setPersona(_ text: String) async throws -> Persona {
        try await send("PUT", "/v1/persona", body: ["text": text])
    }

    func undoPersona() async throws -> Persona {
        try await send("POST", "/v1/persona/undo", body: EmptyBody())
    }

    /// The iPhone's own calendars (Birthdays, subscribed, other accounts) for the server, which can't read them.
    func putPhoneCalendar<B: Encodable>(_ body: B) async throws {
        let _: OKCount = try await send("PUT", "/v1/calendar/phone", body: body, timeout: 60)
    }

    private struct OKCount: Decodable { let ok: Bool }

    func sendLocation(_ fix: LocationFix) async throws {
        let _: OKResponse = try await send("POST", "/v1/location", body: fix)
    }

    /// A departures card again, from its own stop, line and destination.
    func departures(_ board: DepartureBoard) async throws -> DepartureBoard {
        var query = [URLQueryItem(name: "stop", value: board.stop.id)]
        if let line = board.line { query.append(URLQueryItem(name: "line", value: line)) }
        if let to = board.to {
            query.append(URLQueryItem(name: "to", value: to.stops.joined(separator: ",")))
            query.append(URLQueryItem(name: "to_name", value: to.name))
        }
        return try await send("GET", "/v1/transit/departures", query: query)
    }

    func transitAlerts() async throws -> [TransitAlert] {
        let list: TransitAlertList = try await send("GET", "/v1/transit/alerts")
        return list.alerts
    }

    func updateTransitAlert(_ id: Int, _ patch: TransitAlertPatch) async throws -> TransitAlert {
        try await send("PATCH", "/v1/transit/alerts/\(id)", body: patch)
    }

    /// Not going after all: the alert and its countdown end, and that day's other events at the place get none.
    func notGoing(_ id: Int) async throws {
        let _: OKResponse = try await send("POST", "/v1/transit/alerts/\(id)/not-going", body: EmptyBody())
    }

    func deleteTransitAlert(_ id: Int) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/transit/alerts/\(id)", body: EmptyBody())
    }

    // MARK: Screen Time (docs/API.md, "Screen Time")

    func locks() async throws -> LockList {
        try await send("GET", "/v1/locks")
    }

    func createLock(_ lock: NewLock) async throws -> ScreenLock {
        try await send("POST", "/v1/locks", body: lock)
    }

    func updateLock(_ id: Int, _ patch: LockPatch) async throws -> ScreenLock {
        try await send("PATCH", "/v1/locks/\(id)", body: patch)
    }

    /// Ends a lock that's on now, early. The schedule it stays, or nil: a one-off, now gone.
    func unlock(_ id: Int, reason: String, pass: Bool = false, password: String? = nil) async throws -> ScreenLock? {
        let answer: Unlocked = try await send("POST", "/v1/locks/\(id)/unlock",
                                              body: UnlockReason(reason: reason, pass: pass ? true : nil,
                                                                 password: password))
        return answer.lock
    }

    func deleteLock(_ id: Int, password: String? = nil) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/locks/\(id)", body: LockPasswordBody(password: password))
    }

    /// The lock in two parts, one per device: this one becomes `device`'s ("phone" or "mac"), a copy the other's.
    func splitLock(_ id: Int, device: String) async throws -> LockParts {
        try await send("POST", "/v1/locks/\(id)/split", body: ["device": device])
    }

    /// One lock on every device again: this part stays, the other goes.
    func joinLock(_ id: Int, password: String? = nil) async throws -> ScreenLock {
        try await send("DELETE", "/v1/locks/\(id)/split", body: LockPasswordBody(password: password))
    }

    /// A break out of the lock's allowance; 0 ends the one going.
    func takeBreak(_ id: Int, minutes: Int, reason: String? = nil) async throws -> ScreenLock {
        try await send("POST", "/v1/locks/\(id)/break", body: BreakBody(minutes: minutes, reason: reason))
    }

    /// Free time used here, out of the lock's allowance (whole minutes).
    func spentLock(_ id: Int, minutes: Int) async throws -> ScreenLock {
        try await send("POST", "/v1/locks/\(id)/spent", body: BreakBody(minutes: minutes))
    }

    func reportScreenTime(_ device: ScreenTimeDevice) async throws {
        let _: ScreenTimeDevice = try await send("PUT", "/v1/locks/device", body: device)
    }

    func createLimit(_ limit: NewLimit) async throws -> ScreenLimit {
        try await send("POST", "/v1/limits", body: limit)
    }

    func updateLimit(_ id: Int, _ patch: LimitPatch) async throws -> ScreenLimit {
        try await send("PATCH", "/v1/limits/\(id)", body: patch)
    }

    /// Ends a limit reached today, until midnight.
    func unlockLimit(_ id: Int, reason: String, pass: Bool = false) async throws -> ScreenLimit {
        try await send("POST", "/v1/limits/\(id)/unlock", body: UnlockReason(reason: reason, pass: pass ? true : nil))
    }

    func deleteLimit(_ id: Int) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/limits/\(id)", body: EmptyBody())
    }

    func uploadUsage(_ usage: UsageUpload) async throws {
        let _: OKResponse = try await send("PUT", "/v1/screen/usage", body: usage)
    }

    // App lists and rations (docs/API.md, "App lists", "Rations")

    func createList(_ body: ScreenListBody) async throws -> ScreenList {
        try await send("POST", "/v1/lists", body: body)
    }

    func updateList(_ id: Int, _ body: ScreenListBody) async throws -> ScreenList {
        try await send("PATCH", "/v1/lists/\(id)", body: body)
    }

    func deleteList(_ id: Int) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/lists/\(id)", body: EmptyBody())
    }

    func createRation(_ body: RationBody) async throws -> ScreenRation {
        try await send("POST", "/v1/rations", body: body)
    }

    func updateRation(_ id: Int, _ body: RationBody) async throws -> ScreenRation {
        try await send("PATCH", "/v1/rations/\(id)", body: body)
    }

    func deleteRation(_ id: Int) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/rations/\(id)", body: EmptyBody())
    }

    @discardableResult
    func openRation(_ id: Int, _ body: RationOpenBody) async throws -> ScreenRation {
        try await send("POST", "/v1/rations/\(id)/open", body: body)
    }

    // MARK: Browser errands (docs/API.md, "Browser errands")

    func errands(open: Bool = false, limit: Int = 30) async throws -> ErrandList {
        try await send("GET", "/v1/errands", query: [URLQueryItem(name: "open", value: open ? "true" : "false"),
                                                    URLQueryItem(name: "limit", value: String(limit))])
    }

    func errand(_ id: Int) async throws -> Errand {
        try await send("GET", "/v1/errands/\(id)")
    }

    /// You did your part in the live view: it goes on.
    func errandDone(_ id: Int) async throws -> Errand {
        try await send("POST", "/v1/errands/\(id)/done", body: EmptyBody())
    }

    func replyErrand(_ id: Int, answer: String) async throws -> Errand {
        try await send("POST", "/v1/errands/\(id)/reply", body: ErrandAnswer(answer: answer))
    }

    func cancelErrand(_ id: Int) async throws -> Errand {
        try await send("POST", "/v1/errands/\(id)/cancel", body: EmptyBody())
    }

    /// The errand's page as it is now (JPEG), or nil when none is open.
    func errandFrame(_ id: Int) async throws -> Data? {
        let req = try request("GET", "/v1/errands/\(id)/frame", query: [], auth: true, timeout: 20, body: nil)
        let (data, http) = try await fetch(req)
        if http.statusCode == 404 { return nil }
        try check(data, http)
        return data
    }

    func browserSites() async throws -> BrowserSites {
        try await send("GET", "/v1/browser/sites")
    }

    /// Opens a site in Aide's browser to log in there (then the live view with `site`).
    func openSite(_ url: String) async throws -> OpenedSite {
        try await send("POST", "/v1/browser/sites", body: SiteToOpen(url: url), timeout: 45)
    }

    /// Looks now whether Aide's browser is logged in on the site.
    func checkSite(_ site: String) async throws -> CheckedSite {
        try await send("POST", "/v1/browser/sites/\(site)/check", body: EmptyBody(), timeout: 60)
    }

    func forgetSite(_ site: String) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/browser/sites/\(site)", body: EmptyBody())
    }

    /// What errands learnt on each site, last changed first.
    func playbooks() async throws -> [Playbook] {
        let list: Playbooks = try await send("GET", "/v1/browser/playbooks")
        return list.playbooks
    }

    func forgetPlaybook(_ site: String) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/browser/playbooks/\(site)", body: EmptyBody())
    }

    func purchases(days: Int? = nil) async throws -> PurchaseList {
        try await send("GET", "/v1/purchases", query: days.map { [URLQueryItem(name: "days", value: String($0))] } ?? [])
    }

    // MARK: Parcels from the mail (docs/API.md, "Mail finds", #55)

    func deliveries() async throws -> DeliveryList {
        try await send("GET", "/v1/deliveries")
    }

    func updateDelivery(_ id: Int, _ patch: DeliveryPatch) async throws -> Delivery {
        try await send("PATCH", "/v1/deliveries/\(id)", body: patch)
    }

    // MARK: Price watches (docs/API.md, "Browser errands", Price watches)

    func priceWatches() async throws -> PriceWatchList {
        try await send("GET", "/v1/pricewatches")
    }

    func updatePriceWatch(_ id: Int, _ patch: PriceWatchPatch) async throws -> PriceWatch {
        try await send("PATCH", "/v1/pricewatches/\(id)", body: patch, timeout: 60)
    }

    func deletePriceWatch(_ id: Int) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/pricewatches/\(id)", body: EmptyBody())
    }

    /// A look at the page now (it posts if the line is crossed).
    func checkPriceWatch(_ id: Int) async throws -> PriceWatch {
        try await send("POST", "/v1/pricewatches/\(id)/check", body: EmptyBody(), timeout: 90)
    }

    /// Watches a product page: posts when it's under `below` (or back in stock).
    func addPriceWatch(_ watch: PriceWatchIn) async throws -> PriceWatch {
        try await send("POST", "/v1/pricewatches", body: watch, timeout: 90)
    }

    /// Buy it for me from a product card: a new errand in the card's chat, with its Confirm before paying.
    func buyProduct(errand: Int, _ buy: ProductBuy) async throws -> Errand {
        try await send("POST", "/v1/errands/\(errand)/buy", body: buy)
    }

    /// Starts an errand to buy it, with its own Confirm.
    func buyPriceWatch(_ id: Int) async throws -> Errand {
        try await send("POST", "/v1/pricewatches/\(id)/buy", body: EmptyBody())
    }

    // MARK: Release trackers (docs/API.md, "Browser errands", Release trackers)

    func releases() async throws -> ReleaseList {
        try await send("GET", "/v1/releases")
    }

    func release(_ id: Int) async throws -> Release {
        try await send("GET", "/v1/releases/\(id)")
    }

    /// What you want from it; the server sets up what the picks call for right away.
    func setReleasePicks(_ id: Int, _ picks: ReleasePicks) async throws -> Release {
        try await send("PUT", "/v1/releases/\(id)/picks", body: picks, timeout: 60)
    }

    /// A look now (the fast model with web search; posts what changed).
    func checkRelease(_ id: Int) async throws -> Release {
        try await send("POST", "/v1/releases/\(id)/check", body: EmptyBody(), timeout: 180)
    }

    func stopRelease(_ id: Int) async throws -> Release {
        try await send("POST", "/v1/releases/\(id)/stop", body: EmptyBody())
    }

    func resumeRelease(_ id: Int) async throws -> Release {
        try await send("POST", "/v1/releases/\(id)/resume", body: EmptyBody())
    }

    func deleteRelease(_ id: Int) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/releases/\(id)", body: EmptyBody())
    }

    // MARK: Videos (docs/API.md, "Videos")

    /// Starts reading a YouTube video; without `conversationId` in a new chat with Aide.
    func startVideo(_ url: String, question: String? = nil, conversationId: String? = nil) async throws -> VideoStarted {
        try await send("POST", "/v1/videos", body: VideoToStart(url: url, question: question, conversationId: conversationId))
    }

    func videos(search: String? = nil) async throws -> VideoList {
        try await send("GET", "/v1/videos", query: search.map { [URLQueryItem(name: "q", value: $0)] } ?? [])
    }

    func video(_ id: String) async throws -> Video {
        try await send("GET", "/v1/videos/\(id)")
    }

    func deleteVideo(_ id: String) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/videos/\(id)", body: EmptyBody())
    }

    /// The live view's socket: an errand's page, or a site to log in to. The token goes in the header, as for
    /// every other call.
    /// `frames` false: no frames until `frames(on:)`, for the app's own drawing of the page (its `scene`).
    func browserLiveRequest(errand: Int? = nil, site: String? = nil, frames: Bool = true) throws -> URLRequest {
        var query = errand.map { [URLQueryItem(name: "errand", value: String($0))] }
            ?? [URLQueryItem(name: "site", value: site ?? "")]
        if !frames { query.append(URLQueryItem(name: "frames", value: "false")) }
        var req = try request("GET", "/v1/browser/live", query: query, auth: true, timeout: 30, body: nil)
        guard let url = req.url, var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw APIError.notConfigured
        }
        comps.scheme = comps.scheme == "https" ? "wss" : "ws"
        req.url = comps.url
        return req
    }

    /// Whether the server makes live calls (docs/API.md, "Voice calls"). An older server has no such endpoint: no.
    func voiceStatus() async throws -> VoiceStatus {
        do {
            return try await send("GET", "/v1/voice")
        } catch APIError.server(let status, _) where status == 404 || status == 405 {
            return VoiceStatus(live: false)
        }
    }

    /// The standing look's setting (docs/API.md, "The standing look"); nil when the server runs without it.
    func standingStatus() async throws -> StandingStatus? {
        do {
            return try await send("GET", "/v1/standing")
        } catch APIError.server(let status, _) where status == 404 || status == 405 {
            return nil
        }
    }

    /// The switch (on or off), or a mode by name ("on" ends the trial).
    func setStanding(enabled: Bool? = nil, mode: String? = nil) async throws -> StandingStatus {
        struct Body: Encodable { let enabled: Bool?; let mode: String? }
        return try await send("PUT", "/v1/standing", body: Body(enabled: enabled, mode: mode))
    }

    /// Live calls on or off for every device (Settings → Voice): off, the server lets its voice models go.
    func setLiveCalls(_ on: Bool) async throws -> VoiceStatus {
        struct Body: Encodable { let enabled: Bool }
        return try await send("PUT", "/v1/voice", body: Body(enabled: on))
    }

    /// A live call's socket in that chat (docs/API.md, "Voice calls"). The token goes in the header.
    func voiceCallRequest(conversationID: String) throws -> URLRequest {
        var req = try request("GET", "/v1/voice/call", query: [URLQueryItem(name: "conversation", value: conversationID)],
                              auth: true, timeout: 30, body: nil)
        guard let url = req.url, var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw APIError.notConfigured
        }
        comps.scheme = comps.scheme == "https" ? "wss" : "ws"
        req.url = comps.url
        return req
    }

    func transitSettings() async throws -> TransitSettings {
        try await send("GET", "/v1/transit/settings")
    }

    func updateTransitSettings(_ settings: TransitSettings) async throws -> TransitSettings {
        try await send("PATCH", "/v1/transit/settings", body: settings)
    }

    func digest(kind: String) async throws -> Digest {
        try await send("GET", "/v1/digest", query: [URLQueryItem(name: "kind", value: kind)])
    }

    /// A digest written again now (5–30 s). Not pushed; a wake-up one doesn't count as the day's wake-up.
    func runDigest(kind: String) async throws -> Digest {
        try await send("POST", "/v1/digest/run", body: ["kind": kind], timeout: 90)
    }

    func digestSettings() async throws -> DigestSettings {
        try await send("GET", "/v1/digest/settings")
    }

    func saveDigestSettings(_ settings: DigestSettings) async throws -> DigestSettings {
        try await send("PUT", "/v1/digest/settings", body: settings)
    }

    func habits() async throws -> [Habit] {
        let list: HabitList = try await send("GET", "/v1/habits")
        return list.habits
    }

    func addHabit(_ habit: HabitNew) async throws -> Habit {
        try await send("POST", "/v1/habits", body: habit)
    }

    func deleteHabit(_ id: Int) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/habits/\(id)", body: EmptyBody())
    }

    // MARK: Objectives

    func objectives() async throws -> ObjectivesOverview {
        try await send("GET", "/v1/objectives")
    }

    func addObjective(_ new: NewObjective) async throws -> Objective {
        try await send("POST", "/v1/objectives", body: new)
    }

    func updateObjective(_ id: String, _ patch: ObjectivePatch) async throws -> Objective {
        try await send("PATCH", "/v1/objectives/\(id)", body: patch)
    }

    /// Ticks or unticks one by hand. One tied to a reminder completes the reminder instead, which ticks it (and
    /// reaches Apple Reminders); a reminder deleted since falls back to the plain tick.
    func tickObjective(_ objective: Objective) async throws -> Objective {
        if let reminder = objective.reminderID {
            do {
                _ = try await completeReminder(reminder, completed: !objective.done)
                return try await objectives()[objective.period].objectives.first { $0.id == objective.id } ?? objective
            } catch APIError.server(404, _) {}
        }
        return try await updateObjective(objective.id, ObjectivePatch(done: !objective.done))
    }

    /// `ids` nil: all of that period's proposals. `date` is any day in the period.
    /// OKs a period's proposals (or only `ids`); those in `drop` are dropped instead.
    func acceptObjectives(period: String, date: String, ids: [String]? = nil, drop: [String]? = nil) async throws -> ObjectiveBlock {
        try await send("POST", "/v1/objectives/accept", body: ObjectivesAccept(period: period, date: date, ids: ids, drop: drop))
    }

    /// Proposes now (one model call, can take 30 s).
    func planObjectives(period: String, date: String) async throws -> ObjectiveBlock {
        try await send("POST", "/v1/objectives/plan", body: ObjectivesPlan(period: period, date: date), timeout: 120)
    }

    func checkHabit(_ id: Int, done: Bool) async throws -> Habit {
        try await send("POST", "/v1/habits/\(id)/check", body: HabitCheck(done: done))
    }

    /// A limit habit: one more today (`add` 1), or one taken back (-1).
    func countHabit(_ id: Int, add: Int = 1) async throws -> Habit {
        try await send("POST", "/v1/habits/\(id)/count", body: HabitCount(add: add))
    }

    func updateHabit(_ id: Int, _ habit: HabitNew) async throws -> Habit {
        try await send("PATCH", "/v1/habits/\(id)", body: habit)
    }

    func food(date: Date? = nil) async throws -> FoodDay {
        let query = date.map { [URLQueryItem(name: "date", value: Wire.dayString($0))] } ?? []
        return try await send("GET", "/v1/food", query: query)
    }

    /// Oldest first, every day in the range.
    func foodDays(from: Date, to: Date) async throws -> [FoodDaySummary] {
        let list: FoodDayList = try await send("GET", "/v1/food/days", query: [
            URLQueryItem(name: "from", value: Wire.dayString(from)), URLQueryItem(name: "to", value: Wire.dayString(to)),
        ])
        return list.days
    }

    /// How many days each kind of food was eaten. A few seconds when there are foods never sorted before.
    func foodGroups(from: Date, to: Date) async throws -> FoodGroups {
        try await send("GET", "/v1/food/groups", query: [
            URLQueryItem(name: "from", value: Wire.dayString(from)), URLQueryItem(name: "to", value: Wire.dayString(to)),
        ], timeout: 60)
    }

    /// Coach looks at the photos and logs the meal, which can take 30 s.
    func logFood(_ request: FoodLogRequest) async throws -> FoodLogReply {
        try await send("POST", "/v1/food/log", body: request, timeout: 300) // up to 20 photos: a day's meals
    }

    /// Every meal from `from` to `to` (local days, at most 92), oldest first: what the app writes to Apple Health.
    func meals(from: Date, to: Date) async throws -> [Meal] {
        let list: MealList = try await send("GET", "/v1/food/meals", query: [
            URLQueryItem(name: "from", value: Wire.dayString(from)), URLQueryItem(name: "to", value: Wire.dayString(to)),
        ])
        return list.meals
    }

    /// A scanned barcode: the saved food, else Open Food Facts' product (saved on the way); nil when neither has it.
    func food(barcode: String) async throws -> SavedFood? {
        let found: FoodLookup = try await send("GET", "/v1/food/barcode/\(barcode)", timeout: 30)
        return found.food
    }

    /// Reads the nutrition label in an uploaded photo (one model call, up to ~30 s) and saves it for the barcode.
    func readLabel(_ request: LabelRequest) async throws -> SavedFood {
        let found: FoodLookup = try await send("POST", "/v1/food/label", body: request, timeout: 120)
        guard let food = found.food else { throw APIError.badResponse }
        return food
    }

    /// Logs a saved food as a meal; the server adds it up, no model call.
    func logFood(_ id: Int, _ portion: FoodPortion) async throws -> Meal {
        let logged: LoggedMeal = try await send("POST", "/v1/food/foods/\(id)/log", body: portion)
        return logged.meal
    }

    /// What the user eats (with `query`, any saved food matching it) and meals of several items, most had first;
    /// with `latest`, every food as it was had, newest first (no meals).
    func recentFoods(query: String = "", latest: Bool = false) async throws -> RecentFoods {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var items = q.isEmpty ? [] : [URLQueryItem(name: "q", value: q)]
        if latest {
            items += [URLQueryItem(name: "order", value: "latest"), URLQueryItem(name: "limit", value: "100")]
        }
        return try await send("GET", "/v1/food/recent", query: items)
    }

    /// Several saved foods as one meal; the server adds them up, no model call.
    func logFoods(_ request: FoodsLogRequest) async throws -> Meal {
        let logged: LoggedMeal = try await send("POST", "/v1/food/foods/log", body: request)
        return logged.meal
    }

    /// The same meal again, now (or on the portion's date); grams are ignored.
    func mealAgain(_ id: Int, _ when: FoodPortion) async throws -> Meal {
        let logged: LoggedMeal = try await send("POST", "/v1/food/meals/\(id)/again", body: when)
        return logged.meal
    }

    func updateMeal(_ id: Int, _ changes: MealChanges) async throws -> Meal {
        try await send("PATCH", "/v1/food/meals/\(id)", body: changes)
    }

    func deleteMeal(_ id: Int) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/food/meals/\(id)", body: EmptyBody())
    }

    func foodGoals() async throws -> FoodGoals {
        try await send("GET", "/v1/food/goals")
    }

    func saveFoodGoals(_ goals: FoodGoals) async throws -> FoodGoals {
        try await send("PUT", "/v1/food/goals", body: goals)
    }

    func foodTargets() async throws -> FoodTargets {
        try await send("GET", "/v1/food/targets")
    }

    func saveFoodTargets(_ targets: FoodTargets) async throws -> FoodTargets {
        try await send("PUT", "/v1/food/targets", body: targets)
    }

    /// Coach's proposal from the profile, Apple Health and the food log: one model call, up to ~30 s.
    func proposeFoodTargets(answers: [TargetsAnswers.Answer] = []) async throws -> TargetsProposal {
        try await send("POST", "/v1/food/targets/propose", body: TargetsAnswers(answers: answers), timeout: 120)
    }

    func uploadHealthDays(_ days: [HealthDay]) async throws -> HealthUploadResult {
        try await send("POST", "/v1/health/days", body: HealthUpload(days: days), timeout: 60)
    }

    /// The last 30 days the server has, newest first.
    /// Newest first; the last 30 days, or since `from`.
    func healthDays(from: Date? = nil) async throws -> [HealthDayReading] {
        let query = from.map { [URLQueryItem(name: "from", value: Wire.dayString($0))] } ?? []
        let list: HealthDayList = try await send("GET", "/v1/health/days", query: query)
        return list.days
    }

    /// Sleep, Recovery and Strain for a day (today by default), with what they're made of.
    func healthScores(date: Date? = nil) async throws -> HealthScores {
        let query = date.map { [URLQueryItem(name: "date", value: Wire.dayString($0))] } ?? []
        return try await send("GET", "/v1/health/scores", query: query)
    }

    /// The three scores for each of `days` days up to `to`, newest first.
    func healthScoreHistory(days: Int = 30, to: Date? = nil) async throws -> [ScoreDay] {
        var query = [URLQueryItem(name: "days", value: String(days))]
        if let to { query.append(URLQueryItem(name: "to", value: Wire.dayString(to))) }
        let history: ScoreHistory = try await send("GET", "/v1/health/scores/history", query: query)
        return history.days
    }

    /// Coach's take on one of the day's scores (`sleep`, `recovery`, `strain`): one model call, so it can take a while.
    func healthInsight(kind: String, date: Date) async throws -> HealthInsight {
        try await send("POST", "/v1/health/insight",
                       body: HealthInsightRequest(kind: kind, date: Wire.dayString(date)), timeout: 120)
    }

    /// The weight readings for `days` days back, the trend, and what was logged through Aide (docs/API.md, Weight).
    func weight(days: Int = 90) async throws -> WeightList {
        try await send("GET", "/v1/health/weight", query: [URLQueryItem(name: "days", value: String(days))])
    }

    func logWeight(_ kg: Double) async throws -> WeightLogged {
        try await send("POST", "/v1/health/weight", body: WeightIn(kg: kg))
    }

    func deleteWeight(_ id: Int) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/health/weight/\(id)", body: EmptyBody())
    }

    // MARK: Finance (docs/API.md, "Finance")

    /// A Wallet tap (the Log payment intent) or one typed in. Told twice within 3 minutes, it's the same one.
    func logPayment(_ payment: PaymentIn) async throws -> Payment {
        let r: PaymentResponse = try await send("POST", "/v1/finance/payments", body: payment)
        return r.payment
    }

    func payments(limit: Int = 50, before: String? = nil, category: String? = nil) async throws -> PaymentList {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let before { query.append(URLQueryItem(name: "before", value: before)) }
        if let category { query.append(URLQueryItem(name: "category", value: category)) }
        return try await send("GET", "/v1/finance/payments", query: query)
    }

    func payment(_ id: Int) async throws -> PaymentDetail {
        try await send("GET", "/v1/finance/payments/\(id)")
    }

    func updatePayment(_ id: Int, _ patch: PaymentPatch) async throws -> Payment {
        let r: PaymentResponse = try await send("PATCH", "/v1/finance/payments/\(id)", body: patch)
        return r.payment
    }

    func deletePayment(_ id: Int) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/finance/payments/\(id)", body: EmptyBody())
    }

    /// `month` as `2026-10`; nil is this month.
    func financeMonth(_ month: String? = nil) async throws -> FinanceMonth {
        try await send("GET", "/v1/finance/month", query: month.map { [URLQueryItem(name: "month", value: $0)] } ?? [])
    }

    func financeAccounts() async throws -> AccountList {
        try await send("GET", "/v1/finance/accounts")
    }

    // Banks (docs/API.md, "Banks"): linked through Enable Banking, read-only.

    func banks() async throws -> BankList {
        try await send("GET", "/v1/finance/banks")
    }

    func availableBanks(country: String = "IT") async throws -> [AvailableBank] {
        let r: AvailableBanks = try await send("GET", "/v1/finance/banks/available",
                                               query: [URLQueryItem(name: "country", value: country)])
        return r.banks
    }

    /// The bank's login page; it ends on `aide://money/banks?linked=<id>` (or `?error=`).
    func linkBank(_ link: BankLinkIn) async throws -> URL {
        let r: BankLinkStart = try await send("POST", "/v1/finance/banks/link", body: link)
        guard let url = URL(string: r.url) else { throw APIError.badResponse }
        return url
    }

    /// Reads the linked banks now (the user is here, so it doesn't use up the bank's 4 reads a day).
    func syncBanks(force: Bool = false) async throws -> BankSync {
        try await send("POST", "/v1/finance/banks/sync",
                       query: force ? [URLQueryItem(name: "force", value: "true")] : [], body: EmptyBody(), timeout: 90)
    }

    /// Hides an account from Money's accounts and total, or shows it again.
    func setAccountHidden(_ id: Int, _ hidden: Bool) async throws -> FinanceAccount {
        struct Patch: Encodable { let hidden: Bool }
        let r: AccountResponse = try await send("PATCH", "/v1/finance/accounts/\(id)", body: Patch(hidden: hidden))
        return r.account
    }

    /// The credit card only: what's owed on it now (following starts from now) and its last 4 digits, each optional.
    func setCardOwed(_ id: Int, owed: Double?, last4: String?) async throws -> FinanceAccount {
        struct Patch: Encodable { let owed: Double?; let last4: String? }
        let r: AccountResponse = try await send("PATCH", "/v1/finance/accounts/\(id)", body: Patch(owed: owed, last4: last4))
        return r.account
    }

    func unlinkBank(_ id: Int) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/finance/banks/\(id)", body: EmptyBody())
    }

    func subscriptions() async throws -> SubscriptionList {
        try await send("GET", "/v1/finance/subscriptions")
    }

    func setSubscription(_ body: SubscriptionIn) async throws -> SubscriptionList {
        try await send("PUT", "/v1/finance/subscriptions", body: body)
    }

    func budget() async throws -> FinanceBudget {
        try await send("GET", "/v1/finance/budget")
    }

    func setBudget(_ budget: BudgetIn) async throws -> FinanceBudget {
        try await send("PUT", "/v1/finance/budget", body: budget)
    }

    func wake(_ request: WakeRequest) async throws -> WakeResult {
        try await send("POST", "/v1/wake", body: request)
    }

    func today(date: Date? = nil) async throws -> TodayResponse {
        let query = date.map { [URLQueryItem(name: "date", value: Wire.dayString($0))] } ?? []
        return try await send("GET", "/v1/today", query: query)
    }

    /// Every calendar's events for `days` days from a local day (docs/API.md, "Events and plans").
    func events(from day: Date, days: Int = 7) async throws -> [CalendarEvent] {
        let list: EventsResponse = try await send("GET", "/v1/events", query: [
            URLQueryItem(name: "from", value: Wire.dayString(day)), URLQueryItem(name: "days", value: String(days)),
        ])
        return list.events
    }

    /// The user's own move: date-times, or for an all-day event its first and last day.
    func moveEvent(_ id: String, start: String, end: String) async throws -> CalendarEvent {
        try await send("PATCH", "/v1/events/\(id)", body: EventMoveBody(start: start, end: end))
    }

    func deleteEvent(_ id: String) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/events/\(id)", body: EmptyBody())
    }

    /// A plan's items into the calendar (the tap is the confirmation); `items` nil: all still proposed.
    func addPlan(_ plan: String, items: [String]?) async throws -> [CalendarEvent] {
        let r: EventsResponse = try await send("POST", "/v1/plans/\(plan)/add", body: PlanItemsBody(items: items))
        return r.events
    }

    func dropPlan(_ plan: String, items: [String]?) async throws -> [CalendarEvent] {
        let r: EventsResponse = try await send("POST", "/v1/plans/\(plan)/drop", body: PlanItemsBody(items: items))
        return r.events
    }

    func syncReminders(cursor: String?, changes: [ReminderChange], lists: [String] = [],
                       defaultList: String? = nil) async throws -> SyncResponse {
        try await send("POST", "/v1/reminders/sync",
                       body: SyncRequest(cursor: cursor, changes: changes, lists: lists, defaultList: defaultList), timeout: 60)
    }

    func registerDevice(_ device: DeviceRegistration) async throws {
        let _: OKResponse = try await send("POST", "/v1/devices", body: device)
    }

    func testPush() async throws -> PushTestResult {
        try await send("POST", "/v1/devices/test", body: EmptyBody())
    }

    // MARK: Widgets and Live Activities (docs/API.md)

    /// The Today widget's tick box: the server marks it and the next sync ticks it in Apple Reminders.
    func completeReminder(_ id: String, completed: Bool = true) async throws -> Reminder {
        try await send("POST", "/v1/reminders/\(id)/complete", body: ReminderCompletion(completed: completed))
    }

    /// Boards for the stops nearest the phone's last fix.
    func nearbyDepartures() async throws -> NearbyBoards {
        try await send("GET", "/v1/transit/nearby")
    }

    /// Tonight's bedtime plan, its settings, the learnt wake times and the last nights against their plans.
    func bedtime() async throws -> BedtimeOverview {
        try await send("GET", "/v1/health/bedtime")
    }

    func saveBedtimeSettings(_ settings: BedtimeSettings) async throws -> BedtimeOverview {
        try await send("PATCH", "/v1/health/bedtime/settings", body: settings)
    }

    /// What the nudges need now (docs/API.md, "Nudges"): tonight's bedtime steps, the next day's events, the Work list.
    func nudges() async throws -> NudgePlan {
        try await send("GET", "/v1/nudges")
    }

    /// A nudge shown, or its answer (the same key again).
    func logNudge(_ nudge: NudgeLog) async throws {
        let _: NudgeKept = try await send("POST", "/v1/nudges", body: nudge)
    }

    func liveSettings() async throws -> LiveSettings {
        try await send("GET", "/v1/live/settings")
    }

    func updateLiveSettings(_ settings: LiveSettings) async throws -> LiveSettings {
        try await send("PATCH", "/v1/live/settings", body: settings)
    }

    /// A push-to-start token for one kind of Live Activity (`tram`, `agent`, `event`, `lock`, `bedtime`, `focus`).
    func registerLiveToken(kind: String, token: String, environment: String) async throws {
        let _: OKResponse = try await send("POST", "/v1/live/tokens",
                                           body: LiveToken(kind: kind, token: token, environment: environment))
    }

    func deleteLiveToken(kind: String) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/live/tokens/\(kind)")
    }

    /// One activity's update token, by the key in its attributes.
    func registerLiveActivity(key: String, token: String, environment: String) async throws {
        let _: OKResponse = try await send("POST", "/v1/live/activities",
                                           body: LiveActivityToken(key: key, token: token, environment: environment))
    }

    func deleteLiveActivity(key: String) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/live/activities/\(key)") // URLComponents escapes it
    }

    /// A GET's body as it came, after the status check: the widgets keep it to draw from when the server is away.
    func raw(_ path: String, query: [URLQueryItem] = []) async throws -> Data {
        let (data, http) = try await fetch(try request("GET", path, query: query, auth: true, timeout: 20, body: nil))
        try check(data, http)
        return data
    }

    // MARK: Passwords (docs/API.md, "Passwords"): write-only, no answer holds a password

    func passwords() async throws -> PasswordList {
        try await send("GET", "/v1/passwords")
    }

    func addPassword(_ entry: NewPassword) async throws -> SavedPassword {
        try await send("POST", "/v1/passwords", body: entry)
    }

    func changePassword(_ id: String, _ change: PasswordChange) async throws -> SavedPassword {
        try await send("PATCH", "/v1/passwords/\(id)", body: change)
    }

    func deletePassword(_ id: String) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/passwords/\(id)", body: EmptyBody())
    }

    // MARK: Esse3 (docs/API.md, "Esse3")

    func esse3() async throws -> Esse3Status {
        try await send("GET", "/v1/esse3")
    }

    /// Reads Esse3 now (unless it was read in the last 10 min): slow, ~5–15 s.
    func readEsse3() async throws -> Esse3Status {
        try await send("POST", "/v1/esse3/read", body: EmptyBody(), timeout: 60)
    }

    func moodle() async throws -> MoodleStatus {
        try await send("GET", "/v1/moodle")
    }

    func moodleLogin() async throws -> MoodleLogin {
        try await send("POST", "/v1/moodle/login", body: EmptyBody())
    }

    /// The address the login ended on; the server checks it and keeps the token. It also syncs, so it can be slow.
    func moodleConnect(_ url: String) async throws -> MoodleStatus {
        try await send("POST", "/v1/moodle/connect", body: MoodleConnect(url: url), timeout: 60)
    }

    func moodleLogout() async throws -> MoodleStatus {
        try await send("DELETE", "/v1/moodle", body: EmptyBody())
    }

    /// Starts a sync in the background; `lastSync` changes when it's done.
    func moodleSync() async throws -> MoodleStatus {
        try await send("POST", "/v1/moodle/sync", body: EmptyBody())
    }

    func matchMoodleCourse(_ id: Int, course: Int?) async throws -> MoodleCourse {
        try await send("PATCH", "/v1/moodle/courses/\(id)", body: MoodleMatch(course: course))
    }

    /// The Study tab's answers are kept ("study", "study-reviews", "study-plan", "study-plans", "study-now"), so the
    /// tab opens on the last ones while it asks again (`StudyView.seed`).
    func study() async throws -> StudyOverview {
        try await remembered("study", "/v1/study")
    }

    func notebook(course: Int) async throws -> NotebookStatus {
        try await send("GET", "/v1/notebook", query: [URLQueryItem(name: "course", value: String(course))])
    }

    // MARK: Study (docs/API.md, "Study", "Study files", "Notebook")

    /// Notes as the app shows them: the maths as LaTeX (`MathFormula` on its own lines, `MathText` in sentences).
    private static let readable = ["plain", "latex", "inline"].map { URLQueryItem(name: $0, value: "true") }

    /// The notebook as the Study tab shows it: inline maths as Unicode, formulas on their own lines as LaTeX, links as text.
    func notebookPage(course: Int) async throws -> NotebookStatus {
        try await send("GET", "/v1/notebook", query: [URLQueryItem(name: "course", value: String(course))] + Self.readable)
    }

    func startNotebook(course: Int) async throws -> NotebookStatus {
        try await send("POST", "/v1/notebook", query: [URLQueryItem(name: "course", value: String(course))],
                       body: EmptyBody())
    }

    /// The formula sheet, as markdown.
    func formulas(course: Int) async throws -> String {
        let sheet: FormulaSheet = try await send("GET", "/v1/notebook/formulas",
                                                 query: [URLQueryItem(name: "course", value: String(course))] + Self.readable)
        return sheet.body
    }

    func exerciseSets(course: Int) async throws -> [ExerciseSet] {
        let list: ExerciseSetList = try await send("GET", "/v1/notebook/exercises",
                                                   query: [URLQueryItem(name: "course", value: String(course))])
        return list.sets
    }

    /// A topic's exercises, as markdown with the solutions folded.
    func exercises(_ id: String) async throws -> String {
        let set: ExerciseSet = try await send("GET", "/v1/exercises/\(id)",
                                              query: Self.readable)
        return set.body ?? ""
    }

    /// Exercises for the topics given, or every written one; Professor writes them in the background.
    func writeExercises(course: Int, topics: [String]? = nil) async throws -> NotebookStatus {
        try await send("POST", "/v1/notebook/exercises", query: [URLQueryItem(name: "course", value: String(course))],
                       body: ExercisesBody(topics: topics))
    }

    func topic(_ id: String) async throws -> TopicPage {
        try await send("GET", "/v1/topics/\(id)", query: Self.readable)
    }

    /// `items` nil: all of them.
    func applyProposal(_ id: String, items: [Int]?) async throws -> NotebookProposal {
        try await send("POST", "/v1/proposals/\(id)/apply", body: ProposalApplyBody(items: items))
    }

    func declineProposal(_ id: String) async throws -> NotebookProposal {
        try await send("POST", "/v1/proposals/\(id)/decline", body: EmptyBody())
    }

    /// Who writes the notes: the user's Claude plan or OpenRouter (docs/API.md, "Who writes the notes").
    func notesWriter() async throws -> NotesWriter {
        try await send("GET", "/v1/writer")
    }

    func setNotesWriter(_ engine: String) async throws -> NotesWriter {
        try await send("PUT", "/v1/writer", body: WriterChoice(engine: engine))
    }

    /// Routines, watches, digests, drafts and chat titles: "claude" or "openrouter".
    func setBackgroundWorker(_ engine: String) async throws -> NotesWriter {
        try await send("PUT", "/v1/writer", body: WriterChoice(background: engine))
    }

    /// The answer to a job paused on the plan's limit: "wait" or "openrouter".
    func decideWriter(_ use: String) async throws -> NotesWriter {
        try await send("POST", "/v1/writer/decide", body: WriterDecision(use: use))
    }

    func findFigures(course: Int) async throws -> NotebookStatus {
        try await send("POST", "/v1/notebook/figures", query: [URLQueryItem(name: "course", value: String(course))],
                       body: EmptyBody())
    }

    func lectures(course: Int) async throws -> [Lecture] {
        let list: LectureList = try await send("GET", "/v1/lectures",
                                               query: [URLQueryItem(name: "course", value: String(course))])
        return list.lectures
    }

    func lecture(_ id: String) async throws -> Lecture {
        try await send("GET", "/v1/lectures/\(id)", query: Self.readable)
    }

    func file(_ id: String) async throws -> StudyFile {
        try await send("GET", "/v1/files/\(id)")
    }

    func files(course: Int) async throws -> [StudyFile] {
        let list: StudyFileList = try await send("GET", "/v1/files",
                                                 query: [URLQueryItem(name: "course", value: String(course))])
        return list.files
    }

    /// Puts a file in its course's Sheets (a summary or formula sheet), or takes it out.
    func setSheet(_ id: String, _ on: Bool) async throws -> StudyFile {
        try await send("PATCH", "/v1/files/\(id)", body: SheetChange(sheet: on))
    }

    func courseChat(_ course: Int) async throws -> String {
        let chat: CourseChat = try await send("POST", "/v1/study/courses/\(course)/chat", body: EmptyBody())
        return chat.conversationId
    }

    private struct SheetChange: Encodable { let sheet: Bool }

    /// A file's PDF, or one page of it drawn as a JPEG (a figure in the notes), kept in memory once fetched.
    func fileData(_ id: String, page: Int? = nil) async throws -> Data {
        let path = page.map { "/v1/files/\(id)/pages/\($0)" } ?? "/v1/files/\(id)/pdf"
        if let data = fileCache.object(forKey: path as NSString) { return data as Data }
        var req = try request("GET", path, query: [], auth: true, timeout: 120, body: nil)
        req.setValue(page == nil ? "application/pdf" : "image/jpeg", forHTTPHeaderField: "Accept")
        let (data, http) = try await fetch(req)
        try check(data, http)
        fileCache.setObject(data as NSData, forKey: path as NSString, cost: data.count)
        return data
    }

    /// A PDF from Files into the course's material.
    func uploadPDF(_ file: URL, name: String, course: Int) async throws -> StudyFile {
        var req = try request("POST", "/v1/files", query: [URLQueryItem(name: "course", value: String(course)),
                                                           URLQueryItem(name: "name", value: name)],
                              auth: true, timeout: 600, body: nil)
        req.setValue("application/pdf", forHTTPHeaderField: "Content-Type")
        return try await upload(req, file)
    }

    /// A PDF from a course folder on the Mac (#73): the File it already was when the course has it (`duplicate`).
    func uploadFolderPDF(_ file: URL, name: String, course: Int) async throws -> StudyFile {
        var req = try request("POST", "/v1/files", query: [URLQueryItem(name: "course", value: String(course)),
                                                           URLQueryItem(name: "name", value: name),
                                                           URLQueryItem(name: "from", value: "folder")],
                              auth: true, timeout: 600, body: nil)
        req.setValue("application/pdf", forHTTPHeaderField: "Content-Type")
        return try await upload(req, file)
    }

    /// A PDF for a message in a chat (#78): a course chat's goes into that course's material, any other's stays the
    /// chat's. Its id goes with the message (`chatLive`'s `files`).
    func uploadChatPDF(_ file: URL, name: String, conversationID: String) async throws -> StudyFile {
        var req = try request("POST", "/v1/files", query: [URLQueryItem(name: "conversation_id", value: conversationID),
                                                           URLQueryItem(name: "name", value: name)],
                              auth: true, timeout: 600, body: nil)
        req.setValue("application/pdf", forHTTPHeaderField: "Content-Type")
        return try await upload(req, file)
    }

    /// A lecture recording from Files: transcribed and written up on the server.
    /// `course` nil: the server files it by the timetable event on at `recordedAt`.
    func uploadRecording(_ file: URL, type: String, course: Int?, recordedAt: Date) async throws -> Lecture {
        let when = ISO8601DateFormatter().string(from: recordedAt) // UTC, with Z
        var query = [URLQueryItem(name: "recorded_at", value: when)]
        if let course { query.append(URLQueryItem(name: "course", value: String(course))) }
        var req = try request("POST", "/v1/lectures", query: query,
                              auth: true, timeout: 1800, body: nil)
        req.setValue(type, forHTTPHeaderField: "Content-Type")
        return try await upload(req, file)
    }

    /// Sends a file as the raw body, from disk: a recording can be hundreds of MB.
    private func upload<T: Decodable>(_ req: URLRequest, _ file: URL) async throws -> T {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.upload(for: req, fromFile: file)
        } catch let error as URLError {
            throw APIError.transport(Self.describe(error))
        }
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        return try decode(data, http)
    }

    /// Review sessions not yet over, soonest first.
    /// Not yet over, soonest first; every course's without one.
    func reviewSessions(course: Int? = nil) async throws -> [ReviewSession] {
        if course == nil {
            let list: ReviewSessionList = try await remembered("study-reviews", "/v1/reviews")
            return list.sessions
        }
        let list: ReviewSessionList = try await send("GET", "/v1/reviews",
                                                     query: course.map { [URLQueryItem(name: "course", value: String($0))] } ?? [])
        return list.sessions
    }

    func examPlan(fresh: Bool = false) async throws -> ExamPlan {
        if !fresh { return try await remembered("study-plan", "/v1/study/plan") }
        return try await send("GET", "/v1/study/plan", query: [URLQueryItem(name: "fresh", value: "true")])
    }

    func changePlan(course: Int, _ change: PlanCourseChange) async throws -> ExamPlan {
        try await send("PUT", "/v1/study/plan/courses/\(course)", body: change)
    }

    func studySettings() async throws -> StudySettings {
        try await send("GET", "/v1/study/settings")
    }

    func setStudySettings(_ settings: StudySettings) async throws -> StudySettings {
        try await send("PATCH", "/v1/study/settings", body: settings)
    }

    func courseDates(course: Int) async throws -> CourseDates {
        try await send("GET", "/v1/study/courses/\(course)/dates", query: Self.archived)
    }

    func addCourseDate(course: Int, _ date: CourseDateBody) async throws -> CourseDates {
        try await send("POST", "/v1/study/courses/\(course)/dates", query: Self.archived, body: date)
    }

    /// The user's version, kept through Professor's later reads.
    func updateCourseDate(course: Int, id: String, _ date: CourseDateBody) async throws -> CourseDates {
        try await send("PATCH", "/v1/study/courses/\(course)/dates/\(id)", query: Self.archived, body: date)
    }

    /// Professor's stays hidden; the user's own is deleted.
    func deleteCourseDate(course: Int, id: String) async throws -> CourseDates {
        try await send("DELETE", "/v1/study/courses/\(course)/dates/\(id)", query: Self.archived)
    }

    /// The course page keeps the exams not being taken, in their own fold.
    private static let archived = [URLQueryItem(name: "archived", value: "true")]

    /// Not taking this exam: archived with its sign-up dates, until brought back.
    func archiveDate(course: Int, id: String) async throws -> CourseDates {
        try await send("POST", "/v1/study/courses/\(course)/dates/\(id)/archive", body: EmptyBody())
    }

    func unarchiveDate(course: Int, id: String) async throws -> CourseDates {
        try await send("DELETE", "/v1/study/courses/\(course)/dates/\(id)/archive")
    }

    /// Books the Esse3 session now, or as soon as its sign-up opens (~5–20 s when open). A refusal is
    /// `APIError.server(409, …)` with Esse3's reason.
    func signUp(exam id: String) async throws -> Esse3Signup {
        let reply: SignupReply = try await send("POST", "/v1/esse3/exams/\(id)/signup", body: EmptyBody(), timeout: 90)
        return reply.signup
    }

    /// Unbooks it on Esse3, or drops the wish.
    func cancelSignUp(exam id: String) async throws -> Esse3Signup {
        let reply: SignupReply = try await send("DELETE", "/v1/esse3/exams/\(id)/signup", timeout: 90)
        return reply.signup
    }

    /// Professor reads the course's page and files for its dates again.
    func readCourseDates(course: Int) async throws -> CourseDates {
        try await send("POST", "/v1/study/courses/\(course)/dates/read", query: Self.archived, body: EmptyBody())
    }

    /// Takes it off the calendar.
    func cancelReviewSession(_ id: String) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/reviews/\(id)", body: EmptyBody())
    }

    /// What the course's practice rounds show: by topic, and the questions missed most.
    func quizMisses(course: Int) async throws -> QuizMisses {
        try await send("GET", "/v1/quizzes/misses", query: [URLQueryItem(name: "course", value: String(course))])
    }

    func quizBank(course: Int) async throws -> QuizBank {
        try await send("GET", "/v1/quizzes", query: [URLQueryItem(name: "course", value: String(course))])
    }

    /// `count` multiple-choice questions, then `cards` flashcards and `exercises` of the course's own.
    func startQuiz(course: Int, count: Int, cards: Int = 0, exercises: Int = 0, minutes: Int?) async throws -> Quiz {
        try await send("POST", "/v1/quizzes", body: QuizStartBody(course: course, count: count, cards: cards,
                                                                  exercises: exercises, minutes: minutes))
    }

    /// One question answered while taking it: it comes back with its key, and the answer is final (in a study
    /// session it can be checked again, and an open answer comes back marked).
    func checkQuiz(_ id: String, n: Int, answer: QuizAnswer?, seconds: Double? = nil) async throws -> QuizQuestion {
        try await send("POST", "/v1/quizzes/\(id)/check", body: QuizCheckBody(n: n, answer: answer, seconds: seconds))
    }

    /// A study session: untimed, in a shuffled order, `write` flashcards answered in words.
    // MARK: Focus sessions (docs/API.md, "Focus sessions")

    func focusSessions(days: Int = 7, course: Int? = nil) async throws -> FocusList {
        var query = [URLQueryItem(name: "days", value: String(days))]
        if let course { query.append(URLQueryItem(name: "course", value: String(course))) }
        return try await send("GET", "/v1/focus", query: query)
    }

    func startFocus(_ body: FocusStartBody) async throws -> FocusSession {
        try await send("POST", "/v1/focus", body: body)
    }

    func focusSession(_ id: String) async throws -> FocusSession {
        try await send("GET", "/v1/focus/\(id)")
    }

    /// Ends it early: a reason during a round, or an emergency pass for a strict one; nothing during a break.
    func endFocus(_ id: String, reason: String?, pass: Bool = false) async throws -> FocusSession {
        try await send("POST", "/v1/focus/\(id)/end", body: FocusEndBody(reason: reason, pass: pass ? true : nil))
    }

    /// The check after it: how many of the questions were right the first time.
    func checkFocus(_ id: String, right: Int, total: Int) async throws -> FocusSession {
        try await send("POST", "/v1/focus/\(id)/check", body: FocusCheckBody(right: right, total: total))
    }

    func startStudy(course: Int, count: Int, cards: Int, write: Int, exercises: Int,
                    topics: [String]?) async throws -> Quiz {
        try await send("POST", "/v1/quizzes", body: QuizStartBody(course: course, count: count, cards: cards,
                                                                  exercises: exercises, topics: topics, kind: "study",
                                                                  write: write))
    }

    /// The Due today deck: what spaced repetition has due in the course, then new ones (409 when there's nothing).
    /// `new: false` for what's due alone, `limit` for fewer (Study now's warm-up).
    func startDue(course: Int, new: Bool? = nil, limit: Int? = nil) async throws -> Quiz {
        try await send("POST", "/v1/quizzes", body: QuizStartBody(course: course, kind: "study", due: true,
                                                                  new: new, limit: limit))
    }

    /// Study now: one round for the nearest exam's course, or this one (409 when there are no notes to study).
    func studyNow(course: Int? = nil) async throws -> StudyRound {
        if course == nil { return try await remembered("study-now", "/v1/study/now") }
        var query: [URLQueryItem] = []
        if let course { query.append(URLQueryItem(name: "course", value: "\(course)")) }
        return try await send("GET", "/v1/study/now", query: query)
    }

    // MARK: Study plans

    /// The courses' study plans (or this course's), the nearest exam first.
    func studyPlans(course: Int? = nil) async throws -> [StudyPlan] {
        if course == nil {
            let r: StudyPlans = try await remembered("study-plans", "/v1/study/plans")
            return r.plans
        }
        var query: [URLQueryItem] = []
        if let course { query.append(URLQueryItem(name: "course", value: "\(course)")) }
        let r: StudyPlans = try await send("GET", "/v1/study/plans", query: query)
        return r.plans
    }

    /// A plan for the course's next exam, spread from today (409 with no exam ahead).
    func makeStudyPlan(course: Int, mocks: Int? = nil) async throws -> StudyPlan {
        try await send("POST", "/v1/study/plans", body: MakePlanBody(course: course, mocks: mocks))
    }

    /// Tick an item by hand, or give it back to what was done (`nil`).
    func markPlanItem(plan: String, key: String, done: Bool?) async throws -> StudyPlan {
        try await send("PUT", "/v1/study/plans/\(plan)/items/\(key)", body: MarkPlanBody(done: done))
    }

    func catchUpPlan(_ plan: String) async throws -> StudyPlan {
        try await send("POST", "/v1/study/plans/\(plan)/catch-up", body: EmptyBody())
    }

    func deleteStudyPlan(_ plan: String) async throws {
        let _: OKResponse = try await send("DELETE", "/v1/study/plans/\(plan)", body: EmptyBody())
    }

    private struct MakePlanBody: Encodable { let course: Int; let mocks: Int? }

    /// `done` sent even when nil (null: back to what was done).
    private struct MarkPlanBody: Encodable {
        let done: Bool?
        enum CodingKeys: String, CodingKey { case done }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(done, forKey: .done)
        }
    }

    // MARK: Lessons

    /// A course's lessons in order, and the one to learn next.
    func lessonPath(course: Int) async throws -> LessonPath {
        try await send("GET", "/v1/lessons", query: [URLQueryItem(name: "course", value: "\(course)")])
    }

    /// `lang`: in that language when it's been translated (`Lesson.lang` says), else as written.
    func lesson(topic: String, lang: String? = nil) async throws -> Lesson {
        try await send("GET", "/v1/topics/\(topic)/lesson", query: Self.readable(lang))
    }

    /// The topic's lesson, written first when there's none (or `again`); `restart` goes through it from the start.
    func startLesson(topic: String, again: Bool = false, restart: Bool = false, lang: String? = nil) async throws -> Lesson {
        try await send("POST", "/v1/topics/\(topic)/lesson", query: Self.readable(lang),
                       body: LessonStartBody(again: again, restart: restart))
    }

    /// The lesson translated (once, then kept): it waits while that's done, ~15–30 s.
    func translateLesson(_ id: String, lang: String) async throws -> Lesson {
        try await send("POST", "/v1/lessons/\(id)/translate", query: Self.readable,
                       body: ["lang": lang], timeout: 150)
    }

    private static func readable(_ lang: String?) -> [URLQueryItem] {
        readable + (lang.map { [URLQueryItem(name: "lang", value: $0)] } ?? [])
    }

    /// A step read aloud by ElevenLabs, an MP3 (`part`: "body" or "again"): made the first time (~1–3 s), then kept.
    /// `503` when it isn't set up on the server: read with the device's voice then.
    func lessonSpeech(_ id: String, step: Int, part: String = "body", check number: Int? = nil, lang: String? = nil) async throws -> Data {
        var query = [URLQueryItem(name: "step", value: String(step)), URLQueryItem(name: "part", value: part)]
        if let number { query.append(URLQueryItem(name: "check", value: String(number))) }
        if let lang { query.append(URLQueryItem(name: "lang", value: lang)) }
        var req = try request("GET", "/v1/lessons/\(id)/speech", query: query, auth: true, timeout: 60, body: nil)
        // Never the phone's URL cache: a step's text can change under the same address (the server keeps the MP3s).
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, http) = try await fetch(req)
        try check(data, http)
        return data
    }

    /// The whole lesson to listen to: made on the server the first time (~10-30 s), then kept.
    func lessonAudio(_ id: String, lang: String? = nil) async throws -> LessonAudio {
        try await send("GET", "/v1/lessons/\(id)/audio", query: lang.map { [URLQueryItem(name: "lang", value: $0)] } ?? [],
                       timeout: 180)
    }

    /// The whole lesson's MP3, at the `url` `lessonAudio` gave.
    func lessonAudioFile(_ path: String) async throws -> Data {
        let req = try request("GET", path, query: [], auth: true, timeout: 180, body: nil)
        let (data, http) = try await fetch(req)
        try check(data, http)
        return data
    }

    func lessonProgress(_ id: String, at: Int) async throws -> LessonBrief {
        try await send("POST", "/v1/lessons/\(id)/progress", body: LessonProgressBody(at: at))
    }

    /// A voice round's answer as it was said (docs/API.md "Lessons"): `422` when it isn't clear which option.
    func checkLessonSpoken(_ id: String, step: Int, check: Int, spoken: String, lang: String? = nil) async throws -> LessonCheckResult {
        try await send("POST", "/v1/lessons/\(id)/check/spoken", query: Self.readable(lang),
                       body: LessonSpokenBody(step: step, check: check, spoken: spoken), timeout: 30)
    }

    func checkLesson(_ id: String, step: Int, check: Int, answer: String, lang: String? = nil) async throws -> LessonCheckResult {
        try await send("POST", "/v1/lessons/\(id)/check", query: Self.readable(lang),
                       body: LessonCheckBody(step: step, check: check, answer: answer), timeout: 60)
    }

    func askLesson(_ id: String, step: Int, question: String, history: [LessonQA]) async throws -> String {
        let answer: LessonAnswer = try await send("POST", "/v1/lessons/\(id)/ask", query: Self.readable,
                                                  body: LessonAskBody(step: step, question: question, history: history),
                                                  timeout: 90)
        return answer.answer
    }

    /// Ask Professor about a passage or the open file (#64, #65): the thread with the new answer last.
    func ask(_ body: AskBody) async throws -> AskThread {
        try await send("POST", "/v1/study/ask", query: Self.readable, body: body, timeout: 90)
    }

    func finishLesson(_ id: String, explanation: String?, lang: String? = nil) async throws -> Lesson {
        try await send("POST", "/v1/lessons/\(id)/finish", query: Self.readable(lang),
                       body: LessonFinishBody(explanation: explanation), timeout: 90)
    }

    /// A study session's open answer: right or not, as the user says, over the model's mark.
    func markQuiz(_ id: String, n: Int, correct: Bool) async throws -> QuizQuestion {
        try await send("POST", "/v1/quizzes/\(id)/mark", body: QuizMarkBody(n: n, correct: correct))
    }

    /// A mock exam, with its own time and scoring.
    func startMock(course: Int, mock: String) async throws -> Quiz {
        try await send("POST", "/v1/quizzes", body: QuizStartBody(course: course, mock: mock))
    }

    func quiz(_ id: String) async throws -> Quiz {
        try await send("GET", "/v1/quizzes/\(id)")
    }

    /// The quiz's questions in `lang` ("it"): translated the first time (~20 s), then kept.
    func translateQuiz(_ id: String, lang: String) async throws -> QuizTranslation {
        try await send("POST", "/v1/quizzes/\(id)/translate", body: ["lang": lang], timeout: 150)
    }

    /// Kept on the device, so the Study page's rounds card shows with no server (`cached("mocks-<course>")`).
    func mocks(course: Int) async throws -> [MockExam] {
        let list: MockExamList = try await remembered("mocks-\(course)", "/v1/notebook/mocks",
                                                      query: [URLQueryItem(name: "course", value: String(course))])
        return list.mocks
    }

    /// The course's practice rounds with their keys, kept on the device to take one offline (`OfflineRounds`).
    func offlineRounds(course: Int) async throws -> OfflineRoundList {
        try await remembered(Self.offlineRoundsKey(course), "/v1/quizzes/offline",
                             query: [URLQueryItem(name: "course", value: String(course))])
    }

    static func offlineRoundsKey(_ course: Int) -> String { "offline-rounds-\(course)" }

    /// A practice round taken offline, handed in now: the Quiz it made (the same again for the same client id).
    func sendOfflineRound(_ body: OfflineRoundBody) async throws -> Quiz {
        try await send("POST", "/v1/quizzes/offline", body: body)
    }

    /// Professor writes one like the real exam, in the background.
    func writeMock(course: Int) async throws -> NotebookStatus {
        try await send("POST", "/v1/notebook/mocks", query: [URLQueryItem(name: "course", value: String(course))],
                       body: EmptyBody())
    }

    /// Answers by question number; a question left out is blank.
    /// `finishedAt`: when it was handed in on the device, for one sent later (`OfflineRounds`).
    func finishQuiz(_ id: String, answers: [Int: QuizAnswer], seconds: [Int: Double] = [:],
                    finishedAt: Date? = nil) async throws -> Quiz {
        let body = QuizFinishBody(answers: Dictionary(uniqueKeysWithValues: answers.map { (String($0.key), $0.value) }),
                                  seconds: Dictionary(uniqueKeysWithValues: seconds.map { (String($0.key), $0.value) }),
                                  finishedAt: finishedAt.map(Wire.utc))
        return try await send("POST", "/v1/quizzes/\(id)/finish", body: body)
    }

    func vault() async throws -> VaultSetup {
        try await send("GET", "/v1/vault")
    }

    private struct EventMoveBody: Encodable { let start: String; let end: String }
    private struct PlanItemsBody: Encodable { let items: [String]? }

    // MARK: Plumbing

    private func send<T: Decodable>(
        _ method: String, _ path: String, query: [URLQueryItem] = [], auth: Bool = true, timeout: TimeInterval = 30
    ) async throws -> T {
        try await perform(try request(method, path, query: query, auth: auth, timeout: timeout, body: nil))
    }

    private func send<B: Encodable, T: Decodable>(
        _ method: String, _ path: String, query: [URLQueryItem] = [], body: B, timeout: TimeInterval = 30
    ) async throws -> T {
        let data = try JSONEncoder.api.encode(body)
        return try await perform(try request(method, path, query: query, auth: true, timeout: timeout, body: data))
    }

    /// A GET whose answer is kept under `key` when it reads, for `cached` to give back offline.
    private func remembered<T: Decodable>(_ key: String, _ path: String, query: [URLQueryItem] = []) async throws -> T {
        let (data, http) = try await fetch(try request("GET", path, query: query, auth: true, timeout: 30, body: nil))
        let value: T = try decode(data, http)
        store?.save(data, as: key)
        return value
    }

    private func request(
        _ method: String, _ path: String, query: [URLQueryItem], auth: Bool, timeout: TimeInterval, body: Data?
    ) throws -> URLRequest {
        guard let cfg = config() else { throw APIError.notConfigured }
        var comps = URLComponents(url: cfg.baseURL, resolvingAgainstBaseURL: false)
        let basePath = comps?.path.trimmingSuffix("/") ?? ""
        comps?.path = basePath + path
        comps?.queryItems = query.isEmpty ? nil : query
        guard let url = comps?.url else { throw APIError.notConfigured }

        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if auth { req.setValue("Bearer \(cfg.token)", forHTTPHeaderField: "Authorization") }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    /// Where each call's wait and JSON reading go: the app's performance log (`PerfLog`), nowhere in the extensions.
    static var timings: ((_ kind: String, _ fields: [String: Any]) -> Void)?

    /// The monotonic clock CACurrentMediaTime reads, which watchOS doesn't have (#58).
    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    private static func ms(since start: TimeInterval) -> Double {
        ((Self.now() - start) * 10_000).rounded() / 10
    }

    private func perform<T: Decodable>(_ req: URLRequest) async throws -> T {
        let (data, http) = try await fetch(req)
        return try decode(data, http)
    }

    /// GETs on their way, so the same one asked again meanwhile waits for it instead of going twice (2026-12-14: at
    /// launch the app asked for the agents five times and the chats four, all at once).
    private var inFlight: [URLRequest: Task<(Data, URLResponse), Error>] = [:]

    private func load(_ req: URLRequest) async throws -> (Data, URLResponse) {
        guard req.httpMethod == "GET", req.httpBody == nil else { return try await session.data(for: req) }
        if let running = inFlight[req] { return try await running.value }
        let session = session
        let task = Task { try await session.data(for: req) }
        inFlight[req] = task
        defer { inFlight[req] = nil }
        return try await task.value
    }

    private func fetch(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        let start = Self.now()
        do {
            (data, response) = try await load(req)
        } catch let error as URLError {
            throw APIError.transport(Self.describe(error))
        }
        guard let http = response as? HTTPURLResponse else { throw APIError.badResponse }
        Self.timings?("request", ["method": req.httpMethod ?? "GET", "path": req.url?.path ?? "", "status": http.statusCode,
                                  "bytes": data.count, "wait_ms": Self.ms(since: start)])
        return (data, http)
    }

    /// Throws the server's error for a status outside 2xx.
    private func check(_ data: Data, _ http: HTTPURLResponse) throws {
        guard !(200..<300).contains(http.statusCode) else { return }
        if http.statusCode == 401 { throw APIError.unauthorized }
        guard let message = (try? JSONDecoder().decode(ErrorBody.self, from: data))?.error else {
            // A gateway's error page, not Aide's: tailscale serve on cappa with Aide stopped. As good as unreachable,
            // so what's kept shows and waiting messages wait (#79, #80).
            if [502, 503, 504].contains(http.statusCode) { throw APIError.transport("Aide isn't answering on cappa.") }
            throw APIError.server(status: http.statusCode, message: "Server error (\(http.statusCode)).")
        }
        throw APIError.server(status: http.statusCode, message: message)
    }

    private func decode<T: Decodable>(_ data: Data, _ http: HTTPURLResponse) throws -> T {
        try check(data, http)
        let start = Self.now()
        defer {
            // Reading the JSON happens here, on the main thread: a long one is a stutter (Settings → Performance).
            let ms = Self.ms(since: start)
            if ms >= 4 { Self.timings?("decode", ["path": http.url?.path ?? "", "bytes": data.count, "ms": ms,
                                                   "type": String(describing: T.self)]) }
        }
        do {
            return try JSONDecoder.api.decode(T.self, from: data)
        } catch {
            throw APIError.badResponse
        }
    }

    private static func describe(_ error: URLError) -> String {
        switch error.code {
        case .timedOut: "The server took too long to answer."
        case .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .dnsLookupFailed:
            "Can't reach the server. Is Tailscale on?"
        default: error.localizedDescription
        }
    }
}

private struct ErrorBody: Decodable { let error: String }
private struct SignupReply: Decodable { let signup: Esse3Signup }
private struct Transcript: Decodable { let text: String }

/// Reads a streamed chat (`text/event-stream`) line by line. Each event has one `data:` line of JSON, handled
/// as soon as it arrives: the line reader drops the blank lines that end an event.
struct EventStream {
    enum Event {
        case team(TeamMessage), text(delta: String, restart: Bool), reply(ChatReply), working(agent: String), done(TeamReply)
        case step(agent: String, text: String, kind: String?)
        case page(Data)
    }
    private struct Working: Decodable { let agent: String }
    private struct Step: Decodable { let agent: String; let text: String; var kind: String? }
    private struct Page: Decodable { let jpeg: String }
    private struct Text: Decodable { let delta: String; var restart: Bool? }
    private var name = "message"

    mutating func feed(_ line: String) throws -> Event? {
        if line.hasPrefix("event:") {
            name = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            return nil
        }
        guard line.hasPrefix("data:") else { return nil } // comments (":"), ids, retry
        let data = Data(line.dropFirst(5).trimmingCharacters(in: .whitespaces).utf8)
        defer { name = "message" }
        do {
            switch name {
            case "team": return .team(try JSONDecoder.api.decode(TeamMessage.self, from: data))
            case "reply": return .reply(try JSONDecoder.api.decode(ChatReply.self, from: data))
            case "text":
                let text = try JSONDecoder.api.decode(Text.self, from: data)
                return .text(delta: text.delta, restart: text.restart ?? false)
            case "working": return .working(agent: try JSONDecoder.api.decode(Working.self, from: data).agent)
            case "step":
                let step = try JSONDecoder.api.decode(Step.self, from: data)
                return .step(agent: step.agent, text: step.text, kind: step.kind)
            case "page":
                guard let jpeg = Data(base64Encoded: try JSONDecoder.api.decode(Page.self, from: data).jpeg) else {
                    return nil
                }
                return .page(jpeg)
            case "done": return .done(try JSONDecoder.api.decode(TeamReply.self, from: data))
            case "error":
                let message = (try? JSONDecoder.api.decode(StreamError.self, from: data))?.error ?? "Something went wrong."
                throw APIError.server(status: 500, message: message)
            default: return nil
            }
        } catch let error as APIError {
            throw error
        } catch {
            throw APIError.badResponse
        }
    }
}

private extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}
