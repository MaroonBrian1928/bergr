import SwiftUI

/// The year in review. Made by `WrappedJob` (which keeps going when this screen closes).
struct WrappedScreen: View {
    let sessions: SessionStore?
    @State private var job = WrappedJob.shared
    @State private var setup = false

    static var year: Int { WrappedJob.year }

    var body: some View {
        Group {
            // Not while a run is going: the last year's story would show without its themes (a
            // new run drops them) until the agent answers.
            if let stats = job.stats, stats.prompts.total > 0, !setup, !job.running {
                WrappedStory(stats: stats, themes: job.themes)
            } else if job.running {
                VStack(spacing: 12) {
                    ProgressView()
                    Text(progress).font(.headline)
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(job.machines, id: \.name) { m in
                            LabeledContent(m.name, value: m.state).font(.subheadline)
                        }
                    }
                    .frame(maxWidth: 280)
                    Text("You can leave. You'll get a notification when it's ready.")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("Cancel", role: .cancel) { job.cancel() }
                }
                .padding(32)
            } else if let sessions {
                VStack(spacing: 0) {
                    if case let .failed(why) = job.phase { Text(why).font(.footnote).foregroundStyle(.red).padding(.top) }
                    WrappedSetup(sessions: sessions) { setup = false }
                }
            }
        }
        .navigationTitle("\(String(Self.year)) Wrapped")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if job.stats != nil, !job.running, sessions != nil {
                Button(setup ? "Cancel" : "Make again", systemImage: setup ? "xmark" : "arrow.clockwise") { setup.toggle() }
            }
        }
        .onAppear { job.watching = true }
        .onDisappear { job.watching = false }
    }

    private var progress: String {
        switch job.phase {
        case let .themes(what): "\(what)…"
        default: "Counting your year…"
        }
    }
}

