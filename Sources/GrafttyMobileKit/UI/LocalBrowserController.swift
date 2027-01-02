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
    /// Identifies the current open, so a view that showed an earlier one can't end it.
    private(set) var attempt: UUID?
    private var task: Task<Void, Never>?
    private var connectionWatch: Task<Void, Never>?
    private let place: BrowserPlace

    init(place: BrowserPlace? = nil) {
        self.place = place ?? .thisDevice(host: nil)
        let network = HostBrowserNetwork()
        self.network = network
        session = LocalBrowserSession(release: { network.stop() })
    }

    /// `checkServer` returns the listener the host checked for a localhost page.
    /// Only that page's port is then forwarded, and only to that listener.
    func open(url: URL, hostID: UUID, checkServer: (() async throws -> BrowserDestination?)? = nil,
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
            var listener: BrowserDestination?
            var callbackHost: String?
            var tunnel: LocalBrowserTunnel?
            await session.open(originalURL: url, isAllowed: { self.allowed && self.owner() }, authorize: {
                listener = try await checkServer?()
                // A redirect_uri in a checked page is just data.
                if listener != nil { return url }
                switch DeviceBrowserLink(url: url) {
                case nil: throw LocalBrowserSession.Failure(message: "Only HTTP and HTTPS pages can open here.")
                case .unsupportedReturn: throw LocalBrowserSession.Failure(message: self.place.unsupportedReturn)
                case .unopenable: throw LocalBrowserSession.Failure(message: BrowserPlace.cannotOpen(url, on: self.place.device))
                // A localhost page forwards its callback port along with its own.
                case .hostPage, .publicPage: return url
                case .signIn: break
                }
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
                        throw LocalBrowserSession.Failure(message: self.place.hostDisconnected)
                    }
                    try self.checkCurrent(attempt)
                    let listener = listener
                    let server = listener ?? BrowserDestination.server(ofPage: approved, callbackHost: callbackHost)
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
                            } catch let ended as PageAccess.Ended
                                where BrowserDestination(host: host, port: port)?.isSameServer(as: server) == true {
                                await self.stop(attempt, reason: ended.message)
                                throw ended
                            } catch {
                                // A server can refuse one connection while the host stays connected.
                                if await currentTunnel?.isConnected() == false { await self.hostConnectionLost(attempt) }
                                throw error
                            }
                        }
                    } catch let error where !(error is CancellationError) {
                        throw LocalBrowserSession.Failure(message: self.place.forwardFailure(error))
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
                                self.stop(attempt, reason: self.place.closedByDisconnect)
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

    private func checkCurrent(_ attempt: UUID) throws {
        try Task.checkCancellation()
        guard callbackAllowed(attempt) else { throw CancellationError() }
    }
    private func callbackAllowed(_ attempt: UUID) -> Bool {
        self.attempt == attempt && allowed && owner()
    }
    private func hostConnectionLost(_ attempt: UUID) {
        guard allowed else { return }
        stop(attempt, reason: place.closedByLostTunnel)
    }
    /// Ends one open, unless another has replaced it.
    @discardableResult
    func stop(_ attempt: UUID, reason: String? = nil) -> Bool {
        guard self.attempt == attempt else { return false }
        stop(reason: reason)
        return true
    }
    func stop(reason: String? = nil) {
        attempt = nil
        task?.cancel(); task = nil
        connectionWatch?.cancel(); connectionWatch = nil
        session.stop(reason: reason)
    }
}
#endif
