import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Pebble's palette: Slate #34413F and Sand #ECE5D8 (brand/README.md) for ink and buttons, on plain white or
/// black. The pages stay neutral so the only colour on screen is the agents' figures.
enum Theme {
    private static func color(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light) })
    }

    static let slate = Color(uiColor: UIColor(hex: 0x34413F))
    static let sand = Color(uiColor: UIColor(hex: 0xECE5D8))

    #if os(macOS)
    /// On the Mac, dark mode is the window's dark grey, not the phone's OLED black: on black the cards, rows and
    /// buttons sink in, and a window of it next to others looks like a hole.
    static let background = color(light: 0xFFFFFF, dark: 0x1E1E20)
    static let card = color(light: 0xF4F4F3, dark: 0x2A2A2D)
    static let replyBubble = color(light: 0xF0F0EF, dark: 0x333336)
    static let chip = color(light: 0xEBEBEA, dark: 0x3A3A3D)
    static let grouped = color(light: 0xF2F2F7, dark: 0x1E1E20)
    static let row = color(light: 0xFFFFFF, dark: 0x2A2A2D)
    static let line = color(light: 0xE4E4E2, dark: 0x3A3A3D)
    #else
    static let background = color(light: 0xFFFFFF, dark: 0x000000)
    static let card = color(light: 0xF4F4F3, dark: 0x1C1C1E)
    /// An agent's reply (2026-12-09, after Meta's Muse: replies in grey bubbles, yours in the accent).
    static let replyBubble = color(light: 0xF0F0EF, dark: 0x262628)
    static let chip = color(light: 0xEBEBEA, dark: 0x2C2C2E)
    /// Lists and forms: the system's grouped look, white rows on light grey (dark rows on black).
    static let grouped = color(light: 0xF2F2F7, dark: 0x000000)
    static let row = color(light: 0xFFFFFF, dark: 0x1C1C1E)
    /// Hairline around the message box.
    static let line = color(light: 0xE4E4E2, dark: 0x2C2C2E)
    #endif
    static let accent = color(light: 0x34413F, dark: 0xECE5D8)
    static let onAccent = color(light: 0xECE5D8, dark: 0x34413F)
    /// The colours a lock can be given (and that names hash to), as the server keeps them.
    static let lockColors: [(name: String, hex: String)] = [
        ("Ocean", "#3D7DB0"), ("Sage", "#6B8F70"), ("Plum", "#8F599C"), ("Amber", "#D9A340"),
        ("Rose", "#C75C7A"), ("Teal", "#299E8F"), ("Coral", "#E07A5F"), ("Slate", "#6E7787"),
    ]
    /// The first six: what a name hashes to (the same as before the lock colours).
    private static let palette: [Color] = lockColors.prefix(6).compactMap { hex($0.hex) }

    /// A stable colour per name (calendar, event title), the same on every launch.
    static func tint(for key: String) -> Color {
        var h: UInt32 = 5381
        for u in key.lowercased().unicodeScalars { h = h &* 33 &+ u.value }
        return palette[Int(h % UInt32(palette.count))]
    }

    /// A lock's colour: the one picked for it (`#RRGGBB`), else its name's.
    static func lockTint(_ color: String?, title: String) -> Color {
        color.flatMap(hex) ?? tint(for: title.isEmpty ? "lock" : title)
    }

    /// `#RRGGBB` as a colour; nil when it isn't one.
    static func hex(_ text: String) -> Color? {
        guard text.count == 7, text.first == "#", let value = UInt32(text.dropFirst(), radix: 16) else { return nil }
        return Color(uiColor: UIColor(hex: value))
    }

    /// A colour from the server (`#RRGGBB`), lightened a little in dark mode so a dark one stays readable on black.
    /// Professor's colour: the Study tab's one hue (and the focus session's Live Activity).
    static let study = Theme.readable(0x7A4FD0)

    static func readable(_ hex: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let base = UIColor(hex: hex)
            guard traits.userInterfaceStyle == .dark else { return base }
            var (r, g, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
            base.getRed(&r, green: &g, blue: &b, alpha: &a)
            return UIColor(red: r + (1 - r) * 0.3, green: g + (1 - g) * 0.3, blue: b + (1 - b) * 0.3, alpha: a)
        })
    }

    /// Switch colour: Sand-on-white switches vanish in dark mode, so switches get a sage green.
    #if os(macOS)
    /// On the Mac the switches are Aide's ivory (slate in light mode), not the phone's green.
    static let toggle = accent
    #else
    static let toggle = Color(red: 0.15, green: 0.68, blue: 0.36)
    #endif
    /// Soft halo behind Pebble.
    static let glow = color(light: 0x5FA88A, dark: 0xECE5D8)
    /// Your messages: the accent, as iMessage's blue.
    static let userBubble = accent
    static let userBubbleText = onAccent
    /// Words in the chat's bubbles and the message box: 15 pt on the phone (callout at Medium, the app's floor: 2026-12-10); the Mac's body.
    #if os(iOS)
    static let chatText = Font.callout
    #else
    static let chatText = Font.body
    #endif
}

