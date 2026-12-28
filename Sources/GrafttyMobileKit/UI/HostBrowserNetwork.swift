#if canImport(UIKit)
import Foundation
import GrafttyProtocol
import GrafttyRemoteClient
import Network
import WebKit

@MainActor
final class HostBrowserNetwork {
    typealias Connector = LoopbackForwards.Connector
    typealias LoopbackEndpoint = GrafttyRemoteClient.LoopbackEndpoint

    private var operation: UUID?
    private var proxyLease: LoopbackListeners.Lease?
    private let forwards = LoopbackForwards()

    /// WebKit bypasses SOCKS for loopback. Own every address it might use
    /// before creating a web view. A redirect_uri in an agent URL is just data.
    func startRelayedPage(_ link: AgentLink, connect: @escaping Connector) async throws -> WKWebViewConfiguration {
        // A disconnect can stop the browser while WebKit compiles the rules.
        // Never acquire a listener after that stop or a newer navigation.
        stop()
        let preparing = UUID()
        operation = preparing
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        // A navigation delegate alone cannot intercept fetch, script or image
        // requests. Block other loopback origins before any content is loaded.
        guard let endpoint = BrowserDestination(url: link.url),
              let store = WKContentRuleListStore.default() else { throw AgentLink.Failure.unavailable }
        // WebKit writes an IPv4-mapped address in its own form, which leads to the same server.
        let names = endpoint.host == "::1" ? [#"\[::1\]"#]
            : [endpoint.host.replacingOccurrences(of: ".", with: #"\."#) + (endpoint.usesLocalhostName ? #"\.?"# : "")]
                + (endpoint.mappedHost.map { [#"\["# + $0 + #"\]"#] } ?? [])
        let secure = link.url.scheme?.lowercased() == "https"
        let port = endpoint.port == (secure ? 443 : 80) ? "" : ":\(endpoint.port)"
        // WebKit content filters do not support regex alternation.
        let blocked = [#"localhost\.?"#, #"[^/:@]*\.localhost\.?"#, #"127\.[0-9.]+"#, #"0\.0\.0\.0"#,
                       #"\[::1?\]"#, #"\[::ffff:[0-9a-f:]+\]"#]
        var rules = blocked.map { host in
            ["trigger": ["url-filter": "^[a-z]+://([^/]*@)?\(host)[:/]"], "action": ["type": "block"]]
        }
        for scheme in secure ? ["https", "wss"] : ["http", "ws"] {
            rules += names.map { ["trigger": ["url-filter": "^\(scheme)://\($0)\(port)/"], "action": ["type": "ignore-previous-rules"]] }
        }
        let key = UUID().uuidString
        let encoded = String(decoding: try JSONSerialization.data(withJSONObject: rules), as: UTF8.self)
        let list = try await store.compileContentRuleList(forIdentifier: key, encodedContentRuleList: encoded)
        defer { store.removeContentRuleList(forIdentifier: key) { _ in } }
        try checkCurrent(preparing)
        guard let list else { throw AgentLink.Failure.unavailable }
        configuration.userContentController.add(list)
        // Never share a relayed session's connector with another browser lease.
        _ = try await startForwarders(url: link.url, hostID: UUID(), callbackHost: nil,
                                      checkedHost: link.listener.host, connect: connect)
        return configuration
    }

    /// Fixed loopback leases for native Safari. Public pages use the phone's network.
    /// With `checkedHost`, only the page's own port is forwarded, to that address.
    func startLocalPage(url: URL, hostID: UUID, callbackHost: String? = nil, checkedHost: String? = nil,
                        connect: @escaping Connector) async throws {
        _ = try await startForwarders(url: url, hostID: hostID, callbackHost: callbackHost, checkedHost: checkedHost, connect: connect)
    }

    func start(url: URL, dataStoreIdentifier: UUID, callbackHost: String? = nil, proxyHost: String? = nil,
               connect: @escaping Connector) async throws -> WKWebViewConfiguration {
        let operation = try await startForwarders(url: url, hostID: dataStoreIdentifier, callbackHost: callbackHost, connect: connect)
        if callbackHost != nil {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            return configuration
        }
        var ownedProxyLease: LoopbackListeners.Lease?
        do {
            let lease = try await LoopbackListeners.shared.acquire(.socks(dataStoreIdentifier), hostID: dataStoreIdentifier, connect: connect)
            ownedProxyLease = lease
            try checkCurrent(operation)
            proxyLease = lease
            return HostBrowserProxyConfiguration.make(proxy: lease.proxy, port: lease.port,
                dataStoreIdentifier: dataStoreIdentifier, proxyHost: proxyHost)
        } catch {
            ownedProxyLease?.release()
            if self.operation == operation { stop() }
            throw error
        }
    }

    private func startForwarders(url: URL, hostID: UUID, callbackHost: String?,
                                 checkedHost: String? = nil, connect: @escaping Connector) async throws -> UUID {
        // An obsolete invocation must not release a replacement's live leases.
        try Task.checkCancellation()
        stop()
        let operation = UUID()
        self.operation = operation
        do {
            try await forwards.start(url: url, hostID: hostID, callbackHost: callbackHost, checkedHost: checkedHost, connect: connect)
            try checkCurrent(operation)
            return operation
        } catch {
            if self.operation == operation { self.operation = nil }
            throw error
        }
    }

    func stop() {
        operation = nil
        forwards.stop()
        proxyLease?.release()
        proxyLease = nil
    }

    private func checkCurrent(_ operation: UUID) throws {
        try Task.checkCancellation()
        guard self.operation == operation else { throw CancellationError() }
    }
}
#endif
