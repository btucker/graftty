#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation
import GrafttyKit
import GrafttyProtocol
import GrafttyTunnel
import NIOConcurrencyHelpers
import NIOCore
import NIOSSH

/// Callbacks shared by SSH sessions on WebRTC and TCP.
struct SSHHostSessionConfiguration: Sendable {
    var acceptsParkedSessions = NIOLockedValueBox(true)
    let streamFactory: @Sendable (String, DisplayGrid?) async throws -> TerminalByteStream
    let pagedFactory: PagedTerminalStreamFactory?
    var validateWarmTarget: WarmSessionTargetValidator? = nil
    let panesStateSubscribe: PanesStateChannelHandler.Subscribe
    let panesStateV2Subscribe: PanesStateChannelHandler.Subscribe
    let panesStateV2CompressedSubscribe: PanesStateChannelHandler.Subscribe
    var panesStateV3Subscribe: PanesStateChannelHandler.V3Subscribe? = nil
    let paneControlMutator: PaneControlChannelHandler.Mutator
    let worktreeManagementMutator: WorktreeManagementChannelHandler.Mutator
    var projectSetupMutator: ProjectSetupMutator? = nil
    var authenticatedPlacementMutator: AuthenticatedPlacementMutator? = nil
    var authenticatedSkillMutator: AuthenticatedSkillMutator? = nil
    var mcpControl: AuthenticatedMCPControl? = nil
    var gitControl: AuthenticatedGitControl? = nil
    var chromeTabMutator: ChromeTabChannelHandler.Mutator? = nil
    var chromeTabOnDisconnect: ChromeTabChannelHandler.OnDisconnect = { _ in }
    var chromeTabRegisterFrameSink: ChromeTabChannelHandler.RegisterFrameSink? = nil
    var agentChatOpener: AgentChatChannelHandler.Opener? = nil
    var agentLinkRows: AgentLinkRows? = nil
    var agentLinkRelay: AgentLinkRelay? = nil
    var worktreeListeners: WorktreeListeners? = nil
    var pageAccesses = WorktreePageAccessStore.shared
    var inviteEnrollment: InviteEnrollment? = nil
    let ownershipStore: SessionDisplayOwnershipStore
    let ownershipBroadcaster: DisplayOwnershipBroadcaster
    var teamHandler: TeamChannelHandler.Handler?
    var teamOnConnect: TeamChannelHandler.OnConnect
    var teamOnDisconnect: TeamChannelHandler.OnDisconnect
    var onTerminalActivity: (@Sendable (TerminalSessionActivity) -> Void)? = nil

