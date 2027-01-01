import SwiftUI
import AppKit
import CryptoKit
import GrafttyCommandUI
import GrafttyHostAgent
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient

/// Holds long-lived non-SwiftUI services for the app. Retained for the lifetime of
/// `GrafttyApp` so weak delegates (e.g. `WorktreeMonitor.delegate`) stay alive.
///
/// @spec REMOTE-1.13
/// The application shall construct one `HostIdentityStore` and one
/// `TrustedPeerStore` per process and share them with the Tailcat host
/// listener and the Settings paired-devices list.
@MainActor
final class AppServices {
    let tailcatHost = TailcatMacHost()
    /// Whether the Devices pane is open and able to accept a new device.
    let pairingVisibility = PairingVisibility()
    /// Every first-time device waits here for Accept on the Devices pane.
    private(set) lazy var pairingRequests = PairingRequestQueue(visibility: pairingVisibility)
    /// The limits on devices asking to pair over the local network.
    private(set) lazy var nearbyGate = NearbyPairingGate(visibility: pairingVisibility) { [tailcatHost] in
        tailcatHost.canIssueInvite
    }
    /// Advertises this Mac and takes nearby pairing requests while the Devices pane accepts them.
    private(set) lazy var nearbyListener = NearbyPairingListener(
        gate: nearbyGate, queue: pairingRequests,
        identity: { [tailcatHost] in
            guard let identity = tailcatHost.hostIdentity,
                  let key = Data(base64Encoded: identity.publicKey).flatMap({ try? RemoteIdentityPublicKey(rawRepresentation: $0) })
            else { return nil }
            return .init(deviceID: RemoteDeviceID(value: identity.deviceID), displayName: identity.displayName, kind: .mac, key: key)
        },
        makeApprovedInvite: { [tailcatHost] key, deviceID in tailcatHost.makeApprovedInvite(for: key, deviceID: deviceID) })
    let parentMCPProcesses = DuplexSubprocessScope()
    lazy var parentMCPConnections: MCPConnectionSupervisor = {
        let peers = trustedPeerStore
        let processes = parentMCPProcesses
        return MCPConnectionSupervisor(directory: ClientIdentityStore.defaultDirectory.appendingPathComponent("parent-mcp")) { [weak self] configuration, ready in
            let registry = try HostProviderRegistry(providers: [AWSHostProvider(enrollment: AWSHostEnrollment(peers: peers))])
            try await ParentMCPConnection.run(configuration, registry: registry, processScope: processes,
                existingConnection: { @MainActor [weak self] peer in
                    guard let self else { throw CancellationError() }
                    return try await self.remoteMacsModel.mcpConnection(for: peer)
                }, identity: { @MainActor [weak self] in
                    guard let self, let key = try ClientIdentityStore(directory: ClientIdentityStore.defaultDirectory).load(),
                          let serverKey = self.hostKey() else { throw MCPConnectionFailure.authorization }
                    return (.init(deviceID: try Self.localRemoteDeviceID().value, displayName: Self.localHostDisplayName(),
                                  publicKey: key.publicKey.rawRepresentation.base64EncodedString(),
                                  serverPublicKey: serverKey.publicKey.rawRepresentation.base64EncodedString()), key)
                }, ready: ready)
        }
    }()

