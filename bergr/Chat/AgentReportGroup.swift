import HerdrKit
import SwiftUI

/// Reports (hc kind report) in a parent's chat from one claimed sender, read together: consecutive
/// ones, or ones separated only by the parent's own short replies, fold into one group shown at the
/// latest report. Only rows present count; nothing is inferred about the sender's work.
enum AgentReportGroups {
    /// A reply of the parent's at most this long doesn't break a group.
    static let shortReply = 200

    struct Result: Equatable {
        /// The latest report's item id → the earlier reports of its group, oldest first.
        var earlier: [String: [AgentMessage]] = [:]
        /// Earlier reports, shown inside their group instead of on their own.
        var hidden: Set<String> = []
    }

    /// While searching nothing groups: every matching report shows on its own.
    static func group(_ items: [ChatFeed.Item], searching: Bool = false) -> Result {
        var result = Result()
        if searching { return result }
        var run: [(id: String, message: AgentMessage)] = []
        func close() {
            if run.count > 1, let last = run.last {
                result.earlier[last.id] = run.dropLast().map(\.message)
                result.hidden.formUnion(run.dropLast().map(\.id))
            }
            run = []
        }
        for item in items {
            switch item.kind {
            case .agentMessage(let m) where m.kind == .report && !m.from.isEmpty:
                if let first = run.first, first.message.from != m.from || first.message.name != m.name { close() }
                run.append((item.id, m))
            case .assistant where run.isEmpty:
                continue
            // utf8 first: counting a long reply's characters on every redraw is slow.
            case .assistant(let text, _) where text.utf8.count <= shortReply * 4 && text.count <= shortReply:
                continue
            default:
                close()
            }
        }
        close()
        return result
    }

    /// The sender's live status as herdr-core shows it now: working, blocked or exited; nil when
    /// its terminal doesn't resolve to exactly one, or it is in another state.
    static func liveStatus(_ from: String, ownAddress: String, in terminals: [Terminal]) -> String? {
        guard !from.isEmpty else { return nil }
        let scope = ownAddress.range(of: "/", options: .backwards).map { String(ownAddress[..<$0.upperBound]) } ?? ""
        let hits = terminals.filter { $0.address == scope + from }
        guard hits.count == 1 else { return nil }
        if !hits[0].isLive { return "exited" }
        let state = hits[0].status?.state
        return state == "working" || state == "blocked" ? state : nil
    }

    static func header(_ latest: AgentMessage, count: Int) -> String {
        ([latest.name, latest.from].filter { !$0.isEmpty } + ["\(count) reports"]).joined(separator: " · ")
    }
}

/// A group of reports from one sender: a header, the latest report, earlier ones on demand.
struct AgentReportGroupRow: View {
    let latest: AgentMessage
    let earlier: [AgentMessage]
    let status: String?
    let palette: ChatPalette
    let resolve: () -> (UUID, String)?
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "tray.full").imageScale(.small)
                Text(AgentReportGroups.header(latest, count: earlier.count + 1)).lineLimit(1)
                    .accessibilityIdentifier("agent-report-group")
                if let status {
                    Text(status).padding(.horizontal, 6).padding(.vertical, 1)
                        .background((status == "blocked" ? Color.orange : palette.secondary).opacity(0.18), in: Capsule())
                        .accessibilityIdentifier("agent-report-status")
                }
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(palette.secondary)
            if expanded {
                ForEach(Array(earlier.enumerated()), id: \.offset) { _, m in
                    AgentMessageRow(message: m, palette: palette, resolve: resolve)
                }
            }
            AgentMessageRow(message: latest, palette: palette, resolve: resolve)
            Button(expanded ? "Hide earlier reports" : "Show \(earlier.count) earlier") {
                withAnimation(.snappy) { expanded.toggle() }
            }
            .font(.footnote).buttonStyle(.plain).foregroundStyle(palette.secondary)
            .accessibilityIdentifier("agent-report-earlier")
        }
    }
}
