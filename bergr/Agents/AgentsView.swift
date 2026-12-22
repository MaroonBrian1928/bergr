import HerdrKit
import SwiftUI

/// Pure helpers for the all-machines list.
enum AgentsOrdering {
    /// Needs-you first (blocked, error), then working, done/unread, idle, then non-agents;
    /// newest status first within each.
    static func ordered(_ terminals: [Terminal]) -> [Terminal] {
        func rank(_ t: Terminal) -> Int {
            guard t.isAgent, let state = t.agentState else { return 4 }
            switch state {
            case .needsYou, .error: return 0
            case .working: return 1
            case .done: return 2
            case .idle: return 3
            }
        }
        func stamp(_ t: Terminal) -> UInt64 { t.statusMs ?? t.createdMs }
        return terminals.enumerated().sorted { a, b in
            let (ra, rb) = (rank(a.element), rank(b.element))
            if ra != rb { return ra < rb }
            let (sa, sb) = (stamp(a.element), stamp(b.element))
            return sa != sb ? sa > sb : a.offset < b.offset
        }.map(\.element)
    }

    static func title(_ t: Terminal) -> String {
        if t.isLive, let title = t.status?.title, !title.isEmpty { return title }
        return t.displayName
    }

    /// Current session info: status message or title, else the folder name.
    static func info(_ t: Terminal) -> String? {
        if let msg = t.status?.msg, !msg.isEmpty { return msg }
        if let title = t.title, !title.isEmpty, title != Self.title(t) { return title }
        let cwd = t.foreground?.cwd ?? t.cwd
        let folder = (cwd as NSString).lastPathComponent
        return folder.isEmpty ? nil : folder
    }
}

/// Every agent terminal on every saved machine, grouped by machine.
struct AgentsView: View {
    @Environment(HostStore.self) private var hosts
    @Environment(KeyLibrary.self) private var keys
    let sessions: SessionStore
    let open: (_ host: Host.ID, _ address: String) -> Void
    /// Opens it in a second pane next to the open one (wide screens only; nil hides the action).
    var openBeside: ((_ host: Host.ID, _ address: String) -> Void)?
    /// The row picked, "<host>|<address>". On a phone the split view moves to the terminal when
    /// the sidebar list's selection changes, so rows are selected, not buttons.
    @State private var picked: String?
    #if os(macOS)
    private var macSelection: Binding<AgentRef?>?
    private var listSelection: Binding<String?> {
        Binding(get: {
            macSelection?.wrappedValue.map { "\($0.host.uuidString)|\($0.address)" }
        }, set: { value in
            guard let value, let bar = value.firstIndex(of: "|"),
                  let host = UUID(uuidString: String(value[..<bar])) else {
                macSelection?.wrappedValue = nil
                return
            }
            macSelection?.wrappedValue = AgentRef(host: host, address: String(value[value.index(after: bar)...]))
        })
    }

