// Modified for Bergr, 2026, from Hirte (Apache-2.0). See the git history for all changes.
import HerdrKit
import SwiftUI

/// The detail column: the live terminal screen, with its facts one tap away.
struct TerminalScreenView: View {
    let session: HostSession
    let address: String
    @Binding var expanded: Bool
    /// Two panes side by side: this one draws its own header (see `PaneChrome`) instead of the system bar.
    var pane: PaneChrome?
    @State private var model: TerminalScreenModel
    @State private var showingInfo = false
    @State private var previewing: PreviewItem?
    @State private var finding = false
    @AppStorage(TerminalFont.sizeKey) private var fontSize = TerminalFont.defaultSize
    @AppStorage(TerminalFont.storageKey) private var fontFamily = TerminalFont.jetBrainsMono
    /// Open terminals watching (observe) instead of taking them over; remembered.
    @AppStorage("terminal.watch") private var watchByDefault = false
    /// Agents open as a chat instead of their terminal; remembered.
    @AppStorage("terminal.chat") private var chatPreferred = true
    @State private var feed = ChatFeed()
    @AppStorage(TerminalTheme.lightKey) private var lightTheme = TerminalTheme.defaultLight
    @AppStorage(TerminalTheme.darkKey) private var darkTheme = TerminalTheme.defaultDark
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.scenePhase) private var scenePhase
    @State private var wasInBackground = false
    @Environment(HostStore.self) private var hosts
    /// Machines (by name) whose agents open as terminals without asking about a direct connection.
    @AppStorage("bergr.linkedTerminalOnly") private var terminalOnly = ""
    @State private var addingMachine: Host?
    @State private var settingUp = false
    @Environment(KeyLibrary.self) private var keys

    /// The agent whose conversation can show as a chat. Not for terminals on machines herdr-core
    /// added (`machine/t7`): their files are on another computer.
    private func chatAgent(_ terminal: Terminal?) -> ChatAgent? {
        // The demo machines' agents open as chats with their demo conversations (`DemoChat`); their
        // plain terminals (tests, a shell) don't.
        if session.host.isDemo { return terminal.flatMap(ChatAgent.detect) }
        // Not tied to the line being up: while it reconnects (back from the background) the chat
        // stays and waits, instead of the terminal flashing up until the line is back.
        guard let terminal, !session.host.isDemo, !address.contains("/") else { return nil }
        return ChatAgent.detect(terminal)
    }

    /// An agent on a machine this one's herdr-core links to (`box/t3`): its chat needs Bergr
    /// connected to that machine itself. Nil once "Terminal only" was picked for the machine.
    private struct LinkedMachine { let name: String; let host: String?; let target: String? }

    private func linkedMachine(_ terminal: Terminal?) -> LinkedMachine? {
        guard terminal != nil, !session.host.isDemo, let slash = address.firstIndex(of: "/") else { return nil }
        let name = String(address[..<slash])
        guard !terminalOnly.split(separator: ",").contains(Substring(name)) else { return nil }
        let known = session.machines.first { $0.name == name }
        return LinkedMachine(name: name, host: known?.host, target: known?.target)
    }

    private func agentDetected(_ terminal: Terminal?) -> Bool { terminal.flatMap(ChatAgent.detect) != nil }

    private func hasDirectHost(_ machine: LinkedMachine) -> Bool {
        let names = Set([machine.name, machine.host, machine.target].compactMap { $0?.lowercased() })
        return hosts.hosts.contains { names.contains($0.name.lowercased()) || names.contains($0.target.host.lowercased()) }
    }

    /// Fills in a new machine through the link: its user and an address the phone can reach, with
    /// this connection's key allowed in there. Where that can't run (Windows), what the core knows,
    /// and the editor shows the line to paste.
    private func prepareDirectHost(_ machine: LinkedMachine) async {
        settingUp = true
        defer { settingUp = false }
        addingMachine = await LinkedSetup.prepareHost(
            name: machine.name, host: machine.host, target: machine.target, parent: session, keys: keys)
    }

    private var theme: TerminalTheme { TerminalTheme.current(colorScheme, light: lightTheme, dark: darkTheme) }

    init(session: HostSession, address: String, expanded: Binding<Bool>, pane: PaneChrome? = nil) {
        self.pane = pane
        self.session = session
        self.address = address
        _expanded = expanded
        // The theme from the start, so the screen never shows other colors while it attaches.
        // (The color scheme isn't known yet here; onChange below corrects it before the first frame.)
        let defaults = UserDefaults.standard
        let style = UITraitCollection.current.userInterfaceStyle
        let theme = TerminalTheme.current(
            style == .dark ? .dark : .light,
            light: defaults.string(forKey: TerminalTheme.lightKey) ?? TerminalTheme.defaultLight,
            dark: defaults.string(forKey: TerminalTheme.darkKey) ?? TerminalTheme.defaultDark)
        _model = State(initialValue: TerminalScreenModel(theme: theme))
    }

    var body: some View {
        let terminal = session.terminal(address)
        let agent = chatAgent(terminal)
        let chat = agent != nil && chatPreferred
        ZStack(alignment: .top) {
            // Reads the frame in its own view, so the redraws don't rebuild the rest of this body.
            ScreenBackground(model: model, theme: theme)
            if terminal?.isLive ?? false || model.phase == .live {
                TerminalCanvas(
                    model: model, fontSize: $fontSize, fontFamily: fontFamily, dark: theme.dark,
                    // Unfolded, from the terminal's left part: swiping right brings back the lists,
                    // swiping left pushes them away. (Folded, the edge is the stack's back swipe.)
                    onEdgeSwipe: sizeClass == .regular ? { toRight in
                        if toRight == expanded { withAnimation { expanded = !toRight } }
                    } : nil,
                    drawing: !chat
                ) { cols, rows in
                    if case .attaching = model.phase {
                        let watch = watchByDefault || session.watchNext == address
                        if session.watchNext == address { session.watchNext = nil }
                        model.start(session: session, address: address, cols: cols, rows: rows, watch: watch)
                    } else {
                        model.viewSizeChanged(cols: cols, rows: rows)
                    }
                }
                // The canvas keeps its full size and makes room for the keyboard itself.
                .ignoresSafeArea(.keyboard)
            }
            if chat, let agent {
                // The terminal stays attached underneath: replies are typed into it.
                ChatView(feed: feed, agent: agent, terminal: terminal, model: model,
                         onInfo: { showingInfo = true }, session: session,
                         pane: paneChrome(terminal, extra: AnyView(chatSwitch(agent: agent, chat: chat))))
            } else {
                overlay(terminal)
            }
            if !chat, let linked = linkedMachine(terminal) {
                LinkedChatPrompt(machine: linked.name, isAgent: agentDetected(terminal), alreadyAdded: hasDirectHost(linked),
                                 working: settingUp) {
                    Task { await prepareDirectHost(linked) }
                } terminalOnly: {
                    withAnimation { terminalOnly = (terminalOnly.split(separator: ",").map(String.init) + [linked.name]).joined(separator: ",") }
                }
                .frame(maxHeight: .infinity, alignment: .bottom)
                .transition(.opacity)
            }
            if !chat, let terminal, terminal.isLive, terminal.status?.state == "blocked", model.phase == .live {
                AnswerBar(terminal: terminal, model: model, dark: theme.dark)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                if !chat, let chrome = paneChrome(terminal, extra: AnyView(EmptyView())) {
                    PaneHeader(chrome: chrome, backdrop: Color(uiColor: UIColor(theme.backgroundRGB))) { terminalButtons(agent: agent, chat: chat) }
                }
                if !chat, finding, model.phase == .live {
                    FindBar(model: model) {
                        finding = false
                        model.endFind()
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
                // A dead line says so here too: the terminal would otherwise look live and take keys.
                if !chat, session.state != .connected, !session.host.isDemo {
                    ConnectionBar(session: session, text: theme.color(theme.foreground),
                                  secondary: theme.color(theme.foreground).opacity(0.6),
                                  background: theme.color(theme.background)) { session.retry(keys: keys) }
                        .transition(.opacity)
                }
                // Typing a dropped channel never confirmed: it may or may not have arrived, so ask.
                if !chat, model.ambiguousInput > 0 {
                    UnconfirmedInputBar(count: model.ambiguousInput, preview: model.ambiguousPreview,
                                        text: theme.color(theme.foreground),
                                        background: theme.color(theme.background),
                                        resend: { model.resendAmbiguous() }, discard: { model.discardAmbiguous() })
                        .transition(.opacity)
                }
            }
        }
        .navigationTitle(pane == nil ? terminal?.nameInSpace ?? address : "")
        // Watching, the size being watched instead (the screen shows it as an outline).
        .navigationSubtitle(pane == nil ? subtitle(terminal) : "")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $addingMachine) { HostEditor(host: $0) }
        // A localhost link in the terminal previews the page through the SSH connection.
        .onReceive(NotificationCenter.default.publisher(for: .openLocalPreview, object: model)) { note in
            if let address = note.userInfo?["address"] as? LocalWebAddress { previewing = PreviewItem(address: address) }
        }
        .sheet(item: $previewing) { LocalPreviewSheet(address: $0.address, session: session) }
        // The title bar sits on the terminal's background: match its brightness, not the app's.
        .toolbarColorScheme(chat ? colorScheme : theme.dark ? .dark : .light, for: .navigationBar)
        .onChange(of: theme, initial: true) { _, theme in model.theme = theme }
        .onChange(of: chat, initial: true) { _, isChat in model.drawing = !isChat }
        // Back from the background (or a dropped line): the line is new, and the terminal's
        // channel went with the old one. Attach again, or a reply typed in the chat goes nowhere
        // until the terminal itself is opened.
        // (The same model attaches again: a new one would wait for the terminal to report its
        // size, which a hidden terminal behind the chat never does.)
        .onChange(of: session.connectionRevision) { _, _ in
            if session.state == .connected, model.started { model.reconnect() }
        }
        // Kept connected in the background, the line may never visibly drop while the channel
        // died with the app suspended (back from a notification): attach again anyway.
        .task(id: scenePhase == .active) {
            if scenePhase == .active { await session.keepChecking() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { wasInBackground = true }
            guard phase == .active, wasInBackground else { return }
            wasInBackground = false
            if session.state == .connected, model.started { model.reconnect() }
        }
        .toolbar {
            if pane == nil {
                ToolbarItemGroup(placement: .topBarTrailing) { terminalButtons(agent: agent, chat: chat) }
            }
        }
        // With two panes the column's bar is hidden (each pane has its own header).
        .toolbar(pane == nil ? .automatic : .hidden, for: .navigationBar)
        // The session follows the conversation and keeps following it if this screen goes away
        // for a moment. Recheck the feed when the agent process changes, for example after login.
        // A temporary foreground subprocess does not replace an existing feed.
        // Also keyed by the line being up: going to the background closes the line and ends the
        // feeds, so coming back must ask for a new one (the old one stays on screen meanwhile).
        .task(id: chat ? session.connectionRevision : nil) {
            if chat { model.wantsKeyboard = false }
        }
        .task(id: chat ? agent.map { "\($0.rawValue) \(session.state == .connected) \(session.connectionRevision) \(terminal?.foreground?.pid ?? 0)" } : nil) {
            guard chat, let agent else { return }
            if session.state == .connected, let terminal { attachFeed(agent: agent, terminal: terminal) }
            // The feed on screen can stop without this screen hearing of it: cancelled before it
            // read anything (a new session's terminal changes a lot in its first seconds), dropped
            // by the session, or never attached (opened from a notification before the terminal
            // was known). Then it spun on "Reading the conversation…" and only reopening the chat
            // helped. Until something shows, keep checking it's a running feed of the session's.
            var checks = 0
            while !Task.isCancelled, feed.items.isEmpty, feed.phase == .loading {
                try? await Task.sleep(for: .seconds(2))
                checks += 1
                guard !Task.isCancelled else { return }
                guard session.state == .connected, let now = session.terminal(address) else { continue }
                if session.runningFeed(address: address) !== feed {
                    attachFeed(agent: agent, terminal: now)
                } else if !feed.hasStarted, checks >= 2, !session.host.isDemo {
                    session.restartFeed(feed)
                }
            }
        }
        .sheet(isPresented: $showingInfo) {
            NavigationStack {
                TerminalDetailView(session: session, address: address)
                    .toolbar {
                        Button("Done") { showingInfo = false }
                    }
            }
            .presentationDetents([.medium, .large])
        }
        .onChange(of: terminal.map { [$0.cols, $0.rows] }) { _, size in
            if let size { model.remoteSizeChanged(cols: size[0], rows: size[1]) }
        }
        // "Watch" from the list while this terminal is already open.
        .onChange(of: session.watchNext) { _, next in
            guard next == address, model.phase == .live else { return }
            session.watchNext = nil
            model.setWatching(true)
        }
        // On screen: its agent counts as read (herdr's shared `herdr.seen`).
        .onAppear {
            session.startLooking(at: address)
            // Back from something covering it (a full-screen image), which stopped it: attach again.
            if model.started { model.reconnect() }
        }
        .onDisappear {
            model.stop()
            session.stopLooking(at: address)
        }
    }

    /// The session's feed for this agent: the running one, or a new one.
    private func attachFeed(agent: ChatAgent, terminal: Terminal) {
        // The agent's own process if it's in front; else the terminal's folder finds it.
        let front = terminal.foreground.flatMap { fg in
            ChatAgent.detect(name: fg.name, argv: fg.argv) == agent ? fg : nil
        }
        feed = session.chatFeed(
            address: address, agent: agent, pid: front?.pid ?? 0, cwd: front?.cwd ?? terminal.cwd,
            sessionHint: ChatAgent.sessionHint(argv: front?.argv ?? terminal.foreground?.argv ?? []))
    }

    private func subtitle(_ terminal: Terminal?) -> String {
        // Watching, the size being watched instead (the screen shows it as an outline).
        model.watching && terminal != nil
            ? "Watching · \(terminal!.cols)×\(terminal!.rows)" : terminal.flatMap(spaceName) ?? ""
    }

    private func paneChrome(_ terminal: Terminal?, extra: AnyView) -> PaneChrome? {
        guard var chrome = pane else { return nil }
        chrome.title = terminal?.nameInSpace ?? address
        chrome.subtitle = subtitle(terminal)
        chrome.extra = extra
        return chrome
    }

    @ViewBuilder
    private func chatSwitch(agent: ChatAgent?, chat: Bool) -> some View {
        if agent != nil {
            Button(chat ? "Show Terminal" : "Show Chat",
                   systemImage: chat ? "apple.terminal" : "bubble.left.and.text.bubble.right")
            {
                // Half a line typed in the terminal moves into the chat's draft, so the chat's reply
                // isn't typed after it.
                if !chat, !session.host.isDemo, let line = model.takeTypedLine() {
                    let key = "\(session.host.id.uuidString)|\(address)"
                    let draft = ReplyDrafts.text(for: key)
                    ReplyDrafts.set(draft.isEmpty ? line : draft + " " + line, for: key)
                }
                chatPreferred.toggle()
            }
        }
    }

    /// The title bar's buttons (or a pane header's).
    @ViewBuilder
    private func terminalButtons(agent: ChatAgent?, chat: Bool) -> some View {
        chatSwitch(agent: agent, chat: chat)
        if model.phase == .live && !chat {
            if session.host.isDemo, session.terminal(address)?.name == "dev-server",
               let url = URL(string: DemoBeat.devServerURL), let local = LocalWebAddress(url: url) {
                Button("Preview Page", systemImage: "globe") { previewing = PreviewItem(address: local) }
            }
            // Watching is remembered for the next terminal; typing ends it only here.
            Button(model.watching ? "Take Over" : "Watch Only",
                   systemImage: model.watching ? "eye.fill" : "eye")
            {
                watchByDefault = !model.watching
                model.setWatching(!model.watching)
            }
            Button("Find", systemImage: "magnifyingglass") {
                withAnimation {
                    finding.toggle()
                    if finding { model.wantsKeyboard = false } else { model.endFind() }
                }
            }
            Button(model.wantsKeyboard ? "Hide Keyboard" : "Show Keyboard",
                   systemImage: model.wantsKeyboard ? "keyboard.chevron.compact.down" : "keyboard")
            {
                model.wantsKeyboard.toggle()
            }
        }
        // Hiding and showing the lists is the split view's own sidebar button.
        // In the chat, Info is in its ⋯ menu.
        if !chat { Button("Info", systemImage: "info.circle") { showingInfo = true } }
    }

    /// The space (or machine) the terminal belongs to, as the list shows it.
    private func spaceName(_ terminal: Terminal) -> String? {
        TerminalGrouping.bySpace(session.terminals, layout: session.layout)
            .first { $0.rows.contains { $0.terminal.address == terminal.address } }?.title
    }

    @ViewBuilder
    private func overlay(_ terminal: Terminal?) -> some View {
        switch model.phase {
        case .attaching:
            if terminal?.isLive == false {
                TerminalDetailView(session: session, address: address)
            } else {
                ProgressView("Opening terminal…").padding(.top, 40).tint(.white).foregroundStyle(.white)
            }
        case .live:
            // Watching needs no banner: the subtitle says so, and an outline shows the size.
            if model.sizeOwnedElsewhere && !model.watching {
                Banner(text: "Another viewer sets the size. Tap the screen and type to take over.",
                       systemImage: "rectangle.on.rectangle")
            } else if model.scrolledBack {
                Button {
                    model.scroll(toBottom: true)
                } label: {
                    Banner(text: "Scrolled back. Tap to return to the live screen.", systemImage: "arrow.down.to.line")
                }
                .buttonStyle(.plain)
            }
        case .ended(let reason):
            Banner(text: reason, systemImage: "stop.circle")
        case .failed(let message):
            Banner(text: message, systemImage: "exclamationmark.triangle")
        }
    }
}

/// Find in the scrollback: a field with "3 of 12", previous/next match, and previous/next shell prompt.
private struct FindBar: View {
    let model: TerminalScreenModel
    let done: () -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Find in terminal", text: $text)
                    .focused($focused)
                    .submitLabel(.search)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit {
                        model.findStep(forward: true)
                        focused = true
                    }
                    .onChange(of: text) { _, text in model.find(text) }
                Text(model.findSummary)
                    .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    .fixedSize()
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(.thinMaterial, in: Capsule())
            Button("Previous match", systemImage: "chevron.up") { model.findStep(forward: false) }
            Button("Next match", systemImage: "chevron.down") { model.findStep(forward: true) }
            Divider().frame(height: 18)
            Button("Previous prompt", systemImage: "arrow.up.to.line") { model.jumpToPrompt(forward: false) }
            Button("Next prompt", systemImage: "arrow.down.to.line") { model.jumpToPrompt(forward: true) }
            Button("Done", action: done)
        }
        .labelStyle(.iconOnly)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.bar)
        .onAppear { focused = true }
    }
}

