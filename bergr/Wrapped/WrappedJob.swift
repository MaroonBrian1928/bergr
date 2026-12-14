import Foundation
import SSHTransport
import UserNotifications
#if os(iOS)
import UIKit
#endif

/// Making a year's Wrapped, apart from any screen: it keeps going when you leave, saves what it
/// found, and posts a notification when it's done while you're elsewhere.
@MainActor @Observable
final class WrappedJob {
    static let shared = WrappedJob()

    enum Phase: Equatable { case idle, counting, themes(String), done, failed(String) }

    private(set) var phase: Phase = .idle
    private(set) var stats: WrappedStats?
    private(set) var themes: WrappedThemes?
    /// Each machine's progress while counting: name -> "Counting", "Done", "No answer".
    private(set) var machines: [(name: String, state: String)] = []
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Whether the user is looking at the result (no notification then).
    var watching = false

    static let script: String? = Bundle.main.url(forResource: "wrapped", withExtension: "py")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    /// The year a Wrapped is for: this one, or last year's in January.
    static var year: Int {
        let c = Calendar.current.dateComponents([.year, .month], from: .now)
        return c.month == 1 ? c.year! - 1 : c.year!
    }

    private init() {
        restore()
        #if DEBUG
        // Design checks in the simulator: `BERGR_WRAPPED_JSON=<wrapped.py output>` shows that year.
        if let path = ProcessInfo.processInfo.environment["BERGR_WRAPPED_JSON"],
           let text = try? String(contentsOfFile: path, encoding: .utf8), let s = WrappedStats.parse(text) {
            stats = s; phase = .done
            if let t = ProcessInfo.processInfo.environment["BERGR_WRAPPED_THEMES"].flatMap({ try? String(contentsOfFile: $0, encoding: .utf8) }) {
                themes = WrappedThemes.parse(t)
            }
        }
        #endif
    }

    var running: Bool {
        switch phase { case .counting, .themes: true; default: false }
    }

    /// Counts on the chosen machines, then (if an engine is chosen) asks it for themes.
    func start(hosts: [Host], sessions: SessionStore, keys: KeyLibrary, engine: WrappedThemes.Engine?, model: String? = nil) {
        guard !running else { return }
        // Remembered until it finishes: iOS can suspend or end the app first, and then it starts over.
        Self.pending = Pending(year: Self.year, hosts: hosts.map(\.id), engine: engine, model: model)
        task = Task { await run(hosts: hosts, sessions: sessions, keys: keys, engine: engine, model: model) }
    }

    /// Starts an unfinished run again (the app was suspended or ended during it).
    func resumeIfNeeded(hosts all: [Host], sessions: SessionStore, keys: KeyLibrary) {
        guard !running, let p = Self.pending else { return }
        guard p.year == Self.year else { Self.pending = nil; return }
        let hosts = all.filter { p.hosts.contains($0.id) }
        guard !hosts.isEmpty else { Self.pending = nil; return }
        task = Task { await run(hosts: hosts, sessions: sessions, keys: keys, engine: p.engine, model: p.model) }
    }

