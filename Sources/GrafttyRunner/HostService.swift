#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import GrafttyHostAgent
import GrafttyKit
import GrafttyProtocol
import GrafttyTailcat
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@MainActor
final class HostService {
    let configuration: HostConfiguration
    private let lease: HostProcessLease
    private let runtime: HeadlessHostRuntime
    private let socket: SocketServer
    private let ssh: DirectSSHHostServer
    private let mcpBridge: MCPWorkerBridge
    private var admin: HostAdministrationServer?
    private var http: LANRemoteAccessServer?
    private let pairing: HostPairingServer
    private var peers: [RemoteDeviceID: TeamRPCSession] = [:]
    private var signalSources: [DispatchSourceSignal] = []
    private var pairingTicker: Task<Void, Never>?
    private let interruptionSource: (any HostInterruptionSource)?
    private let interruptionPollInterval: Duration
    private var interruptionTask: Task<Void, Never>?
    private var interruptionObservedAt: Date?
    private var interruptionError: String?
    private var tailcatTask: Task<Void, Never>?
    /// The Tailcat endpoint while the listener is up. A secret: never log it.
    private(set) var tailcatEndpoint: TailcatEndpoint?
    private let inviteBook: RunnerInviteBook
    private let environment: [String: String]
    private let printInvite: @Sendable (String) -> Void
    private var printedFirstStartInvite = false

    nonisolated static var cliPath: String { HostSetup.cliPath }

    nonisolated static func identity(configuration: HostConfiguration) throws -> LinuxHostIdentity {
        try HostSetup.identity(configuration: configuration)
    }

    /// `replacingIdentity` is false for an invite, which may only add a device:
    /// it never replaces the key of a device already trusted under that ID.
    nonisolated static func trust(_ request: LinuxHostTrustRequest, publicKeyData: Data, configuration: HostConfiguration,
                                  kind: RemoteDeviceKind = .mac,
                                  replacingIdentity: Bool = true) throws {
        try request.validate()
        let key = try RemoteIdentityPublicKey(rawRepresentation: publicKeyData)
        let store = TrustedPeerStore(directory: configuration.identityDirectory)
        let id = RemoteDeviceID(value: request.deviceID)
        let existing = try store.get(id: id)
        var capabilities = existing?.capabilities ?? .defaultsAfterPairing
        // Enrollment grants localhost access; preserve explicit denials and unrelated permissions on an existing peer.
        if capabilities.portTunnel == .askEachTime { capabilities.portTunnel = .allowedLoopback }
        let peer = TrustedPeer(id: id, kind: kind, publicKey: key,
            displayName: request.displayName, capabilities: capabilities,
            pairedAt: existing?.pairedAt ?? Date(), lastSeenAt: existing?.lastSeenAt)
        if replacingIdentity { try store.upsertAfterPairing(peer) } else { try store.enrollWithoutReplacingIdentity(peer) }
    }