    func makeHandler(
        channel: Channel,
        hostKey: Curve25519.Signing.PrivateKey,
        trustedPeerStore: TrustedPeerStore,
        expectedDeviceID: RemoteDeviceID? = nil,
        scope: AgentLinkScope? = nil,
        connections: DirectSSHConnections? = nil,
        activeRemotePeers: ActiveRemotePeerRegistry,
        peerBox: AuthenticatedPeerBox,
        closeTransport: @escaping @Sendable () async -> Void,
        admitAuthenticated: (@Sendable () -> Bool)? = nil,
        onEnrollmentPending: InviteEnrollmentPending? = nil,
        onAuthenticatedPeer: @escaping @Sendable (TrustedPeer) -> Void
    ) -> NIOSSHHandler {
        let currentPeer: @Sendable () -> TrustedPeer? = {
            guard let peer = peerBox.peer,
                  SSHUserAuthDelegate.hasCurrentAuthorization(peer, in: trustedPeerStore) else { return nil }
            return peer
        }
        let managementAllowed: @Sendable () -> Bool = { currentPeer()?.capabilities.worktreeManagement == .allowed }
        return SSHServerSetup.makeHandler(
            hostKey: hostKey,
            trustedPeerStore: trustedPeerStore,
            expectedDeviceID: expectedDeviceID,
            allowReplicationOnly: scope == nil && gitControl != nil,
            activePeerRegistry: activeRemotePeers,
            admitAuthenticated: admitAuthenticated,
            closeActiveTransport: closeTransport,
            onActivePeerRegistered: { entryID in
                channel.closeFuture.whenComplete { _ in
                    activeRemotePeers.unregister(entryID: entryID)
                }
            },
            allocator: channel.allocator,
            onAuthenticatedPeer: { peer in
                peerBox.peer = peer
                onAuthenticatedPeer(peer)
            },
            enroll: scope == nil ? inviteEnrollment : nil,
            onEnrollmentPending: onEnrollmentPending,
            inboundChildChannelInitializer: { child, type in
                if case .directTCPIP(let destination) = type,
                   let page = WorktreePageAccess.parse(target: destination.targetHost) {
                    guard scope == nil, managementAllowed() else {
                        return child.eventLoop.makeFailedFuture(SSHHostSessionError.unsupportedChannelType)
                    }
                    return connectPage(page.access, host: page.host, port: destination.targetPort, child: child, currentPeer: currentPeer)
                }
                if case .directTCPIP(let destination) = type {
                    guard let peer = peerBox.peer,
                          peerBox.browserTunnelAllowed(host: destination.targetHost, port: destination.targetPort),
                          SSHUserAuthDelegate.hasCurrentAuthorization(peer, in: trustedPeerStore) else {
                        return child.eventLoop.makeFailedFuture(SSHHostSessionError.unsupportedChannelType)
                    }
                    let host = destination.targetHost
                    let port = destination.targetPort
                    return child.eventLoop.makeFutureWithTask {
                        if let scope {
                            guard await scope.permits(host: host, port: port, peer: peer, mutator: worktreeManagementMutator),
                                  managementAllowed() else { throw SSHHostSessionError.unsupportedChannelType }
                        }
                        guard await peerBox.admitsConnection(host: host, port: port, using: worktreeManagementMutator),
                              SSHUserAuthDelegate.hasCurrentAuthorization(peer, in: trustedPeerStore) else {
                            throw SSHHostSessionError.unsupportedChannelType
                        }
                        return BrowserTunnelApprovalStore.shared.listeningHost(deviceID: peer.id, host: host, port: port) ?? host
                    }.flatMap { SSHTCPBridge.connect(host: $0, port: port, channel: child) }
                }
                guard case .session = type, let peer = peerBox.peer,
                      SSHUserAuthDelegate.hasCurrentAuthorization(peer, in: trustedPeerStore, allowReplicationOnly: gitControl != nil) else {
                    return child.eventLoop.makeFailedFuture(SSHHostSessionError.unsupportedChannelType)
                }
                return child.eventLoop.makeCompletedFuture {
                    let files = HostFileSessions()
                    let projectSessions = ProjectSetupSessions(peer: peerBox.peer.map { .init(deviceID: $0.id, fingerprint: $0.fingerprint) }, signingKey: hostKey)
                    let dispatcher = SubsystemDispatcher(
                        streamFactory: streamFactory,
                        pagedFactory: pagedFactory,
                        validateWarmTarget: validateWarmTarget,
                        panesStateSubscribe: panesStateSubscribe,
                        panesStateV2Subscribe: panesStateV2Subscribe,
                        panesStateV2CompressedSubscribe: panesStateV2CompressedSubscribe,
                        panesStateV3Subscribe: panesStateV3Subscribe,
                        paneControlMutator: { request in
                            guard currentPeer() != nil else { return .error(code: "forbidden", message: "Terminal control permission changed.") }
                            return await paneControlMutator(request)
                        },
                        worktreeManagementMutator: { request in
                            if let scope {
                                guard let peer = currentPeer(), peer.capabilities.worktreeManagement == .allowed else {
                                    return .error(code: "forbidden", message: AgentLink.Failure.unavailable.message, forceAllowed: false, shortStatus: nil)
                                }
                                return await scope.manage(request, peer: peer, box: peerBox, store: trustedPeerStore,
                                                          mutator: worktreeManagementMutator)
                            }
                            if case .hostFile(let action) = request {
                                guard !Task.isCancelled, let peer = currentPeer(), peer.kind == .mac || peer.kind == .linux,
                                      peer.capabilities.worktreeManagement == .allowed,
                                      peer.capabilities.terminalControl == .allowed else {
                                    return .error(code: "file-copy-forbidden", message: "File copy requires current pairing, terminal control, and worktree management.", forceAllowed: false, shortStatus: nil)
                                }
                                do { return .hostFile(try await files.handle(action)) }
                                catch { return .error(code: "file-copy-failed", message: error.localizedDescription, forceAllowed: false, shortStatus: nil) }
                            }
                            guard !Task.isCancelled, let peer = currentPeer(), peer.capabilities.worktreeManagement == .allowed else {
                                switch request {
                                case .placement:
                                    return .error(code: "placement-forbidden", message: "Placement requires current pairing and worktree-management permission.", forceAllowed: false, shortStatus: nil)
                                case .agentSkills:
                                    return .error(code: "skills-forbidden", message: "Skill transfer requires current pairing and worktree-management permission.", forceAllowed: false, shortStatus: nil)
                                case .setupProject, .projectSetup:
                                    return .error(code: "setup-forbidden", message: "Project setup requires current worktree-management permission.", forceAllowed: false, shortStatus: nil)
                                default:
                                    return .error(code: "forbidden", message: "Worktree management requires current permission.", forceAllowed: false, shortStatus: nil)
                                }
                            }
                            if case .openResource(let worktree, let action) = request,
                               let response = await answerPage(action, worktree: worktree, peer: peer, isCurrent: { currentPeer() == peer }) {
                                return response
                            }
                            switch request {
                            case .connectRemoteMac, .renameRemoteMac:
                                guard peer.kind == .mac || peer.kind == .linux else {
                                    return .error(code: "forbidden", message: "Managing host connections requires a paired computer.", forceAllowed: false, shortStatus: nil)
                                }
                            case .agentSkills(let transfer):
                                guard peer.kind == .mac || peer.kind == .linux else {
                                    return .error(code: "skills-forbidden", message: "Skill transfer requires a paired computer.", forceAllowed: false, shortStatus: nil)
                                }
                                guard let authenticatedSkillMutator else {
                                    return .error(code: "skills-unavailable", message: "This host does not support skill transfer.", forceAllowed: false, shortStatus: nil)
                                }
                                return await authenticatedSkillMutator(transfer, .init(deviceID: peer.id, fingerprint: peer.fingerprint))
                            case .projectSetup(let action):
                                guard let projectSetupMutator else {
                                    return .error(code: "setup-unavailable", message: "Update Graftty on the host to use project transfer or interactive setup.", forceAllowed: false, shortStatus: nil)
                                }
                                return await projectSetupMutator(action, projectSessions)
                            default: break
                            }
                            let identity = RemoteMacConnectionSummary.ID(deviceID: peer.id, fingerprint: peer.fingerprint)
                            return await PairedHostRequest.$identity.withValue(identity) {
                                await RunnerClaudeSetup.$client.withValue(peer.fingerprint) {
                                    await peerBox.manage(request, using: worktreeManagementMutator, placement: authenticatedPlacementMutator,
                                        isCurrent: { SSHUserAuthDelegate.hasCurrentAuthorization($0, in: trustedPeerStore) })
                                }
                            }
                        },
                        chromeTabMutator: chromeTabMutator.map { mutator -> ChromeTabChannelHandler.Mutator in
                            { @Sendable request, deviceID, viewerID in
                                guard peerBox.deviceID == deviceID, managementAllowed() else {
                                    await chromeTabOnDisconnect(viewerID)
                                    return .init(error: "Chrome control permission was revoked.")
                                }
                                return await mutator(request, deviceID, viewerID)
                            }
                        },
                        chromeTabOnDisconnect: chromeTabOnDisconnect,
                        chromeTabRegisterFrameSink: chromeTabRegisterFrameSink.map { register -> ChromeTabChannelHandler.RegisterFrameSink in
                            { @Sendable viewerID, sink in
                                guard let sink else {
                                    await register(viewerID, nil)
                                    return
                                }
                                await register(viewerID) { frame in
                                    guard managementAllowed() else {
                                        await chromeTabOnDisconnect(viewerID)
                                        return
                                    }
                                    await sink(frame)
                                }
                            }
                        },
                        agentChatOpener: agentChatOpener.map { opener -> AgentChatChannelHandler.Opener in
                            { @Sendable deviceID, worktreePath, agentID, features in
                                let connection = await opener(deviceID, worktreePath, agentID, features)
                                // Pairing can be revoked while the channel stays open.
                                let allowed: @Sendable () -> Bool = {
                                    peerBox.deviceID == deviceID && currentPeer() != nil
                                }
                                var guarded = AgentChatConnection(
                                    teamInbox: { request in
                                        guard allowed() else { return .unavailable }
                                        let reply = await connection.teamInbox(request)
                                        return allowed() ? reply : .unavailable
                                    },
                                    preview: { request in
                                        guard allowed() else { return .unavailable }
                                        let reply = await connection.preview(request)
                                        return allowed() ? reply : .unavailable
                                    },
                                    openResuming: { cursor in
                                        guard allowed() else { return .unpaired }
                                        return await connection.openResuming(cursor).limited(to: allowed)
                                    },
                                    submit: { allowed() ? await connection.submit($0) : .rejected(.notController) },
                                    answer: { allowed() ? await connection.answer($0, $1, $2) : false },
                                    cancelQueued: { allowed() ? await connection.cancelQueued($0, $1) : false },
                                    promoteQueued: { allowed() ? await connection.promoteQueued($0, $1) : false },
                                    editQueued: { allowed() ? await connection.editQueued($0, $1, $2) : false },
                                    explain: { question in
                                        guard allowed() else { return .unavailable }
                                        let result = await connection.explain(question)
                                        return allowed() ? result : .unavailable
                                    },
                                    interrupt: { allowed() ? await connection.interrupt($0) : false }
                                )
                                guarded.conversation = connection.conversation.map { conversation in
                                    return ConversationClient(
                                        open: { cursor in
                                            guard allowed() else { return .unavailable(chatRefusal) }
                                            return await conversation.open(cursor).limited(to: allowed)
                                        },
                                        perform: { allowed() ? await conversation.perform($0) : .refused(chatRefusal) },
                                        earlier: { token in
                                            guard allowed() else { return nil }
                                            let page = await conversation.earlier(token)
                                            return allowed() ? page : nil
                                        },
                                        detail: { recordID, offset in
                                            guard allowed() else { return nil }
                                            let data = await conversation.detail(recordID, offset)
                                            return allowed() ? data : nil
                                        }
                                    )
                                }
                                return guarded
                            }
                        },
                        ownershipStore: ownershipStore,
                        ownershipBroadcaster: ownershipBroadcaster,
                        deviceIDProvider: { peerBox.deviceID },
                        worktreeManagementAllowed: managementAllowed,
                        terminalControlAllowed: { acceptsParkedSessions.withLockedValue { $0 } && currentPeer() != nil },
                        replicationAllowed: { peerBox.gitControlIdentity(in: trustedPeerStore) != nil },
                        displayKindProvider: { peerBox.displayKind },
                        mcpControlHandler: mcpControl.map { callbacks -> TeamChannelHandler.Handler in
                            { deviceID, bytes in
                                guard let identity = peerBox.computerManagementIdentity(in: trustedPeerStore), identity.deviceID == deviceID else { return Data() }
                                return await callbacks.handler(identity, bytes)
                            }
                        },
                        mcpControlOnConnect: { deviceID, session in
                            guard let callbacks = mcpControl, let identity = peerBox.computerManagementIdentity(in: trustedPeerStore), identity.deviceID == deviceID else {
                                await session.close(); return
                            }
                            await callbacks.onConnect(identity, session)
                        },
                        mcpControlOnDisconnect: { deviceID, sessionID in
                            guard let callbacks = mcpControl, let peer = peerBox.peer, peer.id == deviceID else { return }
                            await callbacks.onDisconnect(.init(deviceID: peer.id, fingerprint: peer.fingerprint), sessionID)
                        },
                        gitControlHandler: gitControl.map { callbacks -> TeamChannelHandler.Handler in
                            { deviceID, bytes in
                                guard !Task.isCancelled, let identity = peerBox.gitControlIdentity(in: trustedPeerStore), identity.deviceID == deviceID else { return Data() }
                                return await callbacks.handler(identity, bytes)
                            }
                        },
                        gitControlOnConnect: { deviceID, session in
                            guard let callbacks = gitControl, let identity = peerBox.gitControlIdentity(in: trustedPeerStore), identity.deviceID == deviceID else {
                                await session.close(); return
                            }
                            await callbacks.onConnect(identity, session)
                        },
                        gitControlOnDisconnect: { deviceID, sessionID in
                            guard let callbacks = gitControl, let peer = peerBox.peer, peer.id == deviceID else { return }
                            await callbacks.onDisconnect(.init(deviceID: peer.id, fingerprint: peer.fingerprint), sessionID)
                        },
                        teamHandler: teamHandler.map { handler -> TeamChannelHandler.Handler in
                            { deviceID, bytes in
                                guard let identity = peerBox.computerManagementIdentity(in: trustedPeerStore), identity.deviceID == deviceID else {
                                    return (try? JSONEncoder().encode(RemoteTeamResponse.error("Team permission changed."))) ?? Data()
                                }
                                return await PairedHostRequest.$identity.withValue(identity) { await handler(deviceID, bytes) }
                            }
                        },
                        teamOnConnect: { deviceID, session in
                            guard peerBox.computerManagementIdentity(in: trustedPeerStore)?.deviceID == deviceID else {
                                await session.close()
                                return
                            }
                            await teamOnConnect(deviceID, session)
                        },
                        teamOnDisconnect: teamOnDisconnect,
                        teamAllowed: { peerBox.teamAllowed },
                        onTerminalActivity: onTerminalActivity
                    )
                    dispatcher.agentLinkOnly = scope != nil
                    if scope == nil {
                        dispatcher.openAgentStream = { name, stream in
                            guard let connections, let peer = currentPeer(), managementAllowed() else { throw AgentLink.Failure.unavailable }
                            try openAgentStream(name, channel: stream, peer: peer, hostKey: hostKey, store: trustedPeerStore,
                                                active: activeRemotePeers, connections: connections, current: managementAllowed)
                        }
                    }
                    try child.pipeline.syncOperations.addHandler(dispatcher)
                }
            }
        )
    }

