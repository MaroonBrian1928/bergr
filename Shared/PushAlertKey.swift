import CryptoKit
import Foundation

/// Where push secrets live: the Keychain, in the App Group's access group (iOS treats an App Group
/// id as a keychain access group, so the app and the extension share items without a
/// keychain-access-groups entitlement). Tests use `MemorySecretStore`.
nonisolated protocol SecretStore: AnyObject, Sendable {
    func get(_ service: String) -> Data?
    @discardableResult func set(_ data: Data, for service: String) -> Bool
    func delete(_ service: String)
}

nonisolated final class KeychainSecretStore: SecretStore, @unchecked Sendable {
    static let shared = KeychainSecretStore()

    private func query(_ service: String) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service]
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = true
        #else
        if let group = BergrAppGroup.id { query[kSecAttrAccessGroup as String] = group }
        #endif
        return query
    }

    func get(_ service: String) -> Data? {
        var q = query(service)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    /// Readable after the first unlock (pushes arrive while locked), never synced or restored to
    /// another device.
    static let accessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

    /// Moves items written with an older accessibility to `accessibility`; true when all could be.
    @discardableResult func migrateAccessibility(_ services: [String]) -> Bool {
        var ok = true
        for service in services {
            let status = SecItemUpdate(query(service) as CFDictionary,
                                       [kSecAttrAccessible as String: Self.accessibility] as CFDictionary)
            if status != errSecSuccess && status != errSecItemNotFound { ok = false }
        }
        return ok
    }

    @discardableResult func set(_ data: Data, for service: String) -> Bool {
        let q = query(service)
        let attributes: [String: Any] = [kSecValueData as String: data,
                                         kSecAttrAccessible as String: Self.accessibility]
        if SecItemUpdate(q as CFDictionary, attributes as CFDictionary) == errSecSuccess { return true }
        var add = q
        add.merge(attributes) { _, new in new }
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    func delete(_ service: String) { SecItemDelete(query(service) as CFDictionary) }
}

nonisolated final class MemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    init(_ items: [String: Data] = [:]) { self.items = items }
    func get(_ service: String) -> Data? { lock.withLock { items[service] } }
    @discardableResult func set(_ data: Data, for service: String) -> Bool { lock.withLock { items[service] = data }; return true }
    func delete(_ service: String) { lock.withLock { items[service] = nil } }
    var services: Set<String> { lock.withLock { Set(items.keys) } }
}

