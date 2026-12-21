import HerdrKit
import SwiftUI

/// Pure helpers for the New Session sheet.
enum NewSession {
    /// What a Claude Code session passes to the programs it runs. A terminal started from inside
    /// one (or a herdr-core started from one) hands them on: a new Claude then saves no transcript
    /// (CLAUDE_CODE_CHILD_SESSION) and Bergr's chat stays empty.
    static let inheritedClaudeVariables = [
        "CLAUDE_CODE_CHILD_SESSION", "CLAUDE_CODE_EXPERIMENTAL_CODE_MODE", "CLAUDE_CODE_SESSION_ID",
        "CLAUDE_CODE_BRIDGE_SESSION_ID", "CLAUDE_CODE_MESSAGING_SOCKET", "CLAUDE_CODE_MESSAGING_TOKEN",
        "CLAUDE_CODE_CHILD_NOTES_DIR", "CLAUDE_CODE_SESSION_ATTENDED", "CLAUDE_CODE_EXECPATH",
        "CLAUDE_CODE_ENTRYPOINT",
    ]

    /// An agent's argv run through `env -u …` so it starts without them (not on Windows, which has no env).
    /// `set` is put back afterwards (`NAME=value` after the `-u`s): Code Mode, when chosen.
    static func clean(_ argv: [String], windows: Bool, set: [String: String] = [:]) -> [String] {
        windows ? argv : ["env"] + inheritedClaudeVariables.flatMap { ["-u", $0] }
            + set.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" } + argv
    }

    /// Claude Code's Code Mode (it works through one scripting tool), chosen in New Session.
    static let codeModeVariable = "CLAUDE_CODE_EXPERIMENTAL_CODE_MODE"
    /// The folder picked in New Session, on the agent's terminal: Claude Code's trust check for
    /// exactly that folder is answered Yes in the chat (picking it was the say-so).
    static let trustLabel = "bergr.trust"
    static let codeModeKey = "newSession.codeMode"

    /// The command each agent's CLI goes by.
    static func command(_ agent: ChatAgent) -> String {
        switch agent {
        case .claude: "claude"
        case .codex: "codex"
        case .antigravity: "agy"
        }
    }