/// The Health scores' rings (docs/API.md, "Scores"): Strain orange, Sleep indigo, Recovery green, amber or red by how
/// recovered. Each is a gradient, start to end of the ring; the same in light and dark.
enum ScoreColors {
    private static func c(_ hex: UInt32) -> Color { Color(uiColor: UIColor(hex: hex)) }
    static let strain = [c(0xFFB340), c(0xFF6A1F)]
    static let sleep = [c(0x8E8CFF), c(0x5E5CE6)]
    static func recovery(_ score: Int?) -> [Color] {
        guard let score else { return [c(0x8E8E93), c(0x8E8E93)] }
        if score >= 67 { return [c(0x5EE07B), c(0x22B04B)] }
        if score >= 34 { return [c(0xFFD84D), c(0xF5A623)] }
        return [c(0xFF7A6B), c(0xE5383B)]
    }
}

extension View {
    /// A soft glow of a colour at the top of the page, on the grouped background: the page's one hue. Nil: none yet
    /// (it fades in when the colour comes). `reach`: how far down it fades out; a longer one eases out more slowly,
    /// so a card sitting where it ends doesn't leave a hard edge under it.
    func pageGlow(_ color: Color?, reach: CGFloat = 460) -> some View {
        background(alignment: .top) {
            ZStack {
                if let color {
                    LinearGradient(stops: reach > 460
                                       ? [.init(color: color.opacity(0.38), location: 0),
                                          .init(color: color.opacity(0.2), location: 0.3),
                                          .init(color: color.opacity(0.08), location: 0.62),
                                          .init(color: color.opacity(0), location: 1)]
                                       : [.init(color: color.opacity(0.38), location: 0),
                                          .init(color: color.opacity(0.12), location: 0.5),
                                          .init(color: color.opacity(0), location: 1)],
                                   startPoint: .top, endPoint: .bottom)
                        .transition(.opacity)
                }
            }
            .frame(height: reach, alignment: .top)
            .frame(maxWidth: .infinity)
            // Sideways too: on the Mac it runs on under the rail of sections floating on the left.
            .ignoresSafeArea(edges: [.top, .horizontal])
            .animation(.easeInOut(duration: 0.6), value: color == nil)
        }
        .background(Theme.grouped)
    }

    /// Simulator screenshots: `-previewAnchor center` or `bottom` opens a scrolling page further down. Nothing in
    /// release builds.
    @ViewBuilder func previewAnchor() -> some View {
        #if DEBUG
        switch UserDefaults.standard.string(forKey: "previewAnchor") {
        case "bottom": defaultScrollAnchor(.bottom)
        case "center": defaultScrollAnchor(.center)
        default: self
        }
        #else
        self
        #endif
    }

