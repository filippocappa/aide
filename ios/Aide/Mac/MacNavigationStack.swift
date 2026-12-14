import SwiftUI

/// On the phone a sheet goes away with a swipe down, so many have no Close or Done of their own; on the Mac that
/// leaves only Esc, which nobody sees. In the Mac app `NavigationStack` is this: the same stack, and when it's a
/// sheet's, a close button in its top-left corner (where iOS 26 puts its own). The shared views keep writing
/// `NavigationStack`; `SwiftUI.NavigationStack` is still there by its full name.
///
/// A stack is a sheet's when it sits inside another stack (the sheet carries the environment of the page that opened
/// it), or when `MacRootView` says so for the sheets it opens itself. `isPresented` can't tell: the window's own
/// pages count as presented too.
struct NavigationStack<Root: View>: View {
    private let stack: AnyView
    @Environment(\.macInStack) private var inSheet
    @Environment(\.dismiss) private var dismiss
    @Environment(\.macWindowSize) private var window
    /// A cover card's own stack (`MacCoverLayer`): the close button takes the card off, and ⤢ (fill the window) sits opposite.
    @Environment(\.macCoverRoot) private var coverRoot

    init(@ViewBuilder root: () -> Root) {
        stack = AnyView(SwiftUI.NavigationStack(root: root))
    }

    init(path: Binding<NavigationPath>, @ViewBuilder root: () -> Root) {
        stack = AnyView(SwiftUI.NavigationStack(path: path, root: root))
    }

    init<Data: MutableCollection & RandomAccessCollection & RangeReplaceableCollection>(
        path: Binding<Data>, @ViewBuilder root: () -> Root
    ) where Data.Element: Hashable {
        stack = AnyView(SwiftUI.NavigationStack(path: path, root: root))
    }

    @State private var title: String?
    @State private var hidesClose = false

    var body: some View {
        if inSheet {
            stack
                .environment(\.macInStack, true)
                .environment(\.macInSheet, true)
                .environment(\.macCoverRoot, nil)
                .toggleStyle(.phoneSwitch)
                .formStyle(.grouped)
                .onPreferenceChange(MacSheetTitleKey.self) { title = $0 }
                .onPreferenceChange(MacSheetHidesCloseKey.self) { hidesClose = $0 }
                .safeAreaInset(edge: .top, spacing: 0) {
                    if !hidesClose { closeRow }
                }
                // Phone sheets fill the screen; on the Mac a sheet comes up at its smallest size. Most of the window.
                .frame(minWidth: MacSheetSize.sheet(window).width, maxWidth: .infinity,
                       minHeight: MacSheetSize.sheet(window).height, maxHeight: .infinity)
        } else {
            stack.environment(\.macInStack, true)
        }
    }

    private var closeRow: some View {
        HStack {
            SheetCloseButton { if let coverRoot { coverRoot() } else { dismiss() } }
            Spacer()
            if coverRoot != nil { MacCoverExpandButton() }
        }
        .overlay {
            if let title { Text(title).font(.headline).lineLimit(1).padding(.horizontal, 56) }
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }
}

/// A sheet's title, in the middle of the row with the close button (the Mac shows no navigation title in a sheet).
struct MacSheetTitleKey: PreferenceKey {
    static let defaultValue: String? = nil
    static func reduce(value: inout String?, nextValue: () -> String?) { value = value ?? nextValue() }
}

/// A page in a sheet that has its own way out (a practice exam's Quit, which asks first) hides the close button.
struct MacSheetHidesCloseKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

extension EnvironmentValues {
    @Entry var macInStack = false
    /// In a sheet's stack, where the system's back button sits by the close button and looks right.
    @Entry var macInSheet = false
    /// The main window's size (`MacRootView`); sheets carry it from the page that opened them.
    @Entry var macWindowSize = CGSize(width: 1180, height: 780)
}

/// How big a sheet comes up. macOS opens a sheet at its minimum size (an ideal size is ignored), so the minimum is
/// worked out from the window: a sheet most of it, a cover (slides, a video) nearly all of it. Never bigger than the
/// window less a margin: it can be as narrow as a phone (#89).
enum MacSheetSize {
    static func sheet(_ window: CGSize) -> CGSize {
        fit(CGSize(width: min(max(620, window.width * 0.66), 860), height: max(520, window.height - 120)), in: window)
    }

