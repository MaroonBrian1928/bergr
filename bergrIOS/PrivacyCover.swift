import SwiftUI

/// Covers the window while the scene isn't active, so the app switcher's snapshot shows no
/// terminal or chat content.
struct PrivacyCover: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase

    static func covers(_ phase: ScenePhase) -> Bool { phase != .active }

    func body(content: Content) -> some View {
        content.overlay {
            if Self.covers(scenePhase) {
                Rectangle().fill(.regularMaterial).ignoresSafeArea()
                    .overlay { Image(systemName: "lock.fill").font(.largeTitle).foregroundStyle(.secondary) }
                    .accessibilityHidden(true)
            }
        }
    }
}
