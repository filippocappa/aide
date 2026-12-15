import SwiftUI

/// The app's pages, on the phone and the Mac (#89, 2026-12-14). The phone's capsule has five (`phone`): Chat (the
/// home), Today, Goals (objectives and habits), Study and Health, whose switch holds Body, Food and Screen. The Mac's
/// sidebar has room for each on its own row (`mac`). Settings is a page on both, opened from the sidebar's gear.
enum AppTab: String, CaseIterable, Hashable {
    case chat, today, goals, habits, study, health, food, screen, settings

    /// The phone's tabs, in the capsule and the sidebar.
    static let phone: [AppTab] = [.chat, .today, .goals, .study, .health]
    /// The Mac's, in the sidebar and (while it's hidden) the capsule.
    static let mac: [AppTab] = [.chat, .today, .goals, .habits, .study, .health, .food, .screen]

    /// This device's tabs.
    static var shown: [AppTab] {
        #if os(macOS)
        mac
        #else
        phone
        #endif
    }

    var title: String {
        switch self {
        case .chat: "Chat"
        case .today: "Today"
        case .goals: "Goals"
        case .habits: "Habits"
        case .study: "Study"
        case .health: "Health"
        case .food: "Food"
        case .screen: "Screen"
        case .settings: "Settings"
        }
    }

    /// The sidebar's icon (outlined, as Muse lists them).
    var icon: String {
        switch self {
        case .chat: "bubble.left"
        case .today: "sun.max"
        case .goals: "scope"
        case .habits: "checkmark.circle"
        case .study: "book"
        case .health: "heart"
        case .food: "fork.knife"
        case .screen: "hourglass"
        case .settings: "gearshape"
        }
    }

    /// The tab capsule's icon (filled, bold).
    var capsuleIcon: String {
        switch self {
        case .chat: "bubble.left.fill"
        case .today: "sun.max.fill"
        case .goals: "scope"
        case .habits: "checkmark.circle.fill"
        case .study: "book.fill"
        case .health: "heart.fill"
        case .food: "fork.knife"
        case .screen: "hourglass"
        case .settings: "gearshape.fill"
        }
    }

    /// The sidebar's Tabs rows, the one showing filled in; Today carries how many things wait for your OK.
    static func drawerItems(selected: AppTab, waiting: Int, pick: @escaping (AppTab) -> Void) -> [ChatsView.Drawer.Item] {
        shown.map { tab in
            .init(id: tab.title, title: tab.title, icon: tab.icon, selected: tab == selected,
                  badge: tab == .today ? waiting : 0) { pick(tab) }
        }
    }
}

/// The tabs as Muse has them (2026-12-09): one glass capsule of big, bold icons with no labels, the one showing
/// bright on a soft pill, the others dimmed. Today carries how many things wait for your OK. On the Mac it shows
/// while the sidebar is hidden (#89).
struct TabCapsule: View {
    /// The height kept for it at the bottom of each tab.
    static let room: CGFloat = 62

    let tab: AppTab
    let waiting: Int
    let pick: (AppTab) -> Void
    #if os(iOS)
    @State private var scroller = BarScroller()
    #endif

    var body: some View {
        let _ = PerfLog.body("TabCapsule")
        HStack(spacing: 2) {
            ForEach(AppTab.shown, id: \.self) { item in
                let selected = tab == item
                Button { pick(item) } label: {
                    Image(systemName: item.capsuleIcon)
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                        .overlay(alignment: .topTrailing) {
                            if item == .today, waiting > 0 { WaitingBadge(count: waiting).offset(x: 10, y: -8) }
                        }
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background {
                            if selected { Capsule().fill(Color.white.opacity(0.1)) }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(item == .today && waiting > 0 ? "\(item.title), \(waiting) waiting" : item.title)
                .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                #if os(macOS)
                .help(item.title)
                #endif
            }
        }
        .padding(5)
        .glass(in: Capsule())
        #if os(iOS)
        // A swipe that starts on the bar scrolls the page under it; a tap is still a tab (a drag starts at 8 pt).
        .highPriorityGesture(DragGesture(minimumDistance: 8, coordinateSpace: .global)
            .onChanged { scroller.move($0) }
            .onEnded { scroller.end($0) })
        .padding(.horizontal, 22)
        .padding(.bottom, -6)
        .sensoryFeedback(.selection, trigger: tab)
        #else
        .frame(maxWidth: CGFloat(AppTab.shown.count) * 56)
        .padding(.horizontal, 22)
        .padding(.bottom, 10)
        #endif
    }
}

#if os(iOS)
/// The page's scrolling for a swipe that began on the tab bar (2026-12-15: the bar floats over the page's last rows,
/// and a swipe started on it did nothing). The page is the scroll view just above the bar, found once per swipe in
/// UIKit (a List is one too), and moved as the finger moves, then on by the swipe's speed.
@MainActor
final class BarScroller {
    private weak var target: UIScrollView?
    private var startOffset: CGFloat = 0
    /// Points of content per point of finger: -1 for a flipped scroll view (a chat drawn bottom up).
    private var factor: CGFloat = 1
    private var vertical: Bool?

    func move(_ drag: DragGesture.Value) {
        if vertical == nil {
            vertical = abs(drag.translation.height) > abs(drag.translation.width)
            if vertical == true { begin(at: drag.startLocation) }
        }
        guard vertical == true, let target else { return }
        target.contentOffset.y = clamped(startOffset - factor * drag.translation.height, in: target)
    }

    func end(_ drag: DragGesture.Value) {
        defer { vertical = nil; target = nil }
        guard vertical == true, let target else { return }
        let to = clamped(startOffset - factor * drag.predictedEndTranslation.height, in: target)
        UIView.animate(withDuration: 0.45, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            target.contentOffset.y = to
        }
    }

    private func begin(at point: CGPoint) {
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow)
        // Just above the bar (its room is 62 pt): what's there is the page, not the bar.
        var view = window?.hitTest(CGPoint(x: point.x, y: point.y - TabCapsule.room - 8), with: nil)
        while let v = view, !(v is UIScrollView && Self.scrollsUpAndDown(v as! UIScrollView)) { view = v.superview }
        guard let scroll = view as? UIScrollView else { return }
        target = scroll
        startOffset = scroll.contentOffset.y
        let a = scroll.convert(CGPoint(x: 0, y: 0), from: nil), b = scroll.convert(CGPoint(x: 0, y: 1), from: nil)
        factor = b.y - a.y < 0 ? -1 : 1
    }

    private static func scrollsUpAndDown(_ scroll: UIScrollView) -> Bool {
        scroll.isScrollEnabled && scroll.contentSize.height + scroll.adjustedContentInset.top
            + scroll.adjustedContentInset.bottom > scroll.bounds.height + 1
    }

    private func clamped(_ y: CGFloat, in scroll: UIScrollView) -> CGFloat {
        let top = -scroll.adjustedContentInset.top
        let bottom = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height
        return min(max(y, top), max(bottom, top))
    }
}
#endif

/// How many things wait for your OK: a small red count.
struct WaitingBadge: View {
    let count: Int

    var body: some View {
        Text("\(min(count, 99))")
            .font(.caption2.weight(.bold))
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .frame(minWidth: 17, minHeight: 17)
            .background(Color.red, in: Capsule())
    }
}
