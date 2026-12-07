import Testing
@testable import bergr

struct RestartCommandTests {
    @Test func keepsOptionsAndResumesThisConversation() {
        #expect(RestartCommand.make(argv: ["claude", "--resume", "old-id"], conversation: "new-id")
                == "claude --resume new-id")
        #expect(RestartCommand.make(argv: ["/Users/me/.local/share/claude/versions/2.1.319", "--model", "opus", "-c"],
                                    conversation: "abc")
                == "claude --model opus --resume abc")
        #expect(RestartCommand.make(argv: ["claude", "--append-system-prompt", "be nice"], conversation: "x")
                == "claude --append-system-prompt 'be nice' --resume x")
    }

    @Test func codeModeSurvivesARestart() {
        let argv = ["env", "-u", "CLAUDE_CODE_CHILD_SESSION", "CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1", "claude"]
        #expect(RestartCommand.isCodeMode(argv))
        #expect(!RestartCommand.isCodeMode(["env", "claude"]))
        #expect(RestartCommand.directLine("claude --resume x", codeMode: true)
            .hasPrefix("export CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1; "))
        #expect(!RestartCommand.directLine("claude --resume x").contains("CODE_MODE"))
        // Restarted twice: the first restart's command line still says so.
        let again = ["sh", "-c", RestartCommand.directLine("claude --resume x", codeMode: true)]
        #expect(RestartCommand.isCodeMode(again))
        #expect(!RestartCommand.isCodeMode(["sh", "-c", RestartCommand.directLine("claude --resume x")]))
    }
}