    init(configuration: HostConfiguration, enablePairing: Bool,
         interruptionSource: (any HostInterruptionSource)? = nil, interruptionPollInterval: Duration = .seconds(5),
         inviteBook: RunnerInviteBook = RunnerInviteBook(),
         environment: [String: String] = ProcessInfo.processInfo.environment,
         printInvite: @escaping @Sendable (String) -> Void = { line in print(line); fflush(stdout) }) throws {
        self.configuration = configuration
        self.inviteBook = inviteBook
        self.environment = environment
        self.printInvite = printInvite
        guard interruptionPollInterval > .zero else { throw HostRuntimeError.invalid("Interruption interval must be positive") }
        self.interruptionPollInterval = interruptionPollInterval
        if let interruptionSource { self.interruptionSource = interruptionSource }
        else {
            switch configuration.computeProvider {
            case nil: self.interruptionSource = nil
            case "aws": self.interruptionSource = AWSInterruptionSource()
            default: throw HostRuntimeError.invalid("Unsupported host interruption provider")
            }
        }
        lease = try HostProcessLease(configuration: configuration)
        try configuration.save()
        ZmxLauncher.sanitizeProcessEnvironment()
        _ = try AgentHookInstaller(rootDirectory: configuration.hooksDirectory, grafttyCLIPath: Self.cliPath).install()
        runtime = try HeadlessHostRuntime(configuration: configuration)
        let identity = try Self.identity(configuration: configuration)
        let id = RemoteDeviceID(value: identity.deviceID)
        runtime.origin = WorktreeOrigin(deviceID: id, deviceLabel: identity.displayName, relayDepth: 0)
        let identityStore = HostIdentityStore(directory: configuration.identityDirectory)
        let trusted = TrustedPeerStore(directory: configuration.identityDirectory)
        mcpBridge = MCPWorkerBridge(authorize: { identity in
            guard let peer = try? trusted.get(id: identity.deviceID) else { return false }
            return peer.fingerprint == identity.fingerprint && (peer.kind == .mac || peer.kind == .linux)
                && peer.capabilities.terminalControl == .allowed && peer.capabilities.worktreeManagement == .allowed
        })
        guard let kind = RemoteDeviceKind(rawValue: "linux") else { throw HostRuntimeError.invalid("Linux host identity is not supported by this protocol build") }
        let base = URL(string: "http://127.0.0.1:\(configuration.httpPort)")!
        pairing = HostPairingServer(session: HostPairingSession(identityStore: identityStore, peerStore: trusted,
            hostDeviceID: id, hostKind: kind, hostDisplayName: identity.displayName,
            pairingURLProvider: { base.appendingPathComponent("v2/pairing") }))
        let runtime = runtime
        let launcher = runtime.launcher
        let ownership = SessionDisplayOwnershipStore()
        runtime.displayOwnershipStore = ownership
        let attachment = RemoteAttachmentRegistry()
        let subscribe: PanesStateChannelHandler.Subscribe = { onChange in
            let initial = await runtime.panesMessage()
            await onChange(PanesStatePublication(initial))
            let task = Task {
                var last = initial
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }
                    let next = await runtime.panesMessage()
                    if next != last { last = next; await onChange(PanesStatePublication(next)) }
                }
            }
            return .init { task.cancel() }
        }
        ssh = DirectSSHHostServer(hostKey: try identityStore.loadOrGenerateAndPersist(), trustedPeerStore: trusted,
            streamFactory: { target, initialGrid in
                let config = try await runtime.sessionConfiguration(target)
                let engine = ZmxAttachEngine(config: .init(zmxExecutable: launcher.executable, zmxDir: launcher.zmxDir,
                    sessionName: target, workingDirectory: config.workingDirectory, spawnConfiguration: config,
                    initialWindowSize: initialGrid.map { .init(cols: $0.cols, rows: $0.rows) }))
                engine.attachmentRegistry = attachment
                try await Task.detached { try engine.start() }.value
                return engine
            }, pagedFactory: { target, _ in
                let config = try await runtime.sessionConfiguration(target)
                let engine = PagedZmxAttachEngine(config: .init(zmxExecutable: launcher.executable, zmxDir: launcher.zmxDir,
                    sessionName: target, workingDirectory: config.workingDirectory, spawnConfiguration: config))
                engine.attachmentRegistry = attachment
                try await engine.start()
                return engine
            }, panesStateSubscribe: subscribe, panesStateV2Subscribe: subscribe,
            paneControlMutator: { await runtime.control($0) }, worktreeManagementMutator: { await runtime.manage($0) },
            authenticatedPlacementMutator: { await runtime.place($0, owner: $1) },
            authenticatedSkillMutator: { await runtime.receiveSkills($0, owner: $1) },
            displayOwnershipStore: ownership)
        let mcpBridge = self.mcpBridge
        runtime.mcpProfiles = MCPProfileService(
            directory: URL(fileURLWithPath: configuration.socketPath).deletingLastPathComponent().appendingPathComponent("mcp"),
            runtime: URL(fileURLWithPath: Self.cliPath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent(),
            send: { await mcpBridge.handle($0) })
        socket = SocketServer(socketPath: configuration.socketPath)
        socket.onAsyncRequest = { message in
            if case .mcpBridge(let request) = message { return .mcpProxy(await mcpBridge.handle(request)) }
            return await runtime.handle(message)
        }
        socket.onMessage = { message in
            // Request-style messages are dispatched once by onAsyncRequest.
            if !message.expectsResponse { Task { _ = await runtime.handle(message) } }
        }
        let pairing = pairing
        admin = HostAdministrationServer(configuration: configuration) { [weak self] request in
            switch request {
            case .status:
                let service = self
                return await MainActor.run { .status(HostStatus(running: true, configuration: configuration,
                    repositoryCount: runtime.state.repos.count, paneCount: runtime.sessions().count, drain: runtime.drain,
                    interruptionObservedAt: service?.interruptionObservedAt, interruptionError: service?.interruptionError,
                    tailcat: service?.tailcatEndpoint != nil)) }
            case .tailcatEndpoint:
                let service = self
                return await MainActor.run { .tailcatEndpoint(service?.tailcatEndpoint) }
            case .createInvite:
                let service = self
                return await MainActor.run {
                    service?.makeInvite().map(HostAdminResponse.invite)
                        ?? .error("The runner is not listening on Tailcat yet. Try again in a moment.")
                }
            case .pairingStatus:
                if case .pendingConfirmation(_, _, _, let name, _, let code, _) = await pairing.currentState() {
                    return .pairing(displayName: name, code: code.display)
                }
                return .error("no client is awaiting confirmation")
            case .confirmPairing(let code):
                guard case .pendingConfirmation(_, _, _, _, _, let expected, _) = await pairing.currentState(),
                      code.replacingOccurrences(of: " ", with: "") == expected.digits else {
                    return .error("verification code does not match the pending client")
                }
                do { _ = try await pairing.confirm(); return .ok }
                catch { return .error(String(describing: error)) }
            case .cancelPairing: await pairing.cancel(); return .ok
            case .registerRepository(let path):
                do { return .repository(try await runtime.registerRepository(path)) }
                catch { return .error(String(describing: error)) }
            }
        }
        runtime.remoteTeamSender = { [weak self] send in
            guard let self, let address = RemoteTeamAddress(rawValue: send.recipient),
                  let session = self.peers[address.deviceID] else {
                return .error("remote team connection is unavailable")
            }
            guard runtime.state.worktree(forPath: send.callerWorktree) != nil else {
                return .error("caller is not registered")
            }
            do {
                let request = RemoteTeamRequest.send(senderWorktree: send.callerWorktree,
                    senderAgentID: send.callerAgentID, recipientWorktree: address.worktreePath,
                    recipientSuffix: address.suffix, text: send.text, priority: send.priority)
                let bytes = try await session.send(JSONEncoder().encode(request))
                let response = try JSONDecoder().decode(RemoteTeamResponse.self, from: bytes)
                if case .error(let error) = response { return .error(error) }
                return .ok
            } catch { return .error(String(describing: error)) }
        }
        if enablePairing {
            let pairing = pairing
            let routes = LANRemoteAccessRouteHandler(lanBaseURLProvider: { base },
                rateLimit: .init(maxRequests: 30, window: 60),
                beginPairing: { validFor, url in
                    let current = await pairing.currentState()
                    if case .pendingConfirmation = current { return .failure(.init(code: .pairingBusy, error: "client confirmation pending")) }
                    do { return .success(try await pairing.start(validFor: validFor, pairingURL: url)) }
                    catch { return .failure(.init(code: .internalError, error: String(describing: error))) }
                }, handleIntroduce: { await pairing.handleIntroduce($0) },
                handleAwaitOutcome: { await pairing.handleAwaitOutcome($0) },
                handleCancelPairing: { await pairing.handleCancel($0) },
                handleSignalingChallenge: { _ in .failure(.init(code: .unsupportedVersion, error: "Use the direct SSH listener")) },
                handleSignalingOffer: { _ in .unavailable("Use the direct SSH listener") })
            http = LANRemoteAccessServer(config: .init(port: configuration.httpPort, bindHost: configuration.bindAddress), routeHandler: routes)
        }
    }

    func run() async throws {
        _ = try await start()
        await waitForTermination()
        await stop()
    }

    @discardableResult
    func start() async throws -> Int {
        do {
            try await runtime.restore()
            // Check before advertising readiness, then keep observing without
            // depending on any agent process or incoming parent connection.
            await pollInterruption()
            if interruptionSource != nil {
                interruptionTask = Task { [weak self, interruptionPollInterval] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: interruptionPollInterval) } catch { return }
                        guard let self else { return }
                        await self.pollInterruption()
                    }
                }
            }
            runtime.startTeamDelivery()
            runtime.startMaintenance()
            try socket.start()
            try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: configuration.socketPath)
            await runtime.resumeHostStoppedConversations()
            let mcpBridge = self.mcpBridge
            await ssh.setMCPControl(.init(handler: { _, bytes in
                if bytes == MCPProxyControl.ready { return bytes }
                // The worker forwards only local requests to its parent.
                return (try? JSONEncoder().encode(MCPProxyResponse.error(.unauthorized))) ?? Data()
            }, onConnect: { identity, session in
                await mcpBridge.connected(identity, session: session)
            }, onDisconnect: { _, sessionID in
                await mcpBridge.disconnected(sessionID)
            }))
            await ssh.setTeamMessaging(handler: { [runtime] device, bytes in
                guard let request = try? JSONDecoder().decode(RemoteTeamRequest.self, from: bytes) else { return Data() }
                let response = await runtime.remoteTeam(request, deviceID: device)
                return (try? JSONEncoder().encode(response)) ?? Data()
            }, onConnect: { [weak self] device, session in await self?.connected(device, session: session) },
                onDisconnect: { [weak self] device, id in await self?.disconnected(device, id: id) })
            await ssh.setInviteEnrollment(Self.inviteEnrollment(book: inviteBook, configuration: configuration))
            let port = try await ssh.start(host: configuration.bindAddress, port: configuration.sshPort)
            startTailcat()
            try http?.start()
            // Publishing this socket makes status.running a readiness signal.
            try admin?.start()
            pairingTicker = Task { [pairing] in
                while !Task.isCancelled { try? await Task.sleep(for: .seconds(1)); await pairing.tick() }
            }
            return port
        } catch { await stop(); throw error }
    }

    /// Tailcat is the runner's network path. A failure is retried with backoff
    /// and never stops the service; logs carry no address or upstream detail.
    private func startTailcat() {
        let store = TailcatListenerStateFile(url: configuration.identityDirectory.appendingPathComponent("tailcat-listener.json"))
        let ssh = ssh
        let listener = TailcatSSHListener(store: store, port: UInt16(DirectSSHHostServer.defaultPort)) { file in
            let closed = try await ssh.accept(input: file, output: file)
            return { _ = try? await closed.get() }
        }
        runtime.tailcatEndpointProvider = { [weak self] in self?.tailcatEndpoint }
        tailcatTask = Task { [weak self] in
            var delay = Duration.seconds(2)
            while !Task.isCancelled {
                do {
                    try await listener.run { endpoint in
                        await MainActor.run {
                            self?.tailcatEndpoint = endpoint
                            self?.printFirstStartInvite()
                        }
                    }
                } catch {}
                // A listener that came up and later failed starts over at the shortest delay.
                if await MainActor.run(body: { self?.tailcatEndpoint != nil }) { delay = .seconds(2) }
                await MainActor.run { self?.tailcatEndpoint = nil }
                guard !Task.isCancelled else { return }
                FileHandle.standardError.write(Data("Graftty could not listen on Tailcat; retrying. Check outbound network access and that CA certificates are installed.\n".utf8))
                do { try await Task.sleep(for: delay) } catch { return }
                delay = min(delay * 2, .seconds(60))
            }
        }
    }

    /// A one-time invite for this runner, or nil until Tailcat is listening.
    func makeInvite() -> RunnerInvite? {
        guard let tailcatEndpoint, let identity = try? Self.identity(configuration: configuration) else { return nil }
        let issued = inviteBook.issue()
        return RunnerInvite(identity: identity, endpoint: tailcatEndpoint, secret: issued.secret, expiresAt: issued.expiresAt)
    }

    /// For platforms that show logs but offer no exec: one invite at the first
    /// start with nobody paired, and only when asked for.
    private func printFirstStartInvite() {
        guard !printedFirstStartInvite, environment["GRAFTTY_PRINT_INVITE"] == "1",
              (try? TrustedPeerStore(directory: configuration.identityDirectory).list().isEmpty) == true,
              let invite = makeInvite() else { return }
        printedFirstStartInvite = true
        printInvite(invite.encoded())
    }

    /// Trusts a key that redeems an unexpired invite secret, once. An invite
    /// adds a Mac; it never takes over a device ID already trusted with another key.
    nonisolated static func inviteEnrollment(book: RunnerInviteBook, configuration: HostConfiguration) -> InviteEnrollment {
        { token, key in
            let request = LinuxHostTrustRequest(deviceID: token.deviceID, displayName: token.displayName,
                                                publicKey: key.rawRepresentation.base64EncodedString())
            guard (try? request.validate()) != nil, book.redeem(token.secret),
                  (try? trust(request, publicKeyData: key.rawRepresentation, configuration: configuration,
                              kind: token.effectiveDeviceKind, replacingIdentity: false)) != nil else { return nil }
            return try? TrustedPeerStore(directory: configuration.identityDirectory).get(id: RemoteDeviceID(value: token.deviceID))
        }
    }

    private func connected(_ device: RemoteDeviceID, session: TeamRPCSession) { peers[device] = session }
    private func disconnected(_ device: RemoteDeviceID, id: UUID) { if peers[device]?.id == id { peers[device] = nil } }

    private func pollInterruption() async {
        guard let interruptionSource else { return }
        do {
            let notice = try await interruptionSource.poll()
            try Task.checkCancellation()
            interruptionObservedAt = Date()
            interruptionError = nil
            if let notice {
                try runtime.beginDrain(notice)
            }
        } catch {
            if !Task.isCancelled {
                interruptionError = "Could not observe or persist provider interruption state; retrying."
                // No metadata tokens or provider response bodies enter logs.
                FileHandle.standardError.write(Data("Graftty could not observe or persist provider interruption state; retrying.\n".utf8))
            }
        }
    }

    func stop() async {
        for source in signalSources { source.cancel() }
        signalSources.removeAll()
        pairingTicker?.cancel(); pairingTicker = nil
        interruptionTask?.cancel()
        await interruptionTask?.value
        interruptionTask = nil
        await pairing.cancel()
        tailcatTask?.cancel()
        await tailcatTask?.value
        tailcatTask = nil
        await ssh.close()
        http?.stop(); admin?.stop(); socket.stop()
        try? await runtime.shutdown()
        withExtendedLifetime(lease) {}
    }

    private func waitForTermination() async {
        await withCheckedContinuation { continuation in
            signal(SIGINT, SIG_IGN); signal(SIGTERM, SIG_IGN)
            var resumed = false
            for number in [SIGINT, SIGTERM] {
                let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
                source.setEventHandler {
                    guard !resumed else { return }
                    resumed = true; continuation.resume()
                }
                signalSources.append(source); source.resume()
            }
        }
    }
}
