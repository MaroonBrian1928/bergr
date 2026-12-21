import Foundation
import Testing
@testable import bergr

@MainActor
struct SubagentThreadTests {
    private func info(_ id: String, state: ChatFeed.SubagentInfo.State = .running, kind: String = "Explore",
                      summary: String = "") -> ChatFeed.SubagentInfo {
        .init(id: id, name: id, kind: kind, state: state, steps: 1, summary: summary, order: 0)
    }

    @Test func toolStepsBecomeGenericPhrases() {
        #expect(SubagentStep.label("Bash git status --short /Users/someone/src/app") == "Running a command")
        #expect(SubagentStep.label("Read /etc/hosts") == "Reading files")
        #expect(SubagentStep.label("exec_command rm -rf build") == "Running a command")
        #expect(SubagentStep.label("mcp__server__tool x") == "Using a tool")
        #expect(SubagentStep.label("") == "")
    }

    @Test func proseLosesPathsAndIsShort() {
        #expect(SubagentStep.label("Checking /home/me/app/src/config.swift now") == "Checking config.swift now")
        #expect(SubagentStep.label("Found it in `~/work/a/b.py`.") == "Found it in b.py.")
        let long = SubagentStep.label(String(repeating: "word ", count: 30))
        #expect(long.count <= 40)
        #expect(long.hasSuffix("…"))
    }

    @Test func onlyRunningSubagentsShowAndMoreFold() {
        let agents = [info("a"), info("b", state: .done), info("c", kind: "shell"), info("d"), info("e"), info("f"), info("g")]
        let (shown, more) = SubagentStep.visible(agents)
        #expect(shown.map(\.id) == ["a", "d", "e"])
        #expect(more == 2)
        #expect(SubagentStep.visible([info("x", state: .done)]).shown.isEmpty)
    }

    @Test func startedIsKeptForSubagents() {
        let feed = ChatFeed()
        feed.applySubagent(["t": "subagent", "id": "a", "name": "A", "kind": "Explore", "state": "running",
                            "steps": 1, "summary": "", "started": 1_700_000_000])
        #expect(feed.subagents.first?.started == Date(timeIntervalSince1970: 1_700_000_000))
    }

    @Test func launchAsksForTheSubagentsThread() throws {
        let plan = try ChatHelperLaunch.make(script: "x", agent: "claude", pid: 1, cwd: "/w", sessionHint: "s",
                                             windows: false, stage2: "pass", subagent: "a1b2")
        let line = String(decoding: plan.input, as: UTF8.self)
        let start = try #require(line.range(of: "b64decode('")).upperBound
        let end = try #require(line[start...].firstIndex(of: "'"))
        let data = try #require(Data(base64Encoded: String(line[start..<end])))
        let payload = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(payload["argv"] as? [String] == ["agent-feed.py", "claude", "1", "/w", "s", "0", "-", "0", "sub", "a1b2"])
    }

    @Test func toolCallsFoldIntoRuns() {
        let items: [ChatFeed.Item] = [
            .init(id: "1", kind: .user("go")), .init(id: "2", kind: .tool(name: "Bash", summary: "ls")),
            .init(id: "3", kind: .tool(name: "Read", summary: "a")), .init(id: "4", kind: .note("n")),
        ]
        #expect(SubagentThreadView.rows(items).map(\.id) == ["1", "tools-2", "4"])
    }

    @Test func demoSubagentHasAThread() throws {
        let events = try #require(DemoChat.subagentThread(DemoChat.idPrefix + "c-s1"))
        let feed = ChatFeed()
        feed.loadEvents(events)
        #expect(feed.items.contains { if case .user = $0.kind { true } else { false } })
        #expect(feed.items.contains { if case .tool = $0.kind { true } else { false } })
        #expect(DemoChat.subagentThread("other") == nil)
        // The demo's sub-agents say when they started, for the overview's elapsed time.
        let subs = DemoChat.upgrade.backlog.filter { $0["t"] as? String == "subagent" }
        #expect(!subs.isEmpty && subs.allSatisfy { $0["started"] != nil })
    }
}
