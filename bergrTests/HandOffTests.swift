import Foundation
import Testing
@testable import bergr

struct HandOffTests {
    @Test func namesAreSafeAndDated() {
        var c = DateComponents(); c.year = 2026; c.month = 12; c.day = 19; c.hour = 3; c.minute = 4; c.second = 5
        let date = Calendar(identifier: .gregorian).date(from: c)!
        #expect(HandOff.baseName(from: .claude, kind: "note", at: date) == "2026-12-19-030405-claude-note")
    }

    @Test func writeCommandReadsExactBytesPrivatelyAndCleansOldCopies() {
        let command = HandOff.writeCommand(baseName: "2026-12-19-030405-antigravity-transcript", bytes: 42)
        #expect(command.contains("head -c 42"))
        #expect(command.contains("umask 077") && command.contains("set -C") && command.contains("chmod 700"))
        #expect(command.contains("-name \"*-transcript-*.md\" -mmin +1440"))
        #expect(!command.contains("cat >"))
    }

    @Test func claudeAndCodexAreReadWhereTheyAre() {
        #expect(HandOff.readsNatively(.claude, path: "/home/u/.claude/projects/-x/abc.jsonl"))
        #expect(HandOff.readsNatively(.codex, path: "/home/u/.codex/sessions/2026/12/19/rollout-x.jsonl"))
        #expect(!HandOff.readsNatively(.antigravity, path: "/home/u/.gemini/antigravity-cli/conversations/x.db"))
        #expect(HandOff.readsNatively(.antigravity, path: "/home/u/.gemini/antigravity-cli/brain/x/.system_generated/logs/transcript.jsonl"))
        #expect(!HandOff.readsNatively(.claude, path: nil))
    }

    @Test func pointersSayHowToRead() {
        #expect(HandOff.pointer(.native("/t.jsonl"), from: .claude).contains("Claude's own transcript at /t.jsonl (JSON Lines)"))
        #expect(HandOff.pointer(.copy("/c.md"), from: .antigravity).contains("removed after a day"))
        #expect(HandOff.pointer(.note("/n.md"), from: .codex) == "Codex wrote a summary of this work for you at /n.md. Read it first.")
        #expect(HandOff.prompt(message: " Go on. ", pointer: .note("/n.md"), from: .codex)
                == "Go on.\n\nCodex wrote a summary of this work for you at /n.md. Read it first.")
    }

    @Test func summaryCheckNeverQuotesTheHomePath() {
        let command = HandOff.noteCheckCommand(baseName: "2026-12-19-030405-claude-summary-ab12cd34")
        #expect(command.contains("$HOME/.bergr/handoffs/2026-12-19-030405-claude-summary-ab12cd34.md"))
        #expect(command.contains("echo yes || echo no"))
    }

    @Test func noteRequestIsOneLineNamingThePath() {
        let request = HandOff.noteRequest(path: "/home/u/.bergr/handoffs/x-note.md")
        #expect(!request.contains("\n") && request.contains("/home/u/.bergr/handoffs/x-note.md"))
    }

    @Test func messagesFollowWhereItCameFrom() {
        #expect(HandOff.defaultMessage(from: .claude, atLimit: false).hasPrefix("Continue this work, started with Claude."))
        #expect(HandOff.defaultMessage(from: .claude).hasPrefix("Claude ran out of usage"))
        #expect(HandOff.defaultMessage(from: .codex, draft: " also fix the tests ").hasSuffix("\n\nalso fix the tests"))
    }

    @Test func writtenPathIsTheLastLine() {
        #expect(HandOff.writtenPath("Welcome!\n/home/me/.bergr/handoffs/x.md\n") == "/home/me/.bergr/handoffs/x.md")
        #expect(HandOff.writtenPath("sh: head: Permission denied") == nil)
    }

    @Test func targetsSkipTheCurrentAgent() {
        let found: [(agent: ChatAgent, path: String)] = [(.antigravity, "/a"), (.claude, "/c"), (.codex, "/x")]
        #expect(HandOff.targets(found, excluding: .claude).map(\.agent) == [.codex, .antigravity])
    }

    @Test func antigravityGetsItsPromptFlag() {
        #expect(NewSession.argv(path: "/agy", message: "hi", agent: .antigravity) == ["/agy", "--prompt-interactive", "hi"])
        #expect(NewSession.argv(path: "/claude", message: "hi", agent: .claude) == ["/claude", "hi"])
    }
}
