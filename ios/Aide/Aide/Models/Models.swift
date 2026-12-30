import Foundation

// Wire types for docs/API.md. Field names are snake_case on the wire; the decoder/encoder convert.

struct PendingAction: Codable, Identifiable, Hashable {
    let id: Int
    let summary: String
    /// An email to send, whole, to draw instead of the summary (which is cut); nil for the rest.
    var mail: OutgoingMail?
}

/// An email waiting for your Send (docs/API.md, "Chat": `mail`).
struct OutgoingMail: Codable, Hashable {
    /// An answer in a thread, not a new email.
    let reply: Bool
    let to: [String]
    let cc: [String]
    let subject: String
    let body: String
}

struct ChatReply: Decodable {
    let reply: String
    let pending: [PendingAction]
    let conversationId: String?
    let attachments: [Attachment]
    /// Agents Aide asked during the turn (docs/API.md, "Agents").
    let consulted: [String]
    /// What Aide and those agents said to each other.
    let team: [TeamMessage]
    /// Set when the router handed the message straight to a specialist, who answered (docs/API.md, "Agents").
    let routed: Routed?
    /// The reply's id, to rate it (docs/API.md, "Rating a reply"). Nil from an older server.
    let messageId: Int?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        routed = try c.decodeIfPresent(Routed.self, forKey: .routed)
        messageId = try c.decodeIfPresent(Int.self, forKey: .messageId)
        reply = try c.decode(String.self, forKey: .reply)
        pending = try c.decodeIfPresent([PendingAction].self, forKey: .pending) ?? []
        conversationId = try c.decodeIfPresent(String.self, forKey: .conversationId)
        attachments = Attachment.known(try c.decodeIfPresent([Attachment].self, forKey: .attachments))
        consulted = try c.decodeIfPresent([String].self, forKey: .consulted) ?? []
        team = try c.decodeIfPresent([TeamMessage].self, forKey: .team) ?? []
    }
    private enum CodingKeys: String, CodingKey { case reply, pending, conversationId, attachments, consulted, team, routed, messageId }
}

/// Who the router handed a message for Aide to, and how sure it was (docs/API.md, "Agents": `routed`).
struct Routed: Codable, Hashable {
    let agent: String
    let p: Double
}

/// One message in the agents' group chat: an ask from Aide, or an agent's answer (docs/API.md, "Team talk").
struct TeamMessage: Decodable, Hashable {
    let from: String
    let to: String
    let text: String
    var ts: String?
    /// Aide's chat it came from; only in `GET /v1/team`.
    var conversationId: String?
    /// An answer's cards (departures, routes, reminders…), as in a chat.
    var attachments: [Attachment]?
    /// Set on a Team chat answer when the router picked who answers.
    var routed: Routed?

    var cards: [Attachment] { Attachment.known(attachments) }
}

struct TeamList: Decodable { let messages: [TeamMessage] }
struct TeamPost: Encodable { let text: String; var stream: Bool? }
/// What `POST /v1/team` adds: your message first, then the answers.
struct TeamReply: Decodable {
    let messages: [TeamMessage]
    let pending: [PendingAction]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        messages = try c.decodeIfPresent([TeamMessage].self, forKey: .messages) ?? []
        pending = try c.decodeIfPresent([PendingAction].self, forKey: .pending) ?? []
    }
    private enum CodingKeys: String, CodingKey { case messages, pending }
}

/// `event: error` in a streamed chat.
struct StreamError: Decodable { let error: String }

/// Cards under a reply, built by the server from the tools that turn used (docs/API.md, "Chat").
enum Attachment: Decodable, Hashable {
    case reminders([Reminder])
    case events([CalendarEvent])
    case meals([Meal])
    case departures([DepartureBoard])
    case routes([TravelRoute])
    case files([StudyFile])
    case proposal(NotebookProposal)
    /// A thread with Professor about a passage or a file (#64): the course chat's one message for it, folded.
    case ask(AskThread)
    case errands([Errand])
    case purchases([Purchase])
    /// The cards of errand `errand` (Buy it for me starts from it), from `site`.
    case products([Product], errand: Int?, site: String?)
    /// Price watches: set up, changed, or the one whose line was crossed.
    case priceWatches([PriceWatch])
    /// Release trackers: the research's colourways to pick from, or what a look found.
    case releases([Release])
    case videos([VideoCard])
    case quiz(Quiz)
    case review(ReviewSession)
    case payments([Payment])
    /// Buttons to pages of the app, opened only when tapped.
    case open([OpenLink])
    /// Charts an agent drew of the user's own case.
    case charts([ChartSpec])
    /// The forecast the assistant looked up, a card per day.
    case weather([DigestWeather])
    /// Places found on Google Maps (restaurants and the like).
    case places([PlaceCard])
    case undos([UndoLine])
    /// Parcels on their way, from the mail (#55).
    case deliveries([Delivery])
    case unknown // a type this app version doesn't know, or one it couldn't read: skipped

    /// One card that can't be read (a field missing or of another kind) is left out, not the whole reply or history
    /// with it.
    init(from decoder: Decoder) {
        self = (try? Attachment(reading: decoder)) ?? .unknown
    }

    private init(reading decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "reminders": self = .reminders(try c.decode([Reminder].self, forKey: .reminders))
        case "events": self = .events(try c.decode([CalendarEvent].self, forKey: .events))
        case "meals": self = .meals(try c.decode([Meal].self, forKey: .meals))
        case "departures": self = .departures(try c.decode([DepartureBoard].self, forKey: .departures))
        case "routes": self = .routes(try c.decode([TravelRoute].self, forKey: .routes))
        case "files": self = .files(try c.decode([StudyFile].self, forKey: .files))
        case "proposal": self = .proposal(try c.decode(NotebookProposal.self, forKey: .proposal))
        case "ask": self = .ask(try c.decode(AskThread.self, forKey: .ask))
        case "errands": self = .errands(try c.decode([Errand].self, forKey: .errands))
        case "purchases": self = .purchases(try c.decode([Purchase].self, forKey: .purchases))
        case "products":
            self = .products(try c.decode([Product].self, forKey: .products),
                             errand: try c.decodeIfPresent(Int.self, forKey: .errandId),
                             site: try c.decodeIfPresent(String.self, forKey: .site))
        case "price_watches": self = .priceWatches(try c.decode([PriceWatch].self, forKey: .priceWatches))
        case "releases": self = .releases(try c.decode([Release].self, forKey: .releases))
        case "videos": self = .videos(try c.decode([VideoCard].self, forKey: .videos))
        case "quiz": self = .quiz(try c.decode(Quiz.self, forKey: .quiz))
        case "review": self = .review(try c.decode(ReviewSession.self, forKey: .review))
        case "payments": self = .payments(try c.decode([Payment].self, forKey: .payments))
        case "open": self = .open(try c.decode([OpenLink].self, forKey: .open))
        case "charts": self = .charts(try c.decode([ChartSpec].self, forKey: .charts))
        case "weather": self = .weather(try c.decode([DigestWeather].self, forKey: .weather))
        case "places": self = .places(try c.decode([PlaceCard].self, forKey: .places))
        case "undos": self = .undos(try c.decode([UndoLine].self, forKey: .undos))
        case "deliveries": self = .deliveries(try c.decode([Delivery].self, forKey: .deliveries))
        default: self = .unknown
        }
    }
    private enum CodingKeys: String, CodingKey {
        case type, reminders, events, meals, departures, routes, files, proposal, errands, purchases, products, videos, ask
        case quiz, review, payments, open, charts, weather, places, priceWatches, releases, errandId, site, undos
        case deliveries
    }

    static func known(_ list: [Attachment]?) -> [Attachment] {
        (list ?? []).filter { $0 != .unknown }
    }
}

/// A small change an agent made at once, with Undo (docs/API.md, "Undo"; #61): "Coffee limit set to 3 a day (was 5)".
struct UndoLine: Decodable, Hashable, Identifiable {
    let id: Int
    let text: String
    /// "can", "undone" or "expired" (kept 7 days).
    let state: String
}

/// What `POST /v1/undo/{id}` answered: `ok` false with why ("It has changed since…").
/// A parcel on its way, found in the mail (docs/API.md, "Mail finds", #55).
struct Delivery: Decodable, Identifiable, Hashable {
    let id: Int
    let title: String
    var merchant: String?
    /// ordered, shipped, out_for_delivery, ready_for_pickup, delivered, cancelled, problem.
    let status: String
    /// The day it should arrive, YYYY-MM-DD.
    var expected: String?
    var carrier: String?
    var tracking: String?
    var url: String?
    var orderRef: String?
    /// Where to pick it up, or what went wrong.
    var note: String?
    var deliveredAt: String?
    var updatedAt: String?

    var isDone: Bool { status == "delivered" || status == "cancelled" }

    /// "Out for delivery", "Arrives Fri 12 Dec".
    var statusText: String {
        switch status {
        case "ordered": return expectedText.map { "Ordered · arrives \($0)" } ?? "Ordered"
        case "out_for_delivery": return "Out for delivery"
        case "ready_for_pickup": return "Ready to pick up"
        case "delivered": return "Delivered"
        case "cancelled": return "Cancelled"
        case "problem": return "A problem"
        default: return expectedText.map { "Arrives \($0)" } ?? "On its way"
        }
    }

    var expectedText: String? {
        guard let expected, let day = Self.day.date(from: expected) else { return nil }
        if Calendar.current.isDateInToday(day) { return "today" }
        if Calendar.current.isDateInTomorrow(day) { return "tomorrow" }
        return day.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
    }

    var symbol: String {
        switch status {
        case "out_for_delivery": return "truck.box.fill"
        case "ready_for_pickup": return "building.2.fill"
        case "delivered": return "checkmark.circle.fill"
        case "cancelled": return "xmark.circle.fill"
        case "problem": return "exclamationmark.triangle.fill"
        default: return "shippingbox.fill"
        }
    }

    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
}

struct DeliveryList: Decodable {
    let deliveries: [Delivery]
    var enabled: Bool = true
}

struct DeliveryPatch: Encodable {
    var status: String?
    var hidden: Bool?
}

struct UndoResult: Decodable {
    let ok: Bool
    let text: String
    let undo: UndoLine?
}

/// A place from Google Maps (docs/API.md, Chat, attachments, `places`; 2026-12-10).
struct PlaceCard: Decodable, Hashable, Identifiable {
    let id: String
    let name: String
    let kind: String?
    let address: String?
    let rating: Double?
    let ratings: Int?
    let price: String?
    let openNow: Bool?
    let today: String?
    let distance: Int?
    let photo: String?
    let url: String?
    let phone: String?
    let website: String?
}

/// A chart an agent drew of the user's own case (docs/API.md, Chat, attachments, `charts`; #67): curves, a shift
/// that moves from before to after, equilibria with guide lines to the axes, shaded areas.
struct ChartSpec: Decodable, Hashable, Identifiable {
    struct Axis: Decodable, Hashable {
        let label: String
        let min: Double
        let max: Double
    }
    struct Curve: Decodable, Hashable {
        let label: String
        /// [x, y] in x order; a nil y is off the axis (a gap).
        let points: [[Double?]]
        var after: [[Double?]]? = nil
        var afterLabel: String? = nil
        var dashed: Bool = false
    }
    struct Point: Decodable, Hashable {
        let label: String
        let x: Double
        let y: Double
        var after: Bool = false
    }
    struct Area: Decodable, Hashable {
        let label: String
        let points: [[Double]]
    }
    let id: String
    let title: String
    var caption: String? = nil
    let x: Axis
    let y: Axis
    let curves: [Curve]
    var points: [Point] = []
    var areas: [Area] = []

    var shifts: Bool { curves.contains { $0.after != nil } }
}

/// A button under a reply that opens a page of the app (`aide://…`; docs/API.md, Attachments, `open`).
struct OpenLink: Decodable, Hashable, Identifiable {
    let id: String
    let title: String
    var subtitle: String?
    let url: String

    /// The page's icon, from where the link goes.
    var systemImage: String {
        guard let url = URL(string: url) else { return "arrow.up.right.square" }
        let page = url.pathComponents.dropFirst().first
        switch url.host {
        case "study":
            switch url.pathComponents.dropFirst(2).first {
            case "practice": return "checklist"
            case "quiz": return "rectangle.on.rectangle.angled"
            case "lesson": return "graduationcap"
            default: return "book"
            }
        case "settings":
            switch page {
            case "screentime": return "hourglass"
            case "notifications": return "bell.badge"
            case "voice": return "waveform"
            case "nutrition": return "fork.knife"
            case "bedtime": return "bed.double"
            case "digests": return "sun.horizon"
            case "location": return "tram"
            case "health": return "heart"
            case "reminders": return "checklist"
            default: return "gearshape"
            }
        case "today": return "sun.max"
        case "team", "agent": return "person.3"
        case "objectives": return "target"
        case "health": return "heart.text.square"
        case "food", "meal": return "fork.knife"
        case "screen": return "hourglass"
        case "money": return page == "banks" ? "building.columns" : "eurosign.circle"
        default: return "arrow.up.right.square"
        }
    }
}

struct ActionResult: Decodable {
    let result: String
    let pending: [PendingAction]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        result = try c.decode(String.self, forKey: .result)
        pending = try c.decodeIfPresent([PendingAction].self, forKey: .pending) ?? []
    }
    private enum CodingKeys: String, CodingKey { case result, pending }
}

struct OKResponse: Decodable { let ok: Bool }
struct HealthResponse: Decodable { let ok: Bool; let version: String }
struct EmptyBody: Encodable {}
/// `digest` and `agent` nil send `{}`: a blank chat with Aide.
struct NewConversation: Encodable { var digest: String?; var agent: String? }
/// `conversationId` nil keeps the old behaviour: the one shared conversation. `photos` nil when there are none.
/// `voice`: spoken in voice chat, so the reply is written to be read aloud.
/// `clientId` and `writtenAt` (#80): the app's key for the message, so sending it again is answered once, and when it was
/// written, for one that waited offline.
struct ChatRequest: Encodable {
    let text: String; var conversationId: String?; var stream: Bool?; var photos: [String]?; var files: [String]?; var voice: Bool?
    var clientId: String?; var writtenAt: String?
    #if os(watchOS)
    var device: String? = "watch" // Aide answers alone, fast and in a few words (docs/API.md, Chat)
    #endif
}
struct ConversationChange: Encodable { var pinned: Bool?; var archived: Bool? }
struct PhotoUpload: Decodable { let id: String }
struct ConversationBody: Encodable { var conversationId: String? }
/// `agent` nil: shared by every agent.
struct MemoryRequest: Encodable { let text: String; var agent: String? }
/// `environment` is "sandbox" for Xcode builds, "production" for TestFlight and the App Store.
struct DeviceRegistration: Encodable {
    let token: String
    let environment: String
    let name: String
    /// The Mac app has its own bundle ID, so the server pushes to it with that topic (docs/API.md, Push).
    #if os(macOS)
    var app = "mac"
    #else
    var app = "ios"
    #endif
}
struct PushTestResult: Decodable { let sent: Int; let failed: Int }
struct LiveToken: Encodable { let kind: String; let token: String; let environment: String }
struct LiveActivityToken: Encodable { let key: String; let token: String; let environment: String }
struct ReminderCompletion: Encodable { let completed: Bool }

struct Conversation: Decodable, Identifiable, Hashable {
    let id: String
    /// nil from older servers: Aide's.
    let agent: String?
    let title: String?
    let preview: String?
    let updatedAt: String?
    /// The routine this chat belongs to (docs/API.md, "Routines").
    var routine: Int? = nil
    /// The course this chat is Professor's chat for (docs/API.md, "Notebook").
    var course: Int? = nil
    /// In a search's results: the line that has the words, cut around them (nil when only the title has them).
    var match: String? = nil
    /// Kept at the top of its agent's chats, or moved to the Archive (#81). Nil from older servers: neither.
    var pinned: Bool? = nil
    var archived: Bool? = nil
    /// The agent's home chat (2026-12-09): one endless chat the app opens on, never archived. Nil from older servers.
    var home: Bool? = nil

    var isPinned: Bool { pinned == true }
    var isHome: Bool { home == true }
    var isArchived: Bool { archived == true }
}
struct ConversationList: Decodable { let conversations: [Conversation] }

struct MemoryItem: Decodable, Identifiable, Hashable {
    let id: Int
    let text: String
    /// nil: shared by every agent.
    let agent: String?
    let createdAt: String?
}
struct MemoryList: Decodable { let items: [MemoryItem] }

/// How Aide talks to the user (`GET /v1/persona`, docs/API.md "Personality"): markdown, from a default, changed in the
/// app or by Aide when asked in chat.
struct Persona: Decodable, Equatable {
    let text: String
    /// "user" or "aide": who changed it last; nil while it's the default.
    let by: String?
    let updatedAt: String?
    let `default`: String
    let canUndo: Bool
}

struct HistoryMessage: Decodable {
    let role: String
    let text: String
    let ts: String?
    /// Reminders in here are in their current state: ticked or deleted since.
    let attachments: [Attachment]
    let consulted: [String]
    let team: [TeamMessage]
    /// Set when a routine posted it.
    let routine: RoutineTag?
    /// Photo ids sent with a user message (docs/API.md, "Photos").
    let photos: [String]
    /// PDFs sent with a user message (since 2026-11-09, #78): `id`, `name` and `pages`.
    let files: [StudyFile]
    /// The specialist the router handed it to, on a reply.
    let routed: Routed?
    /// The specialist who wrote it on its own in Aide's home chat (since 2026-12-09: Coach's habits, a routine's note).
    let by: String?
    /// The message's id on the server (a reply's is what's rated), and its rating: "up" or "down".
    let id: Int?
    let feedback: String?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        routed = try c.decodeIfPresent(Routed.self, forKey: .routed)
        by = try c.decodeIfPresent(String.self, forKey: .by)
        id = try c.decodeIfPresent(Int.self, forKey: .id)
        feedback = try c.decodeIfPresent(String.self, forKey: .feedback)
        routine = try c.decodeIfPresent(RoutineTag.self, forKey: .routine)
        photos = try c.decodeIfPresent([String].self, forKey: .photos) ?? []
        files = try c.decodeIfPresent([StudyFile].self, forKey: .files) ?? []
        role = try c.decode(String.self, forKey: .role)
        text = try c.decode(String.self, forKey: .text)
        ts = try c.decodeIfPresent(String.self, forKey: .ts)
        attachments = Attachment.known(try c.decodeIfPresent([Attachment].self, forKey: .attachments))
        consulted = try c.decodeIfPresent([String].self, forKey: .consulted) ?? []
        team = try c.decodeIfPresent([TeamMessage].self, forKey: .team) ?? []
    }
    private enum CodingKeys: String, CodingKey { case role, text, ts, attachments, consulted, team, routine, photos, files, routed, by, id, feedback }
}

struct RoutineTag: Decodable, Hashable {
    let id: Int
    let title: String
}

/// Aide (the orchestrator) or one of the specialists (docs/API.md, "Agents").
struct Agent: Decodable, Identifiable, Hashable {
    let id: String
    let name: String
    let role: String
    /// "#RRGGBB", Pebble's colour on light backgrounds.
    let color: String
    let orchestrator: Bool
    /// Empty-chat suggestions; one ending in a space goes into the text field instead of being sent.
    let starters: [String]
    /// One-tap starting points for its routines.
    var routineIdeas: [RoutineIdea] = []
    /// What it runs on, for its info screen: its instructions, its tools here, and those grouped by what they reach.
    var prompt = ""
    var tools: [String] = []
    var connectors: [Connector] = []

    struct Connector: Decodable, Hashable, Identifiable {
        let id: String
        let name: String
        /// None of its tools here change anything.
        let readOnly: Bool
        let tools: [String]
    }

    init(id: String, name: String, role: String, color: String, orchestrator: Bool, starters: [String],
         routineIdeas: [RoutineIdea] = []) {
        (self.id, self.name, self.role, self.color, self.orchestrator, self.starters) = (id, name, role, color, orchestrator, starters)
        self.routineIdeas = routineIdeas
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        role = try c.decodeIfPresent(String.self, forKey: .role) ?? ""
        color = try c.decodeIfPresent(String.self, forKey: .color) ?? "#34413F"
        orchestrator = try c.decodeIfPresent(Bool.self, forKey: .orchestrator) ?? false
        starters = try c.decodeIfPresent([String].self, forKey: .starters) ?? []
        routineIdeas = try c.decodeIfPresent([RoutineIdea].self, forKey: .routineIdeas) ?? []
        prompt = try c.decodeIfPresent(String.self, forKey: .prompt) ?? ""
        tools = try c.decodeIfPresent([String].self, forKey: .tools) ?? []
        connectors = try c.decodeIfPresent([Connector].self, forKey: .connectors) ?? []
    }
    private enum CodingKeys: String, CodingKey {
        case id, name, role, color, orchestrator, starters, routineIdeas, prompt, tools, connectors
    }

    /// What the app shows when the server has no agents yet: Aide alone, as before.
    static let aide = Agent(id: "aide", name: "Aide", role: "Your days, study and health", color: "#34413F", orchestrator: true,
                            starters: ["What's on my calendar today?", "Remind me to ", "Remember that "])

    /// The hex value, or nil if it isn't "#RRGGBB".
    var hex: UInt32? {
        let digits = color.hasPrefix("#") ? String(color.dropFirst()) : color
        guard digits.count == 6 else { return nil }
        return UInt32(digits, radix: 16)
    }
}
struct AgentList: Decodable { let agents: [Agent] }

/// A job an agent runs on a schedule, posting in its own chat (docs/API.md, "Routines").
struct Routine: Decodable, Identifiable, Hashable {
    let id: Int
    let agent: String
    var title: String
    var prompt: String
    /// "HH:MM", local time.
    var time: String
    /// ISO weekdays, 1 = Monday … 7 = Sunday; empty means every day.
    var days: [Int]
    var enabled: Bool
    /// A watch posts only when something needs you ("Watches"); absent from an older server.
    var watch: Bool?
    /// One line to the user on what it does (since 2026-10-30); nil on one made in the app.
    var summary: String?
    var conversationId: String?
    var nextRun: String?
    var lastRun: String?
    /// Its webhook, without the secret (since 2026-12-22, #62); nil without one, or from an older server.
    var hook: RoutineHook?

