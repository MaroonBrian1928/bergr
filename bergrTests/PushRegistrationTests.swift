import Foundation
import Testing
@testable import bergr

struct PushRegistrationTests {
    @Test func tokenIsLowercaseHex() {
        #expect(PushRegistration.hex(Data([0x00, 0xAB, 0x0F, 0xFF])) == "00ab0fff")
    }

    @Test func payloadIsTheV3HelperEntry() throws {
        let relay = URL(string: "https://relay.example")!
        let key = Data(repeating: 7, count: 64)
        let data = PushRegistration.payload(installation: "inst", credential: "r.s", machine: "m1", key: key,
                                            relay: relay, host: UUID(), prefs: NotificationPrefs(), drop: ["old"])
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["op"] as? String == "add")
        #expect((object["drop"] as? [String])?.contains("old") == true)
        let device = try #require(object["device"] as? [String: Any])
        #expect(Set(device.keys) == ["id", "relay", "credential", "machine", "key", "errors", "alerts", "prefs"])
        #expect(device["id"] as? String == "inst")
        #expect(device["credential"] as? String == "r.s")
        #expect(device["machine"] as? String == "m1")
        #expect(device["key"] as? String == key.base64EncodedString())
        // Never the phone's root or routing key, the token, the v2 secret or names.
        for gone in ["secret", "token", "host_id", "name", "root", "routing"] { #expect(device[gone] == nil) }
        let removed = PushRegistration.removal(installation: "inst")
        let r = try #require(try JSONSerialization.jsonObject(with: removed) as? [String: Any])
        #expect(r["op"] as? String == "remove")
        #expect((r["device"] as? [String: Any])?.keys.sorted() == ["id"])
    }

    @Test func provisioningEntryHoldsNeitherRootNorRoutingKey() throws {
        let store = MemorySecretStore()
        let root = try #require(PushAlertKey.root(create: true, store: store))
        let routing = try #require(PushAlertKey.routing(create: true, store: store))
        let m = PushAlertKey.machineID(routing: routing, host: UUID(), generation: 1)
        let key = PushAlertKey.machineKey(root: root, machine: m)
        let text = String(decoding: PushRegistration.payload(installation: "i", credential: "c", machine: m, key: key), as: UTF8.self)
        for secret in [root, routing] {
            #expect(!text.contains(secret.base64EncodedString()))
            #expect(!text.contains(secret.map { String(format: "%02x", $0) }.joined()))
        }
        #expect(!key.prefix(32).elementsEqual(root) && !key.suffix(32).elementsEqual(routing))
    }

    @Test func legacyDeviceIDIsStableAndHidesToken() {
        #expect(PushRegistration.legacyDeviceID(token: "ab12") == PushRegistration.legacyDeviceID(token: "ab12"))
        #expect(PushRegistration.legacyDeviceID(token: "ab12").count == 16)
    }

    @Test func tokenChangeQueuesDeletionOfTheOldCredential() async {
        let store = MemorySecretStore()
        let host = UUID()
        PushCredentials.setAdmin(.init(credential: "route.old", relay: "https://relay.example", token: "aa"), store)
        PushCredentials.setHelper(.init(generation: 3, credential: "h.c", machine: "m"), for: host, store)
        #expect(PushCredentials.adopt(token: "aa", relay: "https://relay.example", store: store))
        #expect(PushCredentials.pendingDeletes(store).isEmpty)
        #expect(!PushCredentials.adopt(token: "bb", relay: "https://relay.example", store: store))
        #expect(PushCredentials.pendingDeletes(store) == [.init(relay: "https://relay.example", credential: "route.old")])
        #expect(PushCredentials.admin(store) == nil)
        #expect(PushCredentials.helper(host, store) == .init(generation: 3))
        // Kept until the relay confirms.
        await PushRegistration.flushDeletes(store: store, send: { _ in nil })
        #expect(PushCredentials.pendingDeletes(store).count == 1)
        nonisolated(unsafe) var sent: URLRequest?
        await PushRegistration.flushDeletes(store: store, send: { sent = $0; return 204 })
        #expect(sent?.httpMethod == "DELETE")
        #expect(sent?.url?.absoluteString == "https://relay.example/v1/register")
        #expect(sent?.value(forHTTPHeaderField: "Authorization") == "Bearer route.old")
        #expect(PushCredentials.pendingDeletes(store).isEmpty)
    }

    @Test func v2LeftoversAreDeleted() throws {
        let store = MemorySecretStore([PushAlertKey.legacyKeychainService: Data(count: 64)])
        let defaults = try #require(UserDefaults(suiteName: "PushV2Cleanup.\(UUID())"))
        let group = try #require(UserDefaults(suiteName: "PushV2CleanupGroup.\(UUID())"))
        defaults.set(["token": "t", "secret": "s"], forKey: PushCredentials.legacySecretKey)
        group.set(Data(count: 64), forKey: PushAlertKey.legacyDefaultsKey)
        #expect(PushCredentials.migrateFromV2(store: store, defaults: defaults, group: group))
        #expect(defaults.object(forKey: PushCredentials.legacySecretKey) == nil)
        #expect(group.object(forKey: PushAlertKey.legacyDefaultsKey) == nil)
        #expect(store.get(PushAlertKey.legacyKeychainService) == nil)
        #expect(!PushCredentials.migrateFromV2(store: store, defaults: defaults, group: group))
    }

