// Modified for Bergr, 2026, from Hirte (Apache-2.0). See the git history for all changes.
import Foundation
import HerdrKit
import Testing
import UIKit
@testable import bergr

@MainActor
struct ThemeTests {
    @Test func bundledThemesLoad() {
        // More than the built-in fallback: themes.json is in the app and decodes.
        #expect(TerminalTheme.all.count > 1)
        #expect(!TerminalTheme.darkThemes.isEmpty)
        #expect(!TerminalTheme.lightThemes.isEmpty)
    }

    @Test func everyThemeHasSixteenColors() {
        for theme in TerminalTheme.all {
            #expect(theme.ansi.count == 16, "\(theme.id)")
        }
    }

    @Test func defaultsExistAndUnknownIdsFallBack() {
        #expect(TerminalTheme.find(TerminalTheme.defaultDark, dark: true).id == TerminalTheme.defaultDark)
        #expect(TerminalTheme.find(TerminalTheme.defaultLight, dark: false).id == TerminalTheme.defaultLight)
        #expect(TerminalTheme.find("no-such-theme", dark: true).id == TerminalTheme.defaultDark)
        // A dark theme's id asked for as light falls back to the light default.
        #expect(TerminalTheme.find(TerminalTheme.defaultDark, dark: false).id == TerminalTheme.defaultLight)
    }
}

@MainActor
struct HostTests {
    @Test func subtitleShowsPortOnlyWhenNotDefault() {
        var host = Host(name: "Mini", target: SSHTarget(host: "mini.local", username: "pavel"))
        #expect(host.subtitle == "pavel@mini.local")
        host.target.port = 2222
        #expect(host.subtitle == "pavel@mini.local:2222")
    }

    @Test func hostsSavedBeforeTheDemoExistedStillDecode() throws {
        let json = #"[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"Mini","target":{"host":"mini.local","port":22,"username":"pavel"}}]"#
        let hosts = try JSONDecoder().decode([Host].self, from: Data(json.utf8))
        #expect(hosts.first?.isDemo == false)
    }

    @Test func isolatedLaunchIgnoresSharedHostsAndCredentials() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let real = Host(name: "studio", target: SSHTarget(host: "example.invalid", username: "demo"))
        let original = try JSONEncoder().encode([real])
        defaults.set(original, forKey: SharedSettings.hostsKey)
        let store = HostStore(defaults: defaults, isolated: true) { _ in Issue.record("Revoked a credential") }
        store.save(real)
        store.reload()
        #expect(store.hosts.count == 3 && store.hosts.allSatisfy(\.isDemo))
        #expect(store.hosts.first?.rowID("t3") != real.rowID("t3"))
        let sessions = SessionStore(isolated: true)
        let session = sessions.session(for: try #require(store.hosts.first))
        #expect(sessions.canRecordDemo(hosts: store))
        #expect(!SessionStore(isolated: false).canRecordDemo(hosts: store))
        #expect(!sessions.canRecordDemo(hosts: HostStore(defaults: defaults)))
        let keys = KeyLibrary(isolated: true)
        #expect(keys.keys.isEmpty)
        #expect(keys.generate(label: "demo", requireBiometry: false) == nil)
        let push = PushRegistration(isolated: true)
        push.run(sessions: sessions) { Issue.record("Demo migrated Keychain credentials") }
        PushRegistration(isolated: false).run(sessions: sessions) { Issue.record("Demo sessions reached push startup") }
        push.didRegister(token: Data([1]))
        await push.checkHelper(on: session)
        let heard = await PushRegistration.fetchHeard(secret: "sample", isolated: true, get: { _ in
            Issue.record("Demo contacted the relay")
            return nil
        })
        #expect(heard == nil)
        #expect(push.sessions == nil && push.deviceToken == nil && push.relaySecret == nil)
        #expect(!push.enabled && push.helperState.isEmpty)
        store.resetDemo()
        #expect(store.hosts.allSatisfy { $0.id != session.host.id })
        #expect(defaults.data(forKey: SharedSettings.hostsKey) == original)
    }

