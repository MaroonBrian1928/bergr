import ImageIO
import SwiftUI

/// The agent's task list: what's done, what's under way, what's still to come.
struct PlanCard: View {
    let steps: [ChatFeed.PlanStep]
    let palette: ChatPalette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var done: Int { steps.filter { $0.status == "completed" }.count }
    private var motion: Animation { reduceMotion ? .easeOut(duration: 0.2) : .smooth(duration: 0.35) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Plan")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(palette.text)
                Spacer(minLength: 8)
                Text("\(done) of \(steps.count) done")
                    .font(.footnote)
                    .foregroundStyle(palette.secondary)
                    .monospacedDigit()
            }
            ForEach(steps.indices, id: \.self) { i in
                StepRow(step: steps[i], palette: palette, motion: motion)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.codeBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Plan, \(done) of \(steps.count) done")
    }

    private struct StepRow: View {
        let step: ChatFeed.PlanStep
        let palette: ChatPalette
        let motion: Animation

        private var completed: Bool { step.status == "completed" }
        private var inProgress: Bool { step.status == "in_progress" }
        private var symbol: String {
            switch step.status {
            case "completed": "checkmark.circle.fill"
            case "in_progress": "circle.inset.filled"
            default: "circle"
            }
        }
        private var status: String {
            switch step.status {
            case "completed": "done"
            case "in_progress": "in progress"
            default: "to do"
            }
        }

        var body: some View {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: symbol)
                    .font(.body)
                    .foregroundStyle(inProgress ? palette.accent : palette.secondary)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 22)
                Text(step.text)
                    .font(.subheadline)
                    .fontWeight(inProgress ? .medium : .regular)
                    .foregroundStyle(completed ? palette.secondary : palette.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(minHeight: 28, alignment: .top)
            .animation(motion, value: step.status)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(step.text), \(status)")
        }
    }
}

/// An image in the conversation. Tap to see it full size, and share it.
///
/// Decoding a JPEG is slow, and this view's body runs on every chat update: it shows a copy
/// shrunk to its display size, made once off the main thread and cached, and decodes the full
/// image only when opened.
/// An image to show full screen.
struct ViewedImage: Identifiable {
    let id = UUID()
    let image: PlatformImage
}

extension EnvironmentValues {
    /// Opens an image full screen from the screen that set it (the chat), not from the image's
    /// row: a row in the chat's lazy list can be rebuilt or dropped while its cover is up, which
    /// left a black screen with nothing to close it.
    @Entry var showImage: ((PlatformImage) -> Void)?
}

struct ImageBubble: View {
    let data: Data
    let fromUser: Bool
    let palette: ChatPalette
    @Environment(\.showImage) private var showImage
    @State private var thumb: PlatformImage?
    @State private var animation: GIFAnimation?
    @State private var full: PlatformImage?
    @State private var showing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if let size = ImageThumbs.pixelSize(data) {
                Button {
                    guard let image = PlatformImage(data: data) else { return }
                    if let showImage { return showImage(image) }
                    full = image
                    showing = true
                } label: {
                    // Its own size, at most 240 × 260 and in proportion, so it sits against its side
                    // instead of in the middle of a wider box.
                    let scale = min(240 / max(size.width, 1), 260 / max(size.height, 1), 1)
                    let frame = CGSize(width: size.width * scale, height: size.height * scale)
                    ZStack {
                        palette.bubble
                        if let animation, !reduceMotion {
                            TimelineView(.animation) { context in
                                Image(decorative: animation.frame(at: context.date.timeIntervalSinceReferenceDate), scale: 1)
                                    .resizable()
                            }
                        } else if let thumb {
                            Image(platformImage: thumb).resizable()
                        }
                    }
                    .frame(width: frame.width, height: frame.height)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: fromUser ? .trailing : .leading)
                .contentShape(Rectangle())
                .accessibilityLabel(fromUser ? "Your image" : "Image from the agent")
                .accessibilityHint("Opens the image full screen, to zoom")
                .platformCover(isPresented: $showing) {
                    // No zoom transition: its drag-to-close gesture took every pinch and pan.
                    if let full { ImageViewer(image: full) }
                }
            } else {
                Label("Image", systemImage: "photo")
                    .font(.footnote)
                    .foregroundStyle(palette.secondary)
                    .frame(maxWidth: .infinity, alignment: fromUser ? .trailing : .leading)
            }
        }
        .task(id: data.count) {
            thumb = await ImageThumbs.thumbnail(data)
            animation = await GIFAnimation.load(data)
        }
    }
}

