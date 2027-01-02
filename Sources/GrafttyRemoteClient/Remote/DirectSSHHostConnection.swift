#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation
import GrafttyProtocol
import NIOCore
import NIOConcurrencyHelpers
import NIOPosix
import NIOSSH
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
#if canImport(Network)
import Network
#endif
import GrafttyTunnel

/// A pinned, key-authenticated Graftty SSH connection over TCP or provider proxy streams.
public actor DirectSSHHostConnection {
    public typealias State = RemoteHostConnectionState
    public private(set) var state: State = .idle
    private let authenticatedExchange = NIOLockedValueBox<String?>(nil)
    public nonisolated var initialKeyExchangeAlgorithm: String? {
        authenticatedExchange.withLockedValue { $0 }
    }

    private let clientKey: Curve25519.Signing.PrivateKey
    private let expectedHostFingerprint: RemoteIdentityFingerprint
    private let username: String
    private let authenticationTimeout: Duration
    /// Resources such as a Tailcat peer that must outlive the SSH transport.
    private var closeHandlers: [@Sendable () async -> Void] = []
    private var nestedStream = false
    private var channel: Channel?
    private var handlerBox: DirectSSHHandlerBox?
    private var onStateChange: (@Sendable (State) -> Void)?
    /// Cached per-connection protocol capability probes so fallback never pays extra RTTs twice.
    private var supportsTerminalPagedV3: Bool?
    private var supportsTerminalPagedV2: Bool?
    private var supportsWorktreeManagementV2: Bool?
    private let capabilityCache = ChannelCapabilityCache()
    /// Persistent worktree-management channel reused across RPCs (avoids 3 RTTs/call).
    private var sharedWorktreeManagementV2: WorktreeManagementV2ChannelClient?
    private var sharedWorktreeManagementV2Opening: Task<WorktreeManagementV2ChannelClient, Error>?
    private var sharedWorktreeManagementV1: SerialRPCClient<WorktreeManagementRequest, WorktreeManagementResponse>?
    private var sharedWorktreeManagementV1Opening: Task<SerialRPCClient<WorktreeManagementRequest, WorktreeManagementResponse>, Error>?

    public static let defaultUsername = "graftty"

    /// How long sign-in may take, and how long when a Mac host must first be
    /// asked to accept this device (REMOTE-34.10).
    public static let defaultAuthenticationTimeout: Duration = .seconds(10)
    public static let approvalAuthenticationTimeout: Duration = .seconds(150)

    /// `username` is ignored by hosts for trusted keys; a runner reads an
    /// invite enrollment from it for an unknown key (REMOTE-33.8).
    public init(clientKey: Curve25519.Signing.PrivateKey, expectedHostFingerprint: RemoteIdentityFingerprint,
                username: String = defaultUsername,
                authenticationTimeout: Duration = defaultAuthenticationTimeout) {
        self.authenticationTimeout = authenticationTimeout
        self.clientKey = clientKey
        self.expectedHostFingerprint = expectedHostFingerprint
        self.username = username
    }
    public func setOnStateChange(_ handler: (@Sendable (State) -> Void)?) { onStateChange = handler }

    public func connect(host: String, port: Int = 8801) async throws {
        guard !host.isEmpty, (1...65535).contains(port) else { throw ConnectionError.invalidEndpoint }
        try await connect(transport: .tcp(host, port))
    }

    /// Duplicates the proxy handles. The caller owns its process and original
    /// handles; this connection closes only the duplicates, including on failure.
    public func connect(input: FileHandle, output: FileHandle) async throws {
        try await connect(transport: .pipes(input, output))
    }

    private enum Transport { case tcp(String, Int), pipes(FileHandle, FileHandle), agentLink(Channel) }

    /// Only the local pairing store supplies the pin. Never reuse the intermediary's
    /// host identity or send an enrollment username over the inner connection.
    public func openRelayedAgentLink(_ url: URL, route: AgentLinkRoute, pin: RemoteIdentityFingerprint,
                                      stillPaired: @escaping @Sendable () -> Bool = { true })
        async throws -> (AgentLink, DirectSSHHostConnection) {
        let endpoint = try AgentLink.server(of: url)
        guard pin != expectedHostFingerprint else { throw AgentLink.Failure.unavailable }
        let inner = DirectSSHHostConnection(clientKey: clientKey, expectedHostFingerprint: pin)
        let stream = try await agentStream(AgentLinkRoute.relayPrefix + AgentLinkRoute.encode(route))
        do {
            try await inner.connect(transport: .agentLink(stream))
            try Task.checkCancellation()
            guard stillPaired() else { throw AgentLink.Failure.unavailable }
            let response = try await inner.sendWorktreeManagement(.openResource(
                worktreeID: try AgentLinkRoute.encode(route.target),
                request: .port(endpoint.port, host: endpoint.canonicalHost, session: route.target.paneID)))
            try Task.checkCancellation()
            return (try AgentLink.relayed(url, response: response), inner)
        } catch {
            stream.close(promise: nil)
            await inner.close()
            throw error
        }
    }

    /// Open only the downstream Graftty subsystem on this existing SSH session.
    public func openAgentLinkOrigin(target: AgentLinkRoute.Target, viewer: RemoteIdentityFingerprint) async throws -> Channel {
        let origin = AgentLinkRoute.Origin(target: target, viewer: viewer)
        return try await agentStream(AgentLinkRoute.originPrefix + AgentLinkRoute.encode(origin))
    }

    private func agentStream(_ subsystem: String) async throws -> Channel {
        let (parent, ssh) = try connectedTransport()
        let waiter = SSHSubsystemReplyWaiter()
        let child = try await openChildChannel(parentChannel: parent, parentHandler: ssh.handler,
                                               closeParentOnTimeout: false) { channel, _ in
            // SSH request acknowledgements are events. Keep data (including the
            // server banner) queued until the receiving pipeline is installed.
            channel.setOption(ChannelOptions.autoRead, value: false).flatMap {
                channel.pipeline.addHandler(SubsystemAckRelay(waiter: waiter,
                    rejected: AgentLink.Failure.unavailable, closed: AgentLink.Failure.unavailable))
            }
        }
        do {
            try await requestSubsystem(subsystem, on: child, waiter: waiter, timeout: .seconds(10),
                                       timeoutError: ConnectionError.timedOut)
            return child
        } catch {
            child.close(promise: nil)
            throw error
        }
    }

    private func connect(transport: Transport) async throws {
        guard state == .idle else { throw ConnectionError.notIdle }
        try Task.checkCancellation()
        setState(.connecting)
        let key = clientKey
        let fingerprint = expectedHostFingerprint
        let username = username
        do {
            // Return the winning channel and its waiter together. A fast
            // rejection can tear down the pipeline before connect resumes.
            typealias Attempt = (Channel, DirectSSHAuthenticationHandler)
            let initialize: @Sendable (Channel) -> EventLoopFuture<Attempt> = { channel in
                // TCP Happy Eyeballs may initialize several channels. Each
                // transport owns its authentication state until it wins.
                let waiter = SSHReplyWaiter<Void>()
                let exchange = NIOLockedValueBox<String?>(nil)
                let handler = SSHClientSetup.makeHandler(clientKey: key, expectedHostFingerprint: fingerprint,
                    allocator: channel.allocator, username: username,
                    onInitialKeyExchange: { algorithm in exchange.withLockedValue { $0 = algorithm } },
                    onAuthenticationRejected: { waiter.finish(.failure(ConnectionError.authenticationRejected)) })
                channel.closeFuture.whenComplete { _ in waiter.finish(.failure(ChannelError.ioOnClosedChannel)) }
                return channel.eventLoop.makeCompletedFuture {
                    let authentication = DirectSSHAuthenticationHandler(
                        waiter: waiter, handlerBox: DirectSSHHandlerBox(handler), exchange: exchange)
                    try channel.pipeline.syncOperations.addHandler(handler)
                    try channel.pipeline.syncOperations.addHandler(authentication)
                    return (channel, authentication)
                }
            }
            let attempt: Attempt
            switch transport {
            case .agentLink(let stream):
                nestedStream = true
                attempt = try await stream.pipeline.addHandler(SSHChannelDataCodec()).flatMap {
                    stream.setOption(ChannelOptions.autoRead, value: true)
                }.flatMap {
                    initialize(stream)
                }.get()
                stream.read()
            case .tcp(let host, let port):
                attempt = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                    .connectTimeout(.seconds(10))
                    .channelOption(ChannelOptions.socketOption(.so_keepalive), value: 1)
                    .channelOption(ChannelOptions.tcpOption(.tcp_nodelay), value: 1)
                    .connect(host: host, port: port, channelInitializer: initialize)
            case .pipes(let input, let output):
                let reader = fcntl(input.fileDescriptor, F_DUPFD_CLOEXEC, 0)
                guard reader >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                let writer = fcntl(output.fileDescriptor, F_DUPFD_CLOEXEC, 0)
                guard writer >= 0 else { closeDescriptor(reader); throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                let initialized = NIOLockedValueBox(false)
                do {
                    attempt = try await NIOPipeBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                        .channelOption(
                            ChannelOptions.recvAllocator,
                            value: AdaptiveRecvByteBufferAllocator(minimum: 4096, initial: 65536, maximum: 262144)
                        )
                        .takingOwnershipOfDescriptors(input: reader, output: writer) { channel in
                            initialized.withLockedValue { $0 = true }
                            return initialize(channel)
                        }
                } catch {
                    // Descriptor validation/construction failures retain caller
                    // ownership. Once initialized, NIO closes the channel on a
                    // pipeline or registration failure. Do not close reused FDs.
                    if !initialized.withLockedValue({ $0 }) {
                        closeDescriptor(reader); closeDescriptor(writer)
                    }
                    throw error
                }
            }
            let (channel, authentication) = attempt
            self.channel = channel
            guard !state.isTerminal else { throw CancellationError() }
            handlerBox = authentication.handlerBox
            channel.closeFuture.whenComplete { [weak self] _ in Task { await self?.transportClosed() } }
            try await authentication.waiter.wait(timeout: authenticationTimeout, timeoutError: ConnectionError.timedOut,
                                  onAbort: { channel.close(promise: nil) }, start: {})
            try Task.checkCancellation()
            guard !state.isTerminal, channel.isActive else { throw ChannelError.ioOnClosedChannel }
            let algorithm = authentication.exchange.withLockedValue { $0 }
            authenticatedExchange.withLockedValue { $0 = algorithm }
            setState(.connected)
        } catch {
            setState(.failed(reason: String(describing: error)))
            await disposeTransport()
            throw error
        }
    }

    public func makePanesStateClient(
        onSnapshot: @escaping @Sendable ([WorktreePanes]) async -> Void,
        onClosed: @escaping @Sendable (String) async -> Void,
        originAware: Bool = false, compressed: Bool = false, requestReply: Bool = false
    ) throws -> PanesStateChannelClient {
        try makePanesStateClient(onSnapshot: onSnapshot, onClosed: onClosed,
            originAware: originAware, compressed: compressed, requestReply: requestReply, onSidebarSnapshot: { _ in })
    }

    func makePanesStateClient(
        onSnapshot: @escaping @Sendable ([WorktreePanes]) async -> Void,
        onClosed: @escaping @Sendable (String) async -> Void,
        originAware: Bool = false, compressed: Bool = false, requestReply: Bool = false,
        onSidebarSnapshot: @escaping @Sendable (SidebarSnapshot?) async -> Void
    ) throws -> PanesStateChannelClient {
        let (channel, handler) = try connectedTransport()
        let subsystem: String
        let outcomeHandler: (@Sendable (Bool) -> Void)?
        if originAware && compressed {
            if requestReply, capabilityCache.supportsPanesStateV2Compressed == false {
                throw PanesStateChannelClient.ClientError.subsystemRejected
            }
            subsystem = SSHChannelTypeNames.panesStateV2Compressed
            if requestReply {
                let cache = capabilityCache
                outcomeHandler = { cache.setPanesStateV2Compressed($0) }
            } else {
                outcomeHandler = nil
            }
        } else if originAware {
            if requestReply, capabilityCache.supportsPanesStateV2 == false {
                throw PanesStateChannelClient.ClientError.subsystemRejected
            }
            subsystem = SSHChannelTypeNames.panesStateV2
            if requestReply {
                let cache = capabilityCache
                outcomeHandler = { cache.setPanesStateV2($0) }
            } else {
                outcomeHandler = nil
            }
        } else {
            subsystem = SSHChannelTypeNames.panesState
            outcomeHandler = nil
        }
        return PanesStateChannelClient(parentChannel: channel, parentHandler: handler.handler,
            subsystemName: subsystem, compressed: originAware && compressed,
            requestReply: requestReply, onSubsystemOutcome: outcomeHandler,
            onSnapshot: onSnapshot, onClosed: onClosed, onSidebarSnapshot: onSidebarSnapshot)
    }

    public func makePanesStateV3Client(
        options: PanesStateV3Options = .init(),
        onSnapshot: @escaping @Sendable ([WorktreePanes]) async -> Void,
        onClosed: @escaping @Sendable (String) async -> Void,
        onSidebarSnapshot: @escaping @Sendable (SidebarSnapshot?) async -> Void = { _ in }
    ) throws -> PanesStateChannelClient {
        let (channel, handler) = try connectedTransport()
        if capabilityCache.supportsPanesStateV3 == false {
            throw PanesStateChannelClient.ClientError.subsystemRejected
        }
        let cache = capabilityCache
        return PanesStateChannelClient(
            parentChannel: channel,
            parentHandler: handler.handler,
            subsystemName: SSHChannelTypeNames.panesStateV3,
            compressed: true,
            v3Options: options,
            requestReply: true,
            onSubsystemOutcome: { cache.setPanesStateV3($0) },
            onSnapshot: onSnapshot,
            onClosed: onClosed,
            onSidebarSnapshot: onSidebarSnapshot
        )
    }
    public func makeAgentChatClient() throws -> AgentChatChannelClient {
        let (channel, handler) = try connectedTransport()
        let cache = capabilityCache
        return AgentChatChannelClient(
            parentChannel: channel,
            parentHandler: handler.handler,
            preferV2: { cache.supportsAgentChatV2 != false },
            onV2Outcome: { cache.setAgentChatV2($0) }
        )
    }

    public func makeChromeTabClient() throws -> ChromeTabChannelClient {
        let (channel, handler) = try connectedTransport()
        let cache = capabilityCache
        return ChromeTabChannelClient(
            parentChannel: channel,
            parentHandler: handler.handler,
            preferV3: { cache.supportsChromeTabsV3 != false },
            preferV2: { cache.supportsChromeTabsV2 != false },
            onV3Outcome: { cache.setChromeTabsV3($0) },
            onV2Outcome: { cache.setChromeTabsV2($0) }
        )
    }

    public func makePaneControlClient() throws -> PaneControlChannelClient {
        let (channel, handler) = try connectedTransport()
        return PaneControlChannelClient(parentChannel: channel, parentHandler: handler.handler)
    }
    public func makeWorktreeManagementClient() throws -> WorktreeManagementChannelClient {
        let (channel, handler) = try connectedTransport()
        return WorktreeManagementChannelClient(parentChannel: channel, parentHandler: handler.handler)
    }

    public func makeWorktreeManagementV2Client() throws -> WorktreeManagementV2ChannelClient {
        let (channel, handler) = try connectedTransport()
        return WorktreeManagementV2ChannelClient(parentChannel: channel, parentHandler: handler.handler)
    }

    /// Sends a worktree-management RPC over a persistent, multiplexed compressed
    /// `worktree-management-v2` channel (falling back to a reusable v1 channel
    /// for older hosts) instead of opening a new SSH child channel per RPC.
    /// Only explicitly read-only/idempotent requests retry once after an unexpected
    /// channel close; mutating RPCs surface the close directly so they can never
    /// execute twice.
    public func sendWorktreeManagement(
        _ request: WorktreeManagementRequest
    ) async throws -> WorktreeManagementResponse {
        let response = try await exchangeWorktreeManagement(request)
        return Self.launchResponse(response, for: request)
    }

    static func launchResponse(_ response: WorktreeManagementResponse,
                               for request: WorktreeManagementRequest) -> WorktreeManagementResponse {
        guard case .error("malformed-request", _, _, _) = response else { return response }
        switch request {
        case .addAgent(_, _, .some, _): break
        case .create(_, _, _, _, _, let agent) where agent.model != nil: break
        default: return response
        }
        return .error(code: "unsupported-model",
            message: "The host rejected model selection. Update Graftty on the destination and any relay, then retry.",
            forceAllowed: false, shortStatus: nil)
    }

    private func exchangeWorktreeManagement(_ request: WorktreeManagementRequest) async throws -> WorktreeManagementResponse {
        let canRetryAfterClose = Self.isIdempotentRead(request)
        if supportsWorktreeManagementV2 != false {
            var client: WorktreeManagementV2ChannelClient?
            do {
                let active = try await persistentWorktreeManagementV2()
                client = active
                return try await active.send(request)
            } catch let error where Self.isWorktreeManagementV2Rejection(error) {
                supportsWorktreeManagementV2 = false
            } catch WorktreeManagementChannelClient.ClientError.channelClosed {
                if let failed = client, sharedWorktreeManagementV2 === failed {
                    sharedWorktreeManagementV2 = nil
                }
                guard canRetryAfterClose, state == .connected else {
                    throw WorktreeManagementChannelClient.ClientError.channelClosed
                }
                let replacement = try await persistentWorktreeManagementV2()
                return try await replacement.send(request)
            }
        }
        return try await sendWorktreeManagementV1Persistent(request, canRetryAfterClose: canRetryAfterClose)
    }

    static func isIdempotentRead(_ request: WorktreeManagementRequest) -> Bool {
        switch request {
        case .listRepositories, .hostPresentation, .wakeOnLAN, .tailcatEndpoint,
             .agentModels, .agentCompletions, .worktreeAgentCompletions, .listRemoteMacConnections,
             .projectIcon, .worktreeIcon, .worktreeDetail, .terminalText, .deletionPreview, .hostApproval(.list):
            return true
        case .openResource(_, let resource):
            switch resource {
            case .list, .read, .checkPage, .closePage: return true
            case .port, .keepPort, .authenticate, .openOnHost, .openPage: return false
            }
        default:
            return false
        }
    }

    private func persistentWorktreeManagementV2() async throws -> WorktreeManagementV2ChannelClient {
        if let existing = sharedWorktreeManagementV2, !existing.isClosed { return existing }
        if let opening = sharedWorktreeManagementV2Opening { return try await opening.value }
        let candidate = try makeWorktreeManagementV2Client()
        let task = Task<WorktreeManagementV2ChannelClient, Error> {
            try await candidate.open()
            return candidate
        }
        sharedWorktreeManagementV2Opening = task
        do {
            let opened = try await task.value
            sharedWorktreeManagementV2Opening = nil
            guard state == .connected else {
                opened.close()
                throw ConnectionError.notConnected
            }
            sharedWorktreeManagementV2 = opened
            supportsWorktreeManagementV2 = true
            return opened
        } catch {
            sharedWorktreeManagementV2Opening = nil
            candidate.close()
            throw error
        }
    }

    public func openProjectSetupChannel() async throws -> ProjectSetupSend {
        if supportsWorktreeManagementV2 != false {
            let v2 = try makeWorktreeManagementV2Client()
            do {
                try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    try await v2.open()
                } onCancel: { v2.close() }
                supportsWorktreeManagementV2 = true
                return Self.makeProjectSetupSender(for: v2)
            } catch let error where Self.isWorktreeManagementV2Rejection(error) {
                v2.close()
                supportsWorktreeManagementV2 = false
            } catch {
                v2.close()
                throw error
            }
        }
        let v1 = try makeWorktreeManagementClient()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await v1.open()
        } onCancel: { v1.close() }
        return Self.makeProjectSetupSender(for: v1)
    }

    private static func makeProjectSetupSender(for channel: any WorktreeManagementChannelDriver) -> ProjectSetupSend {
        let lifetime = DirectProjectSetupChannelLifetime(channel)
        return { request in
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                return try await lifetime.channel.send(request)
            } onCancel: { lifetime.channel.close() }
        }
    }

    private func sendWorktreeManagementV1Persistent(
        _ request: WorktreeManagementRequest,
        canRetryAfterClose: Bool
    ) async throws -> WorktreeManagementResponse {
        var used: SerialRPCClient<WorktreeManagementRequest, WorktreeManagementResponse>?
        do {
            let serial = try await persistentWorktreeManagementV1()
            used = serial
            return try await serial.send(request)
        } catch WorktreeManagementChannelClient.ClientError.channelClosed {
            if let failed = used, sharedWorktreeManagementV1 === failed {
                sharedWorktreeManagementV1 = nil
                await failed.close()
            }
            guard canRetryAfterClose, state == .connected else {
                throw WorktreeManagementChannelClient.ClientError.channelClosed
            }
            let serial = try await persistentWorktreeManagementV1()
            return try await serial.send(request)
        }
    }

    private func persistentWorktreeManagementV1() async throws -> SerialRPCClient<WorktreeManagementRequest, WorktreeManagementResponse> {
        if let existing = sharedWorktreeManagementV1 { return existing }
        if let opening = sharedWorktreeManagementV1Opening { return try await opening.value }
        let driver = try makeWorktreeManagementClient()
        let serial = SerialRPCClient<WorktreeManagementRequest, WorktreeManagementResponse>(
            policy: .init(
                closedError: WorktreeManagementChannelClient.ClientError.channelClosed,
                queueLimit: (256, WorktreeManagementChannelClient.ClientError.busy),
                closesOnCallerCancellation: false
            ),
            open: { try await driver.open() },
            send: { req in try await driver.send(req) },
            close: { driver.close() }
        )
        let task = Task<SerialRPCClient<WorktreeManagementRequest, WorktreeManagementResponse>, Error> {
            try await serial.open()
            return serial
        }
        sharedWorktreeManagementV1Opening = task
        do {
            let opened = try await task.value
            sharedWorktreeManagementV1Opening = nil
            guard state == .connected else {
                await opened.close()
                throw ConnectionError.notConnected
            }
            sharedWorktreeManagementV1 = opened
            return opened
        } catch {
            sharedWorktreeManagementV1Opening = nil
            await serial.close()
            throw error
        }
    }

    private static func isWorktreeManagementV2Rejection(_ error: any Error) -> Bool {
        switch error as? WorktreeManagementChannelClient.ClientError {
        case .subsystemRejected: return true
        case .openFailed(let underlying): return isWorktreeManagementV2Rejection(underlying)
        default: return false
        }
    }
    public func makeMCPControlClient(handler: @escaping TeamRPCSession.Handler,
                                     onClose: @escaping @Sendable () async -> Void = {}) throws -> TeamChannelClient {
        let (channel, ssh) = try connectedTransport()
        return TeamChannelClient(parentChannel: channel, parentHandler: ssh.handler,
            subsystemName: SSHChannelTypeNames.mcpControl,
            preferredV2Subsystem: SSHChannelTypeNames.mcpControlV2,
            handler: handler, onClose: onClose)
    }
    public func makeGitControlClient(handler: @escaping TeamRPCSession.Handler,
                                     onClose: @escaping @Sendable () async -> Void = {}) throws -> TeamChannelClient {
        let (channel, ssh) = try connectedTransport()
        return TeamChannelClient(parentChannel: channel, parentHandler: ssh.handler,
            subsystemName: SSHChannelTypeNames.gitControl,
            preferredV2Subsystem: SSHChannelTypeNames.gitControlV2,
            handler: handler, onClose: onClose)
    }
    public func makeTeamClient(handler: @escaping @Sendable (Data) async -> Data,
                               onClose: @escaping @Sendable () async -> Void) throws -> TeamChannelClient {
        let (channel, ssh) = try connectedTransport()
        return TeamChannelClient(parentChannel: channel, parentHandler: ssh.handler,
            preferredV2Subsystem: SSHChannelTypeNames.teamV2,
            handler: handler, onClose: onClose)
    }
    public func openTerminalSession(
        sessionName: String,
        preferPaged: Bool = false,
        initialGrid: DisplayGrid? = nil,
        hello: TerminalAttachHello? = nil,
        visibility: TerminalVisibility? = nil,
        resume: TerminalResumeCursor? = nil,
        passThroughBinaryPaging: Bool = false,
        adaptiveOutputWindow: Bool = false,
        deferOutputConsumption: Bool = false
    ) async throws -> TerminalSessionClient {
        let (channel, handler) = try connectedTransport()
        func makeClient(passThrough: Bool = false) -> TerminalSessionClient {
            TerminalSessionClient(
                parentChannel: channel,
                parentHandler: handler.handler,
                sessionName: sessionName,
                adaptiveOutputWindow: adaptiveOutputWindow,
                deferOutputConsumption: deferOutputConsumption,
                passThroughBinaryPaging: passThrough
            )
        }
        if preferPaged {
            if supportsTerminalPagedV3 != false {
                let pagedV3 = makeClient(passThrough: passThroughBinaryPaging)
                do {
                    try await pagedV3.connect(
                        paged: true,
                        compressedOutput: true,
                        singleRTT: true,
                        initialGrid: initialGrid,
                        hello: hello,
                        visibility: visibility,
                        resume: resume
                    )
                    supportsTerminalPagedV3 = true
                    supportsTerminalPagedV2 = true
                    return pagedV3
                } catch TerminalSessionClient.ClientError.pagingUnsupported {
                    pagedV3.close()
                    supportsTerminalPagedV3 = false
                } catch {
                    pagedV3.close()
                    throw error
                }
            }
            if supportsTerminalPagedV2 != false {
                let pagedV2 = makeClient(passThrough: passThroughBinaryPaging)
                do {
                    try await pagedV2.connect(paged: true, compressedOutput: true, initialGrid: initialGrid)
                    supportsTerminalPagedV2 = true
                    if let visibility, visibility != .visible {
                        await pagedV2.sendVisibility(visibility)
                    }
                    return pagedV2
                } catch TerminalSessionClient.ClientError.pagingUnsupported {
                    pagedV2.close()
                    supportsTerminalPagedV2 = false
                } catch {
                    pagedV2.close()
                    throw error
                }
            }
            let paged = makeClient(passThrough: passThroughBinaryPaging)
            do {
                try await paged.connect(paged: true, compressedOutput: false, initialGrid: initialGrid)
                if let visibility, visibility != .visible {
                    await paged.sendVisibility(visibility)
                }
                return paged
            }
            catch TerminalSessionClient.ClientError.pagingUnsupported { paged.close() }
            catch { paged.close(); throw error }
        }
        let client = makeClient()
        do {
            try await client.connect(initialGrid: initialGrid)
            if let visibility, visibility != .visible {
                await client.sendVisibility(visibility)
            }
            return client
        }
        catch { client.close(); throw error }
    }

    /// Opens a host-side TCP destination after the host checks the peer's tunnel capability.
    public func openTCPChannel(host: String, port: Int,
        initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>
    ) async throws -> Channel {
        guard !host.isEmpty, (1...65535).contains(port) else { throw ConnectionError.invalidEndpoint }
        let (parent, handler) = try connectedTransport()
        return try await openChildChannel(parentChannel: parent, parentHandler: handler.handler,
            channelType: .directTCPIP(.init(targetHost: host, targetPort: port,
                originatorAddress: try SocketAddress(ipAddress: "127.0.0.1", port: 0))), closeParentOnTimeout: false
        ) { child, _ in initializer(child) }
    }

    #if canImport(Network)
    public func openBrowserTunnel(_ socket: NWConnection, host: String, port: Int,
                                  handshakeReply: Data = BrowserProxy.socksSuccessReply) async throws {
        _ = try await socketTransport()
            .bridge(socket, host: host, port: port, handshakeReply: handshakeReply)
    }

    public func forwardLocalPort(host: String, port: Int) async throws -> LocalPortForward {
        try await LocalPortForward.start(transport: socketTransport(), host: host, port: port)
    }

    private func socketTransport() throws -> SSHSocketTransport {
        let (parent, handler) = try connectedTransport()
        return SSHSocketTransport(parent: parent, handler: handler.handler) { [weak self] host, port in
            guard let self, let port = UInt16(exactly: port),
                  let response = try? await self.sendWorktreeManagement(PageAccess.request(host: host, port: port)) else { return false }
            switch PageAccess(response) {
            case .restored: return true
            case .ended(let ended): throw ended
            case .unchanged: return false
            }
        }
    }

    /// Connects one socket of a page to a port of its worktree. Throws `PageRefusal` if the host refuses.
    public func openPageTunnel(_ socket: NWConnection, access: WorktreePageAccess, host: String, port: Int,
                               handshakeReply: Data = BrowserProxy.socksSuccessReply) async throws {
        let (parent, handler) = try connectedTransport()
        let transport = SSHSocketTransport(parent: parent, handler: handler.handler) { [weak self] _, port in
            guard let self, let port = UInt16(exactly: port),
                  let response = try? await self.sendWorktreeManagement(.openResource(
                      worktreeID: "", request: .checkPage(access: access.id, port: port, host: host))) else { return false }
            if let refusal = PageRefusal(response) { throw refusal }
            return response == .ok
        }
        _ = try await transport.bridge(socket, host: access.target(host: host), port: port, handshakeReply: handshakeReply)
    }
    #endif

    /// Asks for access to every port of the page's worktree. `nil` if the host can't give it, as an older host can't.
    /// The page then needs its one port approved.
    public func openPage(_ url: URL, in worktreeID: String, reusing access: WorktreePageAccess? = nil) async throws -> WorktreePageAccess? {
        guard !worktreeID.hasPrefix("relay-worktree-"), let server = BrowserDestination(url: url), server.isLoopback else { return nil }
        let response = try await sendWorktreeManagement(.openResource(worktreeID: worktreeID,
            request: .openPage(server.port, host: server.canonicalHost, reusing: access?.id)))
        if let refusal = PageRefusal(response) { throw refusal }
        switch response {
        case .openResource(.pageAccess(let access)): return access
        case .error("malformed-request", _, _, _), .error("unsupported", _, _, _): return nil
        case .error(_, let message, _, _): throw WorktreePortClient.Failure(message: message)
        default: return nil
        }
    }

    public func closePage(_ access: WorktreePageAccess) async {
        _ = try? await sendWorktreeManagement(.openResource(worktreeID: "", request: .closePage(access: access.id)))
    }

    public func close() async { setState(.closed); await disposeTransport() }
    private func transportClosed() async {
        // Negotiation owns failure reporting until it has returned successfully.
        guard state == .connected else { return }
        setState(.closed)
        await disposeTransport()
    }
    private func disposeTransport() async {
        sharedWorktreeManagementV2Opening?.cancel()
        sharedWorktreeManagementV2Opening = nil
        sharedWorktreeManagementV2?.close()
        sharedWorktreeManagementV2 = nil
        sharedWorktreeManagementV1Opening?.cancel()
        sharedWorktreeManagementV1Opening = nil
        let v1 = sharedWorktreeManagementV1
        sharedWorktreeManagementV1 = nil
        await v1?.close()
        let channel = channel; self.channel = nil; handlerBox = nil
        // An SSH child close can wait indefinitely for the intermediary's ACK.
        if nestedStream { channel?.close(promise: nil) }
        else { try? await channel?.close().get() }
        let handlers = closeHandlers; closeHandlers = []
        for handler in handlers { await handler() }
    }

    /// Runs when this connection closes, after its SSH transport.
    public func onClose(_ handler: @escaping @Sendable () async -> Void) { closeHandlers.append(handler) }
    /// The event loop serving the SSH transport, once TCP is connected.
    var transportEventLoopForTesting: (any EventLoop)? { channel?.eventLoop }
    func connectedTransport() throws -> (Channel, DirectSSHHandlerBox) {
        guard state == .connected, let channel, channel.isActive, let handlerBox else { throw ConnectionError.notConnected }
        return (channel, handlerBox)
    }
    private func setState(_ next: State) {
        guard !state.isTerminal, state != next else { return }
        state = next; onStateChange?(next)
    }
    public enum ConnectionError: Error, Equatable, Sendable { case notIdle, invalidEndpoint, notConnected, timedOut, authenticationRejected }
}

