import AppIntents
import Foundation
import Security
import SwiftUI
import Testing
#if os(iOS)
import UIKit
#endif
@testable import bergr

private final class FailingStore: SecretStore, @unchecked Sendable {
    func get(_ service: String) -> Data? { nil }
    func set(_ data: Data, for service: String) -> Bool { false }
    func delete(_ service: String) {}
}

@MainActor
struct SecurityHardeningTests {
    private let id = "0123456789abcdef0123456789abcdef"
    private let other = "fedcba9876543210fedcba9876543210"

    private func fresh() -> UserDefaults {
        let name = "sec-\(UUID().uuidString)"
        return UserDefaults(suiteName: name)!
    }

    // 2: Live Activity buttons are bound to their question.
    @Test func liveActivityButtonBoundToItsAnswerID() {
        func r(_ answerID: String) -> AnswerRequest {
            AnswerRequest(host: "H", address: "t1", question: "q", number: 0, label: "Yes", key: "y", answerID: answerID)
        }
        #expect(RemoteAnswer.intentAnswer(r(id), helperVersion: 21, latest: { _, _ in other }) == nil)
        #expect(RemoteAnswer.intentAnswer(r(""), helperVersion: 21, latest: { _, _ in id }) == nil)
        #expect(RemoteAnswer.intentAnswer(r(id), helperVersion: 21, latest: { _, _ in id })?.id == id)
        #expect(RemoteAnswer.intentStale(r(id), latest: { _, _ in other }))
        #expect(!RemoteAnswer.intentStale(r(id), latest: { _, _ in id }))
        #expect(AnswerPromptIntent.authenticationPolicy == .requiresAuthentication)
    }

    // 3: a 401 from the machines read and the answer post go to the recovery path.
    @Test func rejectedAdminCallsRecover() async {
        var recovered = 0
        let heard = await PushRegistration.fetchHeard(secret: "s", get: { _ in (Data(), 401) },
                                                      rejected: { recovered += 1 })
        #expect(heard == nil)
        let sender = RemoteAnswerSender(
            relay: URL(string: "https://relay.test")!, secret: { "s" },
            resolve: { _ in ("M", Data(repeating: 1, count: 64)) }, post: { _ in 401 },
            rejected: { recovered += 1 })
        #expect(await sender.send(machine: "H", answerID: id, choice: .yes) == false)
        #expect(recovered == 2)
    }

    // 4: Keychain items stay on this device; failed writes are reported.
    @Test func keychainWritesThisDeviceOnlyAndReportsFailure() {
        #expect((KeychainSecretStore.accessibility as String) == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))
        let failing = FailingStore()
        #expect(!PushCredentials.setAdmin(.init(credential: "c", relay: "r", token: "t"), failing))
        #expect(!PushCredentials.setHelper(.init(), for: UUID(), failing))
        #expect(PushAlertKey.root(create: true, store: failing) == nil)
        #expect(PushCredentials.setAdmin(.init(credential: "c", relay: "r", token: "t"), MemorySecretStore()))
    }

    // 5: drafts and rules live in a protected file, not in defaults; old values move over.
    @Test func draftsLeaveUserDefaults() throws {
        let d = fresh()
        d.set(["m|a": "old secret draft"], forKey: ReplyDrafts.key)
        #expect(ReplyDrafts.text(for: "m|a", in: d) == "old secret draft")
        #expect(d.object(forKey: ReplyDrafts.key) == nil)
        ReplyDrafts.set("new draft", for: "m|b", in: d)
        #expect(d.object(forKey: ReplyDrafts.key) == nil)
        let store = ProtectedStore.of(d)
        #expect(FileManager.default.fileExists(atPath: store.url(ReplyDrafts.key).path))
        let backup = try store.directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        #expect(backup == true)
        #expect(ReplyDrafts.text(for: "m|b", in: d) == "new draft")
    }

    @Test func approvalRulesLeaveUserDefaults() throws {
        let d = fresh()
        let legacy = try JSONEncoder().encode([ApprovalRule]())
        d.set(legacy, forKey: ApprovalRuleStore.key)
        _ = ApprovalRuleStore.load(d)
        #expect(d.object(forKey: ApprovalRuleStore.key) == nil)
        #expect(FileManager.default.fileExists(atPath: ProtectedStore.of(d).url(ApprovalRuleStore.key).path))
    }

    #if os(iOS)
    // 6: copies stay local and expire.
    @Test func copiesAreLocalAndExpire() {
        let now = Date(timeIntervalSince1970: 1000)
        let options = Pasteboard.options(now: now)
        #expect(options[.localOnly] as? Bool == true)
        #expect(options[.expirationDate] as? Date == now.addingTimeInterval(600))
    }

    // 7: the app switcher snapshot is covered; a moment's interruption isn't.
    @Test func privacyCoverWhenAway() {
        #expect(PrivacyCover.step(.background) == .show)
        #expect(PrivacyCover.step(.inactive) == .wait)
        #expect(PrivacyCover.step(.active) == .hide)
    }
    #endif
}