    /// Pinned at the bottom with the page scrolling under it, softly faded out where the system can.
    @ViewBuilder func bottomBar<V: View>(@ViewBuilder _ content: () -> V) -> some View {
        if #available(iOS 26, macOS 26, *) {
            safeAreaBar(edge: .bottom, spacing: 0, content: content)
        } else {
            safeAreaInset(edge: .bottom, spacing: 0, content: content)
        }
    }

    /// Pinned at the top with the page scrolling under it, softly faded out where the system can.
    @ViewBuilder func topBar<V: View>(@ViewBuilder _ content: () -> V) -> some View {
        if #available(iOS 26, macOS 26, *) {
            safeAreaBar(edge: .top, spacing: 0, content: content)
        } else {
            safeAreaInset(edge: .top, spacing: 0, content: content)
        }
    }

    /// Liquid Glass tinted with a colour (the accent's Send and Talk, an agent's message box); else the colour itself.
    @ViewBuilder func tintedGlass<S: Shape>(_ color: Color, in shape: S) -> some View {
        if #available(iOS 26, macOS 26, *) {
            glassEffect(.regular.tint(color).interactive(), in: shape)
        } else {
            background(color, in: shape)
        }
    }

    /// A floating control: Liquid Glass where the system has it, else a frosted material with a soft shadow.
    @ViewBuilder func glass<S: Shape>(in shape: S) -> some View {
        if #available(iOS 26, macOS 26, *) {
            glassEffect(.regular.interactive(), in: shape)
        } else {
            background(.regularMaterial, in: shape).shadow(color: .black.opacity(0.08), radius: 8, y: 2)
        }
    }
}

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1)
    }
}

extension Agent {
    /// Pebble's colour for this agent. Aide keeps the app's own Slate and Sand; the others lighten a little
    /// in dark mode so they stay readable on the dark background.
    var tint: Color {
        guard !orchestrator, let hex else { return Theme.accent }
        return Theme.readable(hex)
    }
}

extension CalendarEvent {
    /// Its calendar's own colour, as in the Calendar app; a stable one from the calendar's name when iCloud gave none.
    var tint: Color {
        if let color, color.hasPrefix("#"), let hex = UInt32(color.dropFirst(), radix: 16) { return Theme.readable(hex) }
        return Theme.tint(for: calendar ?? title)
    }
}

/// Pebble (or one of its family) at rest, still, tinted by the surrounding foreground style.
struct PebbleMark: View {
    var size: CGFloat = 28
    var figure: Figure = .pebble
    var body: some View {
        FigureShape(figure: figure, face: "calm", scale: 1)
            .shaded()
            .frame(width: size, height: size)
    }
}

/// An agent's figure in its colour, still.
struct AgentMark: View {
    let agent: Agent
    var size: CGFloat = 28
    var body: some View {
        PebbleMark(size: size, figure: agent.figure).foregroundStyle(agent.tint)
    }
}

extension Agent {
    var figure: Figure { Figure(agent: id) }
}

/// An area's agent speaking at the top of its page (Coach on Health, Professor on Study, Finance on Money): its
/// Pebble and a line as a message bubble in its colour. Tap: its chat.
struct AgentLine: View {
    let agent: Agent
    let text: String
    let ask: () -> Void

