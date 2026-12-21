import Foundation
import HerdrKit
import Testing
@testable import bergr

struct DelegateCommandTests {
    @Test func requestCarriesParentAndArgv() throws {
        let request = DelegateCommand.request(template: "codex-reviewer", task: "look; rm -rf x", cwd: "/src/app", name: nil, parent: "t3")
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as! [String: Any]
        #expect(json["argv"] as? [String] == ["codex-reviewer", "Parent: t3. look; rm -rf x"])
        #expect(json["parent"] as? String == "t3")
        #expect(json["line"] == nil)
        #expect(json["on"] == nil)
        #expect(json["cwd"] as? String == "/src/app")
    }

    @Test func remoteParentRunsOnItsMachine() {
        let request = DelegateCommand.request(template: "w", task: "x", cwd: nil, name: "n", parent: "box/t7")
        #expect(request.on == "box")
        #expect(request.parent == "box/t7")
        #expect(request.argv == ["w", "Parent: t7. x"])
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

    @Test func barShowsWhileTheTaskIsTyped() {
        #expect(DelegateCommand.composing("/delegate "))
        #expect(DelegateCommand.composing("/delegate the tests"))
        #expect(!DelegateCommand.composing("/delegate") && !DelegateCommand.composing("the tests"))
    }

    @Test func listedFirstAndOnce() {
        let theirs = [ChatFeed.Command(name: "/compact", description: ""), ChatFeed.Command(name: "/delegate", description: "theirs")]
        #expect(DelegateCommand.adding(to: theirs).map(\.name) == ["/delegate", "/compact"])
    }

    @Test func introducedOnceAfterTheThemes() {
        func shows(_ announced: Bool, _ machines: Bool, _ themes: Bool) -> Bool {
            DelegateAnnouncement.shouldShow(announced: announced, hasMachines: machines, themesPending: themes)
        }
        #expect(shows(false, true, false))
        #expect(!shows(true, true, false) && !shows(false, false, false) && !shows(false, true, true))
    }

    @Test func startAgentKeepsWhatIsTyped() {
        #expect(DelegateCommand.starting(from: "") == "/delegate ")
        #expect(DelegateCommand.starting(from: "fix it") == "/delegate fix it")
        #expect(DelegateCommand.starting(from: "/delegate fix it") == "/delegate fix it")
    }

    @Test func prefersTheLastUsedThenAWorker() {
        #expect(DelegateCommand.preferred(["a", "x-worker", "z"], last: "z") == "z")
        #expect(DelegateCommand.preferred(["a", "x-worker", "z"], last: "gone") == "x-worker")
        #expect(DelegateCommand.preferred([], last: "z") == nil)
    }

    @Test func sendingTheCommandGivesItsTask() {
        #expect(DelegateCommand.task(sending: "/delegate") == "")
        #expect(DelegateCommand.task(sending: "/delegate fix the tests\nthen report") == "fix the tests\nthen report")
        #expect(DelegateCommand.task(sending: "/delegates") == nil)
        #expect(DelegateCommand.task(sending: "please /delegate this") == nil)
    }

    @Test func aDroppedLineMayHaveStartedIt() {
        #expect(DelegateCommand.failure(HerdrError.connectionClosed).contains("may have started"))
        #expect(DelegateCommand.failure(HerdrError.rpc(code: 1, message: "no template", kind: nil, hint: nil)) == "no template")
    }
}
