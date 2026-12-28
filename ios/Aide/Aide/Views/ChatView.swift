import SwiftUI

struct ChatView: View {
    /// The Team tab's chat (2026-12-09, after Meta's Muse: the chat is the home page): ☰ for the team and past chats
    /// in place of the back button, ✎ for a new chat with Aide, the tab bar kept, and a blank chat with Aide opening
    /// on the day's greeting (the briefing, habits, what's waiting) instead of Pebble big in the middle.
    struct Home {
        let menu: () -> Void
        let waiting: Binding<Int>
    }

    /// Nil when pushed over another page (a course's chat, a link): the back button, no tab bar.
    let home: Home?

    init(home: Home? = nil) { self.home = home }

    @EnvironmentObject private var chat: ChatViewModel
    @EnvironmentObject private var settings: AppSettings
    @EnvironmentObject private var voice: VoiceController
    @EnvironmentObject private var dictation: Dictation
    @EnvironmentObject private var digest: DigestViewModel
    /// Room for the tab bar under the message box (the home chat only; 0 in a pushed chat).
    @Environment(\.tabRoom) private var tabRoom
    /// Live calls on or off (Settings → Voice): Talk only while they're on (#82).
    @EnvironmentObject private var env: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var showPastChats = false
    /// Picked in Past chats; run once the sheet is gone.
    @State private var pastChoice: PastChatsSheet.Choice?
    @State private var showRoutines = false
    /// The status pill's sheet: what's waiting for you, what's coming, what the team did.
    @State private var showActivity = false
    /// A chat picked in that sheet, opened once it's gone.
    @State private var openAfterActivity: String?
    /// A button on the agent's profile; run once the sheet is gone.
    @State private var infoAction: AgentInfoSheet.Action?
    @State private var showInfo = false
    @State private var showPractice = false
    @State private var studying: StudyTarget?
    @State private var justReplied = false
    /// How many of the latest messages the chat builds: all of a long chat at once froze the phone half a second at
    /// launch and made every redraw of the chat longer (2026-12-14); 30 still froze the Mac 300 ms, each message's
    /// selectable text measured at once (2026-12-17; a LazyVStack left the Mac's chat short of its end, as it once did
    /// the phone's). Earlier messages adds a page more.
    @State private var shownCount = Self.first
    private static let first = 15
    private static let page = 30
    /// The messages as last drawn. A message or two added at the end slides in; a whole history arriving (a chat
    /// opened, the server's copy replacing the one shown) is just there, at the bottom: each row slid in and the page
    /// scrolled after them, so it all flew down (2026-12-16).
    @State private var drawn: [UUID] = []

    /// Only a message or two added after the ones already drawn.
    private static func added(_ old: [UUID], _ new: [UUID]) -> Bool {
        new.count > old.count && new.count - old.count <= 2 && Array(new.prefix(old.count)) == old
    }
    /// Photos to go with the next message, shrunk and ready.
    @State private var photos: [PickedPhoto] = []
    /// PDFs to go with it (#78), dropped or chosen in Files.
    @State private var files: [PickedFile] = []
    @State private var showFiles = false
    /// A sent PDF opened from its chip.
    @State private var openFile: StudyFile?
    @State private var showCamera = false
    @State private var showLibrary = false
    /// Coach's chats: Aide's meal camera instead of the system one, and what it ended with.
    @State private var showMealCamera = false
    @State private var mealCameraResult: MealCameraResult?
    /// A barcode read in a lone photo in Coach's chat: its "How much?" sheet.
    @State private var scanned: ScannedCode?
    /// The scanned photo goes into the message instead ("Ask Coach instead").
    @State private var coachInstead: PickedPhoto?
    /// Bumped on every send: the message box starts a new text field (`MessageBox.reset`).
    @State private var sent = 0
    @FocusState private var composerFocused: Bool

    /// Pebble's expression follows what's happening (brand/README.md).
    private var mood: String {
        #if DEBUG
        if let face = UserDefaults.standard.string(forKey: "pebbleFace") { return face } // -pebbleFace searching
        #endif
        if !settings.isConfigured || chat.loadError != nil { return "sleeping" }
        if voice.isListening { return "awake" }
        if voice.isSpeaking { return "happy" }
        if chat.isActing { return "doing" }
        if chat.isSending { return LivePebble.working(kind: chat.liveStepKind, writing: !chat.liveReply.isEmpty && !chat.liveHolds) }
        if chat.isOpening { return "thinking" }
        if let show = chat.weatherShow { return show.kind.prop } // the forecast held up a moment
        if justReplied { return "happy" }
        return "awake" // at rest the eyes are open: they wander and blink (2026-12-10; calm looked asleep)
    }

    private static let headerPebble: CGFloat = 66
    private static let headerHeight: CGFloat = 90
    private static let voicePebble: CGFloat = 250

    private var isEmpty: Bool { chat.messages.isEmpty && !chat.isSending && !chat.isOpening && !chat.isLoadingHistory }

    /// The home page's blank chat with Aide: the greeting instead of Pebble big in the middle.
    private var greets: Bool { home != nil && chat.agent.orchestrator && settings.isConfigured && chat.loadError == nil }

    /// Aide's home chat before you've written in it today: the day's greeting at its end, as a blank chat has it on top.
    private var greetsToday: Bool {
        greets && chat.isHome && !isEmpty && !chat.isSending && chat.queued.isEmpty
            && !chat.messages.contains { $0.role == .user && ($0.at.map(Calendar.current.isDateInToday) ?? false) }
    }

    private var replying: Bool { (chat.isSending || chat.isActing) && !voice.isActive }

    /// Photos a message takes: Coach's chats take a day's meals at once, like the Food log.
    private var maxPhotos: Int { chat.agent.id == "coach" ? PhotoLimit.food : PhotoLimit.message }
    private static let maxFiles = 4

    /// Dropped photos and PDFs go into the message being written, sliding into the strip over the box.
    private func take(_ dropped: Dropped) {
        if !dropped.photos.isEmpty { add(dropped.photos) }
        files = Array((files + dropped.files).prefix(Self.maxFiles))
        composerFocused = true
    }

    /// What a drop on the chat says it will do: into this message, to this agent.
    private var dropSpec: DropSpec {
        DropSpec(title: "Drop to add to the chat with \(chat.agent.name)",
                 detail: photos.count >= maxPhotos ? "PDFs (\(maxPhotos) photos already)" : "Photos and PDFs",
                 agent: chat.agent, barcodes: chat.agent.id == "coach",
                 photoLimit: maxPhotos - photos.count)
    }

    /// How a message comes in: a weather reply grows out of the typing dots where they were, whole and at once
    /// (2026-12-10), others rise into place.
    private static func arrives(_ message: ChatViewModel.Message) -> AnyTransition {
        isWeather(message) ? .scale(scale: 0.25, anchor: .topLeading).combined(with: .opacity)
            : .opacity.combined(with: .offset(y: 10))
    }

    private static func isWeather(_ message: ChatViewModel.Message) -> Bool {
        message.attachments.contains { if case .weather = $0 { true } else { false } }
    }