    /// Finds each agent's CLI as the user's terminal would. A login shell alone isn't enough:
    /// on Linux PATH is usually set in .zshrc or .bashrc, which only an interactive shell reads.
    /// So it asks an interactive login shell for its PATH (marked, since an interactive shell may
    /// print a greeting), adds the usual install folders (npm, bun, volta, nvm, Homebrew), then
    /// looks. Prints `PATH<TAB>…` and one `name<TAB>/path` line per agent found.
    static let locateCommand = #"""
    sh -c 'p=$("${SHELL:-/bin/sh}" -lic "printf \"\n__BERGR_PATH__%s\n\" \"\$PATH\"" </dev/null 2>/dev/null | sed -n "s/^__BERGR_PATH__//p" | tail -n 1)
    n=$(ls -d "$HOME"/.nvm/versions/node/*/bin 2>/dev/null | tail -n 1)
    PATH="$p:$HOME/.local/bin:$HOME/.npm-global/bin:$HOME/.bun/bin:$HOME/.volta/bin:$n:/opt/homebrew/bin:/usr/local/bin:$PATH"
    printf "PATH\t%s\n" "$PATH"
    for c in claude codex agy; do f=$(command -v "$c" 2>/dev/null) && printf "%s\t%s\n" "$c" "$f"; done'
    """#

    /// The PATH `locateCommand` used, so an agent started from a script (`#!/usr/bin/env node`)
    /// finds its runtime too, wherever herdr-core itself was started from.
    static func parsePath(_ output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) where line.hasPrefix("PATH\t") {
            let path = line.dropFirst(5).split(separator: ":").filter { !$0.isEmpty }
            var seen = Set<Substring>()
            return path.filter { seen.insert($0).inserted }.joined(separator: ":")
        }
        return nil
    }

    /// The agents found by `locateCommand`, with their full paths, in a fixed order.
    static func parseLocated(_ output: String) -> [(agent: ChatAgent, path: String)] {
        var found: [ChatAgent: String] = [:]
        for line in output.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "\t", maxSplits: 1).map(String.init)
            guard parts.count == 2, parts[1].hasPrefix("/"),
                  let agent = [ChatAgent.claude, .codex, .antigravity].first(where: { command($0) == parts[0] })
            else { continue }
            found[agent] = parts[1]
        }
        return [ChatAgent.claude, .codex, .antigravity].compactMap { a in found[a].map { (a, $0) } }
    }

    /// The folders the machine's agents work in, most recently active first, without repeats.
    static func recentFolders(_ terminals: [Terminal], limit: Int = 6) -> [String] {
        let agents = terminals
            .filter { $0.isAgent && !$0.address.contains("/") }
            .sorted { ($0.statusMs ?? $0.createdMs) > ($1.statusMs ?? $1.createdMs) }
        var seen = Set<String>()
        var folders: [String] = []
        for t in agents {
            let cwd = t.foreground?.cwd ?? t.cwd
            guard !cwd.isEmpty, seen.insert(cwd).inserted else { continue }
            folders.append(cwd)
            if folders.count == limit { break }
        }
        return folders
    }

    /// `~/src/app` for a folder under home, else the path as is.
    static func display(_ folder: String, home: String?) -> String {
        guard let home, folder == home || folder.hasPrefix(home + "/") else { return folder }
        return "~" + folder.dropFirst(home.count)
    }

    /// What herdr-core runs: the agent, with the first message as its prompt when there is one.
    static func argv(path: String, message: String, agent: ChatAgent? = nil) -> [String] {
        let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if message.isEmpty { return [path] }
        // Antigravity CLI 1.6.1 refuses a bare prompt argument ("Prompts are read only from
        // -p/--print, -i/--prompt-interactive, or stdin"): -i starts it interactive with it.
        return agent == .antigravity ? [path, "--prompt-interactive", message] : [path, message]
    }
}

/// Values an intent ("Start session") fills New Session in with. The user still presses Start.
struct NewSessionPrefill: Equatable {
    var machine: String
    var agent: ChatAgent?
    var folder: String
    var message: String

    init(machine: String, agent: ChatAgent?, folder: String, message: String) {
        self.machine = machine
        self.agent = agent
        self.folder = folder
        self.message = message
    }
}

/// Starts Claude Code, Codex, Antigravity or a plain shell in a folder on one of the machines, then opens it.
struct NewSessionView: View {
    @Environment(HostStore.self) private var hosts
    @Environment(\.dismiss) private var dismiss
    let sessions: SessionStore
    /// The machine to start on, when started from one machine's list.
    var preferredHost: Host.ID?
    /// Filled in from an intent; the machine falls back to the default when it isn't connected.
    var prefill: NewSessionPrefill?
    /// Called with the new terminal, to open its chat.
    let onStarted: (_ host: Host.ID, _ address: String) -> Void

    @State private var hostID: Host.ID?
    @State private var located: [Host.ID: [(agent: ChatAgent, path: String)]] = [:]
    @State private var searchPath: [Host.ID: String] = [:]
    @State private var locateFailed: [Host.ID: String] = [:]
    @State private var agent: ChatAgent?
    /// A plain shell instead of an agent.
    @State private var shell = false
    @State private var folder = ""
    @State private var pickingFolder = false
    @State private var message = ""
    @State private var starting = false
    @State private var error: String?
    @State private var recent: [RecentSession] = []
    @State private var loadingRecent = false
    @State private var isRepo = false
    @State private var useWorktree = false
    @State private var branch = ""
    /// Claude Code starts in Code Mode; remembered, on unless turned off.
    @AppStorage(NewSession.codeModeKey) private var codeMode = true

    /// Machines a session can start on: connected, and real (the demo can't run agents).
    private var machines: [Host] {
        hosts.hosts.filter { host in
            let session = sessions.session(for: host)
            return session.canRunCommands && session.state == .connected
        }
    }

    private var session: HostSession? {
        machines.first { $0.id == hostID }.map { sessions.session(for: $0) }
    }

    private var agents: [(agent: ChatAgent, path: String)]? { hostID.flatMap { located[$0] } }

    var body: some View {
        NavigationStack {
            Form {
                if machines.isEmpty {
                    if hosts.hasDemo || hosts.isolated {
                        ContentUnavailableView("Not available in the demo", systemImage: "terminal",
                            description: Text("New sessions and worktrees require a connected computer. You can still create a simulated terminal from Machines."))
                    } else {
                        Section {
                            Text("No machine is connected. Add one, or wait for yours to connect, then try again.")
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    if machines.count > 1 {
                        Section {
                            Picker("Machine", selection: $hostID) {
                                ForEach(machines) { Text($0.name).tag(Optional($0.id)) }
                            }
                        }
                    }
                    agentSection
                    if let session {
                        folderSection(session)
                    }
                    if isRepo, agent != nil || shell { worktreeSection }
                    if !shell, agent == .claude, agents != nil {
                        Section {
                            Toggle("Code Mode", isOn: $codeMode)
                        } footer: {
                            Text("Claude Code works through scripts instead of separate tool calls.")
                        }
                    }
                    if !shell {
                        RecentSessionsSection(sessions: recent, loading: loadingRecent) { s in
                            Task { await start(resuming: s) }
                        }
                        Section {
                            TextField("First message", text: $message, prompt: Text("Optional"), axis: .vertical)
                                .lineLimit(2...6)
                        } footer: {
                            Text("Sent as soon as the agent starts. Leave it empty to start with a blank conversation.")
                        }
                    }
                    if let error {
                        Section {
                            Text(error).foregroundStyle(.red).textSelection(.enabled)
                        }
                    }
                }
            }
            #if os(macOS)
            .formStyle(.grouped)
            #endif
            .navigationTitle("New Session")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if starting {
                        ProgressView()
                    } else {
                        Button("Start") { Task { await start() } }
                            .disabled((agent == nil && !shell) || session == nil)
                    }
                }
            }
            .onAppear {
                if let prefill {
                    // The agent is kept once the machine's agents are found (see locate).
                    if let match = machines.first(where: { $0.name.caseInsensitiveCompare(prefill.machine) == .orderedSame }) {
                        hostID = match.id
                    }
                    agent = prefill.agent
                    folder = prefill.folder
                    message = prefill.message
                }
                if hostID == nil {
                    hostID = machines.first { $0.id == preferredHost }?.id ?? machines.first?.id
                }
            }
            .task(id: hostID) { await locate() }
            .task(id: RecentKey(host: hostID, agent: nil, folder: folder, ready: agents != nil)) { await checkRepo() }
            .task(id: RecentKey(host: hostID, agent: agent, folder: folder, ready: agents != nil)) { await loadRecent() }
        }
        #if os(macOS)
        .frame(width: 540, height: 560)
        #endif
    }

    @ViewBuilder
    private var agentSection: some View {
        Section {
            if let agents {
                Picker("Agent", selection: choice) {
                    ForEach(agents, id: \.agent) { found in
                        Text(found.agent == .claude ? "Claude Code" : found.agent.displayName)
                            .tag(found.agent.rawValue)
                    }
                    Text("Shell").tag(Self.shellChoice)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                if agents.isEmpty {
                    Text("Claude Code, Codex and Antigravity aren't installed on this machine (none of claude, codex or agy is on its PATH), so only a shell can start.")
                        .foregroundStyle(.secondary)
                }
            } else if let hostID, let failed = locateFailed[hostID] {
                HStack {
                    Text("Couldn't check which agents are installed: \(failed)")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Retry") { Task { await locate() } }
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Finding the agents on this machine…").foregroundStyle(.secondary)
                }
            }
        }
    }

    private static let shellChoice = "shell"

    /// The picker's selection: an agent's raw value, or `shellChoice`.
    private var choice: Binding<String> {
        Binding(
            get: { shell ? Self.shellChoice : (agent?.rawValue ?? Self.shellChoice) },
            set: { value in
                if let picked = ChatAgent(rawValue: value) { agent = picked; shell = false } else { shell = true }
            })
    }

    private func folderSection(_ session: HostSession) -> some View {
        let recent = NewSession.recentFolders(session.terminals)
        return Section {
            TextField("Folder", text: $folder, prompt: Text(session.homeFolder.map { NewSession.display($0, home: $0) } ?? "Home folder"))
                .font(.body.monospaced())
                .noAutocapitalization()
                .autocorrectionDisabled()
            if !session.isWindowsHost && !session.host.isDemo {
                Button("Browse…", systemImage: "folder") { pickingFolder = true }
                    .macPlainButton()
                    .sheet(isPresented: $pickingFolder) {
                        FolderPickerSheet(start: resolvedFolder(session) ?? "~", session: session) { folder = $0 }
                    }
            }
            ForEach(recent, id: \.self) { path in
                Button {
                    folder = path
                } label: {
                    HStack {
                        Text(NewSession.display(path, home: session.homeFolder))
                            .font(.callout.monospaced())
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.head)
                        Spacer()
                        if folder == path {
                            Image(systemName: "checkmark").foregroundStyle(.tint)
                        }
                    }
                }
                .macPlainButton()
            }
        } header: {
            Text("Folder")
        } footer: {
            Text(recent.isEmpty ? "Empty starts in the home folder." : "Recent folders of this machine's agents. Empty starts in the home folder.")
        }
    }

    /// The branch to create: what was typed, sanitized, else the default.
    private var effectiveBranch: String {
        let typed = Worktrees.sanitizeBranch(branch)
        if !typed.isEmpty { return typed }
        return Worktrees.defaultBranch(agent: agent ?? .claude, date: .now)
    }

    @ViewBuilder
    private var worktreeSection: some View {
        Section {
            Toggle("Start in a new worktree", isOn: $useWorktree)
            if useWorktree {
                TextField("Branch", text: $branch, prompt: Text(Worktrees.defaultBranch(agent: agent ?? .claude, date: .now)))
                    .font(.body.monospaced())
                    .noAutocapitalization()
                    .autocorrectionDisabled()
            }
        } footer: {
            Text(useWorktree
                 ? "Creates the branch in a folder next to this one, so agents don't step on each other."
                 : "This folder is a git repository.")
        }
    }

    /// Whether the chosen folder is a git repo, asked once typing pauses.
    private func checkRepo() async {
        isRepo = false
        guard let session else { return }
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled, let cwd = resolvedFolder(session) else { return }
        let out = try? await session.commandOutput(
            Worktrees.branchCommand(cwd: cwd, windows: session.isWindowsHost), timeout: .seconds(8))
        if !Task.isCancelled { isRepo = out.flatMap(Worktrees.parseBranchInfo) != nil }
    }

    /// Creates the worktree beside the repo root and returns the root, the worktree and the folder to
    /// start in (the chosen subfolder's twin, else the worktree root); throws with git's message on failure.
    private func createWorktree(session: HostSession, folder: String) async throws -> (root: String, path: String, start: String) {
        let win = session.isWindowsHost
        let name = effectiveBranch
        let top = try? await session.commandOutput(Worktrees.toplevelCommand(cwd: folder, windows: win), timeout: .seconds(8))
        let root = top.flatMap { Worktrees.parseToplevel($0, windows: win) } ?? folder
        let relative = Worktrees.relativePath(folder: folder, root: root) ?? ""
        let base = Worktrees.basePath(folder: root, branch: name, windows: win)
        let out = try await session.commandOutput(
            Worktrees.existsCommand(paths: Worktrees.candidates(base: base), windows: win))
        let existing = Set(out.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) })
        let path = Worktrees.choosePath(base: base, existing: existing)
        let result = try await session.commandOutput(
            Worktrees.addCommand(folder: root, branch: name, path: path, windows: win), timeout: .seconds(60))
        guard Worktrees.succeeded(result) else {
            throw AgentLifecycle.LifecycleError("Couldn't create the worktree: " + Worktrees.failureText(result))
        }
        var start = path
        if !relative.isEmpty {
            let sub = Worktrees.startFolder(worktree: path, relative: relative, windows: win)
            let found = try? await session.commandOutput(Worktrees.existsCommand(paths: [sub], windows: win))
            if found?.contains(where: { !$0.isWhitespace }) == true { start = sub }
        }
        return (root, path, start)
    }

    private struct RecentKey: Equatable {
        let host: Host.ID?, agent: ChatAgent?, folder: String, ready: Bool
    }

    /// The conversations of the chosen agent in the chosen folder (the home folder when empty).
    private func loadRecent() async {
        recent = []
        guard let session, let agent, agents != nil else { return }
        // Typing a folder asks again for every letter; wait for a pause.
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled, let cwd = resolvedFolder(session) else { return }
        loadingRecent = true
        defer { loadingRecent = false }
        let list = try? await RecentSessions.list(session: session, agent: agent, folder: cwd)
        if !Task.isCancelled { recent = list ?? [] }
    }

    private func resolvedFolder(_ session: HostSession) -> String? {
        let folder = folder.trimmingCharacters(in: .whitespaces)
        if folder.hasPrefix("~"), let home = session.homeFolder { return home + folder.dropFirst() }
        return folder.isEmpty ? session.homeFolder : folder
    }

    private func locate() async {
        // Back on a machine already looked at: keep the choice to something it can start.
        if let hostID, let found = located[hostID] { reconcile(found); return }
        guard let hostID, let session else { return }
        locateFailed[hostID] = nil
        // A cancelled command isn't a failure: the view's task restarted (the machine changed), or
        // the connection was still coming up and dropped the command. The first just stops (the new
        // task asks again); the second asks again here, a few times, before saying anything.
        for attempt in 0..<6 {
            do {
                let output = try await session.commandOutput(NewSession.locateCommand)
                let found = NewSession.parseLocated(output)
                searchPath[hostID] = NewSession.parsePath(output)
                located[hostID] = found
                reconcile(found)
                return
            } catch {
                if Task.isCancelled { return }
                guard error is CancellationError, attempt < 5 else {
                    locateFailed[hostID] = error.localizedDescription
                    return
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func reconcile(_ found: [(agent: ChatAgent, path: String)]) {
        if agent == nil || !found.contains(where: { $0.agent == agent }) { agent = found.first?.agent }
        if found.isEmpty { shell = true }
    }

    private func start(resuming resumed: RecentSession? = nil) async {
        guard let hostID, let session else { return }
        var request: RunRequest
        if shell && resumed == nil {
            // No argv: herdr-core starts the machine's own shell; kept like New Terminal's shell.
            request = RunRequest(keep: true)
        } else {
            guard let agent, let path = agents?.first(where: { $0.agent == agent })?.path else { return }
            var argv = NewSession.argv(path: path, message: message, agent: agent)
            if let resumed {
                guard let resume = RecentSessions.resumeArgv(agent: agent, path: path, id: resumed.id) else { return }
                argv = resume
            }
            let extra = agent == .claude && codeMode ? [NewSession.codeModeVariable: "1"] : [:]
            request = RunRequest(argv: NewSession.clean(argv, windows: session.isWindowsHost, set: extra))
            if let path = searchPath[hostID] { request.env?["PATH"] = path }
            if session.isWindowsHost { for (k, v) in extra { request.env?[k] = v } }
        }
        starting = true
        defer { starting = false }
        error = nil
        let folder = folder.trimmingCharacters(in: .whitespaces)
        if folder.hasPrefix("~"), let home = session.homeFolder {
            request.cwd = home + folder.dropFirst()
        } else {
            request.cwd = folder.isEmpty ? session.homeFolder : folder
        }
        // Shown in herdr-app as a space of its own, like a terminal started there; nothing has
        // finished yet, so it starts read.
        var record: WorktreeRecord?
        if useWorktree, isRepo, resumed == nil, let repoFolder = request.cwd {
            do {
                let made = try await createWorktree(session: session, folder: repoFolder)
                record = WorktreeRecord(repo: made.root, path: made.path, windows: session.isWindowsHost)
                request.cwd = made.start
            } catch {
                self.error = error.localizedDescription
                return
            }
        }
        request.labels = [Terminal.seenLabel: "0", HerdrAppLayout.spaceLabel: HerdrAppLayout.newSpaceID()]
        if agent == .claude || agent == .antigravity, !shell || resumed != nil, let cwd = request.cwd, !cwd.isEmpty {
            request.labels?[NewSession.trustLabel] = cwd
        }
        do {
            let terminal = try await session.run(request)
            if let record { WorktreeRegistry.set(record, host: hostID, address: terminal.address) }
            dismiss()
            onStarted(hostID, terminal.address)
        } catch {
            self.error = error.localizedDescription
        }
    }
}