    static func cover(_ window: CGSize) -> CGSize {
        fit(CGSize(width: max(720, window.width - 100), height: max(540, window.height - 70)), in: window)
    }

    private static func fit(_ size: CGSize, in window: CGSize) -> CGSize {
        CGSize(width: min(size.width, window.width - 16), height: min(size.height, window.height - 40))
    }
}

/// A cover's size, from the window.
struct MacCoverFrame: ViewModifier {
    @Environment(\.macWindowSize) private var window
    /// A cover card's own stack (`MacCoverLayer`): the close button takes the card off, and ⤢ (fill the window) sits opposite.
    @Environment(\.macCoverRoot) private var coverRoot

    func body(content: Content) -> some View {
        content.frame(minWidth: MacSheetSize.cover(window).width, maxWidth: .infinity,
                      minHeight: MacSheetSize.cover(window).height, maxHeight: .infinity)
    }
}

extension View {
    /// For a sheet whose stack isn't inside another: give it the close button.
    func macSheet() -> some View { environment(\.macInStack, true) }

    /// For the sheets `MacRootView` opens itself, outside the page that carries the window's size: the close button
    /// and the size from the window. No frame of their own around it: a sheet takes its outermost minimum, and a
    /// smaller one there left the stack wider than its sheet, cut off on both sides.
    func macSheet(_ window: CGSize) -> some View {
        environment(\.macInStack, true).environment(\.macWindowSize, window)
    }

    /// The title shown next to a sheet's close button.
    func macSheetTitle(_ title: String) -> some View { preference(key: MacSheetTitleKey.self, value: title) }

    /// A page pushed in the window: its own back button on the page, top left, instead of the system's, which the
    /// window toolbar puts up in the sidebar's corner by the traffic lights. In a sheet nothing changes.
    func macPageBack() -> some View { modifier(MacPageBack()) }

    /// No close button on this sheet: the page has its own way out.
    func macSheetHidesClose() -> some View { preference(key: MacSheetHidesCloseKey.self, value: true) }
}

private struct SheetCloseButton: View {
    var action: () -> Void

    var body: some View {
        MacGlassButton(symbol: "xmark", help: "Close (Esc)", action: action)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close")
    }
}

/// A small round glass button: a sheet's close, a page's back, full screen.
struct MacGlassButton: View {
    var symbol: String
    var help: String
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 30, height: 30)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .modifier(CloseBackground())
        .help(help)
    }
}

private struct CloseBackground: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content.glassEffect(.regular.interactive(), in: Circle())
        } else {
            content.background(.regularMaterial, in: Circle())
        }
    }
}

/// A cover card's ⤢: the card fills Aide's window, and back to the card with its border (`MacCoverLayer.swift`).
/// Full screen is the window's green button.
struct MacCoverExpandButton: View {
    @ObservedObject private var stack = MacCoverStack.shared

    var body: some View {
        MacGlassButton(symbol: stack.expanded ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                       help: stack.expanded ? "Back to a card (⇧⌘F)" : "Fill the window (⇧⌘F)") {
            stack.expanded.toggle()
        }
        .keyboardShortcut("f", modifiers: [.shift, .command])
        .accessibilityLabel(stack.expanded ? "Back to a card" : "Fill the window")
    }
}

private struct MacPageBack: ViewModifier {
    @Environment(\.macInSheet) private var inSheet
    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        if inSheet {
            content
        } else {
            content
                .navigationBarBackButtonHidden(true)
                .safeAreaInset(edge: .top, alignment: .leading, spacing: 0) {
                    MacGlassButton(symbol: "chevron.left", help: "Back") { dismiss() }
                        .accessibilityLabel("Back")
                        .padding(.leading, 20)
                        .padding(.top, 2)
                        .padding(.bottom, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        // The page scrolled up under the back button and the title stays out of the way: a blur
                        // from the window's top fading out below the button (the soft scroll edge didn't reach a
                        // pushed page, 2026-11-27).
                        .background {
                            Rectangle()
                                .fill(.regularMaterial)
                                .mask(LinearGradient(stops: [.init(color: .black, location: 0),
                                                             .init(color: .black, location: 0.75),
                                                             .init(color: .clear, location: 1)],
                                                     startPoint: .top, endPoint: .bottom))
                                .padding(.bottom, -14)
                                .ignoresSafeArea(edges: .top)
                                .allowsHitTesting(false)
                        }
                }
        }
    }
}