    var isWatch: Bool { watch == true }
    var blurb: String { Schedule.blurb(summary, prompt) }
}
/// A routine's webhook (docs/API.md, "Webhooks"): something outside the app starts a run with its secret.
struct RoutineHook: Decodable, Hashable {
    /// "/v1/hooks/3", on the app's own server address.
    let path: String
    let since: String?
    let lastUsed: String?
    let runsToday: Int?
}
/// A webhook just made or given a new secret: the one time the secret is seen.
struct RoutineHookMade: Decodable {
    let routine: Routine
    let secret: String
    let path: String
    let capabilityPath: String
}
struct RoutineHookGone: Decodable { let routine: Routine }
struct RoutineList: Decodable { let routines: [Routine] }
/// `spoke` is false when a watch found nothing and posted nothing.
struct RoutineRun: Decodable { let routine: Routine; let conversationId: String?; let spoke: Bool? }

/// What the app sends to create a routine (with `agent`) or change one (without).
struct RoutineDraft: Encodable, Hashable {
    var agent: String?
    var title: String
    var prompt: String
    var time: String
    var days: [Int]
    var enabled: Bool
    var watch = false
    /// An idea's line comes along; nil leaves the routine's as it is.
    var summary: String?
}

struct RoutineIdea: Decodable, Hashable {
    let title: String
    let prompt: String
    let time: String
    let days: [Int]
    let watch: Bool
    let summary: String?

    var blurb: String { Schedule.blurb(summary, prompt) }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decode(String.self, forKey: .title)
        prompt = try c.decode(String.self, forKey: .prompt)
        time = try c.decodeIfPresent(String.self, forKey: .time) ?? "09:00"
        days = try c.decodeIfPresent([Int].self, forKey: .days) ?? []
        watch = try c.decodeIfPresent(Bool.self, forKey: .watch) ?? false
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
    }
    private enum CodingKeys: String, CodingKey { case title, prompt, time, days, watch, summary }
}

enum Schedule {
    /// What a routine does in a line: the server's `summary`, else the first sentence of its instructions.
    static func blurb(_ summary: String?, _ prompt: String) -> String {
        if let line = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty { return line }
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let end = text.range(of: ". ") else { return text }
        return String(text[..<end.lowerBound]) + "."
    }

    /// An ISO weekday (1 Monday … 7 Sunday) as an index into `weekdaySymbols` (Sunday first), for any Int: Swift's
    /// `%` keeps the sign, so a stray negative day would index out of range.
    static func weekdayIndex(_ day: Int) -> Int { ((day % 7) + 7) % 7 }

    /// "Every day at 09:00", "Weekdays at 09:00", "Sundays at 18:00", "Mon, Wed and Fri at 07:30".
    static func label(time: String, days: [Int], joiner: String = "at") -> String {
        let set = Set(days)
        let when: String
        switch set {
        case [], Set(1...7): when = "Every day"
        case Set(1...5): when = "Weekdays"
        case [6, 7]: when = "Weekends"
        default:
            // The symbols start on Sunday, so ISO 7 (Sunday) % 7 lands on 0.
            let names = DateFormatter(), sorted = set.sorted()
            when = sorted.count == 1 ? names.weekdaySymbols[weekdayIndex(sorted[0])] + "s"
                : sorted.map { names.shortWeekdaySymbols[weekdayIndex($0)] }.formatted(.list(type: .and))
        }
        return "\(when) \(joiner) \(time)"
    }
}

/// A live call in a chat, drawn as a row among its messages (docs/API.md, "Voice calls").
struct VoiceCall: Decodable, Equatable, Hashable {
    let id: Int
    let agent: String
    let startedAt: String
    let seconds: Int

    var started: Date? { Wire.parse(startedAt) }
    /// "4:12".
    var length: String { "\(seconds / 60):" + String(format: "%02d", seconds % 60) }
}

/// Whether the server makes live calls.
struct VoiceStatus: Decodable, Equatable {
    /// The server can make a call now.
    let live: Bool
    /// The Live calls setting, on the server for every device. Older servers: absent (on).
    var enabled: Bool? = nil
    /// "local", "gpt-live", or nil when this server can't make calls at all.
    var engine: String? = nil
    /// Just turned on: the voice is still loading.
    var loading: Bool? = nil
    /// Let go while app development holds the server (#83): "Roen's Android emulator". Talk uses the turn-at-a-time
    /// voice meanwhile (`live` is false); the setting stays as it was.
    var heldBy: String? = nil
}

/// The standing look (#91, docs/API.md "The standing look"): a few times a day Aide looks over everything together.
struct StandingStatus: Decodable, Equatable {
    /// "shadow" (the trial: it only notes), "on" (it writes in the home chat) or "off".
    let mode: String
    let enabled: Bool
    /// The looks' local times, "09:00".
    var times: [String] = []
    var postsLeft: Int? = nil
    var pushesLeft: Int? = nil
    var lastLook: String? = nil

    var trial: Bool { mode == "shadow" }
}

struct HistoryResponse: Decodable {
    let messages: [HistoryMessage]
    /// A turn still running in the chat: the message being answered (not in `messages` until it's done).
    let working: Working?
    /// Think harder is on: the smarter model answers this chat. Absent from older servers.
    let smart: Bool?
    /// Voice calls in this chat (docs/API.md, "Voice calls"), oldest first. Absent from older servers.
    var calls: [VoiceCall]?

    struct Working: Decodable, Equatable {
        let agent: String
        let text: String
        let photos: [String]?
        var files: [String]?
        /// What it's doing now ("Searching the web for …"), when a tool is running.
        var step: String?
    }
}

struct CalendarEvent: Decodable, Identifiable, Hashable {
    let id: String
    let title: String
    let calendar: String?
    var start: String
    var end: String
    let allDay: Bool
    let location: String?
    let notes: String?
    let recurring: Bool
    /// Its calendar's colour in iCloud, `#RRGGBB`.
    let color: String?
    /// On a chat card (docs/API.md, "Chat"): "found" (a search hit), "created" this turn or "proposed" (in a plan).
    let change: String?
    /// A proposed item's plan (`ep_…`), its status ("proposed", "added", "dropped") and, once added, its event's id.
    let plan: String?
    var status: String?
    var event: String?
    var error: String?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        calendar = try c.decodeIfPresent(String.self, forKey: .calendar)
        start = try c.decode(String.self, forKey: .start)
        end = try c.decode(String.self, forKey: .end)
        allDay = try c.decodeIfPresent(Bool.self, forKey: .allDay) ?? false
        location = try c.decodeIfPresent(String.self, forKey: .location)
        notes = try c.decodeIfPresent(String.self, forKey: .notes)
        recurring = try c.decodeIfPresent(Bool.self, forKey: .recurring) ?? false
        color = try c.decodeIfPresent(String.self, forKey: .color)
        change = try c.decodeIfPresent(String.self, forKey: .change)
        plan = try c.decodeIfPresent(String.self, forKey: .plan)
        status = try c.decodeIfPresent(String.self, forKey: .status)
        event = try c.decodeIfPresent(String.self, forKey: .event)
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }
    private enum CodingKeys: String, CodingKey {
        case id, title, calendar, start, end, allDay, location, notes, recurring, color, change, plan, status, event, error
    }

    var startDate: Date? { allDay ? Wire.day(start) : Wire.parse(start) }
    var endDate: Date? { allDay ? Wire.day(end) : Wire.parse(end) }

    /// In a plan and not yet answered: Add or Remove.
    var isProposed: Bool { change == "proposed" && (status ?? "proposed") == "proposed" }
    var isDropped: Bool { change == "proposed" && status == "dropped" }
    /// What the reply brought in: made this turn, or proposed (still waiting, or added since).
    var isNew: Bool { change == "created" || (change == "proposed" && status != "dropped") }
    /// The calendar event behind it, to move or delete: none while it's only proposed.
    var calendarID: String? { change == "proposed" ? (status == "added" ? event : nil) : id }

    /// "All day" or "15:00 – 16:00".
    var timeText: String {
        guard !allDay, let s = startDate else { return "All day" }
        let from = s.formatted(date: .omitted, time: .shortened)
        guard let e = endDate else { return from }
        return "\(from) – \(e.formatted(date: .omitted, time: .shortened))"
    }
}

struct Reminder: Codable, Identifiable, Hashable {
    var id: String
    var title: String
    var notes: String
    var dueAt: String?
    var completed: Bool
    var appleId: String?
    var modifiedAt: String
    var deleted: Bool
    /// Set in digests: due time has passed (the server lists only the last 48 h of those).
    var overdue: Bool
    /// Its Apple Reminders list, by name. Nil: the default list.
    var list: String?
    /// Where it alerts, on arriving or leaving (#56). Nil: no place.
    var location: ReminderPlace?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        dueAt = try c.decodeIfPresent(String.self, forKey: .dueAt)
        completed = try c.decodeIfPresent(Bool.self, forKey: .completed) ?? false
        appleId = try c.decodeIfPresent(String.self, forKey: .appleId)
        modifiedAt = try c.decodeIfPresent(String.self, forKey: .modifiedAt) ?? ""
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
        overdue = try c.decodeIfPresent(Bool.self, forKey: .overdue) ?? false
        list = try c.decodeIfPresent(String.self, forKey: .list)
        location = try? c.decodeIfPresent(ReminderPlace.self, forKey: .location)
    }
    private enum CodingKeys: String, CodingKey {
        case id, title, notes, dueAt, completed, appleId, modifiedAt, deleted, overdue, list, location
    }

    var dueDate: Date? { dueAt.flatMap(Wire.parse) }
}

/// A location reminder's place (docs/API.md, "Reminders"): Apple Reminders alerts on arriving at it or leaving it.
struct ReminderPlace: Codable, Hashable {
    var name: String
    var lat: Double
    var lon: Double
    /// Metres; nil: the system's own radius.
    var radiusM: Double?
    /// "arrive" or "leave".
    var proximity: String

    init(name: String, lat: Double, lon: Double, radiusM: Double? = nil, proximity: String = "arrive") {
        self.name = name
        self.lat = lat
        self.lon = lon
        self.radiusM = radiusM
        self.proximity = proximity
    }

    var leaving: Bool { proximity == "leave" }

    /// "Arriving: Home", "Leaving: Uni", as Apple Reminders says it.
    var text: String { "\(leaving ? "Leaving" : "Arriving"): \(name)" }

    /// Nullable fields are always sent: a null radius is the system's own.
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(lat, forKey: .lat)
        try c.encode(lon, forKey: .lon)
        try c.encode(radiusM, forKey: .radiusM)
        try c.encode(proximity, forKey: .proximity)
    }
    private enum CodingKeys: String, CodingKey { case name, lat, lon, radiusM, proximity }
}

struct EventsResponse: Decodable {
    let events: [CalendarEvent]
}

struct TodayResponse: Decodable {
    let date: String
    let events: [CalendarEvent]
    let reminders: [Reminder]
}

// MARK: - Habits and digest

struct Habit: Decodable, Identifiable, Hashable {
    struct Cadence: Decodable, Hashable {
        let type: String
        let perWeek: Int?
        /// A limit habit's most a day.
        var max: Int? = nil
    }
    let id: Int
    let name: String
    let cadence: Cadence
    var streak: Int
    var doneToday: Bool
    let lastDone: String?
    /// Local dates ("2026-10-19") it was checked in the last 26 weeks. Missing from older servers.
    var history: [String]?
    /// Watch workout types that check it by themselves (docs/API.md, "Workout types"). Missing from older servers.
    var workouts: [String]?
    /// The food log ticks it: "logged", "protein_g" or "calories". nil: not from food (or an older server).
    var food: String? = nil
    /// A limit habit's count today; nil on other habits.
    var count: Int? = nil
    /// A limit habit's counts by local date, the last 26 weeks (days over 0 only).
    var counts: [String: Int]? = nil
    /// A limit habit that also counts from Apple Health: "inhaler_usage". nil: logged here only.
    var health: String? = nil
    /// With `health`: what was logged through Aide on each of the last 7 days, which the app writes to Health.
    var healthLogged: [String: Int]? = nil
    /// Its two-minute version ("read one page"), which still counts. nil: none (or an older server).
    var minimum: String? = nil

    var isLimit: Bool { cadence.type == "limit" }
    var isWeekly: Bool { cadence.type == "weekly" }

    var cadenceText: String {
        switch cadence.type {
        case "weekly": "\(cadence.perWeek ?? 1)× a week"
        case "limit": "At most \(cadence.max ?? 1) a day"
        default: "Every day"
        }
    }

    /// Done days this Monday-to-Sunday week, for a weekly habit.
    var thisWeek: Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.firstWeekday = 2
        guard let monday = calendar.dateInterval(of: .weekOfYear, for: Date())?.start else { return 0 }
        let first = Wire.dayString(monday)
        return (history ?? []).filter { $0 >= first }.count
    }
}
struct HabitList: Decodable { let habits: [Habit] }
struct HabitCheck: Encodable { var done: Bool }
struct HabitCount: Encodable { var add: Int }
/// The body of `POST /v1/habits` and `PATCH /v1/habits/{id}`.
struct HabitNew: Encodable {
    struct Cadence: Encodable { var type: String; var perWeek: Int?; var max: Int? = nil }
    var name: String
    var cadence: Cadence
    var workouts: [String] = []
    /// Always sent, so clearing it in the editor clears it on the server.
    var food: String?
    /// The two-minute version; always sent, so clearing it clears it on the server.
    var minimum: String? = nil

    enum CodingKeys: String, CodingKey { case name, cadence, workouts, food, minimum }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(cadence, forKey: .cadence)
        try c.encode(workouts, forKey: .workouts)
        try c.encode(food, forKey: .food) // null too
        try c.encode(minimum, forKey: .minimum)
    }
}

/// What the food log can tick a habit with (docs/API.md, Habits).
enum FoodHabit {
    static let all: [(id: String, label: String)] = [
        ("logged", "A meal logged"), ("protein_g", "At the protein goal"), ("calories", "At the calorie goal"),
    ]

    static func label(_ id: String) -> String { all.first { $0.id == id }?.label ?? id }
}

/// Labels for the workout types a habit can be checked by, in the order the picker shows them.
enum WorkoutType {
    static let all: [(id: String, label: String)] = [
        ("any", "Any workout"), ("strength", "Strength"), ("run", "Run"), ("walk", "Walk"), ("hike", "Hike"),
        ("cycle", "Cycling"), ("swim", "Swim"), ("hiit", "HIIT"), ("yoga", "Yoga"), ("pilates", "Pilates"),
        ("core", "Core"), ("dance", "Dance"), ("climb", "Climbing"), ("row", "Rowing"),
        ("elliptical", "Elliptical"), ("stairs", "Stairs"), ("cardio", "Cardio"),
        ("martial_arts", "Martial arts"), ("sport", "Sports"), ("other", "Other"),
    ]

    static func label(_ id: String) -> String { all.first { $0.id == id }?.label ?? id }
}

// MARK: - Food

/// A meal Coach logged, its numbers the model's estimates (docs/API.md, "Food").
struct Meal: Decodable, Identifiable, Hashable {
    let id: Int
    var name: String
    var eatenAt: String
    var calories: Int
    var proteinG: Int
    var carbsG: Int
    var fatG: Int
    /// 0 when there's none (since 2026-10-27).
    var waterMl: Int
    var caffeineMg: Int
    /// In grams, for Apple Health (since 2026-12-29): nil when too few of its foods say it. `sugarsG` is all its sugars.
    var fibreG: Double?
    var sugarsG: Double?
    var satFatG: Double?
    var saltG: Double?
    /// Photo id, nil without one.
    var photo: String?
    var notes: String
    /// Coach's, or one the server guessed from the name (since 2026-10-29); the list shows it, not the photo.
    var emoji: String
    /// What's in it, each food with its grade and quality; empty for a meal logged without items, or from
    /// `/v1/food/meals`, which doesn't send them.
    var items: [MealItem] = []
    /// 0–100, nil without enough data (docs/API.md, "Food").
    var quality: Int?
    /// What `quality` is made of (since 2026-10-30): nutrients, processing, grades.
    var qualityParts: MealQualityParts?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Meal"
        eatenAt = try c.decodeIfPresent(String.self, forKey: .eatenAt) ?? ""
        calories = try c.number(.calories) ?? 0
        proteinG = try c.number(.proteinG) ?? 0
        carbsG = try c.number(.carbsG) ?? 0
        fatG = try c.number(.fatG) ?? 0
        waterMl = try c.number(.waterMl) ?? 0
        caffeineMg = try c.number(.caffeineMg) ?? 0
        fibreG = try c.decodeIfPresent(Double.self, forKey: .fibreG)
        sugarsG = try c.decodeIfPresent(Double.self, forKey: .sugarsG)
        satFatG = try c.decodeIfPresent(Double.self, forKey: .satFatG)
        saltG = try c.decodeIfPresent(Double.self, forKey: .saltG)
        photo = try c.decodeIfPresent(String.self, forKey: .photo)
        notes = try c.decodeIfPresent(String.self, forKey: .notes) ?? ""
        emoji = try c.decodeIfPresent(String.self, forKey: .emoji) ?? "🍽️"
        items = try c.decodeIfPresent([MealItem].self, forKey: .items) ?? []
        quality = try c.number(.quality)
        qualityParts = try? c.decodeIfPresent(MealQualityParts.self, forKey: .qualityParts)
    }
    private enum CodingKeys: String, CodingKey {
        case id, name, eatenAt, calories, proteinG, carbsG, fatG, waterMl, caffeineMg, fibreG, sugarsG, satFatG, saltG, photo,
             notes, emoji, items, quality, qualityParts
    }

    var eatenDate: Date? { Wire.parse(eatenAt) }

    /// The last eaten first; of two at the same time, the last logged.
    static func newestFirst(_ meals: [Meal]) -> [Meal] {
        meals.sorted { ($0.eatenDate ?? .distantPast, $0.id) > ($1.eatenDate ?? .distantPast, $1.id) }
    }
}

/// A meal's quality in its three parts, each 0–100 or nil without data, with its weight in % of the quality.
struct MealQualityParts: Decodable, Hashable {
    struct Part: Decodable, Hashable {
        let score: Int?
        let weight: Int
    }
    let nutrients: Part
    let processing: Part
    let grades: Part
}

/// One food in a meal: how much, its Nutri-Score (`grade`, a–e), NOVA group (4 is ultra-processed) and quality
/// (0–100), each nil when its food doesn't say.
struct MealItem: Decodable, Hashable {
    var name: String
    var grams: Int?
    var kcal: Int
    var grade: String?
    var nova: Int?
    var quality: Int?

    init(name: String, grams: Int? = nil, kcal: Int, grade: String? = nil, nova: Int? = nil, quality: Int? = nil) {
        (self.name, self.grams, self.kcal, self.grade, self.nova, self.quality) = (name, grams, kcal, grade, nova, quality)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Food"
        grams = try c.number(.grams)
        kcal = try c.number(.kcal) ?? 0
        grade = try c.decodeIfPresent(String.self, forKey: .grade)
        nova = try c.number(.nova)
        quality = try c.number(.quality)
    }
    private enum CodingKeys: String, CodingKey { case name, grams, kcal, grade, nova, quality }
}

/// Which kinds of food were eaten over some days (docs/API.md, "Food groups", since 2026-12-29).
struct FoodGroups: Decodable, Hashable {
    let days: Int
    /// The days with any food logged: the counts are out of these.
    let logged: Int
    let sections: [FoodGroupSection]

    private var groups: [FoodGroup] { sections.flatMap(\.groups) }
    /// Eaten less, or more, than what's usually advised.
    var low: [FoodGroup] { groups.filter { $0.standing == "low" } }
    var high: [FoodGroup] { groups.filter { $0.standing == "high" } }
    var eaten: [FoodGroup] { groups.filter { $0.days > 0 } }
}

struct FoodGroupSection: Decodable, Hashable, Identifiable {
    let key: String
    let name: String
    let groups: [FoodGroup]
    var id: String { key }
}

struct FoodGroup: Decodable, Hashable, Identifiable {
    struct Advice: Decodable, Hashable {
        /// "least" or "most", so many days a week.
        let way: String
        let days: Int
    }
    let key: String
    let name: String
    let emoji: String
    let days: Int
    /// The days it was eaten, `yyyy-MM-dd`.
    let on: [String]
    /// The same in a week with every day logged.
    let perWeek: Double
    let advice: Advice?
    /// "low", "high" or "ok" against the advice; nil without one, or with too few days logged.
    let standing: String?
    let foods: [String]
    var id: String { key }
    var off: Bool { standing == "low" || standing == "high" }

    /// "every day", "at least 2 a week", "at most once a week".
    var advised: String? {
        guard let advice else { return nil }
        if advice.way == "least", advice.days >= 7 { return "every day" }
        let often = advice.days == 1 ? "once a week" : "\(advice.days) a week"
        return (advice.way == "least" ? "at least " : "at most ") + often
    }
}

/// What was eaten in a day.
struct FoodTotals: Decodable, Hashable {
    var calories = 0
    var proteinG = 0
    var carbsG = 0
    var fatG = 0
    var waterMl = 0
    var caffeineMg = 0

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        calories = try c.number(.calories) ?? 0
        proteinG = try c.number(.proteinG) ?? 0
        carbsG = try c.number(.carbsG) ?? 0
        fatG = try c.number(.fatG) ?? 0
        waterMl = try c.number(.waterMl) ?? 0
        caffeineMg = try c.number(.caffeineMg) ?? 0
    }
    private enum CodingKeys: String, CodingKey { case calories, proteinG, carbsG, fatG, waterMl, caffeineMg }
}

/// Daily goals; nil is no goal. Saved with every key, so clearing one sends null.
struct FoodGoals: Codable, Hashable {
    var calories: Int?
    var proteinG: Int?
    var carbsG: Int?
    var fatG: Int?

    init(calories: Int? = nil, proteinG: Int? = nil, carbsG: Int? = nil, fatG: Int? = nil) {
        (self.calories, self.proteinG, self.carbsG, self.fatG) = (calories, proteinG, carbsG, fatG)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        calories = try c.number(.calories)
        proteinG = try c.number(.proteinG)
        carbsG = try c.number(.carbsG)
        fatG = try c.number(.fatG)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(calories, forKey: .calories)
        try c.encode(proteinG, forKey: .proteinG)
        try c.encode(carbsG, forKey: .carbsG)
        try c.encode(fatG, forKey: .fatG)
    }
    private enum CodingKeys: String, CodingKey { case calories, proteinG, carbsG, fatG }
}

/// `GET /v1/food`: one day's meals, by time. `goals` are the day's targets (the base plus its workouts), `base` the
/// rest-day ones, `left` the goals minus what was eaten (negative when over).
struct FoodDay: Decodable {
    let date: String
    var meals: [Meal]
    var totals: FoodTotals
    var goals: FoodGoals
    var base: FoodGoals
    var left: FoodGoals
    var bonus: FoodBonus
    var score: DayScore?
    /// Coach's line over Health → Food (what to do with the rest of the day); nil from an older server.
    var line: String?