/// The frames of an animated GIF, downscaled so a long one stays small in memory.
struct GIFAnimation: Sendable {
    let frames: [CGImage]
    /// Seconds each frame shows.
    let delays: [Double]
    let duration: Double

    static let maxPixels = 400
    static let maxFrames = 80

    /// nil unless `data` is a GIF with more than one frame. Past `maxFrames`, every nth frame is
    /// kept and shows for the delays of the ones it stands for.
    static func decode(_ data: Data, maxPixels: Int = maxPixels, maxFrames: Int = maxFrames) -> GIFAnimation? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              (CGImageSourceGetType(source) as String?) == "com.compuserve.gif" else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 1 else { return nil }
        func delay(_ i: Int) -> Double {
            let gif = (CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any])?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let d = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
            return d < 0.02 ? 0.1 : d
        }
        let step = max(1, Int((Double(count) / Double(max(maxFrames, 1))).rounded(.up)))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        var frames: [CGImage] = []
        var delays: [Double] = []
        for i in stride(from: 0, to: count, by: step) {
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, i, options as CFDictionary) else { continue }
            frames.append(image)
            delays.append((i..<min(i + step, count)).reduce(0) { $0 + delay($1) })
        }
        guard frames.count > 1 else { return nil }
        return GIFAnimation(frames: frames, delays: delays, duration: delays.reduce(0, +))
    }

    static func load(_ data: Data) async -> GIFAnimation? {
        await Task.detached(priority: .userInitiated) { decode(data) }.value
    }

    /// The frame showing `time` seconds in, looping.
    func frame(at time: Double) -> CGImage {
        var t = time.truncatingRemainder(dividingBy: max(duration, 0.01))
        for (i, d) in delays.enumerated() {
            if t < d { return frames[i] }
            t -= d
        }
        return frames[frames.count - 1]
    }
}

/// Small copies of conversation images, for display.
enum ImageThumbs {
    private static let cache = NSCache<NSString, PlatformImage>()

    /// Each image's pixel size, read once (see `PixelSizeCache`). Used from `body`, so it must
    /// stay a cache hit there.
    @MainActor private static let sizes = PixelSizeCache(read: readPixelSize)

    /// Width and height in points, from the cache: the file's header is read once per image.
    @MainActor static func pixelSize(_ data: Data) -> CGSize? { sizes.size(of: data) }

    /// The file's header, read without decoding the image.
    static func readPixelSize(_ data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              var w = props[kCGImagePropertyPixelWidth] as? CGFloat,
              var h = props[kCGImagePropertyPixelHeight] as? CGFloat else { return nil }
        if let o = props[kCGImagePropertyOrientation] as? UInt32, (5...8).contains(o) { swap(&w, &h) }
        return CGSize(width: w, height: h)
    }

    /// Identifies an image by its size and its first and last 64 bytes.
    static func cacheKey(_ data: Data) -> String {
        "\(data.count)-\(data.prefix(64).hashValue)-\(data.suffix(64).hashValue)"
    }

    /// A copy at most 260 points (in screen pixels) on its long side, decoded off the main thread.
    static func thumbnail(_ data: Data) async -> PlatformImage? {
        let key = cacheKey(data) as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let maxPixels = 260 * 3
        let image = await Task.detached(priority: .userInitiated) { () -> PlatformImage? in
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { PlatformImage.make(cgImage: $0) }
        }.value
        if let image { cache.setObject(image, forKey: key) }
        return image
    }
}

/// Pixel sizes of images, read once per image: `read` runs on the first request for an image and
/// its answer (or "not an image") is kept for the rest.
@MainActor
final class PixelSizeCache {
    /// Stored for data that is not an image: `.zero` is never a real size.
    private var sizes: [String: CGSize] = [:]
    private let read: (Data) -> CGSize?
    /// How many times `read` has run.
    private(set) var reads = 0

