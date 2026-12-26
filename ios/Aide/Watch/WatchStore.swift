import Foundation
import WidgetKit

/// Everything the Watch app shows and does (#58), on the same endpoints as the phone (docs/API.md: Today, Habits,
/// Chat). Each call goes straight to the server, or through the phone (`PhoneRelay`) when the phone is near: it has
/// Tailscale, which the Watch may not reach on its own. Whichever way fails to connect, the other is tried.
@MainActor
final class WatchStore: ObservableObject {
    let settings: AppSettings
    private let direct: APIClient
    private let relayed: APIClient

    @Published private(set) var today: TodayResponse?
    @Published private(set) var habits: [Habit] = []
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    /// Reminders ticked here: shown ticked until the next read drops them.
    @Published private(set) var ticked: Set<String> = []

    /// The home chat's last messages, then what was said on the Watch.
    @Published private(set) var messages: [Line] = []
    /// The reply as it's written, while Aide answers.
    @Published private(set) var writing: String?
    @Published private(set) var talkError: String?
    private var homeID: String?
    /// Bumped as each message sent and each Confirm or Cancel begins and ends: a chat read that began before is out
    /// of date.
    private var talked = 0
    private var lapseWatch: Task<Void, Never>?

    struct Line: Identifiable, Equatable {
        let id = UUID()
        let mine: Bool
        let text: String
        /// Actions this reply queued, for Confirm or Cancel here.
        var pending: [PendingAction] = []
    }

    init(settings: AppSettings) {
        self.settings = settings
        direct = APIClient(config: { [weak settings] in settings?.apiConfig })
        relayed = APIClient(session: PhoneRelay.session(), config: { [weak settings] in settings?.apiConfig })
    }

    /// Through the phone first when it's near, else straight; a connection error tries the other way.
    /// `retry` false for a call that mustn't happen twice (a +1) when the first may have reached the server.
    private func call<T>(retry: Bool = true, _ body: (APIClient) async throws -> T) async throws -> T {
        let ways = await PhoneLink.shared.waitForPhone() ? [relayed, direct] : [direct, relayed]
        do {
            return try await body(ways[0])
        } catch APIError.transport(let message) {
            guard retry else { throw APIError.transport(message) }
            return try await body(ways[1])
        }
    }

    // MARK: Today and habits

    func refresh() async {
        guard settings.isConfigured, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            async let day = call { try await $0.today() }
            async let list = call { try await $0.habits() }
            let (t, h) = try await (day, list)
            today = t
            habits = h
            ticked = []
            error = nil
            saveSnapshot()
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// The timed events still to come today, soonest first (the one on now included).
    var upcoming: [CalendarEvent] {
        let now = Date()
        return (today?.events ?? [])
            .filter { !$0.allDay && ($0.endDate ?? $0.startDate ?? .distantPast) > now }
            .sorted { ($0.startDate ?? .distantPast) < ($1.startDate ?? .distantPast) }
    }

    var allDay: [CalendarEvent] { (today?.events ?? []).filter(\.allDay) }

    var reminders: [Reminder] {
        (today?.reminders ?? []).filter { !$0.completed || ticked.contains($0.id) }
    }

    func tick(_ reminder: Reminder) async {
        let done = !ticked.contains(reminder.id)
        if done { ticked.insert(reminder.id) } else { ticked.remove(reminder.id) }
        do {
            _ = try await call { try await $0.completeReminder(reminder.id, completed: done) }
        } catch {
            if done { ticked.remove(reminder.id) } else { ticked.insert(reminder.id) }
            self.error = error.localizedDescription
        }
    }

    func check(_ habit: Habit) async {
        await change(habit) { try await $0.checkHabit(habit.id, done: !habit.doneToday) }
    }

    /// A limit habit: one more today (1), or one taken back (-1). Never sent twice.
    func count(_ habit: Habit, add: Int) async {
        await change(habit, retry: false) { try await $0.countHabit(habit.id, add: add) }
    }

    private func change(_ habit: Habit, retry: Bool = true, _ body: (APIClient) async throws -> Habit) async {
        do {
            let now = try await call(retry: retry, body)
            if let i = habits.firstIndex(where: { $0.id == now.id }) { habits[i] = now }
            error = nil
            saveSnapshot()
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// For the complications, which then show it at once. Tomorrow's events, which only the complications' own
    /// read brings, are kept.
    private func saveSnapshot() {
        var snapshot = WatchSnapshot(events: today?.events ?? [], habits: habits)
        let tomorrow = Calendar.current.startOfDay(for: Date()).addingTimeInterval(86_400)
        snapshot.events += (WatchSnapshot.load()?.events ?? []).filter { $0.start >= tomorrow }
        snapshot.save()
        WidgetCenter.shared.reloadAllTimelines()
    }

    // MARK: Talk to Aide

    /// Aide's home chat, the one endless chat the phone opens on, and its last few messages.
    func loadChat() async {
        guard settings.isConfigured else { return }
        let before = talked
        do {
            let id = try await home()
            let history = try await call { try await $0.history(limit: 6, conversationID: id) }
            // The history doesn't say what waits for Confirm: the queue does, and only what's still in it is shown.
            let queued = await waiting(in: id) ?? []
            var lines = history.messages.compactMap { m -> Line? in
                guard m.role == "user" || m.role == "assistant" else { return nil }
                let text = m.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : Line(mine: m.role == "user", text: text)
            }
            if let i = lines.lastIndex(where: { !$0.mine }) ?? lines.indices.last { lines[i].pending = queued }
            // While a reply is coming, or once something was said or answered since, what's shown stays: this read
            // doesn't have it.
            if writing == nil, talked == before { messages = lines }
            talkError = nil
        } catch {
            guard !Task.isCancelled else { return } // the page was left
            talkError = error.localizedDescription
        }
    }

    /// The chat's actions still waiting for Confirm, as on the phone: not an errand's order or a timed drop, which
    /// are confirmed on their own cards there. Nil when the queue couldn't be read.
    private func waiting(in id: String) async -> [PendingAction]? {
        guard let queue = try? await call({ try await $0.approvals() }) else { return nil }
        let now = Date()
        let mine = queue.actions.filter { $0.conversationId == id && $0.detail == nil }
            .filter { a in a.expiresAt.flatMap(Wire.parse).map { $0 > now } ?? true }
        watchLapse(mine.compactMap { $0.expiresAt.flatMap(Wire.parse) }.min())
        return mine.map { PendingAction(id: $0.id, summary: $0.summary) }
    }

    /// Reads the chat again just after the first queued action lapses, so its Confirm goes with it.
    private func watchLapse(_ at: Date?) {
        lapseWatch?.cancel()
        guard let at else { return }
        lapseWatch = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(at.timeIntervalSinceNow, 0) + 5))
            guard !Task.isCancelled else { return }
            await self?.loadChat()
        }
    }

