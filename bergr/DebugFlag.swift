import Foundation

/// A launch-argument switch (`-bergr.<name> YES`) for screenshots and tests. Always off in Release,
/// so App Store builds can't be steered by launch arguments.
nonisolated func debugFlag(_ key: String) -> Bool {
    #if DEBUG
    UserDefaults.standard.bool(forKey: key)
    #else
    false
    #endif
}
