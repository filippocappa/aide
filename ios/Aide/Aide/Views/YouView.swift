import SwiftUI

/// The You tab (2026-12-09, after Meta's Muse: five tabs, not seven): Health (Body and Food), Screen and Settings,
/// one at a time under a row of chips. The pages are the tabs they used to be, unchanged.
struct YouView: View {
    @Binding var part: YouPart

    var body: some View {
        Group {
            switch part {
            case .health: HealthView()
            #if os(iOS)
            case .screen: ScreenTab()
            #else
            case .screen: MacScreenPage() // this Mac's own time, Lock now and the Locks page
            #endif
            case .settings: SettingsView()
            }
        }
        // Each page puts the chips where its large title was (`TopBlock`'s `titleView`, `YouTop`).
        .environment(\.youChips, AnyView(chips))
    }

    private var chips: some View {
        HStack(spacing: 8) {
            ForEach(YouPart.allCases, id: \.self) { p in
                Button {
                    withAnimation(.snappy) { part = p }
                } label: {
                    Label(p.title, systemImage: p.icon)
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .frame(height: 34)
                        .foregroundStyle(part == p ? Theme.background : .primary)
                        .background(part == p ? AnyShapeStyle(Color.primary) : AnyShapeStyle(Theme.row), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(part == p ? .isSelected : [])
            }
        }
    }
}

/// Settings' root in the You tab: the chips on top in place of the navigation bar.
struct YouTop: ViewModifier {
    let chips: AnyView?

    func body(content: Content) -> some View {
        if let chips {
            content
                .topBar {
                    chips.frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 8)
                }
                .pebbleHeader()
        } else {
            content
        }
    }
}

enum YouPart: String, CaseIterable {
    case health, screen, settings

    var title: String {
        switch self {
        case .health: "Health"
        case .screen: "Screen"
        case .settings: "Settings"
        }
    }

    var icon: String {
        switch self {
        case .health: "heart"
        case .screen: "hourglass"
        case .settings: "gearshape"
        }
    }
}

/// The You tab's chips, for the page under them to show in place of its large title (nil elsewhere).
private struct YouChipsKey: EnvironmentKey {
    static let defaultValue: AnyView? = nil
}

extension EnvironmentValues {
    var youChips: AnyView? {
        get { self[YouChipsKey.self] }
        set { self[YouChipsKey.self] = newValue }
    }
}
