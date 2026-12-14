import SwiftUI
import SSHTransport

/// Asking before making a Wrapped: what's read, on which machines, and what goes where.
struct WrappedSetup: View {
    @Environment(HostStore.self) private var hosts
    @Environment(KeyLibrary.self) private var keys
    let sessions: SessionStore
    var started: () -> Void = {}
    @State private var picked: Set<Host.ID> = []
    @State private var engines: [WrappedThemes.Engine] = []
    @State private var probing = true
    @State private var engine: WrappedThemes.Engine?
    /// Each engine's models, from its machine. nil picks the CLI's own default.
    @State private var models: [String: WrappedThemes.Models] = [:]
    @State private var model: String?
    /// The person chose (Off included): probing no longer picks for them.
    @State private var chose = false

    private var machines: [Host] { hosts.hosts.filter { !$0.isDemo } }

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Your \(String(WrappedJob.year)) Wrapped").font(.largeTitle.bold())
                    Text("Your year with your agents, in a few cards.").foregroundStyle(.secondary)
                }
                .listRowBackground(Color.clear)
            }
            Section {
                ForEach(machines) { host in
                    Toggle(host.name.isEmpty ? host.target.host : host.name, isOn: Binding(
                        get: { picked.contains(host.id) },
                        set: { if $0 { picked.insert(host.id) } else { picked.remove(host.id) } }))
                }
            } header: {
                Text("Machines")
            } footer: {
                Text("Bergr reads each machine's prompt history and agent sessions from Claude Code, Codex and Antigravity. It counts them there and sends this device the totals and a few of your prompts to quote.")
            }
            Section {
                Picker("Themes", selection: Binding(get: { engine }, set: { if $0 != engine { engine = $0; chose = true } })) {
                    Text("Off").tag(WrappedThemes.Engine?.none)
                    // Only the checked machines' agents: an unchecked machine isn't connected to.
                    ForEach(engines.filter { picked.contains($0.host) }) { Text($0.label).tag(Optional($0)) }
                }
                if let engine, let m = models[engine.id], !m.models.isEmpty || m.default != nil {
                    Picker("Model", selection: $model) {
                        Text(m.default.map { "Default (\($0))" } ?? "Default").tag(String?.none)
                        ForEach(m.models, id: \.self) { Text($0).tag(Optional($0)) }
                    }
                }
                if probing {
                    LabeledContent("Looking for agents") { ProgressView() }.foregroundStyle(.secondary)
                }
            } footer: {
                if case let .agent(cli, _, _) = engine {
                    Text("Sends about 20 short snippets of your prompts per project to \(WrappedThemes.provider(cli)), on your \(WrappedThemes.agentName(cli)) plan, with \(model ?? models[engine?.id ?? ""]?.default ?? "its default model").")
                } else {
                    Text("Optional. An agent names your themes and sums up your projects.")
                }
            }
            Section {
                Button {
                    WrappedJob.shared.start(hosts: machines.filter { picked.contains($0.id) }, sessions: sessions, keys: keys, engine: engine, model: model)
                    started()
                } label: {
                    Text("Make my Wrapped").frame(maxWidth: .infinity).bold()
                }
                .disabled(picked.isEmpty)
            } footer: {
                Text("It runs in the background. You'll get a notification when it's ready.")
            }
        }
        .onChange(of: engine) { model = nil }
        // Unchecking the theme engine's machine turns themes off rather than skipping them silently.
        .onChange(of: picked) { if let engine, !picked.contains(engine.host) { self.engine = nil } }
        .task {
            picked = Set(machines.map(\.id))
            // Every machine at once; each one's agents show as soon as it answers.
            await withTaskGroup(of: [(WrappedThemes.Engine, WrappedThemes.Models)].self) { group in
                for host in machines {
                    group.addTask { @MainActor in await WrappedJob.engines(on: host, sessions: sessions, keys: keys) }
                }
                for await probed in group {
                    for (e, m) in probed { models[e.id] = m }
                    engines += probed.map(\.0)
                    // Only a checked machine's agent is chosen for the person.
                    let found = probed.map(\.0).filter { picked.contains($0.host) }
                    // Claude first (the best results in testing), else the first found.
                    if !chose, engine == nil || !Self.isClaude(engine), let pick = found.first(where: Self.isClaude) ?? (engine == nil ? found.first : nil) {
                        engine = pick
                    }
                }
            }
            probing = false
        }
    }
}

extension WrappedSetup {
    static func isClaude(_ e: WrappedThemes.Engine?) -> Bool {
        if case .agent("claude", _, _) = e { true } else { false }
    }
}

/// Offers the Wrapped once a year when the app opens (December and January).
struct WrappedInviter: ViewModifier {
    @Environment(HostStore.self) private var hosts
    @Environment(KeyLibrary.self) private var keys
    @Environment(\.scenePhase) private var scenePhase
    let sessions: SessionStore
    @State private var showing = false

    static var key: String { "wrapped.invited.\(WrappedJob.year)" }

    func body(content: Content) -> some View {
        content
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .active { WrappedJob.shared.resumeIfNeeded(hosts: hosts.hosts, sessions: sessions, keys: keys) }
            }
            .task {
                let month = Calendar.current.component(.month, from: .now)
                let defaults = UserDefaults.standard
                guard month == 12 || month == 1, !defaults.bool(forKey: Self.key),
                      !defaults.bool(forKey: "bergr.demo"), ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
                      WrappedJob.shared.stats == nil, hosts.hosts.contains(where: { !$0.isDemo }) else { return }
                try? await Task.sleep(for: .seconds(2))  // after the main screen has settled
                guard !Task.isCancelled else { return }
                showing = true
            }
            .sheet(isPresented: $showing) {
                NavigationStack {
                    WrappedSetup(sessions: sessions) { showing = false }
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Not now") { showing = false } } }
                }
                // Asked once a year, however it's closed; Settings has it after that.
                .onAppear { UserDefaults.standard.set(true, forKey: Self.key) }
            }
    }
}
