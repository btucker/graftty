import AppKit
import SwiftUI
import WebKit
import GrafttyProtocol
import GrafttyRemoteClient

/// Kept apart from the script-disabled file viewer. Only explicit web offers enter this view.
@MainActor
struct LiveWebPreview: View {
    let file: FilePreviewFile
    @State private var network = HostBrowserNetwork()
    @State private var browser: WKWebView?
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            if let browser {
                HStack {
                    Button("Back", systemImage: "chevron.left") { browser.goBack() }
                    Button("Forward", systemImage: "chevron.right") { browser.goForward() }
                    Button("Reload", systemImage: "arrow.clockwise") { browser.reload() }
                    Spacer()
                    Button("Open in browser") {
                        guard let url = browser.url, WorktreePreviewItem.webURL(url.absoluteString) != nil else { return }
                        Task {
                            do {
                                let external = try await file.pairedBrowser?.externalURL(url) ?? url
                                NSWorkspace.shared.open(external)
                            } catch { self.error = error.localizedDescription }
                        }
                    }
                }.buttonStyle(.borderless).padding(6)
                BrowserView(webView: browser, loadError: { error = $0 })
                if let error { Text(error).font(.caption) }
            } else if let error {
                ContentUnavailableView("Could not open page", systemImage: "network.slash", description: Text(error))
            } else { ProgressView() }
        }
        .onDisappear { browser?.stopLoading(); network.stop() }
        .task(id: ObjectIdentifier(file)) {
            error = nil
            browser = nil
            do {
                let url = file.url
                let configuration: WKWebViewConfiguration
                if let route = file.pairedBrowser {
                    try await route.authorize(url)
                    try Task.checkCancellation()
                    configuration = try await network.start(url: url, dataStoreIdentifier: route.hostID, connect: route.connect)
                } else {
                    configuration = WKWebViewConfiguration()
                    configuration.websiteDataStore = .nonPersistent()
                }
                try Task.checkCancellation()
                let webView = WKWebView(frame: .zero, configuration: configuration)
                browser = webView
                webView.load(URLRequest(url: url))
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private struct BrowserView: NSViewRepresentable {
        let webView: WKWebView
        let loadError: (String?) -> Void
        func makeCoordinator() -> Delegate { Delegate(loadError) }
        func makeNSView(context: Context) -> WKWebView {
            webView.navigationDelegate = context.coordinator
            return webView
        }
        func updateNSView(_ view: WKWebView, context: Context) {}
        final class Delegate: NSObject, WKNavigationDelegate {
            let loadError: (String?) -> Void
            init(_ loadError: @escaping (String?) -> Void) { self.loadError = loadError }
            func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
                loadError(error.localizedDescription)
            }
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loadError(nil) }
            func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                         decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
                let scheme = action.request.url?.scheme?.lowercased()
                decisionHandler(scheme == "https" || scheme == "http" ? .allow : .cancel)
            }
        }
    }
}
