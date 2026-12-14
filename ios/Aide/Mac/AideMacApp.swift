import SwiftUI

/// The Mac app: the phone's screens in one window with a sidebar. It talks to the same server with its own
/// URL and token (Settings), kept in this Mac's keychain.
@main
struct AideMacApp: App {
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("menuBarItem") private var menuBarItem = true
    private var env: AppEnvironment { .shared }

    init() { MacSandboxMove.run() }

    var body: some Scene {
        // One window: the chats, the sidebar and what's on screen are one `AppEnvironment`, which a second window
        // would share and fight over. Closing it leaves Aide in the menu bar.
        Window("Aide", id: MacWindow.main) {
            MacRootView()
                .withAideEnvironment(env)
                .background(MacWindowOpener())
                .frame(minWidth: 390, minHeight: 560)
                .task { await env.refreshAll() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active { Task { await env.refreshAll() } }
                }
                .onOpenURL { url in env.push.route = PushRoute(url: url) }
        }
        .defaultSize(width: 1180, height: 780)
        .commands { MacCommands() }

        MenuBarExtra(isInserted: $menuBarItem) {
            MacMenuBarPanel().withAideEnvironment(env).background(MacWindowOpener())
        } label: {
            Image(nsImage: MacMenuBarIcon.image).accessibilityLabel("Aide")
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .withAideEnvironment(env)
                .frame(width: 560, height: 640)
        }
    }
}

extension View {
    /// The objects every shared view reads from the environment, as the phone's `AideApp` hands them over.
    func withAideEnvironment(_ env: AppEnvironment) -> some View {
        environmentObject(env)
            .environmentObject(env.settings)
            .environmentObject(env.sync)
            .environmentObject(env.chat)
            .environmentObject(env.digest)
            .environmentObject(env.voice)
            .environmentObject(env.dictation)
            .environmentObject(env.push)
            .environmentObject(env.health)
            .environmentObject(env.location)
            .environmentObject(env.screenTime)
            // The phone's grouped forms, not the Mac's two-column ones.
            .formStyle(.grouped)
            // The phone's switches, not the Mac's checkboxes.
            .toggleStyle(.phoneSwitch)
            .tint(Theme.accent)
    }
}

enum MacWindow {
    static let main = "main"
    /// SwiftUI's way to open the window, kept by `MacWindowOpener` for AppKit code (Peek) that has no environment.
    @MainActor static var openAction: OpenWindowAction?

    /// Brings Aide's window forward, opening it again if it was closed.
    @MainActor static func show() {
        if let openAction {
            openAction(id: main)
        } else {
            NSApp.windows.first { $0.identifier?.rawValue.hasPrefix(main) == true }?.makeKeyAndOrderFront(nil)
        }
        NSApplication.shared.activate()
    }

    @MainActor static func newChat() {
        let env = AppEnvironment.shared
        MacNavigation.shared.go(.chat)
        Task { await env.chat.newChat(with: env.chat.orchestrator) }
    }
}

/// Keeps the scene's `openWindow` for `MacWindow.show()`.
private struct MacWindowOpener: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View { Color.clear.onAppear { MacWindow.openAction = openWindow } }
}

/// Pebble's small cut (`brand/logo/pebble-small.svg`: heavier eyes, for 16–32 px), a template image so it takes the
/// menu bar's colour. The SVG's Pebble fills only x 24–232, y 39.6–216.4 of its 256 box, so the image is cropped to
/// the Pebble itself, 15 pt tall like the menu bar's own symbols.
enum MacMenuBarIcon {
    static let image: NSImage = {
        let height: CGFloat = 15
        let scale = height / 176.8                      // points per SVG unit
        let size = NSSize(width: (208 * scale).rounded(.up), height: height)
        let image = NSImage(size: size, flipped: false) { rect in
            let side = 256 * scale
            let box = NSRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
            NSImage(named: "MenuBarPebble")?.draw(in: box)
            return true
        }
        image.isTemplate = true
        return image
    }()
}

/// The menu bar: a new chat with Aide, the sidebar (⌃⌘S), and the five tabs on ⌘1…⌘5. While a card covers the window (a
/// lesson, the Study page, a practice exam) the sections and a new chat are off: they'd change the page under it.
struct MacCommands: Commands {
    @ObservedObject private var covers = MacCoverStack.shared
    @AppStorage("menuBarItem") private var menuBarItem = true
    @ObservedObject private var nav = MacNavigation.shared

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Chat with Aide") { MacWindow.newChat() }
                .keyboardShortcut("n")
                .disabled(!covers.entries.isEmpty)
        }
        CommandGroup(before: .toolbar) {
            Button(nav.sidebarShown && nav.wide || nav.sidebarOver ? "Hide Sidebar" : "Show Sidebar") { nav.toggleSidebar() }
                .keyboardShortcut("s", modifiers: [.control, .command])
            Divider()
        }
        CommandGroup(after: .appSettings) {
            Toggle("Show in Menu Bar", isOn: $menuBarItem)
        }
        CommandMenu("Go") {
            ForEach(Array(AppTab.allCases.enumerated()), id: \.element) { index, tab in
                Button(tab.title) { nav.show(tab) }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
                    .disabled(!covers.entries.isEmpty)
            }
            Divider()
            Button("Refresh") { Task { await AppEnvironment.shared.refreshAll() } }
                .keyboardShortcut("r")
        }
    }
}

/// The Mac app left the App Sandbox on 2026-11-01 (Screen Time quits the apps a lock covers). Its few settings (the
/// section, the sidebar, the menu bar item) were in the container's defaults: copied over once. The keychain items
/// are the same either way.
enum MacSandboxMove {
    static func run() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "movedFromSandbox"), let id = Bundle.main.bundleIdentifier else { return }
        let old = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Containers/\(id)/Data/Library/Preferences/\(id).plist")
        if let values = NSDictionary(contentsOf: old) as? [String: Any] {
            for (key, value) in values where defaults.object(forKey: key) == nil { defaults.set(value, forKey: key) }
        }
        defaults.set(true, forKey: "movedFromSandbox")
    }
}
