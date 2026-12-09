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

/// HTTP + WebSocket server for Phase 2 web access. Binds to each
/// Tailscale IP (plus 127.0.0.1), serves static assets at `/`,
/// upgrades `/ws?session=<name>` to WebSocket, and gates both
/// paths via `AuthPolicy.isAllowed(peerIP:)`.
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

    public struct Config {
        public let port: Int
        public let zmxExecutable: URL
        public let zmxDir: URL
        /// Source for `GET /sessions`. Called on each request; runs fast
        /// because the list is read from in-memory AppState (no git work).
        public let sessionsProvider: @Sendable () async -> [SessionInfo]
        /// Resolves a WebSocket session name to the worktree directory the
        /// attach process should start in. Nil preserves the previous
        /// process-cwd behavior for unknown or legacy sessions.
        public let sessionWorktreeProvider: @Sendable (String) async -> String?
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
            zmxExecutable: URL,
            zmxDir: URL,
            sessionsProvider: @escaping @Sendable () async -> [SessionInfo] = { [] },
            sessionWorktreeProvider: @escaping @Sendable (String) async -> String? = { _ in nil },
            sessionSpawnProvider: @escaping @Sendable (String) async throws -> ZmxSpawnConfiguration? = { _ in nil },
            reposProvider: @escaping @Sendable () async -> [RepoInfo] = { [] },
            agentCompletionsProvider: @escaping @Sendable (String?) async -> [AgentCompletionCandidate] = { _ in [] },
            relayedReposProvider: @escaping @Sendable () async -> [RepoInfo] = {
                []
            },
            worktreeCreator: (@Sendable (CreateWorktreeRequest) async -> CreateWorktreeOutcome)? = nil,
            defaultBranchPuller: (@Sendable (PullDefaultBranchRequest) async -> PullDefaultBranchOutcome)? = nil,
            worktreeRemover: (@Sendable (DeleteWorktreeRequest) async -> DeleteWorktreeOutcome)? = nil,
            ghosttyConfigProvider: @escaping @Sendable () async -> String = { "" },
            ghosttyKeybindingsProvider: (@Sendable () async -> [GhosttyAction: ShortcutChord])? = nil,
            worktreePanesProvider: @escaping @Sendable () async -> [WorktreePanes] = { [] },
            relayedWorktreePanesProvider:
                @escaping @Sendable () async -> [WorktreePanes] = { [] },
            remoteAttachmentRegistry: RemoteAttachmentRegistry? = nil,
            displayOwnershipStore: SessionDisplayOwnershipStore = SessionDisplayOwnershipStore()
        ) {
            self.port = port
            self.zmxExecutable = zmxExecutable
            self.zmxDir = zmxDir
            self.sessionsProvider = sessionsProvider
            self.sessionWorktreeProvider = sessionWorktreeProvider
            self.sessionSpawnProvider = sessionSpawnProvider
            self.reposProvider = reposProvider
            self.agentCompletionsProvider = agentCompletionsProvider
            self.relayedReposProvider = relayedReposProvider
            self.worktreeCreator = worktreeCreator
            self.defaultBranchPuller = defaultBranchPuller
            self.worktreeRemover = worktreeRemover
            self.ghosttyConfigProvider = ghosttyConfigProvider
            self.ghosttyKeybindingsProvider = ghosttyKeybindingsProvider
            self.worktreePanesProvider = worktreePanesProvider
            self.relayedWorktreePanesProvider = relayedWorktreePanesProvider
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

    /// Test-only hook: when non-nil, applied as `SO_SNDBUF` on every child
    /// (accepted) channel. Exists to simulate buffer-constrained network
    /// paths like the Tailscale `utun` interface where
    /// `ERR_CONTENT_LENGTH_MISMATCH` was first observed — on loopback the
    /// kernel's huge auto-sized send buffers always swallow the full
    /// response in one go, so the bug is invisible without shrinking the
    /// socket buffer. Unused in production.
    internal static var testingChildSndBuf: Int?

    var beforeBindForTests: (() -> EventLoopFuture<Void>)?
    var shutdownForTests: ((EventLoopGroup, @escaping @Sendable (Error?) -> Void) -> Void)?
    private var shutdownFuture: EventLoopFuture<Void>?
    private var shutdownPending = false
    private var group: EventLoopGroup?
    private var channels: [Channel] = []

    public init(
        config: Config,
        auth: AuthPolicy,
        bindAddresses: [String],
        tlsProvider: WebTLSContextProvider
    ) {
        self.config = config
        self.auth = auth
        self.bindAddresses = bindAddresses
        self.tlsProvider = tlsProvider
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

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        self.group = group

        let capturedConfig = config
        let capturedAuth = auth
        let capturedTLS = tlsProvider

        var bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 16)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
        if let sndBuf = Self.testingChildSndBuf {
            bootstrap = bootstrap.childChannelOption(
                ChannelOptions.socketOption(.so_sndbuf), value: .init(sndBuf)
            )
        }
        bootstrap = bootstrap
            .childChannelInitializer { channel in
                let handler = HTTPHandler(config: capturedConfig, auth: capturedAuth)
                let upgrader = Self.makeWSUpgrader(config: capturedConfig, auth: capturedAuth)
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
                    configuredBootstrap.bind(host: address, port: self.config.port).hop(to: loop)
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

    private static func makeWSUpgrader(config: Config, auth: AuthPolicy) -> NIOWebSocketServerUpgrader {
        return NIOWebSocketServerUpgrader(
            shouldUpgrade: { channel, head in
                guard head.uri.hasPrefix("/ws") else {
                    return channel.eventLoop.makeSucceededFuture(nil)
                }
                let peer = channel.remoteAddress?.ipAddress ?? "unknown"
                let promise = channel.eventLoop.makePromise(of: HTTPHeaders?.self)
                channel.eventLoop.execute {
                    Task {
                        let allowed = await auth.isAllowed(peer)
                        promise.succeed(allowed ? HTTPHeaders() : nil)
                    }
                }
                return promise.futureResult
            },
            upgradePipelineHandler: { channel, head in
                let session = Self.parseSession(from: head.uri)
                let promise = channel.eventLoop.makePromise(of: (String?, ZmxSpawnConfiguration?).self)
                channel.eventLoop.execute {
                    Task {
                        do {
                            let spawn = try await config.sessionSpawnProvider(session)
                            let worktreePath = await config.sessionWorktreeProvider(session)
                            promise.succeed((worktreePath, spawn))
                        } catch {
                            promise.fail(error)
                        }
                    }
                }
                return promise.futureResult.flatMap { worktreePath, spawn in
                    let wsHandler = WebSocketBridgeHandler(
                        sessionName: session,
                        zmxExecutable: config.zmxExecutable,
                        zmxDir: config.zmxDir,
                        workingDirectory: worktreePath.map { URL(fileURLWithPath: $0, isDirectory: true) },
                        spawnConfiguration: spawn,
                        remoteAttachmentRegistry: config.remoteAttachmentRegistry,
                        ownershipStore: config.displayOwnershipStore,
                        ownershipBroadcaster: config.ownershipBroadcaster,
                        defaultKind: Self.declaredDisplayClientKind(from: head)
                    )
                    return channel.pipeline.addHandler(wsHandler)
                }
            }
        )
    }

    private static func parseSession(from uri: String) -> String {
        guard let q = uri.split(separator: "?").dropFirst().first else { return "" }
        for pair in q.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            if kv.count == 2, kv[0] == "session" {
                return String(kv[1]).removingPercentEncoding ?? String(kv[1])
            }
        }
        return ""
    }

    private static func declaredDisplayClientKind(from head: HTTPRequestHead) -> DisplayClientKind {
        if head.headers.first(name: "X-Graftty-Client-Kind")?.lowercased() == "ios" {
            return .ios
        }
        if head.headers.first(name: "User-Agent")?.localizedCaseInsensitiveContains("GrafttyMobile") == true {
            return .ios
        }
        guard let q = head.uri.split(separator: "?").dropFirst().first else { return .web }
        for pair in q.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard kv.count == 2 else { continue }
            let key = String(kv[0]).removingPercentEncoding ?? String(kv[0])
            let value = (String(kv[1]).removingPercentEncoding ?? String(kv[1])).lowercased()
            if (key == "client" || key == "kind" || key == "clientKind"), value == "ios" {
                return .ios
            }
        }
        return .web
    }

    // MARK: - HTTP handler

    // @unchecked Sendable: NIO serializes handler callbacks onto a single
    // event loop, so `currentRequestHead` is thread-confined in practice.
    // The upgrade completionHandler closure requires Sendable capture.
    private final class HTTPHandler: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
        typealias InboundIn = HTTPServerRequestPart
        typealias OutboundOut = HTTPServerResponsePart

        /// Cap accumulated request body before we give up. `POST /worktrees`
        /// accepts a tiny JSON object (~150 bytes); 64 KiB is ~400× larger
        /// than anything legitimate and a hard stop against a malicious
        /// loopback client streaming an endless body to pin server memory.
        /// Since every other route is a GET (no body), this cap never
        /// bites a real request.
        private static let maxBodyBytes = 64 * 1024

        let config: Config
        let auth: AuthPolicy
        var currentRequestHead: HTTPRequestHead?
        /// Accumulated request body for the current in-flight request.
        /// Cleared on `.end`. Short-circuited to "body too large" once
        /// we cross `maxBodyBytes`.
        var currentRequestBody: Data = Data()
        var bodyTooLarge: Bool = false

        init(config: Config, auth: AuthPolicy) {
            self.config = config
            self.auth = auth
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let part = unwrapInboundIn(data)
            switch part {
            case .head(let head):
                currentRequestHead = head
                currentRequestBody.removeAll(keepingCapacity: true)
                bodyTooLarge = false
            case .body(var buf):
                guard !bodyTooLarge else { return }
                if let bytes = buf.readBytes(length: buf.readableBytes) {
                    if currentRequestBody.count + bytes.count > Self.maxBodyBytes {
                        bodyTooLarge = true
                        currentRequestBody.removeAll(keepingCapacity: false)
                    } else {
                        currentRequestBody.append(contentsOf: bytes)
                    }
                }
            case .end:
                guard let head = currentRequestHead else { return }
                currentRequestHead = nil
                let body = currentRequestBody
                let wasTooLarge = bodyTooLarge
                currentRequestBody = Data()
                bodyTooLarge = false

                let peer = context.channel.remoteAddress?.ipAddress ?? "unknown"
                let loop = context.eventLoop
                let promise = loop.makePromise(of: Bool.self)
                let auth = self.auth
                // Register `whenComplete` *before* launching the Task so
                // a very-fast auth check can't succeed the promise before
                // the completion handler is hooked. Launch the Task
                // directly — `promise.succeed` hops to the event loop
                // internally, so wrapping the Task in
                // `eventLoop.execute` is redundant and turned out to
                // wedge on CI (macos-26) when nested bridges ran
                // back-to-back (auth → endpoint handler → respond).
                promise.futureResult.whenComplete { [weak self] result in
                    guard let self else { return }
                    let allowed = (try? result.get()) ?? false
                    if !allowed {
                        Self.respond(context: context, .text("forbidden\n", status: .forbidden))
                        return
                    }
                    if wasTooLarge {
                        Self.respond(context: context, .error(.payloadTooLarge, "request body exceeds \(Self.maxBodyBytes) bytes"))
                        return
                    }
                    self.serveStatic(context: context, head: head, body: body)
                }
                Task {
                    let allowed = await auth.isAllowed(peer)
                    promise.succeed(allowed)
                }
            }
        }

        /// Exact-path REST routes; any other path is a bundled asset or the
        /// SPA index. Each route answers through `answer` (providers) or
        /// `servePost` (mutations).
        private static let routes: [String: (HTTPHandler) -> (ChannelHandlerContext, HTTPRequestHead, Data) -> Void] = [
            "/sessions": { $0.serveSessions },
            "/agent-completions": { $0.serveAgentCompletions },
            "/repos": { $0.serveRepos },
            "/worktrees/panes": { $0.serveWorktreePanes },
            "/ghostty-config": { $0.serveGhosttyConfig },
            "/ghostty-keybindings": { $0.serveGhosttyKeybindings },
            "/worktrees": { $0.serveCreateWorktree },
            "/repos/default-branch/pull": { $0.servePullDefaultBranch },
            "/worktrees/delete": { $0.serveDeleteWorktree },
        ]

        func serveStatic(context: ChannelHandlerContext, head: HTTPRequestHead, body: Data) {
            let path = head.uri.split(separator: "?").first.map(String.init) ?? "/"
            // /ws paths are reserved for WebSocket upgrade; never fall through to
            // the SPA index for plain HTTP requests on those paths.
            if path == "/ws" || path.hasPrefix("/ws/") {
                Self.respond(context: context, .text("not found\n", status: .notFound))
                return
            }
            if let route = Self.routes[path] {
                route(self)(context, head, body)
                return
            }
            do {
                let asset = try WebStaticResources.asset(for: path)
                Self.respondStatic(context: context, head: head, body: asset.data, contentType: asset.contentType)
            } catch WebStaticResources.Error.missingResource {
                // SPA fallback: any non-asset path returns index.html so
                // TanStack Router can resolve client-side routes like
                // /session/<name> when loaded directly by the browser.
                do {
                    let index = try WebStaticResources.indexHTML()
                    Self.respondStatic(context: context, head: head, body: index.data, contentType: index.contentType)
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
            answerLocalThenRelayed(context, head, local: config.worktreePanesProvider,
                                   relayed: config.relayedWorktreePanesProvider)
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
            let includeRelayed = Self.requestsRemoteWorktrees(head)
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
                let required = [request.repoPath, request.worktreeName.trimmingCharacters(in: .whitespaces),
                                request.branchName.trimmingCharacters(in: .whitespaces)]
                return required.contains(where: \.isEmpty) ? "repoPath, worktreeName, and branchName are required" : nil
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
            promise.futureResult.whenSuccess { response in
                Self.respond(context: context, response, acceptsGzip: acceptsGzip)
            }
            Task { promise.succeed(await produce()) }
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

        private static func respondStatic(context: ChannelHandlerContext, head: HTTPRequestHead, body: Data, contentType: String) {
            let tag = etag(for: body)
            let normalizedTag = normalizeWeakETag(tag)
            let ifNoneMatch = head.headers.first(name: "If-None-Match")?
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) } ?? []
            if ifNoneMatch.contains("*") || ifNoneMatch.contains(where: { normalizeWeakETag($0) == normalizedTag }) {
                writeHTTPResponse(
                    context: context,
                    status: .notModified,
                    body: Data(),
                    contentType: contentType,
                    etag: tag,
                    cacheControl: "no-cache"
                )
                return
            }
            writeHTTPResponse(
                context: context,
                status: .ok,
                body: body,
                contentType: contentType,
                acceptsGzip: acceptsGzip(head),
                etag: tag,
                cacheControl: "no-cache"
            )
        }

        private static func requestsRemoteWorktrees(
            _ head: HTTPRequestHead
        ) -> Bool {
            guard let advertised = head.headers.first(
                name: RemoteWorktreeFeatures.headerName
            ) else {
                return false
            }
            return advertised
                .split(separator: ",")
                .contains { feature in
                    feature.trimmingCharacters(in: .whitespacesAndNewlines)
                        == RemoteWorktreeFeatures.oneHopRelay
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
        let defaultKind: DisplayClientKind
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
            ownershipBroadcaster: DisplayOwnershipBroadcaster,
            defaultKind: DisplayClientKind
        ) {
            self.sessionName = sessionName
            self.zmxExecutable = zmxExecutable
            self.zmxDir = zmxDir
            self.workingDirectory = workingDirectory
            self.spawnConfiguration = spawnConfiguration
            self.remoteAttachmentRegistry = remoteAttachmentRegistry
            self.ownershipStore = ownershipStore
            self.ownershipBroadcaster = ownershipBroadcaster
            self.defaultKind = defaultKind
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
                defaultKind: defaultKind,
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
