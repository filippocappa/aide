import CryptoKit
import EventKit
import SwiftUI
import UIKit

/// The iPhone's own calendars, uploaded for the server (`PUT /v1/calendar/phone`): Birthdays (built from Contacts),
/// subscribed and holiday calendars, other accounts and On My iPhone. The iCloud account's calendars are left out,
/// since the server reads those over CalDAV already. Nothing is sent without calendar access, and nothing when
/// nothing changed since the last upload (a hash of the body), but at least every 6 hours: the window slides.
@MainActor
final class PhoneCalendarService: ObservableObject {
    @Published private(set) var authorization: EKAuthorizationStatus
    @Published private(set) var isSending = false
    @Published private(set) var lastSent: Date?
    @Published private(set) var lastCount = 0
    @Published private(set) var lastError: String?

    private let api: APIClient
    private let settings: AppSettings
    private let store = EKEventStore()
    private var debounce: Task<Void, Never>?
    private var observing = false

    private static let hashKey = "phoneCalendar.hash"
    private static let sentKey = "phoneCalendar.sent"
    private static let countKey = "phoneCalendar.count"
    /// The foreground's own limit, and how long an unchanged upload may be skipped.
    private static let foregroundGap: TimeInterval = 15 * 60
    private static let resendAfter: TimeInterval = 6 * 3600

    init(api: APIClient, settings: AppSettings) {
        self.api = api
        self.settings = settings
        authorization = EKEventStore.authorizationStatus(for: .event)
        let d = UserDefaults.standard
        lastSent = d.object(forKey: Self.sentKey) as? Date
        lastCount = d.integer(forKey: Self.countKey)
    }

    var hasAccess: Bool { authorization == .fullAccess }

    /// Asks once, while it hasn't been decided.
    func requestAccessIfNeeded() async {
        guard authorization == .notDetermined else { return }
        await requestAccess()
    }

    func requestAccess() async {
        _ = try? await store.requestFullAccessToEvents()
        authorization = EKEventStore.authorizationStatus(for: .event)
        if hasAccess { await sendIfChanged() }
    }

