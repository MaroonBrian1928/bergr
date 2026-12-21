import Foundation
import Testing
@testable import HerdrKit

@Suite struct SendTests {
    @Test func encodesGuardAsIfAndNeverForce() throws {
        let json = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(SendRequest(terminal: "t7", text: "hi", if: .idle))) as! [String: Any]
        #expect(json["terminal"] as? String == "t7")
        #expect(json["text"] as? String == "hi")
        #expect(json["if"] as? String == "idle")
        #expect(json["force"] == nil)
        let bare = try JSONSerialization.jsonObject(
            with: JSONEncoder().encode(SendRequest(terminal: "t7", text: "hi", if: nil))) as! [String: Any]
        #expect(bare["if"] == nil)
    }

    @Test(.timeLimit(.minutes(1))) func sendDecodesResultAndRefusal() async throws {
        let core = FakeCore()
        let calls = Calls()
        core.respond = { core, id, method in
            #expect(method == "terminal.send")
            if calls.next() == 0 {
                core.reply(id, #"{"turn":4,"status":"idle","started":true}"#)
            } else {
                core.emit(Frame(channel: 0, kind: .data, payload: Data(#"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32000,"message":"status_mismatch","data":{"kind":"status_mismatch"}}}"#.utf8)).encoded())
            }
        }
        let client = try await HerdrClient.connect(over: core)
        let result = try await client.send(SendRequest(terminal: "t7", text: "go", if: .idle))
        #expect(result == SendResult(turn: 4, status: "idle", started: true))
        let sent = try #require(core.sentFrames.last.flatMap {
            try JSONSerialization.jsonObject(with: $0.payload) as? [String: Any] })
        let params = try #require(sent["params"] as? [String: Any])
        #expect(params["if"] as? String == "idle")
        await #expect {
            _ = try await client.send(SendRequest(terminal: "t7", text: "go", if: .idle))
        } throws: { error in
            if case HerdrError.rpc(_, _, let kind, _) = error { return kind == "status_mismatch" }
            return false
        }
    }
}

private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int { lock.withLock { defer { n += 1 }; return n } }
}