    /// The last reply's own queue: what an earlier one showed is in it too, if it still waits.
    private func add(reply text: String, pending: [PendingAction]) {
        for i in messages.indices { messages[i].pending = [] }
        messages.append(Line(mine: false, text: text, pending: pending))
        if !pending.isEmpty { watchLapse(Date().addingTimeInterval(30 * 60)) }
    }

    private func home() async throws -> String {
        if let homeID { return homeID }
        let chat = try await call { try await $0.homeConversation(agent: "aide") }
        homeID = chat.id
        return chat.id
    }

    var isWriting: Bool { writing != nil }

    /// Sends what was dictated and waits for the reply. A typed message to the server, not a spoken one (`voice`): so
    /// it's answered on the Claude plan, as on the phone, and nothing reads it aloud. The same `client_id` on the
    /// second way makes a retry harmless (docs/API.md, Chat).
    func send(_ text: String) async -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, writing == nil else { return nil }
        talked += 1
        messages.append(Line(mine: true, text: text))
        writing = ""
        talkError = nil
        defer { writing = nil; talked += 1 }
        let key = UUID()
        do {
            let id = try await home()
            let reply = try await call { api in
                try await api.chatLive(text, conversationID: id, clientID: key,
                                       onText: { [weak self] delta, restart in
                                           guard let self, self.writing != nil else { return }
                                           self.writing = restart ? delta : (self.writing ?? "") + delta
                                       },
                                       onTeam: { _ in })
            }
            add(reply: reply.reply, pending: reply.pending)
            if !reply.pending.isEmpty || !reply.attachments.isEmpty {
                Task { await refresh() } // it may have added a reminder or moved an event
            }
            return reply.reply
        } catch APIError.server(409, _) {
            // Still answering the first time it arrived: the reply comes in the history.
            return await waitForReply()
        } catch APIError.transport(let message) {
            // The phone may be cut off in the background before a long reply is done: the message still got there.
            if await arrived(text) { return await waitForReply() }
            talkError = APIError.transport(message).localizedDescription
            return nil
        } catch {
            talkError = error.localizedDescription
            return nil
        }
    }

    /// Whether the message is in the chat, or being answered now.
    private func arrived(_ text: String) async -> Bool {
        guard let id = homeID,
              let history = try? await call({ try await $0.history(limit: 2, conversationID: id) }) else { return false }
        if history.working != nil { return true }
        let said = history.messages.last { $0.role == "user" }?.text
        return said?.trimmingCharacters(in: .whitespacesAndNewlines) == text
    }

    /// The reply to a message that's still being answered, read from the history (up to two minutes).
    private func waitForReply() async -> String? {
        guard let id = homeID else { return nil }
        for _ in 0..<40 {
            try? await Task.sleep(for: .seconds(3))
            guard let history = try? await call({ try await $0.history(limit: 2, conversationID: id) }) else { continue }
            guard history.working == nil, let last = history.messages.last, last.role == "assistant" else { continue }
            add(reply: last.text, pending: await waiting(in: id) ?? [])
            return last.text
        }
        talkError = "Aide is still answering. The reply will be in the chat on your iPhone."
        return nil
    }

    /// Confirm or Cancel on a reply's queued actions: the user's own tap, as in the phone's chat.
    func answer(_ line: Line, confirm: Bool) async {
        let ids = line.pending.map(\.id)
        guard !ids.isEmpty else { return }
        talked += 1
        defer { talked += 1 }
        do {
            let result = try await call(retry: false) { api in
                if confirm { return try await api.confirm(ids: ids) }
                return try await api.cancel(ids: ids)
            }
            if let i = messages.firstIndex(where: { $0.id == line.id }) {
                messages[i].pending = []
                messages.insert(Line(mine: false, text: result.result), at: i + 1)
            }
            Task { await refresh() }
        } catch {
            talkError = error.localizedDescription
            // It may have gone through with only the answer lost: Confirm stays for what still waits.
            if let homeID, let left = await waiting(in: homeID),
               let i = messages.firstIndex(where: { $0.id == line.id }) {
                messages[i].pending.removeAll { action in !left.contains { $0.id == action.id } }
            }
        }
    }
}
