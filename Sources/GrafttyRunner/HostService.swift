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
    private let sshConnections: SSHConnectionRegistry
    private let trustedPeers: TrustedPeerStore
    private let mcpBridge: MCPWorkerBridge
    private var admin: HostAdministrationServer?
    private var peers: [RemoteDeviceID: (label: String, session: TeamRPCSession)] = [:]
    private var signalSources: [DispatchSourceSignal] = []
    private let interruptionSource: (any HostInterruptionSource)?
    private let interruptionPollInterval: Duration
    private var trustMonitor: Task<Void, Never>?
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

    init(configuration: HostConfiguration,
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
        trustedPeers = trusted
        sshConnections = SSHConnectionRegistry(monitoredStore: trusted)
        mcpBridge = MCPWorkerBridge(authorize: { identity in
            guard let peer = try? trusted.get(id: identity.deviceID) else { return false }
            return peer.fingerprint == identity.fingerprint && (peer.kind == .mac || peer.kind == .linux)
                && peer.capabilities.terminalControl == .allowed && peer.capabilities.worktreeManagement == .allowed
        })
        let runtime = runtime
        let launcher = runtime.launcher
        let ownership = SessionDisplayOwnershipStore()
        runtime.displayOwnershipStore = ownership
        let attachment = RemoteAttachmentRegistry()
        let panesFeed = HeadlessPanesStateFeed(localDeviceID: id) { runtime.panesMessage() }
        runtime.onPanesChanged = { [weak panesFeed] in panesFeed?.requestRefresh() }
        let subscribeLegacy: PanesStateChannelHandler.Subscribe = { onChange in
            await panesFeed.subscribe(supportsResourceFrames: false, onChange)
        }
        let subscribeCompressed: PanesStateChannelHandler.Subscribe = { onChange in
            await panesFeed.subscribe(supportsResourceFrames: true, onChange)
        }
        let subscribeV3: PanesStateChannelHandler.V3Subscribe = { hello, onChange in
            await panesFeed.subscribeV3(hello, onChange)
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
            }, validateWarmTarget: { target in
                _ = try await runtime.resolve(target)
            }, panesStateSubscribe: subscribeLegacy, panesStateV2Subscribe: subscribeLegacy,
            panesStateV2CompressedSubscribe: subscribeCompressed,
            panesStateV3Subscribe: subscribeV3,
            paneControlMutator: { await runtime.control($0) }, worktreeManagementMutator: { await runtime.manage($0) },
            projectSetupMutator: { await runtime.handleProjectSetup($0, sessions: $1) },
            authenticatedPlacementMutator: { await runtime.place($0, owner: $1) },
            authenticatedSkillMutator: { await runtime.receiveSkills($0, owner: $1) },
            worktreeListeners: runtime.worktreeListeners,
            displayOwnershipStore: ownership, sshConnectionRegistry: sshConnections)
        let mcpBridge = self.mcpBridge
        runtime.mcpProfiles = MCPProfileService(
            directory: URL(fileURLWithPath: configuration.socketPath).deletingLastPathComponent().appendingPathComponent("mcp"),
            runtime: URL(fileURLWithPath: Self.cliPath).resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent(),
            send: { await mcpBridge.handle($0) })
        socket = SocketServer(socketPath: configuration.socketPath)
        socket.onAsyncRequest = { [weak self] message in
            if case .mcpBridge = message { return .error("Use the MCP socket for this profile.") }
            if case .gitRelay(let parent, let request) = message {
                return await self?.relayGit(request, to: RemoteDeviceID(value: parent)) ?? .error("The host is stopping.")
            }
            return await runtime.handle(message)
        }
        socket.onMessage = { message in
            // Request-style messages are dispatched once by onAsyncRequest.
            if !message.expectsResponse { Task { _ = await runtime.handle(message) } }
        }
        admin = HostAdministrationServer(configuration: configuration) { [weak self] request in
            switch request {
            case .doctor:
                return .doctor(HostToolAvailability(configuration: configuration))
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
            case .registerRepository(let path):
                do { return .repository(try await runtime.registerRepository(path)) }
                catch { return .error(String(describing: error)) }
            }
        }
        runtime.remoteTeamMembers = { [weak self] in
            await self?.teamMembers() ?? []
        }
        runtime.remoteTeamSender = { [weak self] send in
            guard let self, let address = RemoteTeamAddress(rawValue: send.recipient),
                  let session = self.peers[address.deviceID]?.session else {
                return .error("remote team connection is unavailable")
            }
            guard self.runtime.state.worktree(forPath: send.callerWorktree) != nil else {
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
            }, onConnect: { [weak self, trustedPeers] device, session in
                let label = (try? trustedPeers.get(id: device))?.displayName ?? device.value
                await self?.connected(device, label: label, session: session)
            }, onDisconnect: { [weak self] device, id in await self?.disconnected(device, id: id) })
            await ssh.setInviteEnrollment(Self.inviteEnrollment(book: inviteBook, configuration: configuration))
            // The trust CLI updates the same file from a different process.
            trustMonitor = Task { [sshConnections] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    await sshConnections.closeUnauthorizedTransports()
                }
            }
            let port = try await ssh.start(host: configuration.bindAddress, port: configuration.sshPort)
            startTailcat()
            // Publishing this socket makes status.running a readiness signal.
            try admin?.start()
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
            // A runner has no screen, so the invite secret alone enrolls.
            guard (try? request.validate()) != nil, book.redeem(token.secret),
                  (try? trust(request, publicKeyData: key.rawRepresentation, configuration: configuration,
                              kind: token.effectiveDeviceKind, replacingIdentity: false)) != nil,
                  let peer = try? TrustedPeerStore(directory: configuration.identityDirectory).get(id: RemoteDeviceID(value: token.deviceID))
            else { return .refused }
            return .enrolled(peer)
        }
    }

    private func connected(_ device: RemoteDeviceID, label: String, session: TeamRPCSession) {
        guard !Task.isCancelled else { return }
        peers[device] = (label, session)
    }

    private func disconnected(_ device: RemoteDeviceID, id: UUID) {
        if peers[device]?.session.id == id { peers[device] = nil }
    }

    private func relayGit(_ request: GitRelayRequest, to parent: RemoteDeviceID) async -> ResponseMessage {
        guard let session = peers[parent]?.session else {
            return .error("The Mac that launched this worktree is not connected. Commits stay on this host until it reconnects.")
        }
        return await GitRelay.forward(request) { try await session.send($0) }
    }

    private func teamMembers() async -> [TeamListMember] {
        let routes = peers.map { device, peer in
            RemoteTeamRoster.Peer(deviceID: device, connectionID: peer.session.id, label: peer.label) { data in
                try await peer.session.send(data)
            }
        }
        return await RemoteTeamRoster.members(from: routes) { peer in
            peers[peer.deviceID]?.session.id == peer.connectionID
        }
    }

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
        interruptionTask?.cancel()
        await interruptionTask?.value
        interruptionTask = nil
        tailcatTask?.cancel()
        await tailcatTask?.value
        tailcatTask = nil
        trustMonitor?.cancel()
        await trustMonitor?.value
        trustMonitor = nil
        await ssh.close()
        admin?.stop(); socket.stop()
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
