import SwiftUI

/// An agent's profile (docs/API.md, "Agents"): its figure over a glow of its colour, a way into a chat, what it keeps an
/// eye on (its routines and watches), the connectors it reaches, and the instructions it's given before every chat
/// behind a row. The buttons leave the sheet: whoever shows it runs `act` once it's gone.
struct AgentInfoSheet: View {
    enum Action { case newChat, starter(String), pastChats, routines, activity, quiz, quizByVoice, practiceExam }

    @EnvironmentObject private var chat: ChatViewModel
    /// Live calls off: no "Quiz me by voice" (#82).
    @EnvironmentObject private var env: AppEnvironment
    let agent: Agent
    /// Nil: a profile to read only, without the buttons.
    var act: ((Action) -> Void)?
    var showsActivity = true
    /// Opened from a chat's ••• button: the profile carries that chat's own buttons too (a course chat's quiz and
    /// practice exam).
    var inChat = false
    /// The chat's Think harder switch, when opened from a chat.
    var smart: Binding<Bool>?
    var course = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    header
                    if let act {
                        HStack(spacing: 10) {
                            button("New chat", filled: true) { act(.newChat) }
                            button("Past chats", filled: false) { act(.pastChats) }
                        }
                        if !starters.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(starters, id: \.self) { s in Chip(title: s) { act(.starter(s)) } }
                                }
                                .padding(.horizontal, 16)
                            }
                            .padding(.horizontal, -16)
                        }
                    }
                    if let act, inChat, smart != nil || course { chatButtons(act) }
                    if !routines.isEmpty || act != nil { watching }
                    if agent.prompt.isEmpty {
                        Text("The server doesn't share this yet. Update it to see \(agent.name)'s connectors and instructions.")
                            .foregroundStyle(.secondary)
                            .card()
                    } else {
                        DetailCard("Can reach",
                                   note: "Anything that sends, changes or deletes waits for your OK.", padding: 0) {
                            ForEach(Array(agent.connectors.filter { ConnectorLogo.outside.contains($0.id) }.enumerated()),
                                    id: \.element.id) { i, connector in
                                if i > 0 { RowDivider(leading: 56) }
                                HStack(spacing: 12) {
                                    ConnectorLogo(id: connector.id, size: 28)
                                    Text(connector.name)
                                    Spacer()
                                    if connector.readOnly {
                                        Text("Read only").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 11)
                                .accessibilityElement(children: .combine)
                            }
                        }
                        VStack(spacing: 0) {
                            NavigationLink {
                                InstructionsPage(agent: agent).macPageBack()
                            } label: {
                                linkRow("How \(agent.name) is told to work", icon: "doc.text")
                            }
                            if let act, showsActivity {
                                RowDivider(leading: 52)
                                Button { act(.activity) } label: {
                                    linkRow("What \(agent.name) did", icon: "list.bullet.rectangle")
                                }
                            }
                        }
                        .buttonStyle(RowPress())
                        .card(padding: 0)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .pageGlow(agent.tint)
            .toolbar(.hidden, for: .navigationBar)
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Theme.grouped)
    }

    private var header: some View {
        VStack(spacing: 6) {
            LivePebble(mood: "awake", size: 92, figure: agent.figure)
                .foregroundStyle(agent.tint)
                .padding(.bottom, 6)
            Text(agent.name).font(.title.bold())
            Text(agent.role).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 40)
        .padding(.bottom, 8)
    }

    /// The starters that send as they are ("Remind me to " needs the rest typed, so it stays in the chat).
    private var starters: [String] {
        let all = agent.starters.isEmpty && agent.orchestrator ? Agent.aide.starters : agent.starters
        return all.filter { !$0.hasSuffix(" ") }
    }

    private var routines: [Routine] {
        chat.routines(of: agent).sorted { ($0.isWatch ? 0 : 1, $0.time) < ($1.isWatch ? 0 : 1, $1.time) }
    }

    /// Its routines and watches with when they run; the row under them opens the routines sheet.
    private var watching: some View {
        DetailCard("Keeps an eye on", note: "Jobs \(agent.name) does by itself at a set time. Watches (the eye) "
                   + "check quietly and speak up only when something needs you; routines post every time.", padding: 0) {
            ForEach(Array(routines.enumerated()), id: \.element.id) { i, r in
                if i > 0 { RowDivider(leading: 52) }
                Button { act?(.routines) } label: {
                    StatusRow(r.title, detail: r.blurb, time: r.enabled ? r.time : "Off") {
                        Image(systemName: r.isWatch ? "eye" : "clock").foregroundStyle(.secondary)
                    }
                    .opacity(r.enabled ? 1 : 0.5)
                }
                .buttonStyle(RowPress())
                .disabled(act == nil)
            }
            if let act {
                if !routines.isEmpty { RowDivider(leading: 52) }
                Button { act(.routines) } label: {
                    linkRow(routines.isEmpty ? "Add a routine" : "Routines", icon: routines.isEmpty ? "plus" : "slider.horizontal.3")
                }
                .buttonStyle(RowPress())
            }
        }
    }

    /// What this chat can do: think harder (a switch); in a course chat, a quiz by voice and a practice exam.
    private func chatButtons(_ act: @escaping (Action) -> Void) -> some View {
        DetailCard("This chat", padding: 0) {
            if let smart {
                Toggle(isOn: smart) {
                    HStack(spacing: 12) {
                        Image(systemName: "brain").foregroundStyle(.secondary).frame(width: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Think harder")
                            Text("The smarter model, for this chat only").font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                }
                .tint(agent.orchestrator ? Theme.slate : agent.tint)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            if course {
                RowDivider(leading: 52)
                Button { act(.quiz) } label: {
                    linkRow("Quiz me", icon: "rectangle.on.rectangle.angled", detail: "Flashcards, questions, answers in your words")
                }
                if !env.talkOff {
                    RowDivider(leading: 52)
                    Button { act(.quizByVoice) } label: { linkRow("Quiz me by voice", icon: "waveform", detail: "Aide asks out loud") }
                        .disabled(env.talkLoading)
                }
                RowDivider(leading: 52)
                Button { act(.practiceExam) } label: { linkRow("Practice exam", icon: "checklist") }
            }
        }
        .buttonStyle(RowPress())
    }

    private func button(_ title: String, filled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.body.weight(.semibold))
                .foregroundStyle(filled ? Theme.onAccent : .primary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .infoButtonSurface(filled ? agent.tint : nil) // Aide's is the accent, as Talk
                .contentShape(Capsule())
        }
        .buttonStyle(CardPress())
    }

    private func linkRow(_ title: String, icon: String, detail: String? = nil) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).foregroundStyle(.primary)
                if let detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
            }
            Spacer()
            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
    }
}

