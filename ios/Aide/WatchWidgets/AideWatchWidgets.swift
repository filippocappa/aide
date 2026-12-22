import SwiftUI
import WidgetKit

/// The Watch's complications (#58): the next event, habits done today, and Talk to Aide. They read the server
/// themselves with the settings the Watch app keeps in the App Group's keychain; when they can't reach it (the
/// Watch has no Tailscale of its own), they show what the app last read (`WatchSnapshot`).
@main
struct AideWatchWidgets: WidgetBundle {
    var body: some Widget {
        NextEventComplication()
        HabitsComplication()
        TalkComplication()
    }
}

// MARK: The snapshot, read

struct SnapshotEntry: TimelineEntry {
    let date: Date
    let snapshot: WatchSnapshot?
}

struct SnapshotProvider: TimelineProvider {
    func placeholder(in context: Context) -> SnapshotEntry {
        SnapshotEntry(date: Date(), snapshot: .sample)
    }

    func getSnapshot(in context: Context, completion: @escaping (SnapshotEntry) -> Void) {
        if context.isPreview { return completion(SnapshotEntry(date: Date(), snapshot: .sample)) }
        Task { @MainActor in completion(SnapshotEntry(date: Date(), snapshot: await Self.read())) }
    }

    /// An entry now and at each event's start and end in the next hours, so the next event moves on by itself;
    /// read again in 30 minutes.
    func getTimeline(in context: Context, completion: @escaping (Timeline<SnapshotEntry>) -> Void) {
        Task { @MainActor in
            let snapshot = await Self.read()
            let now = Date()
            let horizon = now.addingTimeInterval(6 * 3600)
            let changes = (snapshot?.events ?? []).flatMap { [$0.start, $0.end ?? $0.start] }
                .filter { $0 > now && $0 < horizon }
            let entries = ([now] + Set(changes).sorted()).map { SnapshotEntry(date: $0, snapshot: snapshot) }
            completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(30 * 60))))
        }
    }

    /// The server's answer, saved for the next time; else the last one saved.
    @MainActor
    static func read() async -> WatchSnapshot? {
        let settings = AppSettings()
        if settings.isConfigured,
           let fresh = try? await WatchSnapshot.fetch(APIClient(config: { settings.apiConfig })) {
            fresh.save()
            return fresh
        }
        return WatchSnapshot.load()
    }
}

extension WatchSnapshot {
    static let sample = WatchSnapshot(
        events: [Event(title: "Macroeconomics", start: Date().addingTimeInterval(25 * 60),
                       end: Date().addingTimeInterval(115 * 60), allDay: false, location: "Aula 3")],
        habitsDone: 2, habitsTotal: 4, saved: Date())
}

// MARK: Next event

struct NextEventComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "WatchNextEvent", provider: SnapshotProvider()) { entry in
            NextEventView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
                .widgetURL(URL(string: "aide://watch/today"))
        }
        .configurationDisplayName("Next event")
        .description("Your next event today or tomorrow.")
        .supportedFamilies([.accessoryRectangular, .accessoryInline, .accessoryCircular, .accessoryCorner])
    }
}

struct NextEventView: View {
    @Environment(\.widgetFamily) private var family
    let entry: SnapshotEntry

    private var event: WatchSnapshot.Event? { entry.snapshot?.next(at: entry.date) }

