#if canImport(UIKit)
import GrafttyProtocol
import GrafttyRemoteClient
import SwiftUI

/// Reaches the host's localhost servers from a page on this device.
struct LocalBrowserTunnel: Sendable {
    let isConnected: @Sendable () async -> Bool
    let connect: HostBrowserNetwork.Connector
}

/// Prepares a page for this device's browser, forwarding localhost traffic to the host.
@MainActor @Observable
final class LocalBrowserController {
    let network: HostBrowserNetwork
    let session: LocalBrowserSession
    var allowed = false
    private var owner: () -> Bool = { false }
    private var attempt: UUID?
    private var task: Task<Void, Never>?
    private var connectionWatch: Task<Void, Never>?
    private let place: BrowserPlace

    init(place: BrowserPlace? = nil) {
        self.place = place ?? .thisDevice(host: nil)
        let network = HostBrowserNetwork()
        self.network = network
        session = LocalBrowserSession(release: { network.stop() })
    }

    /// Pass `listener` for a localhost page whose server the host already checked.
    /// Only that page's port is then forwarded, and only to that listener.
    func open(url: URL, hostID: UUID, listener: BrowserDestination? = nil,
              makeTunnel: @escaping () async -> LocalBrowserTunnel?,
              authenticate: @escaping (URL) async throws -> WorktreePortClient.AuthenticationPreview,
              isPaneOwner: @escaping () -> Bool) {
        guard allowed, isPaneOwner(), !session.preparing, session.url == nil else { return }
        stop()
        owner = isPaneOwner
        let attempt = UUID()
        self.attempt = attempt
        task = Task { [weak self] in
            guard let self else { return }
            var callbackHost: String?
            var tunnel: LocalBrowserTunnel?
            await session.open(originalURL: url, isAllowed: { self.allowed && self.owner() }, authorize: {
                guard ["https", "http"].contains(url.scheme?.lowercased() ?? "") else {
                    throw LocalBrowserSession.Failure(message: "Only HTTP and HTTPS pages can open here.")
                }
                // A redirect_uri in a checked page is just data.
                if listener != nil { return url }
                let redirects = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.filter { $0.name == "redirect_uri" } ?? []
                let hasLoopbackRedirect = redirects.contains { item in
                    guard let value = item.value, let redirect = URL(string: value) else { return false }
                    return WorktreeAuthenticationURL.isLoopbackHost(redirect.host ?? "")
                }
                if hasLoopbackRedirect, WorktreeAuthenticationURL(url: url) == nil {
                    throw LocalBrowserSession.Failure(message: "\(self.place.device) can’t complete this page’s sign-in because its return address isn’t supported.")
                }
                // The host approves callbacks only for public sign-in pages. A localhost
                // page forwards its callback port along with its own.
                guard WorktreeAuthenticationURL(url: url) != nil,
                      !WorktreeAuthenticationURL.isLoopbackHost(url.host ?? "") else { return url }
                do {
                    let approval = try await authenticate(url)
                    callbackHost = approval.callbackHost
                    return approval.url
                } catch let failure as WorktreePortClient.Failure {
                    // The host's reason is written for people. Other errors may contain the URL.
                    throw LocalBrowserSession.Failure(message: failure.message)
                }
            }, prepare: { approved in
                let needsTunnel = callbackHost != nil || WorktreeAuthenticationURL.isLoopbackHost(approved.host ?? "")
                if needsTunnel {
                    tunnel = await makeTunnel()
                    try self.checkCurrent(attempt)
                    guard let tunnel, await tunnel.isConnected() else {
                        throw LocalBrowserSession.Failure(message: "\(self.place.host) is disconnected. Reconnect and try again.")
                    }
                    try self.checkCurrent(attempt)
                    do {
                        try await self.network.startLocalPage(url: approved, hostID: hostID, callbackHost: callbackHost,
                                                              checkedHost: listener?.host) { [weak self] socket, host, port, reply in
                            try Task.checkCancellation()
                            guard let self, await self.callbackAllowed(attempt) else {
                                throw DirectSSHHostConnection.ConnectionError.notConnected
                            }
                            if let listener, BrowserDestination(host: host, port: port) != listener { throw UncheckedDestination() }
                            var currentTunnel: LocalBrowserTunnel?
                            do {
                                currentTunnel = await makeTunnel()
                                try Task.checkCancellation()
                                guard let currentTunnel, await self.callbackAllowed(attempt) else {
                                    throw DirectSSHHostConnection.ConnectionError.notConnected
                                }
                                try await currentTunnel.connect(socket, host, port, reply)
                            } catch DirectSSHHostConnection.ConnectionError.notConnected {
                                await self.hostConnectionLost(attempt)
                                throw DirectSSHHostConnection.ConnectionError.notConnected
                            } catch {
                                // A server can refuse one connection while the host stays connected.
                                if await currentTunnel?.isConnected() == false { await self.hostConnectionLost(attempt) }
                                throw error
                            }
                        }
                    } catch {
                        throw LocalBrowserSession.Failure(message: self.portFailure(url: approved, forwardsCallback: listener == nil))
                    }
                }
            })
            if tunnel != nil, session.url != nil, self.attempt == attempt {
                connectionWatch = Task { [weak self] in
                    while !Task.isCancelled {
                        guard let self, self.attempt == attempt else { return }
                        if self.allowed {
                            let currentTunnel = await makeTunnel()
                            let connected = await currentTunnel?.isConnected() == true
                            guard !Task.isCancelled, self.attempt == attempt else { return }
                            if self.allowed, !connected {
                                self.stop(reason: "The page closed because \(self.place.host) disconnected. Reconnect and try again.")
                                return
                            }
                        }
                        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    }
                }
            }
        }
    }

    private struct UncheckedDestination: Error {}

    private func portFailure(url: URL, forwardsCallback: Bool) -> String {
        let callback = forwardsCallback ? WorktreeAuthenticationURL(url: url)?.callbackURL : nil
        var ports: [Int] = []
        for local in [url, callback].compactMap({ $0 })
        where WorktreeAuthenticationURL.isLoopbackHost(local.host ?? "") {
            let port = local.port ?? (local.scheme?.lowercased() == "https" ? 443 : 80)
            if !ports.contains(port) { ports.append(port) }
        }
        let names = ports.map(String.init).joined(separator: " or ")
        return "\(place.device) couldn’t use port \(names). Close anything using \(ports.count > 1 ? "those ports" : "that port") and try again."
    }

    private func checkCurrent(_ attempt: UUID) throws {
        try Task.checkCancellation()
        guard callbackAllowed(attempt) else { throw CancellationError() }
    }
    private func callbackAllowed(_ attempt: UUID) -> Bool {
        self.attempt == attempt && allowed && owner()
    }
    private func hostConnectionLost(_ attempt: UUID) {
        guard self.attempt == attempt, allowed else { return }
        stop(reason: "The page closed because it couldn’t reach \(place.host). Reconnect and try again.")
    }
    func stop(reason: String? = nil) {
        attempt = nil
        task?.cancel(); task = nil
        connectionWatch?.cancel(); connectionWatch = nil
        session.stop(reason: reason)
    }
}
#endif