    var body: some View {
        let _ = PerfLog.body("ChatView")
        ZStack(alignment: .top) {
            // The chat fills the screen and scrolls under Pebble. In a voice chat the voice panel takes its
            // place: the old one fades out quickly, then the new one fades in, so the End button and the
            // message box are never half-faded on top of each other.
            Group {
                if voice.isActive {
                    VoicePanel()
                        .padding(.top, Self.voiceHeader)
                        .transition(Self.swap)
                } else {
                    // The messages scroll on under the message box, which is glass.
                    transcript
                        .bottomBar {
                            VStack(spacing: 0) {
                                // In the messages' column on the Mac, not the window's whole width.
                                if !chat.pending.isEmpty { PendingCard().pageColumn(MessageBoxGlass.column + 24) }
                                composer
                            }
                            .padding(.bottom, tabRoom)
                        }
                        .transition(Self.swap)
                }
            }
            header
            if let writing = chat.writing, !voice.isActive {
                NotebookBar(progress: writing, step: chat.writingStep)
                    .padding(.top, Self.headerHeight + 4)
                    .transition(.move(edge: .top).combined(with: .opacity))
            } else if chat.isOffline, !voice.isActive {
                OfflineLine(since: chat.shownFrom)
                    .padding(.top, Self.headerHeight - 2)
                    .transition(.opacity)
            }
            // A weather reply just in: the weather over the whole screen for a few seconds (2026-12-10).
            if let show = chat.weatherShow {
                WeatherScreen(kind: show.kind, frost: show.frost, start: show.at)
                    .overlay(alignment: .center) {
                        if let name = show.name {
                            Text(name)
                                .font(.headline)
                                .padding(.horizontal, 16).padding(.vertical, 8)
                                .glass(in: Capsule())
                                .transition(.opacity)
                        }
                    }
                    .id(show.at)
                    .task(id: show.at) {
                        try? await Task.sleep(for: .seconds(WeatherScreen.length))
                        if chat.weatherShow?.at == show.at { chat.weatherShow = nil }
                    }
            }
        }
        .animation(.spring(response: 0.6, dampingFraction: 0.78), value: voice.isActive)
        .animation(.easeInOut(duration: 0.3), value: chat.writing)
        .animation(.easeInOut(duration: 0.3), value: chat.isOffline)
        .animation(.spring(response: 0.5, dampingFraction: 0.8), value: replying)
        .animation(.easeInOut(duration: 0.3), value: isEmpty)
        .background(Theme.background)
        .toolbar(.hidden, for: .navigationBar) // Pebble and its buttons are the header
        .tabCapsuleHidden(home == nil) // a pushed chat has the whole screen
        #if DEBUG
        .task { if settings.isPreview, UserDefaults.standard.bool(forKey: "previewChatInfo") { showInfo = true } }
        #endif
        .sheet(isPresented: $showInfo, onDismiss: {
            guard let action = infoAction else { return }
            infoAction = nil
            switch action {
            case .newChat: Task { await chat.startChat(with: chat.agent) }
            case .starter(let text): Task { await chat.startChat(with: chat.agent); await chat.send(text) }
            case .pastChats: showPastChats = true
            case .routines: showRoutines = true
            case .quiz: if let course = chat.course { studying = StudyTarget(course: course.id, name: course.name) }
            case .quizByVoice: Task { await voice.start(saying: "Quiz me") }
            case .practiceExam: showPractice = true
            case .activity: break
            }
        }) {
            AgentInfoSheet(agent: chat.agent, act: { infoAction = $0; showInfo = false }, showsActivity: false,
                           inChat: true,
                           smart: chat.conversationID == nil ? nil
                               : Binding(get: { chat.smart }, set: { on in Task { await chat.setSmart(on) } }),
                           course: chat.course != nil)
        }
        .sheet(isPresented: $showActivity, onDismiss: afterActivity) {
            AgentSheet(agent: chat.agent) { id in openAfterActivity = id; showActivity = false }
        }
        .macWindowCover(isPresented: $showPractice, onDismiss: {
            Task { await chat.loadHistory() } // Professor's note on the result
        }) {
            if let course = chat.course { PracticeExamView(course: course.id, courseName: course.name) }
        }
        .macWindowCover(item: $studying) { target in
            StudySessionView(course: target.course, courseName: target.name, focus: target.topics,
                             afterFocus: target.afterFocus, due: target.due)
        }
        .sheet(isPresented: $showPastChats, onDismiss: {
            guard let picked = pastChoice else { return }
            pastChoice = nil
            Task { await chat.run(picked) }
        }) {
            PastChatsSheet(agent: chat.agent) { pastChoice = $0; showPastChats = false }
        }
        .sheet(isPresented: $showRoutines, onDismiss: {
            guard let picked = pastChoice else { return }
            pastChoice = nil
            Task { await chat.run(picked) }
        }) {
            RoutinesSheet(agent: chat.agent) { pastChoice = $0; showRoutines = false }
        }
        .onChange(of: voice.isActive) { _, active in
            if active { composerFocused = false } // no keyboard in voice
            UIApplication.shared.isIdleTimerDisabled = active // locking would cut off the microphone
        }
        .onAppear {
            chat.isOnScreen = true
            if chat.typeOnOpen {
                chat.typeOnOpen = false
                Task {
                    try? await Task.sleep(for: .milliseconds(350)) // once the push has settled
                    composerFocused = true
                }
            }
            if let id = chat.conversationID { chat.live?.chatOpened(conversation: id) }
        }
        .onChange(of: chat.conversationID) { _, id in
            if chat.isOnScreen, let id { chat.live?.chatOpened(conversation: id) }
        }
        .onDisappear {
            chat.isOnScreen = false
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .photoSources(camera: $showCamera, library: $showLibrary, limit: maxPhotos - photos.count,
                      barcodes: chat.agent.id == "coach", onPick: add)
        .dropZone(dropSpec, enabled: settings.isConfigured, onDrop: take)
        // Dropped on another page: this chat was opened for it.
        .onReceive(chat.$composerDrop.compactMap { $0 }) { dropped in
            chat.composerDrop = nil
            take(dropped)
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.pdf], allowsMultipleSelection: true) { result in
            guard case .success(let urls) = result else { return }
            let picked = urls.compactMap { url -> PickedFile? in
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                return PickedFile.copy(of: url)
            }
            files = Array((files + picked).prefix(Self.maxFiles))
        }
        .sheet(item: $openFile) { PDFSheet(file: $0) }
        .environment(\.openChatFile) { openFile = $0 }
        .fullScreenCover(isPresented: $showMealCamera, onDismiss: afterMealCamera) {
            MealCameraView(tint: chat.agent.tint, conversation: chat.conversationID) { mealCameraResult = $0 }
        }
        .sheet(item: $scanned, onDismiss: {
            if let photo = coachInstead { photos = [photo] }
            coachInstead = nil
        }) { code in
            ScanSheet(barcode: code.code, date: nil, conversation: chat.conversationID, tint: chat.agent.tint,
                      logged: { _ in Task { await chat.loadHistory() } },
                      askCoach: code.photo.map { photo in { coachInstead = photo } })
        }
    }

    private static let voiceHeader: CGFloat = 330
    private static let swap = AnyTransition.asymmetric(
        insertion: .opacity.animation(.easeOut(duration: 0.25).delay(0.15)),
        removal: .opacity.animation(.easeIn(duration: 0.15)))

    /// One small Pebble, always centred between floating buttons, over a soft blur the messages slide under. In a
    /// voice chat it grows and the blur goes; in an empty chat it sits big in the middle instead (`emptyState`).
    /// It's laid out once at full size and only scaled, so growing can't shift it sideways.
    private var header: some View {
        ZStack(alignment: .top) {
            // The fade reaches up under the status bar as well as covering the header itself.
            HeaderBackdrop()
                .ignoresSafeArea(edges: .top)
                .frame(height: Self.headerHeight + 28)
                .opacity(voice.isActive ? 0 : 1)
                .allowsHitTesting(false)
            HeaderPebble(mood: mood, size: Self.voicePebble, energy: voice.isListening ? voice.level : 0,
                         messages: chat.messages.count, agent: chat.agent, framed: !voice.isActive)
                .scaleEffect(voice.isActive ? 1 : Self.headerPebble / Self.voicePebble, anchor: .top)
                // level with the buttons
                .offset(y: voice.isActive ? 40 : 0)
                .frame(maxWidth: .infinity)
                .frame(height: voice.isActive ? Self.voiceHeader : Self.headerHeight, alignment: .top)
                .opacity(isEmpty && !voice.isActive && !greets ? 0 : 1)
                // In a voice chat, tapping Pebble while it listens sends what you said without waiting for the pause;
                // elsewhere it opens who it is and what it did, as Muse's avatar does.
                .simultaneousGesture(TapGesture().onEnded {
                    if voice.isActive {
                        if voice.phase == .waiting || voice.phase == .hearing { voice.sendNow() }
                    } else if settings.isConfigured, !isEmpty || greets {
                        showActivity = true
                    }
                })
            if !voice.isActive {
                buttons.transition(.opacity)
                if !isEmpty || greets {
                    statusPill
                        .padding(.top, Self.headerPebble - 9) // over the frame's foot, as Muse's name sits
                        .transition(.opacity)
                }
            }
        }
    }

    /// Under Pebble (2026-12-09, after Meta's Muse): a small tag with its name, or what it's doing while this chat's
    /// reply comes ("Searching the web for …"). A tap opens the agent's sheet (`AgentSheet`), as Pebble does.
    /// (What waits for you is the Today tab's badge and the sheet's second tab; another chat's work, the sheet's state.)
    private var statusPill: some View {
        Button { showActivity = true } label: {
            Text(tag)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(status == nil ? .primary : .secondary)
                .lineLimit(1)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .glass(in: Capsule())
                .contentTransition(.opacity)
                .animation(.easeInOut(duration: 0.25), value: status)
        }
        .buttonStyle(.plain)
        .disabled(!settings.isConfigured)
        .accessibilityLabel([chat.agent.name, status].compactMap { $0 }.joined(separator: ", "))
        .accessibilityHint("Shows what \(chat.agent.name) did, what's waiting and who it is")
    }

    /// The tag's words, as wide as they are: a long step is cut here (a frame with a most width stretched short ones).
    private var tag: String {
        guard let status else { return chat.agent.name }
        return status.count > 32 ? String(status.prefix(31)) + "…" : status
    }

    private var status: String? {
        guard replying else { return nil }
        let here = chat.conversationID ?? "main"
        return chat.liveStep ?? chat.working[here]?.status ?? "Thinking…"
    }

    /// A line tapped in the sheet: its chat ("main" the old shared one, shown as Aide's).
    private func afterActivity() {
        guard let id = openAfterActivity else { return }
        openAfterActivity = nil
        switch id {
        case "main": Task { await chat.talk(to: chat.orchestrator) }
        default: Task { await chat.open(id: id) }
        }
    }