    @Test func mixedHostsKeepHistoryAndRestorationSeparate() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var revoked: [UUID] = []
        let store = HostStore(defaults: defaults) { revoked.append($0) }
        let real = Host(name: "studio", target: SSHTarget(host: "example.invalid", username: "demo"))
        store.save(real)
        let demo = store.addDemo()
        let sessions = SessionStore(isolated: false)
        _ = sessions.session(for: demo)
        #expect(LiveActivityController.realMachines(in: sessions).isEmpty)
        _ = sessions.session(for: real)
        #expect(LiveActivityController.realMachines(in: sessions).map(\.host) == [real.id])
        DemoChat.seed(machine: demo.historyID)
        func points(_ host: Host) -> [UsageHistory.Entry] {
            UsageHistory.shared.entries(key: UsageHistory.key(machine: host.historyID, agent: "claude", kind: "session"), since: .distantPast)
        }
        #expect(!points(demo).isEmpty && points(real).isEmpty)
        let simulated = UsageReading(id: demo.rowID("t1"), machine: demo.name, agent: .claude,
                                     running: true, usage: DemoChat.usage(address: "t1", agent: .claude),
                                     hostKey: demo.historyID)
        let history = UsageHistory(url: nil)
        #expect(!history.record([simulated]))
        #expect(UsageSnapshot.make(readings: [simulated], history: history).windows.isEmpty)
        var collision = real
        collision.id = demo.id
        let imported = MachinesExport(machines: [collision], hostKeys: [:])
        #expect(imported.apply(to: store, knownKeys: [], fallbackKey: nil, defaults: defaults) == 0)
        defaults.set(real.id.uuidString, forKey: "selectedHost")
        let pane = RootView.Pane(host: real.id, address: "t3")
        defaults.set(try JSONEncoder().encode(pane), forKey: "openPane")
        #expect(RootView.restoredPane(store: HostStore(defaults: defaults), defaults: defaults) == pane)
        let saved = try #require(defaults.data(forKey: SharedSettings.hostsKey))
        defaults.set(try JSONEncoder().encode([real, Host.makeDemo()]), forKey: SharedSettings.hostsKey)
        store.reload()
        #expect(store.hosts.filter(\.isDemo).map(\.id).first == demo.id)
        defaults.set(saved, forKey: SharedSettings.hostsKey)
        store.delete(at: [1])
        #expect(revoked.isEmpty && points(demo).isEmpty)
        store.delete(at: [0])
        #expect(revoked == [real.id])
        #expect(RootView.restoredPane(store: store, defaults: defaults) == nil)
    }

    @Test func storePersistsAndAddsTheDemoOnce() throws {
        let suite = "bergrTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = HostStore(defaults: defaults)
        store.save(Host(name: "Mini", target: SSHTarget(host: "mini.local", username: "pavel")))
        let demo = store.addDemo()
        #expect(store.addDemo().id == demo.id)

        let data = try #require(defaults.data(forKey: SharedSettings.hostsKey))
        #expect(try JSONDecoder().decode([Host].self, from: data).map(\.name) == ["Mini"])
        store.reload()
        #expect(store.hosts.count == 4)
        let reloaded = HostStore(defaults: defaults)
        #expect(reloaded.hosts.map(\.name) == ["Mini"])
        #expect(!reloaded.hasDemo)
    }
}

struct AgeTests {
    @Test func shortAgesLikeHerdrApp() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func age(_ seconds: TimeInterval) -> String { Terminal.shortAge(now.addingTimeInterval(-seconds), now: now) }
        #expect(age(59) == "now")
        #expect(age(-30) == "now")  // the machine's clock is ahead
        #expect(age(60) == "1m")
        #expect(age(47 * 60 + 59) == "47m")
        #expect(age(3 * 3600) == "3h")
        #expect(age(23 * 3600 + 3599) == "23h")
        #expect(age(2 * 86_400) == "2d")
    }
}

