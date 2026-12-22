import Foundation
import Testing
@testable import bergr

struct NotificationPrefsTests {
    let host = UUID()

    private func allows(_ p: NotificationPrefs, _ kind: AgentNotifier.Kind, _ address: String = "t1", at minute: Int = 12 * 60) -> Bool {
        p.allows(kind: kind, host: host, address: address, minute: minute)
    }

    @Test func defaultsChangeNothing() {
        let p = NotificationPrefs()
        for kind in [AgentNotifier.Kind.needsYou, .finished, .error] {
            #expect(allows(p, kind, at: 3 * 60))
        }
    }

    @Test func stuckAndRenudgeDefaultAndRoundTrip() {
        let defaults = NotificationPrefs().payload(host: nil)
        #expect(defaults["stuckMinutes"] as? Int == 20)
        #expect(defaults["renudgeMinutes"] as? Int == 30)
        let suite = UserDefaults(suiteName: "stuck-\(UUID().uuidString)")!
        var p = NotificationPrefs()
        p.stuckMinutes = 0
        p.renudgeMinutes = 60
        p.save(suite)
        let loaded = NotificationPrefs.load(suite)
        #expect(loaded.stuckMinutes == 0 && loaded.renudgeMinutes == 60)
        #expect(loaded.payload(host: nil)["stuckMinutes"] as? Int == 0)
        suite.set(Data(#"{"needsYou":false}"#.utf8), forKey: NotificationPrefs.storageKey)
        #expect(NotificationPrefs.load(suite).stuckMinutes == 20)
        #expect(NotificationPrefs.load(suite).renudgeMinutes == 30)
    }

    @Test func keepAwakeDefaultsOnAndRoundTrips() throws {
        #expect(NotificationPrefs().keepAwake)
        #expect(NotificationPrefs().payload(host: nil)["keepAwake"] as? Bool == true)
        let suite = UserDefaults(suiteName: "keepawake-\(UUID().uuidString)")!
        var p = NotificationPrefs()
        p.keepAwake = false
        p.save(suite)
        #expect(!NotificationPrefs.load(suite).keepAwake)
        #expect(NotificationPrefs.load(suite).payload(host: nil)["keepAwake"] as? Bool == false)
        // Prefs saved before the setting existed decode with it on.
        suite.set(Data(#"{"needsYou":false,"quietEnabled":true}"#.utf8), forKey: NotificationPrefs.storageKey)
        let old = NotificationPrefs.load(suite)
        #expect(old.keepAwake && !old.needsYou && old.quietEnabled)
    }

    @Test func endDelegatedIsOffUntilTurnedOn() {
        #expect(NotificationPrefs().payload(host: nil)["endDelegated"] as? Bool == false)
        let suite = UserDefaults(suiteName: "enddelegated-\(UUID().uuidString)")!
        suite.set(Data(#"{"needsYou":false}"#.utf8), forKey: NotificationPrefs.storageKey)
        #expect(!NotificationPrefs.load(suite).endDelegated)
        var p = NotificationPrefs()
        p.endDelegated = true
        p.save(suite)
        #expect(NotificationPrefs.load(suite).payload(host: nil)["endDelegated"] as? Bool == true)
    }

    @Test func endDelegatedIsSharedByBothBuilds() {
        let dev = UserDefaults(suiteName: "dev-\(UUID().uuidString)")!, release = UserDefaults(suiteName: "release-\(UUID().uuidString)")!
        let shared = UserDefaults(suiteName: "group-\(UUID().uuidString)")!
        // Turned on while each build kept its own: carried over once, and not by the build that has it off.
        var p = NotificationPrefs()
        p.endDelegated = true
        p.save(release)
        NotificationPrefs.shareEndDelegated(from: dev, to: shared)
        #expect(!NotificationPrefs.load(dev, shared: shared).endDelegated)
        #expect(NotificationPrefs.load(release, shared: shared).endDelegated)
        NotificationPrefs.shareEndDelegated(from: release, to: shared)
        #expect(NotificationPrefs.load(dev, shared: shared).endDelegated)
        // Turned off in either: off in both, and it stays off.
        shared.set(false, forKey: NotificationPrefs.endDelegatedKey)
        NotificationPrefs.shareEndDelegated(from: release, to: shared)
        #expect(!NotificationPrefs.load(release, shared: shared).endDelegated)
    }

    @Test func endDelegatedSaysWhichMachinesTookIt() {
        let say = PushRegistration.endDelegatedSummary
        #expect(say(true, [("studio", "ok 1 33\n"), ("buildbox", "hi\nok 2 34")]) == "On for studio and buildbox.")
        #expect(say(true, [("studio", "ok 1 33"), ("old", "ok 1 31")]) == "On for studio. Needs the helper update first: old.")
        #expect(say(false, [("old", "ok 1 31")]) == "Off for old.")
        #expect(say(true, [("a", "ok 0 33"), ("b", nil)]) == "No helper on a. Couldn't reach b.")
        #expect(say(true, []) == "Saved. Your machines get it when they connect.")
        if let folder = ProcessInfo.processInfo.environment["BERGR_SHOTS"] {
            try? PushRegistration.endDelegatedScript.write(toFile: folder + "/enddelegated.py", atomically: true, encoding: .utf8)
        }
    }

    @Test func kindSwitches() {
        var p = NotificationPrefs()
        p.finished = false
        #expect(!allows(p, .finished))
        #expect(allows(p, .needsYou))
        #expect(allows(p, .error))
        p.needsYou = false
        #expect(!allows(p, .needsYou))
        p.errors = false
        #expect(!allows(p, .error))
    }

    @Test func mutedAgentIsKeyedByMachineAndAddress() {
        var p = NotificationPrefs()
        p.setMuted(true, host: host, address: "t1", name: "Claude")
        #expect(!allows(p, .needsYou, "t1"))
        #expect(allows(p, .needsYou, "t2"))
        #expect(p.allows(kind: .needsYou, host: UUID(), address: "t1", minute: 0))
        p.setMuted(false, host: host, address: "t1", name: "Claude")
        #expect(allows(p, .needsYou, "t1"))
    }

    @Test func quietHoursKeepOnlyNeedsYou() {
        var p = NotificationPrefs()
        p.quietEnabled = true
        p.quietStart = 12 * 60
        p.quietEnd = 14 * 60
        #expect(!allows(p, .finished, at: 13 * 60))
        #expect(!allows(p, .error, at: 12 * 60))
        #expect(allows(p, .needsYou, at: 13 * 60))
        #expect(allows(p, .finished, at: 14 * 60))
        #expect(allows(p, .finished, at: 11 * 60 + 59))
    }

    @Test func quietHoursCrossingMidnight() {
        var p = NotificationPrefs()
        p.quietEnabled = true // 22:00 to 07:00
        #expect(!allows(p, .finished, at: 23 * 60))
        #expect(!allows(p, .finished, at: 0))
        #expect(!allows(p, .finished, at: 6 * 60 + 59))
        #expect(allows(p, .finished, at: 7 * 60))
        #expect(allows(p, .finished, at: 12 * 60))
        #expect(allows(p, .finished, at: 21 * 60 + 59))
        #expect(!allows(p, .finished, at: 22 * 60))
        #expect(allows(p, .needsYou, at: 23 * 60))
    }

    @Test func quietOffMeansNever() {
        var p = NotificationPrefs()
        p.quietEnabled = false
        #expect(allows(p, .finished, at: 23 * 60))
    }

    @Test func minuteUsesTheGivenZone() {
        let noonUTC = Date(timeIntervalSince1970: 1_704_110_400)
        #expect(NotificationPrefs.minute(of: noonUTC, in: TimeZone(secondsFromGMT: 0)!) == 12 * 60)
        #expect(NotificationPrefs.minute(of: noonUTC, in: TimeZone(secondsFromGMT: -5 * 3600)!) == 7 * 60)
    }

    @Test func storageRoundTrips() throws {
        let defaults = try #require(UserDefaults(suiteName: "notifprefs-\(UUID())"))
        #expect(NotificationPrefs.load(defaults) == NotificationPrefs())
        var p = NotificationPrefs()
        p.finished = false
        p.setMuted(true, host: host, address: "t1", name: "Claude")
        p.save(defaults)
        #expect(NotificationPrefs.load(defaults) == p)
    }

    @Test func registrationCarriesPrefsForThatMachineOnly() throws {
        var p = NotificationPrefs()
        p.finished = false
        p.quietEnabled = true
        p.setMuted(true, host: host, address: "t1", name: "Claude")
        p.setMuted(true, host: UUID(), address: "other", name: "Elsewhere")
        let data = PushRegistration.payload(installation: "i", credential: "c", machine: "m", key: Data(count: 64), host: host, prefs: p)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let device = try #require(object["device"] as? [String: Any])
        let prefs = try #require(device["prefs"] as? [String: Any])
        #expect(prefs["kinds"] as? [String: Bool] == ["needs_you": true, "finished": false, "error": true])
        #expect(prefs["muted"] as? [String] == ["t1"])
        #expect(prefs["quiet"] as? [String: Int] == ["start": 22 * 60, "end": 7 * 60])
        #expect(prefs["tz"] as? String == TimeZone.current.identifier)
        #expect(prefs["tz_offset"] is Int)
    }

    @Test func registrationWithoutPrefsHasNoField() throws {
        let data = PushRegistration.payload(installation: "i", credential: "c", machine: "m", key: Data(count: 64))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let device = try #require(object["device"] as? [String: Any])
        #expect(device["prefs"] == nil)
    }

    @Test func quietIsOmittedWhenOff() throws {
        let payload = NotificationPrefs().payload(host: host)
        #expect(payload["quiet"] == nil)
    }
}
