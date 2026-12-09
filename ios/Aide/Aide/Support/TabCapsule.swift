import SwiftUI

/// The phone's own tab bar (2026-12-09, after Meta's Muse: a glass capsule of big, bold icons, no labels) stands in
/// for the system's, which is hidden. Pages that want the whole screen (a pushed chat) hide it with
/// `.tabCapsuleHidden()`, as they hid the system's; the Mac has no such bar, and the modifier does nothing there.
@MainActor
final class TabCapsuleState: ObservableObject {
    /// How many pages on screen asked for it hidden (a push over another keeps the count right).
    @Published private(set) var hiders = 0

    var hidden: Bool { hiders > 0 }

    func hide() { hiders += 1 }
    func show() { hiders = max(0, hiders - 1) }
}

private struct TabCapsuleKey: EnvironmentKey {
    static let defaultValue: TabCapsuleState? = nil
}

private struct TabActiveKey: EnvironmentKey {
    static let defaultValue = true
}

private struct TabRoomKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    /// The room our tab bar takes at the bottom (0 while it's hidden, and on the Mac). The chat keeps its message box
    /// above it; list tabs get it as content margins. (A safe-area inset around the tabs didn't reach the chat.)
    var tabRoom: CGFloat {
        get { self[TabRoomKey.self] }
        set { self[TabRoomKey.self] = newValue }
    }

    /// False while this tab is kept out of sight; it turns true when the tab is shown again (to reload).
    var tabActive: Bool {
        get { self[TabActiveKey.self] }
        set { self[TabActiveKey.self] = newValue }
    }

    var tabCapsule: TabCapsuleState? {
        get { self[TabCapsuleKey.self] }
        set { self[TabCapsuleKey.self] = newValue }
    }
}

private struct TabCapsuleHidden: ViewModifier {
    let hidden: Bool
    @Environment(\.tabCapsule) private var bar
    @State private var counted = false

    func body(content: Content) -> some View {
        content
            #if os(iOS)
            .toolbar(hidden ? .hidden : .automatic, for: .tabBar)
            #endif
            .onAppear { set(hidden) }
            .onDisappear { set(false) }
            .onChange(of: hidden) { _, now in set(now) }
    }

    private func set(_ hide: Bool) {
        guard let bar, hide != counted else { return }
        counted = hide
        if hide { bar.hide() } else { bar.show() }
    }
}

extension View {
    /// This page has the whole screen: no tab bar under it.
    func tabCapsuleHidden(_ hidden: Bool = true) -> some View {
        modifier(TabCapsuleHidden(hidden: hidden))
    }
}