@MainActor
struct ArrowStickTests {
    private func key(_ dx: CGFloat, _ dy: CGFloat, current: TerminalKey? = nil) -> TerminalKey? {
        ArrowStick.reading(dx: dx, dy: dy, current: current)?.key
    }

    @Test func deadZoneGivesNoKey() {
        #expect(ArrowStick.reading(dx: 0, dy: 0, current: nil) == nil)
        #expect(ArrowStick.reading(dx: 10, dy: -10, current: .right) == nil)
    }

    @Test func furthestAxisPicksTheKey() {
        #expect(key(30, 5) == .right)
        #expect(key(-30, 5) == .left)
        #expect(key(5, -30) == .up)
        #expect(key(5, 30) == .down)
    }

    @Test func diagonalsKeepTheCurrentAxis() {
        // Slightly more vertical, but going sideways already: stays sideways.
        #expect(key(30, 34, current: .right) == .right)
        #expect(key(30, 34) == .down)
        // Clearly vertical now: switches.
        #expect(key(20, 40, current: .right) == .down)
        // Crossing over to the other side switches direction on the same axis.
        #expect(key(-30, 0, current: .right) == .left)
    }

    @Test func distancePicksTheSpeed() {
        #expect(ArrowStick.reading(dx: 30, dy: 0, current: nil)?.speed == .slow)
        #expect(ArrowStick.reading(dx: ArrowStick.flowDistance, dy: 0, current: nil)?.speed == .flow)
        #expect(ArrowStick.reading(dx: 0, dy: -ArrowStick.fastDistance, current: nil)?.speed == .fast)
    }

    /// Renders the pad in each mode, over light and dark text, into BERGR_SHOTS, to look at.
    @Test func arrowPadRenders() throws {
        guard let folder = ProcessInfo.processInfo.environment["BERGR_SHOTS"] else { return }
        let windows = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }
        let window = try #require(windows.first)
        let modes: [(String, ArrowPadView.Mode)] = [
            ("idle", .idle), ("press-left", .press(.left)),
            ("slow-left-0", .repeating(.left, .slow, step: 0)), ("flow-up-1", .repeating(.up, .flow, step: 1)),
            ("fast-right", .repeating(.right, .fast, step: 0)),
        ]
        for dark in [true, false] {
            let backdrop = UILabel(frame: CGRect(x: 0, y: 0, width: 130, height: 130))
            backdrop.numberOfLines = 0
            backdrop.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            backdrop.text = String(repeating: "~/src $ git status -sb ", count: 12)
            backdrop.backgroundColor = dark ? UIColor(white: 0.12, alpha: 1) : UIColor(white: 0.98, alpha: 1)
            backdrop.textColor = dark ? .white : .black
            let pad = ArrowPadView()
            pad.dark = dark
            pad.frame.origin = CGPoint(x: 23, y: 23)
            backdrop.addSubview(pad)
            window.addSubview(backdrop)
            defer { backdrop.removeFromSuperview() }
            for (name, mode) in modes {
                pad.mode = mode
                let image = UIGraphicsImageRenderer(bounds: backdrop.bounds).image { _ in
                    backdrop.drawHierarchy(in: backdrop.bounds, afterScreenUpdates: true)
                }
                let file = "arrow-pad-\(dark ? "dark" : "light")-\(name).png"
                try image.pngData()?.write(to: URL(fileURLWithPath: folder).appendingPathComponent(file))
            }
        }
    }
}

@MainActor
struct TerminalTextInputTests {
    /// The keyboard stops repeating a held delete when it finds nothing before the cursor.
    @Test func thereIsAlwaysACharacterBeforeTheCursor() throws {
        let view = TerminalCanvasView()
        let cursor = try #require(view.selectedTextRange).start
        let before = try #require(view.position(from: cursor, offset: -1))
        let range = try #require(view.textRange(from: before, to: cursor))
        #expect(view.text(in: range)?.isEmpty == false)
    }
}
