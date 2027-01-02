#if canImport(UIKit)
import GrafttyProtocol
import GrafttyRemoteClient
import Network
import SwiftUI
import WebKit

@MainActor
struct HostBrowserView: View {
    let url: URL
    let host: Host
    let connectionProvider: RemoteConnectionProvider
    let callbackHost: String?
    let relayedLink: AgentLink?
    @Environment(\.dismiss) private var dismiss
    @StateObject private var browser = HostBrowserModel()

    init(url: URL, host: Host, coordinator: RemoteConnectionCoordinator) {
        self.init(url: url, host: host, connectionProvider: { await coordinator.connection(for: host) })
    }

    init(url: URL, host: Host, callbackHost: String? = nil, relayedLink: AgentLink? = nil, connectionProvider: @escaping RemoteConnectionProvider) {
        self.url = url
        self.host = host
        self.connectionProvider = connectionProvider
        self.callbackHost = callbackHost
        self.relayedLink = relayedLink
    }

    var body: some View {
        NavigationStack {
            Group {
                if let view = browser.webView { HostWebView(view: view) }
                else if browser.error != nil { Color.clear }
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
                    onReload: { if let view = browser.webView { browser.error = nil; view.reload() } })
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.font(.body)
                }
            }
        }
        .task { await browser.start(url: url, host: host, callbackHost: callbackHost, relayedLink: relayedLink, connectionProvider: connectionProvider) }
        .onDisappear { browser.stop() }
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

@MainActor
enum HostBrowserProxyConfiguration {
    static func make(
        proxy: BrowserProxy,
        port: UInt16,
        dataStoreIdentifier: UUID,
        proxyHost: String? = nil
    ) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        // This is GrafttyMobile's own per-host browser state. It never imports
        // cookies or other storage from a browser on the Mac.
        let store = WKWebsiteDataStore(forIdentifier: dataStoreIdentifier)
        var settings = ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!))
        settings.applyCredential(username: proxy.username, password: proxy.password)
        settings.allowFailover = false
        // Unmatched requests use the phone's network.
        settings.matchDomains = ["localhost", "127.0.0.1", "::1"] + (proxyHost.map { [$0] } ?? [])
        settings.excludedDomains = []
        store.proxyConfigurations = [settings]
        configuration.websiteDataStore = store
        return configuration
    }
}

private enum HostBrowserError: Error { case unsupportedTunnelDestination }

@MainActor
private final class HostBrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    @Published var webView: WKWebView?
    @Published var error: String?
    private var relayed = false
    private var agentDestination: BrowserDestination?
    private let network = HostBrowserNetwork()
    private var operation: UUID?

    func start(url: URL, host: Host, callbackHost: String?, relayedLink: AgentLink?, connectionProvider: RemoteConnectionProvider) async {
        stop()
        let operation = UUID()
        self.operation = operation
        error = nil
        do {
            guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                error = "Only HTTP and HTTPS pages are supported."
                return
            }
            guard DeviceBrowserLink(url: url) != .unopenable else {
                error = BrowserPlace.cannotOpen(url, on: BrowserPlace.thisDevice(host: host.label).device)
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
            relayed = relayedLink != nil
            agentDestination = relayedLink.flatMap { BrowserDestination(url: $0.url) }
            let server = relayedLink?.listener ?? BrowserDestination.server(ofPage: url, callbackHost: callbackHost)
            let tunnel: HostBrowserNetwork.Connector = { [weak self] socket, host, port, reply in
                do { try await connection.openBrowserTunnel(socket, host: host, port: port, handshakeReply: reply) }
                catch let ended as PageAccess.Ended where BrowserDestination(host: host, port: port)?.isSameServer(as: server) == true {
                    await self?.close(operation, reason: ended.message)
                    throw ended
                }
            }
            let configuration: WKWebViewConfiguration
            if let relayedLink {
                await connection.onClose { [weak self] in await self?.relayClosed(operation) }
                guard await connection.state == .connected else { relayClosed(operation); return }
                guard self.operation == operation, !Task.isCancelled else { return }
                do {
                    configuration = try await network.startRelayedPage(relayedLink) { socket, name, port, reply in
                        guard BrowserDestination(host: name, port: port) == relayedLink.listener else {
                            throw HostBrowserError.unsupportedTunnelDestination
                        }
                        try await tunnel(socket, name, port, reply)
                    }
                } catch {
                    guard self.operation == operation, !Task.isCancelled else { return }
                    self.operation = nil
                    self.error = "Could not reserve this device port. " + AgentLink.Failure.unavailable.message
                    await connection.close()
                    return
                }
            } else {
                configuration = try await network.start(url: url, dataStoreIdentifier: host.id,
                    callbackHost: callbackHost, proxyHost: lanDestination?.host) { socket, host, port, reply in
                    guard let destination = BrowserDestination(host: host, port: port),
                          destination.isLoopback || destination == lanDestination else {
                        throw HostBrowserError.unsupportedTunnelDestination
                    }
                    try await tunnel(socket, host, port, reply)
                }
            }
            guard self.operation == operation, !Task.isCancelled else { return }
            let view = WKWebView(frame: .zero, configuration: configuration)
            view.allowsLinkPreview = relayedLink == nil
            view.navigationDelegate = self
            view.uiDelegate = self
            webView = view
            view.load(URLRequest(url: url))
        } catch {
            guard self.operation == operation, !Task.isCancelled else { return }
            self.error = relayed ? AgentLink.Failure.unavailable.message : error.localizedDescription
        }
    }

    private func relayClosed(_ id: UUID) { close(id, reason: AgentLink.Failure.unavailable.message) }

    private func close(_ id: UUID, reason: String) {
        guard operation == id else { return }
        stop()
        error = reason
    }

    func stop() {
        operation = nil
        // Stopping a load reports a failure, which would replace the reason the page closed.
        webView?.navigationDelegate = nil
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
        self.error = relayed ? AgentLink.Failure.unavailable.message : error.localizedDescription
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        self.error = relayed ? AgentLink.Failure.unavailable.message : error.localizedDescription
    }
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let agentDestination, let url = navigationAction.request.url, BrowserDestination(url: url) != agentDestination {
            decisionHandler(.cancel)
            error = "This page tried to leave the approved server. Open the destination separately."
            return
        }
        if let url = navigationAction.request.url, DeviceBrowserLink(url: url) == .unopenable {
            decisionHandler(.cancel)
            error = BrowserPlace.cannotOpen(url, on: BrowserPlace.thisDevice(host: nil).device)
            return
        }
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