    init(sessions: SessionStore, selection: Binding<AgentRef?>,
         open: @escaping (_ host: Host.ID, _ address: String) -> Void) {
        self.sessions = sessions
        self.macSelection = selection
        self.open = open
    }
    #else
    private var listSelection: Binding<String?> { $picked }
    #endif
    /// "machine" or "attention"; empty is the device's default (attention on a phone).
    @AppStorage("agents.grouping") private var groupingSetting = ""
    @State private var showAllIdle = false
    @State private var showOlder = false
    private var byAttention: Bool {
        groupingSetting.isEmpty ? DeviceName.isPhone : groupingSetting == "attention"
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var searchText = ""
    @State private var searchModel = TranscriptSearchModel()
    @State private var digest = AwayDigestModel()
    @State private var showingMigration = false
    @AppStorage("bergr.directBanner.dismissed") private var dismissedBanner = ""
    @AppStorage(LinkedMachines.showKey) private var showLinked = true
    @AppStorage(LinkedMachines.hiddenKey) private var hiddenLinked = ""

    init(sessions: SessionStore, openBeside: ((_ host: Host.ID, _ address: String) -> Void)? = nil,
         open: @escaping (_ host: Host.ID, _ address: String) -> Void) {
        self.sessions = sessions
        self.openBeside = openBeside
        self.open = open
    }

    @State private var shown = true
    @State private var frozen = FrozenLists()

    /// The lists last shown; a reference, so keeping them doesn't update the view.
    private final class FrozenLists { var lists: [MachineLists]? }

    var body: some View {
        // Worked out once per body, and read by the sections, the animation and the attention lists.
        // Hidden under a chat it pushed, the list keeps its last lists: working them out reads every
        // machine's live terminals, which change with each status update, and had SwiftUI rebuild
        // the whole unseen list while the chat on top scrolled.
        let lists = shown || frozen.lists == nil ? machineLists : frozen.lists!
        let _ = (frozen.lists = lists)
        List(selection: listSelection) {
            // One Group, so a look's translucent row fill reaches every row.
            Group {
                if !searchText.isEmpty {
                    SearchResultsSections(model: searchModel, sessions: sessions, open: open)
                } else {
                if !digest.entries.isEmpty {
                    Section { DigestCard(model: digest, open: open) }
                }
                let direct = shown ? DirectMigration.candidates(store: hosts, sessions: sessions) : []
                if DirectMigration.showBanner(direct, dismissedKey: dismissedBanner) {
                    Section {
                        HStack(spacing: 10) {
                            Image(systemName: "arrow.triangle.branch").foregroundStyle(.secondary)
                            Text(direct.count == 1 ? "1 machine is reached through another."
                                 : "\(direct.count) machines are reached through another.")
                                .font(.footnote)
                            Button("Connect directly") { showingMigration = true }
                                .font(.footnote.weight(.semibold)).buttonStyle(.borderless)
                            Spacer(minLength: 4)
                            Button("Dismiss", systemImage: "xmark") { dismissedBanner = DirectMigration.bannerKey(direct) }
                                .labelStyle(.iconOnly).buttonStyle(.borderless).foregroundStyle(.secondary)
                        }
                    }
                }
                CoreUpdateSection(sessions: sessions, hosts: hosts.hosts)
                if byAttention { attentionSections(lists) } else { machineSections(lists) }
                ClosedChatsSection(sessions: lists.map(\.session), open: open) { AttentionHeader(title: "Closed", count: nil) }
                }
            }
            .lookRows()
        }
        .onAppear { shown = true }
        .modifier(ClosedChatsLoader(sessions: lists.map(\.session)))
        #if DEBUG
        .modifier(CoreSheetPreview())
        #endif
        .onDisappear { shown = false }
        .sheet(isPresented: $showingMigration) {
            DirectMigrationSheet(store: hosts, sessions: sessions, keys: keys)
        }
        .rowSheets()
        .searchable(text: $searchText, prompt: "Search conversations")
        .onSubmit(of: .search) {
            searchModel.search(searchText, machines: hosts.hosts.map { ($0, sessions.session(for: $0)) })
        }
        .onChange(of: searchText) { if searchText.isEmpty { searchModel.clear() } }
        .modifier(SearchResultsSections.InfoAlert(hit: $searchModel.info))
        // initial: a relaunch (iOS ended the app while it was away) starts active, with no change.
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .background { digest.appDidLeave() }
            if phase == .active { digest.appDidReturn { awayCandidates } }
        }
        // `-bergr.demoAway YES` (screenshots): the card as after half an hour away, once the demo's
        // agents are listed.
        .task {
            guard debugFlag("bergr.demoAway") else { return }
            for _ in 0..<40 where awayCandidates.count < 5 { try? await Task.sleep(for: .milliseconds(250)) }
            digest.build(since: .now.addingTimeInterval(-30 * 60), candidates: awayCandidates.filter(\.host.isDemo))
        }
        #if os(iOS)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Menu {
                    Picker("Group by", selection: Binding(
                        get: { byAttention ? "attention" : "machine" }, set: { groupingSetting = $0 })) {
                        Label("Attention", systemImage: "hand.raised").tag("attention")
                        Label("Machine", systemImage: "server.rack").tag("machine")
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text("Agents").font(.headline)
                        #if os(iOS)
                        Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                        #endif
                    }
                    .foregroundStyle(.primary)
                }
                .accessibilityLabel("Agents, grouped by \(byAttention ? "attention" : "machine")")
            }
        }
        #endif
        .modifier(AgentsListBehavior(view: self, orderKey: lists.flatMap { $0.ordered.map(\.address) }))
    }

    /// Every machine's terminals, live and in the agents list's order, split into this core's
    /// own and the linked machines' (`laptop/t3`). Worked out once per body.
    private var machineLists: [MachineLists] {
        let hidden = SameMachine.duplicates(hosts.hosts.map { ($0, sessions.existing($0.id)?.coreName) })
        return hosts.hosts.filter { !hidden.keys.contains($0.id) }.map { host in
            let session = sessions.session(for: host)
            let hiddenNames = LinkedMachines.hidden(hiddenLinked)
            // Helpers an agent started show under it (see `row`), not on their own.
            let live = TerminalFamilies.split(session.terminals.filter(\.isLive).filter {
                LinkedMachines.shows($0.address, showLinked: showLinked, hidden: hiddenNames)
            }).top
            let ordered = AgentsOrdering.ordered(live)
            return MachineLists(
                host: host, session: session, ordered: ordered,
                own: ordered.filter { !$0.address.contains("/") },
                linked: linkedGroups(ordered, host: host, session: session),
                liveOwn: live.filter { !$0.address.contains("/") },
                liveLinked: linkedGroups(live, host: host, session: session))
        }
    }

    @ViewBuilder
    private func machineSections(_ lists: [MachineLists]) -> some View {
            ForEach(lists) { list in
                let host = list.host
                let session = list.session
                let terminals = list.own
                LookSection {
                    // Why a machine can't connect, in full, with a way to try again; the other
                    // machines carry on.
                    if case .failed(let message, _) = session.state {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                            Text(message)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                            Spacer(minLength: 4)
                            Button("Retry") { session.retry(keys: keys) }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                        .selectionDisabled()
                    }
                    if case .connected = session.state, terminals.isEmpty {
                        Text("No agents running. Open this machine and tap New Session to start one.")
                            .font(.footnote)
                            .foregroundStyle(.tertiary)
                            .selectionDisabled()
                    }
                    ForEach(terminals) { terminal in row(terminal, host: host, session: session) }
                    // Linked machines go in the same section, under a heading row each: as section
                    // headers they pinned to the top and piled up over the list when scrolling.
                    ForEach(list.linked, id: \.name) { group in
                        LinkedMachineHeader(name: group.name, via: host.name, state: group.state,
                                            count: group.terminals.count)
                            .padding(.top, 10)
                            .contextMenu {
                                Button("Hide \(group.name) Here", systemImage: "eye.slash") {
                                    hiddenLinked = LinkedMachines.hiding(group.name, in: hiddenLinked)
                                }
                            }
                            .listRowSeparator(.hidden)
                            .selectionDisabled()
                        ForEach(group.terminals) { terminal in row(terminal, host: host, session: session) }
                    }
                } header: {
                    MachineHeader(host: host, session: session, count: terminals.count) { showingMigration = true }
                }
            }
    }

    fileprivate func applyBehavior<V: View>(_ list: V, orderKey: [String]) -> some View {
        list
        #if os(macOS)
        .listStyle(.sidebar)
        .environment(\.defaultMinListRowHeight, 40)
        #else
        .listStyle(.plain)
        // Helper and sub-agent rows are ~30pt; the 44pt default left a gap around them.
        .environment(\.defaultMinListRowHeight, 0)
        #endif
        .lookBackground()
        // Rows glide to their new place when an agent's state re-sorts them; Reduce Motion fades.
        .animation(reduceMotion ? .easeOut(duration: 0.2) : .smooth(duration: 0.35), value: orderKey)
        .sensoryFeedback(.selection, trigger: picked) { _, new in new != nil }
        // Pull down to reconnect every machine.
        .refreshable {
            for host in hosts.hosts {
                let session = sessions.session(for: host)
                if case .connected = session.state { continue }
                session.retry(keys: keys)
            }
        }
        #if os(iOS)
        .onChange(of: picked) { _, value in
            guard let value, let bar = value.firstIndex(of: "|"),
                  let host = UUID(uuidString: String(value[..<bar])) else { return }
            open(host, String(value[value.index(after: bar)...]))
        }
        // Back on the list: nothing stays picked, so the same row opens again.
        .onAppear { picked = nil }
        #endif
        .navigationTitle("Agents")
        .overlay {
            if hosts.hosts.isEmpty {
                ContentUnavailableView {
                    Label("No machines", systemImage: "server.rack")
                } description: {
                    Text("Add a machine that runs herdr to see its agents, or try Bergr first with a built-in demo machine.")
                } actions: {
                    // No server needed: a simulated machine with agents to chat with and answer.
                    Button("Try the Demo") { _ = hosts.addDemo() }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .task { connectAll() }
        .onChange(of: hosts.hosts) { connectAll() }
    }

    // MARK: Attention

    struct Entry: Identifiable {
        let host: Host
        let session: HostSession
        let terminal: Terminal
        let machine: String
        var id: String { "\(host.id.uuidString)|\(terminal.address)" }
    }

    /// Every live terminal on every machine once, with the machine it runs on.
    private func attentionEntries(_ lists: [MachineLists]) -> [Entry] {
        lists.flatMap { list -> [Entry] in
            let own = list.liveOwn.map { Entry(host: list.host, session: list.session, terminal: $0, machine: list.host.name) }
            let linked = list.liveLinked.flatMap { group in
                group.terminals.map { Entry(host: list.host, session: list.session, terminal: $0, machine: group.name) }
            }
            return own + linked
        }
    }

    @ViewBuilder
    private func attentionSections(_ lists: [MachineLists]) -> some View {
        let all = attentionEntries(lists)
        let stamp: (Entry) -> UInt64 = { $0.terminal.statusMs ?? $0.terminal.createdMs }
        let needs = all.filter { [.needsYou, .error].contains($0.terminal.agentState) }.sorted { stamp($0) < stamp($1) }
        let now = Date.now
        // The setting is read once for the whole list, not per terminal.
        let hideAfter = QuietAgents.seconds
        let quiet = all.filter { QuietAgents.isQuiet($0.terminal, now: now, after: hideAfter) }
            .sorted { stamp($0) > stamp($1) }
        let recent = all.filter { !QuietAgents.isQuiet($0.terminal, now: now, after: hideAfter) }
        let finished = recent.filter { $0.terminal.agentState == .done }.sorted { stamp($0) > stamp($1) }
        let working = all.filter { $0.terminal.agentState == .working }.sorted { stamp($0) < stamp($1) }
        let idle = recent.filter { $0.terminal.agentState == .idle || $0.terminal.agentState == nil }
            .sorted { ($0.terminal.isAgent ? 0 : 1, stamp($1)) < ($1.terminal.isAgent ? 0 : 1, stamp($0)) }
        let shownIdle = showAllIdle ? idle : Array(idle.prefix(10))
        attentionSection("Needs you", needs, counted: true)
        attentionSection("Finished", finished, counted: true)
        attentionSection("Working", working, counted: false)
        if !idle.isEmpty {
            LookSection {
                ForEach(shownIdle) { entryRow($0) }
                if idle.count > shownIdle.count {
                    Button("Show \(idle.count - shownIdle.count) more") { withAnimation { showAllIdle = true } }
                        .font(.footnote.weight(.semibold))
                        .selectionDisabled()
                }
            } header: { AttentionHeader(title: "Idle", count: nil) }
        }
        // Finished and idle agents untouched for longer than the setting: out of the way, not gone.
        if !quiet.isEmpty {
            LookSection {
                if showOlder {
                    ForEach(quiet) { entryRow($0) }
                }
                HStack {
                    Button(showOlder ? "Hide older" : "Show \(quiet.count) older") {
                        withAnimation { showOlder.toggle() }
                    }
                    Spacer()
                    if lists.contains(where: { TidyUp.reaches($0.session) }) { TidyUpButton(sessions: lists.map(\.session)) { Text("Tidy Up…") } }
                }
                .buttonStyle(.borderless)
                .font(.footnote.weight(.semibold))
                .selectionDisabled()
            } header: { AttentionHeader(title: "Older", count: nil) }
        }
        let down = unreachable
        if !down.isEmpty {
            Section {
                Text("Can't reach " + down.joined(separator: ", ") + ".")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .selectionDisabled()
            }
        }
        if all.isEmpty, down.isEmpty, !hosts.hosts.isEmpty {
            Text("No agents running.").font(.footnote).foregroundStyle(.tertiary).selectionDisabled()
        }
    }

    /// Machines that can't be reached: Bergr's own and the linked ones.
    private var unreachable: [String] {
        hosts.hosts.flatMap { host -> [String] in
            let session = sessions.session(for: host)
            var names: [String] = []
            if case .failed = session.state { names.append(host.name) }
            let direct = Set(hosts.hosts.flatMap { [$0.name.lowercased(), $0.target.host.lowercased()] })
            names += session.machines.filter { $0.state == "unreachable" && !direct.contains($0.name.lowercased()) }
                .map(\.name)
            return names
        }
    }

    @ViewBuilder
    private func attentionSection(_ title: String, _ items: [Entry], counted: Bool) -> some View {
        if !items.isEmpty {
            LookSection {
                ForEach(items) { entryRow($0) }
            } header: { AttentionHeader(title: title, count: counted ? items.count : nil) }
        }
    }

    private func entryRow(_ e: Entry) -> some View {
        row(e.terminal, host: e.host, session: e.session, machine: e.machine)
    }

    @ViewBuilder
    private func row(_ terminal: Terminal, host: Host, session: HostSession, machine: String? = nil) -> some View {
        SubagentRow(terminal: terminal, session: session, machine: machine,
                    connect: AnswerFlow.live(sessions: sessions, hosts: hosts, keys: keys))
            .tag("\(host.id.uuidString)|\(terminal.address)")
            // Children sit right under the row: drop the row's own bottom inset when there are any.
            .listRowInsets(hasChildren(terminal, session: session) ? EdgeInsets(top: 11, leading: 16, bottom: 0, trailing: 16) : nil)
            .contextMenu {
                Button("Open", systemImage: "arrow.forward.circle") { open(host.id, terminal.address) }
                MuteNotificationsButton(host: host.id, terminal: terminal)
                KeepOpenButton(session: session, terminal: terminal)
                if let openBeside {
                    Button("Open Beside", systemImage: "rectangle.split.2x1") {
                        openBeside(host.id, terminal.address)
                    }
                }
                Button("Copy Address", systemImage: "doc.on.doc") {
                    Pasteboard.copy(terminal.address)
                }
            }
        let helpers = session.terminals.filter { $0.isLive && $0.parent == terminal.address && $0.address != terminal.address }
        if !helpers.isEmpty {
            HelperRows(helpers: helpers, session: session) { open(host.id, $0.address) }
                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 6, trailing: 16))
                .listRowSeparator(.hidden, edges: .top)
                .selectionDisabled()
        }
        // Only a followed chat knows its sub-agents; without one nothing shows (not "none").
        if let feed = session.runningFeed(address: terminal.address), !SubagentStep.visible(feed.subagents).shown.isEmpty {
            SubagentRows(session: session, address: terminal.address, feed: feed)
                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 6, trailing: 16))
                .listRowSeparator(.hidden, edges: .top)
                .selectionDisabled()
        }
    }

    private func hasChildren(_ terminal: Terminal, session: HostSession) -> Bool {
        session.terminals.contains { $0.isLive && $0.parent == terminal.address && $0.address != terminal.address }
            || (session.runningFeed(address: terminal.address).map { !SubagentStep.visible($0.subagents).shown.isEmpty } ?? false)
    }

    struct LinkedGroup { let name: String; let state: String?; let terminals: [Terminal] }

    /// The terminals of each machine this core is linked to, by machine. A machine that's also
    /// added to Bergr directly is left out here: its agents already show under it.
    private func linkedGroups(_ all: [Terminal], host: Host, session: HostSession) -> [LinkedGroup] {
        // Added directly too: the direct connection wins while it works.
        let direct = hosts.hosts.filter { $0.id != host.id }.reduce(into: SameMachine.DirectIdentity()) { names, other in
            let otherSession = sessions.existing(other.id)
            var failed = false
            if case .failed = otherSession?.state { failed = true }
            names.formUnion(SameMachine.directNames(other, coreName: otherSession?.coreName, failed: failed,
                                                        resolve: AddressResolver.shared.ips))
        }
        let byMachine = Dictionary(grouping: all.filter { $0.address.contains("/") }) {
            String($0.address.prefix { $0 != "/" })
        }
        let skip = SameMachine.linkedAlsoDirect(session.machines, names: Set(byMachine.keys), direct: direct, resolve: AddressResolver.shared.ips)
        return byMachine.keys.sorted().compactMap { name in
            let machine = session.machines.first { $0.name == name }
            if skip.contains(name) { return nil }
            return LinkedGroup(name: name, state: machine?.state, terminals: byMachine[name] ?? [])
        }
    }

    private func connectAll() {
        for host in hosts.hosts {
            let session = sessions.session(for: host)
            if !session.isActive { session.start(keys: keys) }
        }
    }
}

