import SwiftUI

/// The app's five places (2026-12-09, after Meta's Muse), on the phone and the Mac alike (#89): Chat is the home,
/// Goals holds objectives and habits, You holds Health with Body and Food, Screen and Settings.
enum AppTab: String, CaseIterable, Hashable {
    case chat, today, goals, study, you

    var title: String {
        switch self {
        case .chat: "Chat"
        case .today: "Today"
        case .goals: "Goals"
        case .study: "Study"
        case .you: "You"
        }
    }

    /// The sidebar's icon (outlined, as Muse lists them).
    var icon: String {
        switch self {
        case .chat: "bubble.left"
        case .today: "sun.max"
        case .goals: "scope"
        case .study: "book"
        case .you: "person.crop.circle"
        }
    }

    /// The tab capsule's icon (filled, bold).
    var capsuleIcon: String {
        switch self {
        case .chat: "bubble.left.fill"
        case .today: "sun.max.fill"
        case .goals: "scope"
        case .study: "book.fill"
        case .you: "person.crop.circle.fill"
        }
    }

    /// The sidebar's Tabs rows, the one showing filled in; Today carries how many things wait for your OK.
    static func drawerItems(selected: AppTab, waiting: Int, pick: @escaping (AppTab) -> Void) -> [ChatsView.Drawer.Item] {
        allCases.map { tab in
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

    var body: some View {
        HStack(spacing: 2) {
            ForEach(AppTab.allCases, id: \.self) { item in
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
        .padding(.horizontal, 22)
        .padding(.bottom, -6)
        .sensoryFeedback(.selection, trigger: tab)
        #else
        .frame(maxWidth: 380)
        .padding(.horizontal, 22)
        .padding(.bottom, 10)
        #endif
    }
}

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