private final class DirectProjectSetupChannelLifetime: Sendable {
    let channel: any WorktreeManagementChannelDriver
    init(_ channel: any WorktreeManagementChannelDriver) { self.channel = channel }
    deinit { channel.close() }
}

/// Thread-safe per-connection negotiated capability tier cache shared across
/// `panesState`, `agentChatV2`, and `chromeTabs` child channels so renewals and
/// repeated opens skip subsystems already rejected by this host.
private final class ChannelCapabilityCache: @unchecked Sendable {
    private let lock = NIOLock()
    private var _supportsPanesStateV3: Bool?
    private var _supportsPanesStateV2Compressed: Bool?
    private var _supportsPanesStateV2: Bool?
    private var _supportsAgentChatV2: Bool?
    private var _supportsChromeTabsV3: Bool?
    private var _supportsChromeTabsV2: Bool?

    var supportsPanesStateV3: Bool? { lock.withLock { _supportsPanesStateV3 } }
    var supportsPanesStateV2Compressed: Bool? { lock.withLock { _supportsPanesStateV2Compressed } }
    var supportsPanesStateV2: Bool? { lock.withLock { _supportsPanesStateV2 } }
    var supportsAgentChatV2: Bool? { lock.withLock { _supportsAgentChatV2 } }
    var supportsChromeTabsV3: Bool? { lock.withLock { _supportsChromeTabsV3 } }
    var supportsChromeTabsV2: Bool? { lock.withLock { _supportsChromeTabsV2 } }

