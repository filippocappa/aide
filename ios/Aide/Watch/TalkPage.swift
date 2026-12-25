import SwiftUI

/// Talk to Aide: Aide's home chat, its last few messages, and the field that opens the Watch's own input (dictation
/// first). The reply shows as it's written, and is read aloud when AirPods are in.
struct TalkPage: View {
    @EnvironmentObject private var store: WatchStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var draft = ""

    var body: some View {
        ScrollViewReader { scroller in
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(store.messages) { line in
                        Bubble(text: line.text, mine: line.mine)
                        if !line.pending.isEmpty {
                            PendingCard(line: line)
                        }
                    }
                    if let writing = store.writing {
                        Bubble(text: writing.isEmpty ? "…" : writing, mine: false)
                            .overlay(alignment: .topTrailing) { if writing.isEmpty { ProgressView().scaleEffect(0.6) } }
                    }
                    if let error = store.talkError {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    TextField("Talk to Aide", text: $draft)
                        .disabled(store.isWriting)
                        .onSubmit(send)
                        .id("field")
                }
            }
            .onChange(of: store.messages) { _, _ in scroller.scrollTo("field", anchor: .bottom) }
            .onAppear { scroller.scrollTo("field", anchor: .bottom) }
        }
        .navigationTitle("Aide")
        .task { await store.loadChat() }
        // The Watch raised again on this page: something may have been confirmed on the phone meanwhile.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await store.loadChat() } }
        }
    }

    private func send() {
        let text = draft
        draft = ""
        Task {
            if let reply = await store.send(text) { Speaker.say(reply) }
        }
    }
}

private struct Bubble: View {
    let text: String
    let mine: Bool

    var body: some View {
        Text(Self.markdown(text))
            .font(.footnote)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(mine ? Color.accentColor.opacity(0.25) : Color.white.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
    }

    /// Bold, italics and links as written; the lines kept.
    private static func markdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

/// What a reply queued (an email to send, an event to move): Confirm here is the user's own tap, as on the phone.
private struct PendingCard: View {
    @EnvironmentObject private var store: WatchStore
    let line: WatchStore.Line
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(line.pending) { action in
                Text(action.summary)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Confirm") { answer(true) }
                    .tint(.accentColor)
                Button("Cancel", role: .cancel) { answer(false) }
            }
            .disabled(busy)
        }
    }

    private func answer(_ confirm: Bool) {
        busy = true
        Task {
            await store.answer(line, confirm: confirm)
            busy = false
        }
    }
}
