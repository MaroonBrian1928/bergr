import Foundation
import Testing
@testable import bergr

@MainActor
struct CoreUpdateBatchTests {
    func batch() -> CoreUpdateBatch {
        CoreUpdateBatch(version: "0.1.22", rows: ["a", "b", "c"].map { .init(id: UUID(), name: $0, from: "0.1.20") })
    }

    @Test func titlesFollowTheSelection() {
        var b = batch()
        #expect(b.actionTitle == "Update All")
        b.setSelected(b.rows[0].id, false)
        #expect(b.actionTitle == "Update 2 Machines")
        b.setSelected(b.rows[1].id, false)
        #expect(b.actionTitle == "Update 1 Machine")
        #expect(b.title == "Update herdr-core on 3 machines")
    }

    @Test func startsOnlySelectedOnceAndReportsEach() {
        var b = batch()
        b.setSelected(b.rows[2].id, false)
        let ids = b.start()
        #expect(ids == [b.rows[0].id, b.rows[1].id])
        #expect(b.start().isEmpty)
        b.setSelected(b.rows[2].id, true)
        #expect(!b.rows[2].selected)
        #expect(!b.finished)
        b.setState(ids[0], .done)
        b.setState(ids[1], .failed("download failed"))
        #expect(b.finished)
        #expect(b.summary == "1 updated, 1 failed.")
        b.setState(ids[1], .done)
        #expect(b.summary == "All 2 machines are up to date.")
    }

    @Test func dismissingReplacesTheMachinesOlderDismissal() {
        let host = UUID(), other = UUID()
        var d = CoreUpdates.dismissing(other, "0.1.21", in: "")
        d = CoreUpdates.dismissing(host, "0.1.21", in: d)
        d = CoreUpdates.dismissing(host, "0.1.22", in: d)
        #expect(d.contains(CoreUpdates.dismissKey(host, "0.1.22")))
        #expect(!d.contains(CoreUpdates.dismissKey(host, "0.1.21")))
        #expect(d.contains(CoreUpdates.dismissKey(other, "0.1.21")))
    }
}
