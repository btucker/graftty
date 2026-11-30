#if canImport(WebRTC)
#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation
import GrafttyProtocol
import GrafttyTailcat
import GrafttyTunnel
import Network
import NIOCore
import NIOSSH
import WebRTC

/// Common interface for "thing that can accept ICE candidates from a
/// peer." Used by the loopback test to wire ICE both directions
/// without a signaling endpoint. Real signaling (M1.2) replaces this.
public protocol WebRTCIceCandidateReceiver: Sendable {
    func addRemoteIceCandidate(_ candidate: RTCIceCandidate) async throws
}

/// Client-side actor that owns a single `RTCPeerConnection` to a paired
/// host plus its DataChannel.
///
/// This is the scaffold per the [iPad layout design doc](../../../docs/superpowers/specs/2026-05-15-ipad-layout-design.md)
/// §6.1. Subsequent PRs add: signaling exchange (M1.2), Noise handshake
/// over the DataChannel (M1.3), and the channel-framing layer (M1.4)
/// that multiplexes terminal / panes_state / pane_control traffic.
///
/// The instance is per-host: one `RemoteHostConnection` exists per
/// host the user has open in the iPad layout. Host switching tears
/// the current connection down and builds a fresh one.
public actor RemoteHostConnection: WebRTCIceCandidateReceiver {

    public typealias State = RemoteHostConnectionState

    public private(set) var state: State = .idle

    /// Fires on every transition into `.connected`, `.failed`, or
    /// `.closed` — the three states Task 2's coordinator (eviction) and
    /// Task 4's reconnect logic need to observe. Set via
    /// `setOnStateChange(_:)` (an async actor call) BEFORE
    /// `createOffer()` so no transition can slip by before a caller
    /// wires up its observer — there is no synchronous/nonisolated
    /// setter, which would otherwise leave a window between
    /// construction and observer registration.
    private var onStateChange: (@Sendable (State) -> Void)?

    private var factory: RTCPeerConnectionFactory?
    private var peerConnection: RTCPeerConnection?
    private var dataChannel: RTCDataChannel?
    /// `nonisolated let` so `init` can hand the delegate to
    /// `RTCPeerConnectionFactory.peerConnection(with:...)` without
    /// crossing the actor boundary, and the delegate's closures can be
    /// invoked from WebRTC's internal queue without an extra hop.
    /// The delegate classes are `@unchecked Sendable`; their mutable
    /// closure properties carry `nonisolated(unsafe) @Sendable` and
    /// are themselves the explicit synchronization contract with
    /// WebRTC's internal dispatch queue.
    private nonisolated let delegate: PeerConnectionDelegate

    /// Continuation resumed when `iceGatheringState` first reaches `.complete`.
    /// Stored on the actor so the delegate's callback can hop back into
    /// actor-isolated context for a safe single-resume.
    private var iceGatheringContinuation: CheckedContinuation<Void, Never>?
    private var iceGatheringTimeoutTask: Task<Void, Never>?

    /// Locally-gathered ICE candidates emitted before a forwarding target
    /// is bound. Drained in arrival order when `bindIceCandidates(to:)`
    /// runs. Without this buffer, candidates emitted between
    /// `setLocalDescription` and the caller wiring up a target are
    /// delivered to a nil sink and lost — which (with no STUN/TURN and
    /// only host candidates) starves the remote peer of any way to reach
    /// us, leaving the data channel stuck unconfigured. M1.2 signaling
    /// will sit between gathering and "target available" the same way,
    /// so the buffer belongs in production, not just the test path.
    private var pendingLocalCandidates: [RTCIceCandidate] = []
    private var iceCandidateTarget: WebRTCIceCandidateReceiver?

    /// Remote ICE candidates that arrived before `applyAnswer` set the
    /// remote description. libwebrtc rejects `add(_:)` until a remote
    /// description exists, so trickled candidates that race ahead of the
    /// answer must be held and added once `applyAnswer` succeeds — the
    /// receive-side mirror of `pendingLocalCandidates` above. Without
    /// this buffer the race is invisible when ICE gathering completes
    /// fast (candidates ride inside the SDPs), but on a loaded machine
    /// the 5s gathering timeout ships candidate-poor SDPs and the
    /// dropped trickle batch leaves ICE unable to connect.
    private var pendingRemoteCandidates: [RTCIceCandidate] = []
    private var remoteDescriptionApplied = false

    /// Test seam: how many early remote candidates are currently buffered.
    internal var pendingRemoteCandidateCountForTesting: Int {
        pendingRemoteCandidates.count
    }

    /// Bound on how long `waitForIceGatheringComplete` will block when the
    /// SDK never emits `.complete` (iOS simulator, locked-down networks).
    /// Real LAN gathering completes in <100ms, so this only fires in
    /// degenerate environments.
    private static let iceGatheringTimeout: Duration = .seconds(5)

    private let clientKey: Curve25519.Signing.PrivateKey
    private let expectedHostFingerprint: RemoteIdentityFingerprint
    private var sshTransport: SSHNIOTransport?
    private var tailcatPeer: TailcatPeer?
    private var tailcatPipe: TailcatPipe?
    private var directSSH: DirectSSHHostConnection?
    private var directChannel: Channel?
    private var primaryChannel: Channel? { directChannel ?? sshTransport?.channel }
    private var bulkTransport: SSHNIOTransport?
    private var bulkHandlerBox: SSHHandlerBox?
    private var bulkTransportID: UUID?
    private var bulkSetupTask: Task<Void, Never>?
    internal var bulkTransportForTesting: SSHNIOTransport? { bulkTransport }
    internal var hasBulkTransportForTesting: Bool { bulkHandlerBox != nil }

    /// Test seam: whether the inbound-buffering transport is armed.
    /// REMOTE-11.3 pins that this is non-nil from channel creation.
    internal var sshTransportForTesting: SSHNIOTransport? { sshTransport }
    private var sshInstallStarted = false
    /// `NIOSSHHandler` is not declared `Sendable`; wrap in an
    /// `@unchecked Sendable` box so the actor can hold it as a stored
    /// property. All accesses go through actor-isolated methods, so
    /// the lack of internal Sendable enforcement is safe here.
    private var sshHandlerBox: SSHHandlerBox?
    private var teardownTask: Task<Void, Never>?

    public init(
        clientKey: Curve25519.Signing.PrivateKey,
        expectedHostFingerprint: RemoteIdentityFingerprint
    ) {
        self.delegate = PeerConnectionDelegate()
        self.clientKey = clientKey
        self.expectedHostFingerprint = expectedHostFingerprint

        // Install the candidate sink up-front so candidates emitted
        // before `bindIceCandidates(to:)` is called (i.e. during the
        // first ICE gathering pass) are captured rather than dropped.
        // The actor hop preserves arrival order even when the delegate
        // fires on WebRTC's internal queue.
        self.delegate.onIceCandidate = { [weak self] candidate in
            Task { await self?.routeLocalIceCandidate(candidate) }
        }
        // ICE-failed is a terminal signal — see `handleIceStateChange`
        // for why `.disconnected` is deliberately NOT treated the same
        // way. Installed up-front (like `onIceCandidate` above) so a
        // failure that lands before `createOffer` completes is still
        // observed.
        self.delegate.onIceStateChange = { [weak self] _, iceState, _ in
            Task { await self?.handleIceStateChange(iceState) }
        }
        // The data-channel-death terminal signal is wired via the
        // closed-callback passed to `SSHNIOTransport.init` in
        // `performCreateOffer` — the transport owns the channel delegate
        // from creation onward (REMOTE-11.3).
    }

    /// Registers the observer fired on every transition into
    /// `.connected`, `.failed`, or `.closed`. An async actor call (not a
    /// plain settable property) so callers reliably sequence it before
    /// `createOffer()` — see the `onStateChange` doc comment for the
    /// race this avoids.
    public func setOnStateChange(_ handler: (@Sendable (State) -> Void)?) {
        onStateChange = handler
    }

    /// A route failure before SSH can fall back to signaling. Once SSH starts,
    /// propagate every error so another transport cannot bypass rejection.
    func connectTailcat(_ endpoint: TailcatEndpoint, timeout: Duration? = nil) async throws -> Bool {
        let peer = try TailcatPeer.client(address: endpoint.address)
        let pipe: TailcatPipe
        do { pipe = try await peer.dial(port: endpoint.port, timeout: timeout) }
        catch {
            await peer.close()
            try Task.checkCancellation()
            guard state == .idle else { throw CancellationError() }
            return false
        }
        let direct = DirectSSHHostConnection(clientKey: clientKey, expectedHostFingerprint: expectedHostFingerprint)
        do {
            try Task.checkCancellation()
            guard state == .idle else { throw CancellationError() }
            try await direct.connect(input: pipe.file, output: pipe.file)
            try pipe.file.close()
            let (channel, box) = try await direct.connectedTransport()
            try Task.checkCancellation()
            guard state == .idle else { throw CancellationError() }
            tailcatPeer = peer
            tailcatPipe = pipe
            directSSH = direct
            directChannel = channel
            sshHandlerBox = SSHHandlerBox(box.handler)
            setState(.connected)
            channel.closeFuture.whenComplete { [weak self] _ in
                Task { await self?.handleDataChannelClosed() }
            }
            return true
        } catch {
            await direct.close()
            await pipe.close()
            await peer.close()
            throw error
        }
    }

    /// Build the local peer connection and create the data channel.
    /// Returns the local SDP offer for signaling-side hand-off.
    ///
    /// Wraps `performCreateOffer` so ANY failure along the way (peer
    /// connection / data channel init, SDP generation, `setLocalDescription`)
    /// routes through `setState(.failed(reason:))` before rethrowing —
    /// without this, a setup-time failure would leave `state` stuck at
    /// `.idle`/`.connecting` forever with no `onStateChange` firing and
    /// the half-built `RTCPeerConnection` never torn down, silently
    /// violating the "fires on every terminal transition" contract this
    /// task adds.
    public func createOffer() async throws -> RTCSessionDescription {
        do {
            return try await performCreateOffer()
        } catch {
            setState(.failed(reason: "offer creation failed: \(error)"))
            throw error
        }
    }

    private func performCreateOffer() async throws -> RTCSessionDescription {
        let config = Self.defaultConfig()
        let constraints = RTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: nil
        )
        let factory: RTCPeerConnectionFactory
        if let existing = self.factory {
            factory = existing
        } else {
            WebRTCPeerSupport.initializeSSL()
            let created = RTCPeerConnectionFactory(encoderFactory: nil, decoderFactory: nil)
            self.factory = created
            factory = created
        }
        guard let pc = factory.peerConnection(
            with: config,
            constraints: constraints,
            delegate: delegate
        ) else {
            throw ConnectionError.peerConnectionInitFailed
        }
        self.peerConnection = pc

        let dataChannelConfig = RTCDataChannelConfiguration()
        dataChannelConfig.isOrdered = true
        guard let dc = pc.dataChannel(
            forLabel: GrafttyWebRTC.dataChannelLabel,
            configuration: dataChannelConfig
        ) else {
            throw ConnectionError.dataChannelInitFailed
        }
        self.dataChannel = dc
        // Arm the inbound-buffering SSH transport IMMEDIATELY at channel
        // creation — before the channel can possibly open (REMOTE-11.3).
        // `SSHNIOTransport.init` takes over the channel delegate and
        // buffers every inbound byte; `start()` (in
        // `startSSHOverDataChannel`) parks until the channel opens. The
        // host writes its SSH version banner the instant the HOST's open
        // notification lands, which can precede this client's own open
        // handling by several scheduler hops — constructing the transport
        // at our open notification (the previous shape) let that banner
        // land on a delegate that discarded it, and the handshake stalled
        // forever with both sides waiting. The closed-callback passed to
        // the initializer is how this actor learns the DataChannel died,
        // from creation onward.
        let transport = SSHNIOTransport(dataChannel: dc) { [weak self] in
            Task { await self?.handleDataChannelClosed() }
        }
        self.sshTransport = transport

        setState(.connecting)

        let offer = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<RTCSessionDescription, Error>) in
            pc.offer(for: constraints) { sdp, error in
                if let error { continuation.resume(throwing: error); return }
                guard let sdp else { continuation.resume(throwing: ConnectionError.sdpGenerationFailed); return }
                continuation.resume(returning: sdp)
            }
        }
        try await WebRTCPeerSupport.setLocalDescription(pc, offer)
        await waitForIceGatheringComplete(pc)
        return pc.localDescription ?? offer
    }

    /// See `WebRTCHostAgent.waitForIceGatheringComplete` (in the `GrafttyHostAgent` target) for the rationale.
    /// A 5-second timeout falls through with whatever candidates were gathered.
    /// On the iOS simulator, gathering can stay in `.gathering` indefinitely
    /// when the SDK can't see real network interfaces — the timeout keeps the
    /// offer flow making progress instead of hanging.
    private func waitForIceGatheringComplete(_ pc: RTCPeerConnection) async {
        if pc.iceGatheringState == .complete { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.iceGatheringContinuation = continuation
            self.delegate.onIceGatheringComplete = { [weak self] _ in
                Task { await self?.handleIceGatheringComplete() }
            }
            // Re-check inside the actor: if gathering completed between
            // the early-return check and installing the callback, resume
            // immediately. Idempotent — `handleIceGatheringComplete` does
            // nothing when the continuation is already nil.
            if pc.iceGatheringState == .complete {
                self.handleIceGatheringComplete()
                return
            }
            self.iceGatheringTimeoutTask = Task { [weak self] in
                try? await Task.sleep(for: Self.iceGatheringTimeout)
                await self?.handleIceGatheringComplete()
            }
        }
    }

    private func handleIceGatheringComplete() {
        let pending = iceGatheringContinuation
        iceGatheringContinuation = nil
        delegate.onIceGatheringComplete = nil
        iceGatheringTimeoutTask?.cancel()
        iceGatheringTimeoutTask = nil
        pending?.resume()
    }

    /// Apply the answer received from the remote host and return when
    /// the data channel is open (or throw on failure / timeout).
    ///
    /// Failures already routed through `setState(.failed(reason:))`
    /// deeper in `waitForDataChannelOpen` (handshake failure, open
    /// timeout) hit the `isTerminal` guard here and no-op, so this outer
    /// catch only actually fires the observer for a failure that happens
    /// BEFORE that point — `setRemoteDescription` throwing, or this being
    /// called with no peer connection configured.
    public func applyAnswer(_ answer: RTCSessionDescription) async throws {
        do {
            guard let pc = peerConnection else { throw ConnectionError.notConfigured }
            try await WebRTCPeerSupport.setRemoteDescription(pc, answer)
            remoteDescriptionApplied = true
            // Drain candidates that trickled in ahead of the answer.
            // Best-effort per candidate, mirroring the trickle path's
            // semantics — one malformed candidate must not fail the
            // whole answer application. (REMOTE-11.2)
            let drained = pendingRemoteCandidates
            pendingRemoteCandidates.removeAll()
            for candidate in drained {
                try? await Self.addCandidate(candidate, to: pc)
            }
            try await startSSHOverDataChannel()
        } catch {
            setState(.failed(reason: "apply answer failed: \(error)"))
            throw error
        }
    }

    /// Bind locally-gathered ICE candidates so they're routed into the
    /// remote peer's connection. Candidates emitted before this call
    /// are buffered (see `pendingLocalCandidates`) and forwarded in
    /// arrival order; later candidates are forwarded directly. The
    /// M1.1 loopback test wires this directly to the answerer; M1.2
    /// will plug in the signaling endpoint as the `peer` instead.
    public func bindIceCandidates(to peer: WebRTCIceCandidateReceiver) {
        self.iceCandidateTarget = peer
        let drained = pendingLocalCandidates
        pendingLocalCandidates.removeAll()
        // Single Task with sequential awaits so the receiving peer
        // sees candidates in arrival order. Per-candidate Tasks would
        // race against each other on the peer's executor.
        Task {
            for candidate in drained {
                try? await peer.addRemoteIceCandidate(candidate)
            }
        }
    }

    private func routeLocalIceCandidate(_ candidate: RTCIceCandidate) async {
        if let target = iceCandidateTarget {
            try? await target.addRemoteIceCandidate(candidate)
        } else {
            pendingLocalCandidates.append(candidate)
        }
    }

    /// Apply an ICE candidate received from the remote peer. Candidates
    /// arriving before `applyAnswer` has set the remote description are
    /// buffered (libwebrtc rejects them with "remote description was
    /// null") and added once the answer is applied. (REMOTE-11.2)
    public func addRemoteIceCandidate(_ candidate: RTCIceCandidate) async throws {
        guard let pc = peerConnection else { throw ConnectionError.notConfigured }
        guard remoteDescriptionApplied else {
            pendingRemoteCandidates.append(candidate)
            return
        }
        try await Self.addCandidate(candidate, to: pc)
    }

    private static func addCandidate(_ candidate: RTCIceCandidate, to pc: RTCPeerConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            pc.add(candidate) { error in
                if let error { continuation.resume(throwing: error); return }
                continuation.resume()
            }
        }
    }

    /// Open a new SSH terminal session over the established connection.
    /// Throws `ConnectionError.notConnected` if the SSH handshake has not
    /// completed yet (i.e. `applyAnswer` has not returned successfully).
    public func openTerminalSession(sessionName: String, preferPaged: Bool = false, background: Bool = false, initialGrid: DisplayGrid? = nil) async throws -> TerminalSessionClient {
        if background { await bulkSetupTask?.value }
        guard
            let channel = background ? (bulkTransport?.channel ?? primaryChannel) : primaryChannel,
            let box = background ? (bulkHandlerBox ?? sshHandlerBox) : sshHandlerBox
        else {
            throw ConnectionError.notConnected
        }
        if preferPaged {
            let paged = TerminalSessionClient(
                parentChannel: channel, parentHandler: box.handler, sessionName: sessionName
            )
            do {
                try await paged.connect(paged: true, initialGrid: initialGrid)
                if !background { scheduleHistoryConnection(for: paged) }
                return paged
            } catch TerminalSessionClient.ClientError.pagingUnsupported {
                paged.close()
            } catch {
                paged.close()
                throw error
            }
        }
        let client = TerminalSessionClient(
            parentChannel: channel,
            parentHandler: box.handler,
            sessionName: sessionName
        )
        try await client.connect(initialGrid: initialGrid)
        return client
    }

    /// Constructs a `PanesStateChannelClient` against the current SSH
    /// transport but does NOT call `open()` on it. Used by
    /// `PanesStateSubscription`, where the store's `subscribe()` performs
    /// the single open. Throws `ConnectionError.notConnected` if the SSH
    /// handshake has not completed.
    public func makePanesStateClient(
        onSnapshot: @escaping @Sendable ([WorktreePanes]) async -> Void,
        onClosed: @escaping @Sendable (String) async -> Void,
        originAware: Bool = false,
        requestReply: Bool = false
    ) async throws -> PanesStateChannelClient {
        await waitBrieflyForBulkTransport()
        guard
            let channel = bulkHandlerBox != nil ? bulkTransport?.channel : primaryChannel,
            let box = bulkHandlerBox ?? sshHandlerBox
        else {
            throw ConnectionError.notConnected
        }
        return PanesStateChannelClient(
            parentChannel: channel,
            parentHandler: box.handler,
            subsystemName: originAware
                ? SSHChannelTypeNames.panesStateV2
                : SSHChannelTypeNames.panesState,
            requestReply: requestReply,
            onSnapshot: onSnapshot,
            onClosed: onClosed
        )
    }

    public func makeAgentChatClient() throws -> AgentChatChannelClient {
        guard let channel = primaryChannel, let box = sshHandlerBox else {
            throw ConnectionError.notConnected
        }
        return AgentChatChannelClient(parentChannel: channel, parentHandler: box.handler)
    }

    public func makeChromeTabClient() throws -> ChromeTabChannelClient {
        guard
            let channel = primaryChannel,
            let box = sshHandlerBox
        else {
            throw ConnectionError.notConnected
        }
        return ChromeTabChannelClient(
            parentChannel: channel,
            parentHandler: box.handler
        )
    }

    /// Constructs a `PaneControlChannelClient` against the current SSH
    /// transport but does NOT call `open()` on it; the `PaneControlClient`
    /// wrapping it performs the single open. Throws
    /// `ConnectionError.notConnected` if the SSH handshake has not completed.
    public func makePaneControlClient() throws -> PaneControlChannelClient {
        guard
            let channel = primaryChannel,
            let box = sshHandlerBox
        else {
            throw ConnectionError.notConnected
        }
        return PaneControlChannelClient(
            parentChannel: channel,
            parentHandler: box.handler
        )
    }

    /// The TCP destination and DNS lookup both live on the paired host.
    public func openBrowserTunnel(_ socket: NWConnection, host: String, port: Int,
                                  handshakeReply: Data = BrowserProxy.socksSuccessReply) async throws {
        let transport = try await socketTransport()
        _ = try await transport.bridge(socket, host: host, port: port, handshakeReply: handshakeReply)
    }

    public func forwardLocalPort(host: String, port: Int) async throws -> LocalPortForward {
        // Cached desktop listeners follow the primary connection's lifetime;
        // the optional bulk carrier can be replaced independently.
        guard state == .connected, let channel = primaryChannel, let box = sshHandlerBox else {
            throw ConnectionError.notConnected
        }
        return try await LocalPortForward.start(
            transport: SSHSocketTransport(parent: channel, handler: box.handler), host: host, port: port)
    }

    private func socketTransport() async throws -> SSHSocketTransport {
        await waitBrieflyForBulkTransport()
        guard state == .connected,
              let channel = bulkHandlerBox != nil ? bulkTransport?.channel : primaryChannel,
              let box = bulkHandlerBox ?? sshHandlerBox else { throw ConnectionError.notConnected }
        return SSHSocketTransport(parent: channel, handler: box.handler)
    }

    public func makeWorktreeManagementClient() throws
        -> WorktreeManagementChannelClient {
        guard
            let channel = primaryChannel,
            let box = sshHandlerBox
        else {
            throw ConnectionError.notConnected
        }
        return WorktreeManagementChannelClient(
            parentChannel: channel,
            parentHandler: box.handler
        )
    }

    public func makeMCPControlClient(handler: @escaping TeamRPCSession.Handler,
                                     onClose: @escaping @Sendable () async -> Void = {}) throws -> TeamChannelClient {
        guard let channel = primaryChannel, let box = sshHandlerBox else { throw ConnectionError.notConnected }
        return TeamChannelClient(parentChannel: channel, parentHandler: box.handler,
            subsystemName: SSHChannelTypeNames.mcpControl, handler: handler, onClose: onClose)
    }

    public func makeGitControlClient(handler: @escaping TeamRPCSession.Handler,
                                     onClose: @escaping @Sendable () async -> Void = {}) throws -> TeamChannelClient {
        guard let channel = primaryChannel, let box = sshHandlerBox else { throw ConnectionError.notConnected }
        return TeamChannelClient(parentChannel: channel, parentHandler: box.handler,
            subsystemName: SSHChannelTypeNames.gitControl, handler: handler, onClose: onClose)
    }

    public func makeTeamClient(
        handler: @escaping TeamRPCSession.Handler,
        onClose: @escaping @Sendable () async -> Void = {}
    ) throws -> TeamChannelClient {
        guard let channel = primaryChannel, let box = sshHandlerBox else {
            throw ConnectionError.notConnected
        }
        return TeamChannelClient(
            parentChannel: channel,
            parentHandler: box.handler,
            handler: handler,
            onClose: onClose
        )
    }

    /// Waits for the shared teardown, including cleanup already started by a failure.
    public func close() async {
        setState(.closed)
        await teardownTask?.value
    }

    /// Routes every `state` mutation through one place so `onStateChange`
    /// fires exactly once per notify-worthy transition. `.idle` /
    /// `.connecting` update `state` silently — nothing downstream needs
    /// those. `.connected` / `.failed` / `.closed` notify; the latter two
    /// also detach live resources and start ordered teardown first, and are
    /// refused entirely once `state` is already terminal. That refusal is
    /// what keeps an ICE `.failed` and a DataChannel close (which can
    /// both fire for the same dead peer connection, in either order) from
    /// double-notifying the observer, and what makes `close()` idempotent.
    private func setState(_ newState: State) {
        guard !isTerminal else { return }
        state = newState
        switch newState {
        case .idle, .connecting:
            break
        case .connected:
            onStateChange?(newState)
        case .failed, .closed:
            performTeardown()
            onStateChange?(newState)
        }
    }

    /// `true` once `state` has reached a terminal value. See `setState`.
    private var isTerminal: Bool { state.isTerminal }

    /// Detaches live resources and starts ordered asynchronous teardown.
    /// Called once, from `setState`, on the first `.failed` or `.closed`
    /// transition, before notifying observers or allowing another actor turn.
    private func performTeardown() {
        bulkSetupTask?.cancel()
        bulkSetupTask = nil
        let bulk = bulkTransport
        let transport = sshTransport
        let direct = directSSH
        let pipe = tailcatPipe
        let peer = tailcatPeer
        directSSH = nil
        directChannel = nil
        tailcatPipe = nil
        tailcatPeer = nil
        let dc = dataChannel
        let pc = peerConnection
        bulkTransport = nil
        bulkHandlerBox = nil
        bulkTransportID = nil
        sshTransport = nil
        sshHandlerBox = nil
        if let pending = iceGatheringContinuation {
            iceGatheringContinuation = nil
            delegate.onIceGatheringComplete = nil
            pending.resume()
        }
        openTimeoutTask?.cancel()
        openTimeoutTask = nil
        dataChannel = nil
        peerConnection = nil
        iceCandidateTarget = nil
        pendingLocalCandidates.removeAll()
        pendingRemoteCandidates.removeAll()
        remoteDescriptionApplied = false
        // Build the native owner in this synchronous actor turn. The async
        // task retains only this owner, so its raw peer/channel references
        // cannot become final releases on the cooperative executor.
        let nativeShutdown = WebRTCShutdown { [self] in
            dc?.close()
            pc?.close()
            withExtendedLifetime(self) {}
        }
        // Drain SSH before native shutdown, using one task for every caller.
        teardownTask = Task {
            await direct?.close()
            await pipe?.close()
            await peer?.close()
            if let bulk { await bulk.close() }
            if let transport { await transport.close() }
            await nativeShutdown.run()
        }
    }

    /// `RTCIceConnectionState.failed` means ICE has exhausted every
    /// candidate pair and given up — the connection cannot recover on
    /// its own, so this is terminal.
    ///
    /// `.disconnected` is deliberately NOT terminal: WebRTC enters it on
    /// routine, often-transient network blips (a dropped packet burst, a
    /// brief Wi-Fi/cellular handoff) and frequently recovers back to
    /// `.connected` without any application intervention. Treating it as
    /// terminal would evict/reconnect far more eagerly than the
    /// connection quality actually warrants. A bounded grace timer that
    /// escalates a stuck `.disconnected` to terminal is deferred rather
    /// than added here: no consumer needs it yet (Task 2's coordinator
    /// only needs eviction-on-terminal; Task 4's reconnect owns its own
    /// retry timing), and a timer here would need its own
    /// cancel-on-recovery bookkeeping that's easy to get racy against a
    /// later `.connected`/`.failed` report. Revisit if Task 4 needs
    /// bounded disconnected-time semantics.
    private func handleIceStateChange(_ iceState: RTCIceConnectionState) {
        switch iceState {
        case .failed:
            setState(.failed(reason: "ICE connection failed"))
        default:
            break
        }
    }

    /// The data channel can close (peer hung up, transport reset)
    /// without ICE ever reporting `.failed` first — this is the other
    /// terminal signal `setState`'s dedup guard exists for.
    private func handleDataChannelClosed() {
        setState(.failed(reason: "data channel closed"))
    }

    /// Bound on how long the data channel may stay in `.connecting` after
    /// `applyAnswer` runs. Without this, a stalled negotiation (e.g. ICE
    /// agrees no usable path on the iOS simulator) hangs the test/caller
    /// for the entire 15-min GitHub Actions job timeout — the exact mode
    /// PR #184 hit before this timeout was added.
    private static let dataChannelOpenTimeout: Duration = .seconds(30)
    private var openTimeoutTask: Task<Void, Never>?
    private var didTimeOutOpeningDataChannel = false

    /// Install the client SSH handler on the pre-armed transport and
    /// drive the handshake. The transport was constructed at channel
    /// creation (REMOTE-11.3), so every inbound byte since then is
    /// buffered; `transport.start()` parks until the channel opens (a
    /// channel that dies first makes it throw). The open-timeout task is
    /// the liveness bound: a channel that never opens (ICE stalled with
    /// no usable path) transitions the connection to `.failed`, whose
    /// teardown closes the transport and unparks `start()` with an error.
    private func startSSHOverDataChannel() async throws {
        guard !sshInstallStarted else { return }
        sshInstallStarted = true
        guard let transport = sshTransport else { throw ConnectionError.notConfigured }
        didTimeOutOpeningDataChannel = false
        openTimeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.dataChannelOpenTimeout)
            } catch {
                return
            }
            await self?.handleDataChannelOpenTimeout()
        }
        do {
            // Wrap the handler in an SSHHandlerBox inside the event-loop
            // submit closure so only the `@unchecked Sendable` box
            // crosses the async boundary, not the bare `NIOSSHHandler`.
            let box: SSHHandlerBox = try await transport.eventLoop.submit { [clientKey, expectedHostFingerprint] in
                let h = SSHClientSetup.makeHandler(
                    clientKey: clientKey,
                    expectedHostFingerprint: expectedHostFingerprint,
                    allocator: transport.channel.allocator
                )
                try transport.channel.pipeline.syncOperations.addHandler(h)
                return SSHHandlerBox(h)
            }.get()
            try await transport.start()
            openTimeoutTask?.cancel()
            openTimeoutTask = nil
            // `setState` refuses transitions once terminal, so a `close()`
            // that ran during the awaits above cannot be overwritten with
            // `.connected` — but don't hand out the handler box either.
            guard !isTerminal else { return }
            self.sshHandlerBox = box
            bulkSetupTask = Task { [weak self] in await self?.setUpBulkTransport() }
            setState(.connected)
        } catch {
            let surfacedError: Error = didTimeOutOpeningDataChannel
                ? ConnectionError.dataChannelOpenTimedOut
                : error
            openTimeoutTask?.cancel()
            openTimeoutTask = nil
            await transport.close()
            self.sshTransport = nil
            setState(.failed(reason: "SSH handshake failed: \(surfacedError)"))
            throw surfacedError
        }
    }

    private func scheduleHistoryConnection(for client: TerminalSessionClient) {
        let setup = bulkSetupTask
        let task = Task { [weak self, weak client] in
            await setup?.value
            guard !Task.isCancelled, let self, let client else { return }
            await self.attachHistory(to: client)
        }
        client.setHistorySetupTask(task)
    }

    private func attachHistory(to client: TerminalSessionClient) async {
        guard !isTerminal, let bulk = bulkTransport, let handler = bulkHandlerBox else { return }
        do {
            try await client.connectHistory(parentChannel: bulk.channel, parentHandler: handler.handler)
        } catch {
            // Pre-binding negotiation failures retain the primary channel
            // inside connectHistory. A partially bound channel cannot be abandoned:
            // reopen this terminal so every requested page has a receiver.
            client.close()
        }
    }

    private func waitBrieflyForBulkTransport() async {
        guard bulkHandlerBox == nil, let setup = bulkSetupTask else { return }
        let waiter = SSHSubsystemReplyWaiter()
        // Optional acceleration must not turn a healthy interactive connection
        // into a multi-second wait for an unsupported or stalled bulk channel.
        try? await waiter.wait(
            timeout: .milliseconds(150), timeoutError: ConnectionError.notOpen,
            onAbort: {}, start: {
                Task { await setup.value; waiter.finish(.success(())) }
            }
        )
    }

    private func handleBulkTransportClosed(id: UUID) {
        guard bulkTransportID == id else { return }
        bulkTransport = nil
        bulkHandlerBox = nil
        bulkTransportID = nil
    }

    private func setUpBulkTransport() async {
        guard let primary = sshTransport, let handler = sshHandlerBox else { return }
        do {
            let probe = try await openBulkSubsystem(parentChannel: primary.channel, parentHandler: handler.handler)
            try await probe.close().get()
            try Task.checkCancellation()
            guard !isTerminal, let pc = peerConnection else { return }
            let config = RTCDataChannelConfiguration()
            config.isOrdered = true
            guard let dc = pc.dataChannel(forLabel: GrafttyWebRTC.bulkDataChannelLabel, configuration: config) else { return }
            let id = UUID()
            bulkTransportID = id
            let transport = SSHNIOTransport(dataChannel: dc) { [weak self] in
                Task { await self?.handleBulkTransportClosed(id: id) }
            }
            bulkTransport = transport
            let deadline = Task {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                await transport.close()
            }
            defer { deadline.cancel() }
            let box = try await transport.eventLoop.submit { [clientKey, expectedHostFingerprint] in
                let handler = SSHClientSetup.makeHandler(
                    clientKey: clientKey, expectedHostFingerprint: expectedHostFingerprint,
                    allocator: transport.channel.allocator
                )
                try transport.channel.pipeline.syncOperations.addHandler(handler)
                return SSHHandlerBox(handler)
            }.get()
            try await transport.start()
            // The second probe cannot succeed until host-key validation and
            // user authentication have completed on the new SSH transport.
            let authenticated = try await openBulkSubsystem(parentChannel: transport.channel, parentHandler: box.handler)
            try await authenticated.close().get()
            try Task.checkCancellation()
            guard !isTerminal, bulkTransport === transport else { await transport.close(); return }
            bulkHandlerBox = box
        } catch {
            if let transport = bulkTransport { await transport.close() }
            bulkTransport = nil
            bulkHandlerBox = nil
        }
    }

    private func handleDataChannelOpenTimeout() {
        // Only meaningful while the connection is still coming up — a
        // fired timer racing a successful `.connected` (or an earlier
        // terminal transition) must be a no-op. Failing the state tears
        // the transport down, which unparks `startSSHOverDataChannel`'s
        // waiting `transport.start()` with an error.
        guard state != .connected, !isTerminal else { return }
        openTimeoutTask = nil
        didTimeOutOpeningDataChannel = true
        setState(.failed(reason: "data channel did not open within \(Self.dataChannelOpenTimeout)"))
    }

    /// The baseline peer-connection configuration used by Graftty.
    ///
    /// Public so platform adapters and interoperability tests can create the
    /// answering peer with the same LAN-focused ICE policy as this client.
    public static func defaultConfig() -> RTCConfiguration {
        WebRTCPeerSupport.defaultConfig()
    }

    public enum ConnectionError: Error, Equatable, Sendable {
        case peerConnectionInitFailed
        case dataChannelInitFailed
        case sdpGenerationFailed
        case notConfigured
        case notConnected
        case notOpen
        case dataChannelOpenTimedOut
    }
}

/// Sendable-compatible container for `NIOSSHHandler`.
///
/// `NIOSSHHandler` is not declared `Sendable` by swift-nio-ssh, but it is
/// safe to transfer across actor boundaries when every call site accesses it
/// exclusively through the event-loop it was created on — which is the case
/// here: `installSSHHandlerAndResume` hands the handler off to
/// `TerminalSessionClient`, which always dispatches via `parentChannel.eventLoop`.
/// The `@unchecked` annotation satisfies the Swift compiler's actor-isolation
/// check while relying on the caller's event-loop discipline for actual safety.
private final class SSHHandlerBox: @unchecked Sendable {
    let handler: NIOSSHHandler
    init(_ handler: NIOSSHHandler) { self.handler = handler }
}

#endif
