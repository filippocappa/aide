import SwiftUI

/// The app's pages, the same five on the phone and the Mac (#94, 2026-12-20): Chat (the home), Today (Day · Week,
/// the goals in Week), Study, Health (Body · Food) and Screen. The phone has them in its capsule, the Mac in its
/// sidebar (and the capsule while that's hidden). Settings is a page on both, opened from the sidebar's gear.
/// Goals, Habits and Food were pages of their own before: they're places now, opened as their tab with the half
/// they're in (`tab`, `choose()`), for the links, the Mac's menu bar panel and Peek.
enum AppTab: String, CaseIterable, Hashable {
    case chat, today, goals, habits, study, health, food, screen, settings

    /// The phone's tabs, in the capsule and the sidebar.
    static let phone: [AppTab] = [.chat, .today, .study, .health, .screen]
    /// The Mac's, in the sidebar and (while it's hidden) the capsule: the same.
    static let mac: [AppTab] = phone

    /// This device's tabs.
    static var shown: [AppTab] {
        #if os(macOS)
        mac
        #else
        phone
        #endif
    }

    /// The tab a place is on: Goals on Today (Week), Habits on Today (Day), Food on Health.
    var tab: AppTab {
        switch self {
        case .goals, .habits: .today
        case .food: .health
        default: self
        }
    }

