import Foundation
import Testing
@testable import bergr

/// Push protocol v3 (docs/push-v3.md): reproduces docs/push-v3-vector.json and checks the
/// extension's decisions.
struct PushV3Tests {
    private static let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    private func vector() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.repo.appendingPathComponent("docs/push-v3-vector.json"))
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func hex(_ s: String) -> Data {
        var out = Data()
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            out.append(UInt8(s[i..<j], radix: 16)!)
            i = j
        }
        return out
    }

    private func keys() throws -> (root: Data, m: String, key: Data, v: [String: Any]) {
        let v = try vector()
        let root = hex(v["root_hex"] as! String), routing = hex(v["routing_hex"] as! String)
        let host = try #require(UUID(uuidString: v["host"] as! String))
        let m = PushAlertKey.machineID(routing: routing, host: host, generation: v["generation"] as! Int)
        return (root, m, PushAlertKey.machineKey(root: root, machine: m), v)
    }

    @Test func machineIDAndKey() throws {
        let (_, m, key, v) = try keys()
        #expect(m == v["machine"] as? String)
        #expect(key.count == 64)
    }

    @Test func alertVector() throws {
        let (_, m, key, v) = try keys()
        let a = v["alert"] as! [String: Any], p = a["plain"] as! [String: Any]
        let alert = PushAlertKey.Alert(t: p["t"] as! String, b: p["b"] as! String, addr: p["addr"] as! String,
                                       k: p["k"] as! String, i: p["i"] as! String, x: p["x"] as! Int)
        let e = PushAlertKey.sealAlert(alert, machine: m, key: key, nonce: hex(a["nonce_hex"] as! String))
        #expect(e == a["e"] as? String)
        #expect(PushAlertKey.openAlert(a["e"] as! String, machine: m, key: key) == alert)
        #expect(PushAlertKey.openAlert(a["e"] as! String, machine: "other", key: key) == nil)
    }

    @Test func answerVector() throws {
        let (_, m, key, v) = try keys()
        let a = v["answer"] as! [String: Any], p = a["plain"] as! [String: Any]
        let id = p["id"] as! String
        let e = PushAlertKey.sealAnswer(.yes, machine: m, answerID: id, key: key, nonce: hex(a["nonce_hex"] as! String))
        #expect(e == a["e"] as? String)
        #expect(PushAlertKey.openAnswer(a["e"] as! String, machine: m, answerID: id, key: key) == .yes)
    }

    @Test func collapseVector() throws {
        let (_, _, key, v) = try keys()
        let c = v["collapse"] as! [String: Any]
        #expect(PushAlertKey.collapseID(key: key, kind: c["kind"] as! String, address: c["address"] as! String) == c["c"] as? String)
    }

    @Test func plaintextIsPadded() throws {
        let plain = try #require(PushAlertKey.plaintext(["t": "x"]))
        #expect(plain.count == 256)
        #expect(try #require(PushAlertKey.plaintext(["t": String(repeating: "x", count: 300)])).count == 512)
    }

    // MARK: Extension decisions

    private let now = Date(timeIntervalSince1970: 1_900_000_000)

    private func sealed(x: Int, i: String = "00112233445566778899aabbccddeeff") throws -> (e: String, m: String, root: Data) {
        let root = Data(repeating: 9, count: 32), m = "aDHAf21jV8vSqPzW-4CmCJ"
        let alert = PushAlertKey.Alert(t: "T", b: "B", addr: "t1", k: "alert", i: i, x: x)
        let e = try #require(PushAlertKey.sealAlert(alert, machine: m, key: PushAlertKey.machineKey(root: root, machine: m)))
        return (e, m, root)
    }

    @Test func freshKnownAlertOpens() throws {
        let (e, m, root) = try sealed(x: 1_900_003_600)
        let opened = PushAlertKey.decide(m: m, e: e, root: root, machines: [m: "HOST"], seen: [], now: now)
        #expect(opened?.host == "HOST" && opened?.alert.addr == "t1")
    }

    @Test func expiredFutureReplayUnknownAreGeneric() throws {
        let (expired, m, root) = try sealed(x: 1_899_999_999)
        #expect(PushAlertKey.decide(m: m, e: expired, root: root, machines: [m: "H"], seen: [], now: now) == nil)
        let (future, _, _) = try sealed(x: 1_900_000_000 + 48 * 3600 + 1)
        #expect(PushAlertKey.decide(m: m, e: future, root: root, machines: [m: "H"], seen: [], now: now) == nil)
        let (fresh, _, _) = try sealed(x: 1_900_000_600)
        #expect(PushAlertKey.decide(m: m, e: fresh, root: root, machines: [m: "H"],
                                    seen: ["00112233445566778899aabbccddeeff"], now: now) == nil)
        #expect(PushAlertKey.decide(m: m, e: fresh, root: root, machines: [:], seen: [], now: now) == nil)
        #expect(PushAlertKey.decide(m: "other", e: fresh, root: root, machines: ["other": "H"], seen: [], now: now) == nil)
        #expect(PushAlertKey.decide(m: m, e: fresh, root: Data(count: 32), machines: [m: "H"], seen: [], now: now) == nil)
        var blob = try #require(Data(base64Encoded: fresh))
        blob[30] ^= 1
        #expect(PushAlertKey.decide(m: m, e: blob.base64EncodedString(), root: root, machines: [m: "H"], seen: [], now: now) == nil)
    }

    @Test func seenKeepsTheLast256() throws {
        let defaults = try #require(UserDefaults(suiteName: "PushV3Seen.\(UUID())"))
        for n in 0..<300 { PushAlertKey.markSeen(String(format: "%032x", n), defaults: defaults) }
        let seen = PushAlertKey.seen(defaults)
        #expect(seen.count == 256 && seen.last == String(format: "%032x", 299) && !seen.contains(String(format: "%032x", 0)))
    }
}
