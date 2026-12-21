import Foundation
import Testing
@testable import bergr

/// Answers with a fixed reply and counts the calls.
private actor FakeWriter: OnDeviceTextWriting {
    private let reply: String?
    private(set) var calls = 0
    private(set) var lastPrompt: String?

    init(reply: String?) { self.reply = reply }

    func write(instructions: String, prompt: String, timeout: Duration) async -> String? {
        calls += 1
        lastPrompt = prompt
        return reply
    }
}

private let fiveLines = "a\nb\nc\nd\ne"
private let fourLines = "a\nb\nc\nd"

@MainActor
struct ToolOutputSummaryTests {
    @MainActor @Test func stepsGetOneLineAndPromptEchoesAreDropped() async {
        let summaries = ToolOutputSummaries(writer: FakeWriter(reply: "Fix the padding and rerun the tests."))
        await summaries.requestSteps(id: "s", titles: ["Read a.swift", "Read b.swift", "Ran just test"])
        #expect(summaries.summary(for: "s") == "Fix the padding and rerun the tests")
        let echo = ToolOutputSummaries(writer: FakeWriter(reply: "counts: 689, what failed: none, names that matter: bergr"))
        await echo.request(id: "t", finished: true, name: "Bash", command: "just test", output: "a\nb\nc\nd\ne\nf")
        #expect(echo.summary(for: "t") == nil)
    }

    @Test func longOutputOfAFinishedToolGetsOneLine() async {
        let writer = FakeWriter(reply: "Ran 214 tests, 2 failed: test_auth_redirect, test_logout")
        let summaries = ToolOutputSummaries(writer: writer)
        await summaries.request(id: "t1", finished: true, name: "Bash", command: "swift test", output: fiveLines)
        #expect(summaries.summary(for: "t1") == "Ran 214 tests, 2 failed: test_auth_redirect, test_logout")
        #expect(await writer.calls == 1)
    }

    @Test func fourLinesOrFewerGetNoSummaryAndNoCall() async {
        let writer = FakeWriter(reply: "should not be used")
        let summaries = ToolOutputSummaries(writer: writer)
        await summaries.request(id: "t1", finished: true, name: "Bash", command: "ls", output: fourLines)
        #expect(summaries.summary(for: "t1") == nil)
        #expect(await writer.calls == 0)
        #expect(!ToolOutputSummaries.isLong(fourLines))
        #expect(ToolOutputSummaries.isLong(fiveLines))
    }

    @Test func trailingNewlinesDontCountAsLines() {
        #expect(!ToolOutputSummaries.isLong(fourLines + "\n\n\n"))
    }

    @Test func runningToolGetsNoSummary() async {
        let writer = FakeWriter(reply: "Ran something")
        let summaries = ToolOutputSummaries(writer: writer)
        await summaries.request(id: "t1", finished: false, name: "Bash", command: "swift test", output: fiveLines)
        #expect(summaries.summary(for: "t1") == nil)
        #expect(await writer.calls == 0)
    }

    @Test func eachToolIsAskedOnce() async {
        let writer = FakeWriter(reply: "Ran tests")
        let summaries = ToolOutputSummaries(writer: writer)
        await summaries.request(id: "t1", finished: true, name: "Bash", command: "swift test", output: fiveLines)
        await summaries.request(id: "t1", finished: true, name: "Bash", command: "swift test", output: fiveLines)
        #expect(await writer.calls == 1)
        #expect(summaries.summary(for: "t1") == "Ran tests")
    }

    @Test func nilFromTheModelLeavesTheRowAsItWas() async {
        let summaries = ToolOutputSummaries(writer: FakeWriter(reply: nil))
        await summaries.request(id: "t1", finished: true, name: "Bash", command: "swift test", output: fiveLines)
        #expect(summaries.summary(for: "t1") == nil)
    }

    @Test func summaryIsOneTrimmedLine() async {
        let writer = FakeWriter(reply: "\"Ran 3 tests, all passed\"\nsecond line that is dropped")
        let summaries = ToolOutputSummaries(writer: writer)
        await summaries.request(id: "t1", finished: true, name: "Bash", command: "swift test", output: fiveLines)
        #expect(summaries.summary(for: "t1") == "Ran 3 tests, all passed")
    }
}

