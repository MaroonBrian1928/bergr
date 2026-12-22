import Foundation
import HerdrKit
import SwiftUI

/// Closing chats nobody has touched for days, to free the memory their agents hold on the machine,
/// and opening them again. The helper there finds, closes and lists them (`--tidy` in
/// bergr-notify.py, v34), also on its own while Bergr is closed.
enum TidyUp {
    nonisolated static let helperVersion = 34
    /// On a terminal: never closed. Every device and the helper see it.
    nonisolated static let keepLabel = "bergr.keep"
    nonisolated static let choices: [(hours: Int, title: String)] = [(24, "1 day"), (72, "3 days"), (168, "1 week")]

    struct Chat: Codable, Equatable, Identifiable, Sendable {
        var address: String
        var agent: String
        /// The conversation's id.
        var id: String
        var folder: String
        var title: String
        var space: String
        var codeMode: Bool
        var idleSince: Double
        var closedAt: Double?
        var why: String?

        var chatAgent: ChatAgent? { ChatAgent(rawValue: agent) }
        var name: String { title.isEmpty ? chatAgent?.displayName ?? "Chat" : title }
    }

    struct Kept: Codable, Equatable, Sendable { let address: String; let why: String }

    struct Answer: Decodable, Sendable {
        var error: String?
        var close: [Chat]?
        var skipped: [Chat]?
        var closed: [Chat]?
        var kept: [Kept]?
        var hours: Int?
        var chats: [Chat]?
        var claimed: Bool?
    }

    enum Failure: LocalizedError, Equatable {
        case oldHelper, noHelper, noAnswer, said(String)
        var errorDescription: String? {
            switch self {
            case .oldHelper: "Needs the helper update."
            case .noHelper: "Bergr's helper isn't installed there. Turning on notifications installs it."
            case .noAnswer: "The machine didn't answer."
            case .said(let text): text
            }
        }
    }

    /// Runs the installed helper with the request. An older one doesn't know `--tidy` and would start
    /// a second service instead, so its version is looked at first.
    nonisolated static let script = """
    import os, re, sys
    q = sys.argv[1]
    for p in ("~/.local/bin/bergr-notify", os.path.join(os.environ.get("LOCALAPPDATA", "~"), "bergr", "bergr-notify.py")):
        p = os.path.expanduser(p)
        if os.path.isfile(p):
            with open(p, encoding="utf-8") as f:
                s = f.read()
            m = re.search(r"^VERSION = (\\d+)", s, re.M)
            if m and int(m.group(1)) >= \(helperVersion):
                sys.argv = [p, "--tidy", q]
                exec(compile(s, p, "exec"), {"__name__": "__main__", "__file__": p})
            else:
                print("bergr-tidy-old")
            break
    else:
        print("bergr-tidy-none")
    """

    nonisolated static func command(_ request: [String: Any], windows: Bool) throws -> PushRegistration.RemoteCommand {
        let data = try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])
        return PushRegistration.pythonCommand(code: script, argument: data.base64EncodedString(), windows: windows)
    }

    nonisolated static func parse(_ output: String) throws -> Answer {
        // The last line that is one: a login banner may come first.
        for line in output.split(whereSeparator: \.isNewline).reversed() {
            if line == "bergr-tidy-old" { throw Failure.oldHelper }
            if line == "bergr-tidy-none" { throw Failure.noHelper }
            guard line.hasPrefix("bergr-tidy "),
                  let answer = try? JSONDecoder().decode(Answer.self, from: Data(line.dropFirst(11).utf8)) else { continue }
            if let error = answer.error { throw Failure.said(error) }
            return answer
        }
        throw Failure.noAnswer
    }

    @MainActor static func ask(_ request: [String: Any], on session: HostSession) async throws -> Answer {
        #if DEBUG
        if session.host.isDemo { return TidyDemo.shared.answer(request, on: session.host.id) }
        #endif
        let command = try command(request, windows: session.isWindowsHost)
        return try parse(try await session.commandOutput(command.command, input: command.input, timeout: .seconds(120)))
    }

    /// Not Windows yet: Bergr can't start agents there, so nothing could be opened again.
    @MainActor static func reaches(_ session: HostSession) -> Bool {
        session.state == .connected && !session.isWindowsHost && (session.canRunCommands || (session.host.isDemo && debugFlag("bergr.demoTidy")))
    }

    static func isKept(_ terminal: Terminal) -> Bool { terminal.labels[keepLabel] == "1" }
}

