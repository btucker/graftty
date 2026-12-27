import Foundation
import GrafttyProtocol

public typealias ChromeLocalDestinationAuthorization = @Sendable (BrowserDestination) async -> String?

public protocol ChromeTabBackend: Sendable {
    func perform(_ action: ChromeTabAction, authorize: @escaping @Sendable () async -> Bool) async throws -> ChromeTabState
    func stopCapture() async
    func shutdown() async
    func setLocalDestinationAuthorization(_ authorize: ChromeLocalDestinationAuthorization?) async
    /// Registers an optional sink invoked immediately when CDP delivers a new
    /// screencast JPEG frame (`chrome-tabs-v3` server push).
    func setFrameSink(_ sink: (@Sendable (ChromeTabFrame) async -> Void)?) async
}

public extension ChromeTabBackend {
    func shutdown() async { await stopCapture() }
    func setLocalDestinationAuthorization(_ authorize: ChromeLocalDestinationAuthorization?) async {}
    func setFrameSink(_ sink: (@Sendable (ChromeTabFrame) async -> Void)?) async {}
}


/// Owns profiles independently of SSH/WebRTC viewer lifetimes.
public actor ChromeTabBroker {
    public typealias Authorize = @Sendable (_ target: String, _ authenticatedPeerID: String) async -> String?
    public struct CallbackApproval: Sendable {
        public let destination: BrowserDestination
        public let numericHost: String
        public let expires: Date
        public let peerRevision: UInt64

        public init(destination: BrowserDestination, numericHost: String, expires: Date, peerRevision: UInt64) {
            self.destination = destination
            self.numericHost = numericHost
            self.expires = expires
            self.peerRevision = peerRevision
        }
    }

    public typealias AuthorizeOfferCallback = @Sendable (
        _ worktree: String, _ target: String, _ peerID: String, _ offerID: UUID, _ url: String
    ) async -> CallbackApproval?
    public typealias AuthorizeLocalDestination = @Sendable (String, String, BrowserDestination) async -> Bool
    public typealias FrameSink = @Sendable (ChromeTabFrame) async -> Void
    private let authorize: Authorize
    private let makeBackend: @Sendable (String) -> any ChromeTabBackend
    private let authorizeLocalDestination: AuthorizeLocalDestination
    private let authorizeOfferCallback: AuthorizeOfferCallback
    private let scopeExists: @Sendable (String) async -> Bool
    private let idleLifetime: Duration
    private let pruneInterval: Duration
    private var pruneTask: Task<Void, Never>?
    private var revocationTask: Task<Void, Never>?
    private var idleSince: [String: ContinuousClock.Instant] = [:]
    private var backends: [String: any ChromeTabBackend] = [:]
    private var busy: Set<String> = []
    private var closing: Set<String> = []
    private struct Lease {
        let viewerID: UUID
        let target: String
        let peerID: String
        let peerRevision: UInt64
        let callback: CallbackApproval?
        var agentRoute: (origin: BrowserDestination, listener: BrowserDestination)?
    }
    private var viewers: [String: Lease] = [:]
    private var frameSinks: [UUID: FrameSink] = [:]

    public init(authorize: @escaping Authorize,
                authorizeLocalDestination: @escaping AuthorizeLocalDestination = { _, _, _ in false },
                authorizeOfferCallback: @escaping AuthorizeOfferCallback = { _, _, _, _, _ in nil },
                scopeExists: @escaping @Sendable (String) async -> Bool = { _ in true },
                idleLifetime: Duration = .seconds(300), pruneInterval: Duration = .seconds(15),
                makeBackend: @escaping @Sendable (String) -> any ChromeTabBackend) {
        self.authorize = authorize
        self.authorizeLocalDestination = authorizeLocalDestination
        self.authorizeOfferCallback = authorizeOfferCallback
        self.scopeExists = scopeExists
        self.idleLifetime = idleLifetime
        self.pruneInterval = pruneInterval
        self.makeBackend = makeBackend
    }

    deinit {
        pruneTask?.cancel()
        revocationTask?.cancel()
    }

    private func startPruning() {
        guard pruneTask == nil else { return }
        let revocations = BrowserTunnelApprovalStore.shared.revocations()
        revocationTask = Task { [weak self] in
            for await deviceID in revocations {
                await self?.disconnectRevokedPeer(deviceID)
            }
        }
        pruneTask = Task { [weak self, pruneInterval] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: pruneInterval) } catch { return }
                guard await self?.prune() == true else { return }
            }
        }
    }

    func prune() async -> Bool {
        for scope in Array(backends.keys) {
            let exists = await scopeExists(scope)
            let expired = idleSince[scope].map { $0.duration(to: .now) >= idleLifetime } ?? false
            guard !busy.contains(scope), !closing.contains(scope),
                  !exists || (viewers[scope] == nil && expired),
                  let backend = backends.removeValue(forKey: scope) else { continue }
            closing.insert(scope)
            idleSince[scope] = nil
            if let lease = viewers.removeValue(forKey: scope) { frameSinks[lease.viewerID] = nil }
            await backend.setLocalDestinationAuthorization(nil)
            await backend.setFrameSink(nil)
            await backend.shutdown()
            closing.remove(scope)
        }
        if backends.isEmpty {
            pruneTask?.cancel()
            pruneTask = nil
            revocationTask?.cancel()
            revocationTask = nil
            return false
        }
        return true
    }

    private func disconnectRevokedPeer(_ deviceID: RemoteDeviceID) async {
        let revision = BrowserTunnelApprovalStore.shared.revision(for: deviceID)
        let revoked = viewers.values.filter { $0.peerID == deviceID.value && $0.peerRevision != revision }
        for lease in revoked { await disconnect(viewerID: lease.viewerID) }
    }

    public func setFrameSink(viewerID: UUID, sink: FrameSink?) async {
        frameSinks[viewerID] = sink
        if let scope = viewers.first(where: { $0.value.viewerID == viewerID })?.key {
            await syncBackendFrameSink(for: scope)
        }
    }

    private func syncBackendFrameSink(for scope: String) async {
        guard let backend = backends[scope] else { return }
        guard let lease = viewers[scope], frameSinks[lease.viewerID] != nil else {
            await backend.setFrameSink(nil)
            return
        }
        await backend.setFrameSink { [weak self] frame in
            await self?.deliverPushedFrame(frame, scope: scope, expectedViewerID: lease.viewerID)
        }
    }

    private func deliverPushedFrame(_ frame: ChromeTabFrame, scope: String, expectedViewerID: UUID) async {
        guard !closing.contains(scope),
              let lease = viewers[scope],
              lease.viewerID == expectedViewerID,
              let sink = frameSinks[expectedViewerID] else {
            return
        }
        guard await authorize(lease.target, lease.peerID) == scope else {
            await disconnect(viewerID: expectedViewerID)
            return
        }
        guard !closing.contains(scope), viewers[scope]?.viewerID == expectedViewerID else { return }
        await sink(frame)
    }

    /// TerminalSessionHandler appends one full UUID to the authenticated device ID.
    public nonisolated static func ownsDisplay(clientID: String?, peerID: String) -> Bool {
        guard let clientID else { return false }
        let prefix = "ssh-\(peerID)-"
        guard clientID.hasPrefix(prefix) else { return false }
        let suffix = String(clientID.dropFirst(prefix.count))
        return suffix.count == 36 && UUID(uuidString: suffix) != nil
    }

    public func handle(_ request: ChromeTabRequest, peerID: String, viewerID: UUID) async -> ChromeTabResponse {
        guard !Task.isCancelled, !request.target.isEmpty, request.target.utf8.count <= 256,
              request.action.isValid else { return .init(error: "Invalid Chrome request.") }
        guard let scope = await authorize(request.target, peerID), !Task.isCancelled else {
            await disconnect(viewerID: viewerID)
            return .init(error: "Take control of a live local pane before opening Chrome.")
        }
        var agentRoute: (origin: BrowserDestination, listener: BrowserDestination)?
        if let host = request.agentListener {
            guard case .launchOffer(_, let raw) = request.action, let url = URL(string: raw), AgentLink.handles(url),
                  let origin = BrowserDestination(url: url),
                  let listener = BrowserDestination(host: host, port: Int(origin.port)),
                  AgentLink.accepts(listener, for: origin.host) else {
                return .init(error: "Invalid agent browser destination.")
            }
            agentRoute = (origin, listener)
        }
        guard !closing.contains(scope) else { return .init(error: "Chrome viewer is disconnecting. Try again.") }
        if let previous = viewers[scope], previous.viewerID != viewerID {
            if await authorize(previous.target, previous.peerID) != scope { await disconnect(viewerID: previous.viewerID) }
            else { return .init(error: "Another viewer controls this Chrome profile.") }
        }
        guard viewers[scope] == nil || viewers[scope]?.viewerID == viewerID else { return .init(error: "Chrome viewer changed. Try again.") }
        guard busy.insert(scope).inserted else { return .init(error: "Chrome is busy. Try again.") }
        defer { busy.remove(scope) }
        if backends[scope] == nil {
            switch request.action {
            case .launch, .launchOffer: break
            default: return .init(state: .init())
            }
            guard backends.count < 4 else { return .init(error: "The prototype supports four active Chrome profiles.") }
            backends[scope] = makeBackend(scope)
            startPruning()
        }
        guard let backend = backends[scope] else { return .init(error: "Chrome profile is unavailable.") }
        let previous = viewers[scope]
        let revision = BrowserTunnelApprovalStore.shared.revision(for: RemoteDeviceID(value: peerID))
        if let previous, previous.peerRevision != revision {
            await disconnect(viewerID: previous.viewerID)
            return .init(error: "Browser tunnel permission changed. Reconnect to continue.")
        }
        var callback = previous?.peerID == peerID && previous?.target == request.target ? previous?.callback : nil
        if agentRoute != nil { callback = nil }
        else if previous?.target == request.target, previous?.peerID == peerID {
            agentRoute = previous?.agentRoute
        }
        viewers[scope] = Lease(viewerID: viewerID, target: request.target, peerID: peerID, peerRevision: revision,
                               callback: callback, agentRoute: agentRoute)
        idleSince[scope] = nil
        if request.agentListener == nil, case .launchOffer(let offerID, let url) = request.action,
           let approvedCallback = await authorizeOfferCallback(scope, request.target, peerID, offerID, url) {
            guard await authorized(request, peerID: peerID, viewerID: viewerID, scope: scope) else {
                await disconnect(viewerID: viewerID)
                return .init(error: "Pane ownership changed.")
            }
            agentRoute = nil
            callback = approvedCallback
            viewers[scope] = Lease(viewerID: viewerID, target: request.target, peerID: peerID, peerRevision: revision, callback: callback)
        }
        await backend.setLocalDestinationAuthorization { [weak self, callback, agentRoute] destination in
            guard let self, await self.authorized(request, peerID: peerID, viewerID: viewerID, scope: scope) else {
                return nil
            }
            if let agentRoute {
                guard destination == agentRoute.origin,
                      await self.authorizeLocalDestination(scope, peerID, agentRoute.listener),
                      await self.authorized(request, peerID: peerID, viewerID: viewerID, scope: scope) else { return nil }
                return agentRoute.listener.host
            }
            if let callback, callback.expires > .now, callback.destination == destination,
               callback.peerRevision == BrowserTunnelApprovalStore.shared.revision(for: RemoteDeviceID(value: peerID)) {
                return callback.numericHost
            }
            guard await self.authorizeLocalDestination(scope, peerID, destination),
                  await self.authorized(request, peerID: peerID, viewerID: viewerID, scope: scope) else { return nil }
            return destination.host
        }
        await syncBackendFrameSink(for: scope)
        do {
            try Task.checkCancellation()
            guard await authorized(request, peerID: peerID, viewerID: viewerID, scope: scope) else { await disconnect(viewerID: viewerID); return .init(error: "Pane ownership changed.") }
            let state = try await backend.perform(request.action, authorize: { [self] in
                await authorized(request, peerID: peerID, viewerID: viewerID, scope: scope)
            })
            try Task.checkCancellation()
            guard await authorized(request, peerID: peerID, viewerID: viewerID, scope: scope) else { await disconnect(viewerID: viewerID); return .init(error: "Pane ownership changed.") }
            guard state.tabs.count <= 32, state.frame?.jpeg.count ?? 0 <= ChromeTabFrame.maximumJPEGBytes else {
                return .init(error: "Chrome response exceeds prototype limits.")
            }
            return .init(state: state)
        } catch {
            if await authorize(request.target, peerID) != scope || Task.isCancelled { await disconnect(viewerID: viewerID) }
            return .init(error: String(describing: error))
        }
    }
    private func authorized(_ request: ChromeTabRequest, peerID: String, viewerID: UUID, scope: String) async -> Bool {
        guard !Task.isCancelled, !closing.contains(scope), let viewer = viewers[scope], viewer.viewerID == viewerID, viewer.target == request.target, viewer.peerID == peerID,
              await authorize(request.target, peerID) == scope else { return false }
        return !Task.isCancelled && !closing.contains(scope) && viewers[scope]?.viewerID == viewerID
            && viewers[scope]?.target == request.target && viewers[scope]?.peerID == peerID
            && viewer.peerRevision == BrowserTunnelApprovalStore.shared.revision(for: RemoteDeviceID(value: peerID))
    }

    public func disconnect(viewerID: UUID) async {
        frameSinks[viewerID] = nil
        let scopes = viewers.filter { $0.value.viewerID == viewerID }.map(\.key)
        for scope in scopes {
            guard closing.insert(scope).inserted else { continue }
            viewers[scope] = nil
            idleSince[scope] = .now
            await backends[scope]?.setLocalDestinationAuthorization(nil)
            await backends[scope]?.setFrameSink(nil)
            await backends[scope]?.stopCapture()
            closing.remove(scope)
        }
    }

}
