import HerdrKit
import SwiftUI

/// `/delegate <task>` in the reply field (also ⋯ → "Start Agent…"): a worker agent from one of the machine's templates, started
/// under this chat's terminal (`terminal.run` with `parent`), in its folder, so it nests there as a helper.
enum DelegateCommand {
    static let name = "/delegate"
    static let command = ChatFeed.Command(name: name, description: "Start a helper agent")

    /// The agent's commands with this one first; one of its own by the same name can't be reached.
    static func adding(to commands: [ChatFeed.Command]) -> [ChatFeed.Command] {
        [command] + commands.filter { $0.name != name }
    }

    /// The draft is this command with the task still to come or being typed: the bar shows. (Just
    /// "/delegate" is still a match in the command suggestions.)
    static func composing(_ draft: String) -> Bool {
        task(sending: draft) != nil && draft != name
    }

    /// The draft for "Start Agent…": the command in front of what's already typed.
    static func starting(from draft: String) -> String {
        task(sending: draft) == nil ? name + " " + draft : draft == name ? name + " " : draft
    }

    /// Last used, else a worker, else the first.
    static func preferred(_ templates: [String], last: String) -> String? {
        templates.first { $0 == last } ?? templates.first { $0.contains("worker") } ?? templates.first
    }

    /// Why it didn't start; when the line dropped before the answer, that it may have.
    static func failure(_ error: Error) -> String {
        switch error {
        case HerdrError.connectionClosed, HerdrError.invalidResponse:
            "No answer from herdr-core: it may have started. Check the Agents list before starting it again."
        default: error.localizedDescription
        }
    }

    /// The task in a message being sent that is this command ("/delegate fix the tests", or just
    /// "/delegate": empty); nil for anything else. It must never reach the agent as text.
    static func task(sending text: String) -> String? {
        guard text.hasPrefix(name) else { return nil }
        let rest = text.dropFirst(name.count)
        guard rest.first.map(\.isWhitespace) ?? true else { return nil }
        return rest.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `terminal.run` for a template: the template name and the task as argv, never a shell line.
    static func request(template: String, task: String, cwd: String?, name: String?, parent: String) -> RunRequest {
        // `machine/t7`: start it on that machine, under that terminal (just `t7` there).
        let slash = parent.lastIndex(of: "/")
        let id = slash.map { String(parent[parent.index(after: $0)...]) } ?? parent
        // Said in the task: the core doesn't tell the worker whom to report to.
        var request = RunRequest(argv: [template, "Parent: \(id). \(task)"], cwd: cwd, name: name)
        if let slash { request.on = String(parent[..<slash]) }
        request.parent = parent
        return request
    }

    /// What starting it came to, from `first_message` (nil: the core didn't say).
    enum Outcome: Equatable {
        case started(name: String, address: String)
        case undelivered(address: String, reason: String)
        /// The core said nothing about the task: started, but not known to have arrived.
        case unconfirmed(name: String, address: String)

        init(_ terminal: Terminal, template: String) {
            guard let first = terminal.firstMessage else {
                self = .unconfirmed(name: terminal.name ?? template, address: terminal.address)
                return
            }
            if !first.sent {
                self = .undelivered(address: terminal.address, reason: first.reason ?? "unknown")
            } else {
                self = .started(name: terminal.name ?? template, address: terminal.address)
            }
        }

        var text: String {
            switch self {
            case let .started(name, address): "Started \(name) · \(address)"
            case let .undelivered(_, reason): "Started, but the task wasn't delivered: \(reason)"
            case let .unconfirmed(name, address): "Started \(name) · \(address), couldn't confirm the task arrived"
            }
        }

        var address: String {
            switch self {
            case let .started(_, address), let .undelivered(address, _), let .unconfirmed(_, address): address
            }
        }
    }
}

/// What the bar shows, and the one start under way.
@Observable @MainActor
final class DelegateModel {
    enum Phase: Equatable {
        case idle
        case starting(String)
        /// `task`: kept to copy when it isn't known to have arrived.
        case ended(DelegateCommand.Outcome, task: String)
        case failed(String)
    }

    private(set) var templates: [TemplateInfo]?
    private(set) var phase: Phase = .idle
    var template: String?

    func load(_ session: HostSession, last: String) async {
        guard templates?.isEmpty ?? true else { return }
        guard let found = try? await session.listTemplates() else {
            if case .starting = phase {} else { phase = .failed("Couldn't ask this machine for its agents. Try again once it's connected.") }
            return
        }
        let usable = found.filter { $0.error == nil }
        if template == nil { template = DelegateCommand.preferred(usable.map(\.name), last: last) }
        // The one it would start comes first, so it's in view.
        templates = usable.filter { $0.name == template } + usable.filter { $0.name != template }
    }