    init(date: String) {
        (self.date, meals, totals, goals, base, left, bonus) = (date, [], FoodTotals(), FoodGoals(), FoodGoals(),
                                                               FoodGoals(), FoodBonus())
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        date = try c.decodeIfPresent(String.self, forKey: .date) ?? ""
        meals = try c.decodeIfPresent([Meal].self, forKey: .meals) ?? []
        totals = try c.decodeIfPresent(FoodTotals.self, forKey: .totals) ?? FoodTotals()
        goals = try c.decodeIfPresent(FoodGoals.self, forKey: .goals) ?? FoodGoals()
        base = try c.decodeIfPresent(FoodGoals.self, forKey: .base) ?? goals
        left = try c.decodeIfPresent(FoodGoals.self, forKey: .left) ?? FoodGoals()
        bonus = try c.decodeIfPresent(FoodBonus.self, forKey: .bonus) ?? FoodBonus()
        score = try c.decodeIfPresent(DayScore.self, forKey: .score)
        line = try c.decodeIfPresent(String.self, forKey: .line)
    }
    private enum CodingKeys: String, CodingKey { case date, meals, totals, goals, base, left, bonus, score, line }
}

/// What the day's workouts add to its targets: done ones from the Watch, or (`planned`) a run in the calendar.
struct FoodBonus: Decodable, Hashable {
    struct Workout: Decodable, Hashable {
        let type: String
        let kcal: Int
        let minutes: Int
        let title: String?
    }
    var kcal = 0
    /// Always false since 2026-10-30 (a run in the calendar no longer counts before it happens).
    var planned = false
    var workouts: [Workout] = []
}

/// The day's 0–100: `numbers` (60%, how close to the targets; nil without targets, and the score is the quality
/// alone) and `quality` (40%: nutrients, processing and grades). Not `final` while the day is on.
struct DayScore: Decodable, Hashable {
    let score: Int
    let final: Bool
    let numbers: Int?
    let quality: Int?
    let graded: Double
    /// Calories eaten per grade, a to e.
    let grades: [String: Int]
    /// The quality's three parts, 0–100 each or nil without enough data (absent from servers before them).
    var parts: ScoreParts? = nil
    var nutrients: DayNutrients? = nil
    var processing: Processing? = nil

    struct ScoreParts: Decodable, Hashable {
        let nutrients: Int?
        let processing: Int?
        let grades: Int?
    }

    /// The day's nutrients against guidelines; each nil without enough data.
    struct DayNutrients: Decodable, Hashable {
        let fibre: Nutrient?
        let fruitVeg: Nutrient?
        let satFat: Nutrient?
        let sugars: Nutrient?
        let salt: Nutrient?
    }

    /// Grams against a `target` (fibre, fruit and veg) or a `limit` (salt), or `pct` of the day's kcal against a
    /// `limit` (saturated fat, free sugars).
    struct Nutrient: Decodable, Hashable {
        var g: Double? = nil
        var pct: Double? = nil
        var target: Double? = nil
        var limit: Double? = nil
        let score: Int
    }

    /// The share of the day's kcal from ultra-processed (NOVA 4) foods.
    struct Processing: Decodable, Hashable {
        let upfPct: Int
        let score: Int
    }
}

/// `GET/PUT /v1/food/targets`.
struct FoodTargets: Codable, Hashable {
    var base = FoodGoals()
    var workouts = WorkoutTargets()
    var profile = FoodProfile()
    /// Who answers Ask Coach (GET only; nil from servers before it).
    var coach: CoachModel? = nil
    /// The weight trend (GET only; nil from servers before it).
    var weight: WeightSummary? = nil
}

/// The weight trend (docs/API.md, "Apple Health", Weight). Each part is nil without the readings for it. `verdict`:
/// below, on_track or above the pace the food goal wants.
struct WeightSummary: Codable, Hashable {
    struct Latest: Codable, Hashable {
        let date: String
        let kg: Double
    }

    struct Pace: Codable, Hashable {
        let lowKg: Double
        let highKg: Double
    }

    var latest: Latest?
    var daysSince: Int?
    var averageKg: Double?
    /// The 7-day average against the one 3 weeks before.
    var changeKg: Double?
    /// From a straight line through the last 28 days.
    var rateKgWeek: Double?
    var goal: String?
    var paceKgWeek: Pace?
    var verdict: String?
}

/// One a day: the last one logged through Aide (`source` aide, with its `id`), else Apple Health's.
struct WeightReading: Codable, Hashable {
    let date: String
    let kg: Double
    let source: String
    var id: Int?
}

/// A weight logged through Aide, which the app keeps in Apple Health.
struct LoggedWeight: Codable, Hashable, Identifiable {
    let id: Int
    let at: String
    let kg: Double
}

struct WeightList: Decodable {
    /// Oldest first.
    let readings: [WeightReading]
    let summary: WeightSummary
    let logged: [LoggedWeight]
}

struct WeightLogged: Decodable {
    let weight: LoggedWeight
    let summary: WeightSummary
}

struct WeightIn: Encodable { let kg: Double }

/// The model behind a proposal, and `via`: plan (the Claude plan), openrouter or api (paid per token).
struct CoachModel: Codable, Hashable {
    let model: String
    let via: String
}

/// How much of a workout's kcal is added (`share`), and how much of that as carbs (the rest as fat).
struct WorkoutTargets: Codable, Hashable {
    var on = true
    var share = 1.0
    var carbsPct = 80
}

/// What Coach proposes from; every field may be nil. `sex`: male, female; `goal`: lose, keep, gain, perform; `note`:
/// what the user tells Coach in their own words.
/// Encoded with every key, so clearing one sends null.
struct FoodProfile: Codable, Hashable {
    var weightKg: Double?
    var heightCm: Int?
    var age: Int?
    var sex: String?
    var goal: String?
    var note: String?

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        weightKg = try c.decodeIfPresent(Double.self, forKey: .weightKg)
        heightCm = try c.number(.heightCm)
        age = try c.number(.age)
        sex = try c.decodeIfPresent(String.self, forKey: .sex)
        goal = try c.decodeIfPresent(String.self, forKey: .goal)
        note = try c.decodeIfPresent(String.self, forKey: .note)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(weightKg, forKey: .weightKg)
        try c.encode(heightCm, forKey: .heightCm)
        try c.encode(age, forKey: .age)
        try c.encode(sex, forKey: .sex)
        try c.encode(goal, forKey: .goal)
        try c.encode(note, forKey: .note)
    }
    private enum CodingKeys: String, CodingKey { case weightKg, heightCm, age, sex, goal, note }
}

/// `POST /v1/food/targets/propose`: Coach's numbers and why; nothing saved until a PUT.
struct TargetsProposal: Decodable, Hashable {
    let base: FoodGoals
    let workouts: WorkoutTargets
    let why: String
    /// What Coach would like to know; the answers go back for a new proposal. Nil from servers before them.
    var questions: [String]? = nil
    var asks: [String] { questions ?? [] }
}

/// `POST /v1/food/targets/propose`'s body: answers to Coach's last questions.
struct TargetsAnswers: Encodable {
    struct Answer: Encodable { let question: String; let answer: String }
    let answers: [Answer]
}

/// A day in `GET /v1/food/days`: its totals, how many meals and its score (nil when nothing was eaten).
struct FoodDaySummary: Decodable, Hashable {
    let date: String
    let totals: FoodTotals
    let meals: Int
    let score: Int?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        date = try c.decode(String.self, forKey: .date)
        totals = try c.decodeIfPresent(FoodTotals.self, forKey: .totals) ?? FoodTotals()
        meals = try c.number(.meals) ?? 0
        score = try c.number(.score)
    }
    private enum CodingKeys: String, CodingKey { case date, totals, meals, score }
}
struct FoodDayList: Decodable { let days: [FoodDaySummary] }

/// `POST /v1/food/log`: photos, words or both. `date` nil is today.
/// `barcodes`: read in the photos by the phone, for Coach to look up.
struct FoodLogRequest: Encodable {
    var photos: [String] = []
    var text: String?
    var date: String?
    var barcodes: [String] = []
}
struct FoodLogReply: Decodable {
    let reply: String
    /// What Coach logged or changed; empty when it only asked something.
    let meals: [Meal]
    let conversationId: String?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reply = try c.decodeIfPresent(String.self, forKey: .reply) ?? ""
        meals = try c.decodeIfPresent([Meal].self, forKey: .meals) ?? []
        conversationId = try c.decodeIfPresent(String.self, forKey: .conversationId)
    }
    private enum CodingKeys: String, CodingKey { case reply, meals, conversationId }
}

/// The body of `PATCH /v1/food/meals/{id}`: the edit sheet sends every field.
struct MealChanges: Encodable, Equatable {
    var name: String
    var eatenAt: String
    var calories: Int
    var proteinG: Int
    var carbsG: Int
    var fatG: Int
    var waterMl: Int
    var caffeineMg: Int
    var notes: String
}

extension MealChanges {
    /// The meal as it is, at another time (moving it to another day).
    init(_ meal: Meal, eatenAt: Date) {
        self.init(name: meal.name, eatenAt: Wire.local(eatenAt), calories: meal.calories, proteinG: meal.proteinG,
                  carbsG: meal.carbsG, fatG: meal.fatG, waterMl: meal.waterMl, caffeineMg: meal.caffeineMg,
                  notes: meal.notes)
    }
}

struct MealList: Decodable {
    let meals: [Meal]
}

/// A saved food (`GET /v1/food/barcode/{code}`): its numbers per 100 g (100 ml for a drink), one serving as the
/// packet says, and the portion the user had last time. `source`: off (Open Food Facts), label, web, estimate, user.
/// The most grams a portion is worked out for: 100 kg is more than any meal, and keeps `Int` from overflowing.
enum FoodPortionLimit { static let most = 100_000.0 }

struct SavedFood: Decodable, Identifiable, Hashable {
    let id: Int
    let name: String
    let brand: String
    let barcode: String?
    let kcal100g: Double
    let protein100g: Double
    let carbs100g: Double
    let fat100g: Double
    let servingG: Double?
    let usualG: Double?
    let source: String
    /// Nutri-Score, a to e, and NOVA (4 is ultra-processed), when known.
    var grade: String? = nil
    var nova: Int? = nil

    /// What logging with no grams uses: the usual portion, else one serving; nil when it has neither.
    var defaultGrams: Double? { usualG ?? servingG }

    /// Calories and macros for `grams`, rounded like the server's (calories to 10, grams to 1).
    func portion(_ grams: Double) -> (calories: Int, protein: Int, carbs: Int, fat: Int) {
        // Clamped so a huge typed amount can't overflow Int (100 kg is more than any meal).
        let k = (grams.isFinite ? min(max(grams, 0), FoodPortionLimit.most) : 0) / 100
        return (Int((kcal100g * k / 10).rounded()) * 10, Int((protein100g * k).rounded()),
                Int((carbs100g * k).rounded()), Int((fat100g * k).rounded()))
    }

    // convertFromSnakeCase turns kcal_100g into kcal100G.
    private enum CodingKeys: String, CodingKey {
        case id, name, brand, barcode, servingG, usualG, source, grade, nova
        case kcal100g = "kcal100G", protein100g = "protein100G", carbs100g = "carbs100G", fat100g = "fat100G"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        brand = try c.decodeIfPresent(String.self, forKey: .brand) ?? ""
        barcode = try c.decodeIfPresent(String.self, forKey: .barcode)
        kcal100g = try c.decode(Double.self, forKey: .kcal100g)
        protein100g = try c.decode(Double.self, forKey: .protein100g)
        carbs100g = try c.decode(Double.self, forKey: .carbs100g)
        fat100g = try c.decode(Double.self, forKey: .fat100g)
        servingG = try c.decodeIfPresent(Double.self, forKey: .servingG)
        usualG = try c.decodeIfPresent(Double.self, forKey: .usualG)
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
        grade = try c.decodeIfPresent(String.self, forKey: .grade)
        nova = try c.decodeIfPresent(Int.self, forKey: .nova)
    }
}

/// `GET /v1/food/barcode/{code}` and `POST /v1/food/label`: `food` is nil when nobody has the barcode yet.
struct FoodLookup: Decodable { let food: SavedFood? }
/// `POST /v1/food/label`: the photo of the nutrition facts, and a name when the photo doesn't show one.
struct LabelRequest: Encodable { let barcode: String; let photo: String; var name: String = "" }
/// `POST /v1/food/foods/{id}/log`: grams nil is the usual portion, else one serving; date nil is today.
struct FoodPortion: Encodable {
    var grams: Double?
    var date: String?
    /// The Coach chat it was scanned in, where the server posts the meal's card; nil is the Food log.
    var conversationId: String?
}
struct LoggedMeal: Decodable { let meal: Meal }

/// `GET /v1/food/recent`: what the user eats, to log it again with no model call (docs/API.md, "Food").
struct RecentFoods: Decodable {
    var foods: [RecentFood] = []
    var meals: [RecentMeal] = []
}

/// A saved food with how often it's eaten; its emoji guessed from the name. In the Latest order (`order=latest`)
/// it's one time it was had: when, how much and in which meal, so the same food can come more than once.
struct RecentFood: Decodable, Identifiable, Hashable {
    let food: SavedFood
    let emoji: String
    let uses: Int
    var eatenAt: String?
    var grams: Double?
    var mealId: Int?
    var meal: String?
    var id: String { mealId.map { "\(food.id)@\($0)" } ?? "\(food.id)" }

    private enum Keys: String, CodingKey { case emoji, uses, eatenAt, grams, mealId, meal }

    init(from decoder: Decoder) throws {
        food = try SavedFood(from: decoder)
        let c = try decoder.container(keyedBy: Keys.self)
        emoji = try c.decodeIfPresent(String.self, forKey: .emoji) ?? "🍽️"
        uses = try c.decodeIfPresent(Int.self, forKey: .uses) ?? 0
        eatenAt = try c.decodeIfPresent(String.self, forKey: .eatenAt)
        grams = try c.decodeIfPresent(Double.self, forKey: .grams)
        mealId = try c.decodeIfPresent(Int.self, forKey: .mealId)
        meal = try c.decodeIfPresent(String.self, forKey: .meal)
    }
}

/// A meal of several items had before (the latest of the same items), to have again.
struct RecentMeal: Decodable, Identifiable, Hashable {
    struct Item: Decodable, Hashable {
        let foodId: Int?
        let name: String
        let grams: Double?
    }
    let id: Int
    let name: String
    let emoji: String
    let calories: Int
    let times: Int
    let lastEaten: String?
    let items: [Item]
}

/// `POST /v1/food/foods/log`: several saved foods as one meal; grams nil is the usual portion.
struct FoodsLogRequest: Encodable {
    struct Item: Encodable { let foodId: Int; var grams: Double? }
    let items: [Item]
    var name: String?
    var date: String?
    var conversationId: String?
}

private extension KeyedDecodingContainer {
    /// A whole number the server might send as 650 or 650.0; nil when missing or null.
    func number(_ key: Key) throws -> Int? {
        if let n = try? decodeIfPresent(Int.self, forKey: key) { return n }
        return try decodeIfPresent(Double.self, forKey: key).map { Int($0.rounded()) }
    }
}

// MARK: - Apple Health

/// The night that ended on a health day's date (docs/API.md, "Health day").
struct SleepNight: Codable, Hashable {
    var bedtime: String
    var wake: String
    var asleepMin: Int
    var inBedMin: Int
    var awakeMin: Int?
    /// Stages are nil without a Watch.
    var deepMin: Int?
    var coreMin: Int?
    var remMin: Int?
    /// Times awake in the night: the gaps between its stretches of sleep.
    var awakenings: Int? = nil

    var bedtimeDate: Date? { Wire.parse(bedtime) }
    var wakeDate: Date? { Wire.parse(wake) }
}

/// Sleep in the day, apart from the night (a nap).
struct SleepNap: Codable, Hashable {
    var start: String
    var end: String
    var asleepMin: Int
}

struct HealthWorkout: Encodable, Equatable {
    var id: String
    var type: String
    var start: String
    var end: String
    var minutes: Int
    var kcal: Int?
    var km: Double?
    var avgHr: Int? = nil
    var maxHr: Int? = nil
}

/// One local day's summary. Nil fields are left out: no data.
struct HealthDay: Encodable, Equatable {
    var date: String
    var sleep: SleepNight?
    var restingHr: Int?
    /// Heart rate while asleep: the night's average and lowest (~15 min); recovery reads these.
    var sleepHr: Int? = nil
    var sleepHrLow: Int? = nil
    var hrvMs: Double?
    var respiratoryRate: Double?
    var wristTempC: Double?
    var steps: Int?
    var activeKcal: Int?
    var restingKcal: Int?  // Health's Resting Energy: what the food targets' proposal starts from
    var exerciseMin: Int?
    var inhalerUsage: Int?  // Health's Inhaler Usage: a limit habit may count from it
    var naps: [SleepNap]?  // nil when there were none
    var workouts: [HealthWorkout] = []
    var weightKg: Double?  // the day's latest weight; for the food targets
    var vo2max: Double?
    /// Heart rate for Strain (docs/API.md, "Health day"): the day's top, minutes per 5-bpm bucket, hourly averages.
    var maxHr: Int?
    var hrMinutes: [[Double]]?
    var hrHourly: [Int?]?
    /// State of Mind logged that day (iOS 18+), oldest first; nil when there was none.
    var moods: [HealthMood]? = nil
}

/// One State of Mind entry from Apple Health (docs/API.md, "Health day"): a daily mood or a moment's emotion.
struct HealthMood: Encodable, Equatable {
    var at: String
    var kind: String  // daily_mood, momentary_emotion
    var valence: Double  // -1 (very unpleasant) to 1 (very pleasant)
    var feeling: String?  // Apple's classification: very_unpleasant … very_pleasant
    var labels: [String]?
    var associations: [String]?
}

struct HealthUpload: Encodable { let days: [HealthDay] }

/// A health day as the server has it, for Settings → Apple Health: what has reached Aide.
struct HealthDayReading: Decodable, Hashable {
    struct Workout: Decodable, Hashable {
        var id: String? = nil
        let type: String
        let minutes: Int?
        var start: String?
        var end: String? = nil
        var kcal: Int?
        var avgHr: Int? = nil
    }
    let date: String
    let sleep: SleepNight?
    let restingHr: Int?
    let hrvMs: Double?
    let respiratoryRate: Double?
    let wristTempC: Double?
    let steps: Int?
    let activeKcal: Int?
    /// Health's Resting Energy; with the active, the day's total.
    var restingKcal: Int? = nil
    let exerciseMin: Int?
    let workouts: [Workout]?
    var naps: [SleepNap]? = nil
    /// 24 hourly averages, nil where there's no sample (since 2026-10-30).
    var hrHourly: [Int?]? = nil
    var sleepHr: Int? = nil
    var maxHr: Int? = nil
}

/// A day's Sleep, Recovery and Strain, worked out on the server (docs/API.md, "Scores").
struct HealthScores: Decodable, Hashable {
    /// One part of a score: what it is, how it did alone (0–100), and its share of the score.
    struct Part: Decodable, Hashable, Identifiable {
        let key: String
        let label: String
        /// Sleep's parts are text ("6h40 of 7h48"); recovery's a number with its usual and unit.
        let text: String?
        let value: Double?
        let usual: Double?
        /// Sleep's usual, written like its `text` ("0h58 · 12%"; since 2026-10-30).
        let usualText: String?
        /// Sleep's timed parts: tonight's minutes against the usual (since 2026-10-30).
        let diffMin: Int?
        let unit: String?
        let score: Int?
        let weight: Int
        var id: String { key }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            key = try c.decode(String.self, forKey: .key)
            label = try c.decodeIfPresent(String.self, forKey: .label) ?? key
            text = try? c.decodeIfPresent(String.self, forKey: .value)
            value = try? c.decodeIfPresent(Double.self, forKey: .value)
            usual = try? c.decodeIfPresent(Double.self, forKey: .usual)
            usualText = try? c.decodeIfPresent(String.self, forKey: .usual)
            diffMin = try? c.decodeIfPresent(Int.self, forKey: .diffMin)
            unit = try c.decodeIfPresent(String.self, forKey: .unit)
            score = try c.decodeIfPresent(Int.self, forKey: .score)
            weight = try c.decodeIfPresent(Int.self, forKey: .weight) ?? 0
        }
        private enum CodingKeys: String, CodingKey { case key, label, value, usual, unit, score, weight, diffMin }
    }

    struct Sleep: Decodable, Hashable {
        let score: Int
        let asleepMin: Int?
        let needMin: Int
        /// What the need is made of; nil from an older server.
        let need: Need?
        let debtMin: Int
        let contributors: [Part]
    }

    /// The night's need: your usual from past nights, more after a hard day, some of what the last nights were short.
    struct Need: Decodable, Hashable {
        let need: Int
        let base: Int
        let strain: Int
        let debt: Int
    }

    struct Calibrating: Decodable, Hashable { let days: Int; let needs: Int }

    struct Recovery: Decodable, Hashable {
        let score: Int?
        let level: String?
        let calibrating: Calibrating?
        /// "respiratory_rate", "wrist_temp": each holds the score at 50 at most.
        let flags: [String]
        let contributors: [Part]
    }

    struct StrainWorkout: Decodable, Hashable, Identifiable {
        let id: String
        let type: String
        let minutes: Int?
        let strain: Int
    }

    struct Strain: Decodable, Hashable {
        let score: Int
        let trimp: Double
        /// From workouts alone, until heart rate comes from the phone.
        let estimated: Bool
        /// The day's band, from recovery: [low, high].
        let target: [Int]?
        let restHr: Int?
        let maxHr: Int?
        /// Minutes in 50–60, 60–70, 70–80, 80–90 and 90–100% of the heart-rate reserve.
        let zones: [Int]
        /// Where zones 1–5 start in bpm, then the max; nil from an older server.
        let zoneBpm: [Int]?
        let workouts: [StrainWorkout]
    }

    struct Load: Decodable, Hashable {
        let acute: Double
        let chronic: Double
        let ratio: Double
        /// detraining, maintaining, building, overreaching
        let label: String
        /// The two averages as strain %, the 7 days' strain (oldest first) and the label's reason in a sentence;
        /// nil from a server before 2026-10-30.
        var acuteStrain: Int? = nil
        var chronicStrain: Int? = nil
        var days: [Int?]? = nil
        var why: String? = nil
    }

    struct Vital: Decodable, Hashable {
        let value: Double?
        let usual: Double?
        let low: Double?
        let high: Double?
    }

    struct Vitals: Decodable, Hashable {
        var hrvMs: Vital?
        var sleepHr: Vital?
        var restingHr: Vital?
        var respiratoryRate: Vital?
        var wristTempC: Vital?
        var asleepMin: Vital?
    }

    let date: String
    let sleep: Sleep?
    let recovery: Recovery?
    let strain: Strain?
    let load: Load?
    let vitals: Vitals?
    let line: String
}

