import HerdrKit
import SwiftUI
import TerminalCore
import WebKit

/// A page an agent serves on its machine (`localhost:3000`), shown here through the SSH connection.
struct LocalPreviewSheet: View {
    let address: LocalWebAddress
    let session: HostSession?
    @Environment(\.dismiss) private var dismiss
    @State private var page = LocalPreviewPage()

    private var machine: String { session?.host.name ?? "the machine" }

    var body: some View {
        NavigationStack {
            Group {
                if session?.host.isDemo == true {
                    ContentUnavailableView("Not available in the demo", systemImage: "globe",
                        description: Text("This server is simulated. Web previews require a running server on a connected machine."))
                } else {
                    switch page.phase {
                    case .connecting:
                        ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                    case .failed(let message):
                        ContentUnavailableView {
                            Label("Couldn't open the page", systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(message)
                        } actions: {
                            Button("Try Again") { Task { await page.retry() } }
                        }
                    case .showing:
                        WebViewHost(webView: page.webView)
                    }
                }
            }
            .navigationTitle(page.shownAddress ?? address.display)
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                if session?.host.isDemo != true {
                    ToolbarItemGroup(placement: .automatic) {
                        Button("Back", systemImage: "chevron.backward") { page.webView.goBack() }
                            .disabled(!page.canGoBack)
                        Button("Reload", systemImage: "arrow.clockwise") { Task { await page.retry() } }
                        #if os(macOS)
                        if page.isLocal {
                            // Only this Mac's own localhost is the agent's: a browser can't reach a tunnel's page.
                            Link(destination: page.currentURL ?? address.url) {
                                Label("Open in browser", systemImage: "safari")
                            }
                        }
                        #endif
                    }
                }
            }
        }
        .task { if session?.host.isDemo != true { await page.open(address, session: session, machine: machine) } }
        .onDisappear { page.close() }
        #if os(macOS)
        .frame(minWidth: 720, minHeight: 600)
        #endif
    }
}

@Observable
final class LocalPreviewPage: NSObject, WKNavigationDelegate {
    enum Phase: Equatable { case connecting, showing, failed(String) }

    private(set) var phase = Phase.connecting
    private(set) var canGoBack = false
    /// The page shown, as the agent's address (`localhost:3000/path`).
    private(set) var shownAddress: String?
    private(set) var currentURL: URL?
    private(set) var isLocal = false
    /// Its own non-persistent store: no cookies or storage shared with other previews or kept after.
    @ObservationIgnored let webView: WKWebView = {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        return WKWebView(frame: .zero, configuration: config)
    }()
    @ObservationIgnored private var forward: PortForward?
    @ObservationIgnored private var address: LocalWebAddress?
    @ObservationIgnored private var localPort = 0
    @ObservationIgnored private var machine = ""
    @ObservationIgnored private weak var session: HostSession?
    @ObservationIgnored private var closed = false

    func open(_ address: LocalWebAddress, session: HostSession?, machine: String) async {
        self.address = address
        self.machine = machine
        self.session = session
        phase = .connecting
        webView.navigationDelegate = self
        do {
            guard let session else { throw SessionError.connectionLost }
            let forward = try await session.forwardPort(address.port)
            guard !closed else { forward?.close(); return }
            self.forward = forward
            isLocal = forward == nil
            localPort = forward?.localPort ?? address.port
            phase = .showing
            webView.load(URLRequest(url: address.forwarded(to: localPort)))
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// The tunnel never opened: Reload would have nothing to load, so open it again.
    var needsReconnect: Bool { address != nil && localPort == 0 }

    /// Reload the page, or reconnect first when the port forward failed.
    func retry() async {
        if needsReconnect, let address {
            await open(address, session: session, machine: machine)
        } else {
            reload()
        }
    }

    func reload() {
        guard let address, localPort != 0 else { return }
        phase = .showing
        if webView.url == nil { webView.load(URLRequest(url: address.forwarded(to: localPort))) } else { webView.reload() }
    }

    func close() {
        closed = true
        webView.stopLoading()
        forward?.close()
        forward = nil
    }

    private func update() {
        canGoBack = webView.canGoBack
        guard let url = webView.url else { return }
        if let shown = LocalWebAddress(url: url), shown.port == localPort, let address {
            var original = shown
            original.port = address.port
            shownAddress = original.display
            currentURL = original.url
        } else {
            shownAddress = url.absoluteString
            currentURL = url
        }
    }

    /// Same scheme, host and port as the forwarded page; anything else leaves the preview.
    static func isSameOrigin(_ url: URL, as base: URL) -> Bool {
        func port(_ u: URL) -> Int? { u.port ?? (u.scheme?.lowercased() == "https" ? 443 : u.scheme?.lowercased() == "http" ? 80 : nil) }
        return url.scheme?.lowercased() == base.scheme?.lowercased()
            && url.host?.lowercased() == base.host?.lowercased() && port(url) == port(base)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url, let address, localPort != 0 else { return decisionHandler(.cancel) }
        if url.scheme == "about" || Self.isSameOrigin(url, as: address.forwarded(to: localPort)) {
            return decisionHandler(.allow)
        }
        decisionHandler(.cancel)
        let scheme = url.scheme?.lowercased()
        guard action.targetFrame?.isMainFrame != false, scheme == "http" || scheme == "https" else { return }
        #if os(iOS)
        UIApplication.shared.open(url)
        #else
        NSWorkspace.shared.open(url)
        #endif
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { update() }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { update() }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        fail(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { fail(error) }

    private func fail(_ error: any Error) {
        let error = error as NSError
        guard !(error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled) else { return }
        phase = .failed(Self.message(for: error, port: address?.port ?? 0, machine: machine))
    }

    /// The forward accepts the connection and drops it when nothing listens on the machine's port.
    static func message(for error: NSError, port: Int, machine: String) -> String {
        let refused = [NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost,
                       NSURLErrorBadServerResponse, NSURLErrorZeroByteResource]
        if error.domain == NSURLErrorDomain, refused.contains(error.code) {
            return "Nothing is listening on port \(port) on \(machine)."
        }
        return error.localizedDescription
    }
}

#if os(iOS)
private struct WebViewHost: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
#else
private struct WebViewHost: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ view: WKWebView, context: Context) {}
}
#endif
