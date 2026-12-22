import CryptoKit
import Foundation
import HerdrKit
import Observation
import SSHTransport
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif
import UserNotifications

/// Optional Apple push alerts: gets this device's APNs token and saves it on each connected
/// machine (`~/.config/bergr/push.json`), where the host-side bergr-notify script reads it.
@MainActor @Observable
final class PushRegistration {
    static let shared = PushRegistration()
    static let key = "bergr.push.enabled"

    var enabled: Bool {
        get { access(keyPath: \.enabled); return !isolated && UserDefaults.standard.bool(forKey: Self.key) }
        set {
            guard !isolated else { return }
            withMutation(keyPath: \.enabled) { UserDefaults.standard.set(newValue, forKey: Self.key) }
            // macOS (Delivery.helperSupported is false there) keeps the flag but never registers.
            if newValue { if Delivery.helperSupported { register() } } else { unregisterFromRelay() }
        }
    }
    /// Whether the helpers send this phone notifications (Settings → Notifications). Off, they
    /// still keep the Live Activity current. Mirrors `Delivery.notifications`.
    private(set) var alerts = UserDefaults.standard.object(forKey: Delivery.notificationsKey) as? Bool ?? true
    func alertsChanged() {
        if alerts != Delivery.notifications { alerts = Delivery.notifications }
        if prefs != NotificationPrefs.load() {
            prefs = NotificationPrefs.load()
        }
        focusChanged()
    }
    /// The Focus profile that is on now (Settings > Focus > Focus Filters > Bergr); the helpers get
    /// the prefs with it applied.
    private(set) var focus = FocusProfile.active()
    func focusChanged() {
        if focus != FocusProfile.active() { focus = FocusProfile.active() }
    }
    /// Kinds, muted agents and quiet hours, sent to each machine. Mirrors `Delivery.prefs`.
    private(set) var prefs = NotificationPrefs.load()
    /// Lowercase hex APNs token, once iOS has issued one.
    var deviceToken: String?
    var lastError: String?

    enum HelperState: Equatable { case checking, current, missing, outdated, installing, failed(String), unsupported(String) }

    /// Machines whose helper is missing or outdated, gathered for one sheet per launch.
    private(set) var helperBatch = HelperBatch()
    @ObservationIgnored private var batchSessions: [UUID: HostSession] = [:]
    @ObservationIgnored private var settleTask: Task<Void, Never>?
    /// True while Settings is on screen; it then shows the prompt itself.
    var settingsOpen = false
    /// Shown once an install or update finished, so the tap has a visible result.
    var finishedMessage: String?
    /// What the last check found on each machine, for Settings.
    private(set) var helperState: [UUID: HelperState] = [:]
    /// The helper version installed on each machine, as it last reported it.
    private(set) var helperVersion: [UUID: Int] = [:]
    static let declinedKey = "bergr.push.declined"

    @ObservationIgnored private(set) weak var sessions: SessionStore?
    /// Per machine: which session and (token, enabled) state was last written there.
    @ObservationIgnored private var written: [UUID: (session: ObjectIdentifier, state: String)] = [:]
    @ObservationIgnored private var started = false

    private let isolated: Bool
    init(isolated: Bool = debugFlag("bergr.demo")) { self.isolated = isolated }

    // MARK: Token

    nonisolated static func hex(_ token: Data) -> String { token.map { String(format: "%02x", $0) }.joined() }

    func register() {
        guard !isolated else { return }
        lastError = nil
        Task {
            let center = UNUserNotificationCenter.current()
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
            if !granted { lastError = "Notifications are off for Bergr. Turn them on in Settings." }
            #if os(iOS)
            UIApplication.shared.registerForRemoteNotifications()
            #else
            NSApplication.shared.registerForRemoteNotifications()
            #endif
        }
    }

    func didRegister(token: Data) {
        guard !isolated else { return }
        lastError = nil
        let hex = Self.hex(token)
        PushOwner.publish(deviceID: PushCredentials.installationID())
        Task { await registerWithRelay(token: hex) }
    }

    // MARK: Relay

    /// The push relay (relay/ in the repo). Builds signed by someone else can point at their own
    /// with the `bergr.push.relay` default.
    nonisolated static var relayURL: URL {
        UserDefaults.standard.string(forKey: "bergr.push.relay").flatMap(URL.init(string:))
            ?? URL(string: "https://bergr-relay.bergr.workers.dev")!
    }

    #if DEBUG
    nonisolated static let sandbox = true
    #else
    nonisolated static let sandbox = false
    #endif

    /// Bumped when helper credentials must be written again (a new registration).
    private var provisionTick = 0

