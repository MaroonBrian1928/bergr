import Foundation
import Testing
@testable import bergr

struct WrappedStatsTests {
    /// Real wrapped.py output (scripts/test_wrapped.py covers the script) from two machines.
    static let a = #"{"version": 1, "year": 2026, "host": "Brians-MacBook-Pro.local", "generated": "2026-12-13T19:46:14", "sources": {"claude_history": {"count": 3, "first": "2026-03-01", "last": "2026-03-02"}, "claude_transcripts": {"count": 0, "first": null, "last": null}, "codex": {"count": 0, "first": null, "last": null}, "agy": {"count": 0, "first": null, "last": null}}, "prompts": {"total": 3, "by_agent": {"claude": 3, "codex": 0, "agy": 0}, "by_month": {"01": 0, "02": 0, "03": 3, "04": 0, "05": 0, "06": 0, "07": 0, "08": 0, "09": 0, "10": 0, "11": 0, "12": 0}, "by_weekday": [1, 0, 0, 0, 0, 0, 2], "by_hour": [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3], "by_day": {"2026-03-01": 2, "2026-03-02": 1}, "busiest_day": {"date": "2026-03-01", "count": 2}, "longest_streak": {"days": 2, "start": "2026-03-01", "end": "2026-03-02"}, "night_owl_pct": 0.0, "weekend_pct": 66.7, "first": {"date": "2026-03-01", "text": "/clear"}, "longest_chars": 6, "images": 0}, "projects": [{"path": "/p", "prompts": 3, "sessions": 1, "first": "2026-03-01", "last": "2026-03-02"}], "slash_commands": {"/clear": 3}, "sessions": {"total": 1, "longest": {"project": "/p", "prompts": 3, "minutes": 1440}}, "tokens": {"by_model": {}}, "tools": {}, "subagents": 0, "samples": {}}"#
    static let b = #"{"version": 1, "year": 2026, "host": "Brians-MacBook-Pro.local", "generated": "2026-12-13T19:46:14", "sources": {"claude_history": {"count": 5, "first": "2026-03-03", "last": "2026-03-03"}, "claude_transcripts": {"count": 0, "first": null, "last": null}, "codex": {"count": 0, "first": null, "last": null}, "agy": {"count": 0, "first": null, "last": null}}, "prompts": {"total": 5, "by_agent": {"claude": 5, "codex": 0, "agy": 0}, "by_month": {"01": 0, "02": 0, "03": 5, "04": 0, "05": 0, "06": 0, "07": 0, "08": 0, "09": 0, "10": 0, "11": 0, "12": 0}, "by_weekday": [0, 5, 0, 0, 0, 0, 0], "by_hour": [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 5], "by_day": {"2026-03-03": 5}, "busiest_day": {"date": "2026-03-03", "count": 5}, "longest_streak": {"days": 1, "start": "2026-03-03", "end": "2026-03-03"}, "night_owl_pct": 0.0, "weekend_pct": 0.0, "first": {"date": "2026-03-03", "text": "/clear"}, "longest_chars": 6, "images": 0}, "projects": [{"path": "/p", "prompts": 5, "sessions": 1, "first": "2026-03-03", "last": "2026-03-03"}], "slash_commands": {"/clear": 5}, "sessions": {"total": 1, "longest": {"project": "/p", "prompts": 5, "minutes": 0}}, "tokens": {"by_model": {}}, "tools": {}, "subagents": 0, "samples": {}}"#

    @Test func mergesMachinesAndRecomputesTheStreak() throws {
        let a = try #require(WrappedStats.parse(#"{"t":"need-source"}"# + "\n" + Self.a))
        let b = try #require(WrappedStats.parse("Welcome\n" + Self.b))
        let m = WrappedStats.merged([a, b], year: 2026)
        #expect(m.prompts.total == 8)
        #expect(m.busiestDay == .init(date: "2026-03-03", count: 5))
        #expect(m.longestStreak?.days == 3)
        #expect(m.slash_commands["/clear"] == 8)
        #expect(m.peakHour == 23)
        #expect(m.prompts.by_month["03"] == 8)
    }

    @Test func noJSONMeansNoStats() {
        #expect(WrappedStats.parse("Welcome to pop-os\n") == nil)
    }

    @Test func savesAndRestoresTheSameStats() throws {
        var a = try #require(WrappedStats.parse(Self.a))
        a.hosts = ["mac", "pop"]
        let back = try JSONDecoder().decode(WrappedStats.self, from: JSONEncoder().encode(a))
        #expect(back == a)
    }

    private static func era(_ months: [String: [Int]]) -> WrappedStats {
        var s = WrappedStats(year: 2026)
        s.prompts.by_agent_month = months
        return s
    }

    @Test func agentErasOnlyWhenTheyChange() {
        // Claude 11 of 12 months: one agent all year, not a story.
        let boring = Self.era(["claude": Array(repeating: 100, count: 12), "codex": [200] + Array(repeating: 0, count: 11)])
        #expect(boring.agentEras == nil)
        // Codex for spring, Claude from summer on.
        let story = Self.era(["codex": [0, 300, 300, 300, 0, 0, 0, 0, 0, 0, 0, 0],
                              "claude": [0, 10, 10, 10, 0, 300, 300, 300, 300, 300, 300, 300]])
        let eras = story.agentEras?.map { "\($0.agent) \($0.from)-\($0.to)" }
        #expect(eras == ["codex 1-3", "claude 5-11"])
    }

    @Test func mergesTheSameProjectAndPhraseAcrossMachines() throws {
        var a = try #require(WrappedStats.parse(Self.a)), b = try #require(WrappedStats.parse(Self.b))
        a.projects = [.init(path: "/Users/me/src/app", prompts: 3, sessions: 1)]
        b.projects = [.init(path: "/home/me/git/app", prompts: 5, sessions: 2), .init(path: "/home/me/x", prompts: 1, sessions: 1)]
        a.fun.repeated = [.init(text: "do that", count: 4)]
        b.fun.repeated = [.init(text: "do that", count: 3), .init(text: "go", count: 5)]
        let m = WrappedStats.merged([a, b], year: 2026)
        #expect(m.projects.map(\.prompts) == [8, 1])
        #expect(m.fun.repeated.first == .init(text: "do that", count: 7))
        #expect(m.prompts.in_projects == 9)
    }
}
