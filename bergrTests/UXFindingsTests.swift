import Foundation
import HerdrKit
import Testing
@testable import bergr

/// Astra's UX findings, batches 2–4.
@MainActor
struct UXFindingsTests {
    @Test func needsYouTitlesWrapToTwoLines() {
        #expect(AgentRow.titleLines(.needsYou, accessibilitySize: false) == 2)
        #expect(AgentRow.titleLines(.error, accessibilitySize: false) == 2)
        #expect(AgentRow.titleLines(.working, accessibilitySize: false) == 1)
        #expect(AgentRow.titleLines(.idle, accessibilitySize: false) == 1)
        #expect(AgentRow.titleLines(.needsYou, accessibilitySize: true) == nil)
        #expect(AgentRow.titleLines(.done, accessibilitySize: true) == 3)
    }

    @Test func idleExpandsWhenItIsTheOnlyGroup() {
        #expect(TerminalListView.startsExpanded(.idle, groups: 1))
        #expect(!TerminalListView.startsExpanded(.idle, groups: 2))
        #expect(TerminalListView.startsExpanded(.working, groups: 2))
    }

    @Test func demoMachineSubtitleIsShort() {
        #expect(Host(name: "d", target: SSHTarget(host: "d", username: "demo"), demo: true).subtitle == "Demo machine")
    }

    @Test func forecastReadsAsAnEstimate() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(UsageForecast.hitsLimit(now.addingTimeInterval(25 * 60)).sentence(now: now) == "Estimated limit in about 25 min")
        let later = UsageForecast.hitsLimit(now.addingTimeInterval(3 * 3600 + 7 * 60)).sentence(now: now) ?? ""
        #expect(later.hasPrefix("Estimated limit · around "))
        let q = UsageForecast.roundedToQuarter(Date(timeIntervalSince1970: 900 * 10 + 500))
        #expect(q.timeIntervalSince1970 == 900 * 11)
    }

    @Test func forecastFromFetchedEntriesMatchesQuery() {
        let now = Date.now
        let entries = (0..<4).map { i in
            UsageHistory.Entry(key: "k", time: now.addingTimeInterval(Double(i - 4) * 600), percent: Double(10 + i * 5), resetsAt: nil)
        }
        let window = ChatFeed.Usage.Window(percent: 30, resetsAt: nil)
        guard case .hitsLimit = UsageHistory.forecast(entries: entries, window: window, now: now) else {
            Issue.record("Expected a forecast"); return
        }
    }

    @Test func previewWithoutTunnelReconnects() async {
        let page = LocalPreviewPage()
        #expect(!page.needsReconnect)
        await page.open(LocalWebAddress(url: URL(string: "http://localhost:3000")!)!, session: nil, machine: "m")
        #expect(page.needsReconnect)
        guard case .failed = page.phase else { Issue.record("Expected failure"); return }
    }


    @Test func liveShellsAreNotDimmed() throws {
        func terminal(_ state: String) throws -> Terminal {
            try JSONDecoder().decode(Terminal.self, from: Data("""
            {"address":"t1","name":"t1","state":"\(state)","turn":1,"labels":{},"created_ms":1}
            """.utf8))
        }
        #expect(!AgentRow.dims(try terminal("live")))
        #expect(AgentRow.dims(try terminal("exited")))
    }
}