@MainActor
struct ReplySuggestionTests {
    private func plan(_ status: ReplySuggestionStatus = .unfinished, evidence: String = "The export test still fails on UTC dates.",
                      choices: [String] = [], reply: String = "Fix UTC date handling") -> ReplySuggestionPlan {
        ReplySuggestionPlan(requestedWork: "Fix the export", status: status, evidence: evidence,
                            choices: choices, nextReply: reply)
    }

    private func encoded(_ plan: ReplySuggestionPlan) -> String {
        String(decoding: try! JSONEncoder().encode(plan), as: UTF8.self)
    }

    @Test func parsesTrimmedLinesAndCapsAtTwo() {
        #expect(ReplySuggestions.parse("- Run the tests\n\"Commit it\"\nExplain the change") == ["Run the tests", "Commit it"])
    }

    @Test func dropsLongLinesDuplicatesAndNoSuggestionSentinel() {
        let reply = """
        This suggestion is far too long to fit into a useful reply chip
        NONE
        Run the tests
        run the tests
        1. Commit it
        """
        #expect(ReplySuggestions.parse(reply) == ["Run the tests", "Commit it"])
        #expect(ReplySuggestions.parse("  \n \n").isEmpty)
    }

    @Test func completeWorkGetsOneNextStep() {
        let p = plan(.complete, evidence: "", reply: "Show me the export diff")
        #expect(ReplySuggestions.validated(p, text: "Fixed the export. All tests pass.", userRequest: "Fix the export")
            == ["Show me the export diff"])
    }

    @Test func completeWorkNeverSuggestsUnrequestedPublishing() {
        let p = plan(.complete, evidence: "", reply: "Commit and push the fix")
        #expect(ReplySuggestions.validated(p, text: "Fixed the export.", userRequest: "Fix the export").isEmpty)
        let deploy = plan(.complete, evidence: "", reply: "Deploy the dashboard")
        #expect(ReplySuggestions.validated(deploy, text: "The dashboard runs locally.", userRequest: "Build locally; do not deploy.").isEmpty)
    }

    @Test func rejectsInventedEvidence() {
        #expect(ReplySuggestions.validated(plan(), text: "Everything is done.", userRequest: "Fix the export").isEmpty)
    }

    @Test func acceptsSlightlyRewordedEvidenceAndChoices() {
        let p = plan(evidence: "The export test still fails for UTC dates", reply: "Fix UTC date handling")
        #expect(ReplySuggestions.validated(p, text: "Most pass, but the export test still fails on UTC dates.",
                                           userRequest: "Fix the export") == ["Fix UTC date handling"])
        let q = plan(.question, evidence: "Which database?", choices: ["Use SQLite", "Use Postgres"])
        #expect(ReplySuggestions.validated(q, text: "Should I use SQLite or Postgres?", userRequest: "Add storage")
            == ["Use SQLite", "Use Postgres"])
    }

    @Test func unfinishedWorkProducesOneActionNotTwoParaphrases() {
        let p = plan(evidence: "The beta build is still processing.", reply: "Check beta processing status\nConfirm beta processing status")
        #expect(ReplySuggestions.validated(p, text: p.evidence, userRequest: "Upload the beta") == ["Check beta processing status"])
    }

    @Test func offeredChoicesMustBeInTheActualQuestion() {
        let p = plan(.question, evidence: "SQLite or Postgres?", choices: ["SQLite", "MongoDB"])
        #expect(ReplySuggestions.validated(p, text: p.evidence, userRequest: "Add persistent storage") == ["SQLite"])
    }

    @Test func unrequestedPublishingAndCancellationAreRejected() {
        let p = plan(evidence: "The release notes still need updating and committing.", reply: "Update release notes and commit them")
        #expect(ReplySuggestions.validated(p, text: p.evidence, userRequest: "Update the release notes") == ["Update release notes"])
        let onlyCommit = plan(evidence: p.evidence, reply: "Commit the release notes")
        #expect(ReplySuggestions.validated(onlyCommit, text: onlyCommit.evidence, userRequest: "Update the release notes").isEmpty)
        let cancel = plan(evidence: "The beta is still processing.", reply: "Cancel the beta upload")
        #expect(ReplySuggestions.validated(cancel, text: cancel.evidence, userRequest: "Upload the beta").isEmpty)
    }

    @Test func explicitPermissionsAndNegativeConstraintsAreRespected() {
        let p = plan(evidence: "The changes have not been committed or pushed.", reply: "Commit and push the changes")
        #expect(ReplySuggestions.validated(p, text: p.evidence, userRequest: "Commit and push the changes") == [p.nextReply])
        #expect(ReplySuggestions.validated(p, text: p.evidence, userRequest: "Do not commit or push").isEmpty)
        #expect(ReplySuggestions.validated(p, text: p.evidence, userRequest: "Commit and push eventually. Do not commit or push yet.").isEmpty)
        let deployment = plan(evidence: "Deployment is pending.", reply: "Deploy the dashboard")
        #expect(ReplySuggestions.validated(deployment, text: deployment.evidence, userRequest: "Build locally. Don't deploy.").isEmpty)
    }

    @Test func writesChoicesForAFinishedMessageOnce() async {
        let p = plan(.question, evidence: "SQLite or Postgres?", choices: ["SQLite", "Postgres"])
        let writer = FakeWriter(reply: encoded(p))
        let suggestions = ReplySuggestions(writer: writer)
        for _ in 0..<2 {
            await suggestions.request(messageID: "m1", text: p.evidence, working: false, userRequest: "Add persistent storage")
        }
        #expect(suggestions.chips["m1"] == ["SQLite", "Postgres"])
        #expect(await writer.calls == 1)
    }

    @Test func malformedModelOutputDoesNotBecomeAChip() async {
        let suggestions = ReplySuggestions(writer: FakeWriter(reply: "Run notification tests\nTest notification delivery"))
        await suggestions.request(messageID: "bad", text: "The beta is still processing.", working: false)
        #expect(suggestions.chips["bad"] == nil)
    }

    @Test func promptKeepsLatestUserGoalSeparateFromProgressAndPreservesAgentEnding() async {
        let writer = FakeWriter(reply: nil)
        let suggestions = ReplySuggestions(writer: writer)
        await suggestions.request(messageID: "context", text: "Fixed the login loop.", working: false,
                                  context: String(repeating: "Agent: compiling\n", count: 300),
                                  userRequest: "Fix login; do not commit.")
        let prompt = await writer.lastPrompt
        #expect(prompt?.contains("USER'S LATEST REQUEST:\nFix login; do not commit.") == true)
        #expect(prompt?.contains("Fixed the login loop") == true)
        let long = String(repeating: "details ", count: 600) + "Which cache strategy do you prefer?"
        #expect(ReplySuggestions.prompt(text: long, context: "").contains("Which cache strategy do you prefer?"))
    }

    @Test func noChipsWhileTheAgentWorks() async {
        let writer = FakeWriter(reply: nil)
        let suggestions = ReplySuggestions(writer: writer)
        await suggestions.request(messageID: "m1", text: "Working on it", working: true)
        #expect(suggestions.chips["m1"] == nil)
        #expect(await writer.calls == 0)
    }

    @Test func nilFromTheModelGivesNoChips() async {
        let suggestions = ReplySuggestions(writer: FakeWriter(reply: nil))
        await suggestions.request(messageID: "m1", text: "All done.", working: false)
        #expect(suggestions.chips["m1"] == nil)
    }

    @Test func noAnswerFromTheModelIsAskedOnceMore() async {
        let writer = FakeWriter(reply: nil)
        let suggestions = ReplySuggestions(writer: writer)
        for _ in 0..<4 {
            await suggestions.request(messageID: "m1", text: "All done.", working: false)
        }
        #expect(await writer.calls == ReplySuggestions.maxAttempts)
    }
}