    /// Turns its tab to the half it's in (the tabs keep theirs in the defaults).
    func choose() {
        let defaults = UserDefaults.standard
        switch self {
        case .goals: defaults.set(TodayHalf.week.rawValue, forKey: "todayHalf")
        case .habits: defaults.set(TodayHalf.day.rawValue, forKey: "todayHalf")
        case .food: defaults.set(HealthHalf.food.rawValue, forKey: "healthHalf")
        case .health: defaults.set(HealthHalf.body.rawValue, forKey: "healthHalf")
        default: break
        }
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
/// while the sidebar is hidden (#89). The phone has it only before iOS 26: from then on it's the system's own bar
/// (`ContentView.systemTabs`, #92).
///
/// Press and slide along it as along the system's Liquid Glass bar (#92): the pill grows into a lens that follows the
/// finger (or the pointer), a tick at each tab it passes, and the tab under it opens on release; a tap is a tap. On the
/// phone a swipe up or down that starts on it scrolls the page under it instead (`BarScroller`).
struct TabCapsule: View {
    /// The height kept for it at the bottom of each tab.
    static let room: CGFloat = 62

    let tab: AppTab
    let waiting: Int
    let pick: (AppTab) -> Void
    #if os(iOS)
    @State private var scroller = BarScroller()
    #endif
    /// The bar on the screen, to place the lens and read where the finger is.
    @State private var frame: CGRect = .zero
    /// Where the finger is along the bar while it slides (or presses), else nil: the lens sits on the tab showing.
    @State private var finger: CGFloat?
    @State private var swipe: Swipe?
    @GestureState private var held = false

    private enum Swipe { case undecided, sliding, scrolling }

    private static let inset: CGFloat = 5
    private static let spacing: CGFloat = 2
    private var tabs: [AppTab] { AppTab.shown }
    private var slot: CGFloat {
        max(0, (frame.width - 2 * Self.inset - Self.spacing * CGFloat(tabs.count - 1)) / CGFloat(tabs.count))
    }
    private func center(_ i: Int) -> CGFloat { Self.inset + CGFloat(i) * (slot + Self.spacing) + slot / 2 }
    private func index(at x: CGFloat) -> Int {
        guard slot > 0 else { return 0 }
        return min(max(Int((x - Self.inset) / (slot + Self.spacing)), 0), tabs.count - 1)
    }
    private var selected: Int { tabs.firstIndex(of: tab) ?? 0 }
    private var pressed: Bool { held && finger != nil }
    /// The tab under the lens: the finger's while pressed, else the one showing.
    private var under: Int { pressed ? index(at: finger ?? 0) : selected }

    var body: some View {
        let _ = PerfLog.body("TabCapsule")
        HStack(spacing: Self.spacing) {
            ForEach(Array(tabs.enumerated()), id: \.element) { i, item in
                Image(systemName: item.capsuleIcon)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(i == under ? Color.primary : Color.secondary)
                    .scaleEffect(pressed && i == under ? 1.18 : 1)
                    .overlay(alignment: .topTrailing) {
                        if item == .today, waiting > 0 { WaitingBadge(count: waiting).offset(x: 10, y: -8) }
                    }
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .contentShape(Capsule())
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(item == .today && waiting > 0 ? "\(item.title), \(waiting) waiting" : item.title)
                    .accessibilityAddTraits(tab == item ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction { pick(item) }
                    #if os(macOS)
                    .help(item.title)
                    #endif
            }
        }
        .padding(Self.inset)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
        .background(alignment: .leading) { lens }
        .animation(.spring(response: 0.28, dampingFraction: 0.72), value: pressed)
        .animation(.interactiveSpring(response: 0.22, dampingFraction: 0.86), value: finger)
        .animation(.spring(response: 0.32, dampingFraction: 0.8), value: tab)
        .glass(in: Capsule())
        .contentShape(Capsule())
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($held) { _, held, _ in held = true }
            .onChanged(moved)
            .onEnded(ended))
        .onChange(of: held) { _, now in
            if !now, swipe != nil { swipe = nil; finger = nil } // cancelled, not ended: no tab picked
        }
        #if os(iOS)
        .padding(.horizontal, 22)
        .padding(.bottom, -6)
        .sensoryFeedback(.selection, trigger: under)
        #else
        .frame(maxWidth: CGFloat(AppTab.shown.count) * 56)
        .padding(.horizontal, 22)
        .padding(.bottom, 10)
        #endif
    }

    /// The pill on the tab showing; pressed, a bigger glass lens under the finger.
    private var lens: some View {
        let width = pressed ? slot * 1.3 : slot
        let x = pressed ? min(max(finger ?? 0, center(0)), center(tabs.count - 1)) : center(selected)
        return Capsule()
            .fill(Color.white.opacity(pressed ? 0.14 : 0.1))
            .modifier(LensGlass(on: pressed))
            .frame(width: width, height: pressed ? 62 : 50)
            .offset(x: x - width / 2)
            .opacity(slot > 0 ? 1 : 0)
            .allowsHitTesting(false)
    }

    private func moved(_ drag: DragGesture.Value) {
        let x = drag.location.x - frame.minX
        switch swipe {
        case nil:
            swipe = .undecided
            finger = x
        case .undecided:
            let dx = drag.translation.width, dy = drag.translation.height
            guard dx * dx + dy * dy > 64 else { finger = x; return }
            #if os(iOS)
            if abs(dy) > abs(dx) {
                swipe = .scrolling
                finger = nil
                scroller.move(drag)
                return
            }
            #endif
            swipe = .sliding
            finger = x
        case .sliding:
            finger = x
        case .scrolling:
            #if os(iOS)
            scroller.move(drag)
            #endif
        }
    }

    private func ended(_ drag: DragGesture.Value) {
        defer { swipe = nil; finger = nil }
        if swipe == .scrolling {
            #if os(iOS)
            scroller.end(drag)
            #endif
            return
        }
        pick(tabs[index(at: drag.location.x - frame.minX)])
    }
}

/// The lens's glass while it's pressed, where the system has Liquid Glass.
private struct LensGlass: ViewModifier {
    let on: Bool

    func body(content: Content) -> some View {
        if on, #available(iOS 26, macOS 26, *) {
            content.glassEffect(.clear.interactive(), in: Capsule())
        } else {
            content.shadow(color: .black.opacity(on ? 0.18 : 0), radius: 6, y: 2)
        }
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
