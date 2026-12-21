import HerdrKit
import SwiftUI

/// One agent (or plain shell) terminal in the all-machines list.
struct AgentRow: View {
    let host: Host
    let terminal: Terminal
    /// Sub-agents its agent is running now (known while its chat is being followed).
    var subagents = 0
    /// Background shells it left running.
    var shells = 0
    /// What it's doing now, in the on-device model's words (while it works).
    var doing: String?
    /// The machine it runs on, shown when the list isn't grouped by machine.
    var machine: String?
    /// A reply that wasn't delivered is waiting in its draft.
    var unsent = false
    /// The git branch of its folder, when that is a repo.
    var branch: Worktrees.BranchInfo?
    @Environment(\.dynamicTypeSize) private var typeSize
    /// At the largest text sizes a title wraps instead of being cut to a few letters.
    private var lines: Int { typeSize.isAccessibilitySize ? 3 : 1 }
    /// A question that needs answering (or an error) gets room to be read whole.
    static func titleLines(_ state: AgentState?, accessibilitySize: Bool) -> Int? {
        if accessibilitySize { return state == .needsYou || state == .error ? nil : 3 }
        return state == .needsYou || state == .error ? 2 : 1
    }

    private var kind: AgentKind { AgentKind.of(terminal) }
    private var state: AgentState? { terminal.agentState }
    /// Only ended terminals step back: a live shell reads at full strength, not as if disabled.
    private var dimmed: Bool { Self.dims(terminal) }
    static func dims(_ terminal: Terminal) -> Bool { !terminal.isLive }

    var body: some View {
        #if os(macOS)
        macRow
        #else
        HStack(spacing: 10) {
            AgentLogo(kind: kind, size: 20)
            VStack(alignment: .leading, spacing: 2) {
                // What needs you reads first: weight, not color, carries the urgency.
                Text(AgentsOrdering.title(terminal))
                    .fontWeight(state == .needsYou ? .semibold : .regular)
                    .lineLimit(Self.titleLines(state, accessibilitySize: typeSize.isAccessibilitySize))
                if machine != nil || AgentsOrdering.info(terminal) != nil {
                    HStack(spacing: 6) {
                        if let machine {
                            Text(machine)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(.quaternary, in: Capsule())
                        }
                        if let info = AgentsOrdering.info(terminal) {
                            Text(info).font(.footnote).foregroundStyle(.secondary).lineLimit(lines)
                        }
                    }
                }
                if let doing {
                    Text(doing)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(lines + 1)
                        .contentTransition(.opacity)
                        .animation(.easeOut(duration: 0.25), value: doing)
                }
                if let branch {
                    // Not a Label: in a List, Label pads its icon to a wide column, which pushed it under
                    // the machine pill and the branch name far right of the text column.
                    HStack(spacing: 4) {
                        Image(systemName: branch.isLinkedWorktree ? "square.on.square" : "arrow.triangle.branch")
                            .imageScale(.small)
                        Text(Worktrees.rowText(branch))
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel((branch.isLinkedWorktree ? "Worktree " : "Branch ") + Worktrees.rowText(branch))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if unsent {
                    Label("Unsent reply", systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if subagents > 0 {
                    Label("\(subagents) sub-agent\(subagents == 1 ? "" : "s") running", systemImage: "person.2.badge.gearshape")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if shells > 0 {
                    Label("\(shells) in background", systemImage: "terminal")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if let since = terminal.statusSince {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    let age = Terminal.shortAge(since, now: context.date)
                    Text(age == "now" ? "<1m" : age)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            if let state {
                // A new state arrives in place: the old mark gives way to the new one.
                StatusMark(state: state)
                    .id(state)
                    .transition(.opacity.combined(with: .scale(scale: 0.6)))
            }
        }
        .frame(minHeight: 44)
        .opacity(dimmed ? 0.6 : 1)
        .animation(.smooth(duration: 0.3), value: state)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(host.rowID(terminal.address))
        #endif
    }

    #if os(macOS)
    private var macRow: some View {
        HStack(spacing: 8) {
            AgentLogo(kind: kind, size: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(AgentsOrdering.title(terminal))
                    .font(.body.weight(state == .needsYou ? .semibold : .regular))
                    .lineLimit(1)
                Text([machine, AgentsOrdering.info(terminal), branch.map(Worktrees.rowText),
                      subagents > 0 ? "\(subagents) sub-agents running" : nil,
                      shells > 0 ? "\(shells) in background" : nil, doing,
                      unsent ? "Unsent reply" : nil]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if let state { StatusMark(state: state) }
        }
        .frame(height: 34)
        .opacity(dimmed ? 0.6 : 1)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(host.rowID(terminal.address))
    }
    #endif
}

/// Spinning ring = working, green dot = done (unread), hollow ring = idle, hand = blocked.
struct StatusMark: View {
    let state: AgentState
    @State private var spinning = false

    private var ring: some View {
        Circle().trim(from: 0.12, to: 1)
            .stroke(Color.blue, style: StrokeStyle(lineWidth: 2, lineCap: .round))
            .frame(width: 12, height: 12)
            .rotationEffect(.degrees(spinning ? 360 : 0))
            .animation(.linear(duration: 1).repeatForever(autoreverses: false), value: spinning)
            .onAppear { spinning = true }
    }

    var body: some View {
        Group {
            switch state {
            case .working:
                if LayerMotion.on {
                    // Turned by Core Animation, off the main thread (see `LayerMotion`).
                    SpinnerRing(color: .blue).frame(width: 12, height: 12)
                } else {
                    ring
                }
            case .done:
                Circle().fill(Color.green).frame(width: 10, height: 10)
            case .idle:
                Circle().stroke(Color.secondary, lineWidth: 1.5).frame(width: 10, height: 10)
            case .needsYou:
                Image(systemName: "hand.raised.fill").foregroundStyle(Color.needsYou)
            case .error:
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityLabel(state.title)
    }
}