struct ToolRunTitleTests {
    private func step(_ name: String, _ summary: String, failed: Bool = false) -> ToolRun.Step {
        ToolRun.Step(id: UUID().uuidString, name: name, summary: summary, output: nil, failed: failed)
    }

    @Test func describedCommandsShowTheLatestDescription() {
        let steps = [step("Bash", "Read the test\nsed x"), step("Bash", "ls"), step("Bash", "Run all tests\njust test")]
        #expect(ToolRun.title(steps) == "Run all tests +2")
    }

    @Test func factsByConsequence() {
        let steps = [step("Read", "/a/x.swift"), step("Edit", "/a/ChatView.swift"), step("Bash", "just test"),
                     step("Bash", "ls"), step("Edit", "/a/ChatView.swift")]
        #expect(ToolRun.title(steps) == "Edited ChatView.swift · ran 2 commands · read 1 file")
        #expect(ToolRun.title([step("Read", "/a"), step("Grep", "x"), step("Read", "/b")]) == "Explored 3 files")
        #expect(ToolRun.failedNote(steps) == nil)
        #expect(ToolRun.failedNote([step("Bash", "x", failed: true), step("Bash", "y")]) == "1 failed")
    }

}

struct ToolSummaryStoreTests {
    @MainActor @Test func summariesSurviveARelaunch() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let first = ToolOutputSummaries(writer: FakeWriter(reply: "Fix padding and rerun tests"), store: url)
        await first.requestSteps(id: "s", titles: ["a", "b"])
        // The store is written about a second later, on the main actor: wait for it, not a fixed
        // time (a busy main actor during the full run made 1.5 s too short).
        for _ in 0..<100 where !((try? String(contentsOf: url, encoding: .utf8))?.contains("Fix padding") ?? false) {
            try await Task.sleep(for: .milliseconds(100))
        }
        let writer = FakeWriter(reply: "should not be asked")
        let second = ToolOutputSummaries(writer: writer, store: url)
        #expect(second.summary(for: "s") == "Fix padding and rerun tests")
        await second.requestSteps(id: "s", titles: ["a", "b"])
        #expect(await writer.calls == 0)
    }
}

