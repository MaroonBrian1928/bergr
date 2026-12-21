import HerdrKit
import SwiftUI

/// A message herdr-core's `hc` pasted into the agent's input as one `<hc …>…</hc>` envelope.
/// The helper sends it as a user msg with an "hc" field (agent-feed.py `hc_message`): a task from
/// the agent that started this one, a report from a child, a note about a child, or a message it
/// couldn't classify. Not the person's words: a compact row, never a user bubble, never counted as
/// what the person asked. The sender is as claimed; nothing here acts on the message.
struct AgentMessage: Equatable, Sendable {
    enum Kind: String, Sendable { case task, report, note, message }
    let kind: Kind
    /// The claimed sender (task, report) or subject (note): a bare terminal id; empty when unknown.
    let from: String
    let name: String
    let text: String
    var state = ""
    var detail = ""
    var last = ""

    init(kind: Kind, from: String, name: String = "", text: String, state: String = "", detail: String = "", last: String = "") {
        self.kind = kind
        // Only core's id alphabet counts as an id (t1, t1p, t22).
        self.from = from.range(of: #"^[a-z0-9]{1,24}$"#, options: .regularExpression) != nil ? from : ""
        self.name = Self.clean(name); self.text = text
        self.state = Self.clean(state); self.detail = Self.clean(detail); self.last = last
    }

    /// From a user msg event carrying "hc"; nil for an ordinary message.
    init?(event: [String: Any]) {
        guard let hc = event["hc"] as? [String: Any], let text = event["text"] as? String else { return nil }
        self.init(kind: (hc["kind"] as? String).flatMap(Kind.init(rawValue:)) ?? .message,
                  from: hc["from"] as? String ?? "", name: hc["name"] as? String ?? "", text: text,
                  state: hc["state"] as? String ?? "", detail: hc["detail"] as? String ?? "",
                  last: hc["last"] as? String ?? "")
    }

    /// A label without control or bidi/format characters, one line, short.
    static func clean(_ s: String) -> String {
        let kept = s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format }
        return String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces).prefix(40).description
    }

    /// "from t7 review": the sender as the envelope claims it.
    var claimed: String {
        let who = [from, name].filter { !$0.isEmpty }.joined(separator: " ")
        return who.isEmpty ? "from another agent" : "from " + who
    }

    var heading: String {
        switch kind {
        case .task: "Task"
        case .report: "Report"
        case .message: "Agent message"
        case .note: [state, detail].filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    static func preview(_ text: String, lines: Int = 3) -> (text: String, more: Bool) {
        let all = text.split(separator: "\n", omittingEmptySubsequences: false)
        let head = all.prefix(lines).joined(separator: "\n")
        return (head, all.count > lines || head.count > 240)
    }

    /// The terminal `from` names, in the chat's own machine scope: a chat on "vps/t3" resolves
    /// "t7" as "vps/t7", a local one as "t7". Nil unless exactly one live terminal has that address.
    static func resolve(_ from: String, ownAddress: String, in terminals: [Terminal]) -> String? {
        guard !from.isEmpty else { return nil }
        let scope = ownAddress.range(of: "/", options: .backwards).map { String(ownAddress[..<$0.upperBound]) } ?? ""
        let address = scope + from
        let hits = terminals.filter { $0.address == address }
        return hits.count == 1 && hits[0].isLive ? address : nil
    }
}

struct AgentMessageRow: View {
    let message: AgentMessage
    let palette: ChatPalette
    /// Where `from` is now (host, address), or nil: asked again on each draw and tap.
    let resolve: () -> (UUID, String)?
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: message.kind == .note ? "bell" : "arrow.down.forward.circle").imageScale(.small)
                fromChip
                Text(message.kind == .note ? "· " + message.heading : "→ here · " + message.heading).lineLimit(1)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(palette.secondary)
            content
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(palette.secondary.opacity(0.3)))
        .accessibilityIdentifier("agent-msg-" + message.kind.rawValue)
    }

    @ViewBuilder private var fromChip: some View {
        let label = message.kind == .note ? [message.from, message.name].filter { !$0.isEmpty }.joined(separator: " ") : message.claimed
        if resolve() != nil {
            Button {
                // Navigation only, to where it is now.
                guard let (host, address) = resolve() else { return }
                NotificationCenter.default.post(name: RestartCommand.openTerminal, object: nil,
                                                userInfo: ["host": host, "address": address])
            } label: {
                Text(label).lineLimit(1).padding(.horizontal, 6).padding(.vertical, 2)
                    .background(palette.secondary.opacity(0.15), in: Capsule())
            }
            .buttonStyle(.plain)
        } else {
            Text(label).lineLimit(1)
        }
    }

    @ViewBuilder private var content: some View {
        let m = message
        if m.kind != .note {
            let p = AgentMessage.preview(m.text)
            Text(expanded ? m.text : p.text)
                .font(.callout).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if p.more { toggle(expanded ? "Show less" : "Show full message") }
        } else if !m.last.isEmpty {
            toggle(expanded ? "Hide last output" : "Last output")
            if expanded {
                Text(m.last).font(.caption.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func toggle(_ title: String) -> some View {
        Button(title) { withAnimation(.snappy) { expanded.toggle() } }
            .font(.footnote).buttonStyle(.plain).foregroundStyle(palette.secondary)
    }
}

/// Live direct children of this terminal waiting on a person, pinned above the composer until
/// they move on, whatever this agent is doing. No command text or paths.
struct BlockedChildBar: View {
    struct Entry: Equatable, Identifiable {
        let address: String
        let title: String
        let reason: String
        var id: String { address }
        var label: String { [title, address, reason].joined(separator: " · ") }
    }

    let entries: [Entry]
    /// False while the session reconnects: shown as stale, not tappable.
    let live: Bool
    let open: (String) -> Void
    let palette: ChatPalette

    static func reason(_ kind: String?) -> String {
        switch kind {
        case "permission": "needs permission"
        case "question": "has a question"
        case "auth": "needs sign-in"
        default: "needs attention"
        }
    }

    /// Exact-parent, live, blocked children in address order.
    static func entries(in terminals: [Terminal], parent: String) -> [Entry] {
        terminals.filter { $0.isLive && $0.parent == parent && $0.address != parent && $0.status?.state == "blocked" }
            .sorted { $0.address.localizedStandardCompare($1.address) == .orderedAscending }
            .map { Entry(address: $0.address, title: AgentMessage.clean($0.name ?? "Helper"), reason: reason($0.status?.kind)) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if entries.count > 1 {
                Text("\(entries.count) helpers need you").font(.caption.weight(.semibold)).foregroundStyle(palette.secondary)
            }
            ForEach(entries) { entry in
                Button { open(entry.address) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(live ? .orange : .secondary)
                        Text(entry.label).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(live ? "Review ›" : "Reconnecting…").fontWeight(.semibold)
                    }
                    .font(.footnote)
                    .foregroundStyle(palette.secondary)
                    .frame(minHeight: 26)
                    // Compact row, full-size tap target.
                    .contentShape(Rectangle().inset(by: -9))
                }
                .buttonStyle(.plain)
                .disabled(!live)
                .accessibilityIdentifier("blocked-child-" + entry.address)
            }
        }
        .padding(.horizontal, 12)
    }
}