/// The live terminals an agent started, indented under its row: name, status, elapsed.
struct HelperRows: View {
    let helpers: [Terminal]
    var session: HostSession? = nil
    let open: (Terminal) -> Void

    var body: some View {
        // No "N helpers running" header: the indented rows already say it.
        VStack(alignment: .leading, spacing: 0) {
            ForEach(helpers) { helper in
                Button { open(helper) } label: {
                    ChildRowLabel(name: AgentsOrdering.title(helper), detail: HelperRows.status(helper),
                                  startedMs: helper.createdMs) {
                        if ChatAgent.detect(helper) != nil {
                            AgentLogo(kind: AgentKind.of(helper), size: 16)
                                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 5.5 }
                        } else {
                            Image(systemName: "apple.terminal")
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("helper-" + helper.address)
                .modifier(HelperMessageMenu(session: session, helper: helper))
            }
        }
        .childRowsColumn()
    }

    /// Compact, like the agent rows: "45s", "30m", "2h", "3d".
    static func elapsed(since createdMs: UInt64, now: Date) -> String {
        let s = max(0, Int(now.timeIntervalSince1970 - Double(createdMs) / 1000))
        switch s {
        case ..<60: return "\(s)s"
        case ..<3600: return "\(s / 60)m"
        case ..<86400: return "\(s / 3600)h"
        default: return "\(s / 86400)d"
        }
    }

    static func status(_ t: Terminal) -> String {
        switch t.agentState {
        case .needsYou: "Needs you"
        case .error: "Error"
        case .working: "Working"
        case .done: "Done"
        case .idle: "Idle"
        case nil: "Running"
        }
    }
}

/// One machine's live terminals, as the lists need them (see `AgentsView.machineLists`).
private struct MachineLists: Identifiable {
    let host: Host
    let session: HostSession
    /// All live terminals, in the agents list's order.
    let ordered: [Terminal]
    /// This core's own terminals and the linked machines' groups, in that order.
    let own: [Terminal]
    let linked: [AgentsView.LinkedGroup]
    /// The same as the session has them: the attention lists sort their own.
    let liveOwn: [Terminal]
    let liveLinked: [AgentsView.LinkedGroup]
    var id: Host.ID { host.id }
}

/// An agent's row. Its sub-agent count is read here, so a chat feed's changes redraw only this row
/// and not the whole list.
private struct SubagentRow: View {
    let terminal: Terminal
    let session: HostSession
    let machine: String?
    let connect: (UUID, String) async -> AnswerFlow.Screen?
    @State private var lifecycle = AgentLifecycle()
    @State private var sending: String?
    @State private var problem: String?
    @State private var showingActivity = false
    private let activity = AgentActivity.shared

    private var canManage: Bool { terminal.isLive && terminal.isAgent && !terminal.address.contains("/") }
    private var canRestart: Bool { canManage && ChatAgent.detect(terminal) != nil }
    private var inlineOptions: [String] {
        terminal.isLive && !terminal.address.contains("/") ? InlineAnswer.options(status: terminal.status) : []
    }

    private func answer(_ index: Int) {
        guard sending == nil,
              let request = InlineAnswer.request(host: session.host.id, terminal: terminal, index: index) else { return }
        sending = request.question.options[index]
        problem = nil
        Task {
            let outcome = await InlineAnswer.perform(request, connect: connect) { question, answer, source in
                AnswerRecorder.record(question: question, answer: answer, session: session, terminal: terminal, source: source)
            }
            sending = nil
            guard outcome != .sent else { return }
            problem = outcome == .failed ? "Couldn't send. Open the chat to answer." : "The question changed. Open the chat."
            try? await Task.sleep(for: .seconds(4))
            problem = nil
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            rowContent
            if !inlineOptions.isEmpty || problem != nil || sending != nil { inlineAnswers }
        }
        #if os(iOS)
        .swipeActions(edge: .leading) {
            MuteSwipeButton(host: session.host.id, terminal: terminal)
        }
        .swipeActions(edge: .trailing) {
            if canManage {
                Button("End", systemImage: "stop.circle", role: .destructive) { lifecycle.confirming = .end }
                if canRestart {
                    Button("Restart", systemImage: "arrow.clockwise") { lifecycle.confirming = .restart }.tint(.orange)
                }
            }
        }
        #endif
    }

    private var inlineAnswers: some View {
        HStack(spacing: 8) {
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.secondary)
            } else if let sending {
                ProgressView().controlSize(.small)
                Text("Sending \(sending)…").font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(Array(inlineOptions.enumerated()), id: \.offset) { index, label in
                    let question = terminal.status?.title ?? terminal.status?.msg ?? "request"
                    let action = label == "Yes" ? "Approve" : "Decline"
                    // Small to look at, but a full 44-point target to tap: the invisible padding
                    // around the pill takes the touch.
                    Button { answer(index) } label: { Text(label).frame(minWidth: 36) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .padding(.vertical, DeviceName.isPhone ? 6 : 0)
                        .contentShape(Rectangle())
                        .accessibilityLabel("\(action) \(question) on \(session.host.name)")
                        .accessibilityIdentifier("inline-\(label.lowercased())-\(session.host.rowID(terminal.address))")
                }
            }
        }
        .buttonBorderShape(.capsule)
    }

    private var showsSubagentRows: Bool {
        session.runningFeed(address: terminal.address).map { !SubagentStep.visible($0.subagents).shown.isEmpty } ?? false
    }

    private var cwd: String { terminal.foreground?.cwd ?? terminal.cwd }
    /// Changes when its chat grows (or it starts or stops working): time to look again.
    private var activityKey: String {
        "\(terminal.agentState == .working)|\(session.runningFeed(address: terminal.address)?.items.count ?? -1)"
    }
    private var worktree: WorktreeRecord? {
        canManage ? WorktreeRegistry.record(host: session.host.id, address: terminal.address) : nil
    }

    private var rowContent: some View {
        AgentRow(host: session.host, terminal: terminal,
                 // The sub-agent rows under it already say how many: no count line then.
                 subagents: showsSubagentRows ? 0 : session.runningSubagents(address: terminal.address),
                 shells: session.runningShells(address: terminal.address),
                 doing: terminal.agentState == .working ? activity.line(host: session.host.id, address: terminal.address) : nil,
                 machine: machine,
                 unsent: !session.host.isDemo && ReplyDrafts.hasUnsent(for: "\(session.host.id.uuidString)|\(terminal.address)"),
                 branch: terminal.isLive && terminal.isAgent ? BranchInfoStore.shared.info(host: session.host.id, cwd: cwd) : nil)
            // At most one ask per folder a minute (the store skips fresh answers); a turn ending forces one.
            .task(id: cwd) {
                guard terminal.isLive, terminal.isAgent else { return }
                while !Task.isCancelled {
                    await BranchInfoStore.shared.refresh(session: session, cwd: cwd)
                    try? await Task.sleep(for: .seconds(BranchInfoStore.maxAge))
                }
            }
            // While it works: what it's doing, in a line the on-device model writes from its chat.
            .task(id: activityKey) {
                guard terminal.agentState == .working, let feed = session.runningFeed(address: terminal.address) else { return }
                await activity.refreshLine(host: session.host.id, address: terminal.address,
                                           agent: terminal.displayName, items: feed.items)
            }
            .sheet(isPresented: $showingActivity) {
                AgentActivitySheet(name: AgentsOrdering.title(terminal), host: session.host.id,
                                   address: terminal.address, agent: terminal.displayName,
                                   feed: session.runningFeed(address: terminal.address))
            }
            .onChange(of: terminal.agentState) { old, new in
                guard old == .working, new != .working, terminal.isLive, terminal.isAgent else { return }
                Task { await BranchInfoStore.shared.refresh(session: session, cwd: cwd, force: true) }
            }
            .contextMenu {
                if terminal.isLive, terminal.isAgent, OnDeviceText.isAvailable,
                   session.runningFeed(address: terminal.address) != nil {
                    Button("What's It Doing?", systemImage: "text.magnifyingglass") { showingActivity = true }
                }
                if terminal.isLive, terminal.isAgent, !terminal.address.contains("/") {
                    if ChatAgent.detect(terminal) != nil {
                        Button("Restart", systemImage: "arrow.clockwise") { lifecycle.confirming = .restart }
                    }
                    Button("End Session", systemImage: "stop.circle", role: .destructive) { lifecycle.confirming = .end }
                }
            }
            .agentLifecycleDialogs(lifecycle, name: AgentsOrdering.title(terminal), end: {
                lifecycle.end(session: session, terminal: terminal, interrupt: nil)
            }, endRemovingWorktree: worktree == nil ? nil : {
                lifecycle.end(session: session, terminal: terminal, interrupt: nil, removeWorktree: worktree)
            }, restart: {
                if let agent = ChatAgent.detect(terminal) {
                    lifecycle.restart(session: session, terminal: terminal, agent: agent, conversationID: nil)
                }
            })
    }
}

private struct MachineHeader: View {
    let host: Host
    let session: HostSession
    let count: Int
    let connectLinked: () -> Void
    private let monitor = MachineHealthMonitor.shared
    @State private var showingSetup = false
    @Environment(HostStore.self) private var hosts

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 8, height: 8)
                // The machine's name leads; its state and count are quieter.
                Text(host.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                if let text = stateText { Text(text).font(.footnote).foregroundStyle(.secondary) }
                Spacer()
                Text("\(count)").font(.footnote).monospacedDigit().foregroundStyle(.secondary)
            }
            if let health = monitor.health[host.id], !health.parts.isEmpty {
                MachineHealthLine(health: health, source: session)
            } else if let message = monitor.failure[host.id] {
                MachineHealthLine(health: nil, failure: message, source: session)
            }
        }
        .textCase(nil)
        .accessibilityElement(children: .combine)
        .task { monitor.track(session) }
        .contextMenu {
            if !host.isDemo {
                Button("Set Up \(host.name)…", systemImage: "checklist") { showingSetup = true }
            }
            if !host.isDemo {
                Button("Connect Linked Machines Directly", systemImage: "arrow.triangle.branch", action: connectLinked)
            }
            Divider()
            Button("Move Up", systemImage: "arrow.up") { withAnimation { hosts.move(host, by: -1) } }
                .disabled(hosts.hosts.first == host)
            Button("Move Down", systemImage: "arrow.down") { withAnimation { hosts.move(host, by: 1) } }
                .disabled(hosts.hosts.last == host)
        }
        .sheet(isPresented: $showingSetup) { MachineSetupView(session: session) }
    }

    private var color: Color {
        switch session.state {
        case .connected: .green
        case .connecting: .yellow
        case .failed: .red
        case .idle: .gray
        }
    }

    private var stateText: String? {
        switch session.state {
        case .connected: nil
        case .connecting: "Connecting…"
        case .failed(_, let retrying): retrying ? "Reconnecting…" : "Can't connect"
        case .idle: "Not connected"
        }
    }
}