    private func openAgentStream(_ name: String, channel: Channel, peer: TrustedPeer,
                                 hostKey: Curve25519.Signing.PrivateKey, store: TrustedPeerStore,
                                 active: ActiveRemotePeerRegistry, connections: DirectSSHConnections,
                                 current: @escaping @Sendable () -> Bool) throws {
        // Nested transports count against the same server limits. Registration
        // for the direct terminal remains independent of this browser stream.
        guard connections.insert(channel) else { throw AgentLink.Failure.unavailable }
        channel.closeFuture.whenComplete { _ in connections.remove(channel) }
        if let agentLinkRelay, let request = AgentLinkRoute.decode(AgentLinkRoute.self, from: name, prefix: AgentLinkRoute.relayPrefix) {
            let task = Task {
                do {
                    let downstream = try await agentLinkRelay(request, peer.fingerprint)
                    guard current(), channel.isActive, !Task.isCancelled, connections.authenticate(channel) else {
                        downstream.close(promise: nil)
                        throw AgentLink.Failure.unavailable
                    }
                    try await AgentLinkPump.bridge(channel, to: downstream)
                } catch { channel.close(promise: nil) }
            }
            channel.closeFuture.whenComplete { _ in task.cancel() }
            return
        }
        guard peer.kind == .mac, let agentLinkRows,
              let origin = AgentLinkRoute.decode(AgentLinkRoute.Origin.self, from: name, prefix: AgentLinkRoute.originPrefix),
              origin.viewer != peer.fingerprint,
              let viewer = try store.get(fingerprint: origin.viewer), viewer.id != peer.id,
              viewer.capabilities.worktreeManagement == .allowed, viewer.capabilities.portTunnel != .disabled,
              SSHUserAuthDelegate.hasCurrentAuthorization(viewer, in: store) else { throw AgentLink.Failure.unavailable }

        let approvals = BrowserTunnelApprovalStore.shared
        let revocations = approvals.revocations()
        let revision = approvals.revision(for: viewer.id)
        let scope = AgentLinkScope(origin: origin, rows: agentLinkRows) {
            channel.isActive && current() && approvals.revision(for: viewer.id) == revision
        }
        let watcher = Task {
            for await id in revocations where id == viewer.id || id == peer.id {
                channel.close(promise: nil)
                break
            }
        }
        let timeout = channel.eventLoop.scheduleTask(in: .seconds(15)) { channel.close(promise: nil) }
        channel.closeFuture.whenComplete { _ in timeout.cancel(); watcher.cancel() }
        let handler = makeHandler(channel: channel, hostKey: hostKey, trustedPeerStore: store,
            expectedDeviceID: viewer.id, scope: scope, activeRemotePeers: active, peerBox: AuthenticatedPeerBox(),
            closeTransport: { channel.close(promise: nil) },
            admitAuthenticated: {
                channel.isActive && current() && SSHUserAuthDelegate.hasCurrentAuthorization(viewer, in: store)
                    && connections.authenticate(channel)
            },
            onAuthenticatedPeer: { _ in timeout.cancel() })
        channel.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
        let pipeline = channel.pipeline.syncOperations
        try pipeline.addHandler(SSHChannelDataCodec())
        try pipeline.addHandler(handler)
        try pipeline.addHandler(DirectSSHErrorHandler())
    }
}

