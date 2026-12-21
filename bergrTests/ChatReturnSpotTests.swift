import CoreGraphics
import Testing
@testable import bergr

@MainActor
struct ChatReturnSpotTests {
    private func spot(_ last: String?) -> ChatReturnSpot.Spot {
        .init(top: 300, lastItem: last, rowLimit: 40)
    }

    @Test func returnsToTheSpotWhenNothingNewArrived() throws {
        let key = "k-\(#line)"
        ChatReturnSpot.leave(key, away: true, spot: spot("m9"))
        let found = try #require(ChatReturnSpot.reopen(key))
        #expect(ChatReturnSpot.decide(found, lastItem: "m9") == .restore)
        // Before the conversation is read it has no items yet: wait for them.
        #expect(ChatReturnSpot.decide(found, lastItem: nil) == .wait)
    }

    @Test func reopenedSpotIsTheRestingTopBeforeAnyScroll() {
        #expect(ChatReturnSpot.restingTop(opening: spot("m9"), current: 0) == 300)
        #expect(ChatReturnSpot.restingTop(opening: nil, current: 12) == 12)
    }

    @Test func opensAtTheLatestAfterSomethingNew() {
        let key = "k-\(#line)"
        ChatReturnSpot.leave(key, away: true, spot: spot("m9"))
        #expect(ChatReturnSpot.decide(spot("m9"), lastItem: "m10") == .latest)
        ChatReturnSpot.forget(key)
        #expect(ChatReturnSpot.reopen(key) == nil)
    }

    @Test func leftAtTheLatestForgetsTheSpot() {
        let key = "k-\(#line)"
        ChatReturnSpot.leave(key, away: true, spot: spot("m9"))
        ChatReturnSpot.leave(key, away: false, spot: spot("m9"))
        #expect(ChatReturnSpot.reopen(key) == nil)
    }

}
