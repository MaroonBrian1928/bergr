import SwiftUI

/// One entry of a folder on the agent's machine.
nonisolated struct FolderEntry: Hashable, Identifiable, Sendable {
    var name: String
    var isFolder: Bool
    /// Bytes, for files.
    var size: Int?
    var id: String { name }
    var hidden: Bool { name.hasPrefix(".") }
}

/// Lists folders on the agent's machine over the command channel. Read-only: the folder reaches
/// the machine as a quoted argument (`sh -c … sh <folder>`), never as part of the command.
nonisolated struct FolderLister: Sendable {
    enum Result: Equatable, Sendable {
        case entries([FolderEntry], truncated: Bool)
        case notFound
        case failed(String)
    }

    static let entryCap = 2000
    let run: FileLoader.Runner

    /// Prints the marker, then "d|f<TAB>size<TAB>name" per entry (dot files included).
    static func command(_ folder: String) -> String {
        let script = """
        exec 2>/dev/null; d=$1; case "$d" in "~") d=$HOME;; "~/"*) d="$HOME/${d#"~/"}";; esac; \
        if [ ! -d "$d" ]; then echo \(FileLoader.notFoundMarker); exit 0; fi; \
        cd "$d" 2>/dev/null || { echo \(FileLoader.notFoundMarker); exit 0; }; echo \(FileLoader.okMarker); \
        for f in .* *; do case "$f" in .|..) continue;; esac; [ -e "$f" ] || [ -L "$f" ] || continue; \
        if [ -d "$f" ]; then printf 'd\t\t%s\n' "$f"; \
        else s=; [ -f "$f" ] && s=$(wc -c < "$f" | tr -d ' '); printf 'f\t%s\t%s\n' "$s" "$f"; fi; \
        done | head -n \(entryCap + 1)
        """
        return "sh -c '" + script.replacingOccurrences(of: "'", with: "'\\''") + "' sh '"
            + folder.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func parse(_ output: String) -> Result {
        var lines = output.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let first = lines.first?.trimmingCharacters(in: .whitespaces) else { return .failed("The machine sent nothing back.") }
        if first == FileLoader.notFoundMarker { return .notFound }
        guard first == FileLoader.okMarker else { return .failed(String(output.prefix(160))) }
        lines.removeFirst()
        var entries: [FolderEntry] = []
        for line in lines where !line.isEmpty {
            let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, !parts[2].isEmpty else { continue }
            entries.append(FolderEntry(name: String(parts[2]), isFolder: parts[0] == "d", size: Int(parts[1])))
        }
        let truncated = entries.count > entryCap
        entries = Array(entries.prefix(entryCap))
        entries.sort {
            $0.isFolder != $1.isFolder ? $0.isFolder
                : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        return .entries(entries, truncated: truncated)
    }

    func list(_ folder: String) async -> Result {
        do { return Self.parse(try await run(Self.command(folder))) } catch { return .failed(error.localizedDescription) }
    }
}

/// The agent's folder on its machine, browsable: folders open in place, text files and images
/// open read-only.
struct FileBrowserSheet: View {
    let root: String
    /// Fills the reply field with a path.
    var onAsk: ((String) -> Void)?
    private let session: HostSession?
    @State private var path: [String] = []
    @AppStorage("files.showHidden") private var showHidden = false
    @Environment(\.dismiss) private var dismiss

    init(root: String, session: HostSession?, onAsk: ((String) -> Void)? = nil) {
        self.root = root
        self.session = session
        self.onAsk = onAsk
    }

    var body: some View {
        NavigationStack(path: $path) {
            FolderView(folder: root, title: (root as NSString).lastPathComponent, session: session,
                       showHidden: showHidden, onAsk: ask)
                .navigationDestination(for: String.self) { item in
                    if item.hasPrefix("file:") {
                        FileDetailView(path: String(item.dropFirst(5)), session: session, onAsk: ask)
                    } else {
                        FolderView(folder: item, title: (item as NSString).lastPathComponent, session: session,
                                   showHidden: showHidden, onAsk: ask)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 600)
        #endif
    }

    private var ask: ((String) -> Void)? {
        guard let onAsk else { return nil }
        return { p in onAsk(p); dismiss() }
    }

    /// The folder view's toggle writes here (one setting for every level).
    fileprivate struct HiddenToggle: View {
        @AppStorage("files.showHidden") private var showHidden = false
        var body: some View {
            Toggle("Show Hidden Files", systemImage: "eye", isOn: $showHidden)
        }
    }
}

private struct FolderView: View {
    let folder: String
    let title: String
    let session: HostSession?
    let showHidden: Bool
    let onAsk: ((String) -> Void)?
    @State private var result: FolderLister.Result?

    var body: some View {
        Group {
            switch result {
            case nil:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .notFound:
                ContentUnavailableView("Folder not found", systemImage: "folder.badge.questionmark", description: Text(folder))
            case .failed(let message):
                ContentUnavailableView("Couldn't list the folder", systemImage: "exclamationmark.triangle",
                                       description: Text(message))
            case .entries(let all, let truncated):
                let shown = showHidden ? all : all.filter { !$0.hidden }
                List {
                    if shown.isEmpty {
                        Text(all.isEmpty ? "Empty folder" : "Only hidden files").foregroundStyle(.secondary)
                    }
                    ForEach(shown) { entry in
                        NavigationLink(value: entry.isFolder ? child(entry) : "file:" + child(entry)) {
                            row(entry)
                        }
                        .contextMenu {
                            Button("Copy Path", systemImage: "doc.on.doc") { Pasteboard.copy(child(entry)) }
                            if let onAsk {
                                Button("Ask Agent About This", systemImage: "text.bubble") { onAsk(child(entry)) }
                            }
                        }
                    }
                    if truncated {
                        Text("Showing the first \(FolderLister.entryCap) entries").font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .refreshable { await load() }
            }
        }
        .navigationTitle(title.isEmpty ? folder : title)
        .inlineNavigationTitle()
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Menu("Options", systemImage: "ellipsis") {
                    FileBrowserSheet.HiddenToggle()
                    Button("Copy Path", systemImage: "doc.on.doc") { Pasteboard.copy(folder) }
                    if let onAsk {
                        Button("Ask Agent About This Folder", systemImage: "text.bubble") { onAsk(folder) }
                    }
                }
            }
        }
        .task(id: folder) { if result == nil { await load() } }
    }

    private func child(_ entry: FolderEntry) -> String {
        folder.hasSuffix("/") ? folder + entry.name : folder + "/" + entry.name
    }

    private func load() async {
        let lister = FolderLister { [weak session] command in
            guard let session else { throw CocoaError(.fileNoSuchFile) }
            return try await session.commandOutput(command)
        }
        result = await lister.list(folder)
    }

    private func row(_ entry: FolderEntry) -> some View {
        HStack(spacing: 10) {
            Image(systemName: entry.isFolder ? "folder.fill" : FileDetailView.icon(for: entry.name))
                .foregroundStyle(entry.isFolder ? Color.accentColor : .secondary)
                .frame(width: 22)
            Text(entry.name)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(entry.hidden ? .secondary : .primary)
            Spacer(minLength: 8)
            if let size = entry.size, !entry.isFolder {
                Text(size.formatted(.byteCount(style: .file)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// One file, read-only: an image shown whole, anything else as text (the file viewer's lines).
struct FileDetailView: View {
    let path: String
    let session: HostSession?
    let onAsk: ((String) -> Void)?
    @State private var text: FileLoader.Result?
    @State private var image: FileLoader.ImageResult?
    @State private var video: FileLoader.VideoResult?

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic"]

    static func isImage(_ name: String) -> Bool {
        imageExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    static func icon(for name: String) -> String {
        if isImage(name) { return "photo" }
        if FileLoader.isVideo(name) { return "film" }
        switch (name as NSString).pathExtension.lowercased() {
        case "md", "txt", "rst": return "doc.text"
        case "json", "yaml", "yml", "toml", "plist", "xml": return "curlybraces"
        case "": return "doc"
        default: return "chevron.left.forwardslash.chevron.right"
        }
    }

    var body: some View {
        Group {
            if FileLoader.isVideo(path) {
                switch video {
                case nil: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                case .video(let url): VideoFileView(url: url)
                case .tooBig:
                    ContentUnavailableView("Video too large", systemImage: "film",
                                           description: Text("Videos up to 100 MB are shown."))
                case .notFound, .notFoundAt:
                    ContentUnavailableView("File not found", systemImage: "doc.questionmark", description: Text(path))
                case .notVideo:
                    ContentUnavailableView("Not a video", systemImage: "film", description: Text(path))
                case .failed(let message):
                    ContentUnavailableView("Couldn't read the file", systemImage: "exclamationmark.triangle",
                                           description: Text(message))
                }
            } else if Self.isImage(path) {
                switch image {
                case nil: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                case .image(let data):
                    if let img = PlatformImage(data: data) {
                        ScrollView([.horizontal, .vertical]) {
                            Image(platformImage: img).resizable().scaledToFit()
                                .frame(maxWidth: .infinity)
                                .padding()
                        }
                    } else {
                        ContentUnavailableView("Couldn't show the image", systemImage: "photo.badge.exclamationmark")
                    }
                case .tooBig:
                    ContentUnavailableView("Image too large", systemImage: "photo",
                                           description: Text("Images up to 10 MB are shown."))
                case .notFound, .notFoundAt:
                    ContentUnavailableView("File not found", systemImage: "doc.questionmark", description: Text(path))
                case .notImage:
                    ContentUnavailableView("Not an image", systemImage: "photo", description: Text(path))
                case .failed(let message):
                    ContentUnavailableView("Couldn't read the file", systemImage: "exclamationmark.triangle",
                                           description: Text(message))
                }
            } else {
                switch text {
                case nil: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                case .notFound:
                    ContentUnavailableView("File not found", systemImage: "doc.questionmark", description: Text(path))
                case .binary:
                    ContentUnavailableView("Binary file", systemImage: "doc.zipper", description: Text(path))
                case .failed(let message):
                    ContentUnavailableView("Couldn't read the file", systemImage: "exclamationmark.triangle",
                                           description: Text(message))
                case .text(let lines, let truncated):
                    FileLinesView(lines: lines, truncated: truncated, highlight: nil)
                }
            }
        }
        .navigationTitle((path as NSString).lastPathComponent)
        .inlineNavigationTitle()
        .toolbar {
            ToolbarItemGroup(placement: .automatic) {
                Button("Copy Path", systemImage: "doc.on.doc") { Pasteboard.copy(path) }
                if let onAsk {
                    Button("Ask Agent About This File", systemImage: "text.bubble") { onAsk(path) }
                }
            }
        }
        .task(id: path) {
            let loader = FileLoader(windows: false) { [weak session] command in
                guard let session else { throw CocoaError(.fileNoSuchFile) }
                return try await session.commandOutput(command)
            }
            if FileLoader.isVideo(path) {
                video = await loader.loadVideo(path)
            } else if Self.isImage(path) {
                image = await loader.loadImage(path)
            } else {
                text = await loader.load(FileRef(path: path), cwd: "/")
            }
        }
    }
}

/// Picks a folder on the agent's machine (New Session's starting folder): folders only, moving up
/// and down from `start`; "Use This Folder" hands back the one showing.
struct FolderPickerSheet: View {
    let session: HostSession?
    let onPick: (String) -> Void
    @State private var folder: String
    @State private var result: FolderLister.Result?
    @AppStorage("files.showHidden") private var showHidden = false
    @Environment(\.dismiss) private var dismiss

    init(start: String, session: HostSession?, onPick: @escaping (String) -> Void) {
        self.session = session
        self.onPick = onPick
        _folder = State(initialValue: start.isEmpty ? "~" : start)
    }

    private var parent: String? {
        guard folder != "/", folder != "~" else { return nil }
        let up = (folder as NSString).deletingLastPathComponent
        return up.isEmpty ? "/" : up
    }

    var body: some View {
        NavigationStack {
            Group {
                switch result {
                case nil:
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                case .notFound:
                    ContentUnavailableView("Folder not found", systemImage: "folder.badge.questionmark", description: Text(folder))
                case .failed(let message):
                    ContentUnavailableView("Couldn't list the folder", systemImage: "exclamationmark.triangle",
                                           description: Text(message))
                case .entries(let all, let truncated):
                    let folders = all.filter { $0.isFolder && (showHidden || !$0.hidden) }
                    List {
                        if let parent {
                            Button { go(parent) } label: {
                                Label("Enclosing Folder", systemImage: "arrow.turn.left.up")
                            }
                            .macPlainButton()
                        }
                        if folders.isEmpty {
                            Text("No folders inside").foregroundStyle(.secondary)
                        }
                        ForEach(folders) { entry in
                            Button { go(child(entry)) } label: {
                                HStack {
                                    Image(systemName: "folder.fill").foregroundStyle(Color.accentColor).frame(width: 22)
                                    Text(entry.name).lineLimit(1).truncationMode(.middle)
                                        .foregroundStyle(entry.hidden ? .secondary : .primary)
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                                }
                                .contentShape(Rectangle())
                            }
                            .macPlainButton()
                        }
                        if truncated {
                            Text("Showing the first \(FolderLister.entryCap) entries").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .overlay(alignment: .top) {
                // Out of a folder that can't be listed, too.
                if let parent, result.map({ if case .entries = $0 { return false } else { return true } }) == true {
                    Button("Enclosing Folder", systemImage: "arrow.turn.left.up") { go(parent) }
                        .buttonStyle(.bordered)
                        .padding()
                }
            }
            .navigationTitle(folder == "~" ? "Home" : ((folder as NSString).lastPathComponent.isEmpty ? folder : (folder as NSString).lastPathComponent))
            .inlineNavigationTitle()
            .safeAreaInset(edge: .bottom) {
                Button {
                    onPick(folder)
                    dismiss()
                } label: {
                    Text("Use This Folder").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(result.map { if case .entries = $0 { return false } else { return true } } ?? true)
                .padding()
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .automatic) {
                    Menu("Options", systemImage: "ellipsis") { FileBrowserSheet.HiddenToggle() }
                }
            }
        }
        .task(id: folder) { await load() }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 560)
        #endif
    }

    private func child(_ entry: FolderEntry) -> String {
        folder.hasSuffix("/") ? folder + entry.name : folder + "/" + entry.name
    }

    private func go(_ path: String) {
        result = nil
        folder = path
    }

    private func load() async {
        let lister = FolderLister { [weak session] command in
            guard let session else { throw CocoaError(.fileNoSuchFile) }
            return try await session.commandOutput(command)
        }
        let listed = await lister.list(folder)
        guard !Task.isCancelled else { return }
        result = listed
    }
}
