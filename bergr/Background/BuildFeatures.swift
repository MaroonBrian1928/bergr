import Foundation

/// Features only Debug builds have. Release leaves out "Bergr stays running" (a location session
/// kept only to stay running, which App Review rejects) and the Live Activity, so what the App
/// Store build does matches its privacy answers. Release's Info.plist leaves out their keys too.
nonisolated enum BuildFeatures {
    #if DEBUG
    static let stayRunning = true
    static let liveActivity = true
    #else
    static let stayRunning = false
    static let liveActivity = false
    #endif
}
