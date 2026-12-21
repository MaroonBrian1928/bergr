import SwiftUI

/// Several machines on an older herdr-core: one sheet updates them all at once, each with its own
/// result (like the helper's `HelperBatch`). A single machine keeps its own banner.
struct CoreUpdateBatch: Equatable {
    enum RowState: Equatable { case waiting, updating, done, failed(String) }
    struct Row: Identifiable, Equatable {
        let id: UUID
        var name: String
        var from: String
        var selected = true
        var state = RowState.waiting
    }

    var version: String
    var rows: [Row]
    private(set) var started = false

    var finished: Bool {
        started && !rows.contains { $0.selected && ($0.state == .waiting || $0.state == .updating) }
    }

    /// The connected, non-demo machines still offered this release (not dismissed).
    @MainActor
    static func pending(_ sessions: [HostSession], latest: CoreUpdates.Release?, dismissed: String) -> [HostSession] {
        sessions.filter { session in
            guard !session.host.isDemo, session.state == .connected,
                  let release = CoreUpdates.newer(than: session.coreVersion, latest: latest) else { return false }
            return !dismissed.contains(CoreUpdates.dismissKey(session.host.id, release.version))
        }
    }

    mutating func setSelected(_ id: UUID, _ selected: Bool) {
        guard !started, let i = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[i].selected = selected
    }

    mutating func setState(_ id: UUID, _ state: RowState) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[i].state = state
    }

    /// The machines to update, all at once.
    mutating func start() -> [UUID] {
        guard !started else { return [] }
        started = true
        let picked = rows.filter(\.selected).map(\.id)
        for id in picked { setState(id, .updating) }
        return picked
    }

    /// "Update All" when every machine is picked, else "Update 2 Machines".
    var actionTitle: String {
        let picked = rows.filter(\.selected).count
        if picked == rows.count { return "Update All" }
        return picked == 1 ? "Update 1 Machine" : "Update \(picked) Machines"
    }

    var title: String { "Update herdr-core on \(rows.count) machines" }

    var summary: String {
        let chosen = rows.filter(\.selected)
        let done = chosen.filter { $0.state == .done }.count
        if done == chosen.count { return chosen.count == 1 ? "Done." : "All \(done) machines are up to date." }
        return "\(done) updated, \(chosen.count - done) failed."
    }

    #if DEBUG
    /// `-bergr.coreSheet choose|run`: three made-up machines, for screenshots.
    static func preview(_ mode: String) -> CoreUpdateBatch {
        var batch = CoreUpdateBatch(version: "0.1.22", rows: [
            Row(id: UUID(), name: "workstation", from: "0.1.20"),
            Row(id: UUID(), name: "build-box", from: "0.1.19"),
            Row(id: UUID(), name: "laptop", from: "0.1.21"),
        ])
        if mode == "run" {
            let ids = batch.start()
            batch.setState(ids[0], .done)
            batch.setState(ids[2], .failed("download failed"))
        } else {
            batch.rows[2].selected = false
        }
        return batch
    }
    #endif
}

/// The Agents list row standing in for one banner per machine.
struct CoreUpdateAllRow: View {
    let sessions: [HostSession]
    @State private var batch: CoreUpdateBatch?
    @AppStorage("coreUpdate.dismissed") private var dismissed = ""
    private let updates = CoreUpdates.shared

