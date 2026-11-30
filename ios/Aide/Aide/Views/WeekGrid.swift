import SwiftUI
#if os(macOS)
import AppKit
#endif

/// A week of locks as a grid, Monday to Sunday, midnight to midnight, the way Cold Turkey draws its schedules. Two
/// ways to use it:
/// - painting one lock (`editing`): drag over empty time to add it, drag from inside its blocks to rub it out;
///   a rectangle of days and times at once, snapped to 15 minutes. A click adds an hour on empty time and does
///   nothing on a block; a drag let go outside the grid is dropped. The other locks show faintly behind.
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
    /// The overview's lock under the pointer: drawn brighter, the others dimmed.
    @State private var hovered: Int?
    /// Painting: the quarter hour under the pointer, said in the caption so the 15-minute steps can be aimed.
    @State private var pointed: Cell?
    /// The drag is outside the grid: letting go there drops it.
    @State private var outside = false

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
                        let lit = hovered == layer.id && stroke == nil
                        blocks(layer.pieces, column: column, color: layer.color,
                               opacity: editing != nil ? 0.22 : lit ? 1 : hovered != nil && stroke == nil ? 0.5 : 0.85,
                               title: editing == nil ? layer.title : nil, outlined: lit)
                    }
                    if let editing {
                        blocks(editing.wrappedValue, column: column, color: tint, opacity: 0.85, title: nil)
                    }
                    if !draft.isEmpty {
                        blocks(draft, column: column, color: tint, opacity: 0.85, title: nil, outlined: true)
                    }
                    if let stroke { preview(stroke, column: column).opacity(outside ? 0.35 : 1) }
                    nowLine(column: column)
                }
                .frame(width: geo.size.width, height: header + 24 * hourHeight, alignment: .topLeading)
                .contentShape(Rectangle())
                .gesture(disabled || !interactive ? nil : drag(column: column, origin: origin, size: geo.size))
                .onContinuousHover { phase in hover(phase, column: column) }
                .animation(.easeOut(duration: 0.12), value: hovered)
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
            if editing != nil && hourHeight >= 20 {
                // Half hours, faintly, to aim the 15-minute steps by.
                ForEach(0..<24, id: \.self) { hour in
                    Rectangle()
                        .fill(Theme.line.opacity(0.22))
                        .frame(width: 7 * column, height: 0.5)
                        .offset(x: gutter, y: y(hour * 60 + 30))
                }
            }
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

    private func blocks(_ pieces: [LockWindow], column: CGFloat, color: Color, opacity: Double, title: String?,
                        outlined: Bool = false) -> some View {
        let spans = LockWeek.spans(pieces)
        let rects: [(day: Int, a: Int, b: Int)] = spans.keys.sorted().flatMap { day in
            (spans[day] ?? []).map { (day, $0.0, $0.1) }
        }
        return ForEach(Array(rects.enumerated()), id: \.offset) { _, rect in
            let height = max(y(rect.b) - y(rect.a), 2)
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(color.opacity(opacity))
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

    private func isOutside(_ point: CGPoint, size: CGSize) -> Bool {
        point.x < gutter - 4 || point.x > size.width + 4 || point.y < header - 4 || point.y > header + 24 * hourHeight + 4
    }

    private func drag(column: CGFloat, origin: CGPoint, size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let now = cell(value.location, column: column)
                let away = isOutside(value.location, size: size)
                if away != outside { outside = away }
                // A press on a lock picks it: no new block unless it really moves.
                if stroke == nil, editing == nil, layer(at: cell(value.startLocation, column: column)) != nil,
                   hypot(value.translation.width, value.translation.height) < 8 {
                    return
                }
                if let current = stroke {
                    if current.now != now { stroke = (current.start, now, current.add) }
                } else {
                    let start = cell(value.startLocation, column: column)
                    let add = editing.map { !LockWeek.covers($0.wrappedValue, day: start.day, minute: start.minute) } ?? true
                    stroke = (start, now, add)
                }
            }
            .onEnded { value in
                defer { stroke = nil; outside = false }
                let distance = hypot(value.translation.width, value.translation.height)
                // Let go outside the grid: nothing changes.
                if isOutside(value.location, size: size) { return }
                if editing == nil, distance < 8, let layer = layer(at: cell(value.startLocation, column: column)) {
                    onSelect?(layer.id)
                    return
                }
                guard let stroke else { return }
                let moved = distance > 4
                let (days, from, to) = Self.rect(stroke.start, stroke.now)
                if let editing {
                    // A click on a block leaves it be (rubbing out takes a drag); on empty time it adds an hour.
                    if !moved && !stroke.add { return }
                    let to = moved ? to : min(from + 60, 24 * 60)
                    editing.wrappedValue = LockWeek.paint(editing.wrappedValue, days: days, from: from, to: to,
                                                          add: stroke.add)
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

    /// The overview's lock at a cell (the one drawn on top).
    private func layer(at cell: Cell) -> Layer? {
        layers.last { LockWeek.covers($0.pieces, day: cell.day, minute: cell.minute) }
    }

    private func hover(_ phase: HoverPhase, column: CGFloat) {
        guard interactive else { return }
        if editing != nil {
            var at: Cell?
            if case .active(let point) = phase, point.y >= header, point.x >= gutter { at = cell(point, column: column) }
            if at != pointed { pointed = at }
            return
        }
        var id: Int?
        if case .active(let point) = phase, point.y >= header, point.x >= gutter {
            id = layer(at: cell(point, column: column))?.id
        }
        if id != hovered { hovered = id }
        #if os(macOS)
        (id == nil ? NSCursor.arrow : NSCursor.pointingHand).set()
        #endif
    }

    /// The days and minutes between two cells, both included.
    static func rect(_ a: Cell, _ b: Cell) -> (days: ClosedRange<Int>, from: Int, to: Int) {
        (min(a.day, b.day)...max(a.day, b.day), min(a.minute, b.minute), max(a.minute, b.minute) + step)
    }

    // MARK: Words

    private var caption: String {
        if stroke != nil && outside { return "Let go here to leave it as it was." }
        if let stroke {
            let (days, from, to) = Self.rect(stroke.start, stroke.now)
            let dayText = days.count == 1 ? Self.dayName(days.lowerBound, long: true)
                : "\(Self.dayName(days.lowerBound, long: true))–\(Self.dayName(days.upperBound, long: true))"
            return "\(stroke.add ? "Lock" : "Open") \(dayText) \(LockWeek.hhmm(from))–\(LockWeek.hhmm(to))"
        }
        if disabled { return "On now: it can change once it's over." }
        if let hovered, let layer = layers.first(where: { $0.id == hovered }) {
            return "\(layer.title): click to change it"
        }
        if let editing {
            if let pointed {
                let on = LockWeek.covers(editing.wrappedValue, day: pointed.day, minute: pointed.minute)
                return "\(Self.dayName(pointed.day, long: true)) \(LockWeek.hhmm(pointed.minute)): "
                    + (on ? "drag from here to rub it out" : "click to add an hour, or drag to paint")
            }
            return "Drag to paint when it holds, in 15-minute steps; drag from inside a block to rub it out."
        }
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
    /// A lock as a layer, in its own colour (the one picked for it, else its name's); a one-off where it falls in the
    /// coming seven days.
    init(_ lock: ScreenLock) {
        self.init(id: lock.id, title: lock.title, color: Theme.lockTint(lock.color, title: lock.title),
                  pieces: lock.once ? LockClock.coming(lock) : LockClock.pieces(lock))
    }
}

/// A lock's colour as swatches: its name's (Auto), then the palette. `color` nil is Auto.
struct LockColorSwatches: View {
    @Binding var color: String?
    /// The lock's name, for Auto's colour.
    let title: String
    var size: CGFloat = 22

    var body: some View {
        HStack(spacing: 8) {
            swatch(nil, Theme.tint(for: title.isEmpty ? "lock" : title), help: "Its name's colour")
                .overlay(Text("A").font(.system(size: size * 0.45, weight: .bold)).foregroundStyle(.white))
            ForEach(Theme.lockColors, id: \.hex) { item in
                swatch(item.hex, Theme.hex(item.hex) ?? .gray, help: item.name)
            }
        }
    }

    private func swatch(_ hex: String?, _ fill: Color, help: String) -> some View {
        let picked = color == hex
        return Button {
            color = hex
        } label: {
            Circle().fill(fill)
                .frame(width: size, height: size)
                .padding(3)
                .overlay(Circle().strokeBorder(picked ? fill : .clear, lineWidth: 2))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(picked ? .isSelected : [])
    }
}