    let socketServer: SocketServer
    var attentionFileObserver: AttentionFileHandoffObserver?
    var attentionDrain: AttentionHandoffDrain?
    let worktreeMonitor: WorktreeMonitor
    let statsStore: WorktreeStatsStore
    let remoteBranchStore: RemoteBranchStore
    let prStatusStore: PRStatusStore
    let claudeSessionRegistry: ClaudeSessionRegistry
    /// TERM-11.5: per-zmx-session remote client attach counts. Fed by the
    /// web (/ws) and SSH-over-WebRTC attach paths; consulted by Mac pane
    /// backends to scope the IOS-12.1 silent gate to multi-device sessions.
    let remoteAttachmentRegistry: RemoteAttachmentRegistry
    /// PERF-1.99 / PERF-1.103: shared process activity suppressing App Nap
    /// while remote terminals are attached and lifting hidden-host CPU
    /// throttling across interactive bursts (local and relayed).
    let remoteTerminalActivity = RemoteTerminalActivity()
    /// Tracks active remote/paired observers (SSH feeds, authenticated peers,
    /// attached remote terminals, and Web Access `/worktrees/panes` pollers)
    /// so inactive background pollers (ports and divergence stats) can pause or
    /// back off with no observers and resume immediately when a paired client
    /// connects.
    let portScanObservers = PortScanObserverTracker()
    /// Process-wide display ownership state shared by web/iOS bridge
    /// connections and, once wired, native Mac panes.
    let displayOwnershipStore: SessionDisplayOwnershipStore
    /// Claude permission prompts waiting on a Chat answer. The control socket
    /// fills it from Claude's permission hook; Claude Chat sessions read it.
    let claudeChatPermissions = ClaudeChatPermissionRegistry()
    /// Chat for agent tabs hosted on this Mac, shared by the local window and paired viewers.
    lazy var agentChatService = AgentChatService(
        host: AgentChatHost(
            claudePermissions: claudeChatPermissions,
            zmx: ZmxLauncher(executable: ZmxPaths.executable, zmxDir: ZmxPaths.directory),
            conversations: ConversationHost(
                reads: ConversationReadStore(file: AppState.defaultDirectory.appendingPathComponent("conversation-reading.json"))
            )
        ),
        storage: CodexAppServerSessionStorage(rootDirectory: TeamPresenceStorage.defaultRoot()),
        presence: TeamPresenceStorage(rootDirectory: TeamPresenceStorage.defaultRoot()),
        state: { [weak self] in self?.appStateProvider?() ?? AppState() }
    )
    let teamInbox: TeamInbox
    let remoteTeamRouter = RemoteTeamRouter()
    /// Published on every input to the sidebar and panes-state snapshots.
    let appStateChanges = AppStateChanges()
    let teamEventDispatcher: TeamEventDispatcher
    let cliWorktreeCreations: CLIWorktreeCreationStore
    let cliWorktreeRemovals: CLIWorktreeRemovalStore
    var worktreeMonitorBridge: WorktreeMonitorBridge?
    /// Drives `TeamPresenceMonitor.cleanupStale` on a slow cadence so
    /// SIGKILL'd agents (whose wrapper trap never fired) don't leave
    /// dangling presence files. The wrapper trap is the primary cleanup
    /// path; this is the SIGKILL / hard-crash fallback. Retained here so
    /// the ticker outlives `startup()`. TEAM-PRESENCE-1.4.
    var presenceCleanupTicker: PollingTicker?
    var openPromptTicker: PollingTicker?
    /// Sweeps worktrees that have remained stale for the full one-hour
    /// grace period. Retained here so the timer survives `startup()`.
    var staleWorktreeAutoDismissTicker: PollingTicker?
    /// Provides the current AppState for the team PR-merged dispatch hook.
    /// Set in GrafttyApp.startup() once @State is accessible (TEAM-5.4).
    var appStateProvider: (() -> AppState)?

    // MARK: - Codex App-Server Delivery
    /// Retained so inbox arrivals can reach Codex app-server delivery for
    /// the app's lifetime.
    var codexAppServerDeliveryService: CodexAppServerDeliveryService?
    var claudePeerDeliveryService: ClaudePeerDeliveryService?
    var refreshAntigravityAttention: (@MainActor () -> Void)?
    /// Holds the `TeamInboxObserver` cancellables so the observers stay
    /// active for the lifetime of the app (one observer per team-ID started
    /// at launch for each known repo).
    var inboxObserverCancellables: [TeamInboxObserver.Cancellable] = []
    /// Strong references to the observers themselves. `start()` captures
    /// `self` weakly; without this, the observer deallocates as soon as
    /// the for-loop iteration ends, the async closure inside `start`
    /// finds `weak self` nil, and `attach`/`emit` never run — FSEvents
    /// sources are never installed.
    var inboxObservers: [TeamInboxObserver] = []

