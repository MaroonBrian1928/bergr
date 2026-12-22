import Foundation
import Testing
@testable import bergr

/// A long conversation (over 10 MB, thousands of events, generic content) opened cold and re-read:
/// the saved copy stays, rebuilds the end, and a re-read never empties or re-animates the chat.
@MainActor
struct ChatFeedLongChatTests {
    private func line(_ event: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: event)
    }

    /// About 12 MB: 1500 turns of a question, a tool with big output, and a reply.
    private func transcript(turns: Int = 1500) -> [Data] {
        let filler = String(repeating: "lorem ipsum dolor sit amet ", count: 160)  // ~4 KB
        var lines = [line(["t": "reset", "agent": "claude", "session": "long.jsonl"]),
                     line(["t": "models", "items": [["id": "m1", "name": "Model"]]]),
                     line(["t": "usage", "context": ["percent": 12]])]
        for i in 0..<turns {
            lines.append(line(["t": "msg", "id": "u\(i)", "role": "user", "text": "Question \(i)"]))
            lines.append(line(["t": "tool", "id": "t\(i)", "name": "Bash", "summary": "run \(i)"]))
            lines.append(line(["t": "toolout", "id": "t\(i)", "text": filler]))
            lines.append(line(["t": "msg", "id": "a\(i)", "role": "assistant", "text": "Answer \(i). " + filler]))
        }
        lines.append(line(["t": "ping"]))
        lines.append(line(["t": "cursor", "session": "long.jsonl", "offset": 70_000_000]))
        return lines
    }

    @Test func copyFromAnOlderParserIsReadAgain() async throws {
        let key = "test-parser-\(UUID().uuidString)"
        let url = try #require(ChatFeed.snapshotURL(key))
        defer { try? FileManager.default.removeItem(at: url) }
        let live = ChatFeed()
        live.snapshotKey = key
        await live.ingest(lines: [line(["t": "reset", "session": "s.jsonl"]),
                                  line(["t": "msg", "id": "u1", "role": "user", "text": "hi"]),
                                  line(["t": "ping"]), line(["t": "cursor", "session": "s.jsonl", "offset": 10])])
        await live.saveSnapshot(now: true)?.value
        let current = ChatFeed()
        current.snapshotKey = key
        await current.restoreSnapshot()
        #expect(current.items.count == 1)

        let saved = try String(contentsOf: url, encoding: .utf8)
        let old = saved.replacingOccurrences(of: "\"parser\":\(ChatFeed.snapshotParser)", with: "\"parser\":1")
        #expect(old != saved)
        try old.write(to: url, atomically: true, encoding: .utf8)
        let after = ChatFeed()
        after.snapshotKey = key
        await after.restoreSnapshot()
        #expect(after.items.isEmpty)
    }

    @Test func longChatKeepsABoundedSnapshotThatRestoresAndStaysPut() async throws {
        let key = "test-long-\(UUID().uuidString)"
        let url = try #require(ChatFeed.snapshotURL(key))
        defer { try? FileManager.default.removeItem(at: url) }
        let lines = transcript()
        #expect(lines.reduce(0) { $0 + $1.count } > 10 << 20)

        let live = ChatFeed()
        live.snapshotKey = key
        let start = ContinuousClock.now
        await live.ingest(lines: lines)
        let readTime = ContinuousClock.now - start
        #expect(live.items.last?.id == "a1499")
        await live.saveSnapshot(now: true)?.value
        let size = try #require(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        #expect(size > 1 << 20 && size <= ChatFeed.snapshotLimit + 4096)

        // Cold open: the saved copy shows the end at once, header intact.
        let cold = ChatFeed()
        cold.snapshotKey = key
        let restoreStart = ContinuousClock.now
        await cold.restoreSnapshot()
        let restoreTime = ContinuousClock.now - restoreStart
        print("long chat: read \(readTime), snapshot \(size) bytes, restore \(restoreTime), \(cold.items.count) items")
        #expect(cold.items.last?.id == "a1499")
        #expect(!cold.items.isEmpty && cold.items.count < live.items.count)
        #expect(cold.models.first?.id == "m1")
        #expect(cold.items.first.map { ["u", "a", "t"].contains($0.id.prefix(1)) } == true)

        // Resume: only what's new arrives; what was there stays still.
        await cold.ingest(lines: [line(["t": "resume"]),
                                  line(["t": "msg", "id": "u1500", "role": "user", "text": "Later"])])
        #expect(cold.items.last?.id == "a1499" && cold.catchingUp, "held until all of it is in")
        await cold.ingest(lines: [line(["t": "ping"])])
        #expect(!cold.catchingUp)
        #expect(cold.items.last?.id == "u1500")
        #expect(Set(cold.arrivedAt.keys) == ["u1500"])
        let arrived = cold.arrivedAt

        // A reset (a new helper that re-reads from scratch) while the chat is shown: the rows stay
        // until the replacement is complete, then swap in without arrivals or reveals.
        let before = cold.items.map(\.id)
        let reread = transcript(turns: 1501)
        await cold.ingest(lines: Array(reread.dropLast(2)))
        #expect(cold.items.map(\.id) == before)
        await cold.ingest(lines: Array(reread.suffix(2)))
        #expect(cold.items.last?.id == "a1500")
        #expect(cold.arrivedAt == arrived)
        #expect(cold.revealStart.isEmpty)
        #expect(cold.repliesLanded == 0)
    }

    @Test func trimmingKeepsResetMetaAndAWholeTail() {
        let lines = transcript(turns: 50)
        let cut = ChatFeed.trimmedLog(lines, limit: 60_000)
        #expect(cut.reduce(0) { $0 + $1.count } <= 60_000)
        let types = cut.compactMap { (try? JSONSerialization.jsonObject(with: $0) as? [String: Any])?["t"] as? String }
        #expect(types.first == "reset")
        #expect(types.contains("models") && types.contains("usage"))
        #expect(types.dropFirst(3).first != "toolout")
        #expect(ChatFeed.trimmedLog(lines, limit: 1 << 30) == lines)
    }
}
