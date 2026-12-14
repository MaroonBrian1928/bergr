import Foundation
import Testing
@testable import bergr

struct WrappedThemesTests {
    @Test func codexEchoesThePromptAndAnswersTwice() throws {
        // Codex's output: the prompt (with the reply template in it), then the answer, twice.
        let prompt = WrappedThemes.agentPrompt([("app", ["make it {fast}"])], stats: "1 prompt")
        let answer = #"{"themes":[{"name":"Your Stopwatch Era","emoji":"⏱️","blurb":"You timed {everything}."}],"projects":{},"persona":{"title":"The Runtime Detective","line":"You check the logs."}}"#
        let out = "user\n" + prompt + "\nhook: SessionStart\ncodex\n" + answer + "\n" + answer + "\n"
        let t = try #require(WrappedThemes.parse(out))
        #expect(t.themes.map(\.name) == ["Your Stopwatch Era"])
        #expect(t.persona?.title == "The Runtime Detective")
        // The template alone is not an answer.
        #expect(WrappedThemes.parse(prompt) == nil)
    }

    @Test func parsesTheJSONOutOfAnAgentsReply() throws {
        let out = """
        Warning: Code Mode isn't available.
        {"themes":[{"name":"Homelab Overlord","emoji":"🏠","blurb":"Ran a data center at home."}],
         "projects":{"redlib":"Self-hosted Reddit."},"persona":{"title":"The Night Shift","line":"Mostly after midnight."}}
        """
        let t = try #require(WrappedThemes.parse(out))
        #expect(t.themes.first?.name == "Homelab Overlord")
        #expect(t.projects["redlib"] == "Self-hosted Reddit.")
        #expect(t.persona?.title == "The Night Shift")
        #expect(WrappedThemes.parse("I can't help with that.") == nil)
    }

    @Test func digestTakesTheBiggestProjectsAndSpreadsSamples() {
        let samples = ["/a/small": ["s1"], "/a/big": (0..<40).map { "p\($0)" }]
        let projects = [WrappedStats.Project(path: "/a/big", prompts: 40, sessions: 1), .init(path: "/a/small", prompts: 1, sessions: 1)]
        let d = WrappedThemes.digest(samples, projects: projects, maxProjects: 1, perProject: 4, chars: 2)
        #expect(d.count == 1)
        #expect(d[0].0 == "big")
        #expect(d[0].1 == ["p0", "p1", "p2", "p3"])  // p0, p10, p20, p30 cut to 2 characters
    }

    @Test func agentCommandsEndTheirInputAndStayOutOfNextYear() {
        #expect(WrappedThemes.agentCommand("claude", bytes: 10).contains("head -c 10 | claude -p --tools \"\" --no-session-persistence"))
        #expect(WrappedThemes.agentCommand("codex", bytes: 10).contains("head -c 10 | codex exec --ephemeral"))
        #expect(WrappedThemes.agentCommand("agy", bytes: 10).contains(#"agy --sandbox --disable-slash-commands -p "$(head -c 10)""#))
        #expect(WrappedThemes.agentCommand("agy", bytes: 10).contains(".bergr-wrapped"))
        #expect(WrappedThemes.agentPrompt([("p", ["x"])], stats: "").hasPrefix(WrappedThemes.marker))
    }
}

struct WrappedModelTests {
    @Test func modelGoesToTheCLI() {
        #expect(WrappedThemes.agentCommand("claude", bytes: 10, model: "sonnet").contains("--no-session-persistence --model sonnet"))
        #expect(WrappedThemes.agentCommand("codex", bytes: 10, model: "gpt-6.2-sol").contains("read-only -m gpt-6.2-sol -"))
        #expect(!WrappedThemes.agentCommand("claude", bytes: 10).contains("--model"))
        // Anything that isn't a plain model name is dropped, never put in the shell line.
        #expect(!WrappedThemes.agentCommand("claude", bytes: 10, model: "x'; rm -rf ~").contains("rm"))
    }

    @Test func probeOutput() {
        let p = WrappedThemes.parseProbe("motd\n{\"claude\": {\"default\": \"claude-opus-5-5\", \"models\": [\"opus\", \"sonnet\"]}, \"agy\": {\"default\": null, \"models\": []}}")
        #expect(p["claude"]?.default == "claude-opus-5-5")
        #expect(p["claude"]?.models == ["opus", "sonnet"])
        #expect(p["agy"]?.models == [])
        #expect(WrappedThemes.parseProbe("no json").isEmpty)
    }
}