/// The screen's background: before the first frame, the theme's (the frame's afterwards: programs
/// may change it). The only reader of the frame's colors in the screen's body.
private struct ScreenBackground: View {
    let model: TerminalScreenModel
    let theme: TerminalTheme

    var body: some View {
        Color(uiColor: UIColor(model.frame.cols == 0 ? theme.backgroundRGB : model.frame.background)).ignoresSafeArea()
    }
}

/// The answer bar, shown only when something on screen can be answered: otherwise Yes/No would
/// type letters, and the bar would cover the input (e.g. pasting a login code). Reads the frame
/// itself, so the redraws don't rebuild the screen's body.
private struct AnswerBar: View {
    let terminal: Terminal
    let model: TerminalScreenModel
    let dark: Bool

    var body: some View {
        // Claude and Codex use menus, not y/n keystrokes. Leave their terminal
        // unobstructed so login fields and numbered choices remain usable.
        let app = terminal.status?.app?.lowercased() ?? ""
        if ChatAgent.detect(terminal) != .claude, !app.contains("claude"), !app.contains("codex"),
           terminal.status?.kind != "auth", AnswerParser.isAsking(model.textLines) {
            NeedsYouBar(status: terminal.status, model: model, dark: dark)
                .frame(maxHeight: .infinity, alignment: .bottom)
        }
    }
}