/// One day's three scores, for the trend charts; nil where there's no data.
struct ScoreDay: Decodable, Hashable {
    let date: String
    let sleep: Int?
    let recovery: Int?
    let strain: Int?
}
struct ScoreHistory: Decodable { let days: [ScoreDay] }

struct HealthDayList: Decodable { let days: [HealthDayReading] }
struct HealthUploadResult: Decodable {
    let saved: Int
    /// Habits this upload checked through workouts.
    let checked: [Habit]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        saved = try c.decodeIfPresent(Int.self, forKey: .saved) ?? 0
        checked = try c.decodeIfPresent([Habit].self, forKey: .checked) ?? []
    }
    private enum CodingKeys: String, CodingKey { case saved, checked }
}

/// `source` is "shortcut" or "app".
struct WakeRequest: Encodable { let at: String; let source: String; let day: HealthDay? }
struct WakeResult: Decodable {
    let started: Bool
    /// When not started: "already", "off" or "outside_hours".
    let reason: String?
}

/// How last night and today compare with your usual numbers (docs/API.md, "Sleep and recovery").
struct Recovery: Decodable, Hashable {
    let level: String // "good", "normal" or "low"
    let summary: String
    /// 0–100 (docs/API.md, "Scores"); nil from an older server or while calibrating.
    var score: Int? = nil
    let hrvMs: Double?
    let hrvUsualMs: Double?
    let restingHr: Int?
    let restingHrUsual: Int?
}

struct MailItem: Decodable, Identifiable, Hashable {
    let id: String
    let from: String
    let subject: String
    let preview: String?
    let receivedAt: String?
    let unread: Bool

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        from = try c.decodeIfPresent(String.self, forKey: .from) ?? ""
        subject = try c.decodeIfPresent(String.self, forKey: .subject) ?? "(no subject)"
        preview = try c.decodeIfPresent(String.self, forKey: .preview)
        receivedAt = try c.decodeIfPresent(String.self, forKey: .receivedAt)
        unread = try c.decodeIfPresent(Bool.self, forKey: .unread) ?? false
    }
    private enum CodingKeys: String, CodingKey { case id, from, subject, preview, receivedAt, unread }
}

/// A reply Secretary drafted, waiting for you to send it with a tap (docs/API.md, "Mail drafts").
struct MailDraft: Decodable, Identifiable, Hashable {
    let id: Int
    let from: String
    let fromAddress: String?
    let subject: String
    let preview: String?
    let receivedAt: String?
    /// What the mail asks of you, in a few words.
    let why: String?
    let body: String
    let agent: String

    /// "Dinner Friday? · Anna asks if Friday at 8 works"
    var detail: String {
        [subject, why].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// The subject the reply goes out with.
    var replySubject: String {
        subject.lowercased().hasPrefix("re:") ? subject : "Re: \(subject)"
    }
}

struct DigestSection: Decodable, Identifiable {
    enum Content {
        case calendar([CalendarEvent])
        case mail([MailItem])
        case reminders([Reminder])
        case habits([Habit])
        case sleep(SleepNight, usualAsleepMin: Int?, score: Int?)
        case recovery(Recovery)
        case objectives([Objective], period: String)
        case replies([MailDraft])
        case weather(DigestWeather)
        case bedtime(BedtimePlan)
        case deliveries([Delivery])
        case text(String)
        case unknown // a section type this app version doesn't know: skipped
    }
    let id = UUID()
    let title: String
    let content: Content

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        switch try c.decode(String.self, forKey: .type) {
        case "calendar": content = .calendar(try c.decode([CalendarEvent].self, forKey: .events))
        case "mail": content = .mail(try c.decode([MailItem].self, forKey: .items))
        case "reminders": content = .reminders(try c.decode([Reminder].self, forKey: .reminders))
        case "habits": content = .habits(try c.decode([Habit].self, forKey: .habits))
        case "sleep": content = .sleep(try c.decode(SleepNight.self, forKey: .sleep),
                                       usualAsleepMin: try c.decodeIfPresent(Int.self, forKey: .usualAsleepMin),
                                       score: try c.decodeIfPresent(Int.self, forKey: .score))
        case "recovery": content = .recovery(try Recovery(from: decoder))
        case "objectives": content = .objectives(try c.decode([Objective].self, forKey: .objectives),
                                                 period: try c.decodeIfPresent(String.self, forKey: .period) ?? "day")
        case "replies": content = .replies(try c.decode([MailDraft].self, forKey: .drafts))
        case "weather": content = (try? c.decode(DigestWeather.self, forKey: .weather)).map { .weather($0) } ?? .unknown
        case "bedtime": content = (try? c.decode(BedtimePlan.self, forKey: .bedtime)).map { .bedtime($0) } ?? .unknown
        case "deliveries": content = (try? c.decode([Delivery].self, forKey: .deliveries)).map { .deliveries($0) } ?? .unknown
        case "text": content = .text(try c.decode(String.self, forKey: .text))
        default: content = .unknown
        }
    }
    private enum CodingKeys: String, CodingKey {
        case type, title, events, items, reminders, habits, sleep, usualAsleepMin, score, text, objectives, period, drafts
        case weather, bedtime, deliveries
    }
}

/// The day's weather in a one-day digest (docs/API.md, "Weather"). Temperatures in °C.
struct DigestWeather: Decodable, Hashable {
    struct Now: Decodable, Hashable {
        let temp: Int
        let feels: Int?
        let words: String
        let symbol: String
    }
    struct Rain: Decodable, Hashable {
        let from: String
        let to: String
        let chance: Int
        let mm: Double?
        let snow: Bool?
    }
    struct Hour: Decodable, Hashable, Identifiable {
        let at: String
        let temp: Int
        let rainChance: Int
        let symbol: String
        var id: String { at }
    }
    let place: String?
    let summary: String
    let high: Int
    let low: Int
    let words: String
    let symbol: String
    let now: Now?
    let rain: Rain?
    let flags: [String]?
    let hours: [Hour]?
    /// On a chat's weather card (since 2026-12-10): "<place>|<date>", the day, and, asked about now, the week after it.
    var id: String?
    var date: String?
    var days: [WeekDay]?
    struct WeekDay: Decodable, Hashable, Identifiable {
        let date: String
        let high: Int
        let low: Int
        let symbol: String
        let words: String
        let rainChance: Int?
        var id: String { date }
    }
}

struct Digest: Decodable {
    let kind: String
    let generatedAt: String?
    let greeting: String
    let sections: [DigestSection]
}

// MARK: - Objectives

/// One specialist's objective for a day, a week or a month (docs/API.md, "Objectives").
struct Objective: Decodable, Identifiable, Hashable {
    struct Measure: Decodable, Hashable {
        let type: String
        /// What it counts, for people: "check-ins of Run".
        let label: String?
        /// The reminder that ticks a `reminder` measure.
        let reminder: String?
        /// Where it comes from, in a word or two: "Apple Health", the habit's name. Nil from an older server.
        let origin: String?

        enum CodingKeys: String, CodingKey { case type, label, reminder, origin = "source" }
    }
    let id: String
    let agent: String
    let period: String
    let start: String
    let end: String
    var title: String
    let why: String?
    let measure: Measure?
    var progress: Int
    var target: Int
    var done: Bool
    /// proposed, active, dropped or lapsed.
    var status: String
    let parent: String?
    let addedBy: String?
    /// A checklist; nil from a server older than steps.
    var steps: [ObjectiveStep]?
    /// Local "YYYY-MM-DDTHH:MM" it only makes sense before (a mid-term), or nil.
    var due: String?
    /// On a proposal: when it starts by itself (ISO with offset). Nil otherwise, or it waits for an OK.
    var startsAt: String?
    /// A week's measured objective, Monday to Sunday; `count` nil for days to come.
    var days: [ObjectiveDay]?

    var isProposed: Bool { status == "proposed" }
    var isLapsed: Bool { status == "lapsed" }
    /// Ticked by hand (or step by step): no measure behind it.
    var isManual: Bool { measure == nil }
    /// Ticked when this reminder is done.
    var reminderID: String? { measure?.type == "reminder" ? measure?.reminder : nil }
    /// Ticked by tapping: a hand-ticked one, or one tied to a reminder (the tap completes the reminder). The rest
    /// tick themselves from the data.
    var canTick: Bool { !isLapsed && (isManual || reminderID != nil) }
}

struct ObjectiveDay: Decodable, Hashable {
    let date: String
    let count: Int?
}

struct ObjectiveStep: Codable, Hashable {
    var text: String
    var done: Bool
}

extension Objective.Measure {
    /// Where its progress comes from, for people.
    var source: String {
        switch type {
        case "habit": "your check-ins of that habit"
        case "practice": "the practice exams you finish"
        case "review": "the questions and flashcards you review"
        case "notes": "the notebook topics written or revised"
        case "food": "your food log"
        case "sleep": "your sleep in Apple Health"
        case "steps": "your steps in Apple Health"
        case "reminder": "its reminder"
        default: "your data"
        }
    }
}

/// One period's objectives: the day, the week or the month around a date.
struct ObjectiveBlock: Decodable, Hashable {
    let period: String
    let start: String
    let end: String
    let planned: Bool
    /// When its waiting proposals start by themselves; nil when none waits.
    var startsAt: String?
    var objectives: [Objective]

    var proposed: [Objective] { objectives.filter(\.isProposed) }
}

struct ObjectivesOverview: Decodable {
    var day: ObjectiveBlock
    var week: ObjectiveBlock
    var month: ObjectiveBlock

    subscript(period: String) -> ObjectiveBlock {
        get { period == "week" ? week : period == "month" ? month : day }
        set {
            switch period {
            case "week": week = newValue
            case "month": month = newValue
            default: day = newValue
            }
        }
    }

    /// Proposals waiting for your OK, in all three periods.
    var waiting: Int { day.proposed.count + week.proposed.count + month.proposed.count }
}

struct ObjectivePatch: Encodable {
    var title: String?
    var done: Bool?
    var status: String?
    var target: Int?
    /// Replaces the list.
    var steps: [ObjectiveStep]?
}
struct NewObjective: Encodable { let agent: String; let period: String; let title: String; var steps: [String] = [] }
struct ObjectivesAccept: Encodable { let period: String; let date: String; var ids: [String]?; var drop: [String]? }
struct ObjectivesPlan: Encodable { let period: String; let date: String }

struct DigestSchedule: Codable, Equatable {
    var enabled: Bool
    var time: String // "HH:MM" in the server's zone
    var weekday: Int? // weekly: 1 = Monday
    var day: Int? // monthly: 1–31
}

/// The wake-up briefing has no time: it runs when you get up.
struct WakeSchedule: Codable, Equatable { var enabled: Bool }

struct DigestSettings: Codable, Equatable {
    var daily: DigestSchedule // the morning digest
    var wake: WakeSchedule? // nil from older servers; left out when saving, so the server keeps its value
    var evening: DigestSchedule?
    var weekly: DigestSchedule
    var monthly: DigestSchedule
}

// MARK: - Reminder sync

/// A reminder changed on the phone. Nullable fields are always sent (`"id": null` means created on the phone).
struct ReminderChange: Encodable, Equatable {
    var id: String?
    var appleId: String
    var title: String
    var notes: String
    var dueAt: String?
    var completed: Bool
    var modifiedAt: String
    var deleted: Bool
    var list: String?
    /// The reminder's place from its location alarm, or nil (sent as null: the place is gone).
    var location: ReminderPlace?

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(appleId, forKey: .appleId)
        try c.encode(title, forKey: .title)
        try c.encode(notes, forKey: .notes)
        try c.encode(dueAt, forKey: .dueAt)
        try c.encode(completed, forKey: .completed)
        try c.encode(modifiedAt, forKey: .modifiedAt)
        try c.encode(deleted, forKey: .deleted)
        try c.encodeIfPresent(list, forKey: .list)
        try c.encode(location, forKey: .location)
    }
    private enum CodingKeys: String, CodingKey {
        case id, appleId, title, notes, dueAt, completed, modifiedAt, deleted, list, location
    }
}

struct SyncRequest: Encodable {
    var cursor: String?
    var changes: [ReminderChange]
    /// Every Apple Reminders list on the phone, by name, and the one reminders without a list go to.
    var lists: [String] = []
    var defaultList: String?

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(cursor, forKey: .cursor)
        try c.encode(changes, forKey: .changes)
        try c.encode(lists, forKey: .lists)
        try c.encode(defaultList, forKey: .defaultList)
    }
    private enum CodingKeys: String, CodingKey { case cursor, changes, lists, defaultList }
}

struct SyncResponse: Decodable {
    let cursor: String
    let reminders: [Reminder]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // The cursor is opaque; accept a number in case the server sends one.
        if let s = try? c.decode(String.self, forKey: .cursor) {
            cursor = s
        } else {
            cursor = String(try c.decode(Int.self, forKey: .cursor))
        }
        reminders = try c.decode([Reminder].self, forKey: .reminders)
    }
    private enum CodingKeys: String, CodingKey { case cursor, reminders }
}

// MARK: - Activity and approvals (docs/API.md, "Activity and approvals")

/// One thing an agent did.
struct ActivityItem: Decodable, Identifiable, Hashable {
    let id: Int
    let ts: String
    let agent: String
    /// action, queued, confirmed, failed, cancelled, routine, watch, quiet, ask, message, objectives, digest;
    /// others show as a plain line.
    let kind: String
    let title: String
    var detail: String?
    /// The chat it happened in: a chat id, "main", "team", or nil.
    var conversationId: String?
    /// A grouped row (`grouped=true`): how many lines it folds, who, and the lines, newest first. Nil for one line.
    var count: Int?
    var agents: [String]?
    var children: [ActivityItem]?

    var date: Date? { Wire.parse(ts) }
}

struct ActivityPage: Decodable {
    let items: [ActivityItem]
    /// The `before` for the next page; nil at the end.
    var next: Int?
}

/// An action in the confirmation queue, with who queued it and from where.
struct QueuedAction: Decodable, Identifiable, Hashable {
    let id: Int
    let summary: String
    let agent: String
    var conversationId: String?
    var createdAt: String?
    var expiresAt: String?
    /// What to draw instead of the plain summary: an errand's order. nil for the rest.
    var detail: PurchaseDetail?
    /// An email to send, whole, to draw instead of the summary; nil for the rest.
    var mail: OutgoingMail?

    /// An order to place: its items, total and address, with the Confirm.
    var purchase: PurchaseDetail? { detail?.kind == "purchase" ? detail : nil }
    /// A timed drop's limits, confirmed once, before the sale.
    var drop: PurchaseDetail? { detail?.kind == "drop" ? detail : nil }
    /// Confirmed from its own sheet, never with Confirm all.
    var reviewed: Bool { purchase != nil || drop != nil }
}

/// Everything waiting for your OK, and the routines coming up.
struct Approvals: Decodable {
    var waiting: Int
    var actions: [QueuedAction]
    /// Each period's plan with proposals waiting (only those in `objectives`); nil from an older server.
    var plans: [ObjectiveBlock]?
    var objectives: [Objective]
    var proposals: [NotebookProposal]
    /// Proposals applied and being written, the one at work first; nil from a server before them.
    var writing: [NotebookProposal]?
    /// Reply drafts waiting to be sent; nil from a server before them.
    var drafts: [MailDraft]?
    var writer: WriterPause?
    var upcoming: [Routine]
    /// Browser errands that need you (log in, answer, go on); nil from a server before them.
    var errands: [Errand]?
}

/// A draft's text as edited in the app; nil sends it as drafted.
struct DraftBody: Encodable { let body: String? }
struct DraftSent: Decodable { let ok: Bool; let draft: MailDraft }

/// Which queued actions to confirm or cancel.
struct ActionIDs: Encodable { let ids: [Int] }
/// A Confirm of an errand's send "and the rest like it" (`rest`, docs/API.md).
struct ConfirmIDs: Encodable { let ids: [Int]; let rest: Bool }

// MARK: - Dates

/// ISO 8601 with offset for times, `YYYY-MM-DD` for days.
enum Wire {
    private static let plain = ISO8601DateFormatter()
    private static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// Each text read once (2026-12-14): the models keep their times as text and read them on every look (an event's
    /// `startDate`, in the week card's loops), and those reads took 2.5 s of the main thread at launch.
    private static let memo = Memo()

    private final class Memo: @unchecked Sendable {
        private let lock = NSLock()
        private var dates: [String: Date] = [:]

        func date(_ s: String, _ read: (String) -> Date?) -> Date? {
            lock.lock()
            if let known = dates[s] { lock.unlock(); return known }
            lock.unlock()
            guard let date = read(s) else { return nil }
            lock.lock()
            if dates.count > 50_000 { dates.removeAll(keepingCapacity: true) }
            dates[s] = date
            lock.unlock()
            return date
        }
    }

    static func parse(_ s: String) -> Date? { memo.date(s) { plain.date(from: $0) ?? fractional.date(from: $0) } }

    /// UTC, e.g. `2026-10-18T11:20:00Z`. For `modified_at`.
    static func utc(_ d: Date) -> String { plain.string(from: d) }

    /// Local offset, e.g. `2026-10-20T17:00:00+02:00`. For `due_at`.
    static func local(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.timeZone = .current
        return f.string(from: d)
    }

    private static let dayMemo = Memo()

    static func day(_ s: String) -> Date? { dayMemo.date(s) { dayFormatter.date(from: $0) } }
    static func dayString(_ d: Date) -> String { dayFormatter.string(from: d) }
}

// MARK: Nudges (docs/API.md, "Nudges")

/// What a device needs for its nudges (#84): tonight's bedtime steps, the timed events of the next day, the Work list
/// (off task while a focus event is on) and whether a focus session is on (then it stays quiet).
struct NudgePlan: Decodable {
    var bedtime: BedtimeNudges?
    var events: [NudgeEvent]
    var list: ScreenList?
    var focus: Bool
}

struct BedtimeNudges: Decodable, Equatable {
    /// The morning the night ends on (the plan's date).
    let date: String
    let bedtime: String
    let wake: String
    let steps: [BedtimeStep]
}

/// One of the evening's nudges: due from `at` until `until` (the next one).
struct BedtimeStep: Decodable, Hashable {
    /// `hour`, `half`, `now` or `late`.
    let step: String
    let at: String
    let until: String
    let title: String
    let body: String
}

struct NudgeEvent: Decodable, Hashable {
    let id: String?
    let title: String
    let start: String
    let end: String
    /// `study` (the study calendar), `asked` (#focus) or `other` (quiets the bedtime nudges while on).
    let kind: String
    let course: NudgeCourse?
}

struct NudgeCourse: Decodable, Hashable {
    let id: Int
    let name: String
}

/// A nudge shown on this device, or its answer later under the same key.
struct NudgeLog: Encodable {
    let key: String
    let device: String
    /// `bedtime` or `offtask`.
    let kind: String
    /// `hour`, `half`, `now`, `late`; `first`, `again`, `lock` (the server makes a 15-minute lock on the Work list).
    let step: String
    let at: String
    var night: String?
    var app: String?
    var event: String?
    var eventStart: String?
    var eventEnd: String?
    var courseId: Int?
    /// `snooze`, `going`; `back`, `not_now`; nil before there's one.
    var answer: String?
}

struct NudgeKept: Decodable {
    let key: String
    // A `lock` step's answer also has `lock` (the lock made, or null): not read here, so a change to the lock's
    // shape can't make a nudge fail to send. The lock itself comes with the next /v1/locks.
}

extension JSONDecoder {
    static let api: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()
}

extension JSONEncoder {
    static let api: JSONEncoder = {
        let e = JSONEncoder()
        e.keyEncodingStrategy = .convertToSnakeCase
        return e
    }()
}

// MARK: Course notebooks (docs/API.md, "Notebook")

/// A course's notebook (docs/API.md, "Notebook"). The course chat's progress bar only needs `writing` and `step`.
struct NotebookStatus: Decodable {
    var writing: NotebookProposal?
    var started: Bool?
    var busy: Bool?
    /// What Professor is doing now, while `busy`: "Writing The IS-LM model, Crowding out".
    var step: String?
    var exam: String?
    var introduction: String?
    var topics: [NotebookTopic]?
    var proposals: [NotebookProposal]?
    /// Topics with formulas: the formula sheet shows when there's at least one.
    var formulas: Int?
    /// Topics with a set of exercises.
    var exercises: Int?
    /// Mock exams written for the course.
    var mocks: Int?
}

struct FormulaSheet: Decodable {
    let course: Int
    let body: String
}

/// A topic's solved exercises; `body` only when read one at a time.
struct ExerciseSet: Decodable, Identifiable, Hashable {
    struct Topic: Decodable, Hashable {
        let id: String
        let title: String
    }
    let id: String
    let topic: Topic
    var count: Int?
    /// From the course's exercise sheets and past exams; the rest are new.
    var fromMaterial: Int?
    var new: Int?
    var checked: Bool?
    var body: String?
}

struct ExerciseSetList: Decodable {
    let sets: [ExerciseSet]
}

struct ExercisesBody: Encodable {
    let topics: [String]?
}

struct NotebookProposal: Decodable, Hashable, Identifiable {
    let id: String
    var progress: NotebookProgress?
    var kind: String?
    var status: String?
    var items: [ProposalItem]?
    var material: [String]?
    var result: String?
    var course: Int?
    /// In approvals only: the course's name and its Professor chat.
    var courseName: String?
    var conversationId: String?
    /// In approvals' `writing` only: what the one at work is doing; nil while it waits its turn.
    var step: String?
}

struct ProposalItem: Decodable, Hashable, Identifiable {
    let n: Int
    var topic: String?
    let title: String
    var add: String?
    var sources: [String]?
    var id: Int { n }
}

struct NotebookProgress: Decodable, Hashable { let done: Int; let total: Int }

struct NotebookTopic: Decodable, Hashable, Identifiable {
    let id: String
    let position: Int
    let title: String
    var summary: String?
    var written: Bool?
    var questions: Int?
    var cards: Int?
    var edited: Bool?
    /// The topics it builds on (#66; newer servers).
    var buildsOn: [QuizTopicRef]? = nil
}

