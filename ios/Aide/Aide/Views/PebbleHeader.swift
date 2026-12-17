import SwiftUI

/// The top of every tab, on the phone and the Mac (#89) (2026-12-09, after Meta's Muse, whose avatar sits over each of its tabs): ☰ for
/// the sidebar, Aide's Pebble in its round frame with its name under it (a tap opens Aide's sheet, as in the chat),
/// and the tab's own button on the right. Laid out as the chat's header (`ChatView.header`), so switching tabs
/// leaves Pebble where it was.
struct PebbleHeader<Trailing: View>: View {
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var push: PushService
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.openDrawer) private var openDrawer
    let trailing: Trailing
    @State private var showSheet = false
    @State private var openAfter: String?

    private static var pebble: CGFloat { 66 }
    private static var height: CGFloat { 90 }

    /// Not observed here: a reply streaming in any chat redrew every tab's header, its button and all, many times a
    /// second (2026-12-14). `HeaderFace` watches the chat for Pebble alone.
    private var chat: ChatViewModel { env.chat }
    private var aide: Agent { chat.orchestrator }

    var body: some View {
        let _ = PerfLog.body("PebbleHeader")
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
            HeaderFace(configured: settings.isConfigured, size: Self.pebble)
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

/// Pebble and its name in a tab's header: the only part that follows the chat (thinking while a reply comes in any
/// chat), and worked out again only when what it shows changes.
private struct HeaderFace: View {
    @EnvironmentObject private var chat: ChatViewModel
    let configured: Bool
    let size: CGFloat

    var body: some View {
        // At work on a reply in some chat: thinking here too.
        Face(agent: chat.orchestrator, mood: !configured ? "sleeping" : chat.working.isEmpty ? "awake" : "thinking",
             size: size)
            .equatable()
    }

    struct Face: View, Equatable {
        let agent: Agent
        let mood: String
        let size: CGFloat

        var body: some View {
            ZStack(alignment: .top) {
                PebbleFrame(agent: agent, mood: mood, size: size)
                Text(agent.name)
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .glass(in: Capsule())
                    .padding(.top, size - 9) // over the frame's foot, as in the chat
            }
        }
    }
}

extension View {
    /// A tab's root page under the shared header (`PebbleHeader`), its navigation bar hidden; the page shows its own
    /// title under it.
    func pebbleHeader<T: View>(@ViewBuilder trailing: () -> T) -> some View {
        topBar { PebbleHeader(trailing: trailing()) }
            .toolbar(.hidden, for: .navigationBar)
    }

    func pebbleHeader() -> some View { pebbleHeader { EmptyView() } }
}
