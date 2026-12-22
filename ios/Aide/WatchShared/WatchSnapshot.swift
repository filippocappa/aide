import Foundation

/// What the Watch's complications show (#58): the events from now to tomorrow night and how many habits are done
/// today. The Watch app saves one after each read and the complications read the server themselves; when they can't,
/// they show the last one saved (the App Group's defaults, shared by the app and its widget extension).
struct WatchSnapshot: Codable, Equatable {
    struct Event: Codable, Equatable {
        var title: String
        var start: Date
        var end: Date?
        var allDay: Bool
        var location: String?
    }

    /// Timed events, soonest first; all-day ones aren't "next".
    var events: [Event]
    var habitsDone: Int
    var habitsTotal: Int
    var saved: Date

    /// The event on now or coming next at `now`.
    func next(at now: Date) -> Event? {
        events.first { ($0.end ?? $0.start) > now }
    }

    /// Daily and weekly habits count; a limit habit is kept by not doing it, so it isn't "done".
    init(events: [CalendarEvent], habits: [Habit], saved: Date = Date()) {
        self.events = events.compactMap { e in
            guard !e.allDay, let start = e.startDate else { return nil }
            return Event(title: e.title, start: start, end: e.endDate, allDay: false, location: e.location)
        }
        .sorted { $0.start < $1.start }
        let counted = habits.filter { !$0.isLimit }
        habitsDone = counted.filter(\.doneToday).count
        habitsTotal = counted.count
        self.saved = saved
    }

    init(events: [Event], habitsDone: Int, habitsTotal: Int, saved: Date) {
        self.events = events
        self.habitsDone = habitsDone
        self.habitsTotal = habitsTotal
        self.saved = saved
    }

    // MARK: Kept for the complications

    private static let key = "watchSnapshot"
    private static var defaults: UserDefaults {
        Keychain.group.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }

    static func load() -> WatchSnapshot? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(WatchSnapshot.self, from: data)
    }

    func save() {
        guard let data = try? JSONEncoder().encode(self) else { return }
        Self.defaults.set(data, forKey: Self.key)
    }

    /// Read now: today's and tomorrow's events and the habits. Throws when the server can't be read.
    @MainActor
    static func fetch(_ api: APIClient) async throws -> WatchSnapshot {
        async let events = api.events(from: Date(), days: 2)
        async let habits = api.habits()
        return WatchSnapshot(events: try await events, habits: try await habits)
    }
}
