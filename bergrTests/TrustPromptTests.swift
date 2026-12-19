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

    // Antigravity CLI 1.6.1 asks the same, with `>` on Yes from the start.
    @Test func antigravityPrompt() {
        let agy = [
            "Accessing workspace:", "", "/tmp/agytest", "", "Do you trust the contents of this project?", "",
            "Antigravity CLI requires permission to read, edit, and execute files here.", "",
            "> Yes, I trust this folder", "  No, exit", "", "  ↑/↓ Navigate · enter Confirm",
        ]
        #expect(AnswerParser.trustSteps(in: agy, folder: "/tmp/agytest") == 0)
        var down = agy
        down[8] = "  Yes, I trust this folder"; down[9] = "> No, exit"
        #expect(AnswerParser.trustSteps(in: down, folder: "/tmp/agytest") == -1)
        var noted = agy
        noted[6] = "→ Antigravity CLI requires permission to read, edit, and execute files here."
        #expect(AnswerParser.trustSteps(in: noted, folder: "/tmp/agytest") == 0)
    }

    @Test func homeWrittenWithTildeIsLeftAlone() {
        var s = screen
        s[3] = " ~/src/app"
        #expect(AnswerParser.trustSteps(in: s, folder: "/tmp/src/app") == nil)
    }
}