    /// Chat controls on either side of Pebble.
    private var buttons: some View {
        HStack(spacing: 8) {
            if let home {
                headerButton("line.3.horizontal", label: "Chats", action: home.menu)
                    .disabled(!settings.isConfigured)
            } else {
                headerButton("chevron.left", label: "Chats") { dismiss() }
            }
            Spacer()
            // No new chat here, as Muse's main chat: a side chat starts from the sidebar's ✎. The menu: Settings (in
            // the sidebar too, behind its gear, but that was hidden) and Aide's profile.
            Menu {
                Button("Settings", systemImage: "gearshape") { env.showSettings = true }
                Button("About \(chat.agent.name)", systemImage: "info.circle") { showInfo = true }
                    .disabled(!settings.isConfigured)
            } label: {
                headerIcon("ellipsis")
            }
            #if os(macOS)
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .fixedSize()
            #endif
            .buttonStyle(.plain)
            .accessibilityLabel("More")
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
    }

    private func headerButton(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { headerIcon(icon) }
            .buttonStyle(.plain) // the Mac's default is a push button's bezel around the glass
            .accessibilityLabel(label)
    }

    private func headerIcon(_ name: String) -> some View { HeaderIcon(name: name) }

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 12) {
                    if isEmpty { if greets { greeting } else { emptyState } }
                    let stamped = Self.stamped(chat.messages)
                    let reactions = ChatViewModel.reactions(chat.messages)
                    let all = chat.messages.filter { !reactions.folded.contains($0.id) }
                    let shown = Array(all.suffix(shownCount))
                    if all.count > shown.count {
                        Button {
                            let keep = shown.first?.id
                            shownCount += Self.page
                            // Where you were stays where it was, the earlier page above it.
                            DispatchQueue.main.async { if let keep { proxy.scrollTo(keep, anchor: .top) } }
                        } label: {
                            Text("Earlier messages")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(Theme.chip, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .padding(.bottom, 4)
                    }
                    ForEach(shown) { message in
                        VStack(alignment: .leading, spacing: 8) {
                            if stamped.contains(message.id), let at = message.at {
                                TimeStamp(date: at)
                            }
                            // A specialist's post, reply or asks show as Aide's own (2026-12-09): no name over it.
                            if let routine = message.routine {
                                Label(routine.title, systemImage: "alarm")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 2)
                            }
                            if let call = message.call {
                                CallRow(call: call, agent: chat.agent(call.agent))
                            } else {
                                MessageRow(chat: chat, message: message, foldedErrands: chat.errandsAgain(after: message),
                                           reacted: reactions.on[message.id], answer: chat.answer(for: message),
                                           rate: { rating, note in Task { await chat.rate(message, rating, note: note) } },
                                           answered: { yes in Task { await chat.answer(message, yes: yes) } })
                                    .equatable()
                            }
                            if chat.startsWithDigest, message.id == chat.messages.first?.id { digestDetails }
                        }
                        .transition(.asymmetric(insertion: Self.arrives(message), removal: .opacity))
                    }
                    if greetsToday { greeting.padding(.top, 20).transition(.opacity) }
                    if chat.isOpening { TypingBubble(caption: "Getting your digest…") }
                    let draft = chat.liveReply.trimmingCharacters(in: .whitespacesAndNewlines)
                    if chat.isSending, !draft.isEmpty, !chat.liveHolds {
                        HStack(spacing: 0) {
                            RichText(text: draft, isError: false).replyBubble()
                            Spacer(minLength: 24)
                        }
                    }
                    if chat.isSending, let step = chat.liveStep {
                        // A tool is running: the header says what, under Aide's name (2026-12-10: said here too, it
                        // was twice); only the dots here.
                        TypingBubble(spoken: step)
                            .transition(.opacity)
                        if let page = chat.livePage { BrowsedPage(jpeg: page).transition(.opacity) }
                    } else if chat.isSending, draft.isEmpty, chat.liveTeam.last?.from != chat.orchestrator.id {
                        // While an agent works on its answer, the thread shows it thinking instead.
                        TypingBubble()
                    }
                    ForEach(chat.queued) { waiting in
                        QueuedRow(waiting: waiting, message: chat.row(for: waiting), offline: chat.isOffline,
                                  edit: { edit(waiting) }, remove: { chat.unqueue(waiting.id) },
                                  retry: { chat.retry(waiting.id) })
                            .transition(.opacity.combined(with: .offset(y: 10)))
                    }
                    if chat.isOffline, !chat.queued.isEmpty {
                        // The app's own line, not the model's (#80).
                        HStack {
                            Text("\(chat.agent.name)'s offline right now. I'll send this as soon as it's back.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 32)
                        }
                        .padding(.horizontal, 2)
                        .transition(.opacity)
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .pageColumn(MessageBoxGlass.column + 16)
                .animation(!Self.added(drawn, chat.messages.map(\.id)) ? nil
                           : chat.messages.last.map(Self.isWeather) == true ? .spring(response: 0.5, dampingFraction: 0.68)
                           : .easeOut(duration: 0.28), value: chat.messages)
                .animation(.easeOut(duration: 0.2), value: chat.queued)
            }
            .scrollDismissesKeyboard(.immediately)
            .contentMargins(.top, Self.headerHeight, for: .scrollContent) // starts below Pebble, scrolls under it
            #if os(macOS)
            // The Mac's hard edge blurred a block of the chat well above a tall bar (the Confirm card, 2026-12-14).
            .modifier(SoftBottomEdge())
            #endif
            .defaultScrollAnchor(isEmpty ? (greets ? .top : .center) : .bottom)
            .onTapGesture { composerFocused = false }
            .onChange(of: chat.messages) { old, new in
                let ids = new.map(\.id)
                if Self.added(old.map(\.id), ids) {
                    scrollToBottom(proxy)
                } else {
                    var still = Transaction()
                    still.disablesAnimations = true
                    withTransaction(still) { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                drawn = ids
            }
            .onAppear { drawn = chat.messages.map(\.id) }
            .onChange(of: chat.conversationID) { _, _ in shownCount = Self.first }
            .onChange(of: chat.pending) { _, _ in scrollToBottom(proxy) }
            .onChange(of: chat.queued.count) { _, _ in scrollToBottom(proxy) }
            .onChange(of: chat.liveTeam) { _, _ in scrollToBottom(proxy) }
            .onChange(of: chat.liveReply) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: chat.liveStep) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: chat.livePage) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: chat.isSending) { _, sending in
                scrollToBottom(proxy)
                if !sending, chat.messages.last?.role == .assistant, chat.messages.last?.isError == false {
                    justReplied = true
                    Task { try? await Task.sleep(for: .seconds(2)); justReplied = false }
                }
            }
        }
    }

