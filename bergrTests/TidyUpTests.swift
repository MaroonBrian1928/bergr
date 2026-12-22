import Foundation
import HerdrKit
import Testing
@testable import bergr

struct TidyUpTests {
    private let chat = TidyUp.Chat(address: "t2", agent: "claude", id: "0030aaea-8a1b", folder: "/work/app", title: "", space: "sp1",
                                   codeMode: true, idleSince: 0)

    @Test func readsTheHelpersAnswer() throws {
        let row = #"{"address":"t2","agent":"claude","id":"abc","file":"/x","folder":"/work","title":"Fix it","space":"","codeMode":false,"idleSince":5}"#
        let answer = try TidyUp.parse("Welcome!\nbergr-tidy {\"close\":[\(row)],\"skipped\":[]}\n")
        #expect(answer.close?.first?.name == "Fix it" && answer.close?.first?.chatAgent == .claude)
        #expect(throws: TidyUp.Failure.oldHelper) { try TidyUp.parse("bergr-tidy-old\n") }
        #expect(throws: TidyUp.Failure.noHelper) { try TidyUp.parse("bergr-tidy-none") }
        #expect(throws: TidyUp.Failure.noAnswer) { try TidyUp.parse("motd") }
        #expect(throws: TidyUp.Failure.said("ValueError: hours")) { try TidyUp.parse(#"bergr-tidy {"error":"ValueError: hours"}"#) }
    }

    /// An older helper takes `--tidy` for "run the service": it must never get that far.
    @MainActor @Test func looksAtTheVersionFirst() {
        #expect(TidyUp.script.contains(">= 34:"))
        #expect(TidyUp.script.contains(#"r"^VERSION = (\d+)""#))
        #expect(PushRegistration.bundledVersion.map { $0 >= TidyUp.helperVersion } == true)
    }

    @Test func reopensWhereItWas() {
        let request = ClosedChats.request(chat, argv: ["/bin/claude", "--resume", chat.id], path: "/bin", windows: false)
        #expect(request.cwd == "/work/app")
        #expect(request.labels?[HerdrAppLayout.spaceLabel] == "sp1")
        #expect(request.labels?[NewSession.trustLabel] == "/work/app")
        #expect(request.argv?.suffix(4) == ["CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1", "/bin/claude", "--resume", chat.id])
        #expect(chat.name == "Claude Code" || chat.name == "Claude")
    }

    @Test func ages() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(TidyUpSheet.age(1_000_000 - 3600, now: now) == "1 hour")
        #expect(TidyUpSheet.age(1_000_000 - 80 * 3600, now: now) == "3 days")
        #expect(TidyUpSheet.ago(1_000_000 - 5, now: now) == "just now")
    }
}