extension SSHHostSessionConfiguration {
    /// `nil` if the request isn't about a page, or if this host can't find its worktrees' servers.
    func answerPage(_ request: RemoteOpenRequest, worktree: String, peer: TrustedPeer,
                    isCurrent: @Sendable () -> Bool) async -> WorktreeManagementResponse? {
        guard let worktreeListeners else { return nil }
        switch request {
        case .openPage(let port, let host, let reusing):
            switch await pageAccesses.open(worktree: worktree, port: port, host: host, reusing: reusing, by: peer, listeners: worktreeListeners) {
            case .success(let access) where isCurrent(): return .openResource(.pageAccess(access))
            case .success(let access):
                pageAccesses.close(access.id, by: peer.id)
                return PageRefusal.disabled.response(port: port)
            case .failure(let refusal): return refusal.response(port: port)
            }
        case .checkPage(let access, let port, let host):
            switch await pageAccesses.connect(access: access, port: port, host: host, by: peer, listeners: worktreeListeners) {
            case .success: return isCurrent() ? .ok : PageRefusal.disabled.response(port: port)
            case .failure(let refusal): return refusal.response(port: port)
            }
        case .closePage(let access):
            pageAccesses.close(access, by: peer.id)
            return .ok
        case .list, .read, .port, .authenticate, .keepPort, .openOnHost:
            return nil
        }
    }

