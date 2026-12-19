import Testing
@testable import bergr

/// Antigravity CLI 1.6.1's settings panels, as captured on a real machine: the chat must see them
/// as an open menu (its footers differ from Claude Code's) and offer their rows.
struct AntigravityMenuTests {
    let status = "                                                     auto · Gemini Helium · high"

    @Test func permissionsPanel() {
        let screen = ["Permission Config Editor", "", "Select a config scope to edit:", "",
                      "> Project", "  Shared with Antigravity", "  Global", "",
                      "  Rules that apply only to this project (highest priority)", "",
                      "Keyboard: ↑/↓ Navigate  enter Save  esc Close", "", status]
        #expect(AnswerParser.menuOpen(screen))
        let choices = AnswerParser.choices(in: screen)
        #expect(choices.map(\.label).prefix(3) == ["Project", "Shared with Antigravity", "Global"])
    }

    @Test func otherPanels() {
        #expect(AnswerParser.menuOpen(["Set Effort", "Keyboard: ←/→ Effort  enter Select  esc Go Back", "", status]))
        #expect(AnswerParser.menuOpen(["    dark", "Keyboard: ↑/↓ Navigate  enter Save  esc Cancel", "", status]))
        #expect(AnswerParser.menuOpen([" Hooks", " > PreToolUse      Before tool execution  1 hook",
                                       "   ↑/↓ Navigate · enter Select", status]))
        #expect(AnswerParser.menuOpen(["MCP Servers", "Keyboard: ↑/↓ Navigate  enter Actions  esc Exit", "", status]))
    }

    @Test func noClaudeSignInForAntigravity() {
        let lines = ["  ⎿  Not logged in · Run /login", ">"]
        #expect(AnswerParser.showSignedOut(in: lines, status: nil))
        #expect(PromptReading.read(lines: lines, statusTitle: nil, app: "antigravity").question != "Sign in to continue")
    }

    @Test func idlePromptIsNoMenu() {
        #expect(!AnswerParser.menuOpen([">", "────────", "? for shortcuts      auto · Gemini Helium · high"]))
    }
}