/// The chats closed on each machine.
@MainActor @Observable
final class ClosedChats {
    static let shared = ClosedChats()

    private(set) var chats: [Host.ID: [TidyUp.Chat]] = [:]
    private(set) var hours: [Host.ID: Int] = [:]
    /// Conversations being opened again.
    private(set) var reopening: Set<String> = []
    var error: String?
    @ObservationIgnored private var asked: [Host.ID: Date] = [:]

    func take(_ answer: TidyUp.Answer, from host: Host.ID) {
        if let list = answer.chats { chats[host] = list }
        if let value = answer.hours { hours[host] = value }
        asked[host] = .now
    }

    /// At most once a minute per machine; quiet when it can't be told (no helper, an older one).
    func refresh(_ session: HostSession) async {
        let host = session.host.id
        guard TidyUp.reaches(session), asked[host].map({ -$0.timeIntervalSinceNow > 60 }) ?? true else { return }
        asked[host] = .now
        if let answer = try? await TidyUp.ask(["do": "status"], on: session) { take(answer, from: host) }
    }

    /// Starts the agent again with that conversation, in its folder; returns the new terminal's address.
    func reopen(_ chat: TidyUp.Chat, on session: HostSession) async -> String? {
        guard reopening.insert(chat.id).inserted else { return nil }
        defer { reopening.remove(chat.id) }
        error = nil
        do {
            // Another device may be opening it too: two agents in one conversation garble it.
            let now = try await TidyUp.ask(["do": "claim", "id": chat.id], on: session)
            take(now, from: session.host.id)
            guard now.claimed == true else {
                throw TidyUp.Failure.said("That chat is already open again, or its conversation is gone.")
            }
            let address: String
            if session.host.isDemo {
                address = session.terminals.first { $0.isAgent }?.address ?? ""
            } else {
                do {
                    address = try await session.run(try await Self.request(chat, on: session)).address
                } catch {
                    _ = try? await TidyUp.ask(["do": "release", "id": chat.id], on: session)
                    throw error
                }
            }
            // Only off this list: the machine keeps it on its own until it sees the chat open.
            chats[session.host.id]?.removeAll { $0.id == chat.id }
            return address
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    private static func request(_ chat: TidyUp.Chat, on session: HostSession) async throws -> RunRequest {
        let output = try await session.commandOutput(NewSession.locateCommand)
        guard let agent = chat.chatAgent, let path = NewSession.parseLocated(output).first(where: { $0.agent == agent })?.path,
              let argv = RecentSessions.resumeArgv(agent: agent, path: path, id: chat.id) else {
            throw TidyUp.Failure.said("\(chat.chatAgent?.displayName ?? "Its agent") isn't on this machine's PATH.")
        }
        return request(chat, argv: argv, path: NewSession.parsePath(output), windows: session.isWindowsHost)
    }

    nonisolated static func request(_ chat: TidyUp.Chat, argv: [String], path: String?, windows: Bool) -> RunRequest {
        let extra = chat.codeMode ? [NewSession.codeModeVariable: "1"] : [:]
        var request = RunRequest(argv: NewSession.clean(argv, windows: windows, set: extra))
        if let path { request.env?["PATH"] = path }
        if windows { for (k, v) in extra { request.env?[k] = v } }
        request.cwd = chat.folder.isEmpty ? nil : chat.folder
        request.labels = [Terminal.seenLabel: "0",
                          HerdrAppLayout.spaceLabel: chat.space.isEmpty ? HerdrAppLayout.newSpaceID() : chat.space]
        // It worked there before: the folder's trust question needs no second answer.
        if chat.chatAgent != .codex, !chat.folder.isEmpty { request.labels?[NewSession.trustLabel] = chat.folder }
        return request
    }
}

/// "Show 13 closed" at the end of the Agents list; a tap on one opens it again.
struct ClosedChatsSection<Header: View>: View {
    let sessions: [HostSession]
    let open: (Host.ID, String) -> Void
    @ViewBuilder let header: Header
    @State private var showing = false
    private let store = ClosedChats.shared

    private struct Row: Identifiable {
        let session: HostSession
        let chat: TidyUp.Chat
        var id: String { "\(session.host.id)|\(chat.id)" }
    }

    private var rows: [Row] {
        sessions.filter(TidyUp.reaches).flatMap { s in (store.chats[s.host.id] ?? []).map { Row(session: s, chat: $0) } }
            .sorted { ($0.chat.closedAt ?? 0) > ($1.chat.closedAt ?? 0) }
    }

    var body: some View {
        let rows = rows
        Group {
            if !rows.isEmpty {
                LookSection {
                    if showing {
                        ForEach(rows) { row in
                            Button { reopen(row) } label: { label(row) }
                                .buttonStyle(.plain)
                                .disabled(store.reopening.contains(row.chat.id))
                                .accessibilityHint("Opens it again")
                                .accessibilityIdentifier("closed-chat")
                        }
                        .selectionDisabled()
                    }
                    Button(showing ? "Hide closed" : "Show \(rows.count) closed") { withAnimation { showing.toggle() } }
                        .font(.footnote.weight(.semibold))
                        .selectionDisabled()
                        .accessibilityIdentifier("show-closed")
                } header: { header }
            }
        }
    }

    private func reopen(_ row: Row) {
        Task {
            if let address = await store.reopen(row.chat, on: row.session), !address.isEmpty { open(row.session.host.id, address) }
        }
    }

    private func label(_ row: Row) -> some View {
        HStack(spacing: 12) {
            ChatLogo(chat: row.chat).opacity(0.6)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.chat.name).lineLimit(1)
                Text("\(row.session.host.name) · closed \(TidyUpSheet.ago(row.chat.closedAt ?? 0))")
                    .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if store.reopening.contains(row.chat.id) {
                ProgressView().controlSize(.small)
            } else {
                Text("Reopen").font(.footnote.weight(.semibold)).foregroundStyle(.tint)
            }
        }
        .contentShape(.rect)
    }
}

/// Asks the machines for their closed chats. On the list itself: a section with nothing in it never
/// appears, so it would never ask.
struct ClosedChatsLoader: ViewModifier {
    let sessions: [HostSession]
    @Environment(\.scenePhase) private var scenePhase
    private let store = ClosedChats.shared

