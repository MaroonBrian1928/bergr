import HerdrKit
import SwiftUI

/// Sub-agents a followed chat's agent runs, shown under its row on the Agents screen and readable
/// as their own (read-only) thread. Only what the chat feed knows: an unfollowed chat shows none.
enum SubagentStep {
    /// Tool names (Claude's and Codex's) as a short, generic phrase: no commands or paths.
    private static let tools: [String: String] = [
        "bash": "Running a command", "shell": "Running a command", "exec_command": "Running a command",
        "exec": "Running a command", "write_stdin": "Running a command", "powershell": "Running a command",
        "read": "Reading files", "view_image": "Reading files", "notebookread": "Reading files",
        "edit": "Editing files", "multiedit": "Editing files", "write": "Editing files",
        "apply_patch": "Editing files", "notebookedit": "Editing files",
        "grep": "Searching", "glob": "Searching", "ls": "Searching", "toolsearch": "Searching",
        "webfetch": "Reading the web", "websearch": "Searching the web", "web_search": "Searching the web",
        "repl": "Running a script", "script": "Running a script", "todowrite": "Planning",
        "update_plan": "Planning", "task": "Starting a sub-agent", "agent": "Starting a sub-agent",
        "spawn_agent": "Starting a sub-agent",
    ]

    /// What a sub-agent does now, from the helper's summary ("Bash git status --short", or its last
    /// line of prose), at most `limit` characters.
    static func label(_ summary: String, limit: Int = 40) -> String {
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let first = String(trimmed.prefix { !$0.isWhitespace })
        if let phrase = tools[first.lowercased()] { return phrase }
        if first.hasPrefix("mcp__") { return "Using a tool" }
        // Prose: paths become their last part, code marks go.
        let words = trimmed.split(whereSeparator: \.isWhitespace).map { word -> String in
            var w = word.replacingOccurrences(of: "`", with: "")
            if w.contains("/") || w.hasPrefix("~") {
                let trail = w.last.map { ".,:;)".contains($0) } == true ? String(w.removeLast()) : ""
                w = (w.split(separator: "/").last.map(String.init) ?? w) + trail
            }
            return w
        }
        let text = words.joined(separator: " ")
        return text.count > limit ? String(text.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…" : text
    }

    /// The running sub-agents (not background shells) worth a row, and how many more fold away.
    static func visible(_ agents: [ChatFeed.SubagentInfo], max: Int = 3) -> (shown: [ChatFeed.SubagentInfo], more: Int) {
        let running = agents.filter { $0.state == .running && !$0.isShell }
        return (Array(running.prefix(max)), Swift.max(0, running.count - max))
    }
}

/// Where a sub-agent's thread can be read from: its machine and the terminal of the agent that
/// started it. Set by the chat, so its sub-agent lines open their thread.
struct SubagentThreadSource {
    let session: HostSession
    let address: String
}

extension EnvironmentValues {
    @Entry var subagentThreadSource: SubagentThreadSource?
    /// Opens a sub-agent's thread in a sheet held by a stable ancestor (the Agents screen), so the
    /// sheet stays when the row that opened it goes (the sub-agent finished).
    @Entry var openSubagentThread: (@MainActor (SubagentThreadRequest) -> Void)?
}

/// A sub-agent thread to show: where to read it and which sub-agent. Its id doesn't change while
/// the sub-agent's state does, so an open sheet isn't replaced.
struct SubagentThreadRequest: Identifiable {
    let source: SubagentThreadSource
    let agent: ChatFeed.SubagentInfo
    var id: String { "\(source.session.host.id.uuidString)|\(source.address)|\(agent.id)" }
}

/// The running sub-agents of a followed chat, under its row on the Agents screen.
struct SubagentRows: View {
    let session: HostSession
    let address: String
    let feed: ChatFeed
    @Environment(\.openSubagentThread) private var openThread

    var body: some View {
        let (shown, more) = SubagentStep.visible(feed.subagents)
        if !shown.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(shown) { agent in
                    Button {
                        openThread?(SubagentThreadRequest(source: SubagentThreadSource(session: session, address: address), agent: agent))
                    } label: {
                        ChildRowLabel(name: agent.name, detail: SubagentStep.label(agent.summary),
                                      startedMs: agent.started.map { UInt64(max(0, $0.timeIntervalSince1970) * 1000) }) {
                            Image(systemName: "person.2.badge.gearshape.fill")
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("subagent-" + agent.id)
                    .accessibilityLabel("Sub-agent \(agent.name), \(SubagentStep.label(agent.summary))")
                    .accessibilityHint("Opens its conversation")
                }
                if more > 0 {
                    Text("+\(more) more").font(.footnote).foregroundStyle(.secondary)
                        .padding(.leading, ChildRowMetrics.glyph + ChildRowMetrics.gap)
                        .frame(minHeight: ChildRowMetrics.height)
                }
            }
            .childRowsColumn()
        }
    }
}

/// One child row under an agent (a helper terminal or a sub-agent): a small glyph in the parent's
/// text column, the name, what it's doing in a quieter color, and how long it has run at the end.
enum ChildRowMetrics {
    static let glyph: CGFloat = 22
    static let gap: CGFloat = 6
    /// Tight enough to read as one group under the agent, with hit areas that don't overlap.
    static let height: CGFloat = 36
}

struct ChildRowLabel<Glyph: View>: View {
    private typealias M = ChildRowMetrics
    let name: String
    let detail: String
    let startedMs: UInt64?
    @ViewBuilder let icon: () -> Glyph
    @Environment(\.dynamicTypeSize) private var typeSize
    /// Half the name font's cap height, scaled with Dynamic Type.
    @ScaledMetric(relativeTo: .subheadline) private var capHalf: CGFloat = 5.3

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: M.gap) {
            // Centred on the name's capitals, not on its baseline: the sub-agent symbol's gear badge
            // hangs below the baseline, so baseline alignment made it look low.
            icon().font(.footnote.weight(.semibold)).symbolRenderingMode(.monochrome)
                .foregroundStyle(.secondary).frame(width: M.glyph)
                .alignmentGuide(.firstTextBaseline) { d in d[VerticalAlignment.center] + capHalf }
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.subheadline)
                    if !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(.secondary) }
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(name).font(.subheadline).lineLimit(1).layoutPriority(1)
                    if !detail.isEmpty { Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
                }
            }
            Spacer(minLength: 8)
            if let startedMs {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(HelperRows.elapsed(since: startedMs, now: context.date))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
        }
        .frame(minHeight: M.height)
        .contentShape(Rectangle())
    }
}