    /// Deletes only the prompt files found at startup after their grace
    /// period. Capturing that snapshot avoids pruning prompts owned by
    /// worktree operations created during this app process.
    private var agentPromptRecoveryTask: Task<Void, Never>?

    var watchService: WatchService?
    /// Destination-side occurrence deduplicator shared across local CLI,
    /// remote WebRTC/SSH, Mac UI, and Watch/iPhone Attention answers.
    let attentionAnswerDeduplicator = AttentionAnswerDeduplicator()

    /// The one `TrustedPeerStore` for this process. The Tailcat host listener
    /// and `PairedDevicesSection` (list/remove) share it, so writes from
    /// invite enrollment and from Settings serialize on the same lock.
    let trustedPeerStore: TrustedPeerStore
    /// The one `HostIdentityStore` for this process, shared by the Tailcat
    /// host listener.
    private let hostIdentityStore: HostIdentityStore
    /// Loads the host signing key at launch and retains the first key that
    /// loads (REMOTE-1.12).
    private let hostKeyProvider: HostKeyProvider
    /// Same `SSHConnectionRegistry` instance `DirectSSHHostServer` registers
    /// its live SSH connections into (REMOTE-3.1 revocation).
    /// `PairedDevicesSection`'s "Remove" action calls
    /// `registry.revoke(deviceID:)` right after removing the peer from
    /// `trustedPeerStore`, closing the live connection immediately rather
    /// than waiting for the peer's next userauth attempt to fail.
    let sshConnectionRegistry = SSHConnectionRegistry()
    let remoteMacsModel: RemoteMacsModel
    let remoteMacAccessEnabled: Bool
    let idleSleepController = IdleSleepController()