/// Push protocol v3 (docs/push-v3.md): the phone's root and routing keys, opaque machine ids,
/// per-machine keys, the v4 alert and v5 answer envelopes, collapse ids and the extension's checks.
/// The relay and Apple only see `{"m", "e"}`; a machine only ever gets its own machine key.
nonisolated enum PushAlertKey {
    static let rootService = "dev.bergr.push.v3.root"
    static let routingService = "dev.bergr.push.v3.routing"
    /// m → host UUID string, in App Group defaults (the extension maps alerts with it).
    static let machinesKey = "bergr.push.v3.machines"
    /// The last 256 alert ids shown, in App Group defaults (replays are dropped).
    static let seenKey = "bergr.push.v3.seen"
    static let seenLimit = 256

    // v2 leftovers, deleted on the first launch of a v3 build.
    static let legacyDefaultsKey = "bergr.push.alertKey"
    static let legacyKeychainService = "dev.bergr.push.alertKey"

    static var group: UserDefaults? { BergrAppGroup.id.flatMap { UserDefaults(suiteName: $0) } }

    static let alertVersion: UInt8 = 4
    static let answerVersion: UInt8 = 5
    static let maxEnvelope = 3000
    static let maxAhead: TimeInterval = 48 * 3600

    // MARK: Keys

    static func random(_ count: Int) -> Data? {
        var data = Data(count: count)
        let ok = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) } == errSecSuccess
        return ok ? data : nil
    }

    private static func key(_ service: String, create: Bool, store: SecretStore) -> Data? {
        if let key = store.get(service), key.count == 32 { return key }
        guard create, let key = random(32), store.set(key, for: service) else { return nil }
        return key
    }

    static func root(create: Bool = false, store: SecretStore = KeychainSecretStore.shared) -> Data? {
        key(rootService, create: create, store: store)
    }

    static func routing(create: Bool = false, store: SecretStore = KeychainSecretStore.shared) -> Data? {
        key(routingService, create: create, store: store)
    }

    static func b64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func hmac(_ key: Data, _ message: String) -> Data {
        hmac(key, Data(message.utf8))
    }

    private static func hmac(_ key: Data, _ message: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
    }

    static func machineID(routing: Data, host: UUID, generation: Int) -> String {
        String(b64url(hmac(routing, "bergr-v3-machine|\(host.uuidString)|\(generation)")).prefix(22))
    }

    /// enc ‖ mac, 64 bytes; the only key a machine's helper gets.
    static func machineKey(root: Data, machine: String) -> Data {
        hmac(root, "bergr-v3-machine-enc|" + machine) + hmac(root, "bergr-v3-machine-mac|" + machine)
    }

    static func collapseID(key: Data, kind: String, address: String) -> String {
        String(b64url(hmac(Data(key.suffix(32)), "bergr-v3-collapse|\(kind)|\(address)")).prefix(22))
    }

    // MARK: Envelopes

    private static func keystream(_ enc: Data, nonce: Data, count: Int) -> Data {
        var out = Data(capacity: count + 32)
        var block: UInt32 = 0
        while out.count < count {
            out += hmac(enc, nonce + withUnsafeBytes(of: block.bigEndian) { Data($0) })
            block += 1
        }
        return out.prefix(count)
    }

    private static func signed(_ ver: UInt8, nonce: Data, ad: Data, cipher: Data) -> Data {
        Data([ver]) + nonce + withUnsafeBytes(of: UInt32(ad.count).bigEndian) { Data($0) } + ad + cipher
    }

    /// Compact JSON with sorted keys, padded with spaces to the next multiple of 256 bytes.
    static func plaintext(_ object: [String: Any]) -> Data? {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        let padded = (data.count + 255) / 256 * 256
        data.append(Data(repeating: 0x20, count: padded - data.count))
        return data
    }

    static func seal(_ ver: UInt8, ad: Data, plain: Data, key: Data, nonce: Data? = nil) -> String? {
        guard key.count == 64, let nonce = nonce ?? random(16), nonce.count == 16 else { return nil }
        let enc = Data(key.prefix(32)), mac = Data(key.suffix(32))
        let stream = keystream(enc, nonce: nonce, count: plain.count)
        let cipher = Data(zip(plain, stream).map { $0 ^ $1 })
        let tag = hmac(mac, signed(ver, nonce: nonce, ad: ad, cipher: cipher))
        let e = (Data([ver]) + nonce + cipher + tag).base64EncodedString()
        return e.count <= maxEnvelope ? e : nil
    }

    /// The plaintext, or nil when the tag doesn't verify (checked in constant time first).
    static func open(_ ver: UInt8, ad: Data, e: String, key: Data) -> Data? {
        guard key.count == 64, e.count <= maxEnvelope, let blob = Data(base64Encoded: e),
              blob.count >= 1 + 16 + 32, blob.first == ver else { return nil }
        let enc = Data(key.prefix(32)), mac = Data(key.suffix(32))
        let nonce = Data(blob.dropFirst().prefix(16)), cipher = Data(blob.dropFirst(17).dropLast(32))
        let tag = Data(blob.suffix(32))
        guard HMAC<SHA256>.isValidAuthenticationCode(
            tag, authenticating: signed(ver, nonce: nonce, ad: ad, cipher: cipher), using: SymmetricKey(data: mac))
        else { return nil }
        return Data(zip(cipher, keystream(enc, nonce: nonce, count: cipher.count)).map { $0 ^ $1 })
    }

    static func alertAD(machine: String) -> Data { Data("bergr-v3-alert".utf8) + Data([0]) + Data(machine.utf8) }

    static func answerAD(machine: String, answerID: String) -> Data {
        Data("bergr-v3-answer".utf8) + Data([0]) + Data(machine.utf8) + Data([0]) + Data(answerID.utf8)
    }

    /// The alert plaintext (ver 0x04).
    struct Alert: Codable, Equatable, Sendable {
        var t: String
        var b: String
        var addr: String
        var k: String
        var i: String
        var x: Int
        /// The question of a blocked agent (answer buttons).
        var q: AnswerQuestion? = nil
        /// The answerID: the buttons answer through the relay.
        var a: String? = nil

        var title: String { t }
        var body: String { b }
    }

    static func sealAlert(_ alert: Alert, machine: String, key: Data, nonce: Data? = nil) -> String? {
        guard let json = try? JSONEncoder().encode(alert),
              let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let plain = plaintext(object) else { return nil }
        return seal(alertVersion, ad: alertAD(machine: machine), plain: plain, key: key, nonce: nonce)
    }

    static func openAlert(_ e: String, machine: String, key: Data) -> Alert? {
        guard let plain = open(alertVersion, ad: alertAD(machine: machine), e: e, key: key) else { return nil }
        return try? JSONDecoder().decode(Alert.self, from: plain)
    }

    /// An answer from a notification button: "yes", "no" or an option index 0…8.
    enum AnswerChoice: Equatable, Sendable {
        case yes, no
        case option(Int)

        var json: Any {
            switch self {
            case .yes: "yes"
            case .no: "no"
            case .option(let index): index
            }
        }
    }

    static func sealAnswer(_ choice: AnswerChoice, machine: String, answerID: String, key: Data,
                           nonce: Data? = nil) -> String? {
        if case .option(let index) = choice, !(0...8).contains(index) { return nil }
        guard let plain = plaintext(["choice": choice.json, "id": answerID, "m": machine]) else { return nil }
        return seal(answerVersion, ad: answerAD(machine: machine, answerID: answerID), plain: plain, key: key, nonce: nonce)
    }

    static func openAnswer(_ e: String, machine: String, answerID: String, key: Data) -> AnswerChoice? {
        guard let plain = open(answerVersion, ad: answerAD(machine: machine, answerID: answerID), e: e, key: key),
              let object = try? JSONSerialization.jsonObject(with: plain) as? [String: Any],
              object["id"] as? String == answerID, object["m"] as? String == machine else { return nil }
        if let word = object["choice"] as? String { return word == "yes" ? .yes : word == "no" ? .no : nil }
        if let index = object["choice"] as? Int, (0...8).contains(index) { return .option(index) }
        return nil
    }

    // MARK: Machines map and seen ids (App Group defaults)

    static func machines(_ defaults: UserDefaults? = group) -> [String: String] {
        defaults?.dictionary(forKey: machinesKey) as? [String: String] ?? [:]
    }

    static func setMachine(_ machine: String, host: UUID?, defaults: UserDefaults? = group) {
        var all = machines(defaults)
        all[machine] = host?.uuidString
        defaults?.set(all, forKey: machinesKey)
    }

    /// This host's current m (reverse lookup).
    static func machine(forHost host: String, defaults: UserDefaults? = group) -> String? {
        machines(defaults).first { $0.value.caseInsensitiveCompare(host) == .orderedSame }?.key
    }

    // MARK: Extension

    /// An alert that passed every check, with the host it maps to.
    struct Opened: Equatable, Sendable {
        var alert: Alert
        var host: String
    }

    static func isEventID(_ id: String) -> Bool {
        id.count == 32 && id.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    /// The extension's decision: nil means "show the generic text, no buttons, no routing" (unknown
    /// m, bad tag, expired, more than 48 h ahead, or an id already seen).
    static func decide(m: String?, e: String?, root: Data?, machines: [String: String], seen: [String],
                       now: Date) -> Opened? {
        guard let m, let e, let root, let host = machines[m],
              let alert = openAlert(e, machine: m, key: machineKey(root: root, machine: m)),
              isEventID(alert.i), !seen.contains(alert.i) else { return nil }
        let x = TimeInterval(alert.x), t = now.timeIntervalSince1970
        guard x > t, x <= t + maxAhead else { return nil }
        return Opened(alert: alert, host: host)
    }

    static func seen(_ defaults: UserDefaults? = group) -> [String] { defaults?.stringArray(forKey: seenKey) ?? [] }

    /// The lock file that serializes replay checks (App Group container: the app and the extension).
    static var seenLockURL: URL? {
        BergrAppGroup.id.flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }?
            .appendingPathComponent("push-seen.lock")
    }

    /// Check-and-record in one step, under an exclusive flock: true only for the first caller with
    /// this id. No lock (no container): false, so the alert stays generic.
    static func claimSeen(_ id: String, defaults: UserDefaults? = group, lockURL: URL? = seenLockURL) -> Bool {
        guard let lockURL else { return false }
        let fd = Darwin.open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { return false }
        defer { flock(fd, LOCK_UN) }
        if seen(defaults).contains(id) { return false }
        markSeen(id, defaults: defaults)
        defaults?.synchronize()
        return true
    }

    static func markSeen(_ id: String, defaults: UserDefaults? = group) {
        var all = seen(defaults)
        all.append(id)
        defaults?.set(Array(all.suffix(seenLimit)), forKey: seenKey)
    }

    // MARK: v2 cleanup

    /// Deletes the v2 alert key (keychain and App Group defaults copy).
    static func deleteLegacy(store: SecretStore = KeychainSecretStore.shared, group: UserDefaults? = group) {
        store.delete(legacyKeychainService)
        group?.removeObject(forKey: legacyDefaultsKey)
    }
}
