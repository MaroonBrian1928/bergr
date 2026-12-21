import Foundation
import SSHTransport

/// Reads one file from the agent's machine over the command channel, capped like the Changes sheet:
/// 4000 lines and 1 MB.
nonisolated struct FileLoader: Sendable {
    enum Result: Equatable, Sendable {
        case text(lines: [String], truncated: Bool)
        case notFound
        case binary
        case failed(String)
    }

    typealias Runner = @Sendable (String) async throws -> String

    static let lineCap = 4000
    static let byteCap = 1_048_576
    /// The helper's first output line says what it found; the file follows.
    static let okMarker = "BERGR:ok"
    static let notFoundMarker = "BERGR:notfound"
    static let binaryMarker = "BERGR:binary"

    let run: Runner
    let windows: Bool

    init(windows: Bool = false, run: @escaping Runner) {
        self.windows = windows
        self.run = run
    }

    func load(_ ref: FileRef, cwd: String) async -> Result {
        let path = FilePathDetector.resolve(ref.path, cwd: cwd, windows: windows)
        let output: String
        do {
            output = try await run(windows ? Self.windowsCommand(path) : Self.posixCommand(path))
        } catch {
            if windows, case SSHTransportError.commandFailed = error { return .notFound }
            return .failed(error.localizedDescription)
        }
        return windows ? Self.parseWindows(output) : Self.parsePosix(output)
    }

    // MARK: Commands

    /// `sh -c` with the path as `$1`, so it runs the same under the user's login shell, whatever it is.
    /// Prints a marker line, then (for a text file) the first byte of the cap plus one, to tell "too big" from "just fits".
    static func posixCommand(_ path: String) -> String {
        let script = """
        f=$1; case "$f" in "~") f=$HOME;; "~/"*) f="$HOME/${f#"~/"}";; esac; \
        if [ ! -f "$f" ]; then echo \(notFoundMarker); exit 0; fi; \
        a=$(head -c 8192 "$f" | wc -c); b=$(head -c 8192 "$f" | tr -d '\\000' | wc -c); \
        if [ "$a" != "$b" ]; then echo \(binaryMarker); exit 0; fi; \
        echo \(okMarker); head -c \(byteCap + 1) "$f"
        """
        return "sh -c \(quote(script)) sh \(quote(path))"
    }

    /// cmd.exe's `type`: a missing file exits non-zero. `%USERPROFILE%` stands in for `~`.
    static func windowsCommand(_ path: String) -> String {
        var p = path.replacingOccurrences(of: "\"", with: "")
        if p == "~" { p = "%USERPROFILE%" } else if p.hasPrefix("~\\") { p = "%USERPROFILE%" + p.dropFirst() }
        return "type \"\(p)\""
    }

    private static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: Parsing

    static func parsePosix(_ output: String) -> Result {
        guard let nl = output.firstIndex(of: "\n") else {
            switch output.trimmingCharacters(in: .whitespacesAndNewlines) {
            case notFoundMarker: return .notFound
            case binaryMarker: return .binary
            case okMarker: return .text(lines: [], truncated: false)
            default: return .failed(output.isEmpty ? "The machine sent nothing back." : output)
            }
        }
        switch output[..<nl].trimmingCharacters(in: .whitespaces) {
        case notFoundMarker: return .notFound
        case binaryMarker: return .binary
        case okMarker: return cap(String(output[output.index(after: nl)...]))
        default: return .failed("Unexpected answer from the machine.")
        }
    }

    static func parseWindows(_ output: String) -> Result {
        if output.contains("\u{0}") { return .binary }
        return cap(output)
    }

    private static func cap(_ text: String) -> Result {
        var truncated = text.utf8.count > byteCap
        var body = Substring(text)
        if truncated {
            body = Substring(String(decoding: Array(text.utf8.prefix(byteCap)), as: UTF8.self))
        }
        if body.utf8.contains(0) { return .binary }
        // "\r\n" is one Character in Swift, so split on the line ending itself.
        var lines = body.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        // A trailing newline ends the last line; it doesn't start another.
        if lines.last == "", !truncated || lines.count > 1 { lines.removeLast() }
        if lines.count > lineCap {
            lines = Array(lines.prefix(lineCap))
            truncated = true
        }
        return .text(lines: lines, truncated: truncated)
    }
}

// MARK: Images named in a message

/// An image a message names by path ("/tmp/shots/after.png"), shown only when tapped. Safety:
/// the path reaches the machine as a quoted argument (`sh -c … sh <path>`), never as part of the
/// command; only files whose first bytes are PNG, JPEG, GIF, WebP or HEIC are read, and only up
/// to `imageCap`; the bytes are decoded on the device by ImageIO.
extension FileLoader {
    static let imageCap = 10 * 1_048_576
    static let tooBigMarker = "BERGR:toobig"
    static let notImageMarker = "BERGR:notimage"