    /// Calendar changes on the phone (a subscription refreshed, a birthday added): send, a few seconds after the last.
    func startObserving() {
        guard !observing else { return }
        observing = true
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.changed() }
        }
    }

    private func changed() {
        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            await self?.sendIfChanged()
        }
    }

    /// Launch and coming forward: at most every 15 minutes.
    func sendIfDue() async {
        if let last = lastSent, Date().timeIntervalSince(last) < Self.foregroundGap { return }
        await sendIfChanged()
    }

    /// The silent push, the background refresh and calendar changes: now, unless nothing changed.
    func sendIfChanged() async {
        authorization = EKEventStore.authorizationStatus(for: .event)
        guard hasAccess, settings.isConfigured, !settings.isPreview, !isSending else { return }
        isSending = true
        defer { isSending = false }
        let now = Date()
        let cal = Calendar.current
        let from = now.addingTimeInterval(-7 * 86400)
        let to = cal.date(byAdding: .day, value: 60, to: now) ?? now.addingTimeInterval(60 * 86400)
        let (calendars, events) = collect(from: from, to: to)
        // An empty list would wipe what the server has: send nothing at all.
        guard !calendars.isEmpty, let digest = Self.digest(calendars, events) else { return }
        let d = UserDefaults.standard
        if d.string(forKey: Self.hashKey) == digest, let last = lastSent, now.timeIntervalSince(last) < Self.resendAfter {
            return
        }
        let body = PhoneCalendarBody(from: Self.utc.string(from: from), to: Self.utc.string(from: to),
                                     calendars: calendars, events: events)
        do {
            try await api.putPhoneCalendar(body)
            d.set(digest, forKey: Self.hashKey)
            d.set(now, forKey: Self.sentKey)
            d.set(events.count, forKey: Self.countKey)
            lastSent = now
            lastCount = events.count
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: Reading

    /// The iCloud account's own calendars (the server reads them already): its CalDAV source, titled iCloud.
    static func isICloud(_ source: EKSource) -> Bool {
        if source.sourceType == .calDAV, source.title.lowercased().contains("icloud") { return true }
        return source.sourceIdentifier.lowercased().contains("icloud")
    }

    private func collect(from: Date, to: Date) -> ([PhoneCalendarBody.Cal], [PhoneCalendarBody.Event]) {
        let chosen = store.calendars(for: .event).filter { c in
            guard let source = c.source else { return true }
            return !Self.isICloud(source)
        }
        let cals = chosen.map { c in
            PhoneCalendarBody.Cal(id: c.calendarIdentifier, title: c.title, kind: Self.kind(c),
                                  account: c.source?.title ?? "", color: Self.hex(c.cgColor))
        }
        guard !chosen.isEmpty else { return (cals, []) }
        let predicate = store.predicateForEvents(withStart: from, end: to, calendars: chosen)
        let events = store.events(matching: predicate).compactMap { Self.event($0) }
            .sorted { ($0.start, $0.id) < ($1.start, $1.id) }
        return (cals.sorted { $0.id < $1.id }, events)
    }

    private static func kind(_ c: EKCalendar) -> String {
        switch c.type {
        case .birthday: "birthdays"
        case .subscription: "subscribed"
        case .local: "local"
        default: "account"
        }
    }

    private static func hex(_ color: CGColor?) -> String {
        guard let color, let rgb = color.converted(to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil),
              let c = rgb.components, c.count >= 3 else { return "#888888" }
        func byte(_ v: CGFloat) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(c[0]), byte(c[1]), byte(c[2]))
    }

    private static let utc: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    private static func local() -> ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = .current
        return f
    }

    private static func day(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }

    private static func event(_ e: EKEvent) -> PhoneCalendarBody.Event? {
        guard let start = e.startDate, let calendar = e.calendar else { return nil }
        let end = e.endDate ?? start
        let iso = local()
        let ident = e.eventIdentifier ?? e.calendarItemIdentifier
        let id = ident + "@" + iso.string(from: start)
        let notes = e.notes.flatMap { $0.isEmpty ? nil : String($0.prefix(500)) }
        let location = e.location.flatMap { $0.isEmpty ? nil : $0 }
        let url = e.url?.absoluteString
        let title = (e.title ?? "").isEmpty ? "(no title)" : e.title!
        if e.isAllDay {
            let cal = Calendar.current
            // EventKit ends an all-day event at the end of its last day: the server wants the next day.
            let last = cal.startOfDay(for: end.addingTimeInterval(-1))
            var next = cal.date(byAdding: .day, value: 1, to: max(last, cal.startOfDay(for: start))) ?? end
            if next <= start { next = cal.date(byAdding: .day, value: 1, to: start) ?? end }
            return .init(id: id, calendarId: calendar.calendarIdentifier, title: title, start: day(start), end: day(next),
                         allDay: true, location: location, notes: notes, url: url)
        }
        return .init(id: id, calendarId: calendar.calendarIdentifier, title: title, start: iso.string(from: start),
                     end: iso.string(from: end), allDay: false, location: location, notes: notes, url: url)
    }

    /// What identifies the upload's content (not the window's own edges).
    private static func digest(_ cals: [PhoneCalendarBody.Cal], _ events: [PhoneCalendarBody.Event]) -> String? {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let a = try? enc.encode(cals), let b = try? enc.encode(events) else { return nil }
        var h = SHA256()
        h.update(data: a)
        h.update(data: b)
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// `PUT /v1/calendar/phone`. Keys go out in snake case through `JSONEncoder.api`.
struct PhoneCalendarBody: Encodable {
    var from: String
    var to: String
    var calendars: [Cal]
    var events: [Event]

    struct Cal: Encodable {
        var id: String
        var title: String
        var kind: String
        var account: String
        var color: String
    }

    struct Event: Encodable {
        var id: String
        var calendarId: String
        var title: String
        var start: String
        var end: String
        var allDay: Bool
        var location: String?
        var notes: String?
        var url: String?

        enum CodingKeys: String, CodingKey { case id, calendarId, title, start, end, allDay, location, notes, url }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(id, forKey: .id)
            try c.encode(calendarId, forKey: .calendarId)
            try c.encode(title, forKey: .title)
            try c.encode(start, forKey: .start)
            try c.encode(end, forKey: .end)
            try c.encode(allDay, forKey: .allDay)
            try c.encode(location, forKey: .location)
            try c.encode(notes, forKey: .notes)
            try c.encode(url, forKey: .url)
        }
    }
}

/// Settings → This iPhone → Calendars.
struct PhoneCalendarSettingsView: View {
    @EnvironmentObject private var calendar: PhoneCalendarService
    @EnvironmentObject private var settings: AppSettings

    var body: some View {
        Form {
            if calendar.hasAccess {
                Section {
                    BusyButton(title: "Send now", busy: calendar.isSending) { await calendar.sendIfChanged() }
                        .disabled(!settings.isConfigured)
                    if let last = calendar.lastSent {
                        LabeledContent("Last sent", value: last.formatted(date: .omitted, time: .shortened))
                        LabeledContent("Events", value: "\(calendar.lastCount)")
                    }
                    if let error = calendar.lastError { ErrorRow(text: error) }
                } footer: {
                    Text("Aide sends the next 60 days of Birthdays, subscribed calendars and other accounts on this iPhone. The iCloud calendars Aide already reads itself.")
                }
            } else {
                Section {
                    if calendar.authorization == .notDetermined {
                        Button("Allow access to Calendar") { Task { await calendar.requestAccess() } }
                    } else {
                        LabeledContent("Access", value: "Off")
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                    }
                } footer: {
                    Text("Aide reads your iPhone's own calendars, like Birthdays and subscribed ones, so it knows what's on your days.")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.grouped)
        .navigationTitle("Calendars")
        .navigationBarTitleDisplayMode(.inline)
    }
}