    var body: some View {
        Button(action: ask) {
            HStack(alignment: .bottom, spacing: 8) {
                AgentMark(agent: agent, size: 28)
                VStack(alignment: .leading, spacing: 3) {
                    Text(agent.name).font(.caption.weight(.semibold)).foregroundStyle(agent.tint)
                    Text(text).font(.subheadline).multilineTextAlignment(.leading).foregroundStyle(.primary)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(agent.tint.opacity(0.14),
                            in: UnevenRoundedRectangle(topLeadingRadius: 18, bottomLeadingRadius: 6,
                                                       bottomTrailingRadius: 18, topTrailingRadius: 18,
                                                       style: .continuous))
                Spacer(minLength: 24)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(CardPress())
        .accessibilityHint("Opens your chat with \(agent.name)")
    }
}

extension String {
    /// Inline markdown (bold, italics, links) from the model's replies, keeping line breaks. The vault's
    /// `[[Page]]` and `[[Page|words]]` links (in the notebook's text) read as their words.
    var markdown: AttributedString {
        let text = replacing(/\[\[(?:[^\]|]*\|)?([^\]]*)\]\]/) { String($0.output.1) }
        return (try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}

// MARK: - The pages' shared pieces

extension View {
    /// A card on a grouped page: white (dark grey in dark mode), 22 pt round, 16 inside unless rows bring their own.
    func card(padding: CGFloat = 16) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.row, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

/// A titled card: the title above, the content on a card, a note under it. `padding` 0 for rows that bring their own.
struct DetailCard<Content: View>: View {
    let title: String?
    let note: String?
    var padding: CGFloat = 16
    let content: Content

    init(_ title: String? = nil, note: String? = nil, padding: CGFloat = 16, @ViewBuilder content: () -> Content) {
        self.title = title
        self.note = note
        self.padding = padding
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                Text(title).font(.title3.weight(.bold)).padding(.horizontal, 4)
            }
            VStack(alignment: .leading, spacing: 0) { content }.card(padding: padding)
            if let note {
                Text(note).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 4)
            }
        }
    }
}

/// The top of a page: a small line over a large title, then what the page has to say and its chips.
struct TopBlock<Content: View, Trailing: View>: View {
    let overline: String?
    let title: String
    let content: Content
    /// A control on the title's line, at its end (a tab's corner button, in place of a navigation bar of its own).
    let trailing: Trailing
    /// Something small after the overline (the server's status on Team).
    var overlineAccessory: AnyView?
    /// In place of the large title: the You tab's chips, which name the page already.
    var titleView: AnyView?

    init(_ title: String, overline: String? = nil, overlineAccessory: AnyView? = nil, titleView: AnyView? = nil,
         @ViewBuilder content: () -> Content, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.overline = overline
        self.overlineAccessory = overlineAccessory
        self.titleView = titleView
        self.content = content()
        self.trailing = trailing()
    }

    /// A tab's title: 22 pt bold on the phone, as Muse's pages (2026-12-09); the Mac keeps the large title.
    #if os(iOS)
    private static var titleFont: Font { .title2.bold() }
    #else
    private static var titleFont: Font { .largeTitle.bold() }
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                if let overline {
                    HStack(spacing: 10) {
                        Text(overline).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                        overlineAccessory
                    }
                }
                HStack(spacing: 12) {
                    if let titleView {
                        titleView.frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text(title).font(Self.titleFont).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    trailing
                }
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
        .padding(.top, 14)
        .padding(.bottom, 4)
    }
}

extension TopBlock where Trailing == EmptyView {
    init(_ title: String, overline: String? = nil, @ViewBuilder content: () -> Content) {
        self.init(title, overline: overline, content: content) { EmptyView() }
    }
}

extension TopBlock where Content == EmptyView, Trailing == EmptyView {
    init(_ title: String, overline: String? = nil) { self.init(title, overline: overline) { EmptyView() } }
}

/// A tab's corner button beside its title: a glass circle, the size of a navigation bar's.
struct CornerIcon: View {
    let systemImage: String
    var body: some View {
        Image(systemName: systemImage)
            .font(.body.weight(.semibold))
            .foregroundStyle(.primary)
            .frame(width: 44, height: 44)
            .contentShape(Circle())
            .glass(in: Circle())
    }
}

/// A grey capsule to tap. `prominent` is the page's own colour, for what's waiting for you; `warning` is orange.
struct Chip: View {
    enum Style { case plain, prominent, warning }
    let title: String
    var systemImage: String?
    /// The icon's own colour on a plain chip (a green tick).
    var iconColor: Color?
    var style: Style = .plain
    /// A prominent chip's colour, when the page has its own (Professor's on Study); the app's otherwise.
    var tint: Color?
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let systemImage {
                    Image(systemName: systemImage).foregroundStyle(iconColor.map(AnyShapeStyle.init) ?? AnyShapeStyle(.primary))
                }
                Text(title)
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(background, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(CardPress())
    }

