import CoreGraphics

/// Where a chat was left when you had scrolled up from the latest message on purpose: opening it
/// again in the same app session returns there, as long as nothing new arrived since. Otherwise a
/// chat opens at the latest message. Kept in memory only (a new app session opens at the latest).
@MainActor
enum ChatReturnSpot {
    struct Spot: Equatable {
        /// The scroll offset from the top when scrolling stopped. The rows above it are the same
        /// ones (the same last item, as many drawn), so the same offset shows the same rows.
        var top: CGFloat
        /// The conversation's last item then: anything after it means something new arrived.
        var lastItem: String?
        /// Rows drawn then (earlier pages loaded), so the same content is there to return to.
        var rowLimit: Int
    }

    private static var spots: [String: Spot] = [:]

    /// Leaving the chat: remember the spot when scrolled away from the latest, else forget it.
    static func leave(_ key: String, away: Bool, spot: Spot) {
        spots[key] = away ? spot : nil
    }

    /// Opening the chat: the spot it was left at, if any (whether it still applies is `decide`'s
    /// call, once the conversation is read).
    static func reopen(_ key: String) -> Spot? { spots[key] }

    enum Decision: Equatable { case restore, latest, wait }

    /// While the chat opens: its items arrive after it shows. None yet: wait. The same last item:
    /// back to the spot. Another one: something new, so the latest.
    static func decide(_ spot: Spot, lastItem: String?) -> Decision {
        if lastItem == spot.lastItem { return .restore }
        return lastItem == nil ? .wait : .latest
    }

    /// Where the chat rests as it opens: the restored spot's offset (so leaving again before any
    /// scroll saves that, not zero), else what it had.
    static func restingTop(opening spot: Spot?, current: CGFloat) -> CGFloat { spot?.top ?? current }

    /// Something new arrived: the spot no longer applies.
    static func forget(_ key: String) { spots[key] = nil }
}
