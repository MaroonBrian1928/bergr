import Foundation
import Testing
import HerdrKit
@testable import bergr

@MainActor
struct HelperMessageTests {
    private func agent(_ state: String?, address: String = "t7", live: Bool = true) throws -> Terminal {
        let status = state.map { #"{"state":"\#($0)","app":"claude-code"}"# } ?? "null"
        let json = #"{"address":"\#(address)","argv":["claude"],"cwd":"/tmp","state":"\#(live ? "live" : "finished")","labels":{},"cols":80,"rows":24,"created_ms":1,"screen":"exact","status":\#(status),"foreground":{"pid":1,"name":"claude","argv":["claude"],"cwd":"/tmp"}}"#
        return try JSONDecoder().decode(Terminal.self, from: Data(json.utf8))
    }

    @Test func onlyIdleLiveLocalAgentsAreTargets() throws {
        #expect(HelperMessageTarget.check(try agent("idle"), connected: true) == .ready(.idle))
        for state in ["done", "working", "blocked", "error", nil] as [String?] {
            #expect(HelperMessageTarget.check(try agent(state), connected: true).reason != nil)
        }
        #expect(HelperMessageTarget.check(try agent("idle"), connected: false).reason != nil)
        #expect(HelperMessageTarget.check(try agent("idle", address: "box/t7"), connected: true).reason != nil)
        #expect(HelperMessageTarget.check(try agent("idle", live: false), connected: true).reason != nil)
        #expect(HelperMessageTarget.check(nil, connected: true).reason != nil)
    }

    @Test func sentClearsDraftAndUsesGuard() async {
        var seen: [SendRequest] = []
        let model = HelperMessageModel { seen.append($0); return SendResult(turn: 1, status: "idle", started: true) }
        model.draft = "check the tests"
        #expect(model.canSend(.ready(.idle)))
        await model.send(to: "t7", target: .ready(.idle))
        #expect(model.phase == .sent)
        #expect(model.draft.isEmpty)
        #expect(seen == [SendRequest(terminal: "t7", text: "check the tests", if: .idle)])
    }

    @Test func disabledTargetSendsNothing() async {
        var calls = 0
        let model = HelperMessageModel { _ in calls += 1; return SendResult(turn: 1) }
        model.draft = "hi"
        #expect(!model.canSend(.unavailable("busy")))
        await model.send(to: "t7", target: .unavailable("busy"))
        #expect(calls == 0)
        #expect(model.phase == .composing)
    }

    @Test func refusalKeepsDraftWithReason() async {
        let model = HelperMessageModel { _ in
            throw HerdrError.rpc(code: -32000, message: "status_mismatch", kind: "status_mismatch", hint: nil)
        }
        model.draft = "hi"
        await model.send(to: "t7", target: .ready(.idle))
        #expect(model.phase == .refused("Its status changed before the message went in."))
        #expect(model.draft == "hi")
    }

    @Test func droppedLineIsUnknownAndNotRetried() async {
        var calls = 0
        let model = HelperMessageModel { _ in calls += 1; throw HerdrError.connectionClosed }
        model.draft = "hi"
        await model.send(to: "t7", target: .ready(.idle))
        guard case .unknown = model.phase else { Issue.record("expected unknown"); return }
        #expect(calls == 1)
        #expect(model.draft == "hi")
    }

    @Test func notConnectedIsRefused() async {
        let model = HelperMessageModel { _ in throw SessionError.connectionLost }
        model.draft = "hi"
        await model.send(to: "t7", target: .ready(.idle))
        #expect(model.phase == .refused("Not connected; nothing was sent."))
    }
}