    enum ImageResult: Equatable, Sendable {
        case image(Data)
        case notFound, tooBig, notImage
        /// Not found, and where it looked: "user@host /the/path".
        case notFoundAt(String)
        case failed(String)
    }

    /// Absolute or home-relative paths ending in an image extension, in order, at most four.
    static func imagePaths(in text: String) -> [String] {
        var out: [String] = []
        for match in text.matches(of: /(?:~\/|\/)[^\s`'"()<>\[\]]+\.(?i:png|jpe?g|gif|webp|heic)\b/) {
            // Only a whole path: one that starts a word (after a space, quote, backtick or
            // bracket), not the tail of a shortened one ("…/compare/badge.png").
            if match.range.lowerBound > text.startIndex {
                let before = text[text.index(before: match.range.lowerBound)]
                guard before.isWhitespace || "`'\"(<[".contains(before) else { continue }
            }
            let path = String(match.output)
            if !out.contains(path) { out.append(path) }
            if out.count == 4 { break }
        }
        return out
    }

    static func posixImageCommand(_ path: String) -> String {
        let script = """
        f=$1; case "$f" in "~/"*) f="$HOME/${f#"~/"}";; esac; \
        if [ ! -f "$f" ]; then echo "\(notFoundMarker) $(id -un)@$(hostname -s) $f"; exit 0; fi; \
        n=$(wc -c < "$f" | tr -d ' '); if [ "$n" -gt \(imageCap) ]; then echo \(tooBigMarker); exit 0; fi; \
        m=$(head -c 12 "$f" | od -An -tx1 | tr -d ' \\n'); \
        case "$m" in 89504e47*|ffd8ff*|47494638*|52494646????????57454250) ;; \
        ????????66747970*) case "$m" in \(heicPattern)) ;; *) echo \(notImageMarker); exit 0;; esac;; \
        *) echo \(notImageMarker); exit 0;; esac; \
        echo \(okMarker); base64 < "$f"
        """
        return "sh -c \(quote(script)) sh \(quote(path))"
    }

    /// Which of `paths` exist as files on the machine: one command for all of them, each passed
    /// as its own quoted argument. Prints the ones found, one per line.
    static func posixExistsCommand(_ paths: [String]) -> String {
        let script = """
        for p in "$@"; do f=$p; case "$f" in "~/"*) f="$HOME/${f#"~/"}";; esac; \
        [ -f "$f" ] && printf '%s\\n' "$p"; done; true
        """
        return "sh -c \(quote(script)) sh " + paths.map(quote).joined(separator: " ")
    }

    func existing(_ paths: [String]) async -> [String] {
        guard !windows, !paths.isEmpty,
              let out = try? await run(Self.posixExistsCommand(paths)) else { return [] }
        let found = Set(out.split(separator: "\n").map(String.init))
        return paths.filter(found.contains)
    }

    func loadImage(_ path: String) async -> ImageResult {
        guard !windows else { return .failed("Images from Windows machines aren't shown yet.") }
        let output: String
        do { output = try await run(Self.posixImageCommand(path)) } catch { return .failed(error.localizedDescription) }
        return Self.parseImage(output)
    }

    static func parseImage(_ output: String) -> ImageResult {
        let lines = output.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        switch lines.first.map({ $0.trimmingCharacters(in: .whitespaces) }) ?? "" {
        case let first where first.hasPrefix(notFoundMarker + " "):
            return .notFoundAt(String(first.dropFirst(notFoundMarker.count + 1)))
        case notFoundMarker: return .notFound
        case tooBigMarker: return .tooBig
        case notImageMarker: return .notImage
        case okMarker:
            guard lines.count == 2,
                  let data = Data(base64Encoded: String(lines[1]), options: .ignoreUnknownCharacters),
                  !data.isEmpty, data.count <= imageCap else { return .failed("The image didn't come through.") }
            if isFtyp(data), !isHEIC(data) { return .notImage }
            return .image(data)
        default: return .failed(output.isEmpty ? "The machine sent nothing back." : String(output.prefix(120)))
        }
    }
}

// MARK: Brands of ISO media files

extension FileLoader {
    /// HEIF/HEIC brands; any other `ftyp` file (mp4, mov, m4v) is a video, not an image.
    static let heicBrands = ["heic", "heix", "hevc", "heim", "heis", "mif1", "msf1"]

    /// Shell `case` pattern for the first 12 bytes in hex: `ftyp` then a HEIC brand.
    static var heicPattern: String {
        heicBrands.map { "????????66747970" + Data($0.utf8).map { String(format: "%02x", $0) }.joined() + "*" }
            .joined(separator: "|")
    }

    static func isFtyp(_ header: Data) -> Bool {
        header.count >= 12 && Array(header.prefix(12))[4..<8] == Array("ftyp".utf8)[...]
    }