/// What an agent is told before every chat, to read.
struct InstructionsPage: View {
    let agent: Agent

    var body: some View {
        DocumentPage(about: "What \(agent.name) is told before every chat. What it remembers about you comes on top, in Memory.") {
            DocText(text: agent.prompt).padding(.top, 8)
        }
        .navigationTitle("Instructions")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }
}

/// How Aide talks to you (2026-12-10, after Muse's SOUL.md): what the page is, then the text as a document. ✎ edits
/// it; … undoes the last change or goes back to the default. Aide changes it too when asked in chat, and says so.
struct PersonalityPage: View {
    @EnvironmentObject private var env: AppEnvironment
    let agent: Agent
    @Binding var persona: Persona?
    @State private var editing = false
    @State private var problem: String?

    var body: some View {
        DocumentPage(about: about) {
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .padding(.top, 8)
            }
            if let persona {
                DocText(text: persona.text).padding(.top, 8)
            } else if problem == nil {
                ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
            }
        }
        .navigationTitle("Personality")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { editing = true } label: { Image(systemName: "square.and.pencil") }
                    .accessibilityLabel("Edit")
                    .disabled(persona == nil)
                Menu {
                    Button("Undo the last change", systemImage: "arrow.uturn.backward") {
                        Task { await change { try await env.api.undoPersona() } }
                    }
                    .disabled(!(persona?.canUndo ?? false))
                    Button("Back to the default", systemImage: "arrow.counterclockwise") {
                        Task { await change { try await env.api.setPersona("") } }
                    }
                    .disabled(persona == nil || persona?.by == nil)
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("More")
            }
        }
        .sheet(isPresented: $editing) {
            PersonalityEditor(text: persona?.text ?? "") { text in
                await change { try await env.api.setPersona(text) }
                return problem
            }
        }
        .task { await change { try await env.api.persona() } }
    }

    private var about: String {
        var line = "This is how \(agent.name) talks to you. It started from a default; \(agent.name) changes it when you "
            + "ask in chat (\"call me Fil\", \"be more formal\") and tells you when it does. You can edit it any time."
        if persona?.by == "aide", let at = persona?.updatedAt.flatMap(Self.day) { line += " \(agent.name) last changed it \(at)." }
        if persona?.by == "user", let at = persona?.updatedAt.flatMap(Self.day) { line += " You last changed it \(at)." }
        return line
    }

    /// "on 10 Dec", or "today".
    private static func day(_ iso: String) -> String? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = f.date(from: iso) ?? ISO8601DateFormatter().date(from: iso) else { return nil }
        return Calendar.current.isDateInToday(date) ? "today" : "on " + date.formatted(.dateTime.day().month(.abbreviated))
    }

    private func change(_ call: () async throws -> Persona) async {
        do {
            persona = try await call()
            problem = nil
        } catch {
            problem = "Couldn't reach Aide: \(error.localizedDescription)"
        }
    }
}