    struct Pending: Codable { var year: Int; var hosts: [UUID]; var engine: WrappedThemes.Engine?; var model: String? }
    static var pending: Pending? {
        get { UserDefaults.standard.data(forKey: "wrapped.pending").flatMap { try? JSONDecoder().decode(Pending.self, from: $0) } }
        set { UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "wrapped.pending") }
    }

    func cancel() {
        Self.pending = nil
        task?.cancel()
        task = nil
        phase = stats == nil ? .idle : .done
    }

    func reset() {
        stats = nil; themes = nil; phase = .idle
        try? FileManager.default.removeItem(at: Self.file)
    }

    private func run(hosts: [Host], sessions: SessionStore, keys: KeyLibrary, engine: WrappedThemes.Engine?, model: String?) async {
        #if os(iOS)
        let background = UIApplication.shared.beginBackgroundTask(withName: "Wrapped")
        defer { UIApplication.shared.endBackgroundTask(background) }
        #endif
        phase = .counting
        themes = nil  // a new run replaces the old themes, or drops them when Themes is off
        guard let script = Self.script else { phase = .failed("Bergr is missing its Wrapped script."); return }
        let year = Self.year
        var parts: [WrappedStats] = []
        var failed: [String] = []
        machines = hosts.map { (name: Self.name($0), state: "Counting") }
        // A hard limit per machine: Bergr's command timeout waits for output that never ends.
        await withTaskGroup(of: (String, WrappedStats?).self) { group in
            for host in hosts {
                let name = Self.name(host)
                let session = sessions.session(for: host)
                let argv = ["wrapped.py", String(year)] + (engine == nil ? [] : ["--samples"])  // snippets only for themes
                group.addTask { @MainActor in
                    let stats: WrappedStats? = await OnDeviceText.race(timeout: .seconds(120)) { @MainActor () -> WrappedStats? in
                        guard await Self.ready(session, keys: keys),
                              let plan = try? ChatHelperLaunch.make(script: script, agent: "", pid: 0, cwd: "", sessionHint: nil,
                                                                    windows: session.isWindowsHost, argv: argv),
                              let out = try? await session.commandOutput(plan.command, input: plan.input + plan.sourceLine,
                                                                         timeout: .seconds(90)) else { return nil }
                        return WrappedStats.parse(out)
                    }
                    return (name, stats.map { var s = $0; s.hosts = [name]; return s })
                }
            }
            for await (name, result) in group {
                if let result { parts.append(result) } else { failed.append(name) }
                if let i = machines.firstIndex(where: { $0.name == name }) {
                    machines[i].state = result == nil ? "No answer" : "Done"
                }
            }
        }
        guard !Task.isCancelled else { return }
        guard !parts.isEmpty else {
            Self.pending = nil
            phase = .failed("Couldn't reach \(failed.joined(separator: ", ")).")
            return
        }
        let merged = WrappedStats.merged(parts, year: year)
        stats = merged
        var counted = merged
        counted.samples = [:]
        stats = counted
        save()  // the counts are kept even if the themes never come back
        stats = merged
        if let engine, case let .agent(cli, hostID, hostName) = engine,
           let host = hosts.first(where: { $0.id == hostID }) {
            phase = .themes("Asking \(WrappedThemes.agentName(cli)) on \(hostName)")
            let session = sessions.session(for: host)
            themes = await OnDeviceText.race(timeout: .seconds(300)) { @MainActor () -> WrappedThemes? in
                await Self.askThemes(cli: cli, model: model, hostName: hostName, session: session, keys: keys, stats: merged)
            }
            guard !Task.isCancelled else { return }
        }
        stats?.samples = [:]  // not kept: they were only for the themes
        save()
        Self.pending = nil
        phase = .done
        notifyIfAway()
    }

    /// A machine's connection, given a little time to come up (right after launch it may not be).
    private static func ready(_ session: HostSession, keys: KeyLibrary, seconds: Int = 30) async -> Bool {
        if !session.canRunCommands { session.start(keys: keys) }
        for _ in 0..<seconds {
            if session.canRunCommands { return true }
            try? await Task.sleep(for: .seconds(1))
        }
        return false
    }

    static func askThemes(cli: String, model: String?, hostName: String, session: HostSession, keys: KeyLibrary, stats: WrappedStats) async -> WrappedThemes? {
        let brief = "\(stats.prompts.total) prompts, \(stats.fun.commits) commits, peak hour \(stats.peakHour ?? 0), " +
            "\(stats.fun.swears) swears, \(stats.fun.please) pleases, top tools \(stats.top(stats.fun.programs, 3).map(\.0).joined(separator: ", "))"
        let digest = WrappedThemes.digest(stats.samples, projects: stats.projects, maxProjects: 12, perProject: 20, chars: 120)
        let prompt = Data(WrappedThemes.agentPrompt(digest, stats: brief).utf8)
        guard await ready(session, keys: keys), !session.isWindowsHost,
              let out = try? await session.commandOutput(WrappedThemes.agentCommand(cli, bytes: prompt.count, model: model),
                                                         input: prompt, timeout: .seconds(300)),
              var t = WrappedThemes.parse(out) else { return nil }
        t.by = "\(WrappedThemes.agentName(cli))\(model.map { " (\($0))" } ?? "") on \(hostName)"
        return t
    }

    /// The agent CLIs one machine has, as theme engines. Gives up quickly on a machine that
    /// isn't connecting, so the setup screen doesn't wait on it.
    static func name(_ host: Host) -> String { host.name.isEmpty ? host.target.host : host.name }

    static func engines(on host: Host, sessions: SessionStore, keys: KeyLibrary) async -> [(WrappedThemes.Engine, WrappedThemes.Models)] {
        let s = sessions.session(for: host)
        return await OnDeviceText.race(timeout: .seconds(15)) { @MainActor () -> [(WrappedThemes.Engine, WrappedThemes.Models)]? in
            await probe(host, s, keys)
        } ?? []
    }

    private static func probe(_ host: Host, _ s: HostSession, _ keys: KeyLibrary) async -> [(WrappedThemes.Engine, WrappedThemes.Models)] {
        let script = Data(WrappedThemes.probeScript.utf8)
        guard await ready(s, keys: keys, seconds: 8), !s.isWindowsHost,
              let out = try? await s.commandOutput(WrappedThemes.probeCommand(bytes: script.count), input: script,
                                                   timeout: .seconds(8)) else { return [] }
        let name = host.name.isEmpty ? host.target.host : host.name
        let found = WrappedThemes.parseProbe(out)
        return ["claude", "codex", "agy"].compactMap { cli in
            found[cli].map { (.agent(cli, host: host.id, hostName: name), $0) }
        }
    }

    private func notifyIfAway() {
        #if os(iOS)
        let away = UIApplication.shared.applicationState != .active || !watching
        #else
        let away = !watching
        #endif
        guard away else { return }
        let content = UNMutableNotificationContent()
        content.title = "Your \(String(Self.year)) Wrapped is ready"
        content.userInfo = ["wrapped": true]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "bergr.wrapped", content: content, trigger: nil))
    }

    // MARK: Saved result (the raw stats JSON per machine is small; themes are Codable)

    private struct Saved: Codable { var year: Int; var stats: String; var themes: WrappedThemes? }

    private static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("wrapped.json")
    }

    private func save() {
        guard let stats, let data = try? JSONEncoder().encode(stats) else { return }
        let saved = Saved(year: stats.year, stats: String(decoding: data, as: UTF8.self), themes: themes)
        try? FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(saved).write(to: Self.file, options: .atomic)
    }

    private func restore() {
        guard let data = try? Data(contentsOf: Self.file),
              let saved = try? JSONDecoder().decode(Saved.self, from: data), saved.year == Self.year,
              let stats = try? JSONDecoder().decode(WrappedStats.self, from: Data(saved.stats.utf8)) else { return }
        self.stats = stats
        self.themes = saved.themes
        phase = .done
    }
}