    init(socketPath: String) {
        let recoveryPromptFiles = WorktreeAgentLaunchCommand.recoveryPromptFiles()
        // No worktree-creation operations exist yet, so files older than the
        // recovery window can only be leftovers from a prior app crash.
        WorktreeAgentLaunchCommand.pruneStalePromptFiles()
        self.socketServer = SocketServer(socketPath: socketPath)
        self.socketServer.allowsHostConfirmation = true

        self.worktreeMonitor = WorktreeMonitor()
        // The 5s stats, 10s remote-ref, and 30s PR ticks align every
        // 30 seconds. Share one cap so twelve repositories produce four
        // background process pipelines, not three independent bursts.
        let backgroundProcessLimiter = BackgroundProcessLimiter(capacity: 4)
        let remoteBranchStore = RemoteBranchStore(
            backgroundProcessLimiter: backgroundProcessLimiter
        )
        self.remoteBranchStore = remoteBranchStore
        self.statsStore = WorktreeStatsStore(
            backgroundProcessLimiter: backgroundProcessLimiter,
            remoteBranchStore: remoteBranchStore
        )
        self.prStatusStore = PRStatusStore(
            remoteBranchStore: remoteBranchStore,
            backgroundProcessLimiter: backgroundProcessLimiter
        )
        let codexSessions = CodexAppServerSessionStorage(rootDirectory: TeamPresenceStorage.defaultRoot())
        let codexLiveness = CodexSessionLiveness()
        let codexClient = CodexAppServerClient(timeout: 2)
        self.claudeSessionRegistry = ClaudeSessionRegistry(additionalLiveness: {
            let records = (try? await OffMainIO.run { try codexSessions.listAll() }) ?? []
            return await codexLiveness.sample(records: records, client: codexClient)
        })
        self.remoteAttachmentRegistry = RemoteAttachmentRegistry()
        self.displayOwnershipStore = SessionDisplayOwnershipStore()
        self.cliWorktreeCreations = CLIWorktreeCreationStore()
        self.cliWorktreeRemovals = CLIWorktreeRemovalStore()

        // Lift the team inbox up here so the request handler
        // (`teamInboxRequestHandler()`) and the dispatcher share one
        // disk root rather than each constructing its own.
        let teamInbox = TeamInbox(
            rootDirectory: AppState.defaultDirectory
                .appendingPathComponent("team-inbox", isDirectory: true)
        )
        self.teamInbox = teamInbox
        self.teamEventDispatcher = TeamEventDispatcher(
            inbox: teamInbox,
            preferencesProvider: {
                let raw = UserDefaults.standard.string(forKey: SettingsKeys.teamEventRoutingPreferences) ?? ""
                return TeamEventRoutingPreferences(rawValue: raw) ?? TeamEventRoutingPreferences()
            },
            templateProvider: {
                UserDefaults.standard.string(forKey: SettingsKeys.teamPrompt) ?? ""
            }
        )
        let hostIdentityStore = HostIdentityStore(directory: HostIdentityStore.defaultDirectory)
        self.hostIdentityStore = hostIdentityStore
        let trustedPeerStore = TrustedPeerStore(directory: TrustedPeerStore.defaultDirectory)
        self.trustedPeerStore = trustedPeerStore
        let hostKeyProvider = HostKeyProvider(load: hostIdentityStore.loadOrGenerateAndPersist)
        self.hostKeyProvider = hostKeyProvider
        do {
            _ = try hostKeyProvider.key()
        } catch {
            NSLog("[Graftty] failed to load remote host identity: %@", String(describing: error))
        }
        let remoteMacsModel = RemoteMacsModel(store: RemoteMacStore(), conversationBackup: DelegatedConversationBackup())
        remoteMacsModel.relayOwnershipStore = displayOwnershipStore
        self.remoteMacsModel = remoteMacsModel
        let approvalRequests = remoteMacsModel.socketApprovals.requests
        approvalRequests.hasApprovers = { ((try? trustedPeerStore.list()) ?? []).contains(where: \.canAnswerApprovals) }
        approvalRequests.announce = { [weak approvalRequests] card in
            MacPushNotifications.publish(card) { approvalRequests?.isOpen(card.id) == true }
        }
        remoteMacsModel.setTeamRouter(remoteTeamRouter, gitRelay: ParentGitRelay(
            directory: AppState.defaultDirectory.appendingPathComponent("git-relay"), processes: parentMCPProcesses))
        self.remoteMacAccessEnabled = Self.remoteMacAccessEnabledDefault()

        // Route PRStatusStore transitions through the inbox dispatcher.
        // `appStateProvider` is set later in startup() once @State is live;
        // before that point the dispatch sees no repos and is a no-op.
        self.prStatusStore.onTransition = { [weak self] routable, subjectWorktreePath, attrs in
            guard let self else { return }
            let appState = self.appStateProvider?() ?? AppState()
            let event = ChannelServerMessage.event(
                type: routable.wireType,
                attrs: attrs,
                body: routable.defaultBody(attrs: attrs)
            )
            do {
                try self.teamEventDispatcher.dispatchRoutableEvent(
                    event,
                    subjectWorktreePath: subjectWorktreePath,
                    repos: appState.repos
                )
            } catch {
                NSLog("[Graftty] dispatchRoutableEvent failed: %@", String(describing: error))
            }
        }
        if !recoveryPromptFiles.isEmpty {
            self.agentPromptRecoveryTask = Task {
                do {
                    try await Task.sleep(for: .seconds(24 * 60 * 60))
                } catch {
                    return
                }
                WorktreeAgentLaunchCommand.discardRecoveryPromptFiles(recoveryPromptFiles)
            }
        }
    }

