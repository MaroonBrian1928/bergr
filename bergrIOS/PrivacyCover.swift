import SwiftUI

extension Notification.Name {
    /// Face ID or Touch ID just succeeded for a key.
    nonisolated static let bergrUnlocked = Notification.Name("bergr.unlocked")
}

/// Covers the window while Bergr is away, so the app switcher's snapshot shows no terminal or chat
/// content. iOS also calls the app inactive for moments nobody left it (a Face ID prompt, a passing
/// system panel): those only cover it when they last.
struct PrivacyCover: ViewModifier {
    enum Step: Equatable { case show, hide, wait }

    @Environment(\.scenePhase) private var scenePhase
    @State private var covered = true
    /// Face ID just succeeded: the rest of this inactive stretch is iOS closing its prompt.
    @State private var unlocked = false

    static let patience: Duration = .milliseconds(700)

    static func step(_ phase: ScenePhase) -> Step {
        switch phase {
        case .active: .hide
        case .inactive: .wait
        default: .show
        }
    }

    func body(content: Content) -> some View {
        content
            .overlay {
                // The background covers in the same update: iOS takes its snapshot right after.
                if scenePhase == .background || (covered && scenePhase != .active) {
                    Rectangle().fill(.regularMaterial).ignoresSafeArea()
                        .overlay { Image(systemName: "lock.fill").font(.largeTitle).foregroundStyle(.secondary) }
                        .accessibilityHidden(true)
                        .transition(.identity)
                }
            }
            .task(id: scenePhase) {
                if scenePhase != .inactive { unlocked = false }
                switch Self.step(scenePhase) {
                case .show: covered = true
                case .hide: covered = false
                case .wait:
                    try? await Task.sleep(for: Self.patience)
                    // SwiftUI's phase can lag behind: ask UIKit before hiding a page someone is reading.
                    if !Task.isCancelled, !unlocked, UIApplication.shared.applicationState != .active { covered = true }
                }
            }
            // iOS says "active" again only seconds after Face ID is done.
            .onReceive(NotificationCenter.default.publisher(for: .bergrUnlocked)) { _ in
                guard scenePhase == .inactive else { return }
                unlocked = true
                covered = false
            }
    }
}