    /// The messages that get the time over them, as in Messages: the first, and any after half an hour's quiet.
    static func stamped(_ messages: [ChatViewModel.Message]) -> Set<UUID> {
        var out = Set<UUID>()
        var last: Date?
        for message in messages {
            guard let at = message.at else { continue }
            if last.map({ at.timeIntervalSince($0) >= 30 * 60 }) ?? true { out.insert(message.id) }
            last = at
        }
        return out
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }
    }

    /// Under Pebble's digest greeting: the cards it was written from.
    private var digestDetails: some View {
        Button {
            digest.kind = DigestViewModel.Kind(rawValue: chat.openedDigest ?? ChatViewModel.digestKind()) ?? .wake
            digest.isPresented = true
        } label: {
            Label("Details", systemImage: "sun.horizon")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(Theme.chip, in: Capsule())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 2)
    }

    /// Pebble big in the middle, what to say, and a few ways to start.
    private var emptyState: some View {
        VStack(spacing: 20) {
            LivePebble(mood: mood, size: 120, figure: chat.agent.figure, tint: chat.agent.tint)
                .allowsHitTesting(false)
            if settings.isConfigured {
                // The digest lives behind the sun button, so a new chat starts clean.
                if let error = chat.loadError {
                    Text(error).font(.title3.weight(.medium))
                } else if chat.agent.orchestrator {
                    Text("What can I do for you?").font(.title3.weight(.semibold))
                } else {
                    VStack(spacing: 4) {
                        Text(chat.agent.name).font(.title3.weight(.semibold))
                        Text(chat.agent.role).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                VStack(spacing: 8) {
                    ForEach(chat.agent.starters.isEmpty && chat.agent.orchestrator ? Agent.aide.starters : chat.agent.starters,
                            id: \.self) { starter in
                        suggestion(starter, send: !starter.hasSuffix(" "))
                    }
                }
            } else {
                Text("Add your server token in Settings to start.").foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .padding(.top, 24)
    }

    /// The home page's blank chat with Aide: the day (the briefing, habits, what's waiting) and a few ways to start,
    /// down the left like the rest of the chat.
    @ViewBuilder private var greeting: some View {
        if let home {
            VStack(alignment: .leading, spacing: 18) {
                Greeting(waiting: home.waiting)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(chat.agent.starters.isEmpty ? Agent.aide.starters : chat.agent.starters, id: \.self) { starter in
                        suggestion(starter, send: !starter.hasSuffix(" "))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func suggestion(_ text: String, send: Bool) -> some View {
        Button {
            if send { Task { await chat.send(text) } } else { draft = text; composerFocused = true }
        } label: {
            Text(text.trimmingCharacters(in: .whitespaces) + (send ? "" : "…"))
                .font(.subheadline)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(Theme.chip, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    /// The message box: Talk starts a voice chat while it's empty, send once there's something to send. Photos to
    /// send sit above it.
    private var composer: some View {
        VStack(spacing: 0) {
            let typed = SlashCommand.matches(draft, in: commands)
            if !typed.isEmpty {
                SlashCommandList(commands: typed, tint: chat.agent.tint, pick: pick)
                    .transition(.opacity.combined(with: .offset(y: 6)))
            }
            if !photos.isEmpty || !files.isEmpty { photoStrip }
            MessageBox("Message \(chat.agent.name)", text: $draft, focused: $composerFocused, reset: sent,
                       tint: chat.agent.tint, onReturn: { if canSend { sendDraft() } },
                       leading: AnyView(attachMenu)) {
                // As in Muse and Messages: the microphone until there's something to send, then Send in its place.
                if !voice.isActive, !canSend || dictation.isActive { DictateButton(insert: dictated) }
                sendOrTalk
            }
        }
        .animation(.easeOut(duration: 0.2), value: photos)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: files)
        .animation(.easeOut(duration: 0.15), value: SlashCommand.matches(draft, in: commands).map(\.name))
    }

    /// What "/" offers in this chat (SlashCommands.swift).
    private var commands: [SlashCommand] {
        var list = [SlashCommand(name: "new", summary: "New chat with \(chat.agent.name)", icon: "square.and.pencil") { _ in
            Task { await chat.startChat(with: chat.agent) }
        }]
        for agent in chat.agents {
            list.append(SlashCommand(name: agent.name.lowercased(), summary: "New chat with \(agent.name)",
                                     icon: "bubble.left", takesText: true) { text in
                Task {
                    await chat.startChat(with: agent)
                    if !text.isEmpty { await chat.send(text) }
                }
            })
        }
        list.append(SlashCommand(name: "chats", summary: "Past chats with \(chat.agent.name)",
                                 icon: "clock.arrow.circlepath") { _ in showPastChats = true })
        if chat.conversationID != nil {
            list.append(SlashCommand(name: "think", summary: chat.smart ? "Back to the usual model" : "Think harder here",
                                     icon: "brain") { _ in Task { await chat.setSmart(!chat.smart) } })
        }
        if !env.talkOff {
            list.append(SlashCommand(name: "voice", summary: "Talk instead of typing", icon: "waveform") { _ in
                Task { await voice.toggle() }
            })
        }
        if !chat.pending.isEmpty {
            list.append(SlashCommand(name: "confirm", summary: "Do what's waiting", icon: "checkmark.circle") { _ in
                Task { await chat.confirm() }
            })
            list.append(SlashCommand(name: "cancel", summary: "Drop what's waiting", icon: "xmark.circle") { _ in
                Task { await chat.cancel() }
            })
        }
        if let course = chat.course {
            list.append(SlashCommand(name: "quiz", summary: "Study \(course.name ?? "this course")", icon: "rectangle.stack") { _ in
                studying = StudyTarget(course: course.id, name: course.name)
            })
            list.append(SlashCommand(name: "practice", summary: "A practice exam", icon: "doc.text") { _ in
                showPractice = true
            })
        }
        list.append(SlashCommand(name: "routines", summary: "\(chat.agent.name)'s routines", icon: "alarm") { _ in
            showRoutines = true
        })
        list.append(SlashCommand(name: "copy", summary: "Copy this chat as text", icon: "doc.on.doc") { _ in
            UIPasteboard.general.string = chat.transcriptText
        })
        if chat.messages.contains(where: { $0.serverID != nil }) {
            list.append(SlashCommand(name: "report", summary: "👎 the last reply, saying what went wrong",
                                     icon: "hand.thumbsdown", takesText: true) { text in
                Task { await chat.reportLast(text) }
            })
        }
        return list
    }

    /// A command picked from the list: one that takes text goes into the box to finish, the rest run now.
    private func pick(_ command: SlashCommand) {
        if command.takesText {
            draft = "/\(command.name) "
            composerFocused = true
        } else {
            $draft.clearMessage()
            sent += 1
            command.run("")
        }
    }

    /// Photos picked, taken or dropped on the chat. A packet on its own in Coach's chat: say how much and it's
    /// logged, no model call.
    private func add(_ picked: [PickedPhoto]) {
        if picked.count == 1, photos.isEmpty, let code = picked[0].barcodes.first {
            scanned = ScannedCode(code: code, photo: picked[0])
        } else {
            photos = Array((photos + picked).prefix(maxPhotos))
        }
    }

    /// What the meal camera ended with, once it's gone: shots go into the message, a logged packet's card is in the
    /// chat already.
    private func afterMealCamera() {
        guard let result = mealCameraResult else { return }
        mealCameraResult = nil
        switch result {
        case .photos(let picked): photos = Array((photos + picked).prefix(maxPhotos))
        case .logged: Task { await chat.loadHistory() }
        case .library: showLibrary = true
        case .describe: composerFocused = true
        }
    }

    /// Take a photo or pick some, up to four a message.
    private var attachMenu: some View {
        Menu {
            if chat.agent.id == "coach", MealCamera.isAvailable {
                Button("Take photo", systemImage: "camera") { showMealCamera = true }
            } else if CameraPicker.isAvailable {
                Button("Take photo", systemImage: "camera") { showCamera = true }
            }
            Button("Choose photos", systemImage: "photo.on.rectangle") { showLibrary = true }
            Button("Choose PDF", systemImage: "doc") { showFiles = true }
                .disabled(files.count >= Self.maxFiles)
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 34, height: 34)
                .background(MessageBoxGlass.isOn ? Color.clear : Theme.chip, in: Circle())
        }
        #if os(macOS)
        .menuStyle(.button)
        .buttonStyle(.plain) // no pull-down box or arrow around the plus
        .menuIndicator(.hidden)
        .fixedSize()
        #endif
        .disabled(!settings.isConfigured || (photos.count >= maxPhotos && files.count >= Self.maxFiles))
        .accessibilityLabel("Add photos or a PDF")
    }

    private var photoStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(photos) { photo in
                    Image(uiImage: photo.preview)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(alignment: .topTrailing) {
                            Button { photos.removeAll { $0.id == photo.id } } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 18))
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .black.opacity(0.6))
                            }
                            .buttonStyle(.plain)
                            .padding(3)
                            .accessibilityLabel("Remove photo")
                        }
                        .transition(.scale.combined(with: .opacity))
                }
                ForEach(files) { file in
                    FileChip(name: file.name, pages: file.pages, tint: chat.agent.tint, compact: true)
                        .frame(height: 64)
                        .overlay(alignment: .topTrailing) {
                            Button { files.removeAll { $0.id == file.id } } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 18))
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .black.opacity(0.6))
                            }
                            .buttonStyle(.plain)
                            .padding(3)
                            .accessibilityLabel("Remove \(file.name)")
                        }
                        .transition(.scale(scale: 0.6, anchor: .bottom).combined(with: .opacity))
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
        }
    }

    /// Dictated words into the box, after what's typed there.
    private func dictated(_ text: String) {
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        draft = typed.isEmpty ? text : typed + " " + text
    }

    /// Talk while the box is empty and live calls are on (a voice chat on now can always be stopped); else send.
    @ViewBuilder private var sendOrTalk: some View {
        if showsMic, voice.isActive || !env.talkOff {
            let loading = env.talkLoading && !voice.isActive // just turned on: the voice is still loading
            Button { Task { await voice.toggle() } } label: {
                HStack(spacing: 6) {
                    if loading {
                        ProgressView().controlSize(.small).tint(Theme.onAccent)
                    } else {
                        Image(systemName: voice.isActive ? "stop.fill" : "waveform")
                    }
                    Text("Talk")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.onAccent)
                .padding(.horizontal, 14)
                .frame(height: 34)
                .tintedGlass(Theme.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(dictation.isActive || loading)
            .opacity(dictation.isActive || loading ? 0.4 : 1)
            .accessibilityLabel(voice.isActive ? "Stop voice chat" : loading ? "Voice loading" : "Talk to \(chat.agent.name)")
        } else if canSend, !dictation.isActive {
            SendButton(enabled: true, action: sendDraft)
                .transition(.scale.combined(with: .opacity))
        }
    }

    private func sendDraft() {
        if photos.isEmpty, files.isEmpty, let typed = SlashCommand.parse(draft, in: commands) {
            $draft.clearMessage()
            sent += 1
            typed.0.run(typed.1)
            return
        }
        let text = draft, sending = photos, sendingFiles = files
        $draft.clearMessage()
        sent += 1
        photos = []
        files = []
        Task { await chat.send(text, photos: sending, files: sendingFiles) }
    }

    /// A waiting message back into the message box, out of the queue.
    private func edit(_ waiting: Outgoing) {
        guard let waiting = chat.unqueue(waiting.id) else { return }
        draft = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? waiting.text : draft + "\n" + waiting.text
        photos = Array((photos + waiting.photos).prefix(maxPhotos))
        files = Array((files + waiting.files).prefix(Self.maxFiles))
        composerFocused = true
    }

    /// An empty message box offers the microphone instead of send.
    private var showsMic: Bool {
        settings.isConfigured && !chat.isSending && !chat.isOpening
            && (voice.isActive || (draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && photos.isEmpty
                                   && files.isEmpty))
    }

    /// While a reply is on its way a message can still be sent: it waits and goes after it (#69).
    private var canSend: Bool {
        settings.isConfigured
            && (!draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !photos.isEmpty || !files.isEmpty)
    }
}

/// A rounded box with the text and, at its bottom right, its buttons. Shared by every chat.
struct MessageBox<Buttons: View>: View {
    let placeholder: String
    @Binding var text: String
    var focused: FocusState<Bool>.Binding
    /// Changed by the chat on every send: the text field is made anew, so the keyboard has nothing left to write a
    /// pending prediction or autocorrection back into (it put the sent message back in the box).
    var reset = 0
    /// The agent's colour, a hint of it in the glass and a soft glow under the box.
    var tint: Color = Theme.accent
    /// Return on the Mac sends (Option-, Shift- or Cmd-Return starts a new line); on the phone Return is a new line.
    var onReturn: (() -> Void)?
    /// At the box's start, before the text (the main chat's +, as Muse and Messages have it).
    var leading: AnyView?
    let buttons: Buttons
    /// Which box this is, so dictation started from its microphone shows its waveform here only.
    @State private var boxID = UUID()

    init(_ placeholder: String, text: Binding<String>, focused: FocusState<Bool>.Binding, reset: Int = 0,
         tint: Color = Theme.accent, onReturn: (() -> Void)? = nil, leading: AnyView? = nil,
         @ViewBuilder buttons: () -> Buttons) {
        self.placeholder = placeholder
        self.leading = leading
        _text = text
        self.focused = focused
        self.reset = reset
        self.tint = tint
        self.onReturn = onReturn
        self.buttons = buttons()
    }

    var body: some View {
        let _ = PerfLog.body("MessageBox")
        HStack(alignment: .bottom, spacing: 8) {
            if let leading { leading.environment(\.messageBoxID, boxID) }
            TextField(placeholder, text: $text, axis: .vertical)
                .font(Theme.chatText)
                .textFieldStyle(.plain) // the box is the field; no bezel of its own inside it on the Mac
                .lineLimit(1...6)
                .focused(focused)
                #if os(macOS)
                .onSubmit { onReturn?() }
                .onKeyPress(.return, phases: .down) { press in
                    // Shift-, Cmd- or Cmd-Shift-Return: a new line at the cursor, as Option-Return makes.
                    guard !press.modifiers.isDisjoint(with: [.shift, .command]) else { return .ignored }
                    NSApp.sendAction(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), to: nil, from: nil)
                    return .handled
                }
                #endif
                .id(reset)
                .padding(.leading, leading == nil ? 8 : 0)
                .padding(.vertical, 7)
                .dictationWave(in: boxID)
            buttons.environment(\.messageBoxID, boxID)
        }
        .padding(7)
        .messageBoxSurface(tint, focused: focused.wrappedValue)
        .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .onTapGesture { focused.wrappedValue = true } // the whole box, not just the line of text
        .onChange(of: reset) {
            guard focused.wrappedValue else { return }
            Task { @MainActor in focused.wrappedValue = true } // the keyboard stays, on the new field
        }
        // No background of its own around the box: the page's shows through, and an opaque band here would fade
        // out over the voice panel's End button as a visible stripe.
        #if os(macOS)
        .frame(maxWidth: MessageBoxGlass.column) // floating in the middle, as the messages above it
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 16)
        #else
        .padding(.horizontal, 16) // in from the edges as far as Muse's
        .padding(.vertical, 8)
        #endif
    }
}