    var body: some View {
        let version = updates.latest?.version ?? ""
        HStack(spacing: 10) {
            Image(systemName: "arrow.down.circle").foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text("herdr-core \(version) is available on \(sessions.count) machines")
                    .font(.footnote.weight(.semibold))
                Text("Updating keeps your terminals running.").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("Update…") {
                batch = CoreUpdateBatch(version: version, rows: sessions.map {
                    .init(id: $0.host.id, name: $0.host.name, from: $0.coreVersion ?? "?")
                })
            }
            .font(.footnote.weight(.semibold))
            .buttonStyle(.borderedProminent)
            Button("Not now", systemImage: "xmark") {
                for s in sessions { dismissed = CoreUpdates.dismissing(s.host.id, version, in: dismissed) }
            }
            .labelStyle(.iconOnly).font(.footnote).foregroundStyle(.secondary)
            .buttonStyle(.borderless).frame(width: 32, height: 32).contentShape(Rectangle())
        }
        .accessibilityIdentifier("core-update-all")
        .sheet(isPresented: Binding(get: { batch != nil }, set: { if !$0 { batch = nil } })) {
            if let current = batch {
                CoreUpdateSheet(batch: Binding(get: { batch ?? current }, set: { batch = $0 })) { id in
                    guard let session = sessions.first(where: { $0.host.id == id }) else { return "not connected" }
                    return await updates.update(session)
                } close: { batch = nil }
            }
        }
    }
}

struct CoreUpdateSheet: View {
    @Binding var batch: CoreUpdateBatch
    /// Updates one machine; nil when it worked, else the reason.
    let run: @MainActor (UUID) async -> String?
    let close: () -> Void

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(batch.rows) { row in rowView(row) }
                } footer: {
                    Text(batch.finished ? batch.summary
                         : "Each machine updates to herdr-core \(batch.version) at the same time. Your terminals keep running.")
                }
            }
            .navigationTitle(batch.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .safeAreaInset(edge: .bottom) { buttons.padding().background(.bar) }
        }
        .presentationDetents([.fraction(0.75), .large])
        .interactiveDismissDisabled(batch.started && !batch.finished)
    }

    @ViewBuilder private func rowView(_ row: CoreUpdateBatch.Row) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name)
                Text("\(row.from) → \(batch.version)").font(.footnote).foregroundStyle(.secondary)
                if case .failed(let reason) = row.state {
                    Text(reason).font(.footnote).foregroundStyle(.red)
                }
            }
            Spacer()
            if !batch.started {
                Toggle(row.name, isOn: Binding(get: { row.selected }, set: { batch.setSelected(row.id, $0) }))
                    .labelsHidden()
            } else if !row.selected {
                Text("Skipped").font(.footnote).foregroundStyle(.secondary)
            } else {
                switch row.state {
                case .waiting, .updating: ProgressView()
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .failed:
                    Button("Retry") { Task { await update([row.id]) } }.buttonStyle(.bordered)
                }
            }
        }
        .accessibilityIdentifier("core-row-\(row.name)")
    }

    @ViewBuilder private var buttons: some View {
        VStack(spacing: 8) {
            if !batch.started {
                Button { Task { await update(batch.start()) } } label: {
                    Text(batch.actionTitle).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!batch.rows.contains(where: \.selected))
                Button("Not Now", action: close)
            } else {
                Button(action: close) {
                    Text(batch.finished ? "Done" : "Updating…").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!batch.finished)
            }
        }
    }

    /// All in parallel: each machine updates over its own connection.
    private func update(_ ids: [UUID]) async {
        await withTaskGroup(of: Void.self) { group in
            for id in ids {
                group.addTask { @MainActor in
                    batch.setState(id, .updating)
                    let failure = await run(id)
                    batch.setState(id, failure.map { .failed($0) } ?? .done)
                }
            }
        }
    }
}

#if DEBUG
/// `-bergr.coreSheet choose|run`: the sheet over the app, for screenshots.
struct CoreSheetPreview: ViewModifier {
    @State private var batch = UserDefaults.standard.string(forKey: "bergr.coreSheet").map(CoreUpdateBatch.preview)

    func body(content: Content) -> some View {
        content.sheet(isPresented: Binding(get: { batch != nil }, set: { if !$0 { batch = nil } })) {
            if let current = batch {
                CoreUpdateSheet(batch: Binding(get: { batch ?? current }, set: { batch = $0 })) { _ in nil }
                    close: { batch = nil }
            }
        }
    }
}
#endif