    var body: some View {
        switch family {
        case .accessoryInline:
            if let event {
                Text("\(event.start.formatted(date: .omitted, time: .shortened)) \(event.title)")
            } else {
                Text("No more events")
            }
        case .accessoryCircular:
            if let event {
                VStack(spacing: 0) {
                    Image(systemName: "calendar").font(.caption2)
                    Text(event.start.formatted(date: .omitted, time: .shortened))
                        .font(.system(size: 12, weight: .semibold))
                        .minimumScaleFactor(0.6)
                }
            } else {
                Image(systemName: "calendar")
            }
        case .accessoryCorner:
            Image(systemName: "calendar")
                .widgetLabel {
                    Text(event.map { "\($0.start.formatted(date: .omitted, time: .shortened)) \($0.title)" } ?? "Free")
                }
        default:
            VStack(alignment: .leading, spacing: 1) {
                if let event {
                    Text(Self.when(event, now: entry.date))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .widgetAccentable()
                    Text(event.title)
                        .font(.headline)
                        .lineLimit(2)
                    if let place = event.location, !place.isEmpty {
                        Text(place)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else {
                    Text("Aide").font(.caption2).foregroundStyle(.secondary).widgetAccentable()
                    Text("No more events today")
                        .font(.headline)
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// "Now · until 15:00", "14:00 – 15:00", "Tomorrow 09:00".
    static func when(_ event: WatchSnapshot.Event, now: Date) -> String {
        let start = event.start.formatted(date: .omitted, time: .shortened)
        if event.start <= now, let end = event.end {
            return "Now · until \(end.formatted(date: .omitted, time: .shortened))"
        }
        if !Calendar.current.isDate(event.start, inSameDayAs: now) { return "Tomorrow \(start)" }
        guard let end = event.end else { return start }
        return "\(start) – \(end.formatted(date: .omitted, time: .shortened))"
    }
}

// MARK: Habits done today

struct HabitsComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "WatchHabits", provider: SnapshotProvider()) { entry in
            HabitsView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
                .widgetURL(URL(string: "aide://watch/habits"))
        }
        .configurationDisplayName("Habits")
        .description("How many of today's habits are done.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryInline, .accessoryRectangular])
    }
}

struct HabitsView: View {
    @Environment(\.widgetFamily) private var family
    let entry: SnapshotEntry

    private var done: Int { entry.snapshot?.habitsDone ?? 0 }
    private var total: Int { entry.snapshot?.habitsTotal ?? 0 }

    var body: some View {
        switch family {
        case .accessoryInline:
            Text("\(done)/\(total) habits")
        case .accessoryCorner:
            Image(systemName: "checkmark.circle")
                .widgetLabel {
                    Gauge(value: Double(done), in: 0...Double(max(total, 1))) { Text("Habits") }
                }
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 2) {
                Text("Habits").font(.caption2).foregroundStyle(.secondary).widgetAccentable()
                Text("\(done) of \(total) done")
                    .font(.headline)
                Gauge(value: Double(done), in: 0...Double(max(total, 1))) { EmptyView() }
                    .gaugeStyle(.accessoryLinearCapacity)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        default:
            Gauge(value: Double(done), in: 0...Double(max(total, 1))) {
                Image(systemName: "checkmark")
            } currentValueLabel: {
                Text("\(done)/\(total)")
            }
            .gaugeStyle(.accessoryCircularCapacity)
        }
    }
}

// MARK: Talk to Aide

struct TalkEntry: TimelineEntry { let date: Date }

struct TalkProvider: TimelineProvider {
    func placeholder(in context: Context) -> TalkEntry { TalkEntry(date: Date()) }
    func getSnapshot(in context: Context, completion: @escaping (TalkEntry) -> Void) { completion(TalkEntry(date: Date())) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<TalkEntry>) -> Void) {
        completion(Timeline(entries: [TalkEntry(date: Date())], policy: .never))
    }
}

/// Pebble on the watch face: a tap opens Talk to Aide.
struct TalkComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "WatchTalk", provider: TalkProvider()) { _ in
            TalkView()
                .containerBackground(.fill.tertiary, for: .widget)
                .widgetURL(URL(string: "aide://watch/talk"))
        }
        .configurationDisplayName("Talk to Aide")
        .description("Opens Talk to Aide.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryInline])
    }
}

struct TalkView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryInline:
            Label("Talk to Aide", systemImage: "mic")
        case .accessoryCorner:
            Image("Pebble")
                .resizable()
                .scaledToFit()
                .padding(4)
                .widgetLabel("Aide")
        default:
            ZStack {
                AccessoryWidgetBackground()
                Image("Pebble")
                    .resizable()
                    .scaledToFit()
                    .padding(10)
                    .widgetAccentable()
            }
            .accessibilityLabel("Talk to Aide")
        }
    }
}
