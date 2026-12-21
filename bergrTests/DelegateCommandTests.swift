import Foundation
import HerdrKit
import Testing
@testable import bergr

struct DelegateCommandTests {
    @Test func requestCarriesParentAndArgv() throws {
        let request = DelegateCommand.request(template: "codex-reviewer", task: "look; rm -rf x", cwd: "/src/app", name: nil, parent: "t3")
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as! [String: Any]
        #expect(json["argv"] as? [String] == ["codex-reviewer", "look; rm -rf x"])
        #expect(json["parent"] as? String == "t3")
        #expect(json["line"] == nil)
        #expect(json["on"] == nil)
        #expect(json["cwd"] as? String == "/src/app")
    }

    @Test func remoteParentRunsOnItsMachine() {
        let request = DelegateCommand.request(template: "w", task: "x", cwd: nil, name: "n", parent: "box/t7")
        #expect(request.on == "box")
        #expect(request.parent == "box/t7")
    }

    private func terminal(_ firstMessage: String?) throws -> Terminal {
        let extra = firstMessage.map { ",\"first_message\":\($0)" } ?? ""
        return try JSONDecoder().decode(Terminal.self, from: Data("{\"address\":\"t26\"\(extra)}".utf8))
    }

    @Test func firstMessageSent() throws {
        let t = try terminal(#"{"sent":true,"turn":2}"#)
        #expect(t.firstMessage == FirstMessage(sent: true))
        #expect(DelegateCommand.Outcome(t, template: "codex-reviewer").text == "Started codex-reviewer · t26")
    }

    @Test func firstMessageNotSent() throws {
        let t = try terminal(#"{"sent":false,"reason":"trust dialog"}"#)
        #expect(DelegateCommand.Outcome(t, template: "w") == .undelivered(address: "t26", reason: "trust dialog"))
    }

    @Test func firstMessageMissing() throws {
        let t = try terminal(nil)
        #expect(t.firstMessage == nil)
        let outcome = DelegateCommand.Outcome(t, template: "w")
        #expect(outcome == .unconfirmed(name: "w", address: "t26"))
        #expect(outcome.text == "Started w · t26, couldn't confirm the task arrived")
    }

    @Test func trigger() {
        #expect(DelegateCommand.triggered("/delegate "))
        #expect(!DelegateCommand.triggered("/delegate the tests"))
    }
}