/// A topic a missed answer builds on, not retained now (#66): `retention` 0–1.
struct WeakTopic: Decodable, Hashable {
    let id: String
    let title: String
    var retention: Double?
}

/// A topic page, as `GET /v1/topics/{id}?plain=true`: maths as Unicode, links as text.
struct TopicPage: Decodable {
    let id: String
    let title: String
    var summary: String?
    var body: String?
    var cardsList: [Flashcard]?
    var sources: [String]?
    /// The same sources' files, to open at the page (newer servers).
    var sourceFiles: [TopicSourceFile]?
    /// The topics it builds on (#66).
    var buildsOn: [QuizTopicRef]?
}

struct Flashcard: Decodable, Hashable { let q: String; let a: String }

struct ProposalApplyBody: Encodable { var items: [Int]? }

// MARK: Who writes the notes (docs/API.md, "Who writes the notes")

struct NotesWriter: Decodable, Equatable {
    var engine: String
    /// Routines, watches, digests, drafts and titles; nil from a server older than the switch.
    var background: String?
    var available: Bool?
    var usage: PlanUsage?
    var paused: WriterPause?
    var openrouterUntil: String?

    var onPlan: Bool { engine == "claude" }
    var backgroundOnPlan: Bool { background == "claude" }
}

/// The plan's windows as Claude Code last reported them. Fixed keys: the decoder's snake-case rule renames
/// dictionary keys too.
struct PlanUsage: Decodable, Equatable {
    var fiveHour: PlanWindow?
    var sevenDay: PlanWindow?
}

struct PlanWindow: Decodable, Equatable {
    var used: Double?
    var resetsAt: String?

    var resets: Date? { resetsAt.flatMap(Wire.parse) }
}

struct WriterPause: Decodable, Equatable {
    var since: String?
    var resetsAt: String?
    var window: String?
    var course: Int?

    var resets: Date? { resetsAt.flatMap(Wire.parse) }
}

/// Either switch, or both; a nil one is left out and stays as it is.
struct WriterChoice: Encodable { var engine: String?; var background: String? }
struct WriterDecision: Encodable { var use: String }

// MARK: Practice exams (docs/API.md, "Practice exams")

/// What a course's practice exams can draw on, and the past ones.
struct QuizBank: Decodable {
    let course: Int
    var exam: String?
    var questions = 0
    var unseen = 0
    var toReview = 0
    /// Flashcards and the course's own exercises a practice exam can add (since 2026-10-31).
    var cards = 0
    var exercises = 0
    var topics: [QuizBankTopic] = []
    var scoring: QuizScoring?
    var past: [Quiz] = []
    /// Spaced repetition (since 2026-11-07): questions and flashcards due today, never-answered ones today's Due today
    /// deck can still bring in, and the first day something is due after today ("2026-11-09").
    var due: Int?
    var new: Int?
    var nextDue: String?
    /// The next exam's date ("2026-11-28") while the schedule is tighter for it (from three weeks before), else nil.
    var beforeExam: String?
}

struct QuizBankTopic: Decodable, Identifiable, Hashable {
    let id: String
    let title: String
    let questions: Int
    var cards: Int?
    var exercises: Int?
    var known: Int?
    var learning: Int?
    var unseen: Int?
    var due: Int?
    var retention: Double?
}
struct QuizScoring: Decodable, Hashable { let right: Double; let wrong: Double; var blank: Double? }

struct Quiz: Decodable, Identifiable, Hashable {
    /// Empty in an offline round (`OfflineRounds`) until the device gives it its own.
    var id: String
    /// "exam" (a practice exam), "chat" (Professor quizzing in the course chat), "mock" (a mock exam) or "study"
    /// (the Study page).
    var kind: String?
    /// "Practice exam", "Mock exam 1", "Quiz", "Due today".
    var title: String?
    /// "due": the Due today deck (since 2026-11-07).
    var deck: String?
    /// The mock exam taken, when it's one.
    var mock: String?
    var scoring: QuizScoring?
    let course: Int
    var minutes: Int?
    var count = 0
    var startedAt: String?
    var finishedAt: String?
    var score: QuizScore?
    /// None in the bank's `past`, a mock's `last` and the chat's card.
    var questions: [QuizQuestion] = []
    /// The questions answered one at a time while taking it (`check`): they came back with their key.
    var checked: [Int] = []
    /// An offline round's Italian as it came down (the texts translated so far), for EN | IT with no server.
    var it: QuizTranslation?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        kind = try c.decodeIfPresent(String.self, forKey: .kind)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        mock = try c.decodeIfPresent(String.self, forKey: .mock)
        scoring = try c.decodeIfPresent(QuizScoring.self, forKey: .scoring)
        course = try c.decode(Int.self, forKey: .course)
        minutes = try c.decodeIfPresent(Int.self, forKey: .minutes)
        count = try c.decodeIfPresent(Int.self, forKey: .count) ?? 0
        startedAt = try c.decodeIfPresent(String.self, forKey: .startedAt)
        finishedAt = try c.decodeIfPresent(String.self, forKey: .finishedAt)
        score = try c.decodeIfPresent(QuizScore.self, forKey: .score)
        questions = try c.decodeIfPresent([QuizQuestion].self, forKey: .questions) ?? []
        checked = try c.decodeIfPresent([Int].self, forKey: .checked) ?? []
        it = try? c.decodeIfPresent(QuizTranslation.self, forKey: .it)
    }
    private enum CodingKeys: String, CodingKey {
        case id, kind, title, mock, scoring, course, minutes, count, startedAt, finishedAt, score, questions, checked, it
    }
}

struct QuizQuestion: Decodable, Identifiable, Hashable {
    let n: Int
    var topic: QuizTopicRef
    var text: String
    var options: [QuizOption] = []
    /// "open" for an open question (a mock's, or the course's exercise; answered in words or photos, marked after),
    /// "card" for a flashcard (turned, then marked right or wrong by you); nil for multiple choice.
    var type: String?
    var points: Double?
    /// Where it comes from: the course's own material, or written by Professor. Nil on quizzes from before.
    var source: QuizSource?
    /// A practice round's: the passage of the notes it turns on, there from the start, shown folded.
    var hint: String?
    /// Missed in an earlier practice round and asked again first; not in this one's score.
    var redo: Bool?
    /// The question's id by its text (from 2026-12-02): the same in the offline round, for its key.
    var qkey: String?
    // Once finished:
    var answer: String?
    var key: String?
    var correct: Bool?
    var explanation: String?
    // An open question's, once finished: `awarded` nil while it's marked, or if it couldn't be.
    var response: QuizResponse?
    var awarded: Double?
    var feedback: String?
    var modelAnswer: String?
    var rubric: String?
    /// Checked wrong: a topic it builds on that isn't retained (#66).
    var weakPrerequisite: WeakTopic? = nil
    var id: Int { n }
    var isOpen: Bool { type == "open" }
    var isCard: Bool { type == "card" }
}

struct QuizSource: Decodable, Hashable {
    /// "course" or "professor".
    let kind: String
    /// The course's file and page: "Sheet of 28 Sep, p. 1".
    var name: String?
    var fromCourse: Bool { kind == "course" }
}

struct QuizResponse: Decodable, Hashable { var text: String?; var photos: [String]? }

struct QuizTopicRef: Decodable, Hashable { let id: String; let title: String }
struct QuizOption: Decodable, Hashable { let letter: String; let text: String }

/// A quiz's questions in another language (Italian), translated once on the server and kept: laid over the
/// questions shown, by number (an option by its letter). A text that didn't come back stays as written.
struct QuizTranslation: Decodable, Hashable {
    /// The quiz's; empty in an offline round's until it's taken (`OfflineRounds.taking`).
    var id: String
    let lang: String
    let questions: [Question]

    struct Question: Decodable, Hashable {
        let n: Int
        var text: String?
        var options: [QuizOption] = []
        var hint: String?
        var explanation: String?
        var modelAnswer: String?
        var rubric: String?
        var topicTitle: String?
        /// A flashcard's back.
        var key: String?
    }

    /// `question` in this language; answers, keys (letters) and marks as they are.
    func apply(_ question: QuizQuestion) -> QuizQuestion {
        guard let t = questions.first(where: { $0.n == question.n }) else { return question }
        var out = question
        out.text = t.text ?? question.text
        out.topic = QuizTopicRef(id: question.topic.id, title: t.topicTitle ?? question.topic.title)
        out.options = question.options.map { o in
            t.options.first { $0.letter == o.letter }.map { QuizOption(letter: o.letter, text: $0.text) } ?? o
        }
        out.hint = question.hint.map { t.hint ?? $0 }
        out.explanation = question.explanation.map { t.explanation ?? $0 }
        out.modelAnswer = question.modelAnswer.map { t.modelAnswer ?? $0 }
        out.rubric = question.rubric.map { t.rubric ?? $0 }
        if question.isCard { out.key = question.key.map { t.key ?? $0 } }
        return out
    }
}

struct QuizScore: Decodable, Hashable {
    let points: Double
    let max: Double
    let right: Int
    let wrong: Int
    let blank: Int
    var topics: [QuizTopicScore]?
    /// A mock exam's open answers are still being marked.
    var grading: Bool?
    /// How long the answers took (from 2026-12-02): all together and on average, over the `timed` ones.
    var seconds: Double?
    var perQuestion: Double?
    var timed: Int?
}

/// Seconds as "48 s" or "1 min 20 s".
func paceText(_ seconds: Double) -> String {
    let s = Int(seconds.rounded())
    return s < 60 ? "\(s) s" : s % 60 == 0 ? "\(s / 60) min" : "\(s / 60) min \(s % 60) s"
}

struct QuizTopicScore: Decodable, Identifiable, Hashable {
    let id: String
    let title: String
    let right: Int
    let wrong: Int
    let blank: Int
    var total: Int { right + wrong + blank }
}

/// A review session in the timetable calendar (docs/API.md, "Quizzes and review sessions").
struct ReviewSession: Decodable, Identifiable, Hashable {
    let id: String
    let course: Int
    let start: String
    let minutes: Int
    var topics: [String] = []
    /// study (topics not learnt yet), practice or review; absent from an older server (review).
    var kind: String?
    /// The course's name, on the chat card when one starts.
    var name: String?

    /// What the calendar calls it: "Study", "Practice" or "Review".
    var label: String {
        switch kind {
        case "study": return "Study"
        case "practice": return "Practice"
        default: return "Review"
        }
    }
}
struct ReviewSessionList: Decodable { let sessions: [ReviewSession] }

/// A mock exam: a paper like the real exam (docs/API.md, "Mock exams").
struct MockExam: Decodable, Identifiable, Hashable {
    let id: String
    let course: Int
    let number: Int
    let title: String
    /// The course's own paper it was copied from; nil for one Aide wrote.
    var source: MockSource?
    var minutes: Int?
    var scoring: QuizScoring?
    var count = 0
    var mcq = 0
    var open = 0
    var points: Double = 0
    var createdAt: String?
    var taken: Int?
    var best: Double?
    /// A practice round started and not handed in: opened again, it carries on.
    var going: MockGoing?
    /// A practice round (a few topics, cases with hints), not a paper like the real exam.
    var round: Bool?
    /// The last time it was handed in, with its score.
    var last: Quiz?

    static func == (a: MockExam, b: MockExam) -> Bool {
        a.id == b.id && a.taken == b.taken && a.best == b.best && a.going == b.going
    }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct MockSource: Decodable { let id: String; let name: String }

struct MockGoing: Decodable, Hashable { let answered: Int; let count: Int }

/// What a course's practice rounds show (docs/API.md, "Practice rounds").
struct QuizMisses: Decodable {
    var answers = 0
    var right = 0
    var questions = 0
    var stillWrong = 0
    /// The average time to answer, over the `timed` answers (from 2026-12-02); nil before any.
    var perQuestion: Double?
    var timed: Int?
    var topics: [Topic] = []
    var missed: [Missed] = []

    struct Topic: Decodable, Identifiable {
        let id: String
        let title: String
        let answers: Int
        let right: Int
        let questions: Int
        let stillWrong: Int
        var perQuestion: Double?
    }

    struct Missed: Decodable, Identifiable {
        let topic: QuizTopicRef
        let text: String
        let key: String
        let keyText: String
        let explanation: String
        let hint: String
        let asked: Int
        let missed: Int
        let lastRight: Bool
        var id: String { text }
    }
}

struct MockExamList: Decodable { let mocks: [MockExam] }

/// A course's practice rounds with their keys, to take one with no server (docs/API.md, "Practice rounds offline").
struct OfflineRoundList: Decodable {
    let course: Int
    var rounds: [Quiz] = []
}

/// A practice round taken on the device, sent once the server answers (`POST /v1/quizzes/offline`).
struct OfflineRoundBody: Encodable {
    let clientId: String
    let course: Int
    let mock: String
    let questions: [String]
    let answers: [String: String]
    let seconds: [String: Double]
    let startedAt: String
    let finishedAt: String
}

struct QuizStartBody: Encodable {
    let course: Int
    var count: Int?
    var cards: Int?
    var exercises: Int?
    var minutes: Int?
    var topics: [String]?
    var mock: String?
    /// "study": a study session (the Study page), untimed, each answer marked as it's checked.
    var kind: String?
    /// A study session's flashcards answered in words, marked by the model.
    var write: Int?
    /// A study session of what spaced repetition has due, then new ones (since 2026-11-07).
    var due: Bool?
    /// The due deck without new ones (Study now's warm-up), and at most `limit` (since 2026-11-29).
    var new: Bool?
    var limit: Int?
}

/// One round of study, about 25 minutes, ready to start (docs/API.md, "Study now").
struct StudyRound: Decodable {
    let course: Int
    var name: String?
    var exam: Exam?
    /// The course's study plan, when the round follows one.
    var plan: PlanBrief?
    let minutes: Int
    var steps: [Step]

    struct PlanBrief: Decodable, Hashable {
        let id: String
        let done: Int
        let of: Int
        let late: Int
    }

    struct Exam: Decodable, Hashable {
        let what: String
        let kind: String
        let date: String
        let daysLeft: Int
        var needMin: Int?
        var status: String?
    }

    /// `review` (the due deck), `lesson`, `practice` (a study session on topics) or `mocks`.
    struct Step: Decodable, Hashable, Identifiable {
        let kind: String
        let title: String
        let detail: String
        let minutes: Int
        var topic: LessonTopicRef?
        var lesson: Brief?
        var topics: [LessonTopicRef]?
        var count: Int?
        var cards: Int?
        /// The study plan's item this step is.
        var planItem: String?
        var id: String { "\(kind):\(title)" }
    }

    struct Brief: Decodable, Hashable {
        let id: String
        let status: String
        var count: Int?
        var at: Int
    }
}

/// A course's own study plan for its next exam (docs/API.md, "Study plans"): what to do each day, ticked from what
/// was done; Study now follows it.
struct StudyPlan: Decodable, Identifiable, Hashable {
    let id: String
    let course: Int
    var name: String?
    let what: String
    let examDate: String
    let daysLeft: Int
    let today: String
    let done: Int
    let of: Int
    let late: Int
    var next: String?
    let items: [Item]
    let days: [Day]

    struct Day: Decodable, Hashable, Identifiable {
        let date: String
        let minutes: Int
        let done: Bool
        let items: [Item]
        var id: String { date }
    }

    /// `learn` (a topic's lesson), `mocks` or `review`.
    struct Item: Decodable, Hashable, Identifiable {
        let key: String
        let kind: String
        let day: String
        let title: String
        let detail: String
        let minutes: Int
        let done: Bool
        var byHand: Bool?
        let late: Bool
        var topic: LessonTopicRef?
        var topics: [LessonTopicRef]?
        var count: Int?
        var taken: Int?
        var id: String { key }
    }
}

struct StudyPlans: Decodable { let plans: [StudyPlan] }

/// An answer as handed in: a letter, or an open question's words and photos (`p_…` ids).
enum QuizAnswer: Encodable, Equatable {
    case letter(String)
    case open(text: String, photos: [String])

    private struct Open: Encodable { let text: String; let photos: [String] }

    func encode(to encoder: Encoder) throws {
        switch self {
        case .letter(let letter):
            var container = encoder.singleValueContainer()
            try container.encode(letter)
        case .open(let text, let photos):
            try Open(text: text, photos: photos).encode(to: encoder)
        }
    }
}

struct QuizFinishBody: Encodable {
    let answers: [String: QuizAnswer]
    /// Each question's time to answer, by number, where `check` didn't already bring it.
    var seconds: [String: Double] = [:]
    /// Handed in on the device while the server was down (UTC, ISO); nil: now.
    var finishedAt: String? = nil
}
struct QuizCheckBody: Encodable {
    let n: Int
    let answer: QuizAnswer?
    /// How long a multiple-choice answer took: right but slow counts as Hard for the schedule.
    var seconds: Double? = nil
}

// MARK: Lessons (docs/API.md, "Lessons")

/// A lesson in brief: on the path, and the top of a whole one.
struct LessonBrief: Decodable, Hashable {
    let id: String
    /// building, ready or failed.
    let status: String
    /// The steps, once it's written.
    var count: Int?
    var at: Int
    var startedAt: String?
    var finishedAt: String?
    /// From the explanation back: solid, partly or not_yet.
    var verdict: String?
    var stale: Bool?

    var ready: Bool { status == "ready" }
    var building: Bool { status == "building" }
    var finished: Bool { finishedAt != nil }
}

struct LessonTopicRef: Decodable, Hashable { let id: String; let title: String }

/// A topic taught a step at a time: a hook and goals, then steps to read, each with its checks.
struct Lesson: Decodable, Hashable {
    let id: String
    let status: String
    var count: Int?
    var at: Int
    var startedAt: String?
    var finishedAt: String?
    var verdict: String?
    var stale: Bool?
    let topic: LessonTopicRef
    let course: Int
    var error: String?
    /// Held at the Claude plan's limit until about then.
    var waiting: String?
    var hook: String?
    var goals: [String]
    var steps: [LessonStep]
    var explained: LessonExplained?
    /// After finishing: the topic to learn next.
    var next: LessonTopicRef?
    /// The language it's shown in when translated ("it"); nil: as written.
    var lang: String?

    var ready: Bool { status == "ready" }
    var building: Bool { status == "building" }
    var finished: Bool { finishedAt != nil }
}

/// The whole lesson as one recording (`GET /v1/lessons/{id}/audio`): chapter 0 the hook and goals, then a chapter a
/// step (its text, then its checks: the question, a pause, the answer). Kept on the device beside the MP3.
struct LessonAudio: Codable, Hashable {
    let id: String
    let durationS: Double
    let url: String
    let chapters: [Chapter]

    struct Chapter: Codable, Hashable {
        let title: String
        let step: Int
        let startS: Double
    }
}

struct LessonStep: Decodable, Hashable, Identifiable {
    let n: Int
    let title: String
    let body: String
    /// The same idea told another way, for Not quite.
    let again: String
    /// The step as it's read aloud (the maths in words); nil: read the body.
    var say: String?
    let keyIdea: String
    let checks: [LessonCheck]
    /// The latest answer to each check, by its number.
    var answers: [String: LessonGiven]

    var id: Int { n }
}

struct LessonCheck: Decodable, Hashable {
    let n: Int
    /// choice or write.
    let type: String
    let question: String
    var options: [QuizOption]?

    var isChoice: Bool { type == "choice" }
}

struct LessonGiven: Decodable, Hashable { let answer: String; var correct: Bool? }

struct LessonCheckResult: Decodable, Hashable {
    let step: Int
    let check: Int
    let type: String
    let answer: String
    /// nil: a written answer the model couldn't mark (judge it against `expected`).
    var correct: Bool?
    var key: String?
    var feedback: String?
    var keyWhy: String?
    /// A choice: the right option's text, and the right answer explained (lessons since 2026-12-01).
    var keyText: String? = nil
    var explanation: String? = nil
    var awarded: Double?
    var expected: String?
    /// Wrong: a topic it builds on that isn't known yet (#66).
    var weakPrerequisite: WeakTopic? = nil
    /// A voice round's "I don't know": nothing kept, the answer given.
    var blank: Bool? = nil
}

struct LessonExplained: Decodable, Hashable {
    let text: String
    let verdict: String
    var got: [String]
    var missing: [String]
    /// Step numbers to look at again.
    var review: [Int]
    var feedback: String
}

struct LessonPath: Decodable {
    let course: Int
    var next: String?
    var topics: [LessonPathTopic]
}

struct LessonPathTopic: Decodable, Hashable, Identifiable {
    let id: String
    let title: String
    var summary: String?
    var lesson: LessonBrief?
    var known: Int
    var learning: Int
    var unseen: Int
    /// The topics it builds on that aren't known yet (#66): asked about before starting it, never a lock.
    var missing: [QuizTopicRef]? = nil
}

struct LessonStartBody: Encodable { var again = false; var restart = false }
struct LessonProgressBody: Encodable { let at: Int }
struct LessonCheckBody: Encodable { let step: Int; let check: Int; let answer: String }
struct LessonSpokenBody: Encodable { let step: Int; let check: Int; let spoken: String }
struct LessonQA: Codable, Hashable { let q: String; let a: String }
struct LessonAskBody: Encodable { let step: Int; let question: String; let history: [LessonQA] }
struct LessonAnswer: Decodable { let answer: String }

// MARK: Ask Professor (#64, #65; docs/API.md "Ask Professor")

/// Where a question is from: one of a study file (and the page on screen), a topic, a lesson's step, or a notebook
/// page ("introduction", "formulas").
struct AskSource: Codable, Hashable {
    var file: String? = nil
    var page: Int? = nil
    var topic: String? = nil
    var lesson: String? = nil
    var step: Int? = nil
    var notebook: String? = nil
}

/// A page of the open file an answer used; `text`: words on that page to highlight, when the server found them there.
struct PageCitation: Decodable, Hashable {
    let file: String
    let page: Int
    let text: String?
}

struct AskTurn: Decodable, Hashable {
    let q: String
    let a: String
    var citations: [PageCitation] = []
    var action: String? = nil

    enum CodingKeys: String, CodingKey { case q, a, citations, action }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        q = try c.decode(String.self, forKey: .q)
        a = try c.decode(String.self, forKey: .a)
        citations = try c.decodeIfPresent([PageCitation].self, forKey: .citations) ?? []
        action = try c.decodeIfPresent(String.self, forKey: .action)
    }
}

struct AskThread: Decodable, Identifiable, Hashable {
    let id: String
    let course: Int
    let source: AskSource
    /// "Macroeconomics · Week 3 slides.pdf, p. 14".
    let place: String
    let passage: String?
    let turns: [AskTurn]
    let conversationId: String?