/// Editing the personality as text: Save sends it, an empty one goes back to the default.
private struct PersonalityEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var busy = false
    @State private var problem: String?
    let save: (String) async -> String?

    init(text: String, save: @escaping (String) async -> String?) {
        _text = State(initialValue: text)
        self.save = save
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                TextEditor(text: $text)
                    .font(.callout.monospaced())
                    .scrollContentBackground(.hidden)
                    .padding(10)
                    .background(Theme.row, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                Text(problem ?? "Markdown: a line starting with - is a point, **bold** for its lead. Leave it empty to go back to the default.")
                    .font(.footnote)
                    .foregroundStyle(problem == nil ? Color.secondary : Color.red)
            }
            .padding(16)
            .background(Theme.grouped)
            .navigationTitle("Personality")
            .navigationBarTitleDisplayMode(.inline)
            .macSheetTitle("Personality")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if busy {
                        ProgressView()
                    } else {
                        Button("Save") {
                            Task {
                                busy = true
                                problem = await save(text)
                                busy = false
                                if problem == nil { dismiss() }
                            }
                        }
                    }
                }
            }
        }
    }
}

/// A connector's icon: the product's own app icon (from the App Store, 2026-12-09, in `Assets.xcassets/Logos`) where
/// it's a product, else a tile in a colour with a symbol, shaped as an app icon either way.
struct ConnectorLogo: View {
    let id: String
    var size: CGFloat = 34

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: size * 0.225, style: .continuous) }

    var body: some View {
        Group {
            if let logo = Self.logo(id) {
                Image(logo).resizable().scaledToFill()
            } else {
                let (symbol, color) = Self.tile(id)
                ZStack {
                    LinearGradient(colors: [color.opacity(0.8), color], startPoint: .top, endPoint: .bottom)
                    Image(systemName: symbol)
                        .font(.system(size: size * 0.48, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(0.08), lineWidth: 0.5))
        .accessibilityHidden(true)
    }

    /// The connectors that are outside services (an account, a site, a feed), the ones the Connectors page shows; the
    /// server's other groups are Aide's own features (memory, routines, objectives, settings, habits, food, study…).
    static let outside: Set<String> = ["mail", "calendar", "reminders", "health", "maps", "transit", "weather", "web",
                                       "browser", "youtube", "university", "moodle", "esse3"]

    static func logo(_ id: String) -> String? {
        switch id {
        case "mail": "logo-gmail"
        case "calendar": "logo-calendar"
        case "reminders": "logo-reminders"
        case "health": "logo-health"
        case "maps": "logo-maps"
        case "transit": "logo-gtt"
        case "youtube": "logo-youtube"
        case "browser": "logo-chrome"
        case "university": "logo-unito"
        case "moodle": "logo-moodle"
        case "esse3": "logo-unito" // UniTo's exams office, which students reach through MyUnito+
        default: nil
        }
    }

    static func tile(_ id: String) -> (String, Color) {
        switch id {
        case "weather": ("cloud.sun.fill", .blue)
        case "web": ("globe", .blue)
        case "study": ("book.closed.fill", .purple)
        case "screen_time": ("hourglass", .indigo)
        case "habits": ("flame.fill", .orange)
        case "food": ("fork.knife", .green)
        case "payments": ("creditcard.fill", .green)
        case "purchases": ("bag.fill", .orange)
        case "memory": ("brain.head.profile", .pink)
        case "routines": ("alarm.fill", .orange)
        case "objectives": ("scope", .red)
        case "settings": ("gearshape.fill", .gray)
        case "team": ("person.3.fill", .teal)
        default: ("puzzlepiece.extension.fill", .gray)
        }
    }

    /// What the team does with an account, for the Connectors page.
    static func about(_ id: String, readOnly: Bool) -> String {
        switch id {
        case "mail": readOnly ? "Reads your mail" : "Reads your mail and drafts replies; sends only after your OK"
        case "calendar": readOnly ? "Reads your iCloud calendars" : "Reads and plans your days; changes wait for your OK"
        case "reminders": "Kept in step with Apple Reminders on your phone"
        case "health": "Sleep, heart, workouts and weight from your iPhone and Watch"
        default: readOnly ? "Read only" : "Changes wait for your OK"
        }
    }
}

private extension View {
    /// New chat in the agent's colour as tinted Liquid Glass, Past chats as clear glass; flat where there's no glass.
    @ViewBuilder func infoButtonSurface(_ color: Color?) -> some View {
        if let color {
            tintedGlass(color, in: Capsule())
        } else if MessageBoxGlass.isOn {
            glass(in: Capsule())
        } else {
            background(Theme.row, in: Capsule())
        }
    }
}
