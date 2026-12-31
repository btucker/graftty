#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation
import NIO
import NIOHTTP1
import NIOSSL
import NIOWebSocket
import GrafttyProtocol

/// HTTPS and terminal WebSocket server for the configured Tailscale host.
public final class WebServer {

    public enum Status: Equatable {
        case stopped
        case listening(addresses: [String], port: Int)
        case tailscaleUnavailable
        case magicDNSDisabled
        case httpsCertsNotEnabled
        /// Tailscale is up and MagicDNS is configured; we're awaiting
        /// the cert pair from `/localapi/v0/cert/<fqdn>?type=pair`. On
        /// first-mint the ACME exchange runs 10–30s, so the Settings
        /// pane renders progress instead of freezing the UI. WEB-8.6.
        case provisioningCert
        case certFetchFailed(String)
        case portUnavailable
        case error(String)
    }

    public typealias RepoInfo = GrafttyProtocol.RepoInfo

    /// JSON shape accepted by `POST /worktrees`.
    public struct CreateWorktreeRequest: Codable, Sendable, Equatable {
        public let repoPath: String
        public let worktreeName: String
        public let branchName: String
        /// When `true`, the server routes to `.useExisting` rather than
        /// `.createNew`. Omitting the field on the wire is treated as `false`
        /// so existing clients don't break.
        public let existing: Bool
        public let agent: WorktreeAgentConfiguration

        public init(
            repoPath: String,
            worktreeName: String,
            branchName: String,
            existing: Bool = false,
            agent: WorktreeAgentConfiguration = .init()
        ) {
            self.repoPath = repoPath
            self.worktreeName = worktreeName
            self.branchName = branchName
            self.existing = existing
            self.agent = agent
        }

        // Custom decoder so `existing` defaults to false when absent on
        // the wire (older clients that don't know about this field).
        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.repoPath = try container.decode(String.self, forKey: .repoPath)
            self.worktreeName = try container.decode(String.self, forKey: .worktreeName)
            self.branchName = try container.decode(String.self, forKey: .branchName)
            self.existing = try container.decodeIfPresent(Bool.self, forKey: .existing) ?? false
            self.agent = try container.decodeIfPresent(WorktreeAgentConfiguration.self, forKey: .agent) ?? .init()
        }