private struct Banner: View {
    let text: String
    let systemImage: String

    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.thinMaterial, in: Capsule())
            .padding(.top, 8)
    }
}

/// Over a linked machine's agent: the chat needs a direct connection to that machine (its
/// transcripts are there); through this one, only the terminal comes.
private struct LinkedChatPrompt: View {
    let machine: String
    /// An agent gains a chat from connecting directly; a shell, a connection of its own.
    let isAgent: Bool
    let alreadyAdded: Bool
    let working: Bool
    let add: () -> Void
    let terminalOnly: () -> Void

    private var message: String {
        let via = "Bergr reaches \(machine) through another computer"
        if alreadyAdded {
            return isAgent
                ? "You've added \(machine) as its own machine: open this agent from there for the chat. \(via), which only carries the terminal."
                : "You've added \(machine) as its own machine: open it from there for a direct connection. \(via)."
        }
        let setup = "Bergr allows this phone's SSH key in on \(machine) for you, through that computer, and fills in its address."
        return isAgent
            ? "\(via), which only carries the terminal. Add \(machine) as its own machine to get the chat: \(setup)"
            : "\(via). Add \(machine) as its own machine to connect to it directly: \(setup)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isAgent ? "Chat with this agent?" : "Connect to \(machine) directly?").font(.headline)
            Text(message)
                .font(.subheadline).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                if !alreadyAdded {
                    Button(action: add) {
                        if working {
                            HStack(spacing: 8) { ProgressView(); Text("Setting up…") }
                        } else {
                            Text("Add \(machine)")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(working)
                }
                Button(alreadyAdded ? "OK" : isAgent ? "Terminal only" : "Don't ask again", action: terminalOnly).buttonStyle(.bordered)
            }
            .controlSize(.large)
        }
        .padding(16)
        .frame(maxWidth: 520, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: 20))
        .padding(.horizontal, 16)
        .padding(.bottom, 16)
    }
}


/// "3 keys may not have arrived: ls -la⏎" with Resend and Discard. A dropped connection can't say
/// whether they got there, and sending a command twice can do harm, so the person decides.
private struct UnconfirmedInputBar: View {
    let count: Int
    let preview: String
    let text: Color
    let background: Color
    let resend: () -> Void
    let discard: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "questionmark.circle").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text(count == 1 ? "A key may not have arrived" : "\(count) keys may not have arrived")
                    .font(.footnote.weight(.semibold))
                if !preview.isEmpty {
                    Text(preview).font(.caption.monospaced()).lineLimit(1).opacity(0.7)
                }
            }
            Spacer(minLength: 4)
            Button("Discard", action: discard).buttonStyle(.bordered).controlSize(.small)
            Button("Resend", action: resend).buttonStyle(.borderedProminent).controlSize(.small)
        }
        .foregroundStyle(text)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(background)
        .accessibilityElement(children: .contain)
    }
}
