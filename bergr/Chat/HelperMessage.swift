import SwiftUI
import HerdrKit

/// Who a "Message helper" can go to, and with which guard: only a recognised, live agent
/// terminal on this connected machine whose status Bergr last saw as idle.
enum HelperMessageTarget: Equatable {
    case ready(SendGuard)
    case unavailable(String)

    static func check(_ terminal: Terminal?, connected: Bool) -> HelperMessageTarget {
        guard connected else { return .unavailable("Not connected to this machine.") }
        guard let terminal else { return .unavailable("It's gone.") }
        guard !terminal.address.contains("/") else { return .unavailable("It runs on another machine.") }
        guard terminal.isLive else { return .unavailable("It has ended.") }
        guard ChatAgent.detect(terminal) != nil else { return .unavailable("Not a recognised agent.") }
        switch terminal.status?.state {
        case "idle": return .ready(.idle)
        // herdr-core's \`if\` guard only takes idle or working (0.1.x), so a "done" status can't be
        // checked on the server; Bergr doesn't type unguarded.
        case "done": return .unavailable("It just finished. Wait until it's idle.")
        case "working": return .unavailable("It's working. Wait until it's idle.")
        case "blocked": return .unavailable("It's waiting for an answer.")
        case "error": return .unavailable("It reported an error.")
        default: return .unavailable("It doesn't report its status.")
        }
    }

    var reason: String? {
        if case .unavailable(let r) = self { r } else { nil }
    }
}

/// The composer's state: typing, sending, then sent / refused / unknown. No automatic retry,
/// never forced, and the draft stays unless it went in.
@MainActor @Observable
final class HelperMessageModel {
    enum Phase: Equatable {
        case composing
        case pending
        case sent
        /// herdr-core said no; nothing was typed.
        case refused(String)
        /// The answer never came: it may or may not have gone in.
        case unknown(String)
    }

    var draft = ""
    private(set) var phase: Phase = .composing
    private let deliver: (SendRequest) async throws -> SendResult

    init(deliver: @escaping (SendRequest) async throws -> SendResult) {
        self.deliver = deliver
    }

    func canSend(_ target: HelperMessageTarget) -> Bool {
        guard case .ready = target, phase != .pending else { return false }
        return !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func send(to address: String, target: HelperMessageTarget) async {
        guard canSend(target), case .ready(let guardStatus) = target else { return }
        phase = .pending
        do {
            _ = try await deliver(SendRequest(terminal: address, text: draft, if: guardStatus))
            draft = ""
            phase = .sent
        } catch let error as HerdrError {
            if case .rpc(_, let message, let kind, _) = error {
                phase = .refused(Self.reason(kind: kind, message: message))
            } else {
                phase = .unknown("The connection dropped before herdr-core answered. Check the terminal before sending again.")
            }
        } catch SessionError.connectionLost {
            phase = .refused("Not connected; nothing was sent.")
        } catch {
            phase = .unknown(error.localizedDescription)
        }
    }

    static func reason(kind: String?, message: String) -> String {
        switch kind {
        case "status_mismatch": "Its status changed before the message went in."
        case "blocked": "It's waiting for an answer."
        case "finished": "It has ended."
        case "not_found": "It's gone."
        case "machine_unknown": "Its machine isn't known here."
        default: message
        }
    }
}

/// A small composer for one helper agent: "To review · t7".
struct HelperMessageSheet: View {
    let session: HostSession
    let address: String
    let title: String
    @State private var model: HelperMessageModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    init(session: HostSession, helper: Terminal) {
        self.session = session
        self.address = helper.address
        self.title = helper.name.flatMap { $0.isEmpty ? nil : $0 } ?? AgentsOrdering.title(helper)
        _model = State(initialValue: HelperMessageModel { [session] in try await session.send($0) })
    }

    private var target: HelperMessageTarget {
        HelperMessageTarget.check(session.terminals.first { $0.address == address },
                                  connected: session.state == .connected)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                TextField("Message", text: $model.draft, axis: .vertical)
                    .lineLimit(3...8)
                    .focused($focused)
                    .padding(10)
                    .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .disabled(model.phase == .pending)
                    .accessibilityIdentifier("helper-message-field")
                status
                Spacer(minLength: 0)
            }
            .padding()
            .navigationTitle("To \(title) · \(address)")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") { Task { await model.send(to: address, target: target) } }
                        .disabled(!model.canSend(target))
                        .accessibilityIdentifier("helper-message-send")
                }
            }
        }
        .presentationDetents([.medium])
        .onAppear { focused = true }
    }

    @ViewBuilder private var status: some View {
        Group {
            switch model.phase {
            case .pending: Label("Sending…", systemImage: "clock")
            case .sent: Label("Sent.", systemImage: "checkmark.circle").foregroundStyle(.green)
            case .refused(let why): Label("Not sent: " + why, systemImage: "xmark.octagon").foregroundStyle(.red)
            case .unknown(let why): Label("Unknown: " + why, systemImage: "questionmark.circle").foregroundStyle(.orange)
            case .composing:
                if let why = target.reason { Label(why, systemImage: "hand.raised") }
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("helper-message-status")
    }
}

/// "Message" in a helper row's menu, and the sheet it opens.
struct HelperMessageMenu: ViewModifier {
    let session: HostSession?
    let helper: Terminal
    /// The Mac's table rows sit outside the screen's environment: they hold the sheet themselves.
    @State private var shown = false
    @Environment(\.openHelperMessage) private var openMessage

    func body(content: Content) -> some View {
        // Only agents take a message: a plain shell would run it as a command.
        if let session, !helper.address.contains("/"), ChatAgent.detect(helper) != nil {
            content
                .contextMenu {
                    Button("Message", systemImage: "bubble.left") {
                        if let openMessage { openMessage(HelperMessageRequest(session: session, helper: helper)) } else { shown = true }
                    }
                }
                .sheet(isPresented: $shown) { HelperMessageSheet(session: session, helper: helper) }
        } else {
            content
        }
    }
}