    @Test func installationIDIsRandomAndPersisted() throws {
        let defaults = try #require(UserDefaults(suiteName: "PushInstallation.\(UUID())"))
        let id = PushCredentials.installationID(defaults)
        #expect(id.count == 32 && PushCredentials.installationID(defaults) == id)
    }

    @Test func commandEncodesScriptAndPayload() throws {
        let payload = Data("{\"x\":1}".utf8)
        let command = PushRegistration.command(payload: payload)
        #expect(command.command == #"python3 -I -c "import sys;exec(sys.stdin.buffer.readline())""#)
        let parts = String(decoding: try #require(command.input), as: UTF8.self).split(separator: "'")
        let script = try #require(Data(base64Encoded: String(parts[5])))
        #expect(String(decoding: script, as: UTF8.self) == PushRegistration.mergeScript)
        #expect(Data(base64Encoded: String(parts[3])) == payload)
    }

    @MainActor @Test func parsesVersionLine() {
        #expect(PushRegistration.version(in: "import os\nVERSION = 7\nx = 1") == 7)
        #expect(PushRegistration.version(in: "# VERSION = 3\n") == nil)
        #expect((PushRegistration.bundledVersion ?? 0) >= 1)
    }

    @Test func declineSetRoundTrips() throws {
        let defaults = try #require(UserDefaults(suiteName: "PushRegistrationTests.\(UUID())"))
        let a = UUID(), b = UUID()
        #expect(PushRegistration.declinedHosts(defaults).isEmpty)
        PushRegistration.setDeclined(true, host: a, defaults: defaults)
        PushRegistration.setDeclined(true, host: b, defaults: defaults)
        #expect(PushRegistration.declinedHosts(defaults) == [a.uuidString, b.uuidString])
        PushRegistration.setDeclined(false, host: a, defaults: defaults)
        #expect(PushRegistration.declinedHosts(defaults) == [b.uuidString])
    }

    @Test func installerCommandCarriesInstallerAndArgsOnStdin() throws {
        let script = String(repeating: "x", count: 200_000)
        let command = PushRegistration.installerCommand(installer: "print(1)", op: "install", script: script)
        // The script must not ride on the command line: Linux caps one argument at 128 KB.
        #expect(command.command == #"python3 -I -c "import sys;exec(sys.stdin.buffer.readline())""#)
        let line = String(decoding: try #require(command.input), as: UTF8.self)
        let parts = line.split(separator: "'")
        #expect(String(decoding: try #require(Data(base64Encoded: String(parts[parts.count - 2]))), as: UTF8.self) == "print(1)")
        let args = try #require(Data(base64Encoded: String(parts[3])))
        let object = try #require(try JSONSerialization.jsonObject(with: args) as? [String: String])
        #expect(object == ["op": "install", "script": script])
    }

    @Test func unsupportedReasons() {
        let windows = "Windows isn't supported yet"
        #expect(PushRegistration.unsupportedReason(uname: "Linux", hasPython: true) == nil)
        #expect(PushRegistration.unsupportedReason(uname: "Darwin", hasPython: true) == nil)
        #expect(PushRegistration.unsupportedReason(uname: nil, hasPython: true) == windows)
        #expect(PushRegistration.unsupportedReason(uname: "MINGW64_NT-10.0", hasPython: true) == windows)
        #expect(PushRegistration.unsupportedReason(uname: "Linux", hasPython: false) == "python3 isn't installed")
        let parsed = PushRegistration.parseProbe("Linux\n__python3__\n")
        #expect(parsed.uname == "Linux" && parsed.hasPython)
        #expect(PushRegistration.parseProbe("'uname' is not recognized as a command").uname == nil)
    }

    @Test func windowsProbeAndTestCommands() {
        let py = #"cmd /d /v:on /s /c "set PATH=%LOCALAPPDATA%\Programs\Python\Python313;%PATH%&& set P=python.exe& where /q py.exe&& set P=py.exe -3& !P! "#
        #expect(PushRegistration.probeCommand(windows: true) == .init(command: py + #"-V 2>&1""#))
        #expect(PushRegistration.testCommand(windows: true)
            == .init(command: py + #"-I %LOCALAPPDATA%\bergr\bergr-notify.py --test 2>&1""#))
        #expect(PushRegistration.testCommand(windows: false).command == "python3 -I ~/.local/bin/bergr-notify --test 2>&1")
        #expect(PushRegistration.autoApprovalsCommand(windows: true).command
            == #"cmd /d /s /c "type %USERPROFILE%\.config\bergr\auto-approvals.json 2>nul""#)
        #expect(PushRegistration.windowsUnsupportedReason("Python 3.13.16\r\n") == nil)
        #expect(PushRegistration.windowsUnsupportedReason("'python.exe' is not recognized") == "Python 3 isn't installed")
    }

    /// Windows: the code goes on stdin (cmd lines stop at 8191 characters); the line is short and
    /// free of `$` and inner quotes so PowerShell and cmd pass it alike.
    @Test func windowsRegisterAndInstallSendCodeOnStdin() throws {
        let payload = Data("{\"x\":1}".utf8)
        let register = PushRegistration.command(payload: payload, windows: true)
        let stage1 = #"-I -c S=__import__('sys');exec(S.stdin.buffer.readline())""#
        #expect(register.command == PushRegistration.windowsPython + stage1)
        let line = String(decoding: try #require(register.input), as: UTF8.self)
        #expect(line == "import base64,sys;sys.argv=['-c','\(payload.base64EncodedString())'];exec(base64.b64decode('"
            + Data(PushRegistration.mergeScript.utf8).base64EncodedString() + "'))\n")
        let script = String(repeating: "x = 1\n", count: 20_000) + "VERSION = 22\n"
        let install = PushRegistration.installerCommand(installer: "print(1)", op: "install", script: script, windows: true)
        #expect(install.command.count < 8191 && !install.command.contains("$"))
        #expect(install.command == PushRegistration.windowsPython + stage1)
        #expect(String(decoding: try #require(install.input), as: UTF8.self).contains(Data("print(1)".utf8).base64EncodedString()))
        #expect(PushRegistration.command(payload: payload).input != nil)
    }

}

@MainActor
struct HelperBatchTests {
    private func row(_ id: UUID = UUID(), _ installed: Int? = 20) -> HelperBatch.Row {
        HelperBatch.Row(id: id, name: "m", installed: installed, target: 22)
    }

    @Test func collectsDedupesAndSkipsDeclined() {
        var batch = HelperBatch()
        let a = UUID(), b = UUID()
        let r1 = batch.offer(row(a), declined: [])
        let r2 = batch.offer(row(a, 21), declined: [])
        let r3 = batch.offer(row(b), declined: [b.uuidString])
        #expect(r1 && !r2 && !r3)
        #expect(batch.rows.count == 1 && batch.rows[0].installed == 21)
    }

    @Test func showsOnceAfterSettlingAndTakesLateJoiners() {
        var batch = HelperBatch()
        batch.present()
        #expect(!batch.isPresented)  // nothing to do: silent
        batch.offer(row(), declined: [])
        #expect(!batch.isPresented)  // waits for the settle window
        batch.present()
        #expect(batch.isPresented)
        let late = batch.offer(row(), declined: [])
        #expect(late)  // joins while the sheet is up
        let declined = batch.notNow()
        #expect(declined.count == 2)
        let after = batch.offer(row(), declined: [])
        #expect(!after)  // after: next launch
        batch.present()
        #expect(!batch.isPresented)
    }

    @Test func notNowDeclinesAllAndToggledOffDeclinesOne() {
        var batch = HelperBatch()
        let a = UUID(), b = UUID()
        batch.offer(row(a), declined: [])
        batch.offer(row(b, nil), declined: [])
        batch.present()
        batch.setSelected(b, false)
        let plan = batch.updateAll()
        #expect(plan.install == [a] && plan.decline == [b])
        let duringRun = batch.offer(row(), declined: [])
        #expect(!duringRun)
        #expect(!batch.finished)
        batch.setState(a, .done)
        #expect(batch.finished)

        let defaults = UserDefaults(suiteName: "helper-batch-\(UUID())")!
        var other = HelperBatch()
        other.offer(row(a), declined: [])
        other.offer(row(b), declined: [])
        for id in other.notNow() { PushRegistration.setDeclined(true, host: id, defaults: defaults) }
        #expect(PushRegistration.declinedHosts(defaults) == [a.uuidString, b.uuidString])
    }

    @Test func oneTestAlertForTheBatch() {
        var batch = HelperBatch()
        let a = UUID(), b = UUID()
        let c1 = batch.claimTest(a), c2 = batch.claimTest(b), c3 = batch.claimTest(a)
        #expect(c1 && !c2 && !c3)
        #expect(batch.testHost == a)
    }
}

struct SentImagesTests {
    @Test func splitsPathsFromWords() {
        let path = "/tmp/bergr-images/8056fc8c-109a-483a-b686-ba1283a89934.jpg"
        let parts = SentImages.split("\(path) Test")
        #expect(parts.paths == [path])
        #expect(parts.text == "Test")
        #expect(SentImages.split("\(path) \(path)").text.isEmpty)
        #expect(SentImages.split("no images here").paths.isEmpty)
        #expect(SentImages.split("/tmp/bergr-images/x.jpg").paths.isEmpty)
    }
}