    func connectPage(_ access: UUID, host: String, port: Int, child: Channel,
                     currentPeer: @escaping @Sendable () -> TrustedPeer?) -> EventLoopFuture<Void> {
        child.eventLoop.makeFutureWithTask {
            guard let worktreeListeners, let port = UInt16(exactly: port), let peer = currentPeer() else {
                throw SSHHostSessionError.unsupportedChannelType
            }
            let connection = try await pageAccesses.connect(access: access, port: port, host: host, by: peer,
                                                            listeners: worktreeListeners).get()
            guard currentPeer() == peer else { throw PageRefusal.disabled }
            return connection
        }.flatMap { connection in
            SSHTCPBridge.connect(host: connection.destination.host, port: port, channel: child) { end in
                child.eventLoop.makeFutureWithTask {
                    guard let id = await pageAccesses.attach(connection, close: end) else {
                        throw PageRefusal.outsideWorktree
                    }
                    child.closeFuture.whenComplete { _ in pageAccesses.detach(id, from: connection) }
                }
            }
        }
    }
}

enum SSHHostSessionError: Error { case unsupportedChannelType }

final class AuthenticatedPeerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _peer: TrustedPeer?

    var peer: TrustedPeer? {
        get { lock.lock(); defer { lock.unlock() }; return _peer }
        set { lock.lock(); defer { lock.unlock() }; _peer = newValue }
    }

    var deviceID: RemoteDeviceID? {
        lock.lock()
        defer { lock.unlock() }
        return _peer?.id
    }

    var displayKind: DisplayClientKind {
        lock.lock()
        defer { lock.unlock() }
        switch _peer?.kind {
        case .iphone, .ipad, nil:
            return .ios
        default:
            return .mac
        }
    }

    func gitControlIdentity(in store: TrustedPeerStore) -> RemoteMacConnectionSummary.ID? {
        guard let peer, peer.capabilities.replication == .allowed, peer.kind == .mac || peer.kind == .linux,
              SSHUserAuthDelegate.hasCurrentAuthorization(peer, in: store, allowReplicationOnly: true) else { return nil }
        return .init(deviceID: peer.id, fingerprint: peer.fingerprint)
    }

    func computerManagementIdentity(in store: TrustedPeerStore) -> RemoteMacConnectionSummary.ID? {
        guard let peer, peer.capabilities.worktreeManagement == .allowed,
              peer.kind == .mac || peer.kind == .linux,
              SSHUserAuthDelegate.hasCurrentAuthorization(peer, in: store) else { return nil }
        return .init(deviceID: peer.id, fingerprint: peer.fingerprint)
    }

    var teamAllowed: Bool {
        lock.withLock { _peer?.kind == .mac || _peer?.kind == .linux }
    }

    /// Port and sign-in taps grant narrow approval after resolving a live worktree listener.
    func manage(_ request: WorktreeManagementRequest,
                using mutator: WorktreeManagementChannelHandler.Mutator,
                placement: AuthenticatedPlacementMutator? = nil,
                approvals: BrowserTunnelApprovalStore = .shared,
                now: Date = Date(),
                isCurrent: @Sendable (TrustedPeer) -> Bool = { _ in true }) async -> WorktreeManagementResponse {
        if case .placement(let placementRequest) = request {
            guard let peer, peer.capabilities.worktreeManagement == .allowed else {
                return .error(code: "placement-forbidden", message: "Placement requires authenticated worktree-management permission.", forceAllowed: false, shortStatus: nil)
            }
            guard let placement else {
                return .error(code: "placement-unavailable", message: "This host does not support placement admission.", forceAllowed: false, shortStatus: nil)
            }
            return await placement(placementRequest, .init(deviceID: peer.id, fingerprint: peer.fingerprint))
        }
        guard case .openResource(_, let resource) = request else { return await mutator(request) }
        if case .authenticate(let url) = resource {
            guard let peer, peer.capabilities.portTunnel != .disabled, isCurrent(peer) else {
                return .error(code: "authentication-tunnel-disabled", message: "This device needs browser tunnel permission to complete sign-in through the Mac.", forceAllowed: false, shortStatus: nil)
            }
            guard let authentication = WorktreeAuthenticationURL(url: url),
                  !WorktreeAuthenticationURL.isLoopbackHost(url.host ?? "") else {
                return .error(code: "invalid-authentication", message: "This link has no supported local sign-in callback.", forceAllowed: false, shortStatus: nil)
            }
            let revision = approvals.revision(for: peer.id)
            let response = await mutator(request)
            guard self.peer?.id == peer.id, self.peer?.capabilities == peer.capabilities, isCurrent(peer),
                  approvals.revision(for: peer.id) == revision else {
                return .error(code: "authentication-tunnel-disabled", message: "Browser tunnel permission changed while preparing sign-in.", forceAllowed: false, shortStatus: nil)
            }
            if case .openResource(.authentication(let approvedURL, let callbackHost)) = response,
               approvedURL == url, authentication.resolveCallbackHost(in: [
                   WorktreePort(port: authentication.callbackPort, scope: .loopback, processName: "", host: callbackHost)
               ]) == callbackHost {
                guard approvals.approve(deviceID: peer.id, host: callbackHost, port: authentication.callbackPort,
                    until: Date().addingTimeInterval(900), requiredRevision: revision) else {
                    return .error(code: "authentication-tunnel-disabled", message: "Browser tunnel permission changed while preparing sign-in.", forceAllowed: false, shortStatus: nil)
                }
            }
            return response
        }
        if case .keepPort(let port, let host) = resource {
            guard let peer, peer.capabilities.portTunnel != .disabled, isCurrent(peer) else { return PageAccess.disabled }
            guard !ChromeDebugPortRegistry.shared.contains(port: Int(port)) else { return PageAccess.accessEnded(port) }
            let response = await approvals.access(by: peer, host: host, port: Int(port), pageIsOpen: true, now: now, resolve: mutator)
            guard self.peer?.id == peer.id, self.peer?.capabilities == peer.capabilities, isCurrent(peer) else { return PageAccess.disabled }
            return response
        }
        guard case .port(let port, let requestedHost, _) = resource else { return await mutator(request) }
        guard let peer, peer.capabilities.portTunnel != .disabled, isCurrent(peer) else { return PageAccess.disabled }
        let revision = approvals.revision(for: peer.id)
        let context = BrowserTunnelApprovalStore.PortRequestContext(deviceID: peer.id, capability: peer.capabilities.portTunnel)
        let response = await BrowserTunnelApprovalStore.$portRequest.withValue(context) { await mutator(request) }
        guard self.peer?.id == peer.id, self.peer?.capabilities == peer.capabilities, isCurrent(peer),
              approvals.revision(for: peer.id) == revision else {
            return .error(code: "port-tunnel-disabled", message: "Browser tunnel permission changed while resolving this port.", forceAllowed: false, shortStatus: nil)
        }
        if case .openResource(.url(let url)) = response {
            guard let destination = BrowserDestination(url: url), destination.port == port, !destination.isBlocked,
                  requestedHost.map({ AgentLink.accepts(destination, for: $0) }) ?? true,
                  !ChromeDebugPortRegistry.shared.contains(port: Int(port)) else {
                return .error(code: "invalid-port-destination", message: "The listener returned an invalid address.", forceAllowed: false, shortStatus: nil)
            }
            let confirmed = approvals.isApproved(deviceID: peer.id, host: destination.host, port: Int(port),
                                                   requiresHostConfirmation: true)
            if destination.isLoopback {
                let server = approvals.serverFound(by: context, for: request)
                guard confirmed && server == nil || approvals.approve(deviceID: peer.id, host: destination.host, port: port,
                    until: now.addingTimeInterval(BrowserTunnelApprovalStore.accessDuration), requiredRevision: revision, server: server) else {
                    return .error(code: "port-tunnel-disabled", message: "Browser tunnel permission changed while resolving this port.", forceAllowed: false, shortStatus: nil)
                }
                if requestedHost != nil { return .openResource(.agentPort(url)) }
            } else if peer.capabilities.portTunnel != .askEachTime || !confirmed {
                return PageAccess.needsHostApproval(port, hostHasSettings: false)
            }
        }
        return response
    }

    /// Checks that the page's server is still the one that this device opened.
    func admitsConnection(host: String, port: Int, using mutator: @escaping WorktreeManagementChannelHandler.Mutator,
                          approvals: BrowserTunnelApprovalStore = .shared) async -> Bool {
        guard let peer else { return false }
        let answer = await approvals.access(by: peer, host: host, port: port, pageIsOpen: false, resolve: mutator)
        return answer == .ok && browserTunnelAllowed(host: host, port: port, approvals: approvals)
    }

    func browserTunnelAllowed(host: String, port: Int, protectedChromePorts: ChromeDebugPortRegistry = .shared,
                              approvals: BrowserTunnelApprovalStore = .shared) -> Bool {
        guard !protectedChromePorts.contains(port: port) else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard let peer = _peer else { return false }
        return BrowserTunnelAuthorization.allows(
            capability: peer.capabilities.portTunnel,
            host: host,
            hasUserApproval: approvals.isApproved(deviceID: peer.id, host: host, port: port)
        )
    }
}

