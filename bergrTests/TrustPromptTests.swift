import Testing
@testable import bergr

struct TrustPromptTests {
    let screen = [
        "────────────────────────────────",
        " Accessing workspace:",
        "",
        " /tmp/cmp3",
        "",
        " Quick safety check: Is this a project you created or one you trust?",
        "",
        " ❯ No, exit",
        "   Yes, I trust this folder",
        "",
        " enter to confirm · esc to cancel",
    ]

    @Test func picksYesForThePickedFolder() {
        #expect(AnswerParser.trustSteps(in: screen, folder: "/tmp/cmp3") == 1)
    }

    @Test func otherFolderIsLeftAlone() {
        #expect(AnswerParser.trustSteps(in: screen, folder: "/tmp/other") == nil)
        #expect(AnswerParser.trustSteps(in: ["❯ No, exit", "  Yes, I trust this folder"], folder: "/tmp/cmp3") == nil)
    }

    @Test func onYesAlready() {
        var s = screen
        s[7] = "   No, exit"; s[8] = " ❯ Yes, I trust this folder"
        #expect(AnswerParser.trustSteps(in: s, folder: "/tmp/cmp3") == 0)
    }

    @Test func homeWrittenWithTildeIsLeftAlone() {
        var s = screen
        s[3] = " ~/src/app"
        #expect(AnswerParser.trustSteps(in: s, folder: "/tmp/src/app") == nil)
    }
}