extension EnvironmentValues {
    /// The message box a button is in (`MessageBox`), for dictation's waveform.
    @Entry var messageBoxID: UUID?
}

private extension View {
    /// While this box's dictation records, and while it's written down, the text gives way to the voice (#87).
    func dictationWave(in box: UUID) -> some View { modifier(DictationCover(box: box)) }
}

private struct DictationCover: ViewModifier {
    @EnvironmentObject private var dictation: Dictation
    let box: UUID

    func body(content: Content) -> some View {
        let showing = dictation.state != .idle && dictation.box == box
        content
            .opacity(showing ? 0 : 1)
            .overlay {
                if showing {
                    DictationWave(recording: dictation.state == .recording)
                        .padding(.leading, 8)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: showing)
    }
}

/// A red dot, the time, and the voice as bars coming in from the right, one every tenth of a second, like a voice
/// note. Flat while it hears nothing. Frozen and dimmed while it's written down.
private struct DictationWave: View {
    @EnvironmentObject private var dictation: Dictation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let recording: Bool

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Color.red)
                .frame(width: 7, height: 7)
                .opacity(recording ? 1 : 0)
            Text(clock)
                .font(.subheadline.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            TimelineView(.animation(paused: !recording || reduceMotion)) { timeline in
                let meter = dictation.meter
                let bars = meter.bars, count = meter.count // read here, so a new bar redraws it when paused too
                Canvas { context, size in draw(bars, count: count, in: context, size: size, at: timeline.date) }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 24)
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.12)],
                                 startPoint: .leading, endPoint: .trailing))
            .opacity(recording ? 1 : 0.4)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(recording ? "Recording, \(clock)" : "Writing it down")
    }

    private var clock: String {
        let s = Int(dictation.meter.elapsed)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    private static let width: CGFloat = 3, gap: CGFloat = 2

    /// Bar `i` comes in at the right edge when it's due (`Meter.started`) and moves left one step every
    /// `barEvery`, at a steady pace, whenever the timer delivered it; bars before the start are flat and faint.
    private func draw(_ bars: [CGFloat], count: Int, in context: GraphicsContext, size: CGSize, at now: Date) {
        let meter = dictation.meter
        let step = Self.width + Self.gap, low: CGFloat = 3
        let first = count - bars.count // the oldest bar still kept
        // Where the waveform is, in bars since the start. Reduce Motion: a step for each bar, no sliding.
        var at = (meter.stopped ?? now).timeIntervalSince(meter.started) / Dictation.barEvery
        if reduceMotion || meter.stopped != nil { at = Double(count) + 1 }
        at = min(at, Double(count) + 1) // never past a bar not yet here: it waits instead of the gap showing
        var i = Int(at.rounded(.up)) - 1
        while true {
            // Bar i is due at i + 1 and is then just off the right edge; a bar's width on, fully in.
            let x = size.width + Self.gap - CGFloat(at - Double(i + 1)) * step
            guard x + Self.width > 0 else { break }
            let have = i >= first && i < count
            let level = have ? bars[i - first] : 0
            let height = low + level * (size.height - low)
            let bar = CGRect(x: x, y: (size.height - height) / 2, width: Self.width, height: height)
            let ink = i >= 0 ? Color.primary.opacity(0.85) : Color.primary.opacity(0.25)
            context.fill(Path(roundedRect: bar, cornerRadius: Self.width / 2), with: .color(ink))
            i -= 1
        }
    }
}

enum MessageBoxGlass {
    /// Liquid Glass where the system has it: the messages show through as they scroll under the box.
    static var isOn: Bool {
        if #available(iOS 26, macOS 26, *) { return true } else { return false }
    }
    /// The chat's column on the Mac: the messages and the box under them.
    static let column: CGFloat = 780
}

private extension View {
    @ViewBuilder func messageBoxSurface(_ tint: Color, focused: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        if #available(iOS 26, macOS 26, *) {
            // The system's own glass, untinted, as Muse's box (2026-12-09: the agent's colour in it read as a milky
            // grey, and no glow under it).
            glassEffect(.regular.interactive(), in: shape)
        } else {
            background(Theme.card, in: shape).overlay(shape.stroke(Theme.line, lineWidth: 0.5))
        }
    }
}

private extension View {
    /// Send: accent glass once there's something to send, plain glass (or the chip) before.
    @ViewBuilder func sendSurface(_ enabled: Bool) -> some View {
        if enabled {
            tintedGlass(Theme.accent, in: Circle())
        } else if MessageBoxGlass.isOn {
            glass(in: Circle())
        } else {
            background(Theme.chip, in: Circle())
        }
    }
}

extension Binding where Value == String {
    /// Empties a message box after sending. The keyboard can write a pending autocorrection or predicted word back
    /// into the box just after it's cleared, so the message seemed to stay there: it's cleared once more a moment later.
    @MainActor func clearMessage() {
        wrappedValue = ""
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            wrappedValue = ""
        }
    }
}

/// The round send button in a message box.
/// The microphone in a message box: dictation (Support/Dictation.swift). Tap, talk, tap again: the words go into the
/// box to edit and send. While it records it's a stop button that pulses with your voice (the box shows the
/// waveform, `DictationWave`); then a spinner.
struct DictateButton: View {
    @EnvironmentObject private var dictation: Dictation
    @Environment(\.messageBoxID) private var box
    let insert: (String) -> Void

    var body: some View {
        Button {
            Task {
                switch dictation.state {
                case .idle: await dictation.start(in: box)
                case .recording: if let text = await dictation.stop() { insert(text) }
                case .transcribing: break
                }
            }
        } label: {
            ZStack {
                switch dictation.state {
                case .idle:
                    Image(systemName: "mic")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.primary)
                case .recording:
                    Circle()
                        .fill(Color.red.opacity(0.18))
                        .scaleEffect(0.75 + dictation.meter.level * 0.35)
                    Image(systemName: "stop.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.red)
                case .transcribing:
                    ProgressView().controlSize(.small)
                }
            }
            .frame(width: 34, height: 34)
            .contentShape(Circle())
            .animation(.easeOut(duration: 0.1), value: dictation.meter.level)
        }
        .buttonStyle(.plain)
        .disabled(dictation.state == .transcribing)
        .popover(isPresented: Binding(get: { dictation.error != nil }, set: { if !$0 { dictation.error = nil } })) {
            Text(dictation.error ?? "")
                .font(.footnote)
                .padding(12)
                .presentationCompactAdaptation(.popover)
        }
        .onAppear { dictation.onLimit = insert }
        .onDisappear { dictation.cancel() }
        .accessibilityLabel(label)
    }

    private var label: String {
        switch dictation.state {
        case .idle: "Dictate"
        case .recording: "Stop dictating"
        case .transcribing: "Writing it down"
        }
    }
}

struct SendButton: View {
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.up")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(enabled ? AnyShapeStyle(Theme.onAccent) : AnyShapeStyle(.tertiary))
                .frame(width: 34, height: 34)
                .sendSurface(enabled)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityLabel("Send")
    }
}

