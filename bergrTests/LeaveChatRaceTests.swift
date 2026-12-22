import HerdrKit
import SwiftUI
import Testing
import UIKit
@testable import bergr

/// Closing and reopening a chat at any moment of the push and pop animations: the page on top always
/// matches what the app thinks is open (never an emptied chat page).
/// Inside `ChatRenderTests` so they never run together: that one counts redraws app-wide.
extension ChatRenderTests {
@MainActor
@Suite(.serialized)
struct LeaveChatRaceTests {
    final class Rig {
        let window: UIWindow
        let hosts: HostStore
        init() throws {
            hosts = HostStore(defaults: UserDefaults(suiteName: "leave-\(UUID().uuidString)")!, isolated: true)
            let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(rootView: RootView(store: hosts).environment(hosts).environment(KeyLibrary()))
            window.makeKeyAndVisible()
        }
        func close() {
            window.isHidden = true
            window.rootViewController = nil
        }
        func nav(_ vc: UIViewController? = nil) -> UINavigationController? {
            guard let vc = vc ?? window.rootViewController else { return nil }
            if let nav = vc as? UINavigationController { return nav }
            for child in vc.children { if let found = nav(child) { return found } }
            return nil
        }
        func open(_ host: Int = 0, _ address: String = "t21") {
            NotificationCenter.default.post(name: RestartCommand.openTerminal, object: nil,
                                            userInfo: ["host": hosts.hosts[host].id, "address": address])
        }
        static func has(_ view: UIView, _ id: String) -> Bool {
            view.accessibilityIdentifier == id || view.subviews.contains { has($0, id) }
        }
        static func count(_ view: UIView) -> Int { 1 + view.subviews.reduce(0) { $0 + count($1) } }
        var state: String {
            guard let nav = nav(), let top = nav.topViewController else { return "no nav" }
            return "depth \(nav.viewControllers.count) views \(Self.count(top.view)) field \(Self.has(top.view, "reply-field")) title \(top.navigationItem.title ?? "-")"
        }
    }

    static func ms(_ n: Int) async { try? await Task.sleep(for: .milliseconds(n)) }

    /// Another chat opened just as one closes used to come up as an empty page.
    @Test(arguments: [0, 5, 10, 30]) func openedWhileClosing(_ delay: Int) async throws {
        let rig = try Rig()
        defer { rig.close() }
        await Self.ms(2500)
        rig.open(0, "t1"); await Self.ms(1400)
        #expect(rig.nav()?.viewControllers.count == 2)
        rig.nav()?.popViewController(animated: true)
        if delay > 0 { await Self.ms(delay) }
        rig.open(0, "t3"); await Self.ms(2000)
        let top = try #require(rig.nav()?.topViewController)
        #expect(rig.nav()?.viewControllers.count == 2)
        #expect(Rig.count(top.view) > 2, "\(rig.state)")
    }

    /// Two asked for while a page moves: the later one opens, whichever wait ends last.
    @Test func theLatestOpenWins() async throws {
        let rig = try Rig()
        defer { rig.close() }
        await Self.ms(2500)
        rig.open(0, "t1"); await Self.ms(1400)
        rig.nav()?.popViewController(animated: true)
        await Self.ms(30)
        rig.open(0, "t1"); rig.open(0, "t5"); await Self.ms(2000)
        #expect(rig.nav()?.viewControllers.count == 2)
        #expect(rig.nav()?.topViewController?.navigationItem.title != "claude", "\(rig.state)")
    }

    /// A closed chat's page that stays behind, without its content, is taken away.
    @Test func leftOverPageGoes() async throws {
        let rig = try Rig()
        defer { rig.close() }
        await Self.ms(2500)
        rig.open(0, "t1"); await Self.ms(1400)
        let nav = try #require(rig.nav()), page = try #require(nav.topViewController)
        nav.popViewController(animated: false)
        await Self.ms(300)
        nav.setViewControllers([nav.viewControllers[0], page], animated: false)
        #expect(nav.viewControllers.count == 2)
        await Self.ms(3500)
        #expect(nav.viewControllers.count == 1, "\(rig.state)")
        // And chats still open and close.
        rig.open(0, "t1"); await Self.ms(1500)
        #expect(nav.viewControllers.count == 2 && Rig.count(nav.topViewController!.view) > 2, "\(rig.state)")
        nav.popViewController(animated: true); await Self.ms(1500)
        #expect(nav.viewControllers.count == 1)
    }
}
}
