import Foundation
import Testing
@testable import bergr

/// Review fixes for push v3: rules carry m, helper revocations are retried, a rejected
/// registration is dropped, replay check-and-record is one step.
struct PushReviewFixTests {
    @Test func rulesInTheHelperEntryCarryMNotTheHostUUID() throws {
        let host = UUID()
        let rule = ApprovalRule(machine: host.uuidString, cwd: "/a", agent: "claude-code", command: "ls", prefix: false)
        let other = ApprovalRule(machine: UUID().uuidString, cwd: "/a", agent: "claude-code", command: "ls", prefix: false)
        let data = PushRegistration.payload(installation: "i", credential: "c", machine: "m1", key: Data(count: 64),
                                            host: host, prefs: NotificationPrefs(), rules: [rule, other])
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let rules = try #require((object["device"] as? [String: Any])?["rules"] as? [[String: Any]])
        #expect(rules.count == 1)
        #expect(rules.first?["machine"] as? String == "m1")
        #expect(!String(decoding: data, as: UTF8.self).contains(host.uuidString))
    }

    @Test func importedAutoApprovalsMapMBackToTheHost() {
        let host = UUID().uuidString
        let id = UUID().uuidString
        let json = #"[{"id":"\#(id)","at":1700000000,"command":"ls","machine":"m1","cwd":"/a","agent":"claude-code"}]"#
        let entries = AutoApprovalImport.entries(from: json, machine: "mac", existing: [], machines: ["m1": host])
        #expect(entries.first?.hostID == host)
    }

    @Test func failedHelperRevocationsStayQueuedUntilConfirmed() async {
        let store = MemorySecretStore()
        PushCredentials.queueHelperDelete(.init(relay: "https://r.example", credential: "a.b", machine: "m1"), store)
        PushCredentials.queueHelperDelete(.init(relay: "https://r.example", credential: "a.b", machine: "m2"), store)
        await PushRegistration.flushHelperDeletes(store: store) { _ in nil }
        #expect(PushCredentials.pendingHelperDeletes(store).count == 2)
        await PushRegistration.flushHelperDeletes(store: store) { _ in 500 }
        #expect(PushCredentials.pendingHelperDeletes(store).count == 2)
        var bodies: [String] = []
        await PushRegistration.flushHelperDeletes(store: store) { request in
            bodies.append(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
            #expect(request.httpMethod == "DELETE" && request.url?.path == "/v1/helpers")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer a.b")
            return bodies.count == 1 ? 404 : 204
        }
        #expect(bodies.count == 2 && bodies[0].contains("m1"))
        #expect(PushCredentials.pendingHelperDeletes(store).isEmpty)
    }

    @Test func rejectedRegistrationDropsAdminAndHelperCredentials() {
        let store = MemorySecretStore()
        let host = UUID()
        PushCredentials.setAdmin(.init(credential: "a", relay: "r", token: "t"), store)
        PushCredentials.setHelper(.init(generation: 3, credential: "h", machine: "m"), for: host, store)
        PushCredentials.dropRejectedRegistration(store)
        #expect(PushCredentials.admin(store) == nil)
        #expect(PushCredentials.helper(host, store) == .init(generation: 3))
    }

    @Test func claimSeenIsAtomicAcrossConcurrentCallers() async throws {
        let name = "claim-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let lock = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).lock")
        let id = String(repeating: "ab", count: 16)
        let wins = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<32 { group.addTask { PushAlertKey.claimSeen(id, defaults: defaults, lockURL: lock) } }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(wins == 1)
        #expect(!PushAlertKey.claimSeen(id, defaults: defaults, lockURL: lock))
        #expect(!PushAlertKey.claimSeen("cd", defaults: defaults, lockURL: nil))
    }
}