struct ScheduledSendTests {
    private func window(_ percent: Double, _ resets: Double) -> ChatFeed.Usage.Window {
        ChatFeed.Usage.Window(percent: percent, resetsAt: Date(timeIntervalSince1970: resets))
    }

    @Test func onlyAFullWindowBlocks() {
        let now = Date(timeIntervalSince1970: 0)
        #expect(ScheduledSend.limitingReset(session: window(100, 10), weekly: window(40, 900), now: now) == Date(timeIntervalSince1970: 10))
        #expect(ScheduledSend.limitingReset(session: window(100, 10), weekly: window(100, 900), now: now) == Date(timeIntervalSince1970: 900))
        #expect(ScheduledSend.limitingReset(session: window(30, 10), weekly: window(80, 900), now: now) == nil)
    }
}

@MainActor struct StepGistTests {
    @Test func bareCommandsAndOneLineGists() {
        #expect(ToolOutputSummaries.bare("Ran /bin/zsh -lc 'rg -n x src'") == "rg -n x src")
        #expect(ToolOutputSummaries.bare("Ran docker ps") == "docker ps")
        #expect(ToolOutputSummaries.bare("Read the render test") == "Read the render test")
        #expect(ToolOutputSummaries.gist("Find image status\nFind creation time") == "Find image status")
        #expect(ToolOutputSummaries.gist("List container image status, inspect creation, check git hash, count string pattern")
                == "List container image status")
    }
}

struct LimitMessageTests {
    @Test func readsTheResetFromTheAgentsMessage() throws {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/Chicago")!
        let now = c.date(from: DateComponents(year: 2026, month: 11, day: 16, hour: 22, minute: 55))!
        let claude = try #require(ScheduledSend.resetFromMessage("You've hit your 5-hour limit · resets 11pm (America/Chicago)", now: now))
        #expect(c.dateComponents([.hour, .minute, .day], from: claude) == DateComponents(day: 16, hour: 23, minute: 0))
        let codex = try #require(ScheduledSend.resetFromMessage("You've hit your usage limit. Try again at 3:05 PM.", now: now))
        #expect(codex > now)
        #expect(ScheduledSend.resetFromMessage("The build resets at 3pm", now: now) == nil)
        // A reply quoting another tool's limit error isn't the agent's own notice.
        #expect(ScheduledSend.resetFromMessage("Codex stopped: \"You've hit your usage limit. Try again at 9:56 PM.\" I'll finish the rest.", now: now) == nil)
        #expect(ScheduledSend.resetFromMessage("Done.\nYou've hit your usage limit. Try again at 9:56 PM.", now: now) == nil)
    }
}