    enum CodingKeys: String, CodingKey { case id, course, source, place = "where", passage, turns, conversationId }
}

struct AskBody: Encodable {
    var course: Int? = nil
    var source: AskSource
    var passage: String? = nil
    var question: String? = nil
    /// A file's quick actions: "explain" (this page), "quiz" (me on these pages).
    var action: String? = nil
    var thread: String? = nil
}
struct LessonFinishBody: Encodable { let explanation: String? }
struct QuizMarkBody: Encodable { let n: Int; let correct: Bool }

// MARK: Passwords and Esse3 (docs/API.md, "Passwords", "Esse3")

/// A saved login, as the server shows it: never the password.
struct SavedPassword: Decodable, Identifiable, Hashable {
    let id: String
    let name: String
    let sites: [String]
    let username: String
    /// "ok", "wrong", "needs_you" or "unreadable".
    let status: String
    var usedAt: String?
    var usedBy: String?
    var updatedAt: String?
}

struct PasswordList: Decodable {
    var enabled = false
    var locked = false
    var entries: [SavedPassword] = []
}

struct NewPassword: Encodable {
    let name: String
    let sites: [String]
    let username: String
    let password: String
}

/// Only what changed; nil fields aren't sent.
struct PasswordChange: Encodable {
    var name: String?
    var username: String?
    var password: String?
}

struct Esse3Status: Decodable {
    var connected = false
    var readAt: String?
    var error: Problem?
    var exams: [Exam] = []
    var transcript: [Course] = []
    var credits = Credits()
    var average: Double?

    struct Problem: Decodable, Hashable { let kind: String; let message: String }
    struct Credits: Decodable, Hashable { var passed = 0.0; var total = 0.0 }

    struct Exam: Decodable, Hashable, Identifiable {
        let course: String
        var code: String?
        var courseId: Int?
        let day: String
        var time: String?
        var opens: String?
        var closes: String?
        var open = false
        var booked = false
        var teachers: String?
        var id: String { "\(code ?? course) \(day)" }
    }

    struct Course: Decodable, Hashable, Identifiable {
        let code: String
        let name: String
        var year: Int?
        var credits: Double?
        let status: String
        var grade: String?
        var passedOn: String?
        var attended: String?
        var courseId: Int?
        var id: String { code }
    }
}

// MARK: Moodle and the Obsidian vault (docs/API.md, "Moodle", "Obsidian vault")

struct MoodleStatus: Decodable {
    let enabled: Bool
    var site: String?
    var connected = false
    var user: String?
    var lastSync: String?
    var error: String?
    var courses: [MoodleCourse] = []

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        site = try c.decodeIfPresent(String.self, forKey: .site)
        connected = try c.decodeIfPresent(Bool.self, forKey: .connected) ?? false
        user = try c.decodeIfPresent(String.self, forKey: .user)
        lastSync = try c.decodeIfPresent(String.self, forKey: .lastSync)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        courses = try c.decodeIfPresent([MoodleCourse].self, forKey: .courses) ?? []
    }
    private enum CodingKeys: String, CodingKey { case enabled, site, connected, user, lastSync, error, courses }
}

struct MoodleCourse: Decodable, Identifiable, Hashable {
    let id: Int
    let name: String
    /// The Aide course it's synced into; nil: not synced.
    var course: Int?
    /// "auto" or "user"; nil before anything was matched.
    var matched: String?
    var files: Int?
}

/// Where the login starts, and the scheme its last address uses.
struct MoodleLogin: Decodable { let url: String; let scheme: String }
struct MoodleConnect: Encodable { let url: String }
/// `course` nil is sent as null: don't sync this one.
struct MoodleMatch: Encodable {
    let course: Int?
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(course, forKey: .course)
    }
    private enum CodingKeys: String, CodingKey { case course }
}

/// The courses from `GET /v1/study`, only what the Moodle screen needs.
struct StudyOverview: Decodable {
    let courses: [StudyCourse]
    var unfiled: Int?
    var now: StudyNow?
    var transcription: Bool?
}

struct StudyNow: Decodable, Hashable { let course: Int; let name: String; var ends: String? }

struct StudyCourse: Decodable, Identifiable, Hashable {
    let id: Int
    let name: String
    var lectures: Int?
    var files: Int?
    var lastLecture: String?
    var nextExam: StudyExam?
    var chat: String?
    var notebook: CourseNotebook?
    /// Passed (Esse3's transcript, or marked before it's recorded): no exam, rounds or review for it any more.
    var passed: CoursePassed?
    /// Its summaries and formula sheets, the shortest first (newer servers).
    var sheets: [StudyFile]? = nil

    /// "macroeconomics" as "Macroeconomics".
    var title: String { name.prefix(1).uppercased() + name.dropFirst() }
}

struct CoursePassed: Decodable, Hashable {
    var grade: String?
    var on: String?
    /// "esse3": on the transcript; "user": marked passed, to be recorded.
    var from: String?
}

struct StudyExam: Decodable, Hashable {
    let date: String
    let title: String
    /// "calendar": the Exam calendar's event; "course": the course's own dates (no event yet).
    var from: String?
    /// A course date with no time: the day alone.
    var allDay: Bool?
}

/// The exam plan (docs/API.md, "Exam plan"): the hours each course's next exam still needs, against the free days
/// before it. Minutes come as numbers that may have decimals.
struct ExamPlan: Decodable {
    var computedAt: String?
    var today: [PlanBlock] = []
    var targets: [PlanTarget] = []
    var undated: [Undated] = []
    var settings: StudySettings?
    var seasonFrom: String?

    struct Undated: Decodable, Hashable, Identifiable { let course: Int; let name: String; var id: Int { course } }
}

/// A piece of today's study.
struct PlanBlock: Decodable, Hashable {
    let course: Int
    let name: String
    let phase: String
    let minutes: Double
    var topic: LessonTopicRef?
}

struct PlanTarget: Decodable, Identifiable, Hashable {
    let course: Int
    let name: String
    let what: String
    let kind: String
    let date: String
    var time: String?
    /// "calendar", "course" or "expected" (the user's guess).
    let from: String
    var dateId: String?
    let key: String
    var topicsChosen: [String]?
    let daysLeft: Int
    var fallback: Fallback?
    let needMin: Double
    let freeMin: Double
    let plannedMin: Double
    let shortMin: Double
    /// fits, tight, short, empty.
    let status: String
    var phases: [Phase] = []
    var days: [Day] = []
    var topics: [Topic] = []
    var mocks: Mocks?
    var lecturesHeld: Int?
    var lecturesLeft: Int?
    var stretch: Double?
    var studiedWeekMin: Double?
    var warnings: [String] = []
    var history: [History]?
    var moved: Moved?

    var id: String { key }
    var title: String { name.prefix(1).uppercased() + name.dropFirst() }

    struct Fallback: Decodable, Hashable { let date: String; let what: String; let fits: Bool }
    struct Phase: Decodable, Hashable { let phase: String; let minutes: Double; var planned: Double?; var from: String?; var to: String? }
    struct Day: Decodable, Hashable { let date: String; let minutes: Double; var phases: [String: Double] = [:] }
    struct Topic: Decodable, Hashable, Identifiable {
        let id: String
        let title: String
        var words: Int?
        var cards: Int?
        var questions: Int?
        var exercises: Int?
        var known: Int?
        var items: Int?
        /// null, "3/7", "done" or "writing".
        var lesson: String?
        let learnMin: Double
        let practiseMin: Double
    }
    struct Mocks: Decodable, Hashable { let count: Int; let taken: Int; let minutesEach: Double }
    struct History: Decodable, Hashable { let date: String; let needMin: Double }
    struct Moved: Decodable, Hashable { let since: String; let minutes: Double; var topics: Int?; var lectures: Int? }
}

/// The daily caps on study (docs/API.md, "Exam plan").
struct StudySettings: Codable, Hashable {
    var termCapMin: Int
    var seasonCapMin: Int
}

/// `PUT /v1/study/plan/courses/{id}`: the likely date (null clears it), or a mid-term's topics (null: all).
struct PlanCourseChange: Encodable {
    enum Field { case expected(String?), topics(key: String, ids: [String]?) }
    let field: Field
    enum CodingKeys: String, CodingKey { case expected, key, topics }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch field {
        case .expected(let date): try c.encode(date, forKey: .expected) // null too
        case .topics(let key, let ids):
            try c.encode(key, forKey: .key)
            try c.encode(ids, forKey: .topics) // null too
        }
    }
}

/// A course's dates: exams, mid-terms, deadlines, read by Professor or the user's own (docs/API.md, "Course dates").
struct CourseDates: Decodable, Hashable {
    let course: Int
    let items: [CourseDate]
    var readAt: String?
    /// A read is queued or running.
    var reading: Bool?
    /// The new date's id, after adding one.
    var item: String?
}

struct CourseDate: Decodable, Identifiable, Hashable {
    let id: String
    let what: String
    let kind: String
    /// "2026-11-04"; `time` and `end` "11:00", nil all day.
    let date: String
    var time: String?
    var end: String?
    var room: String?
    /// What applies to the user alone: their room, group, turn ("Group 7, Round D 12:30–13, Lab A").
    var you: String?
    var details: String?
    var source: String?
    /// "professor", "esse3" (the university's records), or "you": the user's edit or their own.
    var by: String?
    /// Professor has since read it differently.
    var differs: Differs?
    var calendar: InCalendar?
    var past: Bool?
    /// Not taking this exam: off the course page, the exam plan and the reminders until brought back.
    var archived: Bool?
    /// A sign-up date's exam (its id), so it goes with the exam when that's archived.
    var of: String?
    /// An Esse3 session's sign-up: Aide books it on the user's tap.
    var signup: Esse3Signup?

    struct Differs: Decodable, Hashable { let date: String; var time: String?; var source: String? }

    struct InCalendar: Decodable, Hashable {
        /// "in", "moved" (the event is on `on`), "missing".
        let state: String
        var on: String?
        var event: String?
        var plan: String?
    }

    var day: Date? { Wire.day(date) }
    var mine: Bool { by == "you" }
}

/// An Esse3 session's sign-up (docs/API.md, "Esse3", Signup).
struct Esse3Signup: Decodable, Hashable {
    /// "open", "soon", "closed", "booked".
    let state: String
    var opens: String?
    var closes: String?
    /// Kept as wanted: Aide signs up when it opens.
    var auto = false
    /// "signing up", "cancelling" while Aide's errand works on Esse3.
    var busy: String?
    var error: String?
    var canCancel = false
    /// The errand, while it's open or waits for you to take over (the live view).
    var errandId: Int?
    /// What the errand is doing now, or why it needs you.
    var step: String?
}

/// A course date as the user writes it; every field sent, nulls too, so a time can be taken off.
struct CourseDateBody: Encodable, Equatable {
    var what: String
    var kind: String
    var date: String
    var time: String?
    var end: String?
    var room: String?
    var you: String?
    var details: String?

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(what, forKey: .what)
        try c.encode(kind, forKey: .kind)
        try c.encode(date, forKey: .date)
        try c.encode(time, forKey: .time)
        try c.encode(time == nil ? nil : end, forKey: .end)
        try c.encode(room, forKey: .room)
        try c.encode(you, forKey: .you)
        try c.encode(details, forKey: .details)
    }

    private enum CodingKeys: String, CodingKey { case what, kind, date, time, end, room, you, details }
}

/// A course's notebook in brief; nil when it has none.
struct CourseNotebook: Decodable, Hashable {
    let topics: Int
    var questions: Int?
    var proposals: Int?
    var writing: Bool?
    /// A row per written topic, in order (since 2026-10-31).
    var mastery: [TopicMastery]?
    /// Spaced repetition (since 2026-11-07), as on the bank.
    var due: Int?
    var new: Int?
    var nextDue: String?
    var beforeExam: String?
    /// What the Due today deck has: due and new.
    var deck: Int { (due ?? 0) + (new ?? 0) }
}

/// A topic's questions and flashcards by the spaced-repetition schedule (since 2026-11-07; before, by how the last
/// answer went): known (not due, not missed), learning (due or missed), never answered; and how many are due today.
struct TopicMastery: Decodable, Hashable, Identifiable {
    let id: String
    let title: String
    var known = 0
    var learning = 0
    var unseen = 0
    var due: Int?
    /// How much of it is likely recalled now, 0–1.
    var retention: Double?
    var total: Int { known + learning + unseen }
    /// One word for its dot: known when most are, learning when any were tried, else unseen.
    var level: Level {
        if total > 0, known * 2 >= total { return .known }
        return known + learning > 0 ? .learning : .unseen
    }
    enum Level { case known, learning, unseen }
}

struct Lecture: Decodable, Identifiable, Hashable {
    let id: String
    var course: Int?
    var title: String?
    var recordedAt: String?
    var durationS: Int?
    var hasAudio: Bool?
    let status: String
    var error: String?
    var summary: String?
    var notes: String?
    /// Queued behind app development on the server (#83): "Roen's Android emulator".
    var waitingFor: String?

    var isWorking: Bool { ["queued", "transcribing", "writing"].contains(status) }
}

struct LectureList: Decodable { let lectures: [Lecture] }

struct StudyFile: Decodable, Identifiable, Hashable {
    let id: String
    var course: Int?
    var lecture: String?
    let name: String
    var section: String?
    var size: Int?
    var pages: Int?
    var scanned: Bool?
    var source: String?
    /// The PDF's SHA-256 (newer servers).
    var sha256: String? = nil
    /// A course folder's file the course already had: this is that file (`from=folder`, #73).
    var duplicate: Bool? = nil
    /// A summary or formula sheet: the course's Sheets (newer servers).
    var sheet: Bool? = nil
}

/// A file a topic was written from, with the pages used ([]: all of it).
struct TopicSourceFile: Decodable, Hashable, Identifiable {
    var id: String { file.id }
    let file: StudyFile
    let pages: [Int]
}

struct StudyFileList: Decodable { let files: [StudyFile] }
struct CourseChat: Decodable { let conversationId: String }

/// What Obsidian's Remotely Save plugin needs.
struct VaultSetup: Decodable {
    let enabled: Bool
    var url: String?
    var user: String?
    var password: String?
    var vault: String?
}

// MARK: - Transit (docs/API.md, "Transit (GTT)")

/// Where the phone is, for tram alerts: the server works out the walk to the stop.
struct LocationFix: Encodable {
    let lat: Double
    let lon: Double
    /// Metres.
    var accuracy: Double?
    /// When the fix was taken, UTC.
    let at: String
}

/// A push when a GTT tram or bus is coming: a commute (`days`) or a one-off (`once`).
struct TransitAlert: Decodable, Identifiable, Hashable {
    struct Stop: Decodable, Hashable {
        let id: String
        /// The number on the stop's sign.
        let code: String
        let name: String
    }

    let id: Int
    let line: String
    /// Tram, Bus, Metro or Train.
    let vehicle: String
    let towards: [String]
    let stop: Stop
    /// HH:MM: the first tram from about then. nil on a one-off for the next one.
    let time: String?
    /// ISO weekdays, [] every day. nil on a one-off.
    let days: [Int]?
    let once: Bool
    /// nil: when it's time to leave (the walk plus two minutes).
    let minutes: Int?
    var enabled: Bool
    /// The calendar event the server set it for ("Macroeconomics at 09:30"), else nil. Older servers leave it out.
    let event: String?
    /// The whole alert in a line.
    let summary: String

    var title: String { "\(vehicle) \(line)" + (towards.isEmpty ? "" : " → \(towards.joined(separator: " / "))") }
    var stopLabel: String { "\(stop.name) · stop \(stop.code)" }
    var when: String {
        if once { return time.map { "Once, around \($0)" } ?? "Once, the next one" }
        return Schedule.label(time: time ?? "", days: days ?? [], joiner: "around")
    }
    var lead: String { minutes.map { "\($0) min before" } ?? "When it's time to leave" }
}

struct TransitAlertList: Decodable { let alerts: [TransitAlert] }

/// `calendar`: the server sets leave-now alerts for calendar events with a place (docs/API.md, "Leaving for an event").
struct TransitSettings: Codable { var calendar: Bool }

/// `events`: the next calendar event's countdown on the Lock Screen.
struct LiveSettings: Codable {
    var events: Bool
    /// The Screen Time lock countdown; nil from an older server (and, sent, leaves it as it is).
    var locks: Bool? = nil
    /// The bedtime countdown; nil from an older server (and, sent, leaves it as it is).
    var bedtime: Bool? = nil
    /// The focus session's countdown; nil from an older server (and, sent, leaves it as it is).
    var focus: Bool? = nil
}

// MARK: Bedtime (docs/API.md, "Apple Health", "Bedtime")

/// How the bedtime is worked out. `wakeWeekdays`/`wakeWeekends` nil: learnt from the nights. Sent whole: the nils
/// go as nulls.
struct BedtimeSettings: Codable, Equatable {
    var enabled: Bool
    var wakeWeekdays: String?
    var wakeWeekends: String?
    var readyMin: Int
    var leadMin: Int
    var windDown: Bool

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(wakeWeekdays, forKey: .wakeWeekdays)
        try c.encode(wakeWeekends, forKey: .wakeWeekends)
        try c.encode(readyMin, forKey: .readyMin)
        try c.encode(leadMin, forKey: .leadMin)
        try c.encode(windDown, forKey: .windDown)
    }
    private enum CodingKeys: String, CodingKey { case enabled, wakeWeekdays, wakeWeekends, readyMin, leadMin, windDown }
}

/// Tonight's plan: the wake time it's worked back from, and the bedtime.
struct BedtimePlan: Decodable, Hashable {
    struct Event: Decodable, Hashable {
        let title: String
        let start: String
        let leave: String?
        let how: String?
    }
    let date: String
    let bedtime: String
    let asleepBy: String
    let wake: String
    let usualWake: String?
    let wakeSource: String
    let earlierMin: Int
    let event: Event?
    let needMin: Int
    let awakeMin: Int
    let nudgeAt: String
    let windDown: Bool
    let why: String

    var bedtimeDate: Date? { Wire.parse(bedtime) }
    var asleepDate: Date? { Wire.parse(asleepBy) }
    var wakeDate: Date? { Wire.parse(wake) }
    var nudgeDate: Date? { Wire.parse(nudgeAt) }
}

/// A night against its plan; `*OffMin` positive is late.
struct BedtimeNight: Decodable, Hashable, Identifiable {
    let date: String
    let plannedAsleep: String
    let plannedWake: String
    let asleep: String?
    let wake: String?
    let asleepOffMin: Int?
    let wakeOffMin: Int?
    let needMin: Int?
    let asleepMin: Int?
    var id: String { date }
}

struct BedtimeOverview: Decodable {
    struct Usual: Decodable { let weekdays: String?; let weekends: String? }
    let tonight: BedtimePlan?
    let settings: BedtimeSettings
    let usual: Usual?
    var nights: [BedtimeNight]?
}

/// Only what changes. `minutes: .some(nil)` sends `"minutes": null`: back to when it's time to leave.
struct TransitAlertPatch: Encodable {
    var time: String?
    var days: [Int]?
    var minutes: Int??
    var enabled: Bool?

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(time, forKey: .time)
        try c.encodeIfPresent(days, forKey: .days)
        if let minutes { try c.encode(minutes, forKey: .minutes) }
        try c.encodeIfPresent(enabled, forKey: .enabled)
    }
    private enum CodingKeys: String, CodingKey { case time, days, minutes, enabled }
}

// MARK: Screen Time (docs/API.md, "Screen Time"; the lock itself is ScreenLock, in ScreenTime/)

struct LockList: Decodable {
    let locks: [ScreenLock]
    let device: ScreenTimeDevice
    /// nil from an older server.
    let passes: EmergencyPasses?
    /// Daily app limits; nil from an older server.
    let limits: [ScreenLimit]?
    /// Coach's line over the phone's Screen half (what holds now or comes next); nil from an older server.
    var line: String?
    /// App lists and rations (docs/API.md, "App lists", "Rations"); nil from an older server.
    var lists: [ScreenList]?
    var rations: [ScreenRation]?
}

/// A new daily limit (docs/API.md, "Daily app limits").
struct NewLimit: Encodable {
    var title: String
    var minutes: Int
    var days: [Int]
    var strict: Bool
    /// An app list's id, or nil: this device's own pick.
    var list: Int? = nil
}

/// Only what changes.
struct LimitPatch: Encodable {
    var title: String?
    var minutes: Int?
    var days: [Int]?
    var enabled: Bool?
    var strict: Bool?
    /// 0 takes the list off.
    var list: Int? = nil
}

/// An app list, new or changed (docs/API.md, "App lists"). `mac` replaces the whole list.
struct ScreenListBody: Encodable {
    var name: String?
    var mac: [String]?
    var only: Bool? = nil
    /// The phone picked apps for it (false: a Mac list, its locks get no Live Activity on the phone).
    var phone: Bool? = nil
}

/// A ration, new or changed (docs/API.md, "Rations"): only what's set is sent; `list` 0 takes the list off.
struct RationBody: Encodable {
    var title: String?
    var opens: Int?
    var gap: Int?
    var list: Int?
    var enabled: Bool?
}

/// One of the day's opens of a ration, spent on this device. `key` makes sending it again harmless; `granted`: it
/// already opened (counted from what the device last knew).
struct RationOpenBody: Encodable {
    let key: String
    let device: String
    var at: String?
    var granted: Bool?
}

/// The day's screen time, at least, and the limits reached (docs/API.md, "Screen time estimates").
struct UsageUpload: Encodable {
    struct Day: Encodable { let date: String; let minutes: Int }
    struct Hit: Encodable { let id: Int; let date: String; let at: String }
    let days: [Day]
    let limits: [Hit]
}

/// This month's emergency passes, the only way to end a strict lock early.
struct EmergencyPasses: Decodable {
    struct Used: Decodable, Hashable {
        let title: String
        let reason: String
        let at: String
    }
    let left: Int
    let month: Int
    /// The day they come back, YYYY-MM-DD.
    let renews: String
    let used: [Used]
}

/// What the server knows about this phone: whether Aide may use Screen Time, and how many apps stay open.
struct ScreenTimeDevice: Codable {
    var authorized: Bool
    var allowedApps: Int
}

