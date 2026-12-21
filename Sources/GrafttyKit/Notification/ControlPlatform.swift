import Foundation
import GrafttyProtocol

/// Host-specific effects behind `ControlRequestCore`. The Mac app and the
/// headless host each provide one; the core owns every state mutation and
/// control-socket response that both hosts share.
@MainActor
public protocol ControlPlatform: ControlTeamPlatform {
    var contextHandoff: AttentionFileHandoff { get }
    var attentionRecaps: AttentionRecapCoordinator { get }
    var instructionsDirectory: URL { get }
    /// Resolved terminal colors for the drawing agent's contrast reference.
    var drawingThemeContext: String? { get }
    /// Providers that ended before this moment ended while no host was observing them.
    var hostStart: Date { get }

    /// Called after the core mutates `state`. The Mac schedules a coalesced
    /// save here, since no window may be observing state; the headless host
    /// saves immediately.
    func stateDidChange() throws
    func publishContextSnapshot(worktree: String)
    func providerActivity(path: String, paneSessionName: String?, sessionID: String?,
                          activity: ProviderSleepActivity, runtime: TeamHookRuntime)
    /// Provider hook busy/idle state for a pane tracked in the caller's worktree.
    func recordHookLiveness(runtime: TeamHookRuntime, event: TeamHookEvent, sessionID: String?,
                            paneSessionName: String, attentionReason: AgentHookAttentionReason?,
                            subagentsRunning: Bool)
    func instructionsDefaultBranch(repoPath: String, hint: String?) -> String?
    func paneTitle(for slot: PaneSlotID, in worktree: WorktreeEntry) -> String?
    func postUserAttention(worktreePath: String, pane: PaneSlotID?, timestamp: Date)
    func postAgentNotification(_ content: AgentStopNotificationContent, worktreePath: String)
    /// Automatic-delivery ownership and reachability for one team hook,
    /// evaluated against the presence snapshot taken at hook entry.
    func hookDeliveryPolicy(presence: [TeamPresenceRecord]) -> TeamHookDeliveryPolicy
    /// What this host's dispatcher supports, answered by `capabilities`.
    var controlCapabilities: Set<ControlCapability> { get }
    /// `graftty worktree add` / `remove` effects. Each finishes in the
    /// background, so it must keep the host alive until it does.
    var worktreeCreation: any CLIWorktreeCreationPlatform { get }
    var worktreeRemoval: any CLIWorktreeRemovalPlatform { get }
    /// Requests the core does not own: panes, previews, pins, and
    /// host-specific setup.
    func handlePlatformRequest(_ message: NotificationMessage) async -> ResponseMessage?
    /// Ends the exact session and confirms teardown before removing its live view.
    func closeAgentSession(worktree: String, slot: PaneSlotID) async throws
    func agentSessionIsAlive(worktree: String, slot: PaneSlotID) async throws -> Bool
    func agentSessionNames() async throws -> Set<String>
    func recentAgentOutput(session: PaneSessionID) async -> String?
    func appendAgentCompletion(repo: RepoEntry, parent: TeamInboxEndpoint, completionID: UUID, body: String) async throws
    /// Latest cached worktree code churn for stamping incremental checkpoint diffs (CONTEXT-102).
    func worktreeCodeChurn(for path: String) -> WorktreeBrief.CodeChurn?
    /// Applies Attention handoff files already written, so an agent launch sees the turn that asked for it
    /// (CONTEXT-107). Returns once those files are applied (true) or applying them failed (false).
    @discardableResult func drainAttentionHandoff() async -> Bool
    /// Claude permission requests Chat can answer; nil on a host without Chat.
    var chatPermissions: ClaudeChatPermissionRegistry? { get }
    /// Local host identity `(id, label)` used by `worktree list`, `context show`, and `attention list`.
    var localHostIdentity: (id: String, label: String) { get }
    /// Cached PR status for a local worktree path (no extra forge network calls).
    func prInfo(forWorktreePath path: String) -> PRInfo?
    /// Multi-host remote aggregation & forwarding hook; nil on hosts without paired remote peers.
    var remoteWorktreeReadPlatform: (any ControlRemoteWorktreeReadPlatform)? { get }
}