/// A machine's health under its name: "load 1.2 · mem 63% · 41 GB free", low disk in orange.
/// Tap for the details; when the last poll failed it reads "Health unavailable" and the tap shows why.
private struct MachineHealthLine: View {
    let health: MachineHealth?
    var failure: String?
    let source: any MachineHealthSource
    @State private var showing = false

    private var line: Text {
        guard let health else { return Text("Health unavailable").foregroundStyle(.secondary) }
        var text = Text("")
        for (index, part) in health.parts.enumerated() {
            if index > 0 { text = text + Text(" · ").foregroundStyle(.secondary) }
            text = text + Text(part.text).foregroundStyle(part.warning ? Color.orange : Color.secondary)
        }
        return text
    }

    var body: some View {
        Button { showing = true } label: {
            line.font(.caption).monospacedDigit().lineLimit(1)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows details")
        .sheet(isPresented: $showing) {
            MachineHealthSheet(health: health, failure: failure, source: source)
        }
    }
}

/// Machines reached through another machine's core ("via mac"): all of them can be turned off, or
/// one at a time, for a machine that is also added directly and would otherwise show twice.
enum LinkedMachines {
    static let showKey = "agents.showLinkedMachines"
    static let hiddenKey = "agents.hiddenLinkedMachines"

    static func hidden(_ stored: String) -> Set<String> {
        Set(stored.split(separator: "\n").map { $0.lowercased() })
    }

