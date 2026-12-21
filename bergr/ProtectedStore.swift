import Foundation

/// Small pieces of sensitive text (reply drafts, approval rules' commands) kept out of
/// UserDefaults: one file per key in Application Support, protected until the first unlock and
/// excluded from backups. Values still in the given defaults are moved over on first read.
nonisolated struct ProtectedStore: Sendable {
    let directory: URL

    /// Where it keeps files for these defaults: Application Support for `.standard`; a fresh
    /// temporary folder, remembered in the defaults, for any other (tests).
    static func of(_ defaults: UserDefaults) -> ProtectedStore {
        if defaults === UserDefaults.standard {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            return ProtectedStore(directory: base.appendingPathComponent("Protected", isDirectory: true))
        }
        let pathKey = "bergr.protectedStore.path"
        if let path = defaults.string(forKey: pathKey) { return ProtectedStore(directory: URL(fileURLWithPath: path)) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bergr-protected-\(UUID().uuidString)")
        defaults.set(dir.path, forKey: pathKey)
        return ProtectedStore(directory: dir)
    }

    func url(_ key: String) -> URL { directory.appendingPathComponent(key + ".json") }

    private func prepare() {
        var dir = directory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
    }

    func data(_ key: String, migrating defaults: UserDefaults) -> Data? {
        if let legacy = defaults.object(forKey: key) {
            let data = (legacy as? Data) ?? (try? JSONSerialization.data(withJSONObject: legacy))
            if let data, set(data, key) { defaults.removeObject(forKey: key) }
        }
        return try? Data(contentsOf: url(key))
    }

    @discardableResult
    func set(_ data: Data?, _ key: String) -> Bool {
        guard let data else { try? FileManager.default.removeItem(at: url(key)); return true }
        prepare()
        var file = url(key)
        do {
            #if os(iOS)
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: file, options: [.atomic])
            #endif
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? file.setResourceValues(values)
            return true
        } catch {
            return false
        }
    }

    func dictionary(_ key: String, migrating defaults: UserDefaults) -> [String: String] {
        data(key, migrating: defaults).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }

    func setDictionary(_ value: [String: String], _ key: String) {
        set(value.isEmpty ? nil : try? JSONEncoder().encode(value), key)
    }
}