    func body(content: Content) -> some View {
        let ready = sessions.filter(TidyUp.reaches)
        content
            .task(id: "\(ready.map(\.host.id.uuidString))\(scenePhase == .active)") {
                guard scenePhase == .active else { return }
                for session in ready { await store.refresh(session) }
            }
            .alert("Couldn't open that chat", isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
                Button("OK") { store.error = nil }
            } message: { Text(store.error ?? "") }
    }
}

private struct ChatLogo: View {
    let chat: TidyUp.Chat
    private var kind: AgentKind {
        switch chat.chatAgent {
        case .claude: .claude
        case .codex: .codex
        case .antigravity: .antigravity
        default: .shell
        }
    }
    var body: some View { AgentLogo(kind: kind, size: 20) }
}

/// Keep Open / Allow Closing, in a chat row's menu.
struct KeepOpenButton: View {
    let session: HostSession
    let terminal: Terminal

    var body: some View {
        if terminal.isLive, terminal.isAgent, !terminal.address.contains("/") {
            let kept = TidyUp.isKept(terminal)
            Button(kept ? "Allow Closing When Idle" : "Keep Open", systemImage: kept ? "pin.slash" : "pin") {
                Task { try? await session.label(terminal.address, [TidyUp.keepLabel: kept ? "0" : "1"]) }
            }
        }
    }
}

/// What would close, per machine, before anything does; and whether that goes on by itself.
struct TidyUpSheet: View {
    let sessions: [HostSession]
    @Environment(\.dismiss) private var dismiss
    @State private var hours = 72
    @State private var automatic = false
    /// What the machines do now, read once; nothing is sent until the user changes it.
    @State private var wasAutomatic: Bool?
    @State private var firstHours = 72
    @State private var switched = false
    @State private var found: [Host.ID: Result<TidyUp.Answer, TidyUp.Failure>] = [:]
    @State private var keep: Set<String> = []
    @State private var working = false
    @State private var results: [String]?

