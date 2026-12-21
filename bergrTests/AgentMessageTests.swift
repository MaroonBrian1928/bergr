import Foundation
import HerdrKit
import Testing
@testable import bergr

@MainActor
struct AgentMessageTests {
    private func terminal(_ address: String, parent: String? = nil, state: String = "live", status: String? = nil, kind: String? = nil) throws -> Terminal {
        var json: [String: Any] = ["address": address, "argv": ["sh"], "cwd": "/", "state": state, "labels": [:],
                                   "cols": 80, "rows": 24, "created_ms": 0, "name": "helper " + address]
        if let parent { json["parent"] = parent }
        if let status { json["status"] = ["state": status, "kind": kind as Any] }
        return try JSONDecoder().decode(Terminal.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test func userMsgWithEnvelope() throws {
        let m = try #require(AgentMessage(event: ["text": "Do it", "hc": ["kind": "report", "from": "t7", "name": "review"]]))
        #expect(m.kind == .report && m.claimed == "from t7 review" && m.heading == "Report")
        #expect(AgentMessage(event: ["text": "plain"]) == nil)
        #expect(AgentMessage(event: ["text": "x", "hc": ["kind": "weird"]])?.kind == .message)
    }

    @Test func labelsAreSanitized() {
        let m = AgentMessage(kind: .report, from: "T7;rm", name: "re\u{202E}view\u{0007}", text: "x")
        #expect(m.from == "" && m.name == "review")
        #expect(AgentMessage(kind: .report, from: "box/t7", name: "", text: "x").from == "box/t7")
    }

    @Test func feedTurnsEnvelopesIntoRows() {
        let feed = ChatFeed()
        feed.loadEvents([["t": "msg", "id": "a1", "role": "user", "text": "Do it", "hc": ["kind": "task", "from": "t1"]],
                         ["t": "msg", "id": "a2", "role": "user", "text": "mine"]])
        guard case .agentMessage(let m) = feed.items.first?.kind else { Issue.record("not an agent message"); return }
        #expect(m.from == "t1")
        #expect(feed.items.filter { if case .user = $0.kind { return true }; return false }.count == 1)
    }

    @Test func resolvesInOwnScopeOnly() throws {
        let ts = try [terminal("t7"), terminal("vps/t7"), terminal("t8", state: "exited")]
        #expect(AgentMessage.resolve("t7", ownAddress: "t3", in: ts) == "t7")
        #expect(AgentMessage.resolve("t7", ownAddress: "vps/t3", in: ts) == "vps/t7")
        #expect(AgentMessage.resolve("t8", ownAddress: "t3", in: ts) == nil)
        #expect(AgentMessage.resolve("t9", ownAddress: "t3", in: ts) == nil)
    }

    @Test func blockedChildrenAreDirectLiveAndOrdered() throws {
        let ts = try [terminal("t12", parent: "t1", status: "blocked", kind: "question"),
                      terminal("t9", parent: "t1", status: "blocked", kind: "permission"),
                      terminal("t5", parent: "t1", status: "working"),
                      terminal("t6", parent: "t9", status: "blocked"),
                      terminal("t4", parent: "t1", state: "exited", status: "blocked")]
        let e = BlockedChildBar.entries(in: ts, parent: "t1")
        #expect(e.map(\.address) == ["t9", "t12"])
        #expect(e.map(\.reason) == ["needs permission", "has a question"])
        #expect(BlockedChildBar.reason("odd") == "needs attention")
    }
}
