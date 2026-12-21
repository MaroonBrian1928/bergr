import HerdrKit
import SwiftUI

/// Sheets opened from rows that can go while the sheet is up: a sub-agent finishes, a helper exits,
/// a machine drops out of the update row as its core restarts. A sheet held by such a row closed with
/// it (and lost what was typed), so the screen holds them: put `rowSheets()` on it, and rows open
/// them through the environment.
struct HelperMessageRequest: Identifiable {
    let session: HostSession
    let helper: Terminal
    var id: String { "\(session.host.id.uuidString)|\(helper.address)" }
}

struct CoreUpdateRequest: Identifiable {
    let id = UUID()
    let batch: CoreUpdateBatch
    /// The machines as they were when it opened: they leave the list while their core restarts.
    let sessions: [HostSession]
}

extension EnvironmentValues {
    /// Opens a sub-agent's thread.
    @Entry var openSubagentThread: (@MainActor (SubagentThreadRequest) -> Void)?
    /// Opens the composer for one helper agent.
    @Entry var openHelperMessage: (@MainActor (HelperMessageRequest) -> Void)?
    /// Opens the herdr-core "Update All" sheet.
    @Entry var openCoreUpdate: (@MainActor (CoreUpdateRequest) -> Void)?
}

private struct RowSheets: ViewModifier {
    @State private var thread: SubagentThreadRequest?
    @State private var message: HelperMessageRequest?
    @State private var update: CoreUpdateRequest?

    func body(content: Content) -> some View {
        content
            .environment(\.openSubagentThread) { thread = $0 }
            .environment(\.openHelperMessage) { message = $0 }
            .environment(\.openCoreUpdate) { update = $0 }
            .sheet(item: $thread) { SubagentThreadSheet(source: $0.source, agent: $0.agent) }
            .sheet(item: $message) { HelperMessageSheet(session: $0.session, helper: $0.helper) }
            .sheet(item: $update) { request in CoreUpdateRun(request: request) { update = nil } }
    }
}

extension View {
    func rowSheets() -> some View { modifier(RowSheets()) }
}

/// The update sheet with its progress, for as long as it is open.
private struct CoreUpdateRun: View {
    let request: CoreUpdateRequest
    let close: () -> Void
    @State private var batch: CoreUpdateBatch

    init(request: CoreUpdateRequest, close: @escaping () -> Void) {
        self.request = request
        self.close = close
        _batch = State(initialValue: request.batch)
    }

    var body: some View {
        CoreUpdateSheet(batch: $batch, run: { id in
            guard let session = request.sessions.first(where: { $0.host.id == id }) else { return "not connected" }
            return await CoreUpdates.shared.update(session)
        }, close: close)
    }
}
