#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation
import GrafttyKit
import GrafttyProtocol
import GrafttyTunnel
import NIOCore
import NIOSSH

/// Callbacks shared by SSH sessions on WebRTC and TCP.
struct SSHHostSessionConfiguration: Sendable {
    let streamFactory: @Sendable (String, DisplayGrid?) async throws -> TerminalByteStream
    let pagedFactory: PagedTerminalStreamFactory?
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
    var inviteEnrollment: InviteEnrollment? = nil
    let ownershipStore: SessionDisplayOwnershipStore
    let ownershipBroadcaster: DisplayOwnershipBroadcaster
    var teamHandler: TeamChannelHandler.Handler?
    var teamOnConnect: TeamChannelHandler.OnConnect
    var teamOnDisconnect: TeamChannelHandler.OnDisconnect

    func makeHandler(
        channel: Channel,
        hostKey: Curve25519.Signing.PrivateKey,
        trustedPeerStore: TrustedPeerStore,
        expectedDeviceID: RemoteDeviceID? = nil,
        activeRemotePeers: ActiveRemotePeerRegistry,
        peerBox: AuthenticatedPeerBox,
        closeTransport: @escaping @Sendable () async -> Void,
        admitAuthenticated: (@Sendable () -> Bool)? = nil,
        onEnrollmentPending: InviteEnrollmentPending? = nil,
        onAuthenticatedPeer: @escaping @Sendable (TrustedPeer) -> Void
    ) -> NIOSSHHandler {
        SSHServerSetup.makeHandler(
            hostKey: hostKey,
            trustedPeerStore: trustedPeerStore,
            expectedDeviceID: expectedDeviceID,
            allowReplicationOnly: gitControl != nil,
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
            enroll: inviteEnrollment,
            onEnrollmentPending: onEnrollmentPending,
            inboundChildChannelInitializer: { child, type in
                if case .directTCPIP(let destination) = type {
                    guard let peer = peerBox.peer,
                          peerBox.browserTunnelAllowed(host: destination.targetHost, port: destination.targetPort),
                          SSHUserAuthDelegate.hasCurrentAuthorization(peer, in: trustedPeerStore) else {
                        return child.eventLoop.makeFailedFuture(SSHHostSessionError.unsupportedChannelType)
                    }
                    return SSHTCPBridge.connect(host: destination.targetHost, port: destination.targetPort, channel: child)
                }
                guard case .session = type else {
                    return child.eventLoop.makeFailedFuture(SSHHostSessionError.unsupportedChannelType)
                }
                return child.eventLoop.makeCompletedFuture {
                    let files = HostFileSessions()
                    let projectSessions = ProjectSetupSessions(peer: peerBox.peer.map { .init(deviceID: $0.id, fingerprint: $0.fingerprint) }, signingKey: hostKey)
                    try child.pipeline.syncOperations.addHandler(SubsystemDispatcher(
                        streamFactory: streamFactory,
                        pagedFactory: pagedFactory,
                        panesStateSubscribe: panesStateSubscribe,
                        panesStateV2Subscribe: panesStateV2Subscribe,
                        panesStateV2CompressedSubscribe: panesStateV2CompressedSubscribe,
                        panesStateV3Subscribe: panesStateV3Subscribe,
                        paneControlMutator: paneControlMutator,
                        worktreeManagementMutator: { request in
                            if case .hostFile(let action) = request {
                                guard !Task.isCancelled, let peer = peerBox.peer, peer.kind == .mac || peer.kind == .linux,
                                      peer.capabilities.worktreeManagement == .allowed,
                                      peer.capabilities.terminalControl == .allowed,
                                      SSHUserAuthDelegate.hasCurrentAuthorization(peer, in: trustedPeerStore) else {
                                    return .error(code: "file-copy-forbidden", message: "File copy requires current pairing, terminal control, and worktree management.", forceAllowed: false, shortStatus: nil)
                                }
                                do { return .hostFile(try await files.handle(action)) }
                                catch { return .error(code: "file-copy-failed", message: error.localizedDescription, forceAllowed: false, shortStatus: nil) }
                            }
                            if case .agentSkills(let transfer) = request {
                                guard !Task.isCancelled, let peer = peerBox.peer,
                                      peer.capabilities.worktreeManagement == .allowed,
                                      peer.kind == .mac || peer.kind == .linux,
                                      SSHUserAuthDelegate.hasCurrentAuthorization(peer, in: trustedPeerStore) else {
                                    return .error(code: "skills-forbidden", message: "Skill transfer requires current pairing and worktree-management permission.", forceAllowed: false, shortStatus: nil)
                                }
                                guard let authenticatedSkillMutator else {
                                    return .error(code: "skills-unavailable", message: "This host does not support skill transfer.", forceAllowed: false, shortStatus: nil)
                                }
                                return await authenticatedSkillMutator(transfer, .init(deviceID: peer.id, fingerprint: peer.fingerprint))
                            }
                            if case .projectSetup(let action) = request {
                                guard !Task.isCancelled, let peer = peerBox.peer, peer.capabilities.worktreeManagement == .allowed,
                                      peer.capabilities.terminalControl == .allowed,
                                      SSHUserAuthDelegate.hasCurrentAuthorization(peer, in: trustedPeerStore) else {
                                    return .error(code: "setup-forbidden", message: "Project transfer and interactive setup require current terminal and worktree-management permissions.", forceAllowed: false, shortStatus: nil)
                                }
                                guard let projectSetupMutator else {
                                    return .error(code: "setup-unavailable", message: "Update Graftty on the host to use project transfer or interactive setup.", forceAllowed: false, shortStatus: nil)
                                }
                                return await projectSetupMutator(action, projectSessions)
                            }
                            if case .setupProject = request {
                                guard let peer = peerBox.peer, peer.capabilities.worktreeManagement == .allowed,
                                      SSHUserAuthDelegate.hasCurrentAuthorization(peer, in: trustedPeerStore) else {
                                    return .error(code: "setup-forbidden", message: "Project setup requires current worktree-management permission.", forceAllowed: false, shortStatus: nil)
                                }
                            }
                            if case .placement = request {
                                guard !Task.isCancelled, let peer = peerBox.peer,
                                      peer.capabilities.worktreeManagement == .allowed,
                                      SSHUserAuthDelegate.hasCurrentAuthorization(peer, in: trustedPeerStore) else {
                                    return .error(code: "placement-forbidden", message: "Placement requires current pairing and worktree-management permission.", forceAllowed: false, shortStatus: nil)
                                }
                            }
                            return await RunnerClaudeSetup.$client.withValue(peerBox.peer?.fingerprint) {
                                await peerBox.manage(request, using: worktreeManagementMutator, placement: authenticatedPlacementMutator,
                                    isCurrent: { SSHUserAuthDelegate.hasCurrentAuthorization($0, in: trustedPeerStore) })
                            }
                        },
                        chromeTabMutator: chromeTabMutator.map { mutator -> ChromeTabChannelHandler.Mutator in
                            { @Sendable request, deviceID, viewerID in
                                guard peerBox.deviceID == deviceID, peerBox.worktreeManagementAllowed else {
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
                                    guard peerBox.worktreeManagementAllowed else {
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
                                    peerBox.deviceID == deviceID && peerBox.terminalControlAllowed
                                }
                                return AgentChatConnection(
                                    openResuming: connection.openResuming,
                                    submit: { allowed() ? await connection.submit($0) : .rejected(.notController) },
                                    answer: { allowed() ? await connection.answer($0, $1, $2) : false },
                                    cancelQueued: { allowed() ? await connection.cancelQueued($0, $1) : false },
                                    promoteQueued: { allowed() ? await connection.promoteQueued($0, $1) : false },
                                    editQueued: { allowed() ? await connection.editQueued($0, $1, $2) : false },
                                    explain: { allowed() ? await connection.explain($0) : .unavailable },
                                    interrupt: { allowed() ? await connection.interrupt($0) : false }
                                )
                            }
                        },
                        ownershipStore: ownershipStore,
                        ownershipBroadcaster: ownershipBroadcaster,
                        deviceIDProvider: { peerBox.deviceID },
                        worktreeManagementAllowed: { peerBox.worktreeManagementAllowed },
                        terminalControlAllowed: { peerBox.terminalControlAllowed },
                        replicationAllowed: { peerBox.gitControlIdentity(in: trustedPeerStore) != nil },
                        displayKindProvider: { peerBox.displayKind },
                        mcpControlHandler: mcpControl.map { callbacks -> TeamChannelHandler.Handler in
                            { deviceID, bytes in
                                guard let identity = peerBox.mcpControlIdentity(in: trustedPeerStore), identity.deviceID == deviceID else { return Data() }
                                return await callbacks.handler(identity, bytes)
                            }
                        },
                        mcpControlOnConnect: { deviceID, session in
                            guard let callbacks = mcpControl, let identity = peerBox.mcpControlIdentity(in: trustedPeerStore), identity.deviceID == deviceID else {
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
                        teamHandler: teamHandler,
                        teamOnConnect: teamOnConnect,
                        teamOnDisconnect: teamOnDisconnect,
                        teamAllowed: { peerBox.teamAllowed }
                    ))
                }
            }
        )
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

    var terminalControlAllowed: Bool { peer?.capabilities.terminalControl == .allowed }

    func gitControlIdentity(in store: TrustedPeerStore) -> RemoteMacConnectionSummary.ID? {
        guard let peer, peer.capabilities.replication == .allowed, peer.kind == .mac || peer.kind == .linux,
              SSHUserAuthDelegate.hasCurrentAuthorization(peer, in: store, allowReplicationOnly: true) else { return nil }
        return .init(deviceID: peer.id, fingerprint: peer.fingerprint)
    }

    func mcpControlIdentity(in store: TrustedPeerStore) -> RemoteMacConnectionSummary.ID? {
        guard let peer, peer.capabilities.worktreeManagement == .allowed,
              peer.kind == .mac || peer.kind == .linux,
              SSHUserAuthDelegate.hasCurrentAuthorization(peer, in: store) else { return nil }
        return .init(deviceID: peer.id, fingerprint: peer.fingerprint)
    }

    var teamAllowed: Bool {
        lock.withLock { _peer?.kind == .mac || _peer?.kind.rawValue == "linux" }
    }

    var worktreeManagementAllowed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _peer?.capabilities.worktreeManagement == .allowed
    }

    /// Port and sign-in taps grant narrow approval after resolving a live worktree listener.
    func manage(_ request: WorktreeManagementRequest,
                using mutator: WorktreeManagementChannelHandler.Mutator,
                placement: AuthenticatedPlacementMutator? = nil,
                approvals: BrowserTunnelApprovalStore = .shared,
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
        guard case .port(let port) = resource else { return await mutator(request) }
        guard let peer, peer.capabilities.portTunnel != .disabled, isCurrent(peer) else {
            return .error(code: "port-tunnel-disabled", message: "Port tunnels are disabled for this paired device.", forceAllowed: false, shortStatus: nil)
        }
        let revision = approvals.revision(for: peer.id)
        let context = BrowserTunnelApprovalStore.PortRequestContext(deviceID: peer.id, capability: peer.capabilities.portTunnel)
        let response = await BrowserTunnelApprovalStore.$portRequest.withValue(context) { await mutator(request) }
        guard self.peer?.id == peer.id, self.peer?.capabilities == peer.capabilities, isCurrent(peer),
              approvals.revision(for: peer.id) == revision else {
            return .error(code: "port-tunnel-disabled", message: "Browser tunnel permission changed while resolving this port.", forceAllowed: false, shortStatus: nil)
        }
        if case .openResource(.url(let url)) = response {
            guard let destination = BrowserDestination(url: url), destination.port == port, !destination.isBlocked else {
                return .error(code: "invalid-port-destination", message: "The listener returned an invalid address.", forceAllowed: false, shortStatus: nil)
            }
            let confirmed = approvals.isApproved(deviceID: peer.id, host: destination.host, port: Int(port),
                                                   requiresHostConfirmation: true)
            if destination.isLoopback {
                if confirmed { return response }
                guard approvals.approve(deviceID: peer.id, host: destination.host, port: port,
                    until: Date().addingTimeInterval(900), requiredRevision: revision) else {
                    return .error(code: "port-tunnel-disabled", message: "Browser tunnel permission changed while resolving this port.", forceAllowed: false, shortStatus: nil)
                }
            } else if peer.capabilities.portTunnel != .askEachTime || !confirmed {
                return .error(code: "port-tunnel-loopback-only", message: "This network listener requires approval on the host.", forceAllowed: false, shortStatus: nil)
            }
        }
        return response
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