    /// Registers this token with the relay (protocol v3) and keeps the admin credential in the
    /// Keychain. A new token: the old credential is deleted at the relay (queued until it is), and
    /// every machine gets a new helper credential.
    private func registerWithRelay(token: String) async {
        // Turned off and on again quickly: the removal goes first, or it would remove this one.
        await unregistering?.value
        PushCredentials.migrateFromV2()
        guard PushAlertKey.root(create: true) != nil, PushAlertKey.routing(create: true) != nil else {
            lastError = "Couldn't save the push keys in the Keychain."
            return
        }
        if PushCredentials.adopt(token: token, relay: Self.relayURL.absoluteString) {
            deviceToken = token
            await Self.flushDeletes()
            await Self.flushHelperDeletes()
            return
        }
        await Self.flushDeletes()
        await Self.flushHelperDeletes()
        var request = URLRequest(url: Self.relayURL.appending(path: "v1/register"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "token": token, "bundle_id": Bundle.main.bundleIdentifier ?? "", "sandbox": Self.sandbox])
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            guard (response as? HTTPURLResponse)?.statusCode == 200, let credential = object?["credential"] as? String else {
                lastError = "The push relay refused this device: \(object?["error"] as? String ?? "no answer")"
                return
            }
            guard PushCredentials.setAdmin(.init(credential: credential, relay: Self.relayURL.absoluteString, token: token)) else {
                lastError = "Couldn't save the push relay's credential in the Keychain."
                return
            }
            written = [:]
            provisionTick += 1
            deviceToken = token
        } catch {
            lastError = "Couldn't reach the push relay: \(error.localizedDescription)"
        }
    }

    /// Sends the queued DELETE /v1/register calls; each leaves the queue once the relay confirms
    /// (204, or 401: already gone).
    nonisolated static func flushDeletes(store: SecretStore = KeychainSecretStore.shared,
                                         send: (URLRequest) async -> Int? = { request in
                                             (try? await URLSession.shared.data(for: request))
                                                 .flatMap { ($0.1 as? HTTPURLResponse)?.statusCode }
                                         }) async {
        guard !debugFlag("bergr.demo") else { return }
        for entry in PushCredentials.pendingDeletes(store) {
            guard let relay = URL(string: entry.relay) else { continue }
            var request = URLRequest(url: relay.appending(path: "v1/register"))
            request.httpMethod = "DELETE"
            request.setValue("Bearer \(entry.credential)", forHTTPHeaderField: "Authorization")
            request.timeoutInterval = 10
            let status = await send(request)
            if status == 204 || status == 401 {
                PushCredentials.setPendingDeletes(PushCredentials.pendingDeletes(store).filter { $0 != entry }, store)
            }
        }
    }

    /// The admin credential for the current token (name kept for callers).
    var relaySecret: String? {
        guard !isolated, let admin = PushCredentials.admin(), admin.token == deviceToken else { return nil }
        return admin.credential
    }

    /// An admin call to the relay; the status, nil when it couldn't be reached.
    nonisolated static func adminCall(_ method: String, path: String, body: [String: Any]?, credential: String,
                                      relay: URL = relayURL) async -> (status: Int?, object: [String: Any]?) {
        guard !debugFlag("bergr.demo") else { return (nil, nil) }
        var request = URLRequest(url: relay.appending(path: path))
        request.httpMethod = method
        request.timeoutInterval = 15
        request.setValue("Bearer \(credential)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        guard let (data, response) = try? await URLSession.shared.data(for: request) else { return (nil, nil) }
        return ((response as? HTTPURLResponse)?.statusCode, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any])
    }

    /// This machine's helper credential, m and key: issues one (POST /v1/helpers) when there is none.
    private func provision(_ host: UUID) async -> (credential: String, machine: String, key: Data)? {
        guard let admin = PushCredentials.admin(), let relay = URL(string: admin.relay),
              let root = PushAlertKey.root(create: true), let routing = PushAlertKey.routing(create: true) else { return nil }
        var helper = PushCredentials.helper(host)
        let m = PushAlertKey.machineID(routing: routing, host: host, generation: helper.generation)
        if let credential = helper.credential, helper.machine == m {
            PushAlertKey.setMachine(m, host: host)
            return (credential, m, PushAlertKey.machineKey(root: root, machine: m))
        }
        let (status, object) = await Self.adminCall("POST", path: "v1/helpers", body: ["machine": m],
                                                    credential: admin.credential, relay: relay)
        if status == 401 { await registrationRejected(); return nil }
        guard status == 200, let credential = object?["credential"] as? String else { return nil }
        helper.credential = credential
        helper.machine = m
        guard PushCredentials.setHelper(helper, for: host) else { return nil }
        PushAlertKey.setMachine(m, host: host)
        return (credential, m, PushAlertKey.machineKey(root: root, machine: m))
    }

    @ObservationIgnored private var recoveredThisLaunch = false

    /// The relay answered 401 to an admin call: the registration expired or was deleted. Cached
    /// credentials go, the phone registers again and helpers are reprovisioned; once per launch.
    func registrationRejected() async {
        guard !isolated else { return }
        guard !recoveredThisLaunch else { return }
        recoveredThisLaunch = true
        PushCredentials.dropRejectedRegistration()
        written = [:]
        guard let token = deviceToken else { return }
        await registerWithRelay(token: token)
    }

    /// Sends the queued DELETE /v1/helpers calls; each leaves the queue on 2xx, 401 or 404.
    nonisolated static func flushHelperDeletes(store: SecretStore = KeychainSecretStore.shared,
                                               send: (URLRequest) async -> Int? = { request in
                                                   (try? await URLSession.shared.data(for: request))
                                                       .flatMap { ($0.1 as? HTTPURLResponse)?.statusCode }
                                               }) async {
        guard !debugFlag("bergr.demo") else { return }
        for entry in PushCredentials.pendingHelperDeletes(store) {
            guard let relay = URL(string: entry.relay) else { continue }
            var request = URLRequest(url: relay.appending(path: "v1/helpers"))
            request.httpMethod = "DELETE"
            request.setValue("Bearer \(entry.credential)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["machine": entry.machine])
            request.timeoutInterval = 10
            guard let status = await send(request), (200..<300).contains(status) || status == 401 || status == 404 else { continue }
            PushCredentials.setPendingHelperDeletes(PushCredentials.pendingHelperDeletes(store).filter { $0 != entry }, store)
        }
    }

    /// Revokes a machine's helper credential and issues a new one under a new m (generation + 1).
    func revokeHelper(_ host: UUID) async {
        guard !isolated else { return }
        guard let admin = PushCredentials.admin() else { return }
        var helper = PushCredentials.helper(host)
        if let old = helper.machine {
            PushCredentials.queueHelperDelete(.init(relay: admin.relay, credential: admin.credential, machine: old))
            PushAlertKey.setMachine(old, host: nil)
            await Self.flushHelperDeletes()
        }
        helper = PushCredentials.Helper(generation: helper.generation + 1)
        PushCredentials.setHelper(helper, for: host)
        written[host] = nil
        provisionTick += 1
    }

    /// A machine was removed from Bergr: its helper credential is revoked at the relay.
    func machineRemoved(_ host: UUID) {
        guard !isolated else { return }
        let helper = PushCredentials.helper(host)
        PushCredentials.setHelper(nil, for: host)
        written[host] = nil
        guard let m = helper.machine else { return }
        PushAlertKey.setMachine(m, host: nil)
        guard let admin = PushCredentials.admin() else { return }
        PushCredentials.queueHelperDelete(.init(relay: admin.relay, credential: admin.credential, machine: m))
        Task { await Self.flushHelperDeletes() }
    }

    /// Tells the relay to forget this device (204 or 401 both mean it's gone), then drops the
    /// stored credentials so turning push on again registers fresh.
    private func unregisterFromRelay() {
        guard let admin = PushCredentials.admin() else { return }
        // Forgotten now, not when the relay answers: turning push back on registers fresh.
        PushCredentials.setAdmin(nil)
        PushCredentials.setHelpers(PushCredentials.helpers().mapValues { .init(generation: $0.generation) })
        var deletes = PushCredentials.pendingDeletes()
        deletes.append(.init(relay: admin.relay, credential: admin.credential))
        PushCredentials.setPendingDeletes(deletes)
        unregistering = Task {
            await Self.flushDeletes()
            if !PushCredentials.pendingDeletes().isEmpty {
                lastError = "The push relay didn't confirm removing this device. Bergr tries again later."
            }
        }
    }

    private var unregistering: Task<Void, Never>?

    func didFail(_ error: Error) { lastError = error.localizedDescription }

    // MARK: Saving on machines

    /// Starts following the sessions: saves (or removes) this device on each machine once it connects.
    func run(sessions: SessionStore, migrateCredentials: () -> Void = {
        PushCredentials.migrateFromV2()
        KeychainSecretStore.shared.migrateAccessibility(PushCredentials.allServices)
    }) {
        guard !isolated, !sessions.isolated else { return }
        // v2's secret and alert key go on the first launch of this build (no compatibility).
        migrateCredentials()
        guard Delivery.helperSupported, !started else { return }
        started = true
        self.sessions = sessions
        NotificationPrefs.shareEndDelegated()
        if enabled { register() }
        observe()
        #if os(iOS)
        // The other Bergr on this phone may have changed what they share.
        Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: UIApplication.didBecomeActiveNotification) {
                self?.alertsChanged()
            }
        }
        #endif
    }

    // MARK: End delegated agents

    /// Whether some Bergr on this phone is registered with the helpers, which do the ending.
    var canEndDelegated: Bool { enabled || (PushOwner.owner != nil && !PushOwner.isMine) }

    @ObservationIgnored private var endDelegatedTask: Task<String?, Never>?

    /// Saves the choice for both Bergrs and writes it to every connected machine now, whichever of
    /// them is registered there; says how that went. Others get it when the registered one connects.
    func setEndDelegated(_ on: Bool) async -> String? {
        var prefs = Delivery.prefs
        prefs.endDelegated = on
        NotificationPrefs.sharedDefaults?.set(on, forKey: NotificationPrefs.endDelegatedKey)
        Delivery.prefs = prefs
        guard !isolated, let sessions else { return nil }
        // One after the other, so the last tap is what stays.
        let before = endDelegatedTask
        let task = Task { () -> String? in
            _ = await before?.value
            let targets = sessions.ids.compactMap { sessions.existing($0) }.filter { $0.state == .connected && $0.canRunCommands }
            var seen = Set<String>()
            var results: [(name: String, output: String?)] = []
            for session in targets where seen.insert(session.host.name).inserted {
                let command = Self.pythonCommand(code: Self.endDelegatedScript, argument: on ? "1" : "0", windows: session.isWindowsHost)
                results.append((session.host.name, await Self.output(command, on: session)))
            }
            return Self.endDelegatedSummary(on: on, results)
        }
        endDelegatedTask = task
        return await task.value
    }

    /// Sets the pref on this phone's entries in push.json; prints "ok <entries> <helper version>".
    nonisolated static let endDelegatedScript = """
    import json, os, re, sys, tempfile
    on = sys.argv[1] == "1"
    d = os.path.expanduser("~/.config/bergr")
    f = os.path.join(d, "push.json")
    try:
        with open(f) as fh:
            c = json.load(fh)
    except FileNotFoundError:
        c = {}
    n = 0
    for x in (c.get("devices") or []) if isinstance(c, dict) else []:
        if isinstance(x, dict) and isinstance(x.get("prefs"), dict):
            x["prefs"]["endDelegated"] = on
            n += 1
    if n:
        fd, tmp = tempfile.mkstemp(dir=d)
        with os.fdopen(fd, "w") as fh:
            json.dump(c, fh, indent=2)
        os.chmod(tmp, 0o600)
        os.replace(tmp, f)
    v = 0
    for p in ("~/.local/bin/bergr-notify", os.path.join(os.environ.get("LOCALAPPDATA", "~"), "bergr", "bergr-notify.py")):
        try:
            with open(os.path.expanduser(p), encoding="utf-8") as fh:
                m = re.search(r"^VERSION = (\\d+)", fh.read(), re.M)
            v = int(m.group(1)) if m else 0
            break
        except OSError:
            pass
    print("ok", n, v)
    """

    nonisolated static let endDelegatedHelperVersion = 33

    /// "On for studio. buildbox needs the helper update."
    nonisolated static func endDelegatedSummary(on: Bool, _ results: [(name: String, output: String?)]) -> String {
        var done: [String] = [], old: [String] = [], none: [String] = [], failed: [String] = []
        for (name, output) in results {
            let line = output?.split(whereSeparator: \.isNewline).last { $0.hasPrefix("ok ") }
            let numbers = (line ?? "").split(separator: " ").compactMap { Int($0) }
            if numbers.count != 2 { failed.append(name) }
            else if numbers[0] == 0 || numbers[1] == 0 { none.append(name) }
            else if on, numbers[1] < endDelegatedHelperVersion { old.append(name) }
            else { done.append(name) }
        }
        func list(_ names: [String]) -> String { names.formatted(.list(type: .and)) }
        var lines: [String] = []
        if !done.isEmpty { lines.append("\(on ? "On" : "Off") for \(list(done)).") }
        if !old.isEmpty { lines.append("Needs the helper update first: \(list(old)).") }
        if !none.isEmpty { lines.append("No helper on \(list(none)).") }
        if !failed.isEmpty { lines.append("Couldn't reach \(list(failed)).") }
        return lines.isEmpty ? "Saved. Your machines get it when they connect." : lines.joined(separator: " ")
    }

    private func observe() {
        let current = withObservationTracking {
            _ = focus
            _ = provisionTick
            return (enabled, deviceToken, alerts, prefs, (ApprovalRuleStore.shared.rules, ApprovalRuleStore.shared.askPatterns), (sessions?.ids ?? []).compactMap { id in
                sessions?.existing(id).map { ($0, $0.state == .connected && $0.canRunCommands) }
            })
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
        guard let token = current.1 else { return }
        let alerts = current.2
        let prefs = current.3
        let (rules, askPatterns) = current.4
        let focus = self.focus
        for (session, ready) in current.5 where ready {
            let id = session.host.id
            let prefs = prefs.effective(host: id, focus: focus)
            let identity = ObjectIdentifier(session)
            let state = "\(token)|\(current.0)|\(alerts)|\(TimeZone.current.identifier)|\(prefs.fingerprint(host: id))|\(Self.rulesFingerprint(rules, host: id))|\(askPatterns)"
            if let last = written[id], last.session == identity, last.state == state { continue }
            written[id] = (identity, state)
            let enabled = current.0
            let windows = session.isWindowsHost
            Task { @MainActor [weak self] in
                guard let self else { return }
                if enabled, let reason = await Self.probe(session) {
                    self.helperState[id] = .unsupported(reason)
                    return
                }
                let payload: Data
                if enabled {
                    guard let helper = await self.provision(id) else {
                        if self.written[id]?.state == state { self.written[id] = nil }
                        self.helperState[id] = .failed("the push relay didn't issue a credential for this machine")
                        return
                    }
                    payload = Self.payload(installation: PushCredentials.installationID(), credential: helper.credential,
                                           machine: helper.machine, key: helper.key, enabled: true, alerts: alerts,
                                           relay: URL(string: PushCredentials.admin()?.relay ?? "") ?? Self.relayURL,
                                           host: id, prefs: prefs, rules: rules, askPatterns: askPatterns,
                                           drop: [Self.legacyDeviceID(token: token)])
                } else {
                    payload = Self.removal(installation: PushCredentials.installationID(),
                                           drop: [Self.legacyDeviceID(token: token)])
                }
                if await Self.run(Self.command(payload: payload, windows: windows), on: session) == false {
                    if self.written[id]?.state == state { self.written[id] = nil }
                    if enabled { self.helperState[id] = .failed("couldn't save this phone on the machine (is Python 3 there?)") }
                    return
                }
                if enabled {
                    await self.checkHelper(on: session)
                    await Self.importAutoApprovals(on: session)
                } else if PushOwner.isMine {
                    // Only when notifications are off on the phone's notifying build: when the other
                    // build owns them, it still needs the helper running on this machine.
                    await self.removeHelper(on: session)
                }
            }
        }
    }

    // MARK: Support probe

    /// Why a machine can't run the helper, from `uname -s` and whether python3 exists.
    nonisolated static func unsupportedReason(uname: String?, hasPython: Bool) -> String? {
        let windows = "Windows isn't supported yet"
        guard let uname = uname?.trimmingCharacters(in: .whitespacesAndNewlines), !uname.isEmpty else { return windows }
        if ["MINGW", "MSYS", "CYGWIN", "Windows"].contains(where: { uname.localizedCaseInsensitiveContains($0) }) { return windows }
        return hasPython ? nil : "python3 isn't installed"
    }

    /// Why a Windows machine can't run the helper: only Python 3 is needed (`-V` prints "Python 3.x").
    nonisolated static func windowsUnsupportedReason(_ output: String) -> String? {
        output.contains("Python 3") ? nil : "Python 3 isn't installed"
    }

    /// A command and what to write to its stdin. On Windows the code travels on stdin: cmd.exe
    /// lines stop at 8191 characters, far less than the helper's source.
    struct RemoteCommand: Equatable, Sendable {
        let command: String
        var input: Data? = nil
    }

    /// cmd line start that runs Python 3 on Windows: the `py` launcher when there is one, else
    /// python.exe with the standard per-user runtime first on PATH (so not the WindowsApps stub when
    /// that runtime exists). It survives cmd and PowerShell as the SSH default shell alike: one
    /// double-quoted argument, no `$`, no inner quotes (see `ChatHelperLaunch`).
    nonisolated static let windowsPython = #"cmd /d /v:on /s /c "set PATH=%LOCALAPPDATA%\Programs\Python\Python313;%PATH%&& set P=python.exe& where /q py.exe&& set P=py.exe -3& !P! "#

    /// Where install-helper.py puts the helper on Windows.
    nonisolated static let windowsHelperPath = #"%LOCALAPPDATA%\bergr\bergr-notify.py"#

    nonisolated static func probeCommand(windows: Bool) -> RemoteCommand {
        windows
            ? RemoteCommand(command: windowsPython + #"-V 2>&1""#)
            : RemoteCommand(command: "uname -s 2>/dev/null; if command -v python3 >/dev/null 2>&1; then echo __python3__; fi")
    }

    /// Runs Python `code` with `argument` as sys.argv[1]; both travel base64-encoded, so no shell
    /// quoting can break them.
    nonisolated static func pythonCommand(code: String, argument: String, windows: Bool) -> RemoteCommand {
        let code64 = Data(code.utf8).base64EncodedString()
        // Code and argument go on stdin: on the command line the helper script (~120 KB as base64)
        // passes Linux's 128 KB per-argument limit once the login shell wraps it ("Argument list too long").
        let line = "import base64,sys;sys.argv=['-c','\(argument)'];exec(base64.b64decode('\(code64)'))\n"
        guard windows else {
            return RemoteCommand(command: #"python3 -I -c "import sys;exec(sys.stdin.buffer.readline())""#,
                                 input: Data(line.utf8))
        }
        return RemoteCommand(command: windowsPython + #"-I -c S=__import__('sys');exec(S.stdin.buffer.readline())""#,
                             input: Data(line.utf8))
    }

    /// Sends one alert through the installed helper; it prints "sent N".
    nonisolated static func testCommand(windows: Bool) -> RemoteCommand {
        windows
            ? RemoteCommand(command: windowsPython + "-I " + windowsHelperPath + #" --test 2>&1""#)
            : RemoteCommand(command: "python3 -I ~/.local/bin/bergr-notify --test 2>&1")
    }

    /// Prints the helper's auto-answer log (next to push.json).
    nonisolated static func autoApprovalsCommand(windows: Bool) -> RemoteCommand {
        windows
            ? RemoteCommand(command: #"cmd /d /s /c "type %USERPROFILE%\.config\bergr\auto-approvals.json 2>nul""#)
            : RemoteCommand(command: AutoApprovalImport.readCommand)
    }

    /// Splits the probe's output into (uname, hasPython). A first line that isn't a single word
    /// (a cmd.exe "not recognized" message, say) counts as no uname.
    nonisolated static func parseProbe(_ output: String) -> (uname: String?, hasPython: Bool) {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let hasPython = lines.contains("__python3__")
        let first = lines.first { $0 != "__python3__" && !$0.isEmpty }
        return (first.flatMap { $0.contains(" ") ? nil : $0 }, hasPython)
    }

    /// The reason this machine can't run the helper; nil when it can, or when the probe itself failed.
    private static func probe(_ session: HostSession) async -> String? {
        let windows = session.isWindowsHost
        guard let out = try? await outputOrError(probeCommand(windows: windows), on: session) else { return nil }
        if windows { return windowsUnsupportedReason(out) }
        let parsed = parseProbe(out)
        return unsupportedReason(uname: parsed.uname, hasPython: parsed.hasPython)
    }

    private static func run(_ command: RemoteCommand, on session: HostSession) async -> Bool {
        await output(command, on: session)?.contains("ok") ?? false
    }

    private static func output(_ command: RemoteCommand, on session: HostSession) async -> String? {
        try? await outputOrError(command, on: session)
    }

    /// The command's output; gives up after 20 seconds so a stuck channel can't hang a check.
    private static func outputOrError(_ command: RemoteCommand, on session: HostSession) async throws -> String {
        try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                let pipe = try await session.openExec(command.command)
                defer { pipe.close() }
                if let input = command.input { try await pipe.write(input) }
                var out = Data()
                do {
                    for try await chunk in pipe.output { out.append(chunk) }
                } catch {
                    // Citadel can report the channel as already closed after the command has
                    // answered and exited (NIO ChannelError.alreadyClosed, seen with Citadel
                    // 0.12); the answer is complete, so keep it.
                    if out.isEmpty { throw error }
                }
                return String(decoding: out, as: UTF8.self)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(20))
                throw HelperError("no answer after 20 seconds")
            }
            let first = try await group.next()!
            group.cancelAll()
            return first
        }
    }

    struct HelperError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    // MARK: Helper service

    private static let bundledScript: String? = Bundle.main.url(forResource: "bergr-notify", withExtension: "py")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    private static let installer: String? = Bundle.main.url(forResource: "install-helper", withExtension: "py")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    /// The `VERSION = n` line of a bergr-notify.py source.
    nonisolated static func version(in source: String) -> Int? {
        guard let match = source.firstMatch(of: /(?m)^VERSION\s*=\s*(\d+)/) else { return nil }
        return Int(match.1)
    }

    static var bundledVersion: Int? { bundledScript.flatMap { version(in: $0) } }

    nonisolated static func declinedHosts(_ defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: declinedKey) ?? [])
    }

    nonisolated static func setDeclined(_ declined: Bool, host: UUID, defaults: UserDefaults = .standard) {
        var set = declinedHosts(defaults)
        if declined { set.insert(host.uuidString) } else { set.remove(host.uuidString) }
        defaults.set(set.sorted(), forKey: declinedKey)
    }

    /// The command that runs install-helper.py with these arguments on the machine.
    nonisolated static func installerCommand(installer: String, op: String, script: String? = nil,
                                             windows: Bool = false) -> RemoteCommand {
        var object: [String: Any] = ["op": op]
        if let script { object["script"] = script }
        let args = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return pythonCommand(code: installer, argument: args.base64EncodedString(), windows: windows)
    }

    /// install-helper.py's status answer (Setup's push row).
    static func helperStatusOutput(on session: HostSession) async throws -> String {
        guard let installer else { throw HelperError("the installer is missing from the app") }
        return try await outputOrError(
            installerCommand(installer: installer, op: "status", windows: session.isWindowsHost), on: session)
    }

    private static func helperResult(_ op: String, script: String? = nil, on session: HostSession) async -> [String: Any]? {
        try? await helperResultOrError(op, script: script, on: session)
    }

    private static func helperResultOrError(_ op: String, script: String? = nil, on session: HostSession) async throws -> [String: Any] {
        guard let installer else { throw HelperError("the installer is missing from the app") }
        let command = installerCommand(installer: installer, op: op, script: script, windows: session.isWindowsHost)
        let out = try await outputOrError(command, on: session)
        let line = out.split(separator: "\n").last.map(String.init) ?? ""
        guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else {
            throw HelperError(line.isEmpty ? "no answer from the machine" : "unexpected answer: \(line.prefix(120))")
        }
        return object
    }

    /// Asks once (per machine) to install or update the helper when it is missing or older than the bundled one.
    func checkHelper(on session: HostSession) async {
        guard !isolated, session.canRunCommands else { return }
        let id = session.host.id
        guard let bundled = Self.bundledVersion else {
            helperState[id] = .failed("the helper is missing from the app")
            return
        }
        helperState[id] = .checking
        if let reason = await Self.probe(session) {
            helperState[id] = .unsupported(reason)
            return
        }
        let status: [String: Any]
        do {
            status = try await Self.helperResultOrError("status", on: session)
        } catch {
            helperState[id] = .failed(error.localizedDescription)
            return
        }
        let installed = status["installed"] as? Bool ?? false
        let version = status["version"] as? Int
        helperVersion[id] = installed ? version : nil
        RemoteAnswer.setHelperVersion(installed ? version : nil, for: id)
        if installed, let version, version >= bundled {
            helperState[id] = .current
            return
        }
        helperState[id] = installed ? .outdated : .missing
        guard enabled, !Self.declinedHosts().contains(id.uuidString) else { return }
        offerToBatch(session, installed: installed ? version ?? 0 : nil, bundled: bundled)
    }

    // MARK: One sheet for all machines

    private func offerToBatch(_ session: HostSession, installed: Int?, bundled: Int) {
        let row = HelperBatch.Row(id: session.host.id, name: session.host.name, installed: installed, target: bundled)
        guard helperBatch.offer(row, declined: Self.declinedHosts()) else { return }
        batchSessions[row.id] = session
        guard helperBatch.phase == .collecting else { return }
        // Waits for the other machines' checks: the sheet comes ~2 s after the last one.
        settleTask?.cancel()
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(HelperBatch.settleSeconds))
            guard !Task.isCancelled else { return }
            self?.helperBatch.present()
        }
    }

    func setHelperSelected(_ id: UUID, _ selected: Bool) { helperBatch.setSelected(id, selected) }

    /// "Not Now": every listed machine is declined until Settings installs there.
    func declineAllHelpers() {
        for id in helperBatch.notNow() { Self.setDeclined(true, host: id) }
    }

    /// "Update All": the selected machines in parallel (all at once, up to HelperBatch.parallel); the others are declined.
    func updateAllHelpers() {
        let plan = helperBatch.updateAll()
        for id in plan.decline { Self.setDeclined(true, host: id) }
        Task { await runBatch(plan.install) }
    }

    func retryHelper(_ id: UUID) {
        helperBatch.setState(id, .waiting)
        Task { await runBatch([id]) }
    }

    func closeHelperBatch() {
        if helperBatch.started { helperBatch.close() } else { declineAllHelpers() }
        batchSessions = [:]
    }

    private func runBatch(_ ids: [UUID]) async {
        var pending = ids[...]
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<min(HelperBatch.parallel, pending.count) {
                let id = pending.removeFirst()
                group.addTask { await self.runBatchRow(id) }
            }
            while await group.next() != nil {
                if let id = pending.popFirst() { group.addTask { await self.runBatchRow(id) } }
            }
        }
    }

    private func runBatchRow(_ id: UUID) async {
        guard let session = batchSessions[id], session.canRunCommands, !isolated else {
            helperBatch.setState(id, .failed("not connected"))
            return
        }
        helperBatch.setState(id, .installing)
        if let reason = await performInstall(on: session) {
            helperBatch.setState(id, .failed(reason))
            return
        }
        helperBatch.setState(id, .done)
        // One test alert for the whole batch, from the first machine that made it.
        guard helperBatch.claimTest(id) else { return }
        let name = session.host.name
        let sent = await Self.output(Self.testCommand(windows: session.isWindowsHost), on: session)
        let tested = sent?.contains("sent 1") == true || sent?.contains("sent 2") == true
        helperBatch.testNote = tested ? "A test alert is on its way from \(name)."
            : "The test alert from \(name) didn't go out; check Settings → When Bergr isn't open."
    }

    #if DEBUG
    /// `-bergr.helperSheet choose|run`: the sheet with three made-up machines, for screenshots.
    func showHelperSheetPreview(_ mode: String) {
        guard helperBatch.rows.isEmpty else { return }
        helperBatch = HelperBatch.preview(mode)
    }
    #endif

    /// The installed helper's version, asked of the machine when this build hasn't checked it (it
    /// only checks while it owns notifications: Bergr Dev next to Bergr never does). Read-only:
    /// nothing is installed or updated. Remembered for the rest of the session.
    /// nil when the machine couldn't be asked, 0 when no helper is installed.
    func installedHelperVersion(on session: HostSession) async -> Int? {
        if let known = helperVersion[session.host.id], known >= ScheduledSend.minHelperVersion { return known }
        // The installer answers {"ok": false, "error": …} when it fails: that's no answer either.
        guard let status = await Self.helperResult("status", on: session), status["ok"] as? Bool != false else { return nil }
        guard status["installed"] as? Bool == true, let version = status["version"] as? Int else {
            helperVersion[session.host.id] = nil
            return 0
        }
        // Only a usable version is kept: an old one may be updated by the other build meanwhile.
        if version >= ScheduledSend.minHelperVersion { helperVersion[session.host.id] = version }
        return version
    }

    private func removeHelper(on session: HostSession) async {
        helperState[session.host.id] = nil
        helperVersion[session.host.id] = nil
        _ = await Self.helperResult("uninstall", on: session)
    }

    /// Installs (or updates) the helper; nil when it worked, else the reason.
    private func performInstall(on session: HostSession) async -> String? {
        let id = session.host.id
        guard let script = Self.bundledScript else { return "the helper is missing from the app" }
        let before = helperState[id]
        helperState[id] = .installing
        let result = await Self.helperResult("install", script: script, on: session)
        guard result?["ok"] as? Bool == true else {
            helperState[id] = before
            return result?["error"] as? String ?? "no answer from the machine"
        }
        helperState[id] = .current
        helperVersion[id] = Self.bundledVersion
        RemoteAnswer.setHelperVersion(Self.bundledVersion, for: id)
        return nil
    }

    /// Settings' Install/Update on one machine: installs, then a test alert from it.
    func install(on session: HostSession) async {
        guard !isolated, session.canRunCommands else { return }
        let name = session.host.name
        let updated = helperState[session.host.id] == .outdated
        if let reason = await performInstall(on: session) {
            lastError = "Couldn't install the push helper on \(name): \(reason)"
        } else {
            lastError = nil
            // A real alert from the machine, through the whole chain, proves it works.
            let sent = await Self.output(Self.testCommand(windows: session.isWindowsHost), on: session)
            let tested = sent?.contains("sent 1") == true || sent?.contains("sent 2") == true
            finishedMessage = (updated ? "The push helper on \(name) is updated." : "Push alerts are set up on \(name).")
                + (tested ? " A test alert is on its way." : " The test alert didn't go out; check Settings → When Bergr isn't open.")
        }
    }

    /// Settings' Install button: clears an earlier "Not now" and installs right away.
    func installFromSettings(on session: HostSession) {
        guard !isolated, session.canRunCommands else { return }
        Self.setDeclined(false, host: session.host.id)
        helperBatch.drop(session.host.id)
        Task { await install(on: session) }
    }

    // MARK: Command

    /// v2's id for this device on machines (from the APNs token): its entry is dropped from push.json.
    nonisolated static func legacyDeviceID(token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// The helper device entry (protocol v3): this machine's credential, m and key only, never the
    /// phone's root or routing key, the APNs token, or the phone's name.
    nonisolated static func payload(installation: String, credential: String, machine: String, key: Data,
                                    enabled: Bool = true, alerts: Bool = true, relay: URL = relayURL,
                                    host: UUID? = nil, prefs: NotificationPrefs? = nil,
                                    rules: [ApprovalRule]? = nil, askPatterns: [String]? = nil,
                                    drop: [String] = []) -> Data {
        guard enabled else { return removal(installation: installation, drop: drop) }
        var device: [String: Any] = ["id": installation, "relay": relay.absoluteString, "credential": credential,
                                     "machine": machine, "key": key.base64EncodedString(), "alerts": alerts,
                                     "errors": (prefs ?? NotificationPrefs.load()).errors]
        if let prefs { device["prefs"] = prefs.payload(host: host) }
        // "Always allow" rules for this machine; "Always ask" patterns (never auto-answered).
        if let rules { device["rules"] = ApprovalRuleStore.payload(rules, host: host, machine: machine) }
        if let askPatterns { device["askPatterns"] = askPatterns }
        return encode(op: "add", device: device, drop: drop)
    }

    /// Takes this build's entry off a machine.
    nonisolated static func removal(installation: String, drop: [String] = []) -> Data {
        encode(op: "remove", device: ["id": installation], drop: drop)
    }

    private nonisolated static func encode(op: String, device: [String: Any], drop: [String]) -> Data {
        var object: [String: Any] = ["op": op, "device": device]
        // The other Bergr on this phone (dev or TestFlight) leaves the helper as this one joins:
        // one alert per event. v2 entries of this build go too.
        var others = drop
        if PushOwner.isMine { others += PushOwner.otherDeviceIDs }
        others = Array(Set(others.filter { $0 != device["id"] as? String })).sorted()
        if !others.isEmpty { object["drop"] = others }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    nonisolated static func rulesFingerprint(_ rules: [ApprovalRule], host: UUID) -> String {
        let data = try? JSONSerialization.data(
            withJSONObject: ApprovalRuleStore.payload(rules, host: host), options: [.sortedKeys])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// Brings the helper's auto-answers on this machine into the approvals log.
    private static func importAutoApprovals(on session: HostSession) async {
        guard let text = await output(autoApprovalsCommand(windows: session.isWindowsHost), on: session), !text.isEmpty else { return }
        let host = session.host
        let entries = AutoApprovalImport.entries(
            from: text, machine: host.name.isEmpty ? host.target.host : host.name, existing: ApprovalLog.load())
        ApprovalLog.merge(entries)
    }

    /// push.json lands in ~/.config/bergr on Windows too (%USERPROFILE%), where the helper reads it.
    nonisolated static func command(payload: Data, windows: Bool = false) -> RemoteCommand {
        pythonCommand(code: mergeScript, argument: payload.base64EncodedString(), windows: windows)
    }

    /// Read-modify-write of push.json: adds or removes one device by id (entries a machine-held
    /// key sends to directly carry a token instead and are left alone).
    nonisolated static let mergeScript = """
    import base64, json, os, sys, tempfile
    p = json.loads(base64.b64decode(sys.argv[1]))
    d = os.path.expanduser("~/.config/bergr")
    os.makedirs(d, mode=0o700, exist_ok=True)
    f = os.path.join(d, "push.json")
    try:
        with open(f) as fh:
            c = json.load(fh)
    except FileNotFoundError:
        c = {}
    if not isinstance(c, dict):
        raise SystemExit("push.json is not an object")
    dev = p["device"]
    devs = c.get("devices")
    devs = [x for x in devs if isinstance(x, dict)] if isinstance(devs, list) else []
    drop = set(p.get("drop") or []) | {dev["id"]}
    rest = [x for x in devs if x.get("id") not in drop]
    c["devices"] = rest + [dev] if p["op"] == "add" else rest
    fd, tmp = tempfile.mkstemp(dir=d)
    with os.fdopen(fd, "w") as fh:
        json.dump(c, fh, indent=2)
    os.chmod(tmp, 0o600)
    os.replace(tmp, f)
    print("ok")
    """

    // MARK: Tapped pushes

    /// A push names the machine by hostname, not Bergr's id: find a session that has the terminal.
    func target(_ info: [AnyHashable: Any]) -> (host: UUID, address: String)? {
        guard let address = info["address"] as? String, let sessions else { return nil }
        let hostname = info["host"] as? String ?? ""
        // Helpers from version 6 send Bergr's own id for the machine.
        if let id = UUID(uuidString: hostname), sessions.existing(id) != nil { return (id, address) }
        let matches = sessions.ids.compactMap { sessions.existing($0) }
            .filter { $0.terminals.contains { $0.address == address } }
        let best = matches.first { $0.host.name.caseInsensitiveCompare(hostname) == .orderedSame }
            ?? matches.first { $0.state == .connected } ?? matches.first
        return best.map { ($0.host.id, address) }
    }
}

/// The helper sheet and the "finished" notice. Attached to both RootView and SettingsView, so
/// the sheet isn't lost behind Settings: only the one matching where the user is shows it.
struct PushPrompts: ViewModifier {
    let inSettings: Bool
    @State private var push = PushRegistration.shared

    private var active: Bool { push.settingsOpen == inSettings }

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(
                get: { active && push.helperBatch.isPresented },
                set: { if !$0 { push.closeHelperBatch() } })
            ) {
                HelperUpdateSheet(push: push)
            }
            .alert(
                push.finishedMessage ?? "",
                isPresented: Binding(
                    get: { active && push.finishedMessage != nil && !push.helperBatch.isPresented },
                    set: { if !$0 { push.finishedMessage = nil } })
            ) {
                Button("OK", role: .cancel) {}
            }
            #if DEBUG
            .onAppear {
                if !inSettings, let mode = UserDefaults.standard.string(forKey: "bergr.helperSheet") {
                    push.showHelperSheetPreview(mode)
                }
            }
            #endif
    }
}