    static func isHEIC(_ header: Data) -> Bool {
        guard isFtyp(header) else { return false }
        let brand = String(decoding: Array(header.prefix(12))[8..<12], as: UTF8.self)
        return heicBrands.contains(brand)
    }
}

// MARK: Videos named in a message

/// Like images: the path goes as a quoted argument, only ISO media files (`ftyp` at byte 4) up to
/// `videoCap` are read; the bytes land in a file in Caches for AVKit to play.
extension FileLoader {
    static let videoCap = 100 * 1_048_576
    static let notVideoMarker = "BERGR:notvideo"
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]

    enum VideoResult: Equatable, Sendable {
        case video(URL)
        case notFound, tooBig, notVideo
        case notFoundAt(String)
        case failed(String)
    }

    static func isVideo(_ name: String) -> Bool {
        videoExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    /// Absolute or home-relative paths ending in a video extension, in order, at most four.
    static func videoPaths(in text: String) -> [String] {
        var out: [String] = []
        for match in text.matches(of: /(?:~\/|\/)[^\s`'"()<>\[\]]+\.(?i:mp4|mov|m4v)\b/) {
            if match.range.lowerBound > text.startIndex {
                let before = text[text.index(before: match.range.lowerBound)]
                guard before.isWhitespace || "`'\"(<[".contains(before) else { continue }
            }
            let path = String(match.output)
            if !out.contains(path) { out.append(path) }
            if out.count == 4 { break }
        }
        return out
    }

    static func posixVideoCommand(_ path: String) -> String {
        let script = """
        f=$1; case "$f" in "~/"*) f="$HOME/${f#"~/"}";; esac; \
        if [ ! -f "$f" ]; then echo "\(notFoundMarker) $(id -un)@$(hostname -s) $f"; exit 0; fi; \
        n=$(wc -c < "$f" | tr -d ' '); if [ "$n" -gt \(videoCap) ]; then echo \(tooBigMarker); exit 0; fi; \
        m=$(head -c 8 "$f" | od -An -tx1 | tr -d ' \\n'); \
        case "$m" in ????????66747970) ;; *) echo \(notVideoMarker); exit 0;; esac; \
        echo \(okMarker); base64 < "$f"
        """
        return "sh -c \(quote(script)) sh \(quote(path))"
    }

    func loadVideo(_ path: String) async -> VideoResult {
        guard !windows else { return .failed("Videos from Windows machines aren't shown yet.") }
        let output: String
        do { output = try await run(Self.posixVideoCommand(path)) } catch { return .failed(error.localizedDescription) }
        return await Self.saveVideo(output, ext: (path as NSString).pathExtension)
    }

    /// What the helper said, with the bytes still encoded (`.video` carries no URL yet).
    enum VideoAnswer: Equatable, Sendable { case ok(Data), other(VideoResult) }

    static func parseVideo(_ output: String) -> VideoAnswer {
        let lines = output.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        switch lines.first.map({ $0.trimmingCharacters(in: .whitespaces) }) ?? "" {
        case let first where first.hasPrefix(notFoundMarker + " "):
            return .other(.notFoundAt(String(first.dropFirst(notFoundMarker.count + 1))))
        case notFoundMarker: return .other(.notFound)
        case tooBigMarker: return .other(.tooBig)
        case notVideoMarker: return .other(.notVideo)
        case okMarker:
            guard lines.count == 2,
                  let data = Data(base64Encoded: String(lines[1]), options: .ignoreUnknownCharacters),
                  !data.isEmpty, data.count <= videoCap else { return .other(.failed("The video didn't come through.")) }
            guard isFtyp(data) else { return .other(.notVideo) }
            return .ok(data)
        default: return .other(.failed(output.isEmpty ? "The machine sent nothing back." : String(output.prefix(120))))
        }
    }

    static var videoDirectory: URL {
        URL.cachesDirectory.appending(path: "bergr-videos", directoryHint: .isDirectory)
    }

    @concurrent static func saveVideo(_ output: String, ext: String) async -> VideoResult {
        switch parseVideo(output) {
        case .other(let result): return result
        case .ok(let data):
            let fm = FileManager.default
            let dir = videoDirectory
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                // Old ones (a view that never disappeared, a crash) go when a new one comes.
                let old = Date().addingTimeInterval(-3600)
                for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
                    if let d = try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, d < old {
                        try? fm.removeItem(at: f)
                    }
                }
                var url = dir.appending(path: UUID().uuidString + "." + (ext.isEmpty ? "mp4" : ext.lowercased()))
                #if os(iOS)
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                #else
                try data.write(to: url, options: .atomic)
                #endif
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? url.setResourceValues(values)
                return .video(url)
            } catch {
                return .failed(error.localizedDescription)
            }
        }
    }

    static func discardVideo(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}
