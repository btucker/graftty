#if canImport(UIKit)
import GrafttyProtocol
import GrafttyRemoteClient
import Network
import SwiftUI
import WebKit

struct HostBrowserView: View {
    let url: URL
    let host: Host
    let connectionProvider: RemoteConnectionProvider
    let callbackHost: String?
    private var previewAuthorization: (() async throws -> Void)?
    @Environment(\.dismiss) private var dismiss
    @StateObject private var browser = HostBrowserModel()

    init(url: URL, host: Host, coordinator: RemoteConnectionCoordinator, previewWorktree: String? = nil) {
        self.init(url: url, host: host, connectionProvider: { await coordinator.connection(for: host) })
        if let worktree = previewWorktree {
            previewAuthorization = {
                try await WorktreePortClient.authorizePreview(url, in: worktree) { request in
                    try await coordinator.sendWorktreeManagement(request, to: host, wake: .never)
                }
            }
        }
    }

    init(url: URL, host: Host, callbackHost: String? = nil, connectionProvider: @escaping RemoteConnectionProvider) {
        self.url = url
        self.host = host
        self.connectionProvider = connectionProvider
        self.callbackHost = callbackHost
    }

    var body: some View {
        Group {
            if previewAuthorization != nil { page }
            else {
                NavigationStack {
                    page.toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
                }
            }
        }
        .task(id: url) {
            do {
                try await previewAuthorization?()
                try Task.checkCancellation()
                await browser.start(url: url, host: host, callbackHost: callbackHost, connectionProvider: connectionProvider)
            } catch { if !Task.isCancelled { browser.error = error.localizedDescription } }
        }
        .onDisappear { browser.stop() }
    }

    private var page: some View {
            Group {
                if let view = browser.webView { HostWebView(view: view) }
                else { ProgressView("Connecting through host…") }
            }
            .overlay {
                if let error = browser.error {
                    ContentUnavailableView("Could not load page", systemImage: "network.slash", description: Text(error))
                }
            }
            .navigationTitle(browser.webView?.url?.host ?? url.host ?? "Browser")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                HostBrowserControls(hostLabel: host.label,
                    canGoBack: browser.webView?.canGoBack == true,
                    canGoForward: browser.webView?.canGoForward == true,
                    onBack: { browser.webView?.goBack() },
                    onForward: { browser.webView?.goForward() },
                    onReload: { browser.error = nil; browser.webView?.reload() })
            }

    }
}

struct HostBrowserControls: View {
    let hostLabel: String
    let canGoBack: Bool
    let canGoForward: Bool
    let onBack: () -> Void
    let onForward: () -> Void
    let onReload: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            button("Back", symbol: "chevron.left", action: onBack).disabled(!canGoBack)
            button("Forward", symbol: "chevron.right", action: onForward).disabled(!canGoForward)
            Text("Via \(hostLabel)").font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity)
            button("Reload", symbol: "arrow.clockwise", action: onReload)
        }
        .padding(.horizontal, 12).padding(.vertical, 4)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private func button(_ label: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.body)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(label)
    }
}

private struct HostWebView: UIViewRepresentable {
    let view: WKWebView
    func makeUIView(context: Context) -> WKWebView { view }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

private enum HostBrowserError: Error { case unsupportedTunnelDestination }

@MainActor
private final class HostBrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    @Published var webView: WKWebView?
    @Published var error: String?
    private let network = HostBrowserNetwork()
    private var operation: UUID?

    func start(url: URL, host: Host, callbackHost: String?, connectionProvider: RemoteConnectionProvider) async {
        stop()
        let operation = UUID()
        self.operation = operation
        error = nil
        do {
            guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                error = "Only HTTP and HTTPS pages are supported."
                return
            }
            let connection = await connectionProvider()
            guard self.operation == operation, !Task.isCancelled else { return }
            guard let connection else {
                error = "The paired host is unavailable."
                return
            }
            let lanDestination: BrowserDestination?
            if let destination = BrowserDestination(url: url), destination.numericHost != nil,
               !destination.isLoopback, !destination.isPublicAddress, !destination.isBlocked {
                lanDestination = destination
            } else { lanDestination = nil }
            let configuration = try await network.start(url: url, dataStoreIdentifier: host.id,
                callbackHost: callbackHost, proxyHost: lanDestination?.host) { socket, host, port, reply in
                guard let destination = BrowserDestination(host: host, port: port),
                      destination.isLoopback || destination == lanDestination else {
                    throw HostBrowserError.unsupportedTunnelDestination
                }
                try await connection.openBrowserTunnel(socket, host: host, port: port, handshakeReply: reply)
            }
            guard self.operation == operation, !Task.isCancelled else { return }
            let view = WKWebView(frame: .zero, configuration: configuration)
            view.navigationDelegate = self
            view.uiDelegate = self
            webView = view
            view.load(URLRequest(url: url))
        } catch {
            guard self.operation == operation, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    func stop() {
        operation = nil
        webView?.stopLoading()
        webView = nil
        network.stop()
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        error = nil
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        error = nil
        objectWillChange.send()
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        self.error = error.localizedDescription
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        self.error = error.localizedDescription
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let scheme = navigationAction.request.url?.scheme?.lowercased()
        decisionHandler(scheme == "http" || scheme == "https" ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil,
           ["http", "https"].contains(navigationAction.request.url?.scheme?.lowercased() ?? "") {
            webView.load(navigationAction.request)
        }
        return nil
    }
}
#endif