    func startRemoteMacAccessServices(
        makeTailcatStreamServer: (@Sendable () async -> DirectSSHHostServer)?
    ) async throws {
        guard remoteMacAccessEnabled else {
            throw RemoteMacAccessServiceError.disabled
        }
        guard let makeTailcatStreamServer else {
            throw RemoteMacAccessServiceError.hostAgentUnavailable
        }
        let hostDeviceID: RemoteDeviceID
        do {
            hostDeviceID = try Self.localRemoteDeviceID()
        } catch {
            throw RemoteMacAccessServiceError.deviceIDUnavailable(error)
        }
        let localHostFingerprint = try localHostFingerprint()
        let hostPublicKeyBase64 = hostKey()?.publicKey.rawRepresentation.base64EncodedString()
        let hostDisplayName = Self.localHostDisplayName()
        _ = nearbyListener
        tailcatHost.onInviteReadinessChanged = { [weak self] in self?.nearbyGate.hostReadinessChanged() }
        tailcatHost.start(
            makeServer: makeTailcatStreamServer,
            fingerprint: localHostFingerprint,
            identityProvider: {
                guard let hostPublicKeyBase64 else { return nil }
                return LinuxHostIdentity(
                    deviceID: hostDeviceID.value,
                    displayName: hostDisplayName,
                    publicKey: hostPublicKeyBase64,
                    port: DirectSSHHostServer.defaultPort,
                    supportsTailcat: true
                )
            }
        )
    }

    func stopRemoteMacAccessServices() {
        tailcatHost.stop()
    }

    enum RemoteMacAccessServiceError: Error {
        case disabled
        case hostAgentUnavailable
        case deviceIDUnavailable(any Error)
    }

    private static func remoteMacAccessEnabledDefault() -> Bool {
        let key = "remoteMacAccess.enabled"
        if let value = UserDefaults.standard.object(forKey: key) as? Bool {
            return value
        }
        return true
    }

    /// Host signing key for the inbound host pool. The paired-access
    /// listener authenticates v2 offers with the device keys before passing
    /// them to the pool, whose agents open SSH sessions over the resulting
    /// DataChannel → zmx attach. Retries the shared store if every earlier
    /// load failed. `nil` when this load fails too; startup then builds no
    /// host pool and paired access fails with `hostAgentUnavailable`.
    func hostKey() -> Curve25519.Signing.PrivateKey? {
        do {
            return try hostKeyProvider.key()
        } catch {
            NSLog("[Graftty] failed to load remote host identity: %@", String(describing: error))
            return nil
        }
    }

    /// Fingerprint of the retained host key, loading it if every earlier
    /// load failed.
    private func localHostFingerprint() throws -> RemoteIdentityFingerprint {
        let hostKey = try hostKeyProvider.key()
        let publicKey = try RemoteIdentityPublicKey(
            rawRepresentation: hostKey.publicKey.rawRepresentation
        )
        return RemoteIdentityFingerprint(of: publicKey)
    }

    /// A Mac has separate SSH client and server keys. The writer grant signs this client identity for backup access.
    nonisolated static let conversationBackupClientKey: @Sendable () throws -> RemoteIdentityPublicKey = {
        let key = try ClientIdentityStore(directory: ClientIdentityStore.defaultDirectory).loadOrGenerateAndPersist()
        return try RemoteIdentityPublicKey(rawRepresentation: key.publicKey.rawRepresentation)
    }

    /// The Mac's stable device ID, shared by its host and client roles.
    /// REMOTE-1.14: store errors propagate rather than mint a replacement, so
    /// a read failure leaves the calling remote feature unavailable instead
    /// of advertising an identity no peer trusts. Callers that read per
    /// attempt (pairing starts, WebRTC dials) recover on their next attempt.
    nonisolated static func localRemoteDeviceID(
        store: HostDeviceIDStore = .shared
    ) throws -> RemoteDeviceID {
        try store.loadOrGenerateAndPersist()
    }

    static func localHostDisplayName() -> String {
        let localizedName = Host.current().localizedName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let localizedName, !localizedName.isEmpty {
            return localizedName
        }

        let hostName = ProcessInfo.processInfo.hostName
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return hostName.isEmpty ? "Mac" : hostName
    }

    /// Every agent presence record on disk, or none if the directory
    /// can't be read.
    nonisolated static func presenceRecords() -> [TeamPresenceRecord] {
        (try? TeamPresenceStorage(rootDirectory: TeamPresenceStorage.defaultRoot()).listAll()) ?? []
    }
}