    /// Starts it once: never resent, even when the core says the task didn't go in. False: it didn't
    /// start (or may not have), so the task goes back into the reply field.
    func start(task: String, session: HostSession, parent: Terminal, last: String) async -> Bool {
        if case .starting = phase { return false }
        phase = .starting(template ?? "agent")
        await load(session, last: last)
        guard let template else {
            phase = .failed(templates == nil ? "Couldn't ask this machine for its agents. Try again once it's connected."
                                             : "This machine has no agents set up yet.")
            return false
        }
        phase = .starting(template)
        do {
            let started = try await session.run(DelegateCommand.request(
                template: template, task: task, cwd: parent.foreground?.cwd ?? parent.cwd, name: nil, parent: parent.address))
            let outcome = DelegateCommand.Outcome(started, template: template)
            phase = .ended(outcome, task: task)
            // It shows under the chat as a helper from here on; only a problem stays.
            if case .started = outcome {
                Task {
                    try? await Task.sleep(for: .seconds(8))
                    if phase == .ended(outcome, task: task) { phase = .idle }
                }
            }
            return true
        } catch {
            phase = .failed(DelegateCommand.failure(error))
            return false
        }
    }

    func dismiss() { phase = .idle }

    private(set) var seeding = false

    /// Adds the starter templates (see `StarterTemplates`) and picks from them.
    func seed(_ session: HostSession, last: String) async {
        guard !seeding else { return }
        seeding = true
        defer { seeding = false }
        do {
            _ = try await StarterTemplates.seed(session)
            phase = .idle
            await load(session, last: last)
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }
}

/// Above the reply bar: which agent `/delegate` starts, then how starting it went.
struct DelegateBar: View {
    let model: DelegateModel
    let composing: Bool
    let session: HostSession
    let palette: ChatPalette
    @AppStorage("delegate.template") private var last = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch model.phase {
            case .starting(let name):
                status { ProgressView().controlSize(.small) } text: { Text("Starting \(name)…") }
            case .ended(let outcome, let task):
                status {
                    if case .started = outcome { Image(systemName: "checkmark.circle.fill") }
                    else { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                } text: { Text(outcome.text) } trailing: {
                    if case .started = outcome {} else {
                        Button("Copy Task") { copy(task) }
                            .fontWeight(.semibold)
                            .frame(minHeight: 36)
                    }
                    Button("Open") {
                        model.dismiss()
                        NotificationCenter.default.post(name: RestartCommand.openTerminal, object: nil,
                                                        userInfo: ["host": session.host.id, "address": outcome.address])
                    }
                    .fontWeight(.semibold)
                    .frame(minWidth: 44, minHeight: 36)
                    dismissButton
                }
                .accessibilityIdentifier("delegate-result")
            case .failed(let reason):
                status { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red) } text: {
                    Text(reason)
                } trailing: { dismissButton }
            case .idle:
                EmptyView()
            }
            // Also under an earlier result: Send would start the chosen one, so it shows.
            if composing, !starting { choices }
        }
        .task(id: composing) { if composing { await model.load(session, last: last) } }
    }

    private var starting: Bool {
        if case .starting = model.phase { true } else { false }
    }

    private func copy(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    @ViewBuilder private var choices: some View {
        if let templates = model.templates {
            if templates.isEmpty {
                status { Image(systemName: "person.2.fill") } text: {
                    Text("No agents set up on this machine yet.")
                } trailing: {
                    if model.seeding {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Add Starters") { Task { await model.seed(session, last: last) } }
                            .fontWeight(.semibold)
                            .foregroundStyle(palette.accent)
                            .frame(minHeight: 44)
                            .accessibilityHint("Adds templates for the agents installed there")
                            .accessibilityIdentifier("delegate-add-starters")
                    }
                }
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(templates) { chip($0) }
                    }
                    .padding(.horizontal, 12)
                }
                .scrollIndicators(.hidden)
                .padding(.bottom, 6)
                if let about = templates.first(where: { $0.name == model.template })?.description, !about.isEmpty {
                    Text(about)
                        .font(.caption)
                        .foregroundStyle(palette.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 6)
                }
            }
        } else {
            status { ProgressView().controlSize(.small) } text: { Text("Loading agents…") }
        }
    }

    private func chip(_ info: TemplateInfo) -> some View {
        let chosen = info.name == model.template
        return Button {
            model.template = info.name
            last = info.name
        } label: {
            Text(info.name)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(chosen ? palette.onAccent : palette.text)
                .padding(.horizontal, 14)
                .frame(minHeight: 36)
                .background(chosen ? palette.accent : palette.bubble, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .accessibilityHint(info.description)
        .accessibilityIdentifier("delegate-template-" + info.name)
    }

    private var dismissButton: some View {
        Button("Dismiss", systemImage: "xmark") { model.dismiss() }
            .labelStyle(.iconOnly)
            .frame(width: 36, height: 36)
            .contentShape(Rectangle())
    }

    private func status(@ViewBuilder icon: () -> some View, @ViewBuilder text: () -> some View,
                        @ViewBuilder trailing: () -> some View = { EmptyView() }) -> some View {
        HStack(spacing: 8) {
            icon()
            text().lineLimit(3)
            Spacer(minLength: 4)
            trailing()
        }
        .font(.footnote)
        .buttonStyle(.plain)
        .foregroundStyle(palette.secondary)
        .frame(minHeight: 36)
        .padding(.horizontal, 16)
        .padding(.bottom, 4)
    }
}