    static func hiding(_ name: String, in stored: String) -> String {
        (hidden(stored).union([name.lowercased()])).sorted().joined(separator: "\n")
    }

    /// Whether a terminal shows: a core's own (`t3`) always; a linked one (`laptop/t3`) unless
    /// linked machines are off or that machine is hidden.
    static func shows(_ address: String, showLinked: Bool, hidden: Set<String>) -> Bool {
        guard let slash = address.firstIndex(of: "/") else { return true }
        return showLinked && !hidden.contains(address[..<slash].lowercased())
    }
}

/// A machine reached through another machine's herdr-core.
private struct LinkedMachineHeader: View {
    let name: String
    let via: String
    let state: String?
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
            Text(state == "unreachable" ? "unreachable · via \(via)" : "via \(via)")
                .font(.footnote).foregroundStyle(.secondary)
            Spacer()
            Text("\(count)").font(.footnote).monospacedDigit().foregroundStyle(.secondary)
        }
        .textCase(nil)
        .accessibilityElement(children: .combine)
    }

    private var color: Color {
        switch state {
        case "connected": .green
        case "connecting", "needs_login": .yellow
        case "unreachable": .red
        default: .gray
        }
    }
}

private struct AttentionHeader: View {
    let title: String
    let count: Int?
    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
            Spacer()
            if let count { Text("\(count)").font(.footnote).monospacedDigit().foregroundStyle(.secondary) }
        }
        .textCase(nil)
        .accessibilityElement(children: .combine)
    }
}

