import Foundation
import HerdrKit
import Testing
@testable import bergr

@MainActor
struct AgentReportGroupTests {
    private func report(_ id: String, from: String = "t7", name: String = "review") -> [String: Any] {
        ["t": "msg", "id": id, "role": "user", "text": "report " + id, "hc": ["kind": "report", "from": from, "name": name]]
    }
    private func reply(_ id: String, _ text: String) -> [String: Any] { ["t": "msg", "id": id, "role": "assistant", "text": text] }

    @Test func groupsAcrossShortRepliesOnly() {
        let feed = ChatFeed()
        feed.loadEvents([report("r1"), reply("a1", "Thanks."), report("r2"), report("r3"),
                         reply("a2", String(repeating: "long ", count: 60)), report("r4"),
                         ["t": "msg", "id": "u1", "role": "user", "text": "mine"], report("r5"), report("r6", from: "t8")])
        let g = AgentReportGroups.group(feed.items)
        #expect(g.earlier["r3"]?.map(\.text) == ["report r1", "report r2"])
        #expect(g.hidden == ["r1", "r2"])
        #expect(g.earlier["r4"] == nil && g.earlier["r5"] == nil && g.earlier["r6"] == nil)
        #expect(AgentReportGroups.header(g.earlier["r3"]![0], count: 3) == "review · t7 · 3 reports")
    }

    @Test func searchingGroupsNothing() {
        let feed = ChatFeed()
        feed.loadEvents([report("r1"), report("r2"), report("r3")])
        #expect(!AgentReportGroups.group(feed.items).hidden.isEmpty)
        let g = AgentReportGroups.group(feed.items, searching: true)
        #expect(g.hidden.isEmpty && g.earlier.isEmpty)
    }

    @Test func otherSenderOrKindBreaksAGroup() {
        let feed = ChatFeed()
        feed.loadEvents([report("r1"), report("r2", from: "t8"), report("r3", from: "t8", name: "other"),
                         ["t": "msg", "id": "n1", "role": "user", "text": "x", "hc": ["kind": "task", "from": "t8"]],
                         report("r4", from: "t8"), report("r5", from: "")])
        #expect(AgentReportGroups.group(feed.items).earlier.isEmpty)
    }

    @Test func liveStatusOnlyWhenItResolves() throws {
        func t(_ a: String, state: String = "live", status: String? = nil) throws -> Terminal {
            var json: [String: Any] = ["address": a, "argv": ["sh"], "cwd": "/", "state": state, "labels": [:],
                                       "cols": 80, "rows": 24, "created_ms": 0]
            if let status { json["status"] = ["state": status] }
            return try JSONDecoder().decode(Terminal.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let ts = try [t("t7", status: "working"), t("vps/t7", status: "blocked"), t("t8", state: "exited"), t("t9", status: "idle")]
        #expect(AgentReportGroups.liveStatus("t7", ownAddress: "t1", in: ts) == "working")
        #expect(AgentReportGroups.liveStatus("t7", ownAddress: "vps/t1", in: ts) == "blocked")
        #expect(AgentReportGroups.liveStatus("t8", ownAddress: "t1", in: ts) == "exited")
        #expect(AgentReportGroups.liveStatus("t9", ownAddress: "t1", in: ts) == nil)
        #expect(AgentReportGroups.liveStatus("t5", ownAddress: "t1", in: ts) == nil)
    }
}
