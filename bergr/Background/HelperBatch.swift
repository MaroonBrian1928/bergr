import SwiftUI

/// Machines whose push helper is missing or outdated, collected while they are checked and shown
/// in one sheet (at most once per launch), instead of one alert and one test push per machine.
struct HelperBatch {
    static let settleSeconds = 2.0
    /// Each install runs on its own machine over its own connection, so they all go at once;
    /// the cap only guards against an unusually long machine list.
    static let parallel = 16

    enum Phase: Equatable { case collecting, presented, closed }
    enum RowState: Equatable { case waiting, installing, done, failed(String) }
    struct Row: Identifiable, Equatable {
        let id: UUID
        var name: String
        /// The installed helper version; nil when there is none.
        var installed: Int?
        var target: Int
        var selected = true
        var state = RowState.waiting
    }

    private(set) var phase = Phase.collecting
    private(set) var rows: [Row] = []
    /// Update All was pressed.
    private(set) var started = false
    /// The machine the single test alert came from.
    private(set) var testHost: UUID?
    var testNote: String?

    var isPresented: Bool { phase == .presented }
    var finished: Bool {
        started && !rows.contains { $0.selected && ($0.state == .waiting || $0.state == .installing) }
    }

    /// Adds a machine (once). Declined machines, and any after the sheet was answered, wait for
    /// the next launch or Settings. True when it was added.
    @discardableResult
    mutating func offer(_ row: Row, declined: Set<String>) -> Bool {
        guard phase != .closed, !started, !declined.contains(row.id.uuidString) else { return false }
        if let i = rows.firstIndex(where: { $0.id == row.id }) {
            rows[i].installed = row.installed
            return false
        }
        rows.append(row)
        return true
    }

    mutating func present() {
        if phase == .collecting, !rows.isEmpty { phase = .presented }
    }

    mutating func setSelected(_ id: UUID, _ selected: Bool) {
        guard !started, let i = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[i].selected = selected
    }

    mutating func setState(_ id: UUID, _ state: RowState) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[i].state = state
    }

    /// Settings installed there itself.
    mutating func drop(_ id: UUID) {
        if !started { rows.removeAll { $0.id == id } }
    }

    /// The machines to decline.
    mutating func notNow() -> [UUID] {
        phase = .closed
        return started ? [] : rows.map(\.id)
    }

    mutating func updateAll() -> (install: [UUID], decline: [UUID]) {
        guard !started else { return ([], []) }
        started = true
        return (rows.filter(\.selected).map(\.id), rows.filter { !$0.selected }.map(\.id))
    }

    /// True for the first machine that asks: it sends the batch's only test alert.
    mutating func claimTest(_ id: UUID) -> Bool {
        guard testHost == nil else { return false }
        testHost = id
        return true
    }

    mutating func close() { phase = .closed }

    var title: String {
        let verb = rows.contains { $0.installed != nil } ? "Update" : "Install"
        if rows.count == 1, let row = rows.first { return "\(verb) the helper on \(row.name)" }
        return "\(verb) the helper on \(rows.count) machines"
    }

    var summary: String {
        let chosen = rows.filter(\.selected)
        let done = chosen.filter { $0.state == .done }.count
        let failed = chosen.count - done
        var text = done == chosen.count ? (chosen.count == 1 ? "Done." : "All \(done) machines are up to date.")
            : "\(done) updated, \(failed) failed."
        if let testNote { text += " " + testNote }
        return text
    }

    #if DEBUG
    static func preview(_ mode: String) -> HelperBatch {
        var batch = HelperBatch()
        let names = ["workstation", "build-box", "laptop"]
        let installed: [Int?] = [21, 19, nil]
        for (i, name) in names.enumerated() {
            batch.offer(Row(id: UUID(), name: name, installed: installed[i], target: 22), declined: [])
        }
        if mode == "run" {
            _ = batch.updateAll()
            batch.rows[0].state = .done
            batch.rows[1].state = .installing
            batch.rows[2].state = .failed("Python 3 isn't installed")
        } else {
            batch.rows[2].selected = false
        }
        batch.present()
        return batch
    }
    #endif
}

struct HelperUpdateSheet: View {
    let push: PushRegistration
    private var batch: HelperBatch { push.helperBatch }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(batch.rows) { row in rowView(row) }
                } header: {
                    // The switches beside the names only pick machines.
                    if !batch.started { Text("Machines to update") }
                } footer: {
                    Text(batch.finished ? batch.summary
                         : "The helper watches your agents with herdr-core and alerts you when one needs you. It runs as a user service, never as root.")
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

    @ViewBuilder private func rowView(_ row: HelperBatch.Row) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name)
                Text(row.installed.map { "v\($0) → v\(row.target)" } ?? "Not installed → v\(row.target)")
                    .font(.footnote).foregroundStyle(.secondary)
                if case .failed(let reason) = row.state {
                    Text(reason).font(.footnote).foregroundStyle(.red)
                }
            }
            Spacer()
            if !batch.started {
                Toggle(row.name, isOn: Binding(get: { row.selected }, set: { push.setHelperSelected(row.id, $0) }))
                    .labelsHidden()
            } else if !row.selected {
                Text("Skipped").font(.footnote).foregroundStyle(.secondary)
            } else {
                switch row.state {
                case .waiting, .installing: ProgressView()
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .failed:
                    Button("Retry") { push.retryHelper(row.id) }.buttonStyle(.bordered)
                }
            }
        }
        .accessibilityIdentifier("helper-row-\(row.name)")
    }

    /// "Update All" when every machine is picked, else "Update 2 Machines"; "Install" when none has it yet.
    static func actionTitle(_ rows: [(selected: Bool, missing: Bool)]) -> String {
        let picked = rows.filter(\.selected)
        let verb = !picked.isEmpty && picked.allSatisfy(\.missing) ? "Install" : "Update"
        if picked.count == rows.count { return "\(verb) All" }
        return picked.count == 1 ? "\(verb) 1 Machine" : "\(verb) \(picked.count) Machines"
    }

    @ViewBuilder private var buttons: some View {
        VStack(spacing: 8) {
            // Beside the button, not in the list: with many machines it would be out of sight.
            #if os(iOS)
            EndDelegatedToggle(helpersReady: batch.finished).padding(.bottom, 8)
            #endif
            if !batch.started {
                Button { push.updateAllHelpers() } label: {
                    Text(Self.actionTitle(batch.rows.map { ($0.selected, $0.installed == nil) }))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!batch.rows.contains(where: \.selected))
                Button("Not Now") { push.closeHelperBatch() }
            } else {
                Button { push.closeHelperBatch() } label: {
                    Text(batch.finished ? "Done" : "Updating…").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!batch.finished)
            }
        }
    }
}