public extension ControlPlatform {
    var contextHandoff: AttentionFileHandoff { AttentionFileHandoff() }
    var localHostIdentity: (id: String, label: String) { ("local", "Local") }
    func prInfo(forWorktreePath path: String) -> PRInfo? { nil }
    var remoteWorktreeReadPlatform: (any ControlRemoteWorktreeReadPlatform)? { nil }
    func postUserAttention(worktreePath: String, pane: PaneSlotID?, timestamp: Date) {}
    func worktreeCodeChurn(for path: String) -> WorktreeBrief.CodeChurn? { nil }
    @discardableResult func drainAttentionHandoff() async -> Bool { true }
    var chatPermissions: ClaudeChatPermissionRegistry? { nil }
    func publishContextSnapshot(worktree: String) {
        state.enqueueContextSnapshot(worktree: worktree)
    }
    var drawingThemeContext: String? { nil }
    var hostStart: Date { ProcessIdentityReader.currentProcessStart }
    var agentArchives: AgentArchiveStore {
        AgentArchiveStore(directory: worktreeCreation.agentPromptDirectory.appendingPathComponent("archives", isDirectory: true))
    }
    func recentAgentOutput(session: PaneSessionID) async -> String? { nil }
    func agentSessionNames() async throws -> Set<String> {
        Set(state.repos.flatMap(\.worktrees).flatMap { $0.paneSessions.values }.map(ZmxLauncher.sessionName(for:)))
    }
    func appendAgentCompletion(repo: RepoEntry, parent: TeamInboxEndpoint, completionID: UUID, body: String) async throws {
        let inbox = teamInbox
        _ = try await OffMainIO.run {
            try inbox.appendAgentCompletion(teamID: repo.path, teamName: repo.displayName,
                to: parent, completionID: completionID, body: body)
        }
    }
    func agentSessionIsAlive(worktree: String, slot: PaneSlotID) async throws -> Bool {
        state.worktree(forPath: worktree)?.paneSessions[slot] != nil
    }
    func closeAgentSession(worktree: String, slot: PaneSlotID) async throws {
        throw AgentControlError.unavailable
    }
}

/// What team send, reply, inbox, and member requests need. Callers outside
/// the control socket (native reply bridges) can provide just this.
@MainActor
public protocol ControlTeamPlatform: AnyObject {
    /// The host's live model. The core reads and writes it synchronously and
    /// never holds a mutation across a suspension, so concurrent requests
    /// that land during an `await` are preserved.
    var state: AppState { get set }
    var teamInbox: TeamInbox { get }
    var teamEventDispatcher: TeamEventDispatcher { get }
    var teamPresence: TeamPresenceStorage { get }
    /// Routes `graftty-mac:` recipients to a paired peer; nil when this host
    /// has no peer transport.
    var remoteTeamRouting: (any ControlRemoteTeamRouting)? { get }
    var cloudTeamRouting: (any ControlCloudTeamRouting)? { get }
}

public extension ControlTeamPlatform {
    var cloudTeamRouting: (any ControlCloudTeamRouting)? { nil }
}

@MainActor
public protocol ControlCloudTeamRouting: AnyObject {
    func cloudAgents(path: String) -> [TeamListAgent]
    func enqueue(_ request: TeamSendRequest, from team: TeamView) async -> ResponseMessage
}

@MainActor
public protocol ControlRemoteTeamRouting: AnyObject {
    func members() async -> [TeamListMember]
    func send(callerWorktree: String, callerAgentID: String?, recipient: String,
              text: String, priority: TeamInboxPriority) async -> ResponseMessage
}

/// Multi-host read and cross-worktree Attention forwarding hooks implemented by
/// the Mac app over `RemoteMacsModel`. Headless hosts leave this nil and report
/// a clear error when `--remote` or `graftty-mac://` targets are requested.
@MainActor
public protocol ControlRemoteWorktreeReadPlatform: AnyObject {
    func remoteWorktreeList(
        matchingLocalRepos: [RepoEntry],
        projectSelector: String?,
        remote: String?
    ) async -> Result<WorktreeListResult, ControlRemoteReadError>

    func showRemoteWorktreeContext(
        target: String,
        remote: String?
    ) async -> ResponseMessage

    func remoteAttentionItems(
        worktree: String?,
        matchingLocalRepos: [RepoEntry],
        projectSelector: String?,
        remote: String?
    ) async -> Result<[AttentionListItem], ControlRemoteReadError>

    func answerRemoteAttention(
        target: String,
        remote: String?,
        paneID: String?,
        occurrence: String,
        text: String,
        option: String?,
        sender: String
    ) async -> ResponseMessage

    func dismissRemoteAttention(
        target: String,
        remote: String?,
        paneID: String?,
        occurrence: String?,
        allNotices: Bool
    ) async -> ResponseMessage
}

public struct ControlRemoteReadError: Error, Sendable, Equatable, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

public extension ControlRemoteTeamRouting {
    func members() async -> [TeamListMember] { [] }
}

public struct TeamHookDeliveryPolicy: Sendable {
    public typealias Owner = @Sendable (
        _ teamID: String, _ worktree: String, _ runtime: TeamHookRuntime, _ paneSessionName: String?
    ) -> Bool

    public var automaticDeliveryOwner: Owner?
    public var agentReachability: @Sendable (TeamPresenceRecord) -> Bool

    public init(automaticDeliveryOwner: Owner? = nil,
                agentReachability: @escaping @Sendable (TeamPresenceRecord) -> Bool = { TeamAgentReachability.isReachable($0) }) {
        self.automaticDeliveryOwner = automaticDeliveryOwner
        self.agentReachability = agentReachability
    }
}
