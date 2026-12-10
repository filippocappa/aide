import SwiftUI

#if os(iOS)
/// The top of every tab on the phone (2026-12-09, after Meta's Muse, whose avatar sits over each of its tabs): ☰ for
/// the sidebar, Aide's Pebble in its round frame with its name under it (a tap opens Aide's sheet, as in the chat),
/// and the tab's own button on the right. Laid out as the chat's header (`ChatView.header`), so switching tabs
/// leaves Pebble where it was.
struct PebbleHeader<Trailing: View>: View {
    @EnvironmentObject private var chat: ChatViewModel
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var push: PushService
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.openDrawer) private var openDrawer
    let trailing: Trailing
    @State private var showSheet = false
    @State private var openAfter: String?

    private static var pebble: CGFloat { 66 }
    private static var height: CGFloat { 90 }

    private var aide: Agent { chat.orchestrator }

    var body: some View {
        ZStack(alignment: .top) {
            HStack(spacing: 8) {
                Button { openDrawer?() } label: { HeaderIcon(name: "line.3.horizontal") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Chats")
                    .disabled(!settings.isConfigured)
                Spacer()
                trailing
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
            // Pebble takes a tap itself (a poke, it bounces), so the sheet opens alongside it, as in the chat.
            ZStack(alignment: .top) {
                PebbleFrame(agent: aide, mood: !settings.isConfigured ? "sleeping" : chat.working.isEmpty ? "awake" : "thinking",
                            size: Self.pebble) // at work on a reply in some chat: thinking here too
                Text(aide.name)
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .glass(in: Capsule())
                    .padding(.top, Self.pebble - 9) // over the frame's foot, as in the chat
            }
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture().onEnded { if settings.isConfigured { showSheet = true } })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(aide.name)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { if settings.isConfigured { showSheet = true } }
        }
        .frame(maxWidth: .infinity)
        .frame(height: Self.height, alignment: .top)
        .sheet(isPresented: $showSheet, onDismiss: afterSheet) {
            AgentSheet(agent: aide) { id in openAfter = id; showSheet = false }
        }
    }

    /// A line tapped in the sheet: its chat, on the Chat tab.
    private func afterSheet() {
        guard let id = openAfter else { return }
        openAfter = nil
        push.route = .chats
        switch id {
        case "main": Task { await chat.talk(to: chat.orchestrator) }
        default: Task { await chat.open(id: id) }
        }
    }
}
#endif

extension View {
    /// A tab's root page under the shared header (`PebbleHeader`), its navigation bar hidden; the page shows its own
    /// title under it. Nothing on the Mac, whose sections keep their window's bar.
    @ViewBuilder func pebbleHeader<T: View>(@ViewBuilder trailing: () -> T) -> some View {
        #if os(iOS)
        topBar { PebbleHeader(trailing: trailing()) }
            .toolbar(.hidden, for: .navigationBar)
        #else
        self
        #endif
    }

    func pebbleHeader() -> some View { pebbleHeader { EmptyView() } }
}