    private var foreground: Color {
        switch style {
        case .plain: .primary
        case .prominent: tint == nil ? Theme.onAccent : .white
        case .warning: .white
        }
    }

    private var background: Color {
        switch style {
        case .plain: Theme.chip
        case .prominent: tint ?? Theme.accent
        case .warning: .orange
        }
    }
}

/// One thing that happened, in a card of rows: a mark, what it was, a line of detail and when.
struct StatusRow<Mark: View>: View {
    let title: String
    var detail: String?
    var time: String?
    let mark: Mark

    init(_ title: String, detail: String? = nil, time: String? = nil, @ViewBuilder mark: () -> Mark) {
        self.title = title
        self.detail = detail
        self.time = time
        self.mark = mark()
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            mark.frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title).font(.body.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
                    Spacer(minLength: 4)
                    if let time { Text(time).font(.caption).foregroundStyle(.tertiary) }
                }
                if let detail, !detail.isEmpty {
                    Text(detail.markdown).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// The hairline between rows in a card, from where the text starts.
struct RowDivider: View {
    var leading: CGFloat = 56
    var body: some View { Divider().padding(.leading, leading) }
}

/// A row in a card: greys a little under the finger. With a corner radius (the sidebar's rows) the grey is rounded,
/// as the selected tab's.
struct RowPress: ButtonStyle {
    var radius: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.background(configuration.isPressed ? Theme.chip : Color.clear,
                                       in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

/// Cards give a little under the finger, without bouncing back.
struct CardPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

extension ToolbarItemPlacement {
    /// A sheet's Done: top right on the phone. A sheet on the Mac has no toolbar of its own and shows only its
    /// confirmation and cancellation buttons, so there it's the confirmation one.
    static var sheetDone: ToolbarItemPlacement {
        #if os(macOS)
        .confirmationAction
        #else
        .topBarTrailing
        #endif
    }
}

extension View {
    /// On the Mac, a page's column in a wide window: at most `width` wide, in the middle, so cards and rows don't run
    /// from one edge of the screen to the other. On the phone, the screen.
    @ViewBuilder func pageColumn(_ width: CGFloat = 860) -> some View {
        #if os(macOS)
        frame(maxWidth: width).frame(maxWidth: .infinity)
        #else
        self
        #endif
    }

    #if os(iOS)
    /// The Mac's sheet title (`Mac/MacNavigationStack.swift`); the phone shows the navigation title.
    func macSheetTitle(_ title: String) -> some View { self }
    /// The Mac's large sheet (`Mac/iOSCompat.swift`); phone sheets are big already.
    func macCoverSize() -> some View { self }
    /// The Mac's back button on a pushed page (`Mac/MacNavigationStack.swift`); the phone has its navigation bar's.
    func macPageBack() -> some View { self }
    /// No close button on a Mac sheet (`Mac/MacNavigationStack.swift`); phone sheets have none to hide.
    func macSheetHidesClose() -> some View { self }
    /// The Mac's cover as a card in Aide's window (`Mac/MacCoverLayer.swift`), so the window can go full screen.
    func macWindowCover<Content: View>(isPresented: Binding<Bool>, onDismiss: (() -> Void)? = nil,
                                       @ViewBuilder content: @escaping () -> Content) -> some View {
        fullScreenCover(isPresented: isPresented, onDismiss: onDismiss, content: content)
    }
    func macWindowCover<Item: Identifiable, Content: View>(item: Binding<Item?>, onDismiss: (() -> Void)? = nil,
                                                           @ViewBuilder content: @escaping (Item) -> Content) -> some View {
        fullScreenCover(item: item, onDismiss: onDismiss, content: content)
    }
    #endif
}

extension EnvironmentValues {
    /// Closes the cover a view is in when `dismiss` can't: the Mac opens a practice exam, a lesson or a quiz as a card
    /// in Aide's window (`Mac/MacCoverLayer.swift`). Nil on the phone.
    @Entry var coverClose: (() -> Void)? = nil
}