extension View {
    /// Child rows start at their parent's text column, and so does the separator after them.
    func childRowsColumn() -> some View {
        padding(.leading, 30)
            .alignmentGuide(.listRowSeparatorLeading) { _ in 30 }
    }
}

/// A sub-agent's thread in a sheet of its own.
struct SubagentThreadSheet: View {
    let source: SubagentThreadSource
    let agent: ChatFeed.SubagentInfo
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            SubagentThreadView(source: source, agent: agent)
                .navigationTitle(agent.name)
                .inlineNavigationTitle()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
    }
}

/// A sub-agent's own conversation, read-only: the chat's rows, no reply box. When its thread can't
/// be found (a Codex thread that isn't in the sessions tree), what the parent's chat knows of it.
struct SubagentThreadView: View {
    let source: SubagentThreadSource
    let agent: ChatFeed.SubagentInfo
    @State private var feed = ChatFeed()
    @State private var missing = false
    @Environment(\.colorScheme) private var colorScheme
    @ActiveLook private var look

    private var palette: ChatPalette { .of(colorScheme, look: look) }

    /// The conversation as rows: consecutive tool calls fold into one run, as in the chat.
    enum Row: Identifiable {
        case item(ChatFeed.Item)
        case tools([ChatFeed.Item])
        var id: String {
            switch self {
            case .item(let item): item.id
            case .tools(let items): "tools-" + (items.first?.id ?? "")
            }
        }
    }

    static func rows(_ items: [ChatFeed.Item]) -> [Row] {
        var rows: [Row] = []
        for item in items {
            if case .tool = item.kind {
                if case .tools(let run) = rows.last { rows[rows.count - 1] = .tools(run + [item]) }
                else { rows.append(.tools([item])) }
            } else {
                rows.append(.item(item))
            }
        }
        return rows
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                if feed.items.isEmpty {
                    fallback
                } else {
                    ForEach(Self.rows(feed.items)) { row($0) }
                }
            }
            .padding(16)
        }
        .defaultScrollAnchor(.bottom)
        .background(palette.background)
        .accessibilityIdentifier("subagent-thread")
        .task {
            if !(await source.session.followSubagent(agent, address: source.address, into: feed)) { missing = true }
        }
    }

    @ViewBuilder private var fallback: some View {
        switch feed.phase {
        case .loading where !missing:
            ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
        default:
            VStack(alignment: .leading, spacing: 8) {
                Text("Its own conversation isn't available on the machine.")
                    .font(.footnote).foregroundStyle(palette.secondary)
                SubagentGroup(agents: [agent], palette: palette)
            }
        }
    }

    @ViewBuilder private func row(_ row: Row) -> some View {
        switch row {
        case .tools(let items):
            ToolRun(steps: items.compactMap { item in
                guard case .tool(let name, let summary) = item.kind else { return nil }
                return ToolRun.Step(id: item.id, name: name, summary: summary,
                                    output: feed.toolOutput[item.id].flatMap { $0.isEmpty ? nil : $0 },
                                    failed: feed.toolFailed.contains(item.id))
            }, palette: palette)
        case .item(let item):
            switch item.kind {
            case .user(let text):
                UserBubble(text: text, palette: palette)
            case .assistant(_, let blocks):
                MarkdownView(blocks: blocks, palette: palette)
                    .frame(maxWidth: .infinity, alignment: .leading)
            case .plan(let steps):
                PlanCard(steps: steps, palette: palette)
            case .image(let data, let fromUser):
                ImageBubble(data: data, fromUser: fromUser, palette: palette)
            case .note(let text):
                Text(text).font(.footnote).foregroundStyle(palette.secondary)
            case .agentMessage(let message):
                AgentMessageRow(message: message, palette: palette) { nil }
            default:
                EmptyView()
            }
        }
    }
}

extension HostSession {
    /// Follows one sub-agent's own conversation into `feed` (the helper's "sub" mode), with the
    /// launch details of its parent's chat, until cancelled. The demo's come from `DemoChat`.
    /// Returns false at once when there is nothing to follow.
    @MainActor
    @discardableResult
    func followSubagent(_ agent: ChatFeed.SubagentInfo, address: String, into feed: ChatFeed) async -> Bool {
        if host.isDemo {
            guard let events = DemoChat.subagentThread(agent.id) else { return false }
            feed.loadEvents(events)
            return true
        }
        guard !agent.isShell, let (chat, start) = chatLaunch(address: address) else { return false }
        await feed.run(session: self, agent: chat, pid: start.pid, cwd: start.cwd,
                       sessionHint: start.sessionHint, subagent: agent.id)
        return true
    }
}