    private var ready: [HostSession] { sessions.filter(TidyUp.reaches) }

    private func key(_ session: HostSession, _ chat: TidyUp.Chat) -> String { "\(session.host.id)|\(chat.address)" }
    private func chats(_ session: HostSession) -> [TidyUp.Chat] {
        if case .success(let answer) = found[session.host.id] { answer.close ?? [] } else { [] }
    }
    private var picked: Int { ready.reduce(0) { n, s in n + chats(s).count { !keep.contains(key(s, $0)) } } }
    private var loading: Bool { ready.contains { found[$0.host.id] == nil } }
    private var changed: Bool { switched || (automatic && hours != firstHours) }
    /// What to tell this machine, or nil: other hours don't turn on one that was off.
    private func setting(_ session: HostSession) -> Int? {
        guard changed, switched || ClosedChats.shared.hours[session.host.id] ?? 0 > 0 else { return nil }
        return automatic ? hours : 0
    }

    var body: some View {
        NavigationStack {
            List {
                if let results {
                    Section {
                        ForEach(results, id: \.self) { Text($0) }
                    } footer: {
                        Text("Closed chats are at the end of the Agents list. Tap one to open it again.")
                    }
                } else {
                    choices
                    ForEach(ready, id: \.host.id) { machine($0) }
                    if ready.isEmpty { Text("No machine is connected.").foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("Tidy Up")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if results == nil {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(working) }
                }
            }
            .safeAreaInset(edge: .bottom) { action }
        }
        .interactiveDismissDisabled(working)
        .task(id: "\(hours)\(ready.map(\.host.id.uuidString))") { await look() }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 520)
        #endif
    }

    private var choices: some View {
        Section {
            Picker("Idle for", selection: $hours) {
                ForEach(TidyUp.choices, id: \.hours) { Text($0.title).tag($0.hours) }
            }
            .disabled(working)
            Toggle("Do this automatically", isOn: Binding(get: { automatic }, set: { automatic = $0; switched = true }))
                .disabled(working || wasAutomatic == nil)
                .accessibilityIdentifier("tidy-automatic")
        } footer: {
            Text("Closing a chat frees the memory it uses on your computer. The conversation is kept, and you can open it again. Claude Code itself deletes conversations after 30 days unless you've changed that.")
        }
    }

