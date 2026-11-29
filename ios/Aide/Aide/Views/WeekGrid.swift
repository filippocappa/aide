import SwiftUI

/// A week of locks as a grid, Monday to Sunday, midnight to midnight, the way Cold Turkey draws its schedules. Two
/// ways to use it:
/// - painting one lock (`editing`): drag over empty time to add it, drag from inside its blocks to rub it out;
///   a rectangle of days and times at once, snapped to 15 minutes. The other locks show faintly behind.
/// - the overview (`editing` nil): every lock in its colour; a tap on a block calls `onSelect`, a drag over empty
///   time draws a new lock (`onDraw`).
struct WeekGrid: View {
    struct Layer: Identifiable {
        let id: Int
        let title: String
        let color: Color
        let pieces: [LockWindow]
    }

    var layers: [Layer] = []
    var editing: Binding<[LockWindow]>? = nil
    var tint: Color = Theme.accent
    var hourHeight: CGFloat = 20
    /// A painted lock that's on now: shown, not changed.
    var disabled = false
    /// Drawn only (a preview that opens a page): no gestures, no caption.
    var interactive = true
    var onDraw: (([LockWindow]) -> Void)? = nil
    /// The same, with where the drawn block is in the grid (for a popover pointing at it); a click on empty time
    /// draws an hour from there.
    var onDrawAt: (([LockWindow], CGRect) -> Void)? = nil
    var onSelect: ((Int) -> Void)? = nil
    /// A lock being made (the overview's popover): drawn over the others, outlined.
    var draft: [LockWindow] = []

    /// The drag going on: where it started and where it is (day 1–7, minute snapped down to 15).
    @State private var stroke: (start: Cell, now: Cell, add: Bool)?

    struct Cell: Equatable {
        var day: Int
        var minute: Int
    }

    private static let space = "weekGrid"
    private let gutter: CGFloat = 30
    private let header: CGFloat = 20
    private static let step = 15

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if interactive {
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            GeometryReader { geo in
                let column = max((geo.size.width - gutter) / 7, 1)
                let origin = geo.frame(in: .named(Self.space)).origin
                ZStack(alignment: .topLeading) {
                    lines(column: column)
                    ForEach(layers) { layer in
                        blocks(layer.pieces, column: column, color: layer.color,
                               faded: editing != nil, title: editing == nil ? layer.title : nil)
                    }
                    if let editing {
                        blocks(editing.wrappedValue, column: column, color: tint, faded: false, title: nil)
                    }
                    if !draft.isEmpty {
                        blocks(draft, column: column, color: tint, faded: false, title: nil, outlined: true)
                    }
                    if let stroke { preview(stroke, column: column) }
                    nowLine(column: column)
                }
                .frame(width: geo.size.width, height: header + 24 * hourHeight, alignment: .topLeading)
                .contentShape(Rectangle())
                .gesture(disabled || !interactive ? nil : drag(column: column, origin: origin))
            }
            .frame(height: header + 24 * hourHeight)
        }
        .coordinateSpace(name: Self.space)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    // MARK: Drawing

    private func y(_ minute: Int) -> CGFloat { header + CGFloat(minute) / 60 * hourHeight }