/// Your messages sit in soft grey bubbles; the reply is plain text on the page, like Pebble speaking, with copy
/// and share underneath.
/// A voice call in the chat: who, when and how long. What was said in it is in the messages after it.
private struct CallRow: View {
    let call: VoiceCall
    let agent: Agent

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "phone.fill")
            Text("Call with \(agent.name) · \(call.length)")
            if let started = call.started {
                Text(started, format: .dateTime.hour().minute()).foregroundStyle(.tertiary)
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.quaternary.opacity(0.6), in: Capsule())
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

/// The time over a message after a pause: "18:13" today, "Yesterday 18:13", "Monday 18:13", "7 Dec, 18:13".
private struct TimeStamp: View {
    let date: Date

    var body: some View {
        Text(Self.label(date))
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.top, 6)
    }

    static func label(_ date: Date) -> String {
        let cal = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if cal.isDateInToday(date) { return time }
        if cal.isDateInYesterday(date) { return "Yesterday \(time)" }
        if let days = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: .now)).day,
           days < 7 {
            return "\(date.formatted(.dateTime.weekday(.wide))) \(time)"
        }
        return "\(date.formatted(.dateTime.day().month(.abbreviated))), \(time)"
    }
}

/// Equatable, and the chat model held without observing it (2026-12-14): each streamed word and each tab switch
/// redrew every row of the chat (75 a time in the performance log); now a row redraws only when what it shows changes.
private struct MessageRow: View, Equatable {
    /// For the weather's menu items only. Not observed.
    var chat: ChatViewModel?
    let message: ChatViewModel.Message
    var foldedErrands: Set<Int> = []
    /// The 👍 or 👎 that answered it (#60), on its corner.
    var reacted: String?
    /// What 👍/👎 do on it now, when they answer it rather than rate it (#60).
    var answer: ChatViewModel.Answer?
    /// 👍/👎 (a rating, or nil to take it back, and a note): the turn is kept for the developer to look at.
    var rate: ((String?, String?) -> Void)?
    /// 👍 (true) or 👎 as the answer to it.
    var answered: ((Bool) -> Void)?
    @State private var copied = false
    @State private var askingNote = false
    @State private var note = ""

    static func == (a: Self, b: Self) -> Bool {
        a.message == b.message && a.foldedErrands == b.foldedErrands && a.reacted == b.reacted && a.answer == b.answer
            && a.chat === b.chat
    }

    /// A weather reply's one line goes in its card, not in a bubble over it (2026-12-10).
    private var saidInCard: Bool {
        !message.isError && SkyCard.holds(message.text)
            && message.attachments.contains { if case .weather = $0 { true } else { false } }
    }

    var body: some View {
        let _ = PerfLog.body("MessageRow")
        if message.role == .user {
            HStack {
                Spacer(minLength: 56)
                VStack(alignment: .trailing, spacing: 6) {
                    if !message.photos.isEmpty || !message.localPhotos.isEmpty { MessagePhotos(message: message) }
                    if !message.files.isEmpty { MessageFiles(files: message.files) }
                    if !message.text.isEmpty {
                        Text(message.text.markdown)
                            .textSelection(.enabled)
                            .font(Theme.chatText)
                            .lineSpacing(2)
                            .foregroundStyle(Theme.userBubbleText)
                            .padding(.horizontal, 16).padding(.vertical, 11)
                            .background(Theme.userBubble, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                    }
                }
            }
        } else if let thread = message.attachments.lazy.compactMap({ a -> AskThread? in
            if case .ask(let t) = a { return t } else { return nil }
        }).first {
            AskEntryCard(thread: thread) // the thread written out is for Professor; folded here (#64)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if !message.text.isEmpty && !saidInCard {
                    HStack(spacing: 0) {
                        RichText(text: message.text, isError: message.isError)
                            .replyBubble()
                            #if os(iOS)
                            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 20, style: .continuous))
                            #endif
                            .contextMenu { if !message.isError { menu } }
                            .overlay(alignment: .bottomTrailing) { rating }
                        Spacer(minLength: 24)
                    }
                }
                ForEach(Array(message.attachments.enumerated()), id: \.offset) { _, attachment in
                    if saidInCard, case .weather = attachment {
                        HStack(spacing: 0) { // as wide as a reply bubble at its widest: 40 pt free on the right with the list's 16 (Muse's, measured 2026-12-21)
                            AttachmentCard(attachment: attachment, said: message.text, noteInside: true)
                                #if os(iOS)
                                .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 20, style: .continuous))
                                #endif
                                .contextMenu { menu }
                                .overlay(alignment: .bottomTrailing) { rating }
                            Spacer(minLength: 24)
                        }
                    } else if case .weather = attachment {
                        HStack(spacing: 0) {
                            AttachmentCard(attachment: attachment, foldedErrands: foldedErrands, said: message.text)
                            Spacer(minLength: 24)
                        }
                    } else {
                        AttachmentCard(attachment: attachment, foldedErrands: foldedErrands, said: message.text)
                    }
                }
            }
            .sensoryFeedback(.success, trigger: copied) { _, now in now }
            .sensoryFeedback(.selection, trigger: message.feedback)
            .sheet(isPresented: $askingNote) {
                FeedbackNoteSheet(note: $note) { text in
                    if let text { rate?("down", text) }
                    note = ""
                }
            }
        }
    }

    /// Long-press (right-click on the Mac): Copy, Share and the rating, as Muse and Messages keep them off the page.
    @ViewBuilder private var menu: some View {
        if let weather = message.attachments.lazy.compactMap({ a -> DigestWeather? in
            if case .weather(let days) = a { return days.first } else { return nil }
        }).first {
            Button { chat?.weatherShow = .init(weather) } label: { Label("Play the weather", systemImage: "play.fill") }
            Button { chat?.playEverySky() } label: { Label("Play every sky", systemImage: "cloud.sun.rain") }
            Divider()
        }
        Button {
            UIPasteboard.general.string = message.text
            copied = true
            Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
        } label: {
            Label("Copy", systemImage: "doc.on.doc")
        }
        ShareLink(item: message.text) { Label("Share", systemImage: "square.and.arrow.up") }
        if let answer, let answered {
            Divider()
            Button { answered(true) } label: {
                Label(answer == .confirm ? "Confirm" : "Yes", systemImage: "hand.thumbsup")
            }
            Button { answered(false) } label: {
                Label(answer == .confirm ? "Cancel" : "No", systemImage: "hand.thumbsdown")
            }
        } else if let rate, message.serverID != nil {
            Divider()
            thumb("up", rate)
            thumb("down", rate)
        }
    }

    /// A rated or answered reply's 👍 or 👎, on the bubble's corner like a reaction in Messages.
    @ViewBuilder private var rating: some View {
        let up = reacted.map { $0 == "👍" } ?? message.feedback.map { $0 == "up" }
        if let up {
            Image(systemName: up ? "hand.thumbsup.fill" : "hand.thumbsdown.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
                .background(Theme.replyBubble, in: Circle())
                .overlay(Circle().stroke(Theme.background, lineWidth: 2))
                .offset(x: 8, y: 10)
                .accessibilityLabel(reacted != nil ? (up ? "Answered yes" : "Answered no")
                                    : (up ? "Rated good" : "Rated bad"))
        }
    }

    /// 👍 or 👎: choosing the chosen one again takes it back; 👎 asks what went wrong (optional).
    private func thumb(_ rating: String, _ rate: @escaping (String?, String?) -> Void) -> some View {
        let chosen = message.feedback == rating
        let icon = rating == "up" ? "hand.thumbsup" : "hand.thumbsdown"
        return Button {
            if chosen {
                rate(nil, nil)
            } else {
                rate(rating, nil)
                if rating == "down" { askingNote = true }
            }
        } label: {
            Label(chosen ? (rating == "up" ? "Rated good" : "Rated bad") : (rating == "up" ? "Good reply" : "Bad reply"),
                  systemImage: chosen ? icon + ".fill" : icon)
        }
    }
}

extension View {
    /// An agent's words in a grey bubble (2026-12-09, after Meta's Muse).
    func replyBubble() -> some View {
        font(Theme.chatText)
            .padding(.horizontal, 16).padding(.vertical, 11)
            .background(Theme.replyBubble, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

/// After 👎: what went wrong, in a box big enough to say it (optional; Skip keeps the 👎 without a note).
private struct FeedbackNoteSheet: View {
    @Binding var note: String
    let done: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("The whole turn is saved for review, with what you write here.")
                    .font(.subheadline).foregroundStyle(.secondary)
                TextEditor(text: $note)
                    .focused($focused)
                    .scrollContentBackground(.hidden)
                    .padding(10)
                    .frame(minHeight: 160)
                    .background(Theme.chip, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(alignment: .topLeading) {
                        if note.isEmpty {
                            Text("What should it have said or done?")
                                .foregroundStyle(.tertiary).padding(.horizontal, 15).padding(.vertical, 18)
                                .allowsHitTesting(false)
                        }
                    }
                Spacer(minLength: 0)
            }
            .padding(16)
            .navigationTitle("What went wrong?")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Skip") { done(nil); dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") { done(note.trimmingCharacters(in: .whitespacesAndNewlines)); dismiss() }
                        .disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onAppear { focused = true }
    }
}

/// The PDFs you sent with a message, above its text: a chip each, opening the PDF once it's on the server.
private struct MessageFiles: View {
    let files: [StudyFile]
    @Environment(\.openChatFile) private var open

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            ForEach(files) { file in
                let sent = file.id.hasPrefix("f_")
                Button { if sent { open(file) } } label: {
                    FileChip(name: file.name, pages: file.pages, tint: Theme.accent)
                }
                .buttonStyle(.plain)
                .disabled(!sent)
                .accessibilityHint(sent ? "Opens the PDF" : "")
            }
        }
    }
}