private let chatRefusal = "This device may no longer use Chat on the host that runs this agent."

private extension AgentChatFeed {
    static let unpaired = Self.unavailable(chatRefusal)

    func limited(to allowed: @escaping @Sendable () -> Bool) -> Self {
        guard allowed() else { return .unpaired }
        switch self {
        case .attached(let snapshot, let updates):
            return .attached(snapshot, updates.limited(to: allowed))
        case .resumed(let binding, let sequence, let missed, let updates, let token):
            return .resumed(binding, sequence: sequence, missed, updates.limited(to: allowed), sessionToken: token)
        case .unavailable: return self
        }
    }
}

private extension ConversationFeed {
    func limited(to allowed: @escaping @Sendable () -> Bool) -> Self {
        guard allowed() else { return .unavailable(chatRefusal) }
        switch self {
        case .attached(let page, let updates): return .attached(page, updates.limited(to: allowed))
        case .resumed(let updates): return .resumed(updates.limited(to: allowed))
        case .olderHost, .unavailable: return self
        }
    }
}

private extension AsyncStream where Element: Sendable {
    /// Ends at the first element that arrives when `allowed` is false.
    func limited(to allowed: @escaping @Sendable () -> Bool) -> Self {
        AsyncStream {
            for await element in self { return allowed() ? element : nil }
            return nil
        }
    }
}

enum BrowserTunnelAuthorization {
    static func allows(capability: PairedDeviceCapabilities.PortTunnel, host: String, hasUserApproval: Bool) -> Bool {
        guard hasUserApproval, let destination = BrowserDestination(host: host, port: 1),
              destination.numericHost != nil, !destination.isBlocked else { return false }
        switch capability {
        case .disabled: return false
        case .askEachTime: return true
        case .allowedLoopback: return destination.isLoopback
        }
    }
}
