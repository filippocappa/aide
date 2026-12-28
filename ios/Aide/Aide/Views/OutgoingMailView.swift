import SwiftUI

/// An email waiting for your Send, as an email: who it goes to, its subject, and all of its text (2026-12-28: it was
/// one block of small text cut at 600 characters, so you confirmed what you couldn't read).
struct OutgoingMailView: View {
    let mail: OutgoingMail
    /// The text's height before it scrolls; nil shows it whole.
    var room: CGFloat?

    /// There's more of it further down.
    @State private var more = false

    /// The text fades out over this much at the foot when it's longer than its room.
    private static let fade: CGFloat = 28
    private static let space = "mail"

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(mail.subject.isEmpty ? "(no subject)" : mail.subject)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                people("To", mail.to)
                if !mail.cc.isEmpty { people("Cc", mail.cc) }
            }
            Divider()
            if let room { scrolling(room) } else { text }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .multilineTextAlignment(.leading)
    }

    /// As tall as the text, up to `room`; then it scrolls, and an arrow says so until its end is in sight.
    private func scrolling(_ room: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                text
                    .onGeometryChange(for: Bool.self) { $0.frame(in: .named(Self.space)).maxY > room + 2 } action: { more = $0 }
                    .id(Self.space)
            }
            .coordinateSpace(name: Self.space)
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: room)
            .fixedSize(horizontal: false, vertical: true)
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, more ? .clear : .black], startPoint: .top, endPoint: .bottom)
                        .frame(height: Self.fade)
                }
            }
            .overlay(alignment: .bottom) {
                if more {
                    Button {
                        withAnimation(.easeInOut(duration: 0.3)) { proxy.scrollTo(Self.space, anchor: .bottom) }
                    } label: {
                        Label("More", systemImage: "arrow.down")
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Theme.card, in: Capsule())
                            .overlay(Capsule().strokeBorder(.quaternary))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Show the rest of the email")
                    .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.15), value: more)
        }
    }

    private func people(_ label: String, _ addresses: [String]) -> some View {
        (Text(verbatim: label + "  ").foregroundStyle(.secondary) + Text(verbatim: addresses.joined(separator: ", ")))
            .font(.subheadline)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("\(label): \(addresses.joined(separator: ", "))")
    }

    /// As it goes out: plain text, nothing in it drawn as Markdown.
    private var text: some View {
        Text(verbatim: mail.body)
            .font(.callout)
            .lineSpacing(3)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#if DEBUG
extension OutgoingMail {
    static let sample = OutgoingMail(
        reply: false, to: ["privacy@example.com", "dpo@example.com"], cc: [],
        subject: "GDPR Article 15 access request: what you keep about my account",
        body: """
        Hello,

        I use your app on a Mac in Italy, and I'd like to understand what was collected about my device, so I'm \
        making an access request under Article 15 GDPR.

        Please tell me:

        1. Whether a device check was ever run for my account, and on which dates.
        2. What data it collected, with a copy of that data, including any device identifiers.
        3. The purpose and legal basis for collecting it.
        4. Who received it, how long it is kept, and whether it was used for an automated decision about me.

        If you need to confirm that this account is mine, tell me what you need and why. Please don't ask for more \
        than that.

        I expect an answer within one month, as Article 12(3) sets out.

        Kind regards,
        Anna Bianchi
        """)
}
#endif
