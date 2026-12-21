import AVKit
import SwiftUI

/// Videos a message names by path ("/tmp/rec/demo.mp4"): a "Play video" button for each existing
/// one, fetched only when tapped (see `FileLoader.loadVideo`), then played inline.
struct NamedVideos: View {
    let paths: [String]
    let palette: ChatPalette
    let exists: ([String]) async -> [String]
    let load: (String) async -> FileLoader.VideoResult
    @State private var found: [String]?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(found ?? [], id: \.self) { NamedVideo(path: $0, palette: palette, load: load) }
        }
        .task(id: paths) {
            let unknown = paths.filter { NamedImages.known[$0] == nil }
            if !unknown.isEmpty {
                let there = Set(await exists(unknown))
                for p in unknown { NamedImages.known[p] = there.contains(p) }
            }
            found = paths.filter { NamedImages.known[$0] == true }
        }
    }
}

private struct NamedVideo: View {
    let path: String
    let palette: ChatPalette
    let load: (String) async -> FileLoader.VideoResult
    @State private var state: Phase = .idle
    @State private var fullScreen = false
    enum Phase: Equatable { case idle, loading, shown(URL), failed(String) }

    var body: some View {
        switch state {
        case .shown(let url):
            VideoFileView(url: url)
                .aspectRatio(16 / 9, contentMode: .fit)
                .frame(maxWidth: 320 * 16 / 9, maxHeight: 320)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(alignment: .topTrailing) {
                    Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") { fullScreen = true }
                        .labelStyle(.iconOnly).padding(8)
                        .background(.ultraThinMaterial, in: Circle()).padding(8)
                }
                .sheet(isPresented: $fullScreen) {
                    VideoPlayer(player: AVPlayer(url: url)).ignoresSafeArea()
                }
        default:
            Button {
                guard state != .loading else { return }
                state = .loading
                Task {
                    switch await load(path) {
                    case .video(let url): state = .shown(url)
                    case .notFound: state = .failed("Not found on the machine")
                    case .notFoundAt(let where_): state = .failed("Not found: \(where_)")
                    case .tooBig: state = .failed("Larger than 100 MB")
                    case .notVideo: state = .failed("Not a video")
                    case .failed(let why): state = .failed(why)
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    if state == .loading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "play.rectangle")
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Play video").font(.footnote.weight(.semibold))
                        Text(failure ?? (path as NSString).lastPathComponent)
                            .font(.caption).foregroundStyle(palette.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(palette.bubble, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(PressStyle())
            .foregroundStyle(palette.text)
            .accessibilityHint("Loads \(path) from the machine")
        }
    }

    private var failure: String? { if case .failed(let why) = state { why } else { nil } }
}

/// A downloaded video file, played with AVKit; the file goes when the view does.
struct VideoFileView: View {
    let url: URL
    @State private var player: AVPlayer?

    var body: some View {
        VideoPlayer(player: player)
            .onAppear { if player == nil { player = AVPlayer(url: url) } }
            .onDisappear {
                player?.pause()
                FileLoader.discardVideo(url)
            }
    }
}
