import SwiftUI
import UIKit

/// Keeps the phone's navigation stack and the app's idea of what's open together. When a page is
/// opened or closed while another still animates, SwiftUI can drop a page's content while UIKit
/// keeps its page (iOS 27.0): the title over an empty screen, until Back is tapped once more.
@MainActor
final class PhoneStackGuard {
    fileprivate(set) weak var controller: UINavigationController?
    private var check: Task<Void, Never>?

    var animating: Bool { controller?.transitionCoordinator != nil }

    /// Waits for a running push or pop to end (a finger may be holding it), at most `limit`.
    func settled(limit: Duration = .seconds(2)) async {
        let end = ContinuousClock.now + limit
        while animating, ContinuousClock.now < end, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// After the open pages changed to `depth` above the list: takes off pages left over from before.
    func expect(depth: Int) {
        check?.cancel()
        check = Task { [weak self] in
            for wait in [0.6, 0.8, 1.6] {
                try? await Task.sleep(for: .seconds(wait))
                await self?.settled()
                guard !Task.isCancelled, let controller = self?.controller, controller.transitionCoordinator == nil else { continue }
                let pages = controller.viewControllers
                if pages.count > depth + 1 { controller.popToViewController(pages[depth], animated: false) }
            }
        }
    }
}

/// Finds the navigation controller for the guard, from the list at its root.
struct PhoneStackFinder: UIViewControllerRepresentable {
    let stack: PhoneStackGuard

    final class Finder: UIViewController {
        var stack: PhoneStackGuard?
        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            find()
        }
        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            find()
        }
        private func find() { if let navigationController { stack?.controller = navigationController } }
    }

    func makeUIViewController(context: Context) -> Finder {
        let finder = Finder()
        finder.stack = stack
        finder.view.isUserInteractionEnabled = false
        return finder
    }

    func updateUIViewController(_ finder: Finder, context: Context) {}
}