    @ViewBuilder private func machine(_ session: HostSession) -> some View {
        Section(session.host.name) {
            switch found[session.host.id] {
            case nil:
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Looking…").foregroundStyle(.secondary) }
            case .failure(let failure):
                Text(failure.localizedDescription).foregroundStyle(.secondary)
            case .success(let answer):
                ForEach(answer.close ?? [], id: \.address) { row($0, session) }
                if (answer.close ?? []).isEmpty { Text("Nothing to close.").foregroundStyle(.secondary) }
                let skipped = answer.skipped ?? []
                if !skipped.isEmpty {
                    DisclosureGroup("\(skipped.count) staying open") {
                        ForEach(skipped, id: \.address) { chat in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(chat.name).lineLimit(1)
                                Text((chat.why ?? "").prefix(1).uppercased() + (chat.why ?? "").dropFirst())
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func row(_ chat: TidyUp.Chat, _ session: HostSession) -> some View {
        let on = !keep.contains(key(session, chat))
        return Button {
            if on { keep.insert(key(session, chat)) } else { keep.remove(key(session, chat)) }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.title3).foregroundStyle(on ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                VStack(alignment: .leading, spacing: 2) {
                    Text(chat.name).foregroundStyle(.primary).lineLimit(1)
                    Text(on ? "Idle for \(Self.age(chat.idleSince))" : "Keep open").font(.footnote).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                ChatLogo(chat: chat)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(working)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier("tidy-row")
    }

    private var actionTitle: String {
        if results != nil { return "Done" }
        if working { return "Closing…" }
        return picked > 0 ? "Close \(picked) Chat\(picked == 1 ? "" : "s")" : "Save"
    }

    private var action: some View {
        Button {
            if results != nil { dismiss() } else { Task { await go() } }
        } label: { Text(actionTitle).frame(maxWidth: .infinity) }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .disabled(results == nil && (working || loading || (picked == 0 && !changed && keep.isEmpty)))
            .padding(.horizontal, 20).padding(.vertical, 10)
            .background(.bar)
            .accessibilityIdentifier("tidy-go")
    }

    private func look() async {
        guard !working, results == nil else { return }
        found = [:]
        let hours = hours
        if wasAutomatic == nil {
            var chosen = 0
            for session in ready {
                if let now = try? await TidyUp.ask(["do": "status"], on: session) {
                    ClosedChats.shared.take(now, from: session.host.id)
                    chosen = max(chosen, now.hours ?? 0)
                }
            }
            guard !Task.isCancelled else { return }
            automatic = chosen > 0
            wasAutomatic = automatic
            // Starts this over with the machines' own choice.
            if chosen > 0 { firstHours = chosen }
            if chosen > 0, chosen != hours { self.hours = chosen; return }
        }
        await withTaskGroup(of: (Host.ID, Result<TidyUp.Answer, TidyUp.Failure>).self) { group in
            for session in ready {
                let id = session.host.id
                group.addTask { @MainActor in
                    do { return (id, .success(try await TidyUp.ask(["do": "survey", "hours": hours], on: session))) }
                    catch { return (id, .failure(error as? TidyUp.Failure ?? .noAnswer)) }
                }
            }
            for await (id, result) in group where !Task.isCancelled { found[id] = result }
        }
    }

    private func go() async {
        working = true
        defer { working = false }
        var lines: [String] = []
        for session in ready {
            guard case .success(let answer) = found[session.host.id] else { continue }
            let name = session.host.name
            let all = answer.close ?? []
            var unkept = false
            for chat in all where keep.contains(key(session, chat)) {
                if session.host.isDemo { continue }
                do { try await session.label(chat.address, [TidyUp.keepLabel: "1"]) } catch { unkept = true }
            }
            // Marked first: turned on without the mark, the helper would close what was to stay.
            if unkept {
                lines.append("\(name): nothing changed, the chats to keep couldn't be marked.")
                continue
            }
            do {
                let setting = setting(session)
                if let setting {
                    ClosedChats.shared.take(try await TidyUp.ask(["do": "set", "hours": setting], on: session), from: session.host.id)
                }
                let picked = all.filter { !keep.contains(key(session, $0)) }
                var text = setting.map { $0 > 0 ? "tidies up by itself from now on" : "no longer tidies up by itself" } ?? "nothing to close"
                if !picked.isEmpty {
                    let chats = Dictionary(picked.map { ($0.address, $0.id) }, uniquingKeysWith: { a, _ in a })
                    let done = try await TidyUp.ask(["do": "close", "hours": hours, "chats": chats], on: session)
                    ClosedChats.shared.take(done, from: session.host.id)
                    text = "\(done.closed?.count ?? 0) closed"
                    if let kept = done.kept, !kept.isEmpty { text += ", \(kept.count) left open (\(Set(kept.map(\.why)).sorted().joined(separator: ", ")))" }
                }
                lines.append("\(name): \(text).")
            } catch {
                lines.append("\(name): \(error.localizedDescription)")
            }
        }
        results = lines.isEmpty ? ["Nothing changed."] : lines
    }

    nonisolated static func age(_ since: Double, now: Date = .now) -> String {
        let hours = max(0, Int((now.timeIntervalSince1970 - since) / 3600))
        if hours < 48 { return "\(hours) hour\(hours == 1 ? "" : "s")" }
        return "\(hours / 24) days"
    }

    nonisolated static func ago(_ at: Double, now: Date = .now) -> String {
        now.timeIntervalSince1970 - at < 3600 ? "just now" : age(at, now: now) + " ago"
    }
}

/// Opens the sheet: under Older in the list, and in Settings.
struct TidyUpButton<Label: View>: View {
    let sessions: [HostSession]
    @ViewBuilder let label: Label
    @State private var showing = false

    var body: some View {
        Button { showing = true } label: { label }
            .accessibilityIdentifier("tidy-up")
            .sheet(isPresented: $showing) { TidyUpSheet(sessions: sessions) }
    }
}

#if DEBUG
/// `-bergr.demoTidy YES`: idle chats to close on the demo machine (tests, screenshots).
@MainActor private final class TidyDemo {
    static let shared = TidyDemo()
    /// The first machine that asks has them all.
    private var owner: Host.ID?
    private var hours = 0
    private var closed: [TidyUp.Chat] = []
    private var idle: [TidyUp.Chat] = [
        ("claude", "Fix the checkout total", 210), ("claude", "Rename the settings page", 150),
        ("codex", "Speed up the test run", 122), ("antigravity", "Try the new icons", 80),
    ].enumerated().map { i, c in
        TidyUp.Chat(address: "d\(i)", agent: c.0, id: "demo-tidy-\(i)", folder: "/work", title: c.1, space: "", codeMode: false,
                    idleSince: Date.now.timeIntervalSince1970 - Double(c.2) * 3600)
    }

    func answer(_ request: [String: Any], on host: Host.ID) -> TidyUp.Answer {
        owner = owner ?? host
        guard host == owner else { return TidyUp.Answer(close: [], skipped: [], hours: hours, chats: []) }
        switch request["do"] as? String {
        case "survey":
            let since = Date.now.timeIntervalSince1970 - Double(request["hours"] as? Int ?? 0) * 3600
            var stays = TidyUp.Chat(address: "d9", agent: "claude", id: "", folder: "/work", title: "Watch the nightly build",
                                    space: "", codeMode: false, idleSince: 0)
            stays.why = "has background work"
            return TidyUp.Answer(close: idle.filter { $0.idleSince <= since }, skipped: [stays])
        case "close":
            let ids = Set((request["chats"] as? [String: String] ?? [:]).values)
            var now = idle.filter { ids.contains($0.id) }
            for i in now.indices { now[i].closedAt = Date.now.timeIntervalSince1970 }
            idle.removeAll { ids.contains($0.id) }
            closed = now + closed
            return TidyUp.Answer(closed: now, kept: [], hours: hours, chats: closed)
        case "set": hours = request["hours"] as? Int ?? 0
        case "claim":
            closed.removeAll { $0.id == request["id"] as? String }
            return TidyUp.Answer(hours: hours, chats: closed, claimed: true)
        default: break
        }
        return TidyUp.Answer(hours: hours, chats: closed)
    }
}
#endif