    init(read: @escaping (Data) -> CGSize?) { self.read = read }

    func size(of data: Data) -> CGSize? {
        let key = ImageThumbs.cacheKey(data)
        if let hit = sizes[key] { return hit == .zero ? nil : hit }
        reads += 1
        let size = read(data)
        sizes[key] = size ?? .zero
        return size
    }
}

/// Where an image will be, while it arrives: its size (the same box an `ImageBubble` takes, so
/// nothing moves when it lands), softly pulsing.
struct ImagePlaceholder: View {
    let width: Double?
    let height: Double?
    let fromUser: Bool
    let palette: ChatPalette
    /// For an image held back on an expensive network: its size, and what a tap does.
    var sizeText: String? = nil
    var fetching = false
    var fetch: (() -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    var body: some View {
        let w = max(width ?? 240, 1), h = max(height ?? 180, 1)
        let scale = min(240 / w, 260 / h, 1)
        RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(palette.bubble)
            .overlay {
                VStack(spacing: 4) {
                    Image(systemName: fetch == nil ? "photo" : "arrow.down.circle")
                        .font(.title3)
                        .foregroundStyle(palette.secondary.opacity(0.6))
                    if let sizeText, !fetching {
                        Text(sizeText).font(.caption2).foregroundStyle(palette.secondary)
                    }
                }
            }
            .frame(width: w * scale, height: h * scale)
            .opacity(fetch == nil || fetching ? (dim ? 0.55 : 1) : 1)
            .contentShape(Rectangle())
            .onTapGesture { if !fetching { fetch?() } }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: fromUser ? .trailing : .leading)
            .onAppear {
                guard !reduceMotion, fetch == nil || fetching else { return }
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { dim = true }
            }
            // Ends the repeating pulse while it is off screen.
            .onDisappear { withAnimation(nil) { dim = false } }
            .accessibilityLabel(fetch == nil ? "Image, loading" : fetching ? "Image, loading" : "Image, tap to load")
    }
}

/// Images a message names by path ("/tmp/shots/after.png"): a "Show image" button for each,
/// fetched from the agent's machine only when tapped (see `FileLoader.loadImage`).
struct NamedImages: View {
    let paths: [String]
    let palette: ChatPalette
    /// Which of the paths exist on the machine (one check per message).
    let exists: ([String]) async -> [String]
    let load: (String) async -> FileLoader.ImageResult
    @State private var found: [String]?

    /// Answers already had, by path: scrolling back past a message doesn't ask again.
    @MainActor static var known: [String: Bool] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Only files that are there: an example path in a message ("/tmp/shots/after.png")
            // gets no button.
            ForEach(found ?? [], id: \.self) { NamedImage(path: $0, palette: palette, load: load) }
        }
        .task(id: paths) {
            let unknown = paths.filter { Self.known[$0] == nil }
            if !unknown.isEmpty {
                let there = Set(await exists(unknown))
                for p in unknown { Self.known[p] = there.contains(p) }
            }
            found = paths.filter { Self.known[$0] == true }
        }
    }
}

private struct NamedImage: View {
    let path: String
    let palette: ChatPalette
    let load: (String) async -> FileLoader.ImageResult
    @State private var state: Phase = .idle
    enum Phase: Equatable { case idle, loading, shown(Data), failed(String) }

    var body: some View {
        switch state {
        case .shown(let data):
            ImageBubble(data: data, fromUser: false, palette: palette)
        default:
            Button {
                guard state != .loading else { return }
                state = .loading
                Task {
                    switch await load(path) {
                    case .image(let data): state = .shown(data)
                    case .notFound: state = .failed("Not found on the machine")
                    case .notFoundAt(let where_): state = .failed("Not found: \(where_)")
                    case .tooBig: state = .failed("Larger than 10 MB")
                    case .notImage: state = .failed("Not an image")
                    case .failed(let why): state = .failed(why)
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    if state == .loading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "photo")
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Show image").font(.footnote.weight(.semibold))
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