    private func lines(column: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(1...7, id: \.self) { day in dayHeader(day, column: column) }
            ForEach(0...24, id: \.self) { hour in hourLine(hour, width: 7 * column) }
            ForEach(0...7, id: \.self) { day in
                Rectangle()
                    .fill(Theme.line)
                    .frame(width: 0.5, height: 24 * hourHeight)
                    .offset(x: gutter + CGFloat(day) * column, y: header)
            }
        }
    }

    private func dayHeader(_ day: Int, column: CGFloat) -> some View {
        let today = isToday(day)
        return Text(Self.dayName(day))
            .font(.caption2.weight(today ? .bold : .regular))
            .foregroundStyle(today ? Color.primary : Color.secondary)
            .frame(width: column, height: header)
            .offset(x: gutter + CGFloat(day - 1) * column)
    }

    @ViewBuilder
    private func hourLine(_ hour: Int, width: CGFloat) -> some View {
        let major = hour % 6 == 0
        Rectangle()
            .fill(Theme.line.opacity(major ? 1 : 0.5))
            .frame(width: width, height: major ? 1 : 0.5)
            .offset(x: gutter, y: y(hour * 60))
        if hour % 3 == 0 && hour < 24 {
            Text(String(format: "%02d", hour))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: gutter - 6, alignment: .trailing)
                .offset(y: y(hour * 60) - 6)
        }
    }

    private func blocks(_ pieces: [LockWindow], column: CGFloat, color: Color, faded: Bool, title: String?,
                        outlined: Bool = false) -> some View {
        let spans = LockWeek.spans(pieces)
        let rects: [(day: Int, a: Int, b: Int)] = spans.keys.sorted().flatMap { day in
            (spans[day] ?? []).map { (day, $0.0, $0.1) }
        }
        return ForEach(Array(rects.enumerated()), id: \.offset) { _, rect in
            let height = max(y(rect.b) - y(rect.a), 2)
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(color.opacity(faded ? 0.22 : 0.85))
                .overlay {
                    if outlined {
                        RoundedRectangle(cornerRadius: 3, style: .continuous).strokeBorder(.white.opacity(0.9), lineWidth: 1.5)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if let title, height >= 26 {
                        Text(title)
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .padding(3)
                    }
                }
                .frame(width: column - 3, height: height)
                .offset(x: gutter + CGFloat(rect.day - 1) * column + 1.5, y: y(rect.a))
                .allowsHitTesting(false)
        }
    }

    private func preview(_ stroke: (start: Cell, now: Cell, add: Bool), column: CGFloat) -> some View {
        let (days, from, to) = Self.rect(stroke.start, stroke.now)
        return RoundedRectangle(cornerRadius: 3, style: .continuous)
            .strokeBorder(stroke.add ? tint : Color.red, style: StrokeStyle(lineWidth: 1.5, dash: stroke.add ? [] : [4, 3]))
            .background(RoundedRectangle(cornerRadius: 3).fill((stroke.add ? tint : Color.red).opacity(0.18)))
            .frame(width: CGFloat(days.count) * column - 3, height: y(to) - y(from))
            .offset(x: gutter + CGFloat(days.lowerBound - 1) * column + 1.5, y: y(from))
            .allowsHitTesting(false)
    }

    private func nowLine(column: CGFloat) -> some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let (day, minute) = Self.weekPlace(context.date)
            Rectangle()
                .fill(Color.red)
                .frame(width: column, height: 1.5)
                .offset(x: gutter + CGFloat(day - 1) * column, y: y(minute))
                .allowsHitTesting(false)
        }
    }

    // MARK: Dragging

    private func cell(_ point: CGPoint, column: CGFloat) -> Cell {
        let day = min(max(Int((point.x - gutter) / column) + 1, 1), 7)
        let raw = Int((point.y - header) / hourHeight * 60)
        let minute = min(max(raw / Self.step * Self.step, 0), 24 * 60 - Self.step)
        return Cell(day: day, minute: minute)
    }

    private func drag(column: CGFloat, origin: CGPoint) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let now = cell(value.location, column: column)
                if let current = stroke {
                    if current.now != now { stroke = (current.start, now, current.add) }
                } else {
                    let start = cell(value.startLocation, column: column)
                    let add = editing.map { !LockWeek.covers($0.wrappedValue, day: start.day, minute: start.minute) } ?? true
                    stroke = (start, now, add)
                }
            }
            .onEnded { value in
                defer { stroke = nil }
                guard let stroke else { return }
                let moved = hypot(value.translation.width, value.translation.height) > 4
                let (days, from, to) = Self.rect(stroke.start, stroke.now)
                if let editing {
                    editing.wrappedValue = LockWeek.paint(editing.wrappedValue, days: days, from: from, to: to,
                                                          add: stroke.add)
                } else if !moved, let layer = layers.last(where: {
                    LockWeek.covers($0.pieces, day: stroke.start.day, minute: stroke.start.minute)
                }) {
                    onSelect?(layer.id)
                } else if moved || onDrawAt != nil {
                    // A click draws an hour from there (to midnight at most).
                    let to = moved ? to : min(from + 60, 24 * 60)
                    let windows = LockWeek.paint([], days: days, from: from, to: to, add: true)
                    onDraw?(windows)
                    onDrawAt?(windows, CGRect(x: origin.x + gutter + CGFloat(days.lowerBound - 1) * column,
                                              y: origin.y + y(from), width: CGFloat(days.count) * column,
                                              height: y(to) - y(from)))
                }
            }
    }

    /// The days and minutes between two cells, both included.
    static func rect(_ a: Cell, _ b: Cell) -> (days: ClosedRange<Int>, from: Int, to: Int) {
        (min(a.day, b.day)...max(a.day, b.day), min(a.minute, b.minute), max(a.minute, b.minute) + step)
    }

    // MARK: Words

    private var caption: String {
        if let stroke {
            let (days, from, to) = Self.rect(stroke.start, stroke.now)
            let dayText = days.count == 1 ? Self.dayName(days.lowerBound, long: true)
                : "\(Self.dayName(days.lowerBound, long: true))–\(Self.dayName(days.upperBound, long: true))"
            return "\(stroke.add ? "Lock" : "Open") \(dayText) \(LockWeek.hhmm(from))–\(LockWeek.hhmm(to))"
        }
        if disabled { return "On now: it can change once it's over." }
        if editing != nil { return "Drag to paint when it holds; start on a block to rub it out." }
        if onDrawAt != nil {
            return layers.isEmpty ? "Click or drag on the week to add a lock."
                : "Click a lock to change it; click or drag on empty time to add one."
        }
        return layers.isEmpty ? "Drag on the week to draw a lock." : "Tap a lock to change it, or drag on the week to draw a new one."
    }

    private var accessibilitySummary: String {
        if let editing { return "Week: " + Self.text(editing.wrappedValue) }
        return layers.map { "\($0.title): \(Self.text($0.pieces))" }.joined(separator: ". ")
    }

    /// "Mon 09:00–12:00, Tue 14:00–18:00", for reading out.
    static func text(_ pieces: [LockWindow]) -> String {
        pieces.isEmpty ? "nothing painted" : pieces.map { "\(dayName($0.day, long: true)) \($0.start)–\($0.end)" }.joined(separator: ", ")
    }

    static func dayName(_ day: Int, long: Bool = false) -> String {
        let symbols = long ? Calendar.current.shortWeekdaySymbols : Calendar.current.veryShortWeekdaySymbols
        return symbols[day % 7] // symbols start on Sunday; ISO 7 is Sunday
    }

    private func isToday(_ day: Int) -> Bool { Self.weekPlace(Date()).day == day }

    /// Where a moment falls on the week: ISO day and minutes after midnight.
    static func weekPlace(_ date: Date) -> (day: Int, minute: Int) {
        let calendar = Calendar.current
        let parts = calendar.dateComponents([.weekday, .hour, .minute], from: date)
        return (((parts.weekday ?? 2) + 5) % 7 + 1, (parts.hour ?? 0) * 60 + (parts.minute ?? 0))
    }
}

extension WeekGrid.Layer {
    /// A lock as a layer, in its own colour (the same one everywhere for its name).
    init(_ lock: ScreenLock) {
        self.init(id: lock.id, title: lock.title, color: Theme.tint(for: lock.title), pieces: LockClock.pieces(lock))
    }
}