extension EnvironmentValues {
    /// Opens a PDF sent in the chat (its sheet is the chat's).
    @Entry var openChatFile: (StudyFile) -> Void = { _ in }
}

/// A PDF as a small card: its icon, its name and how many pages.
struct FileChip: View {
    let name: String
    let pages: Int?
    var tint: Color = Theme.accent
    /// In the strip above the message box: a 64 pt tall tile.
    var compact = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text.fill")
                .font(.system(size: compact ? 20 : 18))
                .foregroundStyle(tint)
                .frame(width: 34, height: 34)
                .background(tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(compact ? 2 : 1)
                    .truncationMode(.middle)
                    .foregroundStyle(.primary)
                Text(pages.map { "PDF · \($0) page\($0 == 1 ? "" : "s")" } ?? "PDF")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.leading)
        .padding(.leading, 10).padding(.trailing, 14).padding(.vertical, 8)
        .frame(maxWidth: compact ? 220 : 260, minHeight: compact ? 64 : nil, alignment: .leading)
        .background(Theme.chip, in: RoundedRectangle(cornerRadius: compact ? 12 : 16, style: .continuous))
    }
}

/// The photos you sent with a message, above its text: one at its own shape, more as squares two by two.
private struct MessagePhotos: View {
    let message: ChatViewModel.Message

    private static let width: CGFloat = 220

    /// The ones sent from here show from memory; the rest come from the server.
    private var items: [(id: String?, local: Data?)] {
        message.localPhotos.isEmpty ? message.photos.map { ($0, nil) } : message.localPhotos.map { (nil, $0) }
    }

    var body: some View {
        let items = items
        if items.count == 1 {
            ServerPhoto(id: items[0].id, local: items[0].local, fit: true)
                .frame(maxWidth: Self.width, maxHeight: 300)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        } else {
            let side = (Self.width - 4) / 2
            LazyVGrid(columns: [GridItem(.fixed(side), spacing: 4), GridItem(.fixed(side), spacing: 4)], spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    ServerPhoto(id: item.id, local: item.local)
                        .frame(width: side, height: side)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
            .frame(width: Self.width)
        }
    }
}

/// The reminders, events, meals, departures, routes or study files a reply was about, as a card: reminders tick off right
/// here, events show on a week, files open, a notebook proposal is answered. A long list shows its first few until you ask for the rest.
/// Buttons to pages of the app that an agent put under its reply (`open_page`). Nothing opens until one is tapped.
struct OpenLinksCard: View {
    let links: [OpenLink]
    @EnvironmentObject private var push: PushService

    var body: some View {
        VStack(spacing: 8) {
            ForEach(links) { link in
                Button {
                    if let url = URL(string: link.url), let route = PushRoute(url: url) { push.route = route }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: link.systemImage)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                            .frame(width: 28)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(link.title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                            if let subtitle = link.subtitle {
                                Text(subtitle).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        .multilineTextAlignment(.leading)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .card(padding: 14)
                    .contentShape(Rectangle())
                }
                .buttonStyle(CardPress())
                .accessibilityHint("Opens \(link.title)")
            }
        }
    }
}

struct AttachmentCard: View {
    let attachment: Attachment
    /// Errands shown again further down: left out here, so each errand is one card, the newest.
    var foldedErrands: Set<Int> = []
    /// The message's text above the card (an errand's question is said there, not again in its card).
    var said: String = ""
    /// The weather card says `said` itself (`MessageRow.saidInCard`), on its first day.
    var noteInside = false
    @EnvironmentObject private var chat: ChatViewModel
    @State private var expanded = false
    private static let fold = 5

    var body: some View {
        switch attachment {
        case .reminders(let all):
            let reminders = all.filter { !$0.deleted } // deleted since the reply
            if !reminders.isEmpty { card(reminders.count) { ReminderRows(reminders: shown(reminders)) } }
        case .events(let events):
            card { EventWeekCard(events: events) }
        case .meals(let meals):
            if !meals.isEmpty { card(meals.count) { ForEach(shown(meals)) { MealRow(meal: $0) } } }
        case .departures(let boards):
            VStack(spacing: 10) { ForEach(boards) { DeparturesCard(board: $0) } }
        case .routes(let routes):
            VStack(spacing: 10) { ForEach(routes) { RouteCard(route: $0) } }
        case .files(let files):
            if !files.isEmpty { card { FilesCard(files: files) } }
        case .proposal(let proposal):
            card { ProposalAnswerCard(proposal: proposal) }
        case .ask(let thread):
            AskEntryCard(thread: thread)
        case .errands(let errands):
            let shown = errands.filter { !foldedErrands.contains($0.id) }
            if !shown.isEmpty {
                VStack(spacing: 10) { ForEach(shown) { ErrandCard(errand: $0, said: said) } }
            }
        case .payments(let payments):
            PaymentsCard(payments: payments)
        case .purchases(let purchases):
            VStack(spacing: 10) { ForEach(purchases) { PurchaseCard(purchase: $0) } }
        case .products(let products, let errand, let site):
            if !products.isEmpty {
                ProductsCard(products: products, errand: errand, site: site) { await chat.loadHistory() }
            }
        case .priceWatches(let watches):
            VStack(spacing: 10) {
                ForEach(watches) { w in
                    PriceWatchCard(watch: w, bought: { _ in await chat.loadHistory() })
                }
            }
        case .releases(let releases):
            VStack(spacing: 10) { ForEach(releases) { ReleaseCard(release: $0) } }
        case .videos(let videos):
            VStack(spacing: 10) { ForEach(videos) { VideoCardView(card: $0) } }
        case .quiz(let quiz):
            QuizResultCard(quiz: quiz)
        case .review(let session):
            ReviewStartCard(session: session)
        case .open(let links):
            if !links.isEmpty { OpenLinksCard(links: links) }
        case .charts(let charts):
            VStack(spacing: 10) { ForEach(charts) { ChartCard(chart: $0) } }
        case .weather(let days):
            VStack(spacing: 10) {
                ForEach(Array(days.enumerated()), id: \.element) { i, day in
                    SkyCard(weather: day, note: noteInside && i == 0 ? said : nil)
                }
            }
        case .places(let places):
            if !places.isEmpty { PlacesCarousel(places: places) }
        case .deliveries(let deliveries):
            if !deliveries.isEmpty { DeliveriesCard(deliveries: deliveries) }
        case .undos(let lines):
            if !lines.isEmpty { UndoLines(lines: lines) }
        case .unknown:
            EmptyView()
        }
    }

    /// Folded only when it saves more than a couple of rows.
    private func folds(_ count: Int) -> Bool { count > Self.fold + 2 }

    private func shown<T>(_ items: [T]) -> [T] {
        expanded || !folds(items.count) ? items : Array(items.prefix(Self.fold))
    }