        private enum CodingKeys: String, CodingKey {
            case repoPath, worktreeName, branchName, existing, agent
        }
    }

    /// JSON shape returned by `POST /worktrees` on success. Callers
    /// navigate to `/session/<sessionName>` to attach to the first pane
    /// of the new worktree.
    public struct CreateWorktreeResponse: Codable, Sendable, Equatable {
        public let sessionName: String
        public let worktreePath: String

        public init(sessionName: String, worktreePath: String) {
            self.sessionName = sessionName
            self.worktreePath = worktreePath
        }
    }

    /// Outcome a `worktreeCreator` reports back. Success carries the
    /// session name to steer the client to; failure carries the
    /// user-visible message (typically `git worktree add`'s stderr) and
    /// a coarse reason so the handler can pick the right HTTP status.
    public enum CreateWorktreeOutcome: Sendable, Equatable {
        case success(CreateWorktreeResponse)
        case invalid(String)       // 400 — bad input (empty names, unknown repo)
        case gitFailed(String)     // 409 — `git worktree add` rejected the request
        case conflict(message: String) // 409 — semantic conflict (e.g. branch already mounted)
        case internalFailure(String) // 500 — post-success discovery or spawn broke
    }

    /// JSON body accepted by `POST /repos/default-branch/pull`.
    public struct PullDefaultBranchRequest: Codable, Sendable, Equatable {
        public let repoPath: String

        public init(repoPath: String) {
            self.repoPath = repoPath
        }
    }

    /// JSON body returned by `POST /repos/default-branch/pull` on success.
    public struct PullDefaultBranchResponse: Codable, Sendable, Equatable {
        public let ok: Bool

        public init(ok: Bool) {
            self.ok = ok
        }
    }

    /// Outcome a default-branch puller reports back.
    public enum PullDefaultBranchOutcome: Sendable, Equatable {
        case success(PullDefaultBranchResponse)
        case invalid(String)
        case gitFailed(String)
        case internalFailure(String)
    }

    /// JSON body accepted by `POST /worktrees/delete`. `force` mirrors
    /// the Mac's GIT-4.12 "Force Delete" branch — clients send `false`
    /// first, then re-issue with `true` if they receive a 409 carrying
    /// `forceAllowed: true`.
    public struct DeleteWorktreeRequest: Codable, Sendable, Equatable {
        public let worktreePath: String
        public let force: Bool

        public init(worktreePath: String, force: Bool) {
            self.worktreePath = worktreePath
            self.force = force
        }
    }

    /// JSON body returned by `POST /worktrees/delete` on success.
    /// `dismissed == true` when the flow ran the GIT-4.13 prune-on-
    /// vanished branch; `false` when `git worktree remove` succeeded.
    public struct DeleteWorktreeResponse: Codable, Sendable, Equatable {
        public let dismissed: Bool

        public init(dismissed: Bool) {
            self.dismissed = dismissed
        }
    }

    /// Outcome a `worktreeRemover` reports back. `gitFailedForceable`
    /// holds the trimmed `git status --short` snapshot captured at the
    /// failure point — that's what the iOS Force Delete dialog shows
    /// the user, matching ForceDeleteAlert's macOS behavior.
    public enum DeleteWorktreeOutcome: Sendable, Equatable {
        case success(DeleteWorktreeResponse)
        case invalid(String)                       // 400 — empty/main checkout
        case notFound(String)                      // 404 — unknown worktree path
        case gitFailedForceable(stderr: String, shortStatus: String) // 409 forceAllowed:true
        case gitFailedFinal(String)                // 409 forceAllowed:false
        case internalFailure(String)               // 500
    }

    public struct RegisteredSession: Sendable {
        /// Stale worktrees can still have live panes with no working directory.
        public let worktreePath: String?

        public init(worktreePath: String?) { self.worktreePath = worktreePath }
    }

    public struct Config {
        public let port: Int
        public let expectedHost: String
        public let zmxExecutable: URL
        public let zmxDir: URL
        /// Source for `GET /sessions`. Called on each request; runs fast
        /// because the list is read from in-memory AppState (no git work).
        public let sessionsProvider: @Sendable () async -> [SessionInfo]
        /// Resolves a currently registered pane to its terminal attachment context.
        public let registeredSessionProvider: @Sendable (String) async -> RegisteredSession?
        public let sessionSpawnProvider: @Sendable (String) async throws -> ZmxSpawnConfiguration?
        /// Source for `GET /repos`. Same fast-snapshot contract as
        /// `sessionsProvider`: read from in-memory AppState, no git.
        public let reposProvider: @Sendable () async -> [RepoInfo]
        public let agentCompletionsProvider: @Sendable (String?) async -> [AgentCompletionCandidate]
        /// Additional depth-one repositories exposed only to clients that
        /// advertise `remote-worktrees-v1`.
        public let relayedReposProvider: @Sendable () async -> [RepoInfo]
        /// Executes `POST /worktrees`. Nil (default) means the endpoint
        /// is disabled — it responds `503` rather than `404` so the web
        /// client can tell "server doesn't support this yet" apart from
        /// "wrong URL". In production `GrafttyApp` always injects a real
        /// creator; the default exists for tests and early-boot states
        /// where `AppState` isn't wired yet.
        public let worktreeCreator: (@Sendable (CreateWorktreeRequest) async -> CreateWorktreeOutcome)?
        /// Executes `POST /repos/default-branch/pull`. Nil (default)
        /// means the endpoint responds `503`.
        public let defaultBranchPuller: (@Sendable (PullDefaultBranchRequest) async -> PullDefaultBranchOutcome)?
        /// Executes `POST /worktrees/delete`. Nil disables the endpoint
        /// (503), same contract as `worktreeCreator`. Production wires
        /// this to `DeleteWorktreeFlow.delete` via `GrafttyApp.startup()`.
        public let worktreeRemover: (@Sendable (DeleteWorktreeRequest) async -> DeleteWorktreeOutcome)?
        /// Executes `POST /host/worktree-management`, `POST /host/pane-control`
        /// and `/ws/chat` through the same handlers paired devices use. Nil
        /// (tests, early boot) answers 503 or refuses the upgrade.
        public let worktreeManager: (@Sendable (WorktreeManagementRequest) async -> WorktreeManagementResponse)?
        public let paneController: (@Sendable (PaneControlRequest) async -> PaneControlResponse)?
        public let agentChatOpener: AgentChatChannelHandler.Opener?
        /// Files for `POST /host/previews` and `/host/previews/read`. Nil answers 503.
        public let previewStore: RemoteOpenStore?
        /// Source for `GET /ghostty-config`. Returns the Mac-resolved
        /// Ghostty config so a remote client (GrafttyMobile) can render
        /// terminals with the same fonts, theme, and colors as the
        /// native Mac app. Default is empty — clients see an empty body
        /// and fall back to libghostty-spm's defaults.
        public let ghosttyConfigProvider: @Sendable () async -> String
        /// Source for `GET /ghostty-keybindings`. Returns the Mac-resolved
        /// Ghostty action-to-shortcut map so remote clients can expose the
        /// same command shortcuts as the desktop app. Nil answers 503 so a
        /// client that fetches during host startup falls back to bundled
        /// defaults instead of caching an empty map as host-resolved
        /// (WEB-9.10).
        public let ghosttyKeybindingsProvider: (@Sendable () async -> [GhosttyAction: ShortcutChord])?
        /// Source for `GET /worktrees/panes`. Returns one entry per
        /// running worktree with the full pane split-tree + titles, so
        /// a mobile client can render a worktree picker and the
        /// faithful pane layout inside each. Default returns an empty
        /// list.
        public let worktreePanesProvider: @Sendable () async -> [WorktreePanes]
        /// Additional depth-one worktrees exposed only to clients that
        /// advertise `remote-worktrees-v1`.
        public let relayedWorktreePanesProvider:
            @Sendable () async -> [WorktreePanes]
        /// Worktrees on other Macs and cloud agents, for the web client (WEB-12).
        public let remoteWorktrees: WebRemoteWorktrees
        /// Source for `GET /projects`, the web client's project column (WEB-14.1).
        public let projectsProvider: @Sendable () async -> [WebProject]
        /// Source for `GET /theme`, the web client's colours (WEB-16.1). Nil on a host without Ghostty.
        public let themeProvider: (@Sendable () async -> WebTheme)?
        /// TERM-11.5: when set, each WebSocket bridge's WebSession
        /// registers its zmx attach so Mac panes know a remote client
        /// is present. Nil (tests, early boot) disables tracking.
        public let remoteAttachmentRegistry: RemoteAttachmentRegistry?
        /// Shared owner gate for web/iOS display control. Production
        /// injects the process-wide store so WebSocket bridges do not
        /// split ownership state from native panes once those are wired.
        public let displayOwnershipStore: SessionDisplayOwnershipStore
        internal let ownershipBroadcaster: DisplayOwnershipBroadcaster

        public init(
            port: Int,
            expectedHost: String = "localhost",
            zmxExecutable: URL,
            zmxDir: URL,
            sessionsProvider: @escaping @Sendable () async -> [SessionInfo] = { [] },
            registeredSessionProvider: @escaping @Sendable (String) async -> RegisteredSession? = { _ in nil },
            sessionSpawnProvider: @escaping @Sendable (String) async throws -> ZmxSpawnConfiguration? = { _ in nil },
            reposProvider: @escaping @Sendable () async -> [RepoInfo] = { [] },
            agentCompletionsProvider: @escaping @Sendable (String?) async -> [AgentCompletionCandidate] = { _ in [] },
            relayedReposProvider: @escaping @Sendable () async -> [RepoInfo] = {
                []
            },
            worktreeCreator: (@Sendable (CreateWorktreeRequest) async -> CreateWorktreeOutcome)? = nil,
            defaultBranchPuller: (@Sendable (PullDefaultBranchRequest) async -> PullDefaultBranchOutcome)? = nil,
            worktreeRemover: (@Sendable (DeleteWorktreeRequest) async -> DeleteWorktreeOutcome)? = nil,
            worktreeManager: (@Sendable (WorktreeManagementRequest) async -> WorktreeManagementResponse)? = nil,
            paneController: (@Sendable (PaneControlRequest) async -> PaneControlResponse)? = nil,
            agentChatOpener: AgentChatChannelHandler.Opener? = nil,
            previewStore: RemoteOpenStore? = nil,
            ghosttyConfigProvider: @escaping @Sendable () async -> String = { "" },
            ghosttyKeybindingsProvider: (@Sendable () async -> [GhosttyAction: ShortcutChord])? = nil,
            worktreePanesProvider: @escaping @Sendable () async -> [WorktreePanes] = { [] },
            relayedWorktreePanesProvider:
                @escaping @Sendable () async -> [WorktreePanes] = { [] },
            remoteWorktrees: WebRemoteWorktrees = WebRemoteWorktrees(),
            projectsProvider: @escaping @Sendable () async -> [WebProject] = { [] },
            themeProvider: (@Sendable () async -> WebTheme)? = nil,
            remoteAttachmentRegistry: RemoteAttachmentRegistry? = nil,
            displayOwnershipStore: SessionDisplayOwnershipStore = SessionDisplayOwnershipStore()
        ) {
            self.port = port
            self.expectedHost = expectedHost
            self.zmxExecutable = zmxExecutable
            self.zmxDir = zmxDir
            self.sessionsProvider = sessionsProvider
            self.registeredSessionProvider = registeredSessionProvider
            self.sessionSpawnProvider = sessionSpawnProvider
            self.reposProvider = reposProvider
            self.agentCompletionsProvider = agentCompletionsProvider
            self.relayedReposProvider = relayedReposProvider
            self.worktreeCreator = worktreeCreator
            self.defaultBranchPuller = defaultBranchPuller
            self.worktreeRemover = worktreeRemover
            self.worktreeManager = worktreeManager
            self.paneController = paneController
            self.agentChatOpener = agentChatOpener
            self.previewStore = previewStore
            self.ghosttyConfigProvider = ghosttyConfigProvider
            self.ghosttyKeybindingsProvider = ghosttyKeybindingsProvider
            self.worktreePanesProvider = worktreePanesProvider
            self.relayedWorktreePanesProvider = relayedWorktreePanesProvider
            self.remoteWorktrees = remoteWorktrees
            self.projectsProvider = projectsProvider
            self.themeProvider = themeProvider
            self.remoteAttachmentRegistry = remoteAttachmentRegistry
            self.displayOwnershipStore = displayOwnershipStore
            self.ownershipBroadcaster = DisplayOwnershipBroadcaster(store: displayOwnershipStore)
        }

        /// Accepts the range NIO's `bootstrap.bind(host:port:)` will accept
        /// without throwing: 0 (kernel-assigned ephemeral — integration
        /// tests rely on this) through 65535 (`UInt16.max`). Negative
        /// values and values ≥ 65536 are rejected.
        ///
        /// `WebServerController` runs `WebAccessSettings.port` through this
        /// gate before constructing the `Config` — without it, user input
        /// like "99999" would surface as an opaque `NIOBindError` in the
        /// Settings pane status row (`WEB-1.5`).
        public static func isValidListenablePort(_ port: Int) -> Bool {
            (0...65535).contains(port)
        }
    }

    /// Decides whether a given peer IP is allowed. Pluggable so tests
    /// can inject a permissive stub without real Tailscale.
    public struct AuthPolicy {
        public let isAllowed: @Sendable (String) async -> Bool
        public init(isAllowed: @escaping @Sendable (String) async -> Bool) { self.isAllowed = isAllowed }
    }

    public private(set) var status: Status = .stopped
    public let config: Config
    public let auth: AuthPolicy
    public let bindAddresses: [String]
    public let tlsProvider: WebTLSContextProvider
    public let browserApproval: WebBrowserApproval?
    public let browsers: WebBrowserConnections
    private var externalPort: Int?

    /// Test-only hook: when non-nil, applied as `SO_SNDBUF` on every child
    /// (accepted) channel. Exists to simulate buffer-constrained network
    /// paths like the Tailscale `utun` interface where
    /// `ERR_CONTENT_LENGTH_MISMATCH` was first observed — on loopback the
    /// kernel's huge auto-sized send buffers always swallow the full
    /// response in one go, so the bug is invisible without shrinking the
    /// socket buffer. Unused in production.
    internal static var testingChildSndBuf: Int?

    var connectionLimitForTests: ConnectionLimit?
    var preAuthDeadlineForTests: TimeAmount?
    var beforeBindForTests: (() -> EventLoopFuture<Void>)?
    var shutdownForTests: ((EventLoopGroup, @escaping @Sendable (Error?) -> Void) -> Void)?
    var onChildChannelAcceptedForTests: (@Sendable (Channel) -> Void)?
    private var shutdownFuture: EventLoopFuture<Void>?
    private var shutdownPending = false
    private var group: EventLoopGroup?
    private var channels: [Channel] = []

    public init(
        config: Config,
        auth: AuthPolicy,
        bindAddresses: [String],
        tlsProvider: WebTLSContextProvider,
        localApproval: WebBrowserApproval? = nil,
        browsers: WebBrowserConnections = .init()
    ) {
        self.config = config
        self.auth = auth
        self.bindAddresses = bindAddresses
        self.tlsProvider = tlsProvider
        self.browserApproval = localApproval
        self.browsers = browsers
    }

    /// A separate TLS endpoint. The transport is loopback only. Only the
    /// browser grant authorizes data, regardless of forwarded headers.
    public func temporaryGateway(externalPort: Int, browsers: WebBrowserConnections = .init()) -> WebServer? {
        guard self.externalPort == nil, [443, 8443, 10000].contains(externalPort),
              externalPort != config.port else { return nil }
        if case let .listening(_, port) = status, port == externalPort { return nil }
        let gateway = WebServer(config: config, auth: .init { $0 == "127.0.0.1" },
                                bindAddresses: ["127.0.0.1"], tlsProvider: tlsProvider,
                                localApproval: WebBrowserApproval(), browsers: browsers)
        gateway.externalPort = externalPort
        return gateway
    }

    /// Synchronous compatibility entry point for non-async clients. App
    /// lifecycle code uses startAsync/stopAsync and never waits on NIO.
    public func start() throws {
        try startFuture().wait()
    }

    public func startAsync() async throws {
        try Task.checkCancellation()
        do {
            try await startFuture().get()
            try Task.checkCancellation()
        } catch is CancellationError {
            await stopAsync()
            throw CancellationError()
        }
    }

    private func startFuture() throws -> EventLoopFuture<Void> {
        precondition(group == nil, "WebServer already started")
        precondition(!shutdownPending, "WebServer still stopping")
        shutdownFuture = nil
        guard !bindAddresses.isEmpty else {
            status = .tailscaleUnavailable
            throw Status.tailscaleUnavailable.asError
        }
        let expectedHost = config.expectedHost.lowercased()
        guard !expectedHost.isEmpty, expectedHost.utf8.allSatisfy(Self.isDNSCharacter) else {
            status = .magicDNSDisabled
            throw Status.magicDNSDisabled.asError
        }

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        self.group = group

        let capturedConfig = config
        let capturedAuth = auth
        let capturedTLS = tlsProvider
        let approval = browserApproval
        let externalPort = self.externalPort
        let browsers = self.browsers
        let localAddresses = Set(bindAddresses.compactMap { try? SocketAddress(ipAddress: $0, port: 0).ipAddress })
        let credential = WebSocketCredential()
        let connections = connectionLimitForTests ?? ConnectionLimit(maximum: 128, pendingPerPeer: 16)
        let preAuthDeadline = preAuthDeadlineForTests ?? .seconds(20)

        let onChildChannelAccepted = onChildChannelAcceptedForTests
        var bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 16)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
        if let sndBuf = Self.testingChildSndBuf {
            bootstrap = bootstrap.childChannelOption(
                ChannelOptions.socketOption(.so_sndbuf), value: .init(sndBuf)
            )
        }
        bootstrap = bootstrap
            .childChannelInitializer { channel in
                onChildChannelAccepted?(channel)
                let id = ObjectIdentifier(channel)
                let peer = channel.remoteAddress?.ipAddress ?? "unknown"
                guard connections.acquire(id, peer: peer) else {
                    return channel.eventLoop.makeFailedFuture(ConnectionLimitReached())
                }
                channel.closeFuture.whenComplete { _ in connections.release(id) }
                // A proxy on this Mac can pass whois as the owner. Require the
                // separate private grant as well for any connection from self.
                let local = localAddresses.contains(peer) || peer == "127.0.0.1" || peer == "::1"
                let gate = externalPort != nil || local ? approval : nil
                let handler = HTTPHandler(
                    config: capturedConfig, auth: capturedAuth, expectedHost: expectedHost, credential: credential,
                    approval: gate, externalPort: externalPort
                )
                let upgrader = Self.makeWSUpgrader(
                    config: capturedConfig, auth: capturedAuth, expectedHost: expectedHost,
                    credential: credential, approval: gate, externalPort: externalPort, browsers: browsers,
                    eventLoop: channel.eventLoop
                )
                // After a successful WebSocket upgrade, the HTTP encoder/decoder
                // are removed by NIO, but our `HTTPHandler` (added below) stays
                // in the pipeline and would receive raw WebSocketFrames — which
                // it can't decode, crashing with a "tried to decode as type
                // HTTPPart" fatalError. Remove it in the completion handler so
                // the WebSocketBridgeHandler is the only inbound handler after
                // upgrade.
                let upgradeConfig: NIOHTTPServerUpgradeConfiguration = (
                    upgraders: [upgrader],
                    completionHandler: { context in
                        context.channel.pipeline.removeHandler(handler, promise: nil)
                    }
                )
                // Snapshot the current TLS context at channel-accept time. Any
                // in-flight handshake uses this exact context even if a renewal
                // swaps the provider mid-handshake; that's fine — new connections
                // accepted after the swap pick up the fresh context on their
                // next initializer call. WEB-8.3.
                //
                // `NIOSSLServerHandler` is explicitly not `Sendable`, so we
                // add it via `pipeline.syncOperations` (which doesn't require
                // Sendable) rather than the async `pipeline.addHandler`. The
                // child-channel initializer runs on the accepting channel's
                // event loop (see `ServerBootstrap.AcceptHandler.channelRead`
                // in NIOPosix), so `syncOperations` is safe here.
                do {
                    try channel.pipeline.syncOperations.addHandler(
                        IdleStateHandler(readTimeout: .seconds(10)), name: PreAuthTimeout.idleHandlerName
                    )
                    let deadline = PreAuthTimeout(deadline: preAuthDeadline) { connections.finishPending(id) }
                    try channel.pipeline.syncOperations.addHandler(deadline, name: PreAuthTimeout.handlerName)
                    let sslHandler = NIOSSLServerHandler(context: capturedTLS.current())
                    try channel.pipeline.syncOperations.addHandler(sslHandler)
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
                return channel.pipeline.configureHTTPServerPipeline(
                    withServerUpgrade: upgradeConfig
                ).flatMap {
                    channel.pipeline.addHandler(handler)
                }
            }

        let configuredBootstrap = bootstrap
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        // Retain every successful bind as it happens. A later failure must
        // close earlier listeners before shutting down their event loops.
        var bound = loop.makeSucceededVoidFuture()
        for address in bindAddresses {
            bound = bound.flatMap {
                let ready = self.beforeBindForTests?() ?? loop.makeSucceededVoidFuture()
                return ready.hop(to: loop).flatMap {
                    configuredBootstrap.bind(host: address, port: externalPort == nil ? self.config.port : 0).hop(to: loop)
                }.map { channel in
                    self.channels.append(channel)
                }
            }
        }
        return bound.map {
            // Port 0 asks the kernel to assign an ephemeral port. Report the
            // first listener's actual port, matching the synchronous API.
            let actualPort = self.channels.first?.localAddress?.port ?? self.config.port
            self.status = .listening(addresses: self.bindAddresses, port: actualPort)
        }.flatMapError { error in
            self.stopFuture().flatMapThrowing {
                self.status = Self.isAddressInUse(error) ? .portUnavailable : .error("\(error)")
                throw error
            }
        }
    }

    public func stop() {
        try? stopFuture().wait()
    }

    public func stopAsync() async {
        try? await stopFuture().get()
    }

    private func stopFuture() -> EventLoopFuture<Void> {
        browserApproval?.revoke()
        guard let group else {
            status = .stopped
            return shutdownFuture ?? MultiThreadedEventLoopGroup.singleton.next().makeSucceededVoidFuture()
        }
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let closing = channels.map { $0.close().hop(to: loop) }
        channels.removeAll()
        self.group = nil
        shutdownPending = true
        let stopping = EventLoopFuture.whenAllComplete(closing, on: loop).flatMap { _ in
            let shutdown = loop.makePromise(of: Void.self)
            // NIO delivers this callback on its shutdown queue, after all
            // channels and event loops finish. Never wait on an event loop.
            let completion: @Sendable (Error?) -> Void = { error in
                if let error { shutdown.fail(error) } else { shutdown.succeed(()) }
            }
            if let shutdownForTests = self.shutdownForTests {
                shutdownForTests(group, completion)
            } else {
                group.shutdownGracefully(completion)
            }
            return shutdown.futureResult
        }.map { self.status = .stopped }
        stopping.whenComplete { _ in self.shutdownPending = false }
        shutdownFuture = stopping
        return stopping
    }

    /// Recognise an "address already in use" bind failure across the
    /// shapes NIO surfaces it as. Bridged NSError POSIX errno is the
    /// locale-stable check; the string match is a fallback.
    public static func isAddressInUse(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain && ns.code == Int(EADDRINUSE) { return true }
        let s = "\(error)"
        return s.contains("EADDRINUSE") || s.contains("Address already in use")
    }

    // MARK: - WS upgrader factory

    private enum AuthorizedAttachment: Sendable {
        case terminal(session: String, spawn: ZmxSpawnConfiguration?)
        case remoteTerminal(session: String)
        case chat(AgentChatChannelHandler.Opener)
        case presence
    }

    private static func makeWSUpgrader(
        config: Config, auth: AuthPolicy, expectedHost: String, credential: WebSocketCredential,
        approval: WebBrowserApproval?, externalPort: Int?, browsers: WebBrowserConnections,
        eventLoop: EventLoop
    ) -> NIOWebSocketServerUpgrader {
        let attachment = NIOLoopBoundBox<AuthorizedAttachment?>(nil, eventLoop: eventLoop)
        return NIOWebSocketServerUpgrader(
            // One upgrader serves both targets, and a chat message can carry images.
            maxFrameSize: AgentChatClientMessage.maximumEncodedBytes,
            shouldUpgrade: { channel, head in
                guard head.method == .GET,
                      let target = webSocketTarget(in: head.uri),
                      let origin = requestOrigin(host: expectedHost, channel: channel, externalPort: externalPort),
                      origin.matchesHost(in: head.headers), origin.matchesOrigin(in: head.headers),
                      approval?.authorizeUpgrade(head.headers, channel: channel)
                        ?? credential.matchesProtocol(in: head.headers) else {
                    return channel.eventLoop.makeSucceededFuture(nil)
                }

                // The client waits silently for 101 while the server prepares the pane.
                PreAuthTimeout.removeReadIdle(from: channel)

                let peer = channel.remoteAddress?.ipAddress ?? "unknown"
                let promise = channel.eventLoop.makePromise(of: AuthorizedAttachment?.self)
                let authTask = Task {
                    guard await auth.isAllowed(peer), !Task.isCancelled, approval?.isActive(channel) != false else {
                        promise.succeed(nil)
                        return
                    }
                    if case .presence = target {
                        promise.succeed(.presence)
                        return
                    }
                    guard case .terminal(let session) = target else {
                        promise.succeed(config.agentChatOpener.map(AuthorizedAttachment.chat))
                        return
                    }
                    if await config.remoteWorktrees.hasTerminal(session) {
                        promise.succeed(.remoteTerminal(session: session))
                        return
                    }
                    guard await config.registeredSessionProvider(session) != nil,
                          !Task.isCancelled else {
                        promise.succeed(nil)
                        return
                    }
                    do {
                        let spawn = try await config.sessionSpawnProvider(session)
                        // Spawn preparation can suspend while a pane is being restored.
                        guard !Task.isCancelled,
                              await config.registeredSessionProvider(session) != nil else {
                            promise.succeed(nil)
                            return
                        }
                        promise.succeed(.terminal(session: session, spawn: spawn))
                    } catch {
                        promise.succeed(nil)
                    }
                }
                channel.closeFuture.whenComplete { _ in authTask.cancel() }
                return promise.futureResult.map { authorized in
                    guard channel.isActive, approval?.isActive(channel) != false, let authorized else { return nil }
                    attachment.value = authorized
                    return HTTPHeaders([("Sec-WebSocket-Protocol", WebSocketCredential.protocolName)])
                }
            },
            upgradePipelineHandler: { channel, _ in
                guard channel.isActive, approval?.isActive(channel) != false, let authorized = attachment.value else { return channel.close() }
                attachment.value = nil
                // A browser may split any message into frames, as Chromium does for a large paste.
                // The handlers below take whole messages, and close the channel on this one's errors.
                do {
                    try channel.pipeline.syncOperations.addHandler(NIOWebSocketFrameAggregator(
                        minNonFinalFragmentSize: 0, maxAccumulatedFrameCount: 1024,
                        maxAccumulatedFrameSize: AgentChatClientMessage.maximumEncodedBytes))
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
                let presenceOnly: Bool
                if case .presence = authorized { presenceOnly = true } else { presenceOnly = false }
                do {
                    try channel.pipeline.syncOperations.addHandler(
                        WebBrowserHeartbeat(approval: approval, presenceOnly: presenceOnly))
                } catch {
                    return channel.eventLoop.makeFailedFuture(error)
                }
                browsers.connected(channel)
                if presenceOnly {
                    PreAuthTimeout.remove(from: channel)
                    return channel.eventLoop.makeSucceededVoidFuture()
                }
                if case .remoteTerminal(let session) = authorized {
                    PreAuthTimeout.remove(from: channel)
                    return channel.pipeline.addHandler(WebRemoteTerminalHandler(
                        sessionName: session, open: config.remoteWorktrees.openTerminal,
                        ownershipStore: config.displayOwnershipStore, ownershipBroadcaster: config.ownershipBroadcaster,
                        onTerminalActivity: config.remoteWorktrees.onTerminalActivity))
                }
                guard case let .terminal(session, spawn) = authorized else {
                    guard case .chat(let opener) = authorized else { return channel.close() }
                    PreAuthTimeout.remove(from: channel)
                    return channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandlers([
                            WebSocketTextCodec(),
                            AgentChatChannelHandler(deviceID: RemoteDeviceID(value: "web"), opener: opener),
                        ])
                    }
                }
                // NIO flushes the upgrade response before invoking this callback.
                // Check pane registration again before starting the attach child.
                let promise = channel.eventLoop.makePromise(of: RegisteredSession?.self)
                let registrationTask = Task {
                    promise.succeed(await config.registeredSessionProvider(session))
                }
                channel.closeFuture.whenComplete { _ in registrationTask.cancel() }
                return promise.futureResult.flatMap { registration in
                    guard channel.isActive, approval?.isActive(channel) != false, let registration else { return channel.close() }
                    let workingDirectory = registration.worktreePath.map { URL(fileURLWithPath: $0, isDirectory: true) }
                    let wsHandler = WebSocketBridgeHandler(
                        sessionName: session,
                        zmxExecutable: config.zmxExecutable,
                        zmxDir: config.zmxDir,
                        workingDirectory: workingDirectory,
                        spawnConfiguration: spawn,
                        remoteAttachmentRegistry: config.remoteAttachmentRegistry,
                        ownershipStore: config.displayOwnershipStore,
                        ownershipBroadcaster: config.ownershipBroadcaster
                    )
                    PreAuthTimeout.remove(from: channel)
                    return channel.pipeline.addHandler(wsHandler)
                }
            }
        )
    }

    static func webSocketSession(in uri: String) -> String? {
        let target = uri.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        guard target.count == 2, target[0] == "/ws", !target[1].contains("#") else { return nil }
        let sessions = target[1].split(separator: "&").compactMap { pair -> Substring? in
            let fields = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard fields[0].removingPercentEncoding == "session" else { return nil }
            return fields.count == 2 ? fields[1] : ""
        }
        guard sessions.count == 1, let session = sessions[0].removingPercentEncoding,
              !session.isEmpty else { return nil }
        return session
    }

    private static func isDNSCharacter(_ byte: UInt8) -> Bool {
        (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 46
    }

    private static func requestOrigin(host: String, channel: Channel, externalPort: Int?) -> RequestOrigin? {
        (externalPort ?? channel.localAddress?.port).map { RequestOrigin(host: host, port: $0) }
    }

    struct RequestOrigin {
        static let requestHeader = "X-Graftty-Request"

        let host: String
        let port: Int
        private var authority: String { port == 443 ? host : "\(host):\(port)" }
        var webSocketSource: String { "wss://\(authority)" }
        var httpsSource: String { "https://\(authority)" }

        func matchesHost(in headers: HTTPHeaders) -> Bool {
            let hostHeader = Self.asciiLowercasedHeader("Host", in: headers)
            return hostHeader == authority || (port == 443 && hostHeader == "\(host):443")
        }

        func matchesOrigin(in headers: HTTPHeaders) -> Bool {
            Self.asciiLowercasedHeader("Origin", in: headers) == "https://\(authority)"
        }

        func permitsMutation(_ headers: HTTPHeaders) -> Bool {
            matchesHost(in: headers) && matchesOrigin(in: headers)
                && headers["Sec-Fetch-Site"] == ["same-origin"] && Self.hasRequestHeader(headers)
        }

        func permitsCredentialRequest(_ headers: HTTPHeaders) -> Bool {
            matchesHost(in: headers) && Self.hasRequestHeader(headers)
                && (!headers.contains(name: "Origin") || matchesOrigin(in: headers))
                && (!headers.contains(name: "Sec-Fetch-Site") || headers["Sec-Fetch-Site"] == ["same-origin"])
        }

        static func isJSON(_ headers: HTTPHeaders) -> Bool {
            asciiLowercasedHeader("Content-Type", in: headers) == "application/json"
        }

        private static func hasRequestHeader(_ headers: HTTPHeaders) -> Bool {
            headers[requestHeader] == ["1"]
        }

        private static func asciiLowercasedHeader(_ name: String, in headers: HTTPHeaders) -> String? {
            let values = headers[name]
            guard values.count == 1, values[0].utf8.allSatisfy({ $0 < 128 }) else { return nil }
            return values[0].lowercased()
        }
    }

    struct WebSocketCredential: Sendable {
        static let protocolName = "graftty"
        static let credentialPrefix = "graftty-auth."
        private static let purpose = Data("Graftty WebSocket credential".utf8)
        private let key = SymmetricKey(size: .bits256)

        var token: String {
            Data(HMAC<SHA256>.authenticationCode(for: Self.purpose, using: key))
                .base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }

        func matchesProtocol(in headers: HTTPHeaders) -> Bool {
            guard let candidate = Self.protocolToken(in: headers) else { return false }
            return matches(candidate)
        }

        static func protocolToken(in headers: HTTPHeaders) -> Substring? {
            let protocols = headers["Sec-WebSocket-Protocol"].flatMap { line in
                line.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            }
            let credentials = protocols.filter { $0.hasPrefix(Self.credentialPrefix) }
            guard protocols.contains(Self.protocolName), credentials.count == 1 else { return nil }
            return credentials[0].dropFirst(Self.credentialPrefix.count)
        }

        func matches(_ candidate: Substring) -> Bool {
            guard candidate.utf8.count == 43,
                  let bytes = Data(base64Encoded: candidate
                    .replacingOccurrences(of: "-", with: "+")
                    .replacingOccurrences(of: "_", with: "/") + "=") else { return false }

            // HMAC verification compares the fixed-length authentication code in constant time.
            return HMAC<SHA256>.isValidAuthenticationCode(bytes, authenticating: Self.purpose, using: key)
        }
    }

    private struct ConnectionLimitReached: Error {}

    final class ConnectionLimit: @unchecked Sendable {
        private let lock = NSLock()
        private let maximum: Int
        private let pendingPerPeer: Int
        private var count = 0
        private var pendingPeers: [ObjectIdentifier: String] = [:]
        private var pendingCounts: [String: Int] = [:]

        init(maximum: Int, pendingPerPeer: Int) {
            self.maximum = maximum
            self.pendingPerPeer = pendingPerPeer
        }

        func acquire(_ id: ObjectIdentifier, peer: String) -> Bool {
            lock.withLock {
                let pending = pendingCounts[peer, default: 0]
                guard count < maximum, pending < pendingPerPeer else { return false }
                count += 1
                pendingPeers[id] = peer
                pendingCounts[peer] = pending + 1
                return true
            }
        }

        func finishPending(_ id: ObjectIdentifier) {
            lock.withLock { removePending(id) }
        }

        func release(_ id: ObjectIdentifier) {
            lock.withLock {
                removePending(id)
                count -= 1
            }
        }

        private func removePending(_ id: ObjectIdentifier) {
            guard let peer = pendingPeers.removeValue(forKey: id), let pending = pendingCounts[peer] else { return }
            pendingCounts[peer] = pending == 1 ? nil : pending - 1
        }
    }

    final class PreAuthTimeout: ChannelInboundHandler, RemovableChannelHandler {
        typealias InboundIn = ByteBuffer
        static let idleHandlerName = "preAuthIdle"
        static let handlerName = "preAuthDeadline"

        private let deadline: TimeAmount
        private let onRemove: () -> Void
        private var task: Scheduled<Void>?

        init(deadline: TimeAmount, onRemove: @escaping () -> Void = {}) {
            self.deadline = deadline
            self.onRemove = onRemove
        }

        func handlerAdded(context: ChannelHandlerContext) {
            let channel = context.channel
            // An absolute deadline also bounds requests that keep sending partial headers.
            task = context.eventLoop.scheduleTask(in: deadline) { channel.close(promise: nil) }
        }

        func handlerRemoved(context: ChannelHandlerContext) {
            endDeadline()
        }

        private func endDeadline() {
            task?.cancel()
            onRemove()
        }

        func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
            if case .read? = event as? IdleStateHandler.IdleStateEvent {
                context.close(promise: nil)
            } else {
                context.fireUserInboundEventTriggered(event)
            }
        }

        /// For an allowed peer whose request is still arriving: it may take longer
        /// than the deadline, but the idle timeout still ends one that stops sending.
        static func endDeadline(on channel: Channel) {
            (try? channel.pipeline.syncOperations.handler(type: PreAuthTimeout.self))?.endDeadline()
        }

        static func removeReadIdle(from channel: Channel) {
            channel.pipeline.syncOperations.removeHandler(name: idleHandlerName, promise: nil)
        }

        static func remove(from channel: Channel) {
            removeReadIdle(from: channel)
            channel.pipeline.syncOperations.removeHandler(name: handlerName, promise: nil)
        }
    }

    // MARK: - HTTP handler

    // @unchecked Sendable: NIO serializes handler callbacks onto a single
    // event loop, so `currentRequestHead` is thread-confined in practice.
    // The upgrade completionHandler closure requires Sendable capture.
    final class HTTPHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
        typealias InboundIn = HTTPServerRequestPart
        typealias OutboundOut = HTTPServerResponsePart

        let config: Config
        let auth: AuthPolicy
        let expectedHost: String
        let credential: WebSocketCredential
        let approval: WebBrowserApproval?
        let externalPort: Int?
        var currentRequestHead: HTTPRequestHead?
        /// Accumulated request body for the current in-flight request.
        /// Cleared on `.end`. Short-circuited to "body too large" once
        /// we cross `WebServer.maxBodyBytes`.
        var currentRequestBody: Data = Data()
        var bodyTooLarge: Bool = false
        private var bodyLimit = WebServer.maxBodyBytes(path: nil)
        /// Whether the peer of the current request may be served, asked when its head arrives.
        private var authorization: EventLoopFuture<Bool>?
        private var isAuthorized = false

        init(config: Config, auth: AuthPolicy, expectedHost: String, credential: WebSocketCredential,
             approval: WebBrowserApproval? = nil, externalPort: Int? = nil) {
            self.approval = approval
            self.externalPort = externalPort
            self.config = config
            self.auth = auth
            self.expectedHost = expectedHost
            self.credential = credential
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let part = unwrapInboundIn(data)
            switch part {
            case .head(let head):
                currentRequestHead = head
                // Register before lifting upload limits, so revocation also
                // disconnects a client partway through a large POST.
                let authorized = approval?.beginRequest(head.headers, channel: context.channel) != false
                bodyLimit = WebServer.maxBodyBytes(path: authorized ? head.uri : nil)
                currentRequestBody.removeAll(keepingCapacity: true)
                bodyTooLarge = false
                authorize(context: context, browserAllowed: authorized)
            case .body(var buf):
                guard !bodyTooLarge else { return }
                if let bytes = buf.readBytes(length: buf.readableBytes) {
                    if currentRequestBody.count + bytes.count > bodyLimit {
                        bodyTooLarge = true
                        currentRequestBody.removeAll(keepingCapacity: false)
                    } else {
                        currentRequestBody.append(contentsOf: bytes)
                    }
                }
                // Only a route that takes attachments gets this far. An unknown peer's wait in its socket.
                if !isAuthorized, currentRequestBody.count > WebServer.maxBodyBytes(path: nil) {
                    _ = context.channel.setOption(ChannelOptions.autoRead, value: false)
                }
            case .end:
                guard let head = currentRequestHead, let authorization else { return }
                currentRequestHead = nil
                let body = currentRequestBody
                let wasTooLarge = bodyTooLarge
                currentRequestBody = Data()
                bodyTooLarge = false

                authorization.whenComplete { [weak self] result in
                    guard let self, context.channel.isActive else { return }
                    let allowed = (try? result.get()) ?? false
                    if !allowed {
                        Self.respond(context: context, .text("forbidden\n", status: .forbidden))
                        return
                    }
                    if self.approval == nil { PreAuthTimeout.remove(from: context.channel) }
                    if wasTooLarge {
                        Self.respond(context: context, .error(.payloadTooLarge, "request body exceeds \(self.bodyLimit) bytes"))
                        return
                    }
                    self.serveRequest(context: context, head: head, body: body)
                }
            }
        }

        private func authorize(context: ChannelHandlerContext, browserAllowed: Bool) {
            let peer = context.channel.remoteAddress?.ipAddress ?? "unknown"
            let promise = context.eventLoop.makePromise(of: Bool.self)
            let auth = self.auth
            isAuthorized = false
            authorization = promise.futureResult
            // Register `whenComplete` *before* launching the Task so
            // a very-fast auth check can't succeed the promise before
            // the completion handler is hooked. Launch the Task
            // directly — `promise.succeed` hops to the event loop
            // internally, so wrapping the Task in
            // `eventLoop.execute` is redundant and turned out to
            // wedge on CI (macos-26) when nested bridges ran
            // back-to-back (auth → endpoint handler → respond).
            promise.futureResult.whenComplete { [weak self] result in
                guard let self, context.channel.isActive else { return }
                if (try? result.get()) == true {
                    // Do not lift the body limit or absolute timeout for
                    // anonymous gateway traffic, even though it is local.
                    guard browserAllowed else { return }
                    isAuthorized = true
                    PreAuthTimeout.endDeadline(on: context.channel)
                } else {
                    // The rest of the body is read and dropped, so that the refusal can follow it.
                    bodyTooLarge = true
                    currentRequestBody = Data()
                }
                _ = context.channel.setOption(ChannelOptions.autoRead, value: true)
            }
            let authTask = Task {
                let allowed = await auth.isAllowed(peer)
                promise.succeed(allowed && !Task.isCancelled)
            }
            context.channel.closeFuture.whenComplete { _ in authTask.cancel() }
        }

        /// Exact-path REST routes; any other path is a bundled asset or the
        /// SPA index. Each route answers through `answer` (providers) or
        /// `servePost` (mutations).
        private static let routes: [String: (HTTPHandler) -> (ChannelHandlerContext, HTTPRequestHead, Data) -> Void] = [
            "/sessions": { $0.serveSessions },
            "/agent-completions": { $0.serveAgentCompletions },
            "/repos": { $0.serveRepos },
            "/worktrees/panes": { $0.serveWorktreePanes },
            "/projects": { $0.serveProjects },
            "/theme": { $0.serveTheme },
            "/ghostty-config": { $0.serveGhosttyConfig },
            "/ghostty-keybindings": { $0.serveGhosttyKeybindings },
            "/worktrees": { $0.serveCreateWorktree },
            "/repos/default-branch/pull": { $0.servePullDefaultBranch },
            "/worktrees/delete": { $0.serveDeleteWorktree },
            "/host/worktree-management": { $0.serveWorktreeManagement },
            "/host/pane-control": { $0.servePaneControl },
            "/host/previews": { $0.servePreviewList },
            "/host/previews/read": { $0.servePreviewRead },
        ]

        private static func isBrowserPage(_ path: String) -> Bool {
            ["/", "/index.html", "/new"].contains(path) || path.hasPrefix("/worktree/") || path.hasPrefix("/session/")
        }

        private static func approvalPage(context: ChannelHandlerContext, origin: RequestOrigin) {
            guard let index = try? WebStaticResources.indexHTML() else {
                Self.respond(context: context, .text("unavailable", status: .serviceUnavailable))
                return
            }
            let page = String(decoding: index.data, as: UTF8.self)
                .replacingOccurrences(of: "<head>", with: "<head><meta name=browser-approval>")
            writeHTTPResponse(context: context, status: .ok, body: Data(page.utf8),
                              contentType: index.contentType, clientOrigin: origin)
        }

        private func serveRequest(context: ChannelHandlerContext, head: HTTPRequestHead, body: Data) {
            let path = head.uri.split(separator: "?").first.map(String.init) ?? "/"
            let origin = WebServer.requestOrigin(host: expectedHost, channel: context.channel, externalPort: externalPort)
            if let approval {
                guard let origin, origin.matchesHost(in: head.headers),
                      !head.headers.contains(name: "Origin") || origin.matchesOrigin(in: head.headers) else {
                    Self.respond(context: context, .text("forbidden", status: .forbidden))
                    return
                }
                if head.method == .GET, Self.isBrowserPage(path) {
                    Self.approvalPage(context: context, origin: origin)
                    return
                }
                if head.method == .POST, head.uri == "/browser/redeem" {
                    guard origin.permitsMutation(head.headers), RequestOrigin.isJSON(head.headers),
                          body.count <= 128, let code = try? JSONDecoder().decode(String.self, from: body),
                          let session = approval.redeem(code) else {
                        Self.respond(context: context, .text("forbidden", status: .forbidden))
                        return
                    }
                    Self.respond(context: context, .json(session))
                    return
                }
                // The preview iframe is an empty sandbox. All file bytes
                // come from authenticated POSTs in the parent document.
                let bundled = head.method == .GET && ["/app.js", "/app.css", WebPreviewFrame.path].contains(path)
                if !bundled {
                    guard let session = approval.session(head.headers, channel: context.channel) else {
                        Self.respond(context: context, .text("approval required", status: .unauthorized))
                        return
                    }
                    PreAuthTimeout.remove(from: context.channel)
                    if head.method == .GET, head.uri == "/browser/session" {
                        Self.respond(context: context, .json(["expires": session.expires, "remaining": session.remaining]))
                        return
                    }
                }
            }
            if head.method == .POST {
                guard origin?.permitsMutation(head.headers) == true else {
                    Self.respond(context: context, .error(.forbidden, "forbidden"))
                    return
                }
                guard RequestOrigin.isJSON(head.headers) else {
                    Self.respond(context: context, .error(.unsupportedMediaType, "expected application/json"))
                    return
                }
            }
            // /ws paths are reserved for WebSocket upgrade; never fall through to
            // the SPA index for plain HTTP requests on those paths.
            if path == "/ws" || path.hasPrefix("/ws/") {
                if head.headers.contains(name: "Upgrade") {
                    Self.respond(context: context, .text("forbidden\n", status: .forbidden))
                } else {
                    Self.respond(context: context, .text("not found\n", status: .notFound))
                }
                return
            }
            if path == "/ws-token" {
                guard head.method == .GET, origin?.permitsCredentialRequest(head.headers) == true else {
                    Self.respond(context: context, .text("forbidden\n", status: .forbidden))
                    return
                }
                if let approval {
                    guard let ticket = approval.ticket(for: context.channel) else {
                        Self.respond(context: context, .text("unavailable", status: .serviceUnavailable))
                        return
                    }
                    Self.respond(context: context, .text(ticket))
                } else {
                    Self.respond(context: context, .text(credential.token))
                }
                return
            }
            if path == WebPreviewFrame.path {
                guard head.method == .GET, let origin, origin.matchesHost(in: head.headers) else {
                    Self.respond(context: context, .text("forbidden\n", status: .forbidden))
                    return
                }
                WebPreviewFrame.respond(context: context, origin: origin)
                return
            }
            if let route = Self.routes[path] {
                route(self)(context, head, body)
                return
            }
            do {
                let asset = try WebStaticResources.asset(for: path)
                Self.respondStatic(context: context, head: head, asset: asset, origin: origin)
            } catch WebStaticResources.Error.missingResource {
                // SPA fallback: any non-asset path returns index.html so
                // TanStack Router can resolve client-side routes like
                // /session/<name> when loaded directly by the browser.
                do {
                    let index = try WebStaticResources.indexHTML()
                    Self.respondStatic(context: context, head: head, asset: index, origin: origin)
                } catch {
                    Self.respond(context: context, .text("not found\n", status: .notFound))
                }
            } catch {
                Self.respond(context: context, .text("not found\n", status: .notFound))
            }
        }

        /// WEB-5.4: session list for the client's minimal picker.
        private func serveSessions(context: ChannelHandlerContext, head: HTTPRequestHead, body: Data) {
            let provider = config.sessionsProvider
            answer(context, head: head) { .json(await provider()) }
        }

        private func serveAgentCompletions(context: ChannelHandlerContext, head: HTTPRequestHead, body: Data) {
            let provider = config.agentCompletionsProvider
            let worktreeID = URLComponents(string: head.uri)?.queryItems?.first { $0.name == "worktree" }?.value
            answer(context, head: head) { .json(await provider(worktreeID)) }
        }

        /// WEB-7.1: repo list for the "Add Worktree" picker.
        private func serveRepos(context: ChannelHandlerContext, head: HTTPRequestHead, body: Data) {
            answerLocalThenRelayed(context, head, local: config.reposProvider, relayed: config.relayedReposProvider)
        }

        /// IOS-4.10: worktrees + split-faithful pane trees for the mobile
        /// client's worktree → pane drilldown.
        private func serveWorktreePanes(context: ChannelHandlerContext, head: HTTPRequestHead, body: Data) {
            let isWebClient = Self.advertises(RemoteWorktreeFeatures.webSidebar, head)
            answerLocalThenRelayed(context, head, local: config.worktreePanesProvider,
                                   relayed: isWebClient ? config.remoteWorktrees.rows : config.relayedWorktreePanesProvider)
        }

        private func serveTheme(context: ChannelHandlerContext, head: HTTPRequestHead, body: Data) {
            guard let provider = config.themeProvider else {
                Self.respond(context: context, .error(.notFound, "this host has no terminal theme"))
                return
            }
            answer(context, head: head) { .json(await provider()) }
        }

        private func serveProjects(context: ChannelHandlerContext, head: HTTPRequestHead, body: Data) {
            let provider = config.projectsProvider
            answer(context, head: head) { .json(await provider()) }
        }

        /// The local rows followed by the one-hop relayed rows, which only
        /// reach clients that advertise relay support. The local provider
        /// runs first; the relayed one then asks each connected remote Mac.
        private func answerLocalThenRelayed<Item: Encodable & Sendable>(
            _ context: ChannelHandlerContext,
            _ head: HTTPRequestHead,
            local: @escaping @Sendable () async -> [Item],
            relayed: @escaping @Sendable () async -> [Item]
        ) {
            let includeRelayed = Self.advertises(RemoteWorktreeFeatures.oneHopRelay, head)
                || Self.advertises(RemoteWorktreeFeatures.webSidebar, head)
            answer(context, head: head) {
                // Local first, then the one-hop relay, as before #483.
                let localItems = await local()
                let relayedItems = includeRelayed ? await relayed() : []
                return .json(localItems + relayedItems)
            }
        }

        /// IOS-4.7: the Mac's resolved Ghostty config, so a remote client
        /// can render terminals identically to the desktop.
        private func serveGhosttyConfig(context: ChannelHandlerContext, head: HTTPRequestHead, body: Data) {
            let provider = config.ghosttyConfigProvider
            answer(context, head: head) { .text(await provider()) }
        }

        private func serveGhosttyKeybindings(context: ChannelHandlerContext, head: HTTPRequestHead, body: Data) {
            // WEB-9.10: no provider yet (host still starting up) must not
            // read as an authoritative empty map — clients cache 200
            // responses as host-resolved for the whole session.
            guard let provider = config.ghosttyKeybindingsProvider else {
                Self.respond(context: context, .error(.serviceUnavailable, "keybindings provider not ready"))
                return
            }
            answer(context, head: head) { .json(GhosttyKeybindingsResponse(chords: await provider())) }
        }

        /// WEB-7.2: create a new worktree.
        private func serveCreateWorktree(context: ChannelHandlerContext, head: HTTPRequestHead, body: Data) {
            servePost(context: context, head: head, body: body, handler: config.worktreeCreator,
                      unavailable: "worktree creation not available",
                      response: \.restResponse) { (request: CreateWorktreeRequest) in
                // Reject empty inputs here rather than letting git produce a
                // cryptic error. The name sanitizer runs client-side, but a
                // hand-crafted request could still arrive with whitespace
                // that trims to empty.
                // The host names a worktree that has no name, and its new branch.
                let isUnnamed = request.worktreeName.trimmingCharacters(in: .whitespaces).isEmpty
                let hasBranch = !request.branchName.trimmingCharacters(in: .whitespaces).isEmpty
                return request.repoPath.isEmpty || !(hasBranch || (isUnnamed && !request.existing))
                    ? "repoPath and branchName are required" : nil
            }
        }

        /// WEB-7.12: optional pull of the repo's default checkout before
        /// creating a new branch from the default branch.
        private func servePullDefaultBranch(context: ChannelHandlerContext, head: HTTPRequestHead, body: Data) {
            servePost(context: context, head: head, body: body, handler: config.defaultBranchPuller,
                      unavailable: "default branch pull not available",
                      response: \.restResponse) { (request: PullDefaultBranchRequest) in
                request.repoPath.trimmingCharacters(in: .whitespaces).isEmpty ? "repoPath is required" : nil
            }
        }

        /// WEB-7.8 / WEB-7.9 / WEB-7.10: delete or dismiss a worktree.
        private func serveDeleteWorktree(context: ChannelHandlerContext, head: HTTPRequestHead, body: Data) {
            servePost(context: context, head: head, body: body, handler: config.worktreeRemover,
                      unavailable: "worktree deletion not available",
                      response: \.restResponse) { (request: DeleteWorktreeRequest) in
                request.worktreePath.trimmingCharacters(in: .whitespaces).isEmpty ? "worktreePath is required" : nil
            }
        }

        /// WEB-10.2: the paired-device worktree commands. Command failures are
        /// 200 with the handler's own error response, as on a paired channel.
        private func serveWorktreeManagement(context: ChannelHandlerContext, head: HTTPRequestHead, body: Data) {
            let run = config.worktreeManager.map { manager in
                { @Sendable (request: WorktreeManagementRequest) async -> RESTResponse in
                    guard request.isAvailableToBrowsers else {
                        return .error(.forbidden, "this command is not available in the browser")
                    }
                    return .json(await manager(request))
                }
            }
            servePost(context: context, head: head, body: body, handler: run,
                      unavailable: "worktree commands not available", response: { $0 }, missingField: { _ in nil })
        }

        /// WEB-10.3: the paired-device pane commands.
        private func servePaneControl(context: ChannelHandlerContext, head: HTTPRequestHead, body: Data) {
            servePost(context: context, head: head, body: body, handler: config.paneController,
                      unavailable: "pane commands not available", response: { .json($0) }, missingField: { _ in nil })
        }

        /// WEB-11.1: a worktree's files that name no recipient.
        private func servePreviewList(context: ChannelHandlerContext, head: HTTPRequestHead, body: Data) {
            let run = config.previewStore.map { store in
                { @Sendable (request: WebPreviewListRequest) async -> RESTResponse in
                    .json(await store.filesForBrowsers(worktree: request.worktreeID))
                }
            }
            servePost(context: context, head: head, body: body, handler: run,
                      unavailable: "previews not available", response: { $0 }, missingField: { _ in nil })
        }

        /// WEB-11.2: one file's bytes, typed so that no browser renders them. POST-only
        /// although it changes nothing, because a POST carries the origin checks (WEB-11.5).
        private func servePreviewRead(context: ChannelHandlerContext, head: HTTPRequestHead, body: Data) {
            let run = config.previewStore.map { store in
                { @Sendable (request: WebPreviewReadRequest) async -> RESTResponse in
                    guard let bytes = try? await store.fileForBrowsers(id: request.id, worktree: request.worktreeID) else {
                        return .error(.notFound, "This file is no longer available.")
                    }
                    return RESTResponse(status: .ok, body: bytes, contentType: "application/octet-stream")
                }
            }
            servePost(context: context, head: head, body: body, handler: run,
                      unavailable: "previews not available", response: { $0 }, missingField: { _ in nil })
        }

        /// A POST-only mutation: 405 for other verbs (so caching proxies and
        /// curl probes don't surprise the client), 503 before the app wires
        /// the handler, 400 for a body that does not decode or lacks a
        /// required field, then the handler's outcome.
        private func servePost<Request: Decodable & Sendable, Outcome: Sendable>(
            context: ChannelHandlerContext,
            head: HTTPRequestHead,
            body: Data,
            handler: (@Sendable (Request) async -> Outcome)?,
            unavailable: String,
            response: @escaping @Sendable (Outcome) -> RESTResponse,
            missingField: (Request) -> String?
        ) {
            guard head.method == .POST else {
                Self.respond(context: context, .error(.methodNotAllowed, "only POST is supported"))
                return
            }
            guard let handler else {
                Self.respond(context: context, .error(.serviceUnavailable, unavailable))
                return
            }
            let request: Request
            do {
                request = try JSONDecoder().decode(Request.self, from: body)
            } catch {
                Self.respond(context: context, .error(.badRequest, "invalid JSON body: \(error)"))
                return
            }
            if let message = missingField(request) {
                Self.respond(context: context, .error(.badRequest, message))
                return
            }
            answer(context, head: head) { response(await handler(request)) }
        }

        /// Produces the answer off the event loop and writes it back on the
        /// event loop, so NIO's handler lifecycle stays predictable. The
        /// promise is only ever succeeded, so there is no failure branch.
        private func answer(
            _ context: ChannelHandlerContext,
            head: HTTPRequestHead? = nil,
            _ produce: @escaping @Sendable () async -> RESTResponse
        ) {
            let acceptsGzip = head.map(Self.acceptsGzip) ?? false
            let promise = context.eventLoop.makePromise(of: RESTResponse.self)
            let channel = context.channel
            let approval = self.approval
            promise.futureResult.whenSuccess { response in
                guard channel.isActive, approval?.isActive(channel) != false else { return }
                Self.respond(context: context, response, acceptsGzip: acceptsGzip)
            }
            Task {
                guard approval?.isActive(channel) != false else {
                    promise.succeed(.text("forbidden", status: .forbidden))
                    return
                }
                promise.succeed(await produce())
            }
        }

        private static func acceptsGzip(_ head: HTTPRequestHead) -> Bool {
            head.headers["Accept-Encoding"].contains { value in
                value.split(separator: ",").contains { token in
                    let parts = token.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                    guard parts.first == "gzip" else { return false }
                    if let q = parts.dropFirst().first(where: { $0.hasPrefix("q=") }),
                       let weight = Double(q.dropFirst(2)), weight <= 0 {
                        return false
                    }
                    return true
                }
            }
        }

        private static func etag(for data: Data) -> String {
            let digest = SHA256.hash(data: data)
            let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
            // Weak ETag because representation bytes vary with Content-Encoding: gzip (RFC 9110 §8.8.3).
            return "W/\"\(hex)\""
        }

        private static func normalizeWeakETag(_ value: String) -> String {
            value.hasPrefix("W/") ? String(value.dropFirst(2)) : value
        }

        private static func respondStatic(
            context: ChannelHandlerContext, head: HTTPRequestHead, asset: WebStaticResources.Asset, origin: RequestOrigin?
        ) {
            let clientOrigin = asset.contentType.hasPrefix("text/html") ? origin : nil
            let tag = etag(for: asset.data)
            let normalizedTag = normalizeWeakETag(tag)
            let ifNoneMatch = head.headers.first(name: "If-None-Match")?
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) } ?? []
            if ifNoneMatch.contains("*") || ifNoneMatch.contains(where: { normalizeWeakETag($0) == normalizedTag }) {
                writeHTTPResponse(
                    context: context,
                    status: .notModified,
                    body: Data(),
                    contentType: asset.contentType,
                    etag: tag,
                    cacheControl: "no-cache",
                    clientOrigin: clientOrigin
                )
                return
            }
            writeHTTPResponse(
                context: context,
                status: .ok,
                body: asset.data,
                contentType: asset.contentType,
                acceptsGzip: acceptsGzip(head),
                etag: tag,
                cacheControl: "no-cache",
                clientOrigin: clientOrigin
            )
        }

        private static func advertises(_ wanted: String, _ head: HTTPRequestHead) -> Bool {
            guard let advertised = head.headers.first(
                name: RemoteWorktreeFeatures.headerName
            ) else {
                return false
            }
            return advertised
                .split(separator: ",")
                .contains { feature in
                    feature.trimmingCharacters(in: .whitespacesAndNewlines) == wanted
                }
        }

        static func respond(
            context: ChannelHandlerContext,
            status: HTTPResponseStatus,
            body: Data,
            contentType: String,
            acceptsGzip: Bool = false
        ) {
            writeHTTPResponse(context: context, status: status, body: body, contentType: contentType, acceptsGzip: acceptsGzip)
        }

        static func respond(context: ChannelHandlerContext, _ response: RESTResponse, acceptsGzip: Bool = false) {
            respond(context: context, status: response.status, body: response.body, contentType: response.contentType, acceptsGzip: acceptsGzip)
        }
    }

    // MARK: - WebSocket bridge handler

    private final class WebSocketBridgeHandler: ChannelInboundHandler {
        typealias InboundIn = WebSocketFrame
        typealias OutboundOut = WebSocketFrame

        let sessionName: String
        let zmxExecutable: URL
        let zmxDir: URL
        let workingDirectory: URL?
        let spawnConfiguration: ZmxSpawnConfiguration?
        /// TERM-11.5: handed to each WebSession before `start()` so the
        /// session registers its zmx attach (and deregisters on close).
        let remoteAttachmentRegistry: RemoteAttachmentRegistry?
        let ownershipStore: SessionDisplayOwnershipStore
        let ownershipBroadcaster: DisplayOwnershipBroadcaster
        let clientID: DisplayClientID
        private var session: WebSession?
        private weak var channel: Channel?
        private var coordinator: TerminalAttachCoordinator?
        private var output: WebSocketOutput?

        init(
            sessionName: String,
            zmxExecutable: URL,
            zmxDir: URL,
            workingDirectory: URL?,
            spawnConfiguration: ZmxSpawnConfiguration?,
            remoteAttachmentRegistry: RemoteAttachmentRegistry?,
            ownershipStore: SessionDisplayOwnershipStore,
            ownershipBroadcaster: DisplayOwnershipBroadcaster
        ) {
            self.sessionName = sessionName
            self.zmxExecutable = zmxExecutable
            self.zmxDir = zmxDir
            self.workingDirectory = workingDirectory
            self.spawnConfiguration = spawnConfiguration
            self.remoteAttachmentRegistry = remoteAttachmentRegistry
            self.ownershipStore = ownershipStore
            self.ownershipBroadcaster = ownershipBroadcaster
            self.clientID = DisplayClientID("websocket-\(UUID().uuidString)")
        }

        func handlerAdded(context: ChannelHandlerContext) {
            channel = context.channel
            let output = WebSocketOutput(channel: context.channel)
            self.output = output
            let writeOnLoop = NIOLoopBound({ [weak self] (data: Data) in
                self?.session?.write(data)
            }, eventLoop: context.eventLoop)
            let followOnLoop = NIOLoopBound({ [weak self] (snapshot: DisplayOwnershipSnapshot) in
                guard let self,
                      self.ownershipStore.snapshot(sessionName: self.sessionName).grid == snapshot.grid else { return }
                self.session?.resize(cols: snapshot.grid.cols, rows: snapshot.grid.rows)
            }, eventLoop: context.eventLoop)
            let bridge = TerminalAttachCoordinator(
                sessionName: sessionName,
                clientID: clientID,
                defaultKind: .web,
                ownershipStore: ownershipStore,
                broadcaster: ownershipBroadcaster,
                sendText: { payload in
                    output.send(Data(payload.utf8), opcode: .text)
                },
                resize: { [weak self] windowSize in
                    self?.session?.resize(windowSize: windowSize)
                },
                write: { data in writeOnLoop.value(data) },
                followDisplayGrid: { [loop = context.eventLoop] snapshot in
                    loop.execute { followOnLoop.value(snapshot) }
                },
                // The session's shell runs on this host (IOS-11.33).
                fileStaging: HostFileStaging(),
                dispatchImageCommit: { [loop = context.eventLoop] action in
                    loop.execute(action)
                }
            )
            coordinator = bridge
            let sess = WebSession(config: WebSession.Config(
                zmxExecutable: zmxExecutable,
                zmxDir: zmxDir,
                sessionName: sessionName,
                workingDirectory: workingDirectory,
                spawnConfiguration: spawnConfiguration
            ))
            sess.onPTYData = { data in
                output.send(data, opcode: .binary)
            }
            sess.onExit = { [weak self] in
                guard let self, let channel = self.channel else { return }
                channel.eventLoop.execute {
                    let close = WebSocketFrame(
                        fin: true,
                        opcode: .connectionClose,
                        data: channel.allocator.buffer(capacity: 0)
                    )
                    channel.writeAndFlush(close, promise: nil)
                    channel.close(promise: nil)
                }
            }
            sess.onPTYSize = { [weak self, loop = context.eventLoop] cols, rows in
                // Serialize source updates with hello's cached-grid replay.
                loop.execute { [weak self] in
                    self?.coordinator?.handlePTYSize(cols: cols, rows: rows)
                }
            }
            sess.attachmentRegistry = remoteAttachmentRegistry
            do {
                try sess.start()
                session = sess
            } catch {
                let errMsg = #"{"type":"error","message":"session unavailable"}"#
                var buf = context.channel.allocator.buffer(capacity: errMsg.utf8.count)
                buf.writeString(errMsg)
                let frame = WebSocketFrame(fin: true, opcode: .text, data: buf)
                context.writeAndFlush(NIOAny(frame), promise: nil)
                context.close(promise: nil)
            }
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let frame = unwrapInboundIn(data)
            switch frame.opcode {
            case .binary:
                var buf = frame.unmaskedData
                if let bytes = buf.readBytes(length: buf.readableBytes) {
                    coordinator?.handleBinary(Data(bytes))
                }
            case .text:
                var buf = frame.unmaskedData
                if let bytes = buf.readBytes(length: buf.readableBytes) {
                    let payload = Data(bytes)
                    if let env = try? WebControlEnvelope.parse(payload) {
                        coordinator?.handleControl(env)
                    }
                }
            case .connectionClose:
                coordinator?.detach()
                session?.close()
                context.close(promise: nil)
            case .ping:
                output?.send(Data(frame.unmaskedData.readableBytesView), opcode: .pong)
            default:
                break
            }
        }

        func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }

        func channelInactive(context: ChannelHandlerContext) {
            coordinator?.detach()
            session?.close()
            output = nil
        }
    }
}

private extension WebServer.Status {
    var asError: Swift.Error {
        NSError(domain: "WebServer", code: 0, userInfo: [NSLocalizedDescriptionKey: "\(self)"])
    }
}
