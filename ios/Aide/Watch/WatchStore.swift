import Foundation
import WatchKit
import WidgetKit

/// Everything the Watch app shows and does (#58), on the same endpoints as the phone (docs/API.md: Today, Habits,
/// Chat). Each call goes straight to the server, or through the phone (`PhoneRelay`) when the phone is near: it has
/// Tailscale, which the Watch may not reach on its own. Whichever way fails to connect, the other is tried.
@MainActor
final class WatchStore: ObservableObject {
    let settings: AppSettings
    let direct: APIClient
    let relayed: APIClient

    @Published private(set) var today: TodayResponse?
    @Published private(set) var habits: [Habit] = []
    /// The next two weeks' events, for the calendar.
    @Published private(set) var events: [CalendarEvent]?
    @Published private(set) var loading = false
    @Published private(set) var error: String?
    /// Reminders ticked here: shown ticked until the next read drops them.
    @Published private(set) var ticked: Set<String> = []
    /// A limit habit's +1s and −1s tapped here that the server doesn't have yet, by habit.
    @Published private(set) var adding: [Int: Int] = [:]
    private var pauses: [Int: Task<Void, Never>] = [:]
    private var counting: Set<Int> = []

    /// The home chat's last messages, then what was said on the Watch.
    @Published private(set) var messages: [Line] = []
    /// Where what was just said is: nil when Aide isn't at anything.
    @Published private(set) var turn: Turn?
    @Published private(set) var talkError: String?
    /// The chat was read, or couldn't be: until then the pages show its placeholder.
    @Published private var chatRead = false
    var chatLoading: Bool { !chatRead && messages.isEmpty }
    /// Today and the habits haven't been read yet (nor failed to).
    var dayLoading: Bool { today == nil && error == nil }
    /// The microphone on the Talk page: what was said, written down by the server.
    let dictation = Dictation()
    private var homeID: String?
    private var findingHome: Task<String, Error>?
    private var readingChat: Task<Void, Never>?
    /// A read asked for while talking to Aide, made once that's done.
    private var readLater = false
    /// Listening, or a message on its way: the link to the phone is slow, so nothing else goes over it meanwhile.
    var talking: Bool { turn != nil || dictation.state != .idle }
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
        /// A message that didn't get to Aide: its `client_id`, so Try again can't make it count twice.
        var unsent: UUID?
    }

    /// One message's way to Aide and back, a step at a time, so the page always says which one it's at.
    enum Turn: Equatable {
        /// The recording is on the server, being written down.
        case writingDown
        /// On its way: the server hasn't said it has it.
        case sending
        /// The server has it. What Aide is doing ("Looking at your calendar"), when a tool says so.
        case working(String?)
        /// The reply, as much as is written.
        case replying(String)
    }

    init(settings: AppSettings) {
        self.settings = settings
        direct = APIClient(config: { [weak settings] in settings?.apiConfig })
        relayed = APIClient(session: PhoneRelay.session(), config: { [weak settings] in settings?.apiConfig })
        dictation.transcribe = { [weak self] recording in
            guard let self else { return "" }
            return try await self.call(from: "transcribe \(recording.count / 1000) KB") {
                try await $0.transcribe(recording, type: Dictation.type,
                                        language: Locale.preferredLanguages.first ?? "en-US")
            }
        }
        // Two minutes ended it, not Send: it's shown with its own Send, and goes only on that.
        dictation.onLimit = { [weak self] in self?.keep($0) }
    }

    /// Through the phone first when it's near, else straight; a connection error tries the other way.
    /// `retry` false for a call that mustn't happen twice (a +1) when the first may have reached the server.
    private func call<T>(retry: Bool = true, from name: String = #function,
                         _ body: (APIClient) async throws -> T) async throws -> T {
        let near = await PhoneLink.shared.waitForPhone()
        do {
            return try await logged(name, phone: near, body)
        } catch APIError.transport(let message) {
            guard retry else { throw APIError.transport(message) }
            return try await logged(name, phone: !near, body)
        }
    }

    /// One way of the two, with how it went in the log.
    private func logged<T>(_ name: String, phone: Bool, _ body: (APIClient) async throws -> T) async throws -> T {
        let begun = ContinuousClock.now
        func note(_ how: String) {
            let took = (ContinuousClock.now - begun).formatted(.units(allowed: [.seconds], fractionalPart: .show(length: 2)))
            WatchLog.note("\(name) \(phone ? "through the phone" : "straight"): \(how), \(took)")
        }
        do {
            let answer = try await body(phone ? relayed : direct)
            note("ok")
            return answer
        } catch {
            note("failed, \(error)")
            throw error
        }
    }

    /// Runs on for a while (about 30 s, watchOS decides) when the wrist goes down: without it the app is frozen at
    /// once, and what was just said or tapped waits on the Watch until the next look.
    func awake<T>(_ body: () async -> T) async -> T {
        let done = DispatchSemaphore(value: 0)
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Sending to Aide") { expired in
            if expired { done.signal() } else { done.wait() } // held on its own thread until the body is done
        }
        defer { done.signal() }
        return await body()
    }

    /// The home's tiles, and the chat (something may have been said or confirmed on the phone meanwhile), as the app
    /// opens and each time it comes forward.
    func read() async {
        guard !talking || dayLoading else { return readLater = true }
        async let day: Void = refresh()
        async let chat: Void = loadChat()
        _ = await (day, chat)
    }

    private func doneTalking() {
        guard readLater, !talking else { return }
        readLater = false
        Task { await refresh() }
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

    /// The next two weeks, for the calendar; read again each time it's opened, the last ones shown meanwhile.
    func loadEvents() async {
        guard settings.isConfigured else { return }
        do {
            events = try await call { try await $0.events(from: Date(), days: Self.daysShown) }
            error = nil
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    static let daysShown = 14

    /// A day's events, all-day ones first; today's from the day's own read until the two weeks are here. Nil: not
    /// read yet.
    func events(on day: Date) -> [CalendarEvent]? {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: day)
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { return nil }
        guard let all = events ?? (calendar.isDateInToday(day) ? today?.events : nil) else { return nil }
        return all.filter { e in
            guard let from = e.startDate else { return false }
            // An all-day event's end may be its last day or the one after: on its first day it always shows.
            return from < end && ((e.endDate ?? from) > start || from >= start)
        }
        .sorted { ($0.allDay ? 0 : 1, $0.startDate ?? .distantPast) < ($1.allDay ? 0 : 1, $1.startDate ?? .distantPast) }
    }

    /// The timed events still to come today, soonest first (the one on now included).
    var upcoming: [CalendarEvent] {
        let now = Date()
        return (today?.events ?? [])
            .filter { !$0.allDay && ($0.endDate ?? $0.startDate ?? .distantPast) > now }
            .sorted { ($0.startDate ?? .distantPast) < ($1.startDate ?? .distantPast) }
    }

    var reminders: [Reminder] {
        (today?.reminders ?? []).filter { !$0.completed || ticked.contains($0.id) }
    }

    func tick(_ reminder: Reminder) async {
        let done = !ticked.contains(reminder.id)
        if done { ticked.insert(reminder.id) } else { ticked.remove(reminder.id) }
        do {
            _ = try await call { try await $0.completeReminder(reminder.id, completed: done) }
            Self.feel(.success)
        } catch {
            Self.feel(.failure)
            if done { ticked.remove(reminder.id) } else { ticked.insert(reminder.id) }
            self.error = error.localizedDescription
        }
    }

    func check(_ habit: Habit) async {
        await change(habit) { try await $0.checkHabit(habit.id, done: !habit.doneToday) }
    }

    /// A limit habit's count as tapped, before the server has it.
    func count(of habit: Habit) -> Int { max(0, (habit.count ?? 0) + (adding[habit.id] ?? 0)) }

    /// One more today (1), or one taken back (-1): shown at once, and sent together with the taps right after it.
    func count(_ habit: Habit, add: Int) {
        guard count(of: habit) + add >= 0 else { return }
        adding[habit.id, default: 0] += add
        Self.feel(.click)
        pauses[habit.id]?.cancel()
        pauses[habit.id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.8))
            guard !Task.isCancelled else { return }
            Task { await self?.awake { await self?.sendCount(habit.id) } } // its own: the next tap cancels the pause, never a request
        }
    }

    /// The wrist went down: what was tapped goes now.
    func sendCounts() {
        for id in adding.keys { Task { await awake { await sendCount(id) } } }
    }

    private func sendCount(_ id: Int) async {
        guard !counting.contains(id) else { return } // that one goes on with what was tapped meanwhile
        counting.insert(id)
        defer { counting.remove(id) }
        while let add = adding[id], add != 0 {
            guard let i = habits.firstIndex(where: { $0.id == id }) else { break }
            do {
                let now = try await counted(habits[i], add: add)
                if let i = habits.firstIndex(where: { $0.id == id }) { habits[i] = now }
                adding[id, default: 0] -= add
                error = nil
                saveSnapshot()
            } catch {
                adding[id] = nil
                self.error = "Not counted. \(error.localizedDescription)"
                return Self.feel(.failure)
            }
        }
        adding[id] = nil
    }

    /// Never counted twice: when the first way fails, the habit is read back, and sent the other way only if that
    /// one didn't get there.
    private func counted(_ habit: Habit, add: Int) async throws -> Habit {
        do {
            return try await call(retry: false) { try await $0.countHabit(habit.id, add: add) }
        } catch APIError.transport {
            let list = try await call { try await $0.habits() }
            guard let now = list.first(where: { $0.id == habit.id }), now.count == habit.count else {
                return list.first { $0.id == habit.id } ?? habit
            }
            return try await call(retry: false) { try await $0.countHabit(habit.id, add: add) }
        }
    }

    private func change(_ habit: Habit, retry: Bool = true, _ body: (APIClient) async throws -> Habit) async {
        do {
            let now = try await call(retry: retry, body)
            if let i = habits.firstIndex(where: { $0.id == now.id }) { habits[i] = now }
            error = nil
            saveSnapshot()
            Self.feel(.success)
        } catch {
            Self.feel(.failure)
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

    /// Aide's home chat, the one endless chat the phone opens on, and its last few messages. The app, the home and the
    /// chat's page all ask for it as they appear: one read answers them all.
    func loadChat() async {
        if let readingChat { return await readingChat.value }
        guard settings.isConfigured, !talking || chatLoading else { return }
        let reading = Task { await readChat() }
        readingChat = reading
        await reading.value
        readingChat = nil
    }

    private func readChat() async {
        let before = talked
        defer { chatRead = true }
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
            guard turn == nil, talked == before else { return }
            // One that didn't go stays too, with its Try again, unless it did arrive.
            let unsent = messages.filter { m in m.unsent != nil && !lines.contains { $0.mine && $0.text == m.text } }
            if !dictation.unwritten { talkError = nil }
            if let working = history.working { // said on the phone, or here before the app was closed
                if !working.text.isEmpty { lines.append(Line(mine: true, text: working.text)) }
                messages = lines + unsent
                follow(step: working.step)
            } else if messages.map(\.text) != (lines + unsent).map(\.text) || messages.flatMap(\.pending) != queued {
                messages = lines + unsent
            }
        } catch {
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
        Self.feel(.notification)
        if !pending.isEmpty { watchLapse(Date().addingTimeInterval(30 * 60)) }
    }

    private func home() async throws -> String {
        if let homeID { return homeID }
        let finding = findingHome ?? Task { try await call(from: "home") { try await $0.homeConversation(agent: "aide") }.id }
        findingHome = finding
        defer { findingHome = nil }
        let id = try await finding.value
        homeID = id
        return id
    }

    /// Starts listening. Nothing goes to Aide until `sendSpoken`.
    func listen() async {
        guard turn == nil, dictation.state == .idle else { return }
        talkError = nil
        Self.feel(.click)
        let listening = await dictation.start()
        WatchLog.note(listening ? "listening" : "the microphone didn't start: \(dictation.error ?? "")")
        if !listening {
            talkError = dictation.error
            Self.feel(.failure)
        }
    }

    /// Done talking: what was said is written down, shown, and sent.
    func sendSpoken() async {
        guard turn == nil, dictation.state == .recording else { return }
        WatchLog.note("Send, after \(Int(dictation.meter.elapsed)) s")
        Self.feel(.click)
        turn = .writingDown
        await awake { await say(await dictation.stop()) }
    }

    /// The recording's X.
    func throwAway() {
        dictation.cancel()
        doneTalking()
    }

    /// The app went to the background mid-sentence: it stops listening, and what was said waits with its own Send.
    func keepSpoken() async {
        guard dictation.state == .recording else { return }
        WatchLog.note("to the background while listening")
        if let text = await awake({ await dictation.stop() }) { keep(text) }
    }

    private func keep(_ text: String) {
        messages.append(Line(mine: true, text: text, unsent: UUID()))
        Self.feel(.click)
    }

    /// The last recording again, after the server couldn't be reached to write it down.
    func retrySpoken() async {
        guard turn == nil, dictation.unwritten else { return }
        talkError = nil
        turn = .writingDown
        await awake { await say(await dictation.retry()) }
    }

    private func say(_ text: String?) async {
        turn = nil
        if let text { return await send(text) }
        defer { doneTalking() }
        talkError = dictation.error
        if talkError != nil { Self.feel(.failure) }
    }

    /// Sends a message and waits for the reply. A typed message to the server, not a spoken one (`voice`): so it's
    /// answered on the Claude plan, as on the phone, and nothing reads it aloud. The same `client_id` (`key`) on the
    /// second way, or on Try again, makes a retry harmless (docs/API.md, Chat).
    func send(_ text: String, key: UUID = UUID()) async {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, turn == nil else { return }
        talked += 1
        messages.append(Line(mine: true, text: text))
        let begun = Date()
        turn = .sending
        talkError = nil
        defer { turn = nil; talked += 1; doneTalking() }
        do {
            let id = try await home()
            let reply = try await call { api in
                try await api.chatLive(text, conversationID: id, clientID: key,
                                       onOpen: { [weak self] in self?.sent() },
                                       onText: { [weak self] in self?.wrote($0, restart: $1) },
                                       onTeam: { _ in },
                                       onStep: { [weak self] _, step, _ in self?.turn = .working(step) })
            }
            add(reply: reply.reply, pending: reply.pending)
            if !reply.pending.isEmpty || !reply.attachments.isEmpty {
                Task { await refresh() } // it may have added a reminder or moved an event
            }
        } catch APIError.server(409, _) {
            // Still answering the first time it arrived: the reply comes in the history.
            sent()
            await waitForReply()
        } catch APIError.transport {
            // The phone may be cut off in the background before a long reply is done: the message still got there.
            if await arrived(text, since: begun) {
                sent()
                return await waitForReply()
            }
            failed(key, "Can't reach Aide. Is your iPhone near, with Tailscale on?")
        } catch {
            failed(key, error.localizedDescription)
        }
    }

    /// A message that didn't go, again.
    func sendAgain(_ line: Line) async {
        guard let key = line.unsent, turn == nil else { return }
        messages.removeAll { $0.id == line.id }
        await awake { await send(line.text, key: key) }
    }

    private func sent() {
        guard turn == .sending else { return }
        turn = .working(nil)
    }

    /// The reply's next words. `restart`: what was written before a tool ran ("Let me check.") goes.
    private func wrote(_ words: String, restart: Bool) {
        if case .replying(let soFar) = turn, !restart {
            turn = .replying(soFar + words)
        } else {
            turn = words.isEmpty ? .working(nil) : .replying(words)
        }
    }

    private func failed(_ key: UUID, _ why: String) {
        if let i = messages.lastIndex(where: \.mine) { messages[i].unsent = key }
        talkError = why
        Self.feel(.failure)
    }

    /// A tick under the finger for Talk and Send, and one sound when the reply is here (or it failed): a sound at every
    /// step was "a lot of chimes" (2026-12-29).
    private static func feel(_ haptic: WKHapticType) { WKInterfaceDevice.current().play(haptic) }

    /// Whether the message is in the chat, or being answered now. The same words from before it was sent aren't it
    /// (half a minute allowed between the two clocks).
    private func arrived(_ text: String, since begun: Date) async -> Bool {
        guard let id = homeID,
              let history = try? await call({ try await $0.history(limit: 2, conversationID: id) }) else { return false }
        if history.working != nil { return true }
        guard let said = history.messages.last(where: { $0.role == "user" }),
              said.text.trimmingCharacters(in: .whitespacesAndNewlines) == text else { return false }
        return said.ts.flatMap(Wire.parse).map { $0 > begun.addingTimeInterval(-30) } ?? true
    }

    /// A reply that was already coming when the chat was read.
    private func follow(step: String?) {
        talked += 1
        turn = .working(step)
        Task {
            await waitForReply()
            turn = nil
            talked += 1
            doneTalking()
        }
    }

    /// The reply to a message that's still being answered, read from the history (up to three minutes), with what Aide
    /// is doing meanwhile.
    private func waitForReply() async {
        guard let id = homeID else { return }
        for _ in 0..<90 {
            try? await Task.sleep(for: .seconds(2))
            guard let history = try? await call({ try await $0.history(limit: 2, conversationID: id) }) else { continue }
            if let working = history.working {
                turn = .working(working.step)
                continue
            }
            guard let last = history.messages.last, last.role == "assistant" else { continue }
            return add(reply: last.text, pending: await waiting(in: id) ?? [])
        }
        talkError = "Aide is still at it. The reply will be here and on your iPhone."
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
            Self.feel(.success)
            Task { await refresh() }
        } catch {
            Self.feel(.failure)
            talkError = error.localizedDescription
            // It may have gone through with only the answer lost: Confirm stays for what still waits.
            if let homeID, let left = await waiting(in: homeID),
               let i = messages.firstIndex(where: { $0.id == line.id }) {
                messages[i].pending.removeAll { action in !left.contains { $0.id == action.id } }
            }
        }
    }
}