    private func card<Content: View>(_ count: Int = 0, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            content()
            if folds(count) {
                Button { withAnimation(.snappy) { expanded.toggle() } } label: {
                    Label(expanded ? "Show less" : "Show all \(count)", systemImage: expanded ? "chevron.up" : "chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.chip, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

/// A message written while the reply was still coming (#69), dimmed until it goes. Tap or hold for Edit and Don't send.
private struct QueuedRow: View {
    let waiting: Outgoing
    /// The message as a row, its photos read from the device.
    let message: ChatViewModel.Message
    let offline: Bool
    let edit: () -> Void
    let remove: () -> Void
    let retry: () -> Void

    private var label: (String, String) {
        if waiting.failed != nil { return ("Didn't send · tap to try again", "exclamationmark.circle") }
        return offline ? ("Waiting to send", "wifi.slash") : ("Waiting", "clock")
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Menu {
                if waiting.failed != nil { Button("Try again", systemImage: "arrow.clockwise", action: retry) }
                Button("Edit", systemImage: "pencil", action: edit)
                Button("Don't send", systemImage: "trash", role: .destructive, action: remove)
            } label: {
                MessageRow(message: message)
                    .opacity(0.5)
            }
            .buttonStyle(.plain)
            #if os(macOS)
            .menuStyle(.button)
            .menuIndicator(.hidden)
            #endif
            Label(label.0, systemImage: label.1)
                .font(.caption2.weight(.medium))
                .foregroundStyle(waiting.failed != nil ? AnyShapeStyle(.red) : AnyShapeStyle(.tertiary))
                .padding(.trailing, 4)
            if let why = waiting.failed {
                Text(why)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .padding(.trailing, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label.0): \(waiting.text)")
        .accessibilityAction(named: "Edit", edit)
        .accessibilityAction(named: "Don't send", remove)
    }
}

/// A reply on its way, as in Messages (2026-12-10): three dots in a grey reply bubble, rising and brightening one
/// after another; what Aide is at (a step: a search, the sites it reads) in small type under it. The words take its
/// place in a bubble of their own as they come.
private struct TypingBubble: View {
    var caption: String?
    /// What VoiceOver says instead of "Aide is writing", with no caption shown.
    var spoken: String?
    private let reduceMotion = false // the dots wave with Reduce Motion on too: still, they looked stuck (2026-12-10)

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            TimelineView(.animation(paused: reduceMotion)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                HStack(spacing: 5) {
                    ForEach(0..<3, id: \.self) { i in
                        let p = reduceMotion ? 0.5 : Self.wave(t, i)
                        Circle()
                            .fill(.secondary)
                            .frame(width: 8, height: 8)
                            .opacity(0.4 + 0.6 * p)
                            .offset(y: -3.5 * p)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 15)
                .background(Theme.replyBubble, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            }
            if let caption {
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.leading, 8)
                    .id(caption)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.easeInOut(duration: 0.2), value: caption)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(caption ?? spoken ?? "Aide is writing")
    }

    /// Each dot's rise, 0…1: a hump every 1.2 s, the next dot 0.15 s behind.
    private static func wave(_ t: TimeInterval, _ i: Int) -> Double {
        let c = (t - Double(i) * 0.15).truncatingRemainder(dividingBy: 1.2) / 1.2
        return c < 0.45 ? sin(c / 0.45 * .pi) : 0
    }
}

/// The page Aide is browsing while it works (#77): the top of what it shows now, small, like a glance at its screen.
private struct BrowsedPage: View {
    let jpeg: Data

    var body: some View {
        HStack {
            if let image = UIImage(data: jpeg) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 150, height: 190, alignment: .top)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.quaternary))
                    .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
                    .id(jpeg.hashValue)
                    .transition(.opacity)
                    .animation(.easeInOut(duration: 0.25), value: jpeg)
            }
            Spacer()
        }
        .padding(.leading, 24)
        .accessibilityLabel("The page Aide is looking at")
    }
}

#if os(macOS)
/// The Mac's hard scroll edge blurred a block of the chat well above a tall bar (the Confirm card, 2026-12-14).
private struct SoftBottomEdge: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26, *) { content.scrollEdgeEffectStyle(.soft, for: .bottom) } else { content }
    }
}
#endif

/// Actions waiting for the user's yes, worded by the server's code rather than the model.
struct PendingCard: View {
    @EnvironmentObject private var chat: ChatViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                if mail != nil { Image(systemName: "envelope") }
                Text(title)
            }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            // A long queue (38 calendar moves, 2026-12-14) scrolls in a few lines' room, or it pushed Confirm, Cancel
            // and the message box out of the window.
            if let mail {
                OutgoingMailView(mail: mail, room: Self.mailRoom)
            } else if chat.pending.count > 5 || hasMail {
                ScrollView {
                    summaries.frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: hasMail ? Self.mailRoom + 60 : 150)
                .scrollIndicators(.visible)
            } else {
                summaries
            }
            HStack(spacing: 10) {
                Button(mail == nil ? "Confirm" : "Send") { Task { await chat.confirm() } }
                    .buttonStyle(AnswerButtonStyle(main: true))
                Button("Cancel", role: .cancel) { Task { await chat.cancel() } }
                    .buttonStyle(AnswerButtonStyle())
            }
            .disabled(chat.isActing || chat.isOffline)
            if chat.isOffline {
                Label("Needs a connection", systemImage: "wifi.slash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(Theme.chip, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.top, 6)
    }

    /// The email, when that's all that waits: drawn as one, with Send.
    private var mail: OutgoingMail? { chat.pending.count == 1 ? chat.pending[0].mail : nil }
    private var hasMail: Bool { chat.pending.contains { $0.mail != nil } }

    private var title: String {
        if let mail { return mail.reply ? "Reply, not sent yet" : "New email, not sent yet" }
        return chat.pending.count == 1 ? "Waiting for your OK" : "\(chat.pending.count) changes waiting for your OK"
    }

    /// The email's text before it scrolls: on the phone the keyboard may be up under it.
    #if os(macOS)
    private static let mailRoom: CGFloat = 340
    #else
    private static let mailRoom: CGFloat = 190
    #endif

    private var summaries: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(chat.pending) { action in
                if let mail = action.mail {
                    OutgoingMailView(mail: mail)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.quaternary))
                } else {
                    Text(action.summary).font(.callout)
                }
            }
        }
    }
}

/// The card's two buttons, half its width each. Drawn here, not the system's prominent one: with the Mac's window behind
/// another, that turned grey under dark words, and Confirm couldn't be read.
private struct AnswerButtonStyle: ButtonStyle {
    var main = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .foregroundStyle(main ? Theme.onAccent : .primary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(main ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.primary.opacity(0.1)),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
            .opacity(!enabled ? 0.4 : configuration.isPressed ? 0.7 : 1)
    }
}

/// The chat's Pebble, bouncing at every touch on screen and every new message. The touch count lives here, not in
/// ChatView: a touch that re-rendered the whole chat would rebuild the ••• menu while it's open, and the menu would
/// drop the tap on its item.
private struct HeaderPebble: View {
    let mood: String
    let size: CGFloat
    let energy: CGFloat
    let messages: Int
    let agent: Agent
    /// In its round frame, as Muse's avatar; not in a voice chat, where it's big.
    var framed = true
    @State private var tapCount = 0

    var body: some View {
        PebbleFrame(agent: agent, mood: mood, size: size, framed: framed, energy: energy,
                    bounceTrigger: tapCount + messages)
            .animation(.easeInOut(duration: 0.3), value: agent.id)
            .background(TouchTracker(tapCount: $tapCount))
    }
}

#if os(iOS)
/// With the navigation bar hidden, UIKit turns off the swipe from the left edge that goes back. This keeps it.
extension UINavigationController: @retroactive UIGestureRecognizerDelegate {
    override open func viewDidLoad() {
        super.viewDidLoad()
        interactivePopGestureRecognizer?.delegate = self
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        viewControllers.count > 1
    }
}
#endif

/// The page fading in from the top, over a blur, so messages dissolve as they slide under Pebble and the buttons.
/// A round glass header button's face.
/// A header button's icon inside a shared glass capsule (`HeaderIcon` is one in a circle of its own).
struct HeaderGlyph: View {
    let name: String
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        Image(systemName: name)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(enabled ? .primary : .tertiary)
            .frame(width: 42, height: 44)
            .contentShape(Rectangle())
    }
}

struct HeaderIcon: View {
    let name: String
    var body: some View {
        Image(systemName: name)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(.primary)
            .frame(width: 44, height: 44)
            .glass(in: Circle())
    }
}

/// Behind a chat's header: the page colour under the status bar, then a blur that thins out, so messages slide
/// softly under the buttons instead of being cut off by a solid band.
struct HeaderBackdrop: View {
    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
                .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.45),
                                             .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
            LinearGradient(stops: [.init(color: Theme.background, location: 0),
                                   .init(color: Theme.background, location: 0.3),
                                   .init(color: Theme.background.opacity(0.8), location: 0.55),
                                   .init(color: Theme.background.opacity(0), location: 1)],
                           startPoint: .top, endPoint: .bottom)
        }
        .allowsHitTesting(false)
    }
}

/// A chat's name in the header, on the same glass as its buttons.
struct HeaderTitle: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 16)
            .frame(height: 44)
            .glass(in: Capsule())
    }
}

/// Under Pebble in a course's chat while its notebook is being written: how many topics are done, filling up as each
/// one finishes (docs/API.md, "Notebook"). Topics take a few minutes each, so the spinner shows it's still going,
/// and the step line which topics are being written.
private struct NotebookBar: View {
    let progress: NotebookProgress
    var step: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Writing the notes").font(.footnote.weight(.semibold))
                Spacer()
                if progress.total > 0 {
                    Text("\(progress.done) of \(progress.total)")
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
            if let step, !step.isEmpty {
                Text(step).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    .contentTransition(.numericText()).animation(.default, value: step)
            }
        }
        .tint(Theme.accent)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Theme.line, lineWidth: 0.5))
        .padding(.horizontal, 16)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Writing the notes, \(progress.done) of \(progress.total) topics done. \(step ?? "")")
    }
}


/// The small changes a reply made at once, a line each with Undo (#61): "Coffee limit set to 3 a day (was 5) · Undo".
/// Undone, it says so; too old (7 days), the button goes.
private struct UndoLines: View {
    let lines: [UndoLine]
    @EnvironmentObject private var chat: ChatViewModel
    @State private var states: [Int: String] = [:]
    @State private var why: [Int: String] = [:]
    @State private var busy: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(lines) { line in
                let state = states[line.id] ?? line.state
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: state == "undone" ? "arrow.uturn.backward.circle.fill" : "checkmark.circle")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(line.text)
                            .strikethrough(state == "undone", color: .secondary)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                        if let why = why[line.id] {
                            Text(why).font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                    Spacer(minLength: 8)
                    if state == "can" {
                        Button("Undo") { Task { await undo(line) } }
                            .font(.footnote.weight(.semibold))
                            .buttonStyle(.borderless)
                            .disabled(busy != nil)
                    } else if state == "undone" {
                        Text("Undone").font(.footnote).foregroundStyle(.tertiary)
                    }
                }
                .font(.footnote)
            }
        }
        .padding(.horizontal, 4)
        .sensoryFeedback(.success, trigger: states.values.filter { $0 == "undone" }.count)
    }

    private func undo(_ line: UndoLine) async {
        busy = line.id
        defer { busy = nil }
        do {
            let result = try await chat.undo(line.id)
            if let now = result.undo { states[line.id] = now.state }
            why[line.id] = result.ok ? nil : result.text
        } catch {
            why[line.id] = error.localizedDescription
        }
    }
}
