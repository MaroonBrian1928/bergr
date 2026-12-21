import Foundation

/// The phone's push relay credentials (protocol v3, docs/push-v3.md), all in the Keychain: the
/// admin credential, each machine's helper credential and generation, and DELETE /v1/register
/// calls still owed to the relay for credentials this phone replaced.
nonisolated enum PushCredentials {
    struct Admin: Codable, Equatable, Sendable {
        var credential: String
        var relay: String
        /// The APNs token it was registered for.
        var token: String
    }

    struct Helper: Codable, Equatable, Sendable {
        /// Starts at 1; +1 each time the machine's credential is revoked.
        var generation: Int = 1
        var credential: String?
        /// The m the credential was issued for.
        var machine: String?
    }

    struct PendingDelete: Codable, Equatable, Sendable {
        var relay: String
        var credential: String
    }

    /// A DELETE /v1/helpers {machine} still owed to the relay (with the admin credential).
    struct PendingHelperDelete: Codable, Equatable, Sendable {
        var relay: String
        var credential: String
        var machine: String
    }

    static let adminService = "dev.bergr.push.v3.admin"
    static let helpersService = "dev.bergr.push.v3.helpers"
    static let deletesService = "dev.bergr.push.v3.pendingDeletes"
    static let helperDeletesService = "dev.bergr.push.v3.pendingHelperDeletes"
    static let installationKey = "bergr.push.v3.installation"
    static let migratedKey = "bergr.push.v3.migrated"
    /// Where v2 kept its relay secret (UserDefaults).
    static let legacySecretKey = "bergr.push.secret"

    private static func load<T: Decodable>(_ type: T.Type, _ service: String, _ store: SecretStore) -> T? {
        store.get(service).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    /// False when the Keychain refused the write (callers mustn't report success then).
    @discardableResult
    private static func save<T: Encodable>(_ value: T?, _ service: String, _ store: SecretStore) -> Bool {
        guard let value else { store.delete(service); return true }
        guard let data = try? JSONEncoder().encode(value) else { return false }
        return store.set(data, for: service)
    }

    /// Every Keychain item push keeps, for the accessibility migration.
    static var allServices: [String] {
        [adminService, helpersService, deletesService, helperDeletesService,
         PushAlertKey.rootService, PushAlertKey.routingService]
    }

    static func admin(_ store: SecretStore = KeychainSecretStore.shared) -> Admin? { load(Admin.self, adminService, store) }
    @discardableResult
    static func setAdmin(_ admin: Admin?, _ store: SecretStore = KeychainSecretStore.shared) -> Bool {
        save(admin, adminService, store)
    }

    static func helpers(_ store: SecretStore = KeychainSecretStore.shared) -> [String: Helper] {
        load([String: Helper].self, helpersService, store) ?? [:]
    }
    @discardableResult
    static func setHelpers(_ helpers: [String: Helper], _ store: SecretStore = KeychainSecretStore.shared) -> Bool {
        save(helpers.isEmpty ? nil : helpers, helpersService, store)
    }

    static func helper(_ host: UUID, _ store: SecretStore = KeychainSecretStore.shared) -> Helper {
        helpers(store)[host.uuidString] ?? Helper()
    }
    @discardableResult
    static func setHelper(_ helper: Helper?, for host: UUID, _ store: SecretStore = KeychainSecretStore.shared) -> Bool {
        var all = helpers(store)
        all[host.uuidString] = helper
        return setHelpers(all, store)
    }

    static func pendingDeletes(_ store: SecretStore = KeychainSecretStore.shared) -> [PendingDelete] {
        load([PendingDelete].self, deletesService, store) ?? []
    }
    @discardableResult
    static func setPendingDeletes(_ deletes: [PendingDelete], _ store: SecretStore = KeychainSecretStore.shared) -> Bool {
        save(deletes.isEmpty ? nil : deletes, deletesService, store)
    }

    static func pendingHelperDeletes(_ store: SecretStore = KeychainSecretStore.shared) -> [PendingHelperDelete] {
        load([PendingHelperDelete].self, helperDeletesService, store) ?? []
    }
    @discardableResult
    static func setPendingHelperDeletes(_ deletes: [PendingHelperDelete], _ store: SecretStore = KeychainSecretStore.shared) -> Bool {
        save(deletes.isEmpty ? nil : deletes, helperDeletesService, store)
    }
    static func queueHelperDelete(_ entry: PendingHelperDelete, _ store: SecretStore = KeychainSecretStore.shared) {
        var all = pendingHelperDeletes(store)
        if !all.contains(entry) { all.append(entry) }
        setPendingHelperDeletes(all, store)
    }

    /// The relay rejected the admin credential (401): it and every helper credential are forgotten
    /// (generations stay), so the phone registers again and reprovisions.
    static func dropRejectedRegistration(_ store: SecretStore = KeychainSecretStore.shared) {
        setAdmin(nil, store)
        setHelpers(helpers(store).mapValues { Helper(generation: $0.generation) }, store)
    }

    /// This build's id on the helpers: random, persisted, independent of the APNs token.
    static func installationID(_ defaults: UserDefaults = .standard) -> String {
        if let id = defaults.string(forKey: installationKey), id.count == 32 { return id }
        let id = (PushAlertKey.random(16) ?? Data(UUID().uuidString.utf8).prefix(16)).map { String(format: "%02x", $0) }.joined()
        defaults.set(id, forKey: installationKey)
        return id
    }

    /// A new APNs token (or relay): true when the saved admin credential still fits. Otherwise the
    /// old credential is queued for DELETE /v1/register, and it and every helper credential are
    /// forgotten (helpers are reprovisioned under the new registration; generations stay).
    @discardableResult
    static func adopt(token: String, relay: String, store: SecretStore = KeychainSecretStore.shared) -> Bool {
        guard let saved = admin(store) else { return false }
        if saved.token == token, saved.relay == relay { return true }
        var deletes = pendingDeletes(store)
        let entry = PendingDelete(relay: saved.relay, credential: saved.credential)
        if !deletes.contains(entry) { deletes.append(entry) }
        setPendingDeletes(deletes, store)
        setAdmin(nil, store)
        setHelpers(helpers(store).mapValues { Helper(generation: $0.generation) }, store)
        return false
    }

    /// First launch of a v3 build: v2's relay secret and alert key are deleted (no compatibility).
    /// True when it ran now.
    @discardableResult
    static func migrateFromV2(store: SecretStore = KeychainSecretStore.shared, defaults: UserDefaults = .standard,
                              group: UserDefaults? = PushAlertKey.group) -> Bool {
        guard !defaults.bool(forKey: migratedKey) else { return false }
        defaults.removeObject(forKey: legacySecretKey)
        PushAlertKey.deleteLegacy(store: store, group: group)
        defaults.set(true, forKey: migratedKey)
        return true
    }
}
