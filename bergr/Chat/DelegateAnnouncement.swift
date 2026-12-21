import SwiftUI

/// Shows, once, that `/delegate` exists: nothing on screen gives it away.
enum DelegateAnnouncement {
    static let key = "delegate.announced"

    /// `-bergr.announceDelegate YES` shows it anyway, to check its design.
    static var forced: Bool { debugFlag("bergr.announceDelegate") }

    static var announced: Bool {
        UserDefaults.standard.bool(forKey: key) || SharedSettings.defaults.bool(forKey: key)
    }

    /// In both places and at once, like `LookAnnouncement.markAnnounced`.
    static func markAnnounced() {
        for d in [UserDefaults.standard, SharedSettings.defaults] {
            d.set(true, forKey: key)
            d.synchronize()
        }
    }

    /// Without machines there is nobody to delegate to yet: it waits for a later launch. One
    /// announcement per launch: the themes one goes first.
    static func shouldShow(announced: Bool, hasMachines: Bool, themesPending: Bool) -> Bool {
        !announced && hasMachines && !themesPending
    }
}

struct DelegateAnnouncer: ViewModifier {
    let sessions: SessionStore
    @Environment(HostStore.self) private var hosts
    @State private var showing = false

    func body(content: Content) -> some View {
        content
            .task {
                if !DelegateAnnouncement.forced {
                    guard !LookAnnouncement.suppressed else { return }
                    let themesPending = !LookAnnouncement.announced && !LookAnnouncement.inUse(LookAnnouncement.look)
                    guard DelegateAnnouncement.shouldShow(announced: DelegateAnnouncement.announced,
                                                          hasMachines: hosts.hosts.contains { !$0.isDemo },
                                                          themesPending: themesPending) else { return }
                }
                // After the main screen has settled, not over the launch.
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                showing = true
            }
            .sheet(isPresented: $showing) {
                DelegateIntroSheet(sessions: sessions) { showing = false }
                    // Marked once it is really on screen; closing it any way counts.
                    .onAppear { DelegateAnnouncement.markAnnounced() }
            }
    }
}

private struct DelegateIntroSheet: View {
    let sessions: SessionStore
    let done: () -> Void
    @Environment(HostStore.self) private var hosts
    /// The content's height: the sheet is as tall as it, no taller.
    @State private var height: CGFloat = 460
    @Environment(\.colorScheme) private var scheme
    @ActiveLook private var look

    var body: some View {
        let palette = ChatPalette.of(scheme, look: look)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Hand off a task with /delegate").font(.title2.bold())
                example(palette)
                Text("In any chat, type /delegate and a task. A second agent starts on it in the same folder, and shows up under that chat while it works.")
                    .fixedSize(horizontal: false, vertical: true)
                StarterOffer(sessions: connected, accent: palette.accent)
                #if os(iOS)
                VStack(alignment: .leading, spacing: 6) {
                    EndDelegatedToggle().font(.subheadline).tint(palette.accent)
                    Text(EndDelegatedToggle.note)
                        .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                #endif
                Button(action: done) {
                    Text("Got It").frame(maxWidth: .infinity).padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .tint(palette.accent)
                .foregroundStyle(palette.onAccent)
                .accessibilityIdentifier("delegate-intro-done")
            }
            .padding([.horizontal, .top], 24)
            // The home indicator's space comes below it already.
            .padding(.bottom, 8)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        #if os(iOS)
        // Taller than the screen (big text): the system caps it, and it scrolls.
        .presentationDetents([.height(height)])
        #else
        .frame(width: 440, height: min(height, 640))
        #endif
    }

    /// Connected machines, each once.
    private var connected: [HostSession] {
        let hidden = SameMachine.duplicates(hosts.hosts.map { ($0, sessions.existing($0.id)?.coreName) })
        return hosts.hosts.filter { !hidden.keys.contains($0.id) }
            .compactMap { sessions.existing($0.id) }.filter { $0.state == .connected }
    }

    /// The reply bar as it looks with the command typed.
    private func example(_ palette: ChatPalette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("reviewer").foregroundStyle(palette.onAccent)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(palette.accent, in: Capsule())
                Text("worker").foregroundStyle(palette.text)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(palette.bubble, in: Capsule())
            }
            .font(.footnote.weight(.semibold))
            HStack(spacing: 8) {
                (Text("/delegate").fontWeight(.semibold).foregroundStyle(palette.accent)
                    + Text(" check my last commit").foregroundStyle(palette.text))
                    .lineLimit(2)
                Spacer(minLength: 0)
                Image(systemName: "arrow.up").font(.footnote.weight(.semibold))
                    .foregroundStyle(palette.onAccent)
                    .frame(width: 30, height: 30)
                    .background(palette.accent, in: Circle())
            }
            .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 8)
            .background(palette.background, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(palette.border))
        }
        .accessibilityElement()
        .accessibilityLabel("Example: /delegate check my last commit")
    }
}

/// Offers the starter agents for the machines that have none; else says where agents come from.
private struct StarterOffer: View {
    let sessions: [HostSession]
    let accent: Color
    @State private var missing: [HostSession] = []
    @State private var adding = false
    @State private var results: [Outcome] = []

    private struct Outcome: Identifiable {
        let id: UUID
        let machine: String
        let text: String
        let ok: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if missing.isEmpty, results.isEmpty {
                note("The agents you can pick are the herdr-core templates on that machine.")
            }
            ForEach(results) { result in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(result.ok ? .green : .orange)
                        .accessibilityLabel(result.ok ? "Done" : "Failed")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(result.machine).fontWeight(.semibold)
                        Text(result.text).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.primary)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("starter-result")
            }
            if !missing.isEmpty {
                note("\(missing.map(\.host.name).formatted(.list(type: .and))) \(missing.count == 1 ? "has" : "have") no agents to pick yet. Bergr can add some for what is installed there (Claude, Codex, Antigravity), as files in ~/.config/herdr-core/templates.")
                Button {
                    Task { await add() }
                } label: {
                    HStack(spacing: 8) {
                        if adding { ProgressView().controlSize(.small) }
                        Text(adding ? "Adding…" : "Add Starter Agents")
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 4)
                }
                .buttonStyle(.bordered)
                .tint(accent)
                .disabled(adding)
                .accessibilityIdentifier("add-starters")
            }
        }
        // Machines connect while it's open.
        .task(id: sessions.map(\.host.id)) { await look() }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func look() async {
        guard !adding else { return }
        var found: [HostSession] = []
        for session in sessions where !session.isWindowsHost {
            // Only a machine that answered "none": not one that couldn't be asked.
            if let list = try? await session.listTemplates(), list.isEmpty { found.append(session) }
        }
        guard !Task.isCancelled else { return }
        missing = found
    }

    private func add() async {
        adding = true
        defer { adding = false }
        var failed: [HostSession] = []
        results = []
        for session in missing {
            do {
                let names = try await StarterTemplates.seed(session)
                results.append(Outcome(id: session.host.id, machine: session.host.name,
                                       text: names.isEmpty ? "Already there" : "Added " + names.formatted(.list(type: .and)), ok: true))
            } catch {
                results.append(Outcome(id: session.host.id, machine: session.host.name, text: error.localizedDescription, ok: false))
                failed.append(session)
            }
        }
        missing = failed
    }
}