/// `minutes` or `until`: a one-off from now. Else a schedule: `start` to `end` on `days`.
struct NewLock: Encodable {
    var title: String
    var minutes: Int?
    /// ISO with an offset: a one-off from now to then (at most 14 days), instead of minutes.
    var until: String? = nil
    /// Strict, and no emergency pass ends it.
    var sealed: Bool? = nil
    var start: String?
    var end: String?
    var days: [Int]?
    var strict: Bool?
    /// An app list's id, or nil: each device's own pick.
    var list: Int? = nil
    /// Painted on the week, instead of start, end and days.
    var windows: [LockWindow]? = nil
    /// `#RRGGBB`; nil: its name's colour.
    var color: String? = nil
    var unlock: UnlockRule? = nil
    var warn: Int? = nil
    var allowance: Int? = nil
}

/// Only what changes.
struct LockPatch: Encodable {
    var title: String?
    var start: String?
    var end: String?
    var days: [Int]?
    var enabled: Bool?
    var strict: Bool?
    /// 0 takes the list off.
    var list: Int? = nil
    /// Replaces start, end and days.
    var windows: [LockWindow]? = nil
    /// `#RRGGBB`, or "" for its name's colour again.
    var color: String? = nil
    /// `UnlockRule(how: "reason")` goes back to a reason.
    var unlock: UnlockRule? = nil
    /// 0 clears them.
    var warn: Int? = nil
    var allowance: Int? = nil
    /// The friend's, when the lock's way out is one and this loosens it.
    var password: String? = nil
}

struct UnlockReason: Encodable {
    let reason: String
    /// An emergency pass, for a strict lock.
    var pass: Bool?
    /// The friend's, when the lock's way out is one.
    var password: String? = nil
}
struct LockPasswordBody: Encodable { var password: String? }

/// A lock in two parts, as `POST /v1/locks/{id}/split` gives them back.
struct LockParts: Decodable {
    let lock: ScreenLock
    let twin: ScreenLock
}
struct BreakBody: Encodable {
    let minutes: Int
    /// Why, for a lock with `breakMinutes` (Coach sees it).
    var reason: String? = nil
}
struct Unlocked: Decodable { let lock: ScreenLock? }

/// A stop's next trams and buses, by line and direction (docs/API.md, "Departures"): a card in chat, kept live
/// through GET /v1/transit/departures while it's on screen.
struct DepartureBoard: Decodable, Identifiable, Hashable {
    struct Stop: Decodable, Hashable {
        let id: String
        /// The number on the stop's sign.
        let code: String
        let name: String
    }

    /// Where the user is going: only the lines that get there directly are on the board.
    struct Destination: Decodable, Hashable {
        let name: String
        let stops: [String]
    }

    struct Line: Decodable, Hashable, Identifiable {
        let line: String
        /// Tram, Bus, Metro or Train.
        let vehicle: String
        let towards: String?
        let arrivals: [Arrival]

        var id: String { line + "|" + (towards ?? "") }
    }

    struct Arrival: Decodable, Hashable {
        /// Expected, with the live delay.
        let at: String
        let scheduled: String
        /// false: timetable only.
        let live: Bool
        /// Seconds late (negative: early); nil when not live.
        let delay: Int?
        /// When it gets where the user is going, and that stop's number.
        var toAt: String?
        var toStop: String?

        var date: Date? { Wire.parse(at) }
        var arrivesDate: Date? { toAt.flatMap(Wire.parse) }
    }

    let id: String
    let stop: Stop
    /// When the board was made.
    let at: String
    /// Metres and seconds from where the phone was, when it's near enough.
    let distance: Int?
    let walk: Int?
    let line: String?
    let to: Destination?
    let lines: [Line]

    var madeDate: Date? { Wire.parse(at) }
}

/// How long it takes to get somewhere, from Google Maps (docs/API.md, Chat, the `routes` attachment).
struct TravelRoute: Decodable, Identifiable, Hashable {
    /// One ride on a transit route.
    struct Ride: Decodable, Hashable {
        let line: String?
        /// Tram, Bus, Metro or Train.
        let vehicle: String
        let towards: String?
        let from: String?
        let depart: String?
        let to: String?
        let arrive: String?

        var departDate: Date? { depart.flatMap(Wire.parse) }
        var arriveDate: Date? { arrive.flatMap(Wire.parse) }
    }

    let id: String
    /// drive, walk, bicycle or transit.
    let mode: String
    let from: String
    let to: String
    /// Seconds, with live traffic when driving.
    let duration: Int
    /// Seconds without traffic (driving only).
    let usual: Int?
    /// Metres.
    let distance: Int
    let depart: String?
    let arrive: String?
    let rides: [Ride]
    /// Google Maps directions.
    let url: String

    var departDate: Date? { depart.flatMap(Wire.parse) }
    var arriveDate: Date? { arrive.flatMap(Wire.parse) }
}

/// `GET /v1/transit/nearby`: the departures widget.
struct NearbyBoards: Decodable {
    let boards: [DepartureBoard]
    /// The fix they're from; nil without one.
    let fixAt: String?
}

// MARK: - Browser errands (docs/API.md, "Browser errands")

/// Something Aide does on a website for you, in its own browser on the server.
struct Errand: Decodable, Identifiable, Hashable {
    let id: Int
    let title: String
    let task: String
    var site: String?
    var url: String?
    /// queued, running, needs_you, waiting_confirm, scheduled (a confirmed drop), done, failed, cancelled or
    /// interrupted.
    let status: String
    /// needs_you: login, captcha, code, card, other (the live view), question or plan_limit (an answer).
    var why: String?
    var reason: String?
    var options: [String]?
    var step: String?
    var steps: [ErrandStep] = []
    var result: String?
    /// waiting_confirm: the queued action to confirm.
    var actionId: Int?
    var conversationId: String?
    var purchaseId: Int?
    /// What it found, as cards: nil from a server before them.
    var products: [Product]?
    /// A question's answers as picture cards (a kind of food, a restaurant, a dish): a tap answers with its title.
    var choices: [ErrandChoice]?
    /// A timed drop's plan; nil for the rest (and from a server before them).
    var drop: ErrandDrop?
    var createdAt: String?
    var updatedAt: String?

    var isOver: Bool { ["done", "failed", "cancelled"].contains(status) }
    var isWorking: Bool { status == "queued" || status == "running" }
    /// Waiting for you to do something on the page: log in, a code, a CAPTCHA, a card step.
    var needsLiveView: Bool { status == "needs_you" && !["question", "plan_limit"].contains(why ?? "") }
    /// Waiting for an answer in words (or one of `options`).
    var needsAnswer: Bool { status == "needs_you" && ["question", "plan_limit"].contains(why ?? "") }
    var siteName: String { site ?? "the web" }

    /// What it's doing or waiting for, in a line.
    var line: String {
        switch status {
        case "queued": "Waiting to start"
        case "running": step ?? "Working"
        case "needs_you", "waiting_confirm": reason ?? step ?? "Needs you"
        case "interrupted": "Stopped by a server restart"
        case "scheduled": drop?.line ?? "Waiting for the sale"
        case "cancelled": result ?? "Cancelled"
        default: result ?? step ?? status.prefix(1).uppercased() + status.dropFirst()
        }
    }
}

/// Something an errand found: a product to compare, the item it put in the cart, a train.
/// One answer to an errand's question, as the site shows it: a kind of food, a restaurant, a dish.
struct ErrandChoice: Decodable, Hashable, Identifiable {
    let title: String
    var url: String?
    var price: String?
    var rating: Double?
    var note: String?
    var image: String?

    var id: String { title }
    var stars: String? { rating.map { "\($0.formatted(.number.precision(.fractionLength(1)))) ★" } }
}

struct Product: Decodable, Hashable, Identifiable {
    let title: String
    let url: String
    var price: String?
    /// Out of 5.
    var rating: Double?
    /// How many ratings.
    var reviews: Int?
    var note: String?
    var image: String?
    /// The price before a discount, as the site writes it (only when it's higher than `price`).
    var was: String?
    /// "men", "women", "kids", "unisex": who the shop sells it for.
    var audience: String?
    /// The user's sizes in stock ("44", "44.5"), when the errand had them.
    var sizes: [String]?

    /// The user's sizes in stock: `sizes`, else read from the note of a card from before it ("EU 43, 44, 44.5").
    var mySizes: [String] {
        if let sizes { return sizes }
        guard let note, !note.lowercased().contains("sold"), !note.lowercased().contains("esaurit") else { return [] }
        let found = note.matches(of: /\b\d{2}(?:[.,]5)?\b/).map { String($0.output).replacingOccurrences(of: ",", with: ".") }
        return found.count == Set(found).count ? found : []
    }

    var id: String { url }
    var link: URL? { URL(string: url) }

    /// "−30%" from `was` and `price`.
    var off: String? {
        guard let was, let price, let old = Self.amount(was), let now = Self.amount(price), old > now else { return nil }
        let pct = Int(((old - now) / old * 100).rounded())
        return pct >= 1 ? "−\(pct)%" : nil
    }

    /// "309,99 €" → 309.99; "€1.234,50" → 1234.5; "$5.00" → 5.
    static func amount(_ text: String) -> Double? {
        guard let r = text.range(of: #"\d[\d.,\s]*"#, options: .regularExpression) else { return nil }
        var d = text[r].replacingOccurrences(of: " ", with: "")
        while d.hasSuffix(".") || d.hasSuffix(",") { d.removeLast() }
        if d.contains(","), d.contains(".") {
            d = d.lastIndex(of: ",")! > d.lastIndex(of: ".")!
                ? d.replacingOccurrences(of: ".", with: "").replacingOccurrences(of: ",", with: ".")
                : d.replacingOccurrences(of: ",", with: "")
        } else if let comma = d.lastIndex(of: ",") {
            let cents = d[d.index(after: comma)...]
            d = cents.count <= 2 ? d.replacingOccurrences(of: ",", with: ".") : d.replacingOccurrences(of: ",", with: "")
        }
        return Double(d)
    }

    /// "4,6 ★ · 12.463"
    var stars: String? {
        guard let rating else { return nil }
        let r = rating.formatted(.number.precision(.fractionLength(1)))
        return reviews.map { "\(r) ★ · \($0.formatted())" } ?? "\(r) ★"
    }
}

/// A timed drop: when the sale opens and closes, and the limits Aide buys inside.
struct ErrandDrop: Decodable, Hashable {
    let opensAt: String
    let closesAt: String
    var maxTotal: String?
    var item: String?
    var variant: String?
    var quantity: Int?
    var armed: Bool = false

    var opens: Date? { Wire.parse(opensAt) }
    var closes: Date? { Wire.parse(closesAt) }

    /// "Buys at Thu 10:00, up to 480,00 €"
    var line: String {
        let when = opens.map { DropTime.text($0) } ?? opensAt
        return [armed ? "Buys at \(when)" : "Sale at \(when)", maxTotal.map { "up to \($0)" }]
            .compactMap { $0 }.joined(separator: ", ")
    }
}

enum DropTime {
    /// "today 10:00", "tomorrow 10:00", "Thu 6 Nov 10:00".
    static func text(_ date: Date) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "today \(time)" }
        if cal.isDateInTomorrow(date) { return "tomorrow \(time)" }
        return date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)) + " " + time
    }
}

struct ErrandStep: Decodable, Hashable {
    let ts: String
    let text: String
}

struct ErrandList: Decodable {
    let errands: [Errand]
    var enabled: Bool = true
}

struct ErrandAnswer: Encodable { let answer: String }

/// One thing in an order, as the site shows it.
struct PurchaseItem: Decodable, Hashable {
    let title: String
    var quantity: Int?
    var price: String?
    var image: String?

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decode(String.self, forKey: .title)
        // As the model read it off the page: 1, 1.0 or "1".
        quantity = (try? c.decodeIfPresent(Int.self, forKey: .quantity))
            ?? (try? c.decodeIfPresent(Double.self, forKey: .quantity)).flatMap { $0 }.map { Int($0) }
            ?? (try? c.decodeIfPresent(String.self, forKey: .quantity)).flatMap { $0 }.flatMap { Int($0) }
        price = try? c.decodeIfPresent(String.self, forKey: .price)
        image = try? c.decodeIfPresent(String.self, forKey: .image)
    }
    private enum CodingKeys: String, CodingKey { case title, quantity, price, image }
}

/// What an errand asks you to confirm: the order as the checkout page showed it.
struct PurchaseDetail: Decodable, Hashable {
    let kind: String
    var errandId: Int?
    var site: String?
    var summary: String?
    var items: [PurchaseItem]?
    var total: String?
    var delivery: String?
    var address: String?
    /// A photo id of the checkout page.
    var screenshot: String?
    /// The button it will press once you confirm.
    var button: String?
    /// Answers the errand chose itself, that nobody gave it (a form's field): check them before confirming.
    var guessed: [String]?
    /// A send with nothing to pay (a form): it can be confirmed with the rest like it in the errand.
    var rest: Bool?
    // A timed drop (`kind` "drop"): the limits it buys inside.
    var item: String?
    var variant: String?
    var quantity: Int?
    var maxTotal: String?
    /// Why buying there with Aide may cost the order or the account (the shop's terms don't allow bots), or nil.
    var risk: String?
    var opensAt: String?
    var closesAt: String?
    var card: String?
    var url: String?

    /// Whether it costs anything: a shop's order has a total; a form or a questionnaire (Edumeter) has none, and then
    /// there's no card, no total and no checkout to show.
    var pays: Bool { !(total ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
    /// Anything for the summary box: items, a delivery, an address, or a payment.
    var hasSummary: Bool { pays || !(items ?? []).isEmpty || delivery != nil || address != nil }
}

/// An order an errand placed.
struct Purchase: Decodable, Identifiable, Hashable {
    let id: Int
    var errandId: Int?
    let site: String
    let title: String
    var items: [PurchaseItem] = []
    let total: String
    var amount: Double?
    var currency: String?
    var orderRef: String?
    var delivery: String?
    /// A photo id of the confirmation page.
    var receipt: String?
    let placedAt: String

    var date: Date? { Wire.parse(placedAt) }
}

struct PurchaseList: Decodable {
    let purchases: [Purchase]
    var totals: [String: Double] = [:]
}

// MARK: - Price watches (docs/API.md, "Browser errands", Price watches)

/// A product page Aide reads every few hours, telling you once the price is under a line or it's back in stock.
struct PriceWatch: Decodable, Identifiable, Hashable {
    let id: Int
    let title: String
    let url: String
    var site: String?
    var below: Double?
    var belowText: String?
    var currency: String?
    var stock: Bool = false
    var everyHours: Double?
    /// active, met (it told you), ended, failed.
    let status: String
    var price: String?
    var amount: Double?
    /// After the page's coupon.
    var effective: Double?
    var inStock: Bool?
    var coupon: String?
    var error: String?
    var checkedAt: String?
    var nextAt: String?
    var metAt: String?
    var conversationId: String?
    var history: [PricePoint] = []
    var lowest: Double?
    var createdAt: String?

    var link: URL? { URL(string: url) }
    var isActive: Bool { status == "active" }
    var checked: Date? { checkedAt.flatMap(Wire.parse) }

    /// The price to show: after the coupon when there is one.
    var shownPrice: String? {
        if let effective, let amount, effective < amount - 0.004 { return Self.money(effective, currency) }
        return price
    }

    /// "Under 150,00 €" / "Back in stock" / both.
    var goal: String {
        [belowText.map { "Under \($0)" }, stock ? "back in stock" : nil].compactMap { $0 }
            .joined(separator: " or ").capitalizedFirst
    }

    var state: String {
        switch status {
        case "met": return "Told you"
        case "ended": return "Stopped"
        case "failed": return error ?? "Couldn't read the page"
        default:
            if inStock == false { return "Out of stock" }
            return checked.map { "Checked \($0.formatted(.relative(presentation: .named)))" } ?? "Not checked yet"
        }
    }

    static func money(_ value: Double, _ currency: String?) -> String {
        value.formatted(.currency(code: currency ?? "EUR").locale(Locale(identifier: "it_IT")))
    }
}

struct PricePoint: Decodable, Hashable {
    let ts: String
    var amount: Double?
    var effective: Double?
    var inStock: Bool?
}

struct PriceWatchList: Decodable {
    let priceWatches: [PriceWatch]
    var enabled: Bool = true
}

struct PriceWatchIn: Encodable {
    var url: String
    var title: String
    var below: Double?
    var stock = false
    /// From one of this errand's product cards: it posts in that chat.
    var errandId: Int?
}

/// Buy it for me, from one of an errand's product cards.
struct ProductBuy: Encodable {
    var url: String
    var size: String?
    var maxTotal: Double?
}

struct PriceWatchPatch: Encodable {
    var below: Double?
    var stock: Bool?
    var everyHours: Double?
    var status: String?
}

// MARK: - Release trackers (docs/API.md, "Browser errands", Release trackers)

/// A product's release followed for you: every colourway with its drop in Italy, your picks, what's set up.
struct Release: Decodable, Identifiable, Hashable {
    let id: Int
    let query: String
    let title: String
    /// researching, ready (pick), tracking, stopped, failed.
    let status: String
    var summary: String?
    var colourways: [ReleaseColourway] = []
    var sources: [ReleaseSource] = []
    var picks: ReleasePicks?
    /// Every shop the colourways name, most named first.
    var shops: [String] = []
    var errandId: Int?
    var error: String?
    var log: [ReleaseLogLine] = []
    var checkedAt: String?
    var nextAt: String?
    var conversationId: String?
    /// The picks' sizes, else the last tracker's: a new page starts with them ("EU 44").
    var usualSizes: [String] = []

    enum CodingKeys: String, CodingKey {
        case id, query, title, status, summary, colourways, sources, picks, shops, errandId, error, log, checkedAt,
             nextAt, conversationId, usualSizes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        query = try c.decode(String.self, forKey: .query)
        title = try c.decode(String.self, forKey: .title)
        status = try c.decode(String.self, forKey: .status)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        colourways = try c.decodeIfPresent([ReleaseColourway].self, forKey: .colourways) ?? []
        sources = try c.decodeIfPresent([ReleaseSource].self, forKey: .sources) ?? []
        picks = try c.decodeIfPresent(ReleasePicks.self, forKey: .picks)
        shops = try c.decodeIfPresent([String].self, forKey: .shops) ?? []
        errandId = try c.decodeIfPresent(Int.self, forKey: .errandId)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        log = try c.decodeIfPresent([ReleaseLogLine].self, forKey: .log) ?? []
        checkedAt = try c.decodeIfPresent(String.self, forKey: .checkedAt)
        nextAt = try c.decodeIfPresent(String.self, forKey: .nextAt)
        conversationId = try c.decodeIfPresent(String.self, forKey: .conversationId)
        usualSizes = try c.decodeIfPresent([String].self, forKey: .usualSizes) ?? []
    }

    var picked: [ReleaseColourway] { colourways.filter(\.picked) }
    var checked: Date? { checkedAt.flatMap(Wire.parse) }

    var state: String {
        switch status {
        case "researching": return "Researching the release"
        case "ready": return "Pick what you want"
        case "stopped": return "Stopped"
        case "failed": return error ?? "Couldn't follow it"
        default:
            let n = picked.count
            return "Tracking \(n) colourway\(n == 1 ? "" : "s")"
                + (checked.map { " · looked \($0.formatted(.relative(presentation: .named)))" } ?? "")
        }
    }
}

struct ReleaseColourway: Decodable, Identifiable, Hashable {
    let key: String
    let name: String
    var code: String?
    var price: String?
    /// out, upcoming, sold_out, rumoured.
    let status: String
    var date: String?
    var time: String?
    var opensAt: String?
    /// fcfs, draw, unknown.
    var method: String?
    var url: String?
    var shops: [ReleaseShop]?
    var note: String?
    var image: String?
    var new: Bool?
    var picked: Bool = false
    var plan: ReleasePlan?
    /// The shop page's size grid, in its order (empty: not read, or no grid).
    var sizes: [ReleaseSize] = []
    var sizesSite: String?
    /// Which of the user's sizes are in stock, in their order; nil when not known.
    var mine: [String]?

    var id: String { key }
    var opens: Date? { opensAt.flatMap(Wire.parse) }
    var isDraw: Bool { method == "draw" }
    var imageURL: URL? { image.flatMap(URL.init(string:)) }

    enum CodingKeys: String, CodingKey {
        case key, name, code, price, status, date, time, opensAt, method, url, shops, note, image, new, picked, plan,
             sizes, sizesSite, mine
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        key = try c.decode(String.self, forKey: .key)
        name = try c.decode(String.self, forKey: .name)
        code = try c.decodeIfPresent(String.self, forKey: .code)
        price = try c.decodeIfPresent(String.self, forKey: .price)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "rumoured"
        date = try c.decodeIfPresent(String.self, forKey: .date)
        time = try c.decodeIfPresent(String.self, forKey: .time)
        opensAt = try c.decodeIfPresent(String.self, forKey: .opensAt)
        method = try c.decodeIfPresent(String.self, forKey: .method)
        url = try c.decodeIfPresent(String.self, forKey: .url)
        shops = try c.decodeIfPresent([ReleaseShop].self, forKey: .shops)
        note = try c.decodeIfPresent(String.self, forKey: .note)
        image = try c.decodeIfPresent(String.self, forKey: .image)
        new = try c.decodeIfPresent(Bool.self, forKey: .new)
        picked = try c.decodeIfPresent(Bool.self, forKey: .picked) ?? false
        plan = try c.decodeIfPresent(ReleasePlan.self, forKey: .plan)
        sizes = try c.decodeIfPresent([ReleaseSize].self, forKey: .sizes) ?? []
        sizesSite = try c.decodeIfPresent(String.self, forKey: .sizesSite)
        mine = try c.decodeIfPresent([String].self, forKey: .mine)
    }

    /// Which of these sizes ("44.5" or "EU 44.5") the shop's grid has in stock, in their order; nil when there's no
    /// grid or no sizes. The server's `mine`, worked out here for sizes picked but not yet saved.
    func inStock(of wanted: [String]) -> [String]? {
        guard !sizes.isEmpty, !wanted.isEmpty else { return nil }
        let stock = Set(sizes.filter(\.inStock).map { ReleaseSize.key($0.size) })
        return wanted.filter { stock.contains(ReleaseSize.key($0)) }
    }

    /// Out on the shop but not in any of the user's sizes.
    func soldOutForMe(_ mine: [String]?) -> Bool { status == "out" && mine == [] }

    /// "Thu 20 Nov · 09:00", "Thu 20 Nov · time not out yet", "Available now", "Sold out", "No date yet".
    var when: String { when(mine) }

    /// The same, with "Available in 44.5" or "Sold out in your sizes" when the shop's sizes are known.
    func when(_ mine: [String]?) -> String {
        switch status {
        case "out":
            guard let mine else { return "Available now" }
            return mine.isEmpty ? "Sold out in your size\(sizes.count == 1 ? "" : "s")"
                : "Available in " + mine.map(ReleaseSize.short).joined(separator: ", ")
        case "sold_out": return "Sold out"
        default: break
        }
        if let opens { return opens.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute()) }
        if let date, let day = Self.dayFormat.date(from: date) {
            return day.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)) + " · time not out yet"
        }
        return "No date yet"
    }

    private static let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()
}

