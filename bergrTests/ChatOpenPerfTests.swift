import SwiftUI
import Testing
import UIKit
@testable import bergr

/// How a long conversation comes in when its chat opens. Inside `ChatRenderTests` so they never run together.
extension ChatRenderTests {
@MainActor
@Suite(.serialized)
struct ChatOpenPerfTests {
    /// Follows the frames: how often the list moved, and the longest the main thread was busy.
    final class Watch: NSObject {
        var link: CADisplayLink?
        var last: CFTimeInterval = 0
        var gaps: [Double] = []
        var tops: [CGFloat] = []
        weak var scroll: UIScrollView?
        func start(_ root: UIView) {
            scroll = Self.find(root)
            link = CADisplayLink(target: self, selector: #selector(tick))
            link?.add(to: .main, forMode: .common)
        }
        @objc func tick(_ l: CADisplayLink) {
            let now = CACurrentMediaTime()
            if last > 0 { gaps.append((now - last) * 1000) }
            last = now
            if let scroll { tops.append(scroll.contentSize.height) }
        }
        static func find(_ v: UIView) -> UIScrollView? {
            if let s = v as? UIScrollView, s.contentSize.height > 300 { return s }
            for c in v.subviews { if let s = find(c) { return s } }
            return nil
        }
        var moves: Int { zip(tops, tops.dropFirst()).filter { abs($0 - $1) > 0.5 }.count }
        var report: String {
            return "frames \(gaps.count) hitches>50ms \(gaps.filter { $0 > 50 }.count) longest \(Int(gaps.max() ?? 0)) ms, busy \(Int(gaps.filter { $0 > 34 }.reduce(0, +))) ms, content moved \(moves)x"
        }
    }

    static func line(_ event: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: event), as: UTF8.self)
    }

    static func turns(_ range: Range<Int>) -> [String] {
        range.flatMap { i in [
            line(["t": "msg", "id": "u\(i)", "role": "user", "text": "Question number \(i), please look into it"]),
            line(["t": "tool", "id": "t\(i)", "name": "Bash", "summary": "ls -la \(i)"]),
            line(["t": "toolout", "id": "t\(i)", "text": "one\ntwo\nthree"]),
            line(["t": "usage", "model": "m", "used": 1000 + i, "limit": 200_000]),
            line(["t": "msg", "id": "a\(i)", "role": "assistant", "text": "Answer \(i). " + ChatRenderTests.prose]),
        ] }
    }

    /// The chat opens while what was missed is still coming: covered by a spinner, then there, at its end.
    @Test func opensCoveredUntilItIsAllIn() async throws {
        let feed = ChatFeed()
        func ingest(_ lines: [String]) async { await feed.ingest(lines: lines.map { Data($0.utf8) }) }
        await ingest([#"{"t":"reset","session":"s.jsonl"}"#] + Self.turns(0..<20) + [#"{"t":"ping"}"#, #"{"t":"resume"}"#])
        let model = TerminalScreenModel(theme: TerminalTheme.all[0])
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack { ChatView(feed: feed, agent: .claude, terminal: nil, model: model).environment(KeyLibrary()) })
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        await ingest(Self.turns(20..<30))
        try await Task.sleep(for: .milliseconds(900))
        #expect(feed.items.last?.id == "a19", "held")
        await ingest([#"{"t":"ping"}"#])
        try await Task.sleep(for: .milliseconds(900))
        #expect(feed.items.last?.id == "a29")
        let scroll = try #require(Watch.find(window))
        let below = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.contentOffset.y - scroll.bounds.height
        #expect(abs(below) < 48, "at the end: \(below) pt below")
    }

    /// Opens on the saved copy, then what was missed arrives over a phone's connection: one change
    /// of the list, not one for each message. BERGR_FEED=<file>: a real conversation's events (made
    /// outside the repo), to measure.
    @Test func catchingUpChangesTheListOnce() async throws {
        let path = ProcessInfo.processInfo.environment["BERGR_FEED"]
        let real = path.flatMap { FileManager.default.contents(atPath: $0) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: [String]] }
        let all = real ?? ["old": Self.turns(0..<20), "new": Self.turns(20..<60), "images": []]
        let old = all["old"]!.map { Data($0.utf8) }, new = all["new"]!.map { Data($0.utf8) }, images = all["images"]!.map { Data($0.utf8) }
        let feed = ChatFeed()
        await feed.ingest(lines: [Data(#"{"t":"reset","session":"s.jsonl"}"#.utf8)] + old + [Data(#"{"t":"ping"}"#.utf8)])
        let model = TerminalScreenModel(theme: TerminalTheme.all[0])
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack { ChatView(feed: feed, agent: .claude, terminal: nil, model: model).environment(KeyLibrary()) })
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await Task.sleep(for: .seconds(2))
        let watch = Watch(); watch.start(window)
        RenderProbe.counts = [:]
        let start = ContinuousClock.now
        await feed.ingest(lines: [Data(#"{"t":"resume"}"#.utf8)])
        for at in stride(from: 0, to: new.count, by: 6) {
            await feed.ingest(lines: Array(new[at..<min(at + 6, new.count)]))
            try await Task.sleep(for: .milliseconds(15))
        }
        await feed.ingest(lines: [Data(#"{"t":"ping"}"#.utf8)])
        let sent = ContinuousClock.now - start
        try await Task.sleep(for: .seconds(1))
        let first = watch.report
        #expect(watch.moves <= 4, "\(first)")
        #expect(RenderProbe.counts["ChatView", default: 0] <= 30, "\(RenderProbe.counts)")
        for image in images { await feed.ingest(lines: [image]); try await Task.sleep(for: .milliseconds(15)) }
        try await Task.sleep(for: .seconds(1))
        watch.link?.invalidate()
        let out = "new \(new.count) in \(sent)\ntext: \(first)\nwith images: \(watch.report)\ncounts \(RenderProbe.counts)\n"
        print("PERF catching up: " + out)
        if let path { try out.write(toFile: path + ".result", atomically: true, encoding: .utf8) }
    }
}
}