/// The list's behavior, the same whichever way it's grouped.
private struct AgentsListBehavior: ViewModifier {
    let view: AgentsView
    /// The addresses in list order: a change re-sorts the rows, which then glide.
    let orderKey: [String]
    func body(content: Content) -> some View { view.applyBehavior(content, orderKey: orderKey) }
}

/// Leading swipe on an agent's row: mute or unmute its notifications.
struct MuteSwipeButton: View {
    let host: UUID
    let terminal: Terminal

    var body: some View {
        let muted = Delivery.prefs.isMuted(host: host, address: terminal.address)
        Button(muted ? "Unmute" : "Mute", systemImage: muted ? "bell" : "bell.slash") {
            var prefs = Delivery.prefs
            prefs.setMuted(!muted, host: host, address: terminal.address, name: terminal.displayName)
            Delivery.prefs = prefs
        }
        .tint(.indigo)
    }
}

/// "Mute notifications" / "Unmute" for one agent, in its row's context menu.
struct MuteNotificationsButton: View {
    let host: UUID
    let terminal: Terminal

    var body: some View {
        let muted = Delivery.prefs.isMuted(host: host, address: terminal.address)
        Button(muted ? "Unmute" : "Mute Notifications", systemImage: muted ? "bell" : "bell.slash") {
            var prefs = Delivery.prefs
            prefs.setMuted(!muted, host: host, address: terminal.address, name: terminal.displayName)
            Delivery.prefs = prefs
        }
    }
}

