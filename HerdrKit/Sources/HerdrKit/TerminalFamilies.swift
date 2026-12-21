import Foundation

/// Terminals started by another terminal (herdr-core's `parent`), kept with that parent.
public enum TerminalFamilies {
    /// The terminals without a shown parent, in their order, and each shown parent's live
    /// children by the parent's address. A child whose parent isn't in `terminals` stays top level.
    public static func split(_ terminals: [Terminal]) -> (top: [Terminal], children: [String: [Terminal]]) {
        let shown = Set(terminals.map(\.address))
        var top: [Terminal] = []
        var children: [String: [Terminal]] = [:]
        for terminal in terminals {
            if let parent = terminal.parent, parent != terminal.address, shown.contains(parent) {
                if terminal.isLive { children[parent, default: []].append(terminal) }
            } else {
                top.append(terminal)
            }
        }
        return (top, children)
    }

    /// "1 helper running", "3 helpers running".
    public static func note(_ count: Int) -> String {
        count == 1 ? "1 helper running" : "\(count) helpers running"
    }
}