struct NamedVideoTests {
    @Test func findsVideoPathsInAMessage() {
        let text = "Recorded /tmp/a/tour.mp4 and `~/rec/b.MOV`, also …/x/c.m4v and /tmp/d.m4v"
        #expect(FileLoader.videoPaths(in: text) == ["/tmp/a/tour.mp4", "~/rec/b.MOV", "/tmp/d.m4v"])
        #expect(FileLoader.videoPaths(in: "a picture /tmp/x.png").isEmpty)
    }

    @Test func pathTravelsAsAQuotedArgument() {
        let command = FileLoader.posixVideoCommand("/tmp/my clip's \"x\".mp4")
        #expect(command.hasSuffix(#" sh '/tmp/my clip'\''s "x".mp4'"#))
    }

    @Test func parsesTheHelpersAnswers() {
        let mp4 = Data([0, 0, 0, 0x18]) + Data("ftypisom".utf8) + Data([1, 2])
        #expect(FileLoader.parseVideo("BERGR:ok\n" + mp4.base64EncodedString()) == .ok(mp4))
        #expect(FileLoader.parseVideo("BERGR:ok\n" + Data("hello world!".utf8).base64EncodedString()) == .other(.notVideo))
        #expect(FileLoader.parseVideo("BERGR:notvideo\n") == .other(.notVideo))
        #expect(FileLoader.parseVideo("BERGR:toobig\n") == .other(.tooBig))
        #expect(FileLoader.parseVideo("BERGR:notfound me@box /tmp/a.mp4\n") == .other(.notFoundAt("me@box /tmp/a.mp4")))
    }

    @Test func heicIsAnImageButMP4IsNot() {
        let heic = Data([0, 0, 0, 0x18]) + Data("ftypheic".utf8)
        let mp4 = Data([0, 0, 0, 0x18]) + Data("ftypmp42".utf8)
        #expect(FileLoader.isHEIC(heic))
        #expect(!FileLoader.isHEIC(mp4))
        #expect(FileLoader.parseImage("BERGR:ok\n" + mp4.base64EncodedString()) == .notImage)
        #expect(FileLoader.parseImage("BERGR:ok\n" + heic.base64EncodedString()) == .image(heic))
        #expect(FileLoader.posixImageCommand("/x").contains("????????667479706d696631*"))
    }
}

struct NamedImageTests {
    @Test func findsImagePathsInAMessage() {
        let text = "Before: /private/tmp/a/badge.png and after: `/tmp/b/badge.PNG`, notes in /tmp/x.txt, ~/shots/c.jpeg"
        #expect(FileLoader.imagePaths(in: text) == ["/private/tmp/a/badge.png", "/tmp/b/badge.PNG", "~/shots/c.jpeg"])
        #expect(FileLoader.imagePaths(in: "no images here: /etc/hosts").isEmpty)
        #expect(FileLoader.imagePaths(in: "shortened …/compare/check2/badge.png and x/y.png").isEmpty)
    }

    @Test func pathTravelsAsAQuotedArgument() {
        let command = FileLoader.posixImageCommand("/tmp/x.png'; rm -rf ~; echo '")
        // The path is the last argument, single-quoted with its own quotes escaped.
        #expect(command.hasSuffix(#" sh '/tmp/x.png'\''; rm -rf ~; echo '\'''"#))
    }

    @Test func existenceCheckQuotesEveryPath() {
        let command = FileLoader.posixExistsCommand(["/tmp/a.png", "/tmp/b'; rm -rf ~; '.png"])
        #expect(command.hasSuffix(#" sh '/tmp/a.png' '/tmp/b'\''; rm -rf ~; '\''.png'"#))
    }

    @Test func parsesTheHelpersAnswers() {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3])
        #expect(FileLoader.parseImage("BERGR:ok\n" + png.base64EncodedString()) == .image(png))
        #expect(FileLoader.parseImage("BERGR:notimage\n") == .notImage)
        #expect(FileLoader.parseImage("BERGR:toobig\n") == .tooBig)
        #expect(FileLoader.parseImage("BERGR:notfound\n") == .notFound)
    }
}