extension AgentsView {
    /// Every listed agent, for the "while you were away" card.
    private var awayCandidates: [AwayDigestModel.Candidate] {
        machineLists.flatMap { list in
            list.ordered.map { t in
                AwayDigestModel.Candidate(
                    host: list.host,
                    machine: t.address.contains("/") ? String(t.address.prefix { $0 != "/" }) : list.host.name,
                    terminal: t, lines: list.session.digestLines(address: t.address))
            }
        }
    }
}

/// herdr-core updates for the connected machines: one banner each, or one "Update All" row when
/// two or more need it (hidden when current or dismissed).
private struct CoreUpdateSection: View {
    let sessions: SessionStore
    let hosts: [Host]
    private let updates = CoreUpdates.shared
    @AppStorage("coreUpdate.dismissed") private var dismissed = ""

    var body: some View {
        let hidden = SameMachine.duplicates(hosts.map { ($0, sessions.existing($0.id)?.coreName) })
        let outdated = hosts.filter { !hidden.keys.contains($0.id) }.compactMap { sessions.existing($0.id) }
            .filter { CoreUpdates.newer(than: $0.coreVersion, latest: updates.latest) != nil }
        let pending = CoreUpdateBatch.pending(outdated, latest: updates.latest, dismissed: dismissed)
        Group {
            if pending.count >= 2 {
                Section { CoreUpdateAllRow(sessions: pending) }
            } else if !outdated.isEmpty {
                Section {
                    ForEach(outdated, id: \.host.id) { session in
                        CoreUpdateBanner(session: session, inList: true)
                            .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 4, trailing: 8))
                            .listRowBackground(Color.clear)
                    }
                }
            }
        }
        .task { await updates.refresh() }
    }
}