    func setPanesStateV3(_ value: Bool) { lock.withLock { _supportsPanesStateV3 = value } }
    func setPanesStateV2Compressed(_ value: Bool) { lock.withLock { _supportsPanesStateV2Compressed = value } }
    func setPanesStateV2(_ value: Bool) { lock.withLock { _supportsPanesStateV2 = value } }
    func setAgentChatV2(_ value: Bool) { lock.withLock { _supportsAgentChatV2 = value } }
    func setChromeTabsV3(_ value: Bool) { lock.withLock { _supportsChromeTabsV3 = value } }
    func setChromeTabsV2(_ value: Bool) { lock.withLock { _supportsChromeTabsV2 = value } }
}

private final class DirectSSHAuthenticationHandler: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer
    let waiter: SSHReplyWaiter<Void>
    let handlerBox: DirectSSHHandlerBox
    let exchange: NIOLockedValueBox<String?>
    init(waiter: SSHReplyWaiter<Void>, handlerBox: DirectSSHHandlerBox, exchange: NIOLockedValueBox<String?>) {
        self.exchange = exchange
        self.waiter = waiter
        self.handlerBox = handlerBox
    }
    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent { waiter.finish(.success(())) }
        context.fireUserInboundEventTriggered(event)
    }
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        waiter.finish(.failure(error)); context.close(promise: nil)
    }
}
final class DirectSSHHandlerBox: @unchecked Sendable {
    let handler: NIOSSHHandler
    init(_ handler: NIOSSHHandler) { self.handler = handler }
}

private func closeDescriptor(_ descriptor: Int32) {
    #if canImport(Darwin)
    _ = Darwin.close(descriptor)
    #else
    _ = Glibc.close(descriptor)
    #endif
}