/// One size on a shop's page: "EU 44.5", in stock or crossed out.
struct ReleaseSize: Decodable, Hashable {
    let size: String
    let inStock: Bool

    /// "EU 44.5" → "44.5".
    static func short(_ size: String) -> String {
        size.replacingOccurrences(of: "EU", with: "").trimmingCharacters(in: .whitespaces)
    }

    /// The same size however it's written: "EU 44,5", "44 ½" and "44.5" are "44.5".
    static func key(_ size: String) -> String {
        short(size).replacingOccurrences(of: ",", with: ".").replacingOccurrences(of: " ½", with: ".5")
            .replacingOccurrences(of: "½", with: ".5")
    }
}

struct ReleaseShop: Decodable, Hashable {
    let site: String
    var url: String?
    var note: String?
}

struct ReleaseSource: Decodable, Hashable {
    let title: String
    let url: String
}

/// What's set up for a picked colourway: a timed drop, a reminder, a price watch, an errand, or just told.
struct ReleasePlan: Decodable, Hashable {
    /// drop, reminder, watch, errand, told, sizes (waiting for one of the user's sizes).
    let what: String
    var site: String?
    var errandId: Int?
    var errandStatus: String?
    var watchId: Int?
    var reminderId: String?
    var text: String?
}

struct ReleasePicks: Codable, Hashable {
    var colourways: [String]
    /// The sizes the user would take, the one they'd rather have first.
    var sizes: [String]?
    /// The first of them (the old field).
    var size: String?
    var maxTotal: Double?
    var currency: String?
    var shops: [String] = []
    /// tell or buy.
    var mode: String
    var maxTotalText: String? = nil
}

struct ReleaseLogLine: Decodable, Hashable {
    let ts: String
    let text: String
}

struct ReleaseList: Decodable {
    let releases: [Release]
    var enabled: Bool = true
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

/// A site Aide's browser has a profile for (so you may be logged in there).
struct BrowserSite: Decodable, Identifiable, Hashable {
    let site: String
    var usedAt: String?
    var open: Bool?
    var account: SiteAccount?
    var id: String { site }
}

/// Whether Aide's browser is logged in on a site, at its last look (docs/API.md, "Browser sites").
struct SiteAccount: Decodable, Hashable {
    let state: String  // in, out, unknown
    var who: String?
    var checkedAt: String?

    var line: String? {
        switch state {
        case "in": return who.map { "Logged in as \($0)" } ?? "Logged in"
        case "out": return "Logged out · tap to log in"
        default: return nil
        }
    }
}

struct CheckedSite: Decodable { let site: String; var account: SiteAccount? }

struct BrowserSites: Decodable {
    let sites: [BrowserSite]
    var enabled: Bool = true
}

/// What errands learnt on a site (#90, docs/API.md, "Site playbooks"): the way that worked and what to watch out for,
/// hints for the next errand there.
struct Playbook: Decodable, Identifiable, Hashable {
    let site: String
    let route: [String]
    let traps: [String]
    /// The errands it learnt from.
    var errands: [Int] = []
    /// Errands that were given it, and those of them that ended done.
    var uses: Int = 0
    var wins: Int = 0
    var updatedAt: String?
    var id: String { site }

    /// "6 steps · 3 things to watch for"
    var line: String {
        var parts: [String] = []
        if !route.isEmpty { parts.append("\(route.count) step\(route.count == 1 ? "" : "s")") }
        if !traps.isEmpty { parts.append("\(traps.count) thing\(traps.count == 1 ? "" : "s") to watch for") }
        return parts.joined(separator: " · ")
    }

    /// Whether it has helped so far, once an errand has had it.
    var record: String? {
        uses == 0 ? nil : "Used by \(uses) errand\(uses == 1 ? "" : "s"), \(wins) went well."
    }
}

struct Playbooks: Decodable { let playbooks: [Playbook] }

struct SiteToOpen: Encodable { let url: String }
struct OpenedSite: Decodable { let site: String; let url: String }

/// Coach's take on one score (docs/API.md, "Coach's take").
struct HealthInsight: Decodable, Hashable {
    let kind: String
    let date: String
    let text: String
}

struct HealthInsightRequest: Encodable {
    let kind: String
    let date: String
}

// MARK: - Videos (docs/API.md, "Videos")

/// A YouTube video Aide reads: its card in chat and in the list.
struct VideoCard: Decodable, Identifiable, Hashable {
    let id: String
    let youtubeId: String
    let url: String
    /// queued | working | ready | failed
    let status: String
    /// While queued or working: what it's doing ("Writing the full brief").
    var step: String?
    /// While queued or working: how far, 0–1, for the card's bar (since 2026-12-21).
    var progress: Double? = nil
    /// Its short summary is in the chat: the chat loads it then (since 2026-12-21).
    var summarized: Bool? = nil
    /// Failed: why, in words for the user.
    var error: String?
    var title: String?
    var channel: String?
    /// Seconds.
    var duration: Int?
    var thumbnail: String?
    var gist: String?
    var moments: Int?
    var frames: Int?
    /// The first frame's photo id.
    var cover: String?
    let createdAt: String

    var isReady: Bool { status == "ready" }
    var isFailed: Bool { status == "failed" }
    var isWorking: Bool { status == "queued" || status == "working" }
    var thumbnailURL: URL? { URL(string: thumbnail ?? "https://i.ytimg.com/vi/\(youtubeId)/hqdefault.jpg") }
    var date: Date? { Wire.parse(createdAt) }

    /// 1:02:03 or 18:40.
    static func clock(_ seconds: Int) -> String {
        let h = seconds / 3600, m = seconds / 60 % 60, s = seconds % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

struct VideoMoment: Decodable, Identifiable, Hashable {
    /// Seconds into the video.
    let t: Int
    let title: String
    let text: String
    /// A photo id: absent when no frame was worth showing.
    var frame: String?
    /// YouTube at that moment.
    let url: String
    var id: Int { t }
}

struct VideoChapter: Decodable, Hashable {
    let t: Int
    let title: String
}

/// A video with its brief: the page.
struct Video: Decodable, Identifiable, Hashable {
    let id: String
    let youtubeId: String
    let url: String
    let status: String
    var step: String?
    var progress: Double?
    var summarized: Bool?
    var error: String?
    var title: String?
    var channel: String?
    var duration: Int?
    var thumbnail: String?
    var gist: String?
    var cover: String?
    let createdAt: String
    var question: String?
    var published: String?
    var language: String?
    /// captions | auto | whisper
    var source: String?
    var conversationId: String?
    var chapters: [VideoChapter]?
    var tldr: String?
    var know: [String]?
    var takeaway: String?
    var answer: String?
    var moments: [VideoMoment]?

    var keyMoments: [VideoMoment] { moments ?? [] }
    var points: [String] { know ?? [] }
    var thumbnailURL: URL? { URL(string: thumbnail ?? "https://i.ytimg.com/vi/\(youtubeId)/hqdefault.jpg") }
    var watchURL: URL? { URL(string: "https://www.youtube.com/watch?v=\(youtubeId)") }
}

struct VideoList: Decodable {
    let videos: [VideoCard]
    var enabled: Bool?
}

struct VideoStarted: Decodable {
    let video: Video
    let conversationId: String
}

struct VideoToStart: Encodable {
    let url: String
    var question: String?
    var conversationId: String?
}

/// Links in what's shared to Aide (the share extension).
enum ShareLinks {
    static func isYouTube(_ link: String) -> Bool {
        guard let host = URL(string: link)?.host?.lowercased() else { return false }
        return host == "youtu.be" || host == "youtube.com" || host.hasSuffix(".youtube.com")
    }

    /// The first web link in shared text ("Watch this https://youtu.be/…").
    static func firstLink(in text: String) -> String? {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        return detector?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))?.url?.absoluteString
    }
}

// MARK: Finance (docs/API.md, "Finance")

/// A payment: `amount` negative when money goes out. `sortedBy` is user, rule, model or none (not sorted yet).
struct Payment: Decodable, Identifiable, Hashable {
    let id: Int
    let at: String
    var amount: Double
    var currency: String = "EUR"
    var merchant: String
    var category: String
    var sortedBy: String = "none"
    var source: String = "wallet"
    var account: String?
    var accountId: Int?
    var place: String?
    var note: String?
    /// The bank hasn't booked it yet; `bank`: the bank's record of it has come (docs/API.md, "Banks").
    var pending: Bool = false
    var bank: Bool = false

    var date: Date? { Wire.parse(at) }
    var isIncome: Bool { category == "income" }
    var isSpending: Bool { !FinanceCategory.notSpending.contains(category) }
    var cat: FinanceCategory { FinanceCategory(category) }
}

struct PaymentList: Decodable {
    let payments: [Payment]
    var more: Bool = false
}

struct PaymentDetail: Decodable {
    struct Merchant: Decodable, Hashable {
        let count: Int
        let monthTotal: Double
        var recent: [Payment] = []
    }
    let payment: Payment
    let merchant: Merchant
}

struct PaymentResponse: Decodable { let payment: Payment }

struct PaymentIn: Encodable {
    let amount: String
    let merchant: String
    var card: String?
    var at: String?
    var source = "wallet"
}

struct PaymentPatch: Encodable {
    var category: String?
    var merchant: String?
    var note: String?
    var remember: Bool?
}

/// A month's spending (docs/API.md, "Finance", Month). Budget fields are nil without a monthly budget.
struct FinanceMonth: Decodable, Hashable {
    struct Last: Decodable, Hashable {
        let month: String
        var byNow: Double?
        var total: Double?
    }
    struct Category: Decodable, Hashable, Identifiable {
        let id: String
        let name: String
        let spent: Double
        var budget: Double?
        var pace: Double?
        var ahead: Bool = false
        var over: Bool = false
        var lastByNow: Double = 0
        var lastTotal: Double = 0
        var cat: FinanceCategory { FinanceCategory(id) }
    }
    let month: String
    let current: Bool
    let day: Int
    let days: Int
    let daysLeft: Int
    let spent: Double
    let income: Double
    let count: Int
    var budget: Double?
    var left: Double?
    var perDay: Double?
    var pace: Double?
    var ahead: Bool = false
    let lastMonth: Last
    let categories: [Category]
    let line: String
}

struct FinanceAccount: Decodable, Identifiable, Hashable {
    let id: Int
    let name: String
    var kind: String = "card"
    var source: String = "wallet"
    var balance: Double?
    var balanceAt: String?
    var consentUntil: String?
    /// wallet, manual, statement, or for a linked bank account bank, renew, expired, unlinked.
    var status: String = "wallet"
    var bankId: Int?
    var lastAt: String?
    var count: Int = 0
    var spentMonth: Double = 0
    /// Kept out of Money's accounts and total by the user (a credit line always below zero); its payments still count.
    var hidden: Bool = false
    /// Carta YOU (`kind` credit), which Aide follows itself: when what's owed was told, and its last 4 digits.
    var owedSince: String?
    var last4: String?

    var isCredit: Bool { kind == "credit" }
}

struct AccountResponse: Decodable { let account: FinanceAccount }

/// `total`: the linked bank accounts' balances added up (cards and hidden accounts left out), nil with none.
struct AccountList: Decodable {
    let accounts: [FinanceAccount]
    var total: Double?
}

/// A linked bank (docs/API.md, "Banks"). `status` is linked, renew (7 days or fewer left) or expired.
struct BankLink: Decodable, Identifiable, Hashable {
    let id: Int
    let bank: String
    var country: String = "IT"
    var status: String = "linked"
    var validUntil: String?
    var daysLeft: Int?
    var lastSyncAt: String?
    var error: String?
    var accounts: [Int] = []
}

struct BankList: Decodable {
    var enabled: Bool = false
    var banks: [BankLink] = []
}

struct BankSync: Decodable {
    var new: Int = 0
    var banks: [BankLink] = []
}

/// A bank Enable Banking can link; `days` is how long a link lasts.
struct AvailableBank: Decodable, Identifiable, Hashable {
    let name: String
    var country: String = "IT"
    var logo: String?
    var beta: Bool = false
    var days: Int?
    var id: String { name }
}

struct AvailableBanks: Decodable { let banks: [AvailableBank] }

struct BankLinkIn: Encodable {
    let bank: String
    var country = "IT"
    var server: String?
}

struct BankLinkStart: Decodable { let url: String }

struct Subscription: Decodable, Identifiable, Hashable {
    let merchant: String
    var key: String?
    let amount: Double
    let period: String
    var category: String = "subscriptions"
    var account: String?
    /// The last charge on record; nil for one the user added before any charge came.
    var last: String?
    let next: String
    var count: Int = 1
    var monthly: Double = 0
    var priceWas: Double?
    /// The user said it's a subscription (added it, or set its price, period or next charge).
    var mine: Bool = false
    var id: String { key ?? merchant }
}

/// A merchant the user said isn't a subscription.
struct HiddenSubscription: Decodable, Identifiable, Hashable {
    let merchant: String
    let key: String
    var id: String { key }
}

struct SubscriptionList: Decodable {
    let subscriptions: [Subscription]
    var monthlyTotal: Double = 0
    var hidden: [HiddenSubscription] = []
}

/// `PUT /v1/finance/subscriptions`: `subscription` nil forgets what the user said.
struct SubscriptionIn: Encodable {
    let merchant: String
    let subscription: Bool?
    var amount: Double?
    var period: String?
    var next: String?

    func encode(to encoder: Encoder) throws {
        enum K: String, CodingKey { case merchant, subscription, amount, period, next }
        var c = encoder.container(keyedBy: K.self)
        try c.encode(merchant, forKey: .merchant)
        try c.encode(subscription, forKey: .subscription)  // null is meaningful
        try c.encodeIfPresent(amount, forKey: .amount)
        try c.encodeIfPresent(period, forKey: .period)
        try c.encodeIfPresent(next, forKey: .next)
    }
}

struct FinanceBudget: Codable, Hashable {
    var monthly: Double?
    var categories: [String: Double] = [:]

    init(monthly: Double? = nil, categories: [String: Double] = [:]) {
        self.monthly = monthly
        self.categories = categories
    }

    /// The decoder's snake-case rule renames dictionary keys too (`eating_out` comes in as `eatingOut`), so the
    /// category ids are put back as the server sends them (they're lowercase snake case, docs/API.md, "Finance").
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        monthly = try c.decodeIfPresent(Double.self, forKey: .monthly)
        let raw = try c.decodeIfPresent([String: Double].self, forKey: .categories) ?? [:]
        categories = Dictionary(raw.map { (Self.snakeCase($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
    }

    /// "eatingOut" → "eating_out"; a key already in snake case stays as it is.
    static func snakeCase(_ key: String) -> String {
        var out = ""
        for ch in key {
            if ch.isUppercase { out += "_" + ch.lowercased() } else { out.append(ch) }
        }
        return out
    }

    private enum CodingKeys: String, CodingKey { case monthly, categories }
}

/// `monthly` is always sent (nil removes it); a category's nil removes its budget.
struct BudgetIn: Encodable {
    let monthly: Double?
    let categories: [String: Double?]
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(monthly, forKey: .monthly)
        var cats = c.nestedContainer(keyedBy: AnyKey.self, forKey: .categories)
        for (k, v) in categories { try cats.encode(v, forKey: AnyKey(k)) }
    }
    private enum Keys: String, CodingKey { case monthly, categories }
    private struct AnyKey: CodingKey {
        let stringValue: String
        init(_ s: String) { stringValue = s }
        init?(stringValue: String) { self.stringValue = stringValue }
        var intValue: Int? { nil }
        init?(intValue: Int) { nil }
    }
}

/// The server's categories with the app's names and icons (the icons are the app's; docs/API.md, "Finance").
struct FinanceCategory: Hashable, Identifiable {
    let id: String
    init(_ id: String) { self.id = id }

    static let notSpending: Set<String> = ["income", "transfer"]
    static let all = ["groceries", "eating_out", "transport", "shopping", "subscriptions", "bills", "health", "study",
                      "travel", "fun", "cash", "card", "other", "income", "transfer"].map(FinanceCategory.init)
    static let spending = all.filter { !notSpending.contains($0.id) }

    var name: String {
        switch id {
        case "groceries": "Groceries"
        case "eating_out": "Eating out"
        case "transport": "Transport"
        case "shopping": "Shopping"
        case "subscriptions": "Subscriptions"
        case "bills": "Bills"
        case "health": "Health"
        case "study": "Study"
        case "travel": "Travel"
        case "fun": "Fun"
        case "cash": "Cash"
        case "card": "Credit card"
        case "income": "Income"
        case "transfer": "Transfer"
        default: "Other"
        }
    }

    var icon: String {
        switch id {
        case "groceries": "cart.fill"
        case "eating_out": "fork.knife"
        case "transport": "tram.fill"
        case "shopping": "bag.fill"
        case "subscriptions": "arrow.triangle.2.circlepath"
        case "bills": "house.fill"
        case "health": "cross.case.fill"
        case "study": "book.fill"
        case "travel": "airplane"
        case "fun": "ticket.fill"
        case "cash": "banknote.fill"
        case "card": "creditcard.and.123"
        case "income": "arrow.down.left"
        case "transfer": "arrow.left.arrow.right"
        default: "creditcard.fill"
        }
    }

    /// Bills and subscriptions are fixed: a pace tick means nothing for them.
    var isFixed: Bool { id == "bills" || id == "subscriptions" }
}

// MARK: Focus sessions (docs/API.md, "Study", "Focus sessions")

/// A focus session: rounds of study with breaks, each round a strict Screen Time lock over everything but the apps
/// allowed for focus.
struct FocusSession: Decodable, Identifiable, Hashable {
    struct Phase: Decodable, Hashable {
        /// "focus", "break" or "done".
        let kind: String
        let round: Int
        let since: String
        let ends: String
        var isFocus: Bool { kind == "focus" }
        var isDone: Bool { kind == "done" }
        var sinceDate: Date? { Wire.parse(since) }
        var endsDate: Date? { Wire.parse(ends) }
    }
    struct Check: Decodable, Hashable { let right: Int; let total: Int }

    let id: String
    let courseId: Int
    let course: String
    var topic: String?
    var topicTitle: String?
    let focusMin: Int
    let breakMin: Int
    let rounds: Int
    let strict: Bool
    var agent: String?
    var review: String?
    let startedAt: String
    let endsAt: String
    var endedAt: String?
    /// "done" or "early".
    var ended: String?
    var reason: String?
    let phase: Phase
    let roundsDone: Int
    let minutes: Int
    var check: Check?
    let checkUrl: String

    var isOn: Bool { ended == nil && !phase.isDone }
    /// "25/5 × 4"
    var rhythm: String { rounds == 1 ? "\(focusMin) min" : "\(focusMin)/\(breakMin) × \(rounds)" }
}

struct FocusPreset: Decodable, Hashable {
    let name: String
    let focusMin: Int
    let breakMin: Int
    let rounds: Int
}

struct FocusTotal: Decodable, Hashable {
    let courseId: Int
    let name: String
    let sessions: Int
    let rounds: Int
    let minutes: Int
}

struct FocusList: Decodable {
    let current: FocusSession?
    let presets: [FocusPreset]
    let sessions: [FocusSession]
    let totals: [FocusTotal]
    var passes: EmergencyPasses?
}

struct FocusStartBody: Encodable {
    let courseId: Int
    let focusMin: Int
    let breakMin: Int
    let rounds: Int
    var topic: String?
    var topicTitle: String?
    var strict: Bool
    var review: String?
}

struct FocusEndBody: Encodable {
    var reason: String?
    var pass: Bool?
}

struct FocusCheckBody: Encodable {
    let right: Int
    let total: Int
}

// MARK: Host status (docs/API.md, "Host status")

/// What cappa says is going on there (docs/API.md, "Host status"): served by tailscaled, so it answers while Aide
/// is stopped.
struct HostStatus: Decodable, Equatable {
    struct Unit: Decodable, Equatable { let state: String; var since: String? }
    struct Session: Decodable, Equatable { let project: String; let busy: Bool }
    struct Memory: Decodable, Equatable { let totalMb: Int; let availableMb: Int; var aideMaxMb: Int? }
    /// Something else on Aide's port 8787 ("local_engine.py" in roenlabs): Aide can't start while it's there.
    struct Port: Decodable, Equatable { let project: String; let command: String }
    /// What app development claimed with `host-claim` (#83): who ("Roen") and what ("emulator").
    struct Claim: Decodable, Equatable { let who: String; let what: String; var since: String? }
    /// Aide stepped back for app development (#83): its voice let go, transcriptions waiting. `by` nil in the quiet
    /// couple of minutes before it comes back; `ready` false while it finishes a call first.
    struct Held: Decodable, Equatable { var by: String?; var since: String?; var ready: Bool = true }
    let at: String
    let aide: Unit
    var voice: Unit?
    var claude: [Session] = []
    var dev: [String] = []
    var memory: Memory?
    var port: Port?
    var claims: [Claim] = []
    var held: Held?

    enum CodingKeys: String, CodingKey { case at, aide, voice, claude, dev, memory, port, claims, held }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        at = try c.decode(String.self, forKey: .at)
        aide = try c.decode(Unit.self, forKey: .aide)
        voice = try c.decodeIfPresent(Unit.self, forKey: .voice)
        claude = try c.decodeIfPresent([Session].self, forKey: .claude) ?? []
        dev = try c.decodeIfPresent([String].self, forKey: .dev) ?? []
        memory = try c.decodeIfPresent(Memory.self, forKey: .memory)
        port = try c.decodeIfPresent(Port.self, forKey: .port)
        claims = (try? c.decodeIfPresent([Claim].self, forKey: .claims)) ?? []
        held = try? c.decodeIfPresent(Held.self, forKey: .held)
    }

    init(at: String, aide: Unit, voice: Unit? = nil, claude: [Session] = [], dev: [String] = [], memory: Memory? = nil,
         claims: [Claim] = [], held: Held? = nil) {
        self.at = at; self.aide = aide; self.voice = voice; self.claude = claude; self.dev = dev; self.memory = memory
        self.claims = claims; self.held = held
    }

    static func date(_ text: String?) -> Date? {
        guard let text else { return nil }
        return ISO8601DateFormatter().date(from: text)
    }
}
