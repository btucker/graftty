import Foundation
import GrafttyProtocol

@_exported import enum GrafttyProtocol.TeamHookRuntime

public enum TeamHookEvent: String, Codable, Sendable, Equatable, CaseIterable {
    case sessionStart = "session-start"
    case userPromptSubmit = "user-prompt-submit"
    case preToolUse = "pre-tool-use"
    case postToolUse = "post-tool-use"
    case postToolUseFailure = "post-tool-use-failure"
    case permissionRequest = "permission-request"
    case stop
}

public extension TeamHookEvent {
    /// Hook-config JSON key form, e.g. `.sessionStart` → `"SessionStart"`.
    /// Codex's `hooks.json` and Claude's inline `--settings` JSON both use
    /// these CamelCase event names, so this is the shared source of truth
    /// for `CodexHomeMirror` and `AgentHookInstaller`.
    var camelCaseKey: String {
        switch self {
        case .sessionStart: return "SessionStart"
        case .userPromptSubmit: return "UserPromptSubmit"
        case .preToolUse: return "PreToolUse"
        case .postToolUse: return "PostToolUse"
        case .postToolUseFailure: return "PostToolUseFailure"
        case .permissionRequest: return "PermissionRequest"
        case .stop: return "Stop"
        }
    }
}

public struct TeamInboxPageRequest: Sendable, Equatable {
    public let callerWorktree: String?
    public let callerAgentID: String?
    public let consuming: Bool
    public let worktree: String?
    public let repo: String?
    public let member: String?
    public let unread: Bool
    public let all: Bool
    public let beforeID: String?
    public let afterID: String?
    public let snapshotThroughID: String?
    public let forwardPagination: Bool?
    public let limit: Int?

    public init(
        callerWorktree: String?,
        callerAgentID: String? = nil,
        consuming: Bool = false,
        worktree: String?,
        repo: String?,
        member: String?,
        unread: Bool,
        all: Bool,
        beforeID: String?,
        afterID: String?,
        snapshotThroughID: String?,
        forwardPagination: Bool?,
        limit: Int?
    ) {
        self.callerWorktree = callerWorktree
        self.callerAgentID = callerAgentID
        self.consuming = consuming
        self.worktree = worktree
        self.repo = repo
        self.member = member
        self.unread = unread
        self.all = all
        self.beforeID = beforeID
        self.afterID = afterID
        self.snapshotThroughID = snapshotThroughID
        self.forwardPagination = forwardPagination
        self.limit = limit
    }
}

public enum NotificationMessage: Sendable, Equatable {
    case addProject(path: String)
    case projectAddCapability
    case linuxSetupIdentity
    case completeLinuxSetup(LinuxHostSetupResult)
    /// Saves a host whose invite the CLI already redeemed. Carries no secret.
    /// `hostKind` is nil from a CLI that predates Mac invites; such a host is a Linux runner.
    case addInvitedRunner(identity: LinuxHostIdentity, endpoint: TailcatEndpoint, hostKind: RemoteDeviceKind? = nil)
    case previewFiles(path: String, targets: [String], paneSessionName: String? = nil)
    case previewImage(path: String, target: String, paneSessionName: String? = nil)
    case offerResource(path: String, target: String, paneSessionName: String? = nil)
    case notify(path: String, text: String, clearAfter: TimeInterval? = nil, paneSessionName: String? = nil)
    case clear(path: String, paneSessionName: String? = nil)
    case listPanes(path: String)
    case listRemoteHosts
    case mcpBridge(MCPBridgeRequest)
    case gitRelay(parent: String, request: GitRelayRequest)
    case mcpConnection(MCPConnectionRequest)
    case hostFile(host: RemoteMacConnectionSummary.ID, request: HostFileRequest)
    case remoteSkills(host: RemoteMacConnectionSummary.ID, request: RemoteSkillTransferRequest)
    case compute(ComputeOffer)
    case remotePlacement(host: RemoteMacConnectionSummary.ID, request: HostPlacementRequest)
    case renameRemoteMac(target: String, name: String)
    case reconnectRemoteMac(target: String)
    case reconnectRemoteClient(target: String)
    case remoteWorktree(target: String, request: RemoteWorktreeRequest)
    case addPane(AddPaneRequest)
    case paneAgentCapability
    case closePane(path: String, index: Int)
    case showPane(path: String, index: Int, lines: Int)
    case sendPane(path: String, index: Int, text: String, pressEnter: Bool)
    case teamSend(TeamSendRequest)
    case teamReply(TeamReplyRequest)
    case teamBroadcast(
        callerWorktree: String,
        callerAgentID: String? = nil,
        text: String,
        priority: TeamInboxPriority
    )
    case teamHook(TeamHookRequest)
    case providerActivity(ProviderActivityRequest)
    case attentionReport(callerWorktree: String, callerAgentID: String, recap: AttentionRecap)
    case teamInbox(TeamInboxPageRequest)
    case teamInboxAdvance(
        callerWorktree: String,
        callerAgentID: String? = nil,
        throughID: String
    )
    case teamMembers(callerWorktree: String?, worktree: String?, repo: String?)
    case teamList(callerWorktree: String)
    case createWorktree(CreateWorktreeRequest)
    /// Asks which `ControlCapability` values the app supports (ATTN-2.27).
    case capabilities
    case agent(AgentControlRequest)
    case agentPromptStagingCapability
    case worktreeBaseCapability
    case worktreeCreateIdempotencyCapability
    case remoteWorktreeCapability
    case worktreeCreateStatus(operationID: String)
    case removeWorktree(worktreePath: String, force: Bool, pinned: Bool = false)
    case removeWorktreeGuarded(worktreePath: String, force: Bool, pinned: Bool = false, dryRun: Bool = false, ifMerged: Bool = false)
    case worktreeRemoveCapability
    case worktreePinnedRemovalCapability
    case worktreePinCapability
    case renameWorktree(target: String, name: String, remote: String?)
    case worktreeQueue(path: String, action: WorktreeQueueAction?, agentID: String?)
    case setWorktreePinned(worktreePath: String, isPinned: Bool)
    case worktreeRemoveStatus(operationID: String)
    /// The Claude `PermissionRequest` hook offers a tool call to Chat.
    case chatPermissionRegister(ChatPermissionRequest)
    case chatPermissionPoll(requestID: String, secret: String)
    case chatPermissionWithdraw(requestID: String, secret: String)
    case listWorktrees(project: String?, remote: String?, localOnly: Bool = false, includeGit: Bool = false)
    case showWorktreeContext(target: String, remote: String?)
    case listAttention(worktree: String?, project: String? = nil, remote: String?, localOnly: Bool = false)
    case answerAttention(target: String, remote: String?, paneID: String?, occurrence: String, text: String, option: String? = nil, callerWorktree: String?, callerAgentID: String?)
    case dismissAttention(target: String, remote: String?, paneID: String?, occurrence: String?, allNotices: Bool = false)
}

public extension NotificationMessage {
    /// Only requests that can lead to a Mac host confirmation need time for human input.
    var hostConfirmationTimeoutSeconds: Int? {
        switch self {
        case .compute: return 120
        case .hostFile(_, .openSource), .hostFile(_, .openDestination), .mcpConnection(.start), .mcpConnection(.stop), .completeLinuxSetup, .addInvitedRunner, .addPane, .sendPane,
             .createWorktree, .answerAttention:
            return 75
        case .dismissAttention(let target, let remote, _, _, _) where remote != nil || target.hasPrefix(WorktreeReference.remotePrefix):
            return 75
        case .agent(let request) where request.action == .add || request.action == .resume:
            return 75
        default:
            return nil
        }
    }

    /// Allow a chunk to cross the paired connection and its SSH reply to return.
    var fileTransferTimeoutSeconds: Int? {
        switch self {
        case .hostFile(_, .read), .hostFile(_, .append), .hostFile(_, .commit), .hostFile(_, .close): 35
        default: nil
        }
    }

    var providerSleepActivity: ProviderSleepActivity? {
        switch self {
        case .teamHook(let request): return request.providerSleepActivity
        case .providerActivity(let request): return request.activity
        default: return nil
        }
    }

    // Labeled constructors for the payload cases, so call sites read like
    // the other cases.
    static func teamSend(callerWorktree: String, callerAgentID: String? = nil, recipient: String, text: String,
                         priority: TeamInboxPriority) -> Self {
        .teamSend(TeamSendRequest(callerWorktree: callerWorktree, callerAgentID: callerAgentID,
                                  recipient: recipient, text: text, priority: priority))
    }

    static func teamReply(callerWorktree: String, callerAgentID: String? = nil, messageID: String, text: String,
                          priority: TeamInboxPriority, fallback: Bool = false) -> Self {
        .teamReply(TeamReplyRequest(callerWorktree: callerWorktree, callerAgentID: callerAgentID,
                                    messageID: messageID, text: text, priority: priority, fallback: fallback))
    }

    static func teamHook(callerWorktree: String, callerAgentID: String? = nil, runtime: TeamHookRuntime,
                         event: TeamHookEvent, sessionID: String?, paneSessionName: String?,
                         attentionReason: AgentHookAttentionReason? = nil, stopHookActive: Bool = false,
                         providerSleepActivity: ProviderSleepActivity? = nil, turnID: String? = nil, fallbackReport: AttentionFileRecapEvent? = nil,
                         subagentsRunning: Bool = false, contextRequired: Bool? = nil,
                         subagentID: String? = nil, subagentToolCall: String? = nil,
                         subagentAttentionReason: AgentHookAttentionReason? = nil, agentsInFlight: Bool? = nil,
                         attentionAction: String? = nil, toolCall: String? = nil, promptID: UUID? = nil, endsPrompts: Bool? = nil) -> Self {
        .teamHook(TeamHookRequest(callerWorktree: callerWorktree, callerAgentID: callerAgentID, runtime: runtime,
                                  event: event, sessionID: sessionID, paneSessionName: paneSessionName,
                                  attentionReason: attentionReason, stopHookActive: stopHookActive,
                                  providerSleepActivity: providerSleepActivity, turnID: turnID, fallbackReport: fallbackReport,
                                  subagentsRunning: subagentsRunning, contextRequired: contextRequired,
                                  subagentID: subagentID, subagentToolCall: subagentToolCall,
                                  subagentAttentionReason: subagentAttentionReason, agentsInFlight: agentsInFlight,
                                  attentionAction: attentionAction, toolCall: toolCall, promptID: promptID, endsPrompts: endsPrompts))
    }

    static func addPane(path: String, direction: PaneSplit, command: String?, agentRuntime: TeamHookRuntime? = nil,
                        agentPrompt: String? = nil, sourcePaneSessionName: String? = nil) -> Self {
        .addPane(AddPaneRequest(path: path, direction: direction, command: command, agentRuntime: agentRuntime,
                                agentPrompt: agentPrompt, sourcePaneSessionName: sourcePaneSessionName))
    }

    static func createWorktree(callerWorktree: String, worktreeName: String, branchName: String, existing: Bool,
                               base: String?, command: String?, agentRuntime: TeamHookRuntime?, agentPrompt: String?,
                               operationID: String?, selection: AgentLaunchSelection? = nil, sourcePaneSessionName: String? = nil) -> Self {
        .createWorktree(CreateWorktreeRequest(
            callerWorktree: callerWorktree, worktreeName: worktreeName, branchName: branchName, existing: existing,
            base: base, command: command, agentRuntime: agentRuntime, agentPrompt: agentPrompt,
            operationID: operationID, selection: selection, sourcePaneSessionName: sourcePaneSessionName))
    }

    static func providerActivity(callerWorktree: String, runtime: TeamHookRuntime, sessionID: String?,
                                 paneSessionName: String?, activity: ProviderSleepActivity) -> Self {
        .providerActivity(ProviderActivityRequest(callerWorktree: callerWorktree, runtime: runtime,
                                                  sessionID: sessionID, paneSessionName: paneSessionName,
                                                  activity: activity))
    }

    /// @spec ATTN-2.20: When the application receives a one-way `notify` or `clear` socket message, it shall dispatch the notification without registering or waiting on a response handler, so notification bursts cannot consume request-client capacity.
    var expectsResponse: Bool {
        switch self {
        case .notify, .clear, .providerActivity:
            return false
        default:
            return true
        }
    }
}

extension NotificationMessage: Codable {
    private enum CodingKeys: String, CodingKey {
        case targets
        case type, path, text, clearAfter, index, lines
        case target, request, result, host, identity, endpoint, name, remote
        case hostKind = "host_kind"
        case callerWorktree = "caller_worktree"
        case callerAgentID = "caller_agent_id"
        case recipient, priority, worktree, repo, member, unread, all, limit, consuming
        case beforeID = "before_id"
        case afterID = "after_id"
        case snapshotThroughID = "snapshot_through_id"
        case forwardPagination = "forward_pagination"
        case throughID = "through_id"
        case worktreePath = "worktree_path"
        case force, pinned
        case dryRun = "dry_run"
        case ifMerged = "if_merged"
        case queueAction, queueAgent
        case isPinned = "is_pinned"
        case operationID = "operation_id"
        case paneSessionName = "pane_session_name"
        case recap
        case pressEnter = "press_enter"
        case requestID = "request_id"
        case secret
        case project
        case localOnly = "local_only"
        case includeGit = "include_git"
        case paneID = "pane_id"
        case occurrence
        case option
        case allNotices = "all_notices"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .addProject(let path):
            try container.encode("add_project", forKey: .type)
            try container.encode(path, forKey: .path)
        case .projectAddCapability:
            try container.encode("project_add_capability", forKey: .type)
        case .linuxSetupIdentity:
            try container.encode("linux_setup_identity", forKey: .type)
        case .completeLinuxSetup(let result):
            try container.encode("complete_linux_setup", forKey: .type)
            try container.encode(result, forKey: .result)
        case let .addInvitedRunner(identity, endpoint, hostKind):
            try container.encode("add_invited_runner", forKey: .type)
            try container.encode(identity, forKey: .identity)
            try container.encode(endpoint, forKey: .endpoint)
            try container.encodeIfPresent(hostKind, forKey: .hostKind)
        case let .previewFiles(path, targets, paneSessionName):
            try container.encode("preview_files", forKey: .type)
            try container.encode(path, forKey: .path)
            try container.encode(targets, forKey: .targets)
            try container.encodeIfPresent(paneSessionName, forKey: .paneSessionName)
        case let .previewImage(path, target, paneSessionName):
            try container.encode("preview_image", forKey: .type)
            try container.encode(path, forKey: .path)
            try container.encode(target, forKey: .target)
            try container.encodeIfPresent(paneSessionName, forKey: .paneSessionName)
        case let .offerResource(path, target, paneSessionName):
            try container.encode("open_resource", forKey: .type)
            try container.encode(path, forKey: .path)
            try container.encode(target, forKey: .target)
            try container.encodeIfPresent(paneSessionName, forKey: .paneSessionName)
        case .notify(let path, let text, let clearAfter, let paneSessionName):
            try container.encode("notify", forKey: .type)
            try container.encode(path, forKey: .path)
            try container.encode(text, forKey: .text)
            try container.encodeIfPresent(clearAfter, forKey: .clearAfter)
            try container.encodeIfPresent(paneSessionName, forKey: .paneSessionName)
        case .clear(let path, let paneSessionName):
            try container.encode("clear", forKey: .type)
            try container.encode(path, forKey: .path)
            try container.encodeIfPresent(paneSessionName, forKey: .paneSessionName)
        case .listPanes(let path):
            try container.encode("list_panes", forKey: .type)
            try container.encode(path, forKey: .path)
        case .mcpConnection(let request):
            try container.encode("mcp_connection", forKey: .type)
            try container.encode(request, forKey: .request)
        case .mcpBridge(let request):
            try container.encode("mcp_bridge", forKey: .type)
            try container.encode(request, forKey: .request)
        case .gitRelay(let parent, let request):
            try container.encode("git_relay", forKey: .type)
            try container.encode(parent, forKey: .host)
            try container.encode(request, forKey: .request)
        case .hostFile(let host, let request):
            try container.encode("host_file", forKey: .type)
            try container.encode(host, forKey: .host)
            try container.encode(request, forKey: .request)
        case .remoteSkills(let host, let request):
            try container.encode("remote_skills", forKey: .type)
            try container.encode(host, forKey: .host)
            try container.encode(request, forKey: .request)
        case .compute(let offer):
            try container.encode("compute", forKey: .type)
            try container.encode(offer, forKey: .request)
        case .remotePlacement(let host, let request):
            try container.encode("remote_placement", forKey: .type)
            try container.encode(host, forKey: .host)
            try container.encode(request, forKey: .request)
        case .listRemoteHosts:
            try container.encode("list_remote_hosts", forKey: .type)
        case .renameRemoteMac(let target, let name):
            try container.encode("rename_remote_mac", forKey: .type)
            try container.encode(target, forKey: .target)
            try container.encode(name, forKey: .name)
        case .reconnectRemoteMac(let target):
            try container.encode("reconnect_remote_mac", forKey: .type)
            try container.encode(target, forKey: .target)
        case .remoteWorktree(let target, let request):
            try container.encode("remote_worktree", forKey: .type)
            try container.encode(target, forKey: .target)
            try container.encode(request, forKey: .request)
        case .reconnectRemoteClient(let target):
            try container.encode("reconnect_remote_client", forKey: .type)
            try container.encode(target, forKey: .target)
        case .addPane(let request):
            try container.encode("add_pane", forKey: .type)
            try request.encode(to: encoder)
        case .paneAgentCapability:
            try container.encode("pane_agent_capability", forKey: .type)
        case .closePane(let path, let index):
            try container.encode("close_pane", forKey: .type)
            try container.encode(path, forKey: .path)
            try container.encode(index, forKey: .index)
        case .showPane(let path, let index, let lines):
            try container.encode("show_pane", forKey: .type)
            try container.encode(path, forKey: .path)
            try container.encode(index, forKey: .index)
            try container.encode(lines, forKey: .lines)
        case .sendPane(let path, let index, let text, let pressEnter):
            try container.encode("send_pane", forKey: .type)
            try container.encode(path, forKey: .path)
            try container.encode(index, forKey: .index)
            try container.encode(text, forKey: .text)
            try container.encode(pressEnter, forKey: .pressEnter)
        case .teamSend(let request):
            try container.encode("team_send", forKey: .type)
            try request.encode(to: encoder)
        case .teamReply(let request):
            try container.encode("team_reply", forKey: .type)
            try request.encode(to: encoder)
        case .teamBroadcast(let path, let callerAgentID, let text, let priority):
            try container.encode("team_broadcast", forKey: .type)
            try container.encode(path, forKey: .callerWorktree)
            try container.encodeIfPresent(callerAgentID, forKey: .callerAgentID)
            try container.encode(text, forKey: .text)
            try container.encode(priority, forKey: .priority)
        case .teamHook(let request):
            try container.encode("team_hook", forKey: .type)
            try request.encode(to: encoder)
        case .providerActivity(let request):
            try container.encode("provider_activity", forKey: .type)
            try request.encode(to: encoder)
        case .attentionReport(let path, let callerAgentID, let recap):
            try container.encode("attention_report", forKey: .type)
            try container.encode(path, forKey: .callerWorktree)
            try container.encode(callerAgentID, forKey: .callerAgentID)
            try container.encode(recap, forKey: .recap)
        case .teamInbox(let request):
            try container.encode("team_inbox", forKey: .type)
            try container.encodeIfPresent(request.callerWorktree, forKey: .callerWorktree)
            try container.encodeIfPresent(request.callerAgentID, forKey: .callerAgentID)
            try container.encode(request.consuming, forKey: .consuming)
            try container.encodeIfPresent(request.worktree, forKey: .worktree)
            try container.encodeIfPresent(request.repo, forKey: .repo)
            try container.encodeIfPresent(request.member, forKey: .member)
            try container.encode(request.unread, forKey: .unread)
            try container.encode(request.all, forKey: .all)
            try container.encodeIfPresent(request.beforeID, forKey: .beforeID)
            try container.encodeIfPresent(request.afterID, forKey: .afterID)
            try container.encodeIfPresent(request.snapshotThroughID, forKey: .snapshotThroughID)
            try container.encodeIfPresent(request.forwardPagination, forKey: .forwardPagination)
            try container.encodeIfPresent(request.limit, forKey: .limit)
        case .teamInboxAdvance(let callerWorktree, let callerAgentID, let throughID):
            try container.encode("team_inbox_advance", forKey: .type)
            try container.encode(callerWorktree, forKey: .callerWorktree)
            try container.encodeIfPresent(callerAgentID, forKey: .callerAgentID)
            try container.encode(throughID, forKey: .throughID)
        case .teamMembers(let callerWorktree, let worktree, let repo):
            try container.encode("team_members", forKey: .type)
            try container.encodeIfPresent(callerWorktree, forKey: .callerWorktree)
            try container.encodeIfPresent(worktree, forKey: .worktree)
            try container.encodeIfPresent(repo, forKey: .repo)
        case .teamList(let path):
            try container.encode("team_list", forKey: .type)
            try container.encode(path, forKey: .callerWorktree)
        case .createWorktree(let request):
            try container.encode("create_worktree", forKey: .type)
            try request.encode(to: encoder)
        case .agent(let request):
            try container.encode("agent", forKey: .type)
            try container.encode(request, forKey: .request)
        case .capabilities:
            try container.encode("capabilities", forKey: .type)
        case .agentPromptStagingCapability:
            try container.encode("agent_prompt_staging_capability", forKey: .type)
        case .worktreeBaseCapability:
            try container.encode("worktree_base_capability", forKey: .type)
        case .remoteWorktreeCapability:
            try container.encode("remote_worktree_capability", forKey: .type)
        case .worktreeCreateIdempotencyCapability:
            try container.encode("worktree_create_idempotency_capability", forKey: .type)
        case .worktreeCreateStatus(let operationID):
            try container.encode("worktree_create_status", forKey: .type)
            try container.encode(operationID, forKey: .operationID)
        case .removeWorktree(let worktreePath, let force, let pinned):
            try container.encode("remove_worktree", forKey: .type)
            try container.encode(worktreePath, forKey: .worktreePath)
            try container.encode(force, forKey: .force)
            try container.encode(pinned, forKey: .pinned)
        case .removeWorktreeGuarded(let worktreePath, let force, let pinned, let dryRun, let ifMerged):
            try container.encode("remove_worktree_guarded", forKey: .type)
            try container.encode(worktreePath, forKey: .worktreePath)
            try container.encode(force, forKey: .force)
            try container.encode(pinned, forKey: .pinned)
            try container.encode(dryRun, forKey: .dryRun)
            try container.encode(ifMerged, forKey: .ifMerged)
        case .worktreePinCapability:
            try container.encode("worktree_pin_capability", forKey: .type)
        case .renameWorktree(let target, let name, let remote):
            try container.encode("rename_worktree", forKey: .type)
            try container.encode(target, forKey: .target)
            try container.encode(name, forKey: .name)
            try container.encodeIfPresent(remote, forKey: .remote)
        case .worktreeQueue(let path, let action, let agent):
            try container.encode("worktree_queue", forKey: .type)
            try container.encode(path, forKey: .worktreePath)
            try container.encodeIfPresent(action, forKey: .queueAction)
            try container.encodeIfPresent(agent, forKey: .queueAgent)
        case .setWorktreePinned(let worktreePath, let isPinned):
            try container.encode("set_worktree_pinned", forKey: .type)
            try container.encode(worktreePath, forKey: .worktreePath)
            try container.encode(isPinned, forKey: .isPinned)
        case .worktreeRemoveCapability:
            try container.encode("worktree_remove_capability", forKey: .type)
        case .worktreePinnedRemovalCapability:
            try container.encode("worktree_pinned_removal_capability", forKey: .type)
        case .worktreeRemoveStatus(let operationID):
            try container.encode("worktree_remove_status", forKey: .type)
            try container.encode(operationID, forKey: .operationID)
        case .chatPermissionRegister(let request):
            try container.encode("chat_permission_register", forKey: .type)
            try container.encode(request, forKey: .request)
        case .chatPermissionPoll(let requestID, let secret):
            try container.encode("chat_permission_poll", forKey: .type)
            try container.encode(requestID, forKey: .requestID)
            try container.encode(secret, forKey: .secret)
        case .chatPermissionWithdraw(let requestID, let secret):
            try container.encode("chat_permission_withdraw", forKey: .type)
            try container.encode(requestID, forKey: .requestID)
            try container.encode(secret, forKey: .secret)
        case let .listWorktrees(project, remote, localOnly, includeGit):
            try container.encode("list_worktrees", forKey: .type)
            try container.encodeIfPresent(project, forKey: .project)
            try container.encodeIfPresent(remote, forKey: .remote)
            if localOnly { try container.encode(localOnly, forKey: .localOnly) }
            if includeGit { try container.encode(includeGit, forKey: .includeGit) }
        case let .showWorktreeContext(target, remote):
            try container.encode("show_worktree_context", forKey: .type)
            try container.encode(target, forKey: .target)
            try container.encodeIfPresent(remote, forKey: .remote)
        case let .listAttention(worktree, project, remote, localOnly):
            try container.encode("list_attention", forKey: .type)
            try container.encodeIfPresent(worktree, forKey: .worktree)
            try container.encodeIfPresent(project, forKey: .project)
            try container.encodeIfPresent(remote, forKey: .remote)
            if localOnly { try container.encode(localOnly, forKey: .localOnly) }
        case let .answerAttention(target, remote, paneID, occurrence, text, option, callerWorktree, callerAgentID):
            try container.encode("answer_attention", forKey: .type)
            try container.encode(target, forKey: .target)
            try container.encodeIfPresent(remote, forKey: .remote)
            try container.encodeIfPresent(paneID, forKey: .paneID)
            try container.encode(occurrence, forKey: .occurrence)
            try container.encode(text, forKey: .text)
            try container.encodeIfPresent(option, forKey: .option)
            try container.encodeIfPresent(callerWorktree, forKey: .callerWorktree)
            try container.encodeIfPresent(callerAgentID, forKey: .callerAgentID)
        case let .dismissAttention(target, remote, paneID, occurrence, allNotices):
            try container.encode("dismiss_attention", forKey: .type)
            try container.encode(target, forKey: .target)
            try container.encodeIfPresent(remote, forKey: .remote)
            try container.encodeIfPresent(paneID, forKey: .paneID)
            try container.encodeIfPresent(occurrence, forKey: .occurrence)
            if allNotices { try container.encode(allNotices, forKey: .allNotices) }
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "add_project":
            self = .addProject(path: try container.decode(String.self, forKey: .path))
        case "project_add_capability":
            self = .projectAddCapability
        case "linux_setup_identity":
            self = .linuxSetupIdentity
        case "complete_linux_setup":
            self = .completeLinuxSetup(try container.decode(LinuxHostSetupResult.self, forKey: .result))
        case "add_invited_runner":
            self = .addInvitedRunner(identity: try container.decode(LinuxHostIdentity.self, forKey: .identity),
                                     endpoint: try container.decode(TailcatEndpoint.self, forKey: .endpoint),
                                     hostKind: try container.decodeIfPresent(RemoteDeviceKind.self, forKey: .hostKind))
        case "preview_files":
            self = .previewFiles(path: try container.decode(String.self, forKey: .path),
                                 targets: try container.decode([String].self, forKey: .targets),
                                 paneSessionName: try container.decodeIfPresent(String.self, forKey: .paneSessionName))
        case "preview_image":
            self = .previewImage(
                path: try container.decode(String.self, forKey: .path),
                target: try container.decode(String.self, forKey: .target),
                paneSessionName: try container.decodeIfPresent(String.self, forKey: .paneSessionName)
            )
        case "open_resource":
            self = .offerResource(
                path: try container.decode(String.self, forKey: .path),
                target: try container.decode(String.self, forKey: .target),
                paneSessionName: try container.decodeIfPresent(String.self, forKey: .paneSessionName)
            )
        case "notify":
            let path = try container.decode(String.self, forKey: .path)
            let text = try container.decode(String.self, forKey: .text)
            let clearAfter = try container.decodeIfPresent(TimeInterval.self, forKey: .clearAfter)
            let paneSessionName = try container.decodeIfPresent(String.self, forKey: .paneSessionName)
            self = .notify(path: path, text: text, clearAfter: clearAfter, paneSessionName: paneSessionName)
        case "clear":
            let path = try container.decode(String.self, forKey: .path)
            let paneSessionName = try container.decodeIfPresent(String.self, forKey: .paneSessionName)
            self = .clear(path: path, paneSessionName: paneSessionName)
        case "list_panes":
            let path = try container.decode(String.self, forKey: .path)
            self = .listPanes(path: path)
        case "mcp_connection":
            self = .mcpConnection(try container.decode(MCPConnectionRequest.self, forKey: .request))
        case "mcp_bridge":
            self = .mcpBridge(try container.decode(MCPBridgeRequest.self, forKey: .request))
        case "git_relay":
            self = .gitRelay(parent: try container.decode(String.self, forKey: .host), request: try container.decode(GitRelayRequest.self, forKey: .request))
        case "host_file":
            self = .hostFile(host: try container.decode(RemoteMacConnectionSummary.ID.self, forKey: .host), request: try container.decode(HostFileRequest.self, forKey: .request))
        case "remote_skills":
            self = .remoteSkills(host: try container.decode(RemoteMacConnectionSummary.ID.self, forKey: .host), request: try container.decode(RemoteSkillTransferRequest.self, forKey: .request))
        case "compute":
            self = .compute(try container.decode(ComputeOffer.self, forKey: .request))
        case "remote_placement":
            self = .remotePlacement(host: try container.decode(RemoteMacConnectionSummary.ID.self, forKey: .host), request: try container.decode(HostPlacementRequest.self, forKey: .request))
        case "list_remote_hosts":
            self = .listRemoteHosts
        case "rename_remote_mac":
            self = .renameRemoteMac(target: try container.decode(String.self, forKey: .target),
                                    name: try container.decode(String.self, forKey: .name))
        case "reconnect_remote_mac":
            self = .reconnectRemoteMac(target: try container.decode(String.self, forKey: .target))
        case "remote_worktree":
            self = .remoteWorktree(target: try container.decode(String.self, forKey: .target), request: try container.decode(RemoteWorktreeRequest.self, forKey: .request))
        case "reconnect_remote_client":
            self = .reconnectRemoteClient(target: try container.decode(String.self, forKey: .target))
        case "add_pane":
            self = .addPane(try AddPaneRequest(from: decoder))
        case "pane_agent_capability":
            self = .paneAgentCapability
        case "close_pane":
            let path = try container.decode(String.self, forKey: .path)
            let index = try container.decode(Int.self, forKey: .index)
            self = .closePane(path: path, index: index)
        case "show_pane":
            let path = try container.decode(String.self, forKey: .path)
            let index = try container.decode(Int.self, forKey: .index)
            let lines = try container.decode(Int.self, forKey: .lines)
            self = .showPane(path: path, index: index, lines: lines)
        case "send_pane":
            let path = try container.decode(String.self, forKey: .path)
            let index = try container.decode(Int.self, forKey: .index)
            let text = try container.decode(String.self, forKey: .text)
            let pressEnter = try container.decode(Bool.self, forKey: .pressEnter)
            self = .sendPane(path: path, index: index, text: text, pressEnter: pressEnter)
        case "team_message":
            // ATTN-2.26: CLIs before `team send` existed sent this; it is a
            // normal-priority send with no caller agent.
            self = .teamSend(
                callerWorktree: try container.decode(String.self, forKey: .callerWorktree),
                recipient: try container.decode(String.self, forKey: .recipient),
                text: try container.decode(String.self, forKey: .text),
                priority: .normal
            )
        case "team_send":
            self = .teamSend(try TeamSendRequest(from: decoder))
        case "team_reply":
            self = .teamReply(try TeamReplyRequest(from: decoder))
        case "team_broadcast":
            let path = try container.decode(String.self, forKey: .callerWorktree)
            let callerAgentID = try container.decodeIfPresent(String.self, forKey: .callerAgentID)
            let text = try container.decode(String.self, forKey: .text)
            let priority = try container.decode(TeamInboxPriority.self, forKey: .priority)
            self = .teamBroadcast(
                callerWorktree: path,
                callerAgentID: callerAgentID,
                text: text,
                priority: priority
            )
        case "team_hook":
            self = .teamHook(try TeamHookRequest(from: decoder))
        case "provider_activity":
            self = .providerActivity(try ProviderActivityRequest(from: decoder))
        case "attention_report":
            self = .attentionReport(
                callerWorktree: try container.decode(String.self, forKey: .callerWorktree),
                callerAgentID: try container.decode(String.self, forKey: .callerAgentID),
                recap: try container.decode(AttentionRecap.self, forKey: .recap)
            )
        case "team_inbox":
            let callerWorktree = try container.decodeIfPresent(String.self, forKey: .callerWorktree)
            let callerAgentID = try container.decodeIfPresent(String.self, forKey: .callerAgentID)
            let consuming = try container.decodeIfPresent(Bool.self, forKey: .consuming) ?? false
            let worktree = try container.decodeIfPresent(String.self, forKey: .worktree)
            let repo = try container.decodeIfPresent(String.self, forKey: .repo)
            let member = try container.decodeIfPresent(String.self, forKey: .member)
            let unread = try container.decode(Bool.self, forKey: .unread)
            let all = try container.decode(Bool.self, forKey: .all)
            let beforeID = try container.decodeIfPresent(String.self, forKey: .beforeID)
            let afterID = try container.decodeIfPresent(String.self, forKey: .afterID)
            let snapshotThroughID = try container.decodeIfPresent(String.self, forKey: .snapshotThroughID)
            let forwardPagination = try container.decodeIfPresent(Bool.self, forKey: .forwardPagination)
            let limit = try container.decodeIfPresent(Int.self, forKey: .limit)
            self = .teamInbox(TeamInboxPageRequest(
                callerWorktree: callerWorktree,
                callerAgentID: callerAgentID,
                consuming: consuming,
                worktree: worktree,
                repo: repo,
                member: member,
                unread: unread,
                all: all,
                beforeID: beforeID,
                afterID: afterID,
                snapshotThroughID: snapshotThroughID,
                forwardPagination: forwardPagination,
                limit: limit
            ))
        case "team_inbox_advance":
            self = .teamInboxAdvance(
                callerWorktree: try container.decode(String.self, forKey: .callerWorktree),
                callerAgentID: try container.decodeIfPresent(String.self, forKey: .callerAgentID),
                throughID: try container.decode(String.self, forKey: .throughID)
            )
        case "team_members":
            let callerWorktree = try container.decodeIfPresent(String.self, forKey: .callerWorktree)
            let worktree = try container.decodeIfPresent(String.self, forKey: .worktree)
            let repo = try container.decodeIfPresent(String.self, forKey: .repo)
            self = .teamMembers(callerWorktree: callerWorktree, worktree: worktree, repo: repo)
        case "team_list":
            let path = try container.decode(String.self, forKey: .callerWorktree)
            self = .teamList(callerWorktree: path)
        case "create_worktree":
            self = .createWorktree(try CreateWorktreeRequest(from: decoder))
        case "agent":
            self = .agent(try container.decode(AgentControlRequest.self, forKey: .request))
        case "capabilities":
            self = .capabilities
        case "agent_prompt_staging_capability":
            self = .agentPromptStagingCapability
        case "worktree_base_capability":
            self = .worktreeBaseCapability
        case "remote_worktree_capability":
            self = .remoteWorktreeCapability
        case "worktree_create_idempotency_capability":
            self = .worktreeCreateIdempotencyCapability
        case "worktree_create_status":
            self = .worktreeCreateStatus(
                operationID: try container.decode(String.self, forKey: .operationID)
            )
        case "remove_worktree":
            self = .removeWorktree(
                worktreePath: try container.decode(String.self, forKey: .worktreePath),
                force: try container.decode(Bool.self, forKey: .force),
                pinned: try container.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
            )
        case "remove_worktree_guarded":
            self = .removeWorktreeGuarded(
                worktreePath: try container.decode(String.self, forKey: .worktreePath),
                force: try container.decode(Bool.self, forKey: .force),
                pinned: try container.decodeIfPresent(Bool.self, forKey: .pinned) ?? false,
                dryRun: try container.decodeIfPresent(Bool.self, forKey: .dryRun) ?? false,
                ifMerged: try container.decodeIfPresent(Bool.self, forKey: .ifMerged) ?? false
            )
        case "worktree_pin_capability":
            self = .worktreePinCapability
        case "rename_worktree":
            self = .renameWorktree(target: try container.decode(String.self, forKey: .target),
                                   name: try container.decode(String.self, forKey: .name),
                                   remote: try container.decodeIfPresent(String.self, forKey: .remote))
        case "worktree_queue":
            self = .worktreeQueue(path: try container.decode(String.self, forKey: .worktreePath),
                                  action: try container.decodeIfPresent(WorktreeQueueAction.self, forKey: .queueAction),
                                  agentID: try container.decodeIfPresent(String.self, forKey: .queueAgent))
        case "set_worktree_pinned":
            self = .setWorktreePinned(
                worktreePath: try container.decode(String.self, forKey: .worktreePath),
                isPinned: try container.decode(Bool.self, forKey: .isPinned)
            )
        case "worktree_remove_capability":
            self = .worktreeRemoveCapability
        case "worktree_pinned_removal_capability":
            self = .worktreePinnedRemovalCapability
        case "worktree_remove_status":
            self = .worktreeRemoveStatus(
                operationID: try container.decode(String.self, forKey: .operationID)
            )
        case "chat_permission_register":
            self = .chatPermissionRegister(try container.decode(ChatPermissionRequest.self, forKey: .request))
        case "chat_permission_poll":
            self = .chatPermissionPoll(requestID: try container.decode(String.self, forKey: .requestID),
                                       secret: try container.decode(String.self, forKey: .secret))
        case "chat_permission_withdraw":
            self = .chatPermissionWithdraw(requestID: try container.decode(String.self, forKey: .requestID),
                                           secret: try container.decode(String.self, forKey: .secret))
        case "list_worktrees":
            self = .listWorktrees(
                project: try container.decodeIfPresent(String.self, forKey: .project),
                remote: try container.decodeIfPresent(String.self, forKey: .remote),
                localOnly: try container.decodeIfPresent(Bool.self, forKey: .localOnly) ?? false,
                includeGit: try container.decodeIfPresent(Bool.self, forKey: .includeGit) ?? false
            )
        case "show_worktree_context":
            self = .showWorktreeContext(
                target: try container.decode(String.self, forKey: .target),
                remote: try container.decodeIfPresent(String.self, forKey: .remote)
            )
        case "list_attention":
            self = .listAttention(
                worktree: try container.decodeIfPresent(String.self, forKey: .worktree),
                project: try container.decodeIfPresent(String.self, forKey: .project),
                remote: try container.decodeIfPresent(String.self, forKey: .remote),
                localOnly: try container.decodeIfPresent(Bool.self, forKey: .localOnly) ?? false
            )
        case "answer_attention":
            self = .answerAttention(
                target: try container.decode(String.self, forKey: .target),
                remote: try container.decodeIfPresent(String.self, forKey: .remote),
                paneID: try container.decodeIfPresent(String.self, forKey: .paneID),
                occurrence: try container.decode(String.self, forKey: .occurrence),
                text: try container.decode(String.self, forKey: .text),
                option: try container.decodeIfPresent(String.self, forKey: .option),
                callerWorktree: try container.decodeIfPresent(String.self, forKey: .callerWorktree),
                callerAgentID: try container.decodeIfPresent(String.self, forKey: .callerAgentID)
            )
        case "dismiss_attention":
            self = .dismissAttention(
                target: try container.decode(String.self, forKey: .target),
                remote: try container.decodeIfPresent(String.self, forKey: .remote),
                paneID: try container.decodeIfPresent(String.self, forKey: .paneID),
                occurrence: try container.decodeIfPresent(String.self, forKey: .occurrence),
                allNotices: try container.decodeIfPresent(Bool.self, forKey: .allNotices) ?? false
            )
        default:
            throw DecodingError.dataCorrupted(.init(codingPath: [CodingKeys.type], debugDescription: "Unknown message type: \(type)"))
        }
    }
}

/// @spec AGENT-5.2
/// While a CLI worktree-creation operation is retained, the application shall expose exactly one pending, ready, or failed state by operation ID, together with the canonical worktree path used as its stable messaging address.
public enum WorktreeCreateState: String, Codable, Sendable, Equatable {
    case pending
    case ready
    case failed
}

/// Snapshot returned while a CLI-created worktree moves through Git,
/// discovery, terminal creation, and optional agent launch. The operation ID
/// lets the CLI poll without holding the serial control socket open while Git
/// hooks run.
public struct WorktreeCreateStatus: Codable, Sendable, Equatable {
    public let operationID: String
    public let state: WorktreeCreateState
    public let worktreePath: String
    public let messageAddress: String
    public let error: String?
    public var progress: WorktreeCreationProgress?

    public init(
        operationID: String,
        state: WorktreeCreateState,
        worktreePath: String,
        messageAddress: String,
        error: String? = nil,
        progress: WorktreeCreationProgress? = nil
    ) {
        self.operationID = operationID
        self.state = state
        self.worktreePath = worktreePath
        self.messageAddress = messageAddress
        self.error = error
        self.progress = progress
    }

    enum CodingKeys: String, CodingKey {
        case state, error, progress
        case operationID = "operation_id"
        case worktreePath = "worktree_path"
        case messageAddress = "message_address"
    }
}

public enum WorktreeRemoveState: String, Codable, Sendable, Equatable {
    case pending
    case removed
    case failed
}

/// Snapshot returned while a CLI-requested worktree removal moves through
/// Git, terminal teardown, and model cleanup.
public struct WorktreeRemoveStatus: Codable, Sendable, Equatable {
    public let operationID: String
    public let state: WorktreeRemoveState
    public let worktreePath: String
    public let error: String?
    public let forceAllowed: Bool
    public let shortStatus: String?
    /// Detached processes that the removal left running. Nil from apps that don't look for them.
    public let remainingProcesses: [DetachedProcess]?

    public init(
        operationID: String,
        state: WorktreeRemoveState,
        worktreePath: String,
        error: String? = nil,
        forceAllowed: Bool = false,
        shortStatus: String? = nil,
        remainingProcesses: [DetachedProcess]? = nil
    ) {
        self.operationID = operationID
        self.state = state
        self.worktreePath = worktreePath
        self.error = error
        self.forceAllowed = forceAllowed
        self.shortStatus = shortStatus
        self.remainingProcesses = remainingProcesses
    }

    enum CodingKeys: String, CodingKey {
        case state, error
        case operationID = "operation_id"
        case worktreePath = "worktree_path"
        case forceAllowed = "force_allowed"
        case shortStatus = "short_status"
        case remainingProcesses = "remaining_processes"
    }
}

/// Structured preflight verdict returned by `graftty worktree remove --dry-run`
/// without waking processes or deleting files.
public struct WorktreeRemoveDryRunResult: Codable, Sendable, Equatable {
    public let worktreePath: String
    public let wouldRemove: Bool
    public let blockers: [String]
    public let isDirty: Bool
    public let shortStatus: String?
    public let isPinned: Bool
    public let isMerged: Bool?
    public let activeAgentCount: Int
    public let forceAllowed: Bool
    /// Processes that the removal would leave running. Nil from apps that don't look for them.
    public let detachedProcesses: [DetachedProcess]?

    public init(
        worktreePath: String,
        wouldRemove: Bool,
        blockers: [String],
        isDirty: Bool,
        shortStatus: String? = nil,
        isPinned: Bool,
        isMerged: Bool? = nil,
        activeAgentCount: Int = 0,
        forceAllowed: Bool = false,
        detachedProcesses: [DetachedProcess]? = nil
    ) {
        self.worktreePath = worktreePath
        self.wouldRemove = wouldRemove
        self.blockers = blockers
        self.isDirty = isDirty
        self.shortStatus = shortStatus
        self.isPinned = isPinned
        self.isMerged = isMerged
        self.activeAgentCount = activeAgentCount
        self.forceAllowed = forceAllowed
        self.detachedProcesses = detachedProcesses
    }

    enum CodingKeys: String, CodingKey {
        case blockers
        case worktreePath = "worktree_path"
        case wouldRemove = "would_remove"
        case isDirty = "is_dirty"
        case shortStatus = "short_status"
        case isPinned = "is_pinned"
        case isMerged = "is_merged"
        case activeAgentCount = "active_agent_count"
        case forceAllowed = "force_allowed"
        case detachedProcesses = "detached_processes"
    }
}

/// One row in the response to a `listPanes` request. `id` is the 1-based
/// pane number within the worktree's split tree (see design spec). `title`
/// is the pane's OSC-0/OSC-2-reported title if any, otherwise nil.
public struct PaneInfo: Codable, Sendable, Equatable {
    public let id: Int
    public let title: String?
    public let focused: Bool

    public init(id: Int, title: String?, focused: Bool) {
        self.id = id
        self.title = title
        self.focused = focused
    }

    /// Row produced by `graftty pane list` for this pane. Extracted
    /// from the CLI so it's unit-testable without a running server.
    /// ATTN-1.11: id is right-padded to width 3 for typical layouts,
    /// but a single separator space is always inserted before the
    /// title regardless of id width — so pane IDs ≥ 100 don't collide
    /// visually with their title.
    ///
    /// A whitespace-only title is treated the same as nil / empty so
    /// the row clips cleanly; contentful titles with surrounding
    /// whitespace are preserved verbatim. Mirrors `PaneTitle.display`'s
    /// LAYOUT-2.14 behaviour for the `pane list` output surface.
    public func formattedLine() -> String {
        let marker = focused ? "*" : " "
        let idStr = String(id)
        let minWidth = 3
        let padLen = max(0, minWidth - idStr.count)
        let padding = String(repeating: " ", count: padLen)
        let renderedTitle: String? = {
            guard let title, !title.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return title
        }()
        guard let renderedTitle else {
            return "\(marker) \(idStr)"
        }
        return "\(marker) \(idStr)\(padding) \(renderedTitle)"
    }
}

/// One observed top-level runtime nested beneath a worktree in `team list`.
/// The optional pane is the final hierarchy level; native sessions discovered
/// outside a mounted Graftty pane may legitimately omit it.
public struct TeamListAgent: Codable, Sendable, Equatable {
    /// "review" indicates a host inbox. It does not establish runtime presence.
    public var delivery: String?
    public let id: String
    public let address: String
    public let runtime: TeamHookRuntime
    public let displayName: String?
    public let isReachable: Bool
    public let paneSessionName: String?

    public init(
        id: String,
        address: String,
        runtime: TeamHookRuntime,
        displayName: String?,
        isReachable: Bool,
        paneSessionName: String?
    ) {
        self.id = id
        self.address = address
        self.runtime = runtime
        self.displayName = displayName
        self.isReachable = isReachable
        self.paneSessionName = paneSessionName
    }

    enum CodingKeys: String, CodingKey {
        case id, address, runtime, delivery
        case displayName = "display_name"
        case isReachable = "is_reachable"
        case paneSessionName = "pane_session_name"
    }
}

public struct TeamListMember: Codable, Sendable, Equatable {
    public let name: String
    public let branch: String
    public let worktreePath: String
    public let isMainWorktree: Bool
    public let isRunning: Bool
    public internal(set) var agents: [TeamListAgent]
    public let projectPath: String?
    public let projectName: String?
    public let worktreeName: String?
    public let reviewReference: String?

    public init(
        name: String,
        branch: String,
        worktreePath: String,
        isMainWorktree: Bool,
        isRunning: Bool,
        agents: [TeamListAgent] = [],
        projectPath: String? = nil,
        projectName: String? = nil,
        worktreeName: String? = nil,
        reviewReference: String? = nil
    ) {
        self.name = name
        self.branch = branch
        self.worktreePath = worktreePath
        self.isMainWorktree = isMainWorktree
        self.isRunning = isRunning
        self.agents = agents
        self.projectPath = projectPath
        self.projectName = projectName
        self.worktreeName = worktreeName
        self.reviewReference = reviewReference
    }

    enum CodingKeys: String, CodingKey {
        case name, branch, agents
        case worktreePath = "worktree_path"
        case isMainWorktree = "is_main_worktree"
        case isRunning = "is_running"
        case projectPath = "project_path"
        case projectName = "project_name"
        case worktreeName = "worktree_name"
        case reviewReference = "review_reference"
    }

    private enum LegacyCodingKeys: String, CodingKey {
        case role
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let isMainWorktree: Bool
        if let value = try container.decodeIfPresent(Bool.self, forKey: .isMainWorktree) {
            isMainWorktree = value
        } else {
            let legacy = try decoder.container(keyedBy: LegacyCodingKeys.self)
            let role = try legacy.decode(String.self, forKey: .role)
            switch role {
            case "lead":
                isMainWorktree = true
            case "coworker":
                isMainWorktree = false
            default:
                throw DecodingError.dataCorruptedError(
                    forKey: .role,
                    in: legacy,
                    debugDescription: "Unknown legacy team member role: \(role)"
                )
            }
        }

        self.init(
            name: try container.decode(String.self, forKey: .name),
            branch: try container.decode(String.self, forKey: .branch),
            worktreePath: try container.decode(String.self, forKey: .worktreePath),
            isMainWorktree: isMainWorktree,
            isRunning: try container.decode(Bool.self, forKey: .isRunning),
            agents: try container.decodeIfPresent([TeamListAgent].self, forKey: .agents) ?? [],
            projectPath: try container.decodeIfPresent(String.self, forKey: .projectPath),
            projectName: try container.decodeIfPresent(String.self, forKey: .projectName),
            worktreeName: try container.decodeIfPresent(String.self, forKey: .worktreeName),
            reviewReference: try container.decodeIfPresent(String.self, forKey: .reviewReference)
        )
    }
}

/// Stable JSON document emitted by `graftty team list --json` and
/// `graftty team members --json`.
///
/// @spec TEAM-4.6
/// When a team member-list command is invoked with `--json`, the CLI shall
/// emit a Codable document with `team` and `members`, using the existing
/// snake_case `TeamListMember` wire keys rather than human-formatted rows.
public struct TeamListDocument: Codable, Sendable, Equatable {
    public let team: String
    public let members: [TeamListMember]

    public init(team: String, members: [TeamListMember]) {
        self.team = team
        self.members = members
    }
}

/// Reply sent from the app back to the CLI after a request-style
/// `NotificationMessage`. `ok` covers successful one-way commands;
/// `error` carries a human-readable failure; `serverBusy` is a reserved,
/// machine-readable transport signal that remains an ordinary error for
/// older clients;
/// `paneList` is the response to `listPanes`; `teamList` is the response to `teamList`.
public enum ResponseMessage: Sendable, Equatable {
    public static let serverBusyCode = "graftty.control-socket.busy.v1"
    public static let serverBusyMessage =
        "Control socket is busy; retry the command."

    case linuxSetupIdentity(LinuxHostTrustRequest)
    case mcpProxy(MCPProxyResponse)
    case gitRelay(GitRelayResponse)
    case mcpConnections([MCPConnectionStatus])
    case hostFile(HostFileReply)
    case agentSkills(RemoteSkillTransferStatus)
    case compute(ComputeReply)
    case placement(HostPlacementRecord)
    case remoteHosts([RemoteMacConnectionSummary])
    case ok
    case error(String)
    case serverBusy
    case paneList([PaneInfo])
    case worktreeQueue(WorktreeQueue?)
    case paneShow(String)
    case teamList(teamName: String, members: [TeamListMember])
    case teamHookOutput(String)
    case teamInbox(messages: [TeamInboxMessage], nextBeforeID: String?, nextAfterID: String?, snapshotThroughID: String?)
    case worktreeCreate(WorktreeCreateStatus)
    case worktreeCreateRetry(operationID: String)
    case worktreeSetupPending(operationID: String)
    case worktreeStatusUnavailable(operationID: String, message: String)
    case worktreeRemove(WorktreeRemoveStatus)
    case worktreeRemoveDryRun(WorktreeRemoveDryRunResult)
    /// `ControlCapability` raw values; unknown names from a newer app are kept.
    case capabilities([String])
    case agents([AgentControlRecord])
    case chatPermission(ChatPermissionState)
    case worktreeList(WorktreeListResult)
    case worktreeContext(WorktreeContextShowResult)
    case attentionList([AttentionListItem])
}

public extension ResponseMessage {
    /// The `type` tag this response carries on the wire.
    var wireType: String {
        switch self {
        case .mcpConnections: "mcp_connections"
        case .mcpProxy: "mcp_proxy"
        case .gitRelay: "git_relay"
        case .hostFile: "host_file"
        case .agentSkills: "agent_skills"
        case .compute: "compute"
        case .placement: "placement"
        case .remoteHosts: "remote_hosts"
        case .linuxSetupIdentity: "linux_setup_identity"
        case .ok: "ok"
        case .error, .serverBusy, .worktreeStatusUnavailable: "error"
        case .paneList: "pane_list"
        case .worktreeQueue: "worktree_queue"
        case .paneShow: "pane_show"
        case .teamList: "team_list"
        case .teamHookOutput: "team_hook_output"
        case .teamInbox: "team_inbox"
        case .worktreeCreate: "worktree_create"
        case .worktreeCreateRetry, .worktreeSetupPending: "worktree_create_retry"
        case .worktreeRemove: "worktree_remove"
        case .worktreeRemoveDryRun: "worktree_remove_dry_run"
        case .capabilities: "capabilities"
        case .agents: "agents"
        case .chatPermission: "chat_permission"
        case .worktreeList: "worktree_list"
        case .worktreeContext: "worktree_context"
        case .attentionList: "attention_list"
        }
    }
}

extension ResponseMessage: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, code, message, panes, output, messages, text, operation, result, identity, capabilities, hosts, compute, placement, hostFile, agentSkills, mcpProxy, mcpConnections, gitRelay
        case operationID = "operation_id"
        case teamName = "team_name"
        case members, agents, state
        case nextBeforeID = "next_before_id"
        case nextAfterID = "next_after_id"
        case snapshotThroughID = "snapshot_through_id"
        case worktreeList = "worktree_list"
        case worktreeContext = "worktree_context"
        case attentionItems = "attention_items"
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(wireType, forKey: .type)
        switch self {
        case .mcpConnections(let statuses):
            try container.encode(statuses, forKey: .mcpConnections)
        case .mcpProxy(let response):
            try container.encode(response, forKey: .mcpProxy)
        case .gitRelay(let response):
            try container.encode(response, forKey: .gitRelay)
        case .hostFile(let reply):
            try container.encode(reply, forKey: .hostFile)
        case .agentSkills(let status):
            try container.encode(status, forKey: .agentSkills)
        case .compute(let reply):
            try container.encode(reply, forKey: .compute)
        case .placement(let record):
            try container.encode(record, forKey: .placement)
        case .linuxSetupIdentity(let identity):
            try container.encode(identity, forKey: .identity)
        case .remoteHosts(let hosts):
            try container.encode(hosts, forKey: .hosts)
        case .ok:
            break
        case .error(let message):
            try container.encode(message, forKey: .message)
        case .serverBusy:
            try container.encode(Self.serverBusyCode, forKey: .code)
            try container.encode(Self.serverBusyMessage, forKey: .message)
        case .paneList(let panes):
            try container.encode(panes, forKey: .panes)
        case .worktreeQueue(let queue):
            try container.encodeIfPresent(queue, forKey: .state)
        case .paneShow(let text):
            try container.encode(text, forKey: .text)
        case .teamList(let teamName, let members):
            try container.encode(teamName, forKey: .teamName)
            try container.encode(members, forKey: .members)
        case .teamHookOutput(let output):
            try container.encode(output, forKey: .output)
        case .teamInbox(let messages, let nextBeforeID, let nextAfterID, let snapshotThroughID):
            try container.encode(messages, forKey: .messages)
            try container.encodeIfPresent(nextBeforeID, forKey: .nextBeforeID)
            try container.encodeIfPresent(nextAfterID, forKey: .nextAfterID)
            try container.encodeIfPresent(snapshotThroughID, forKey: .snapshotThroughID)
        case .worktreeCreateRetry(let operationID):
            try container.encode(operationID, forKey: .operationID)
        case .worktreeSetupPending(let operationID):
            try container.encode(operationID, forKey: .operationID)
            try container.encode("pending", forKey: .state)
        case .worktreeStatusUnavailable(let operationID, let message):
            try container.encode(operationID, forKey: .operationID)
            try container.encode("worktree_status_unavailable", forKey: .code)
            try container.encode(message, forKey: .message)
        case .worktreeCreate(let operation):
            try container.encode(operation, forKey: .operation)
        case .worktreeRemove(let operation):
            try container.encode(operation, forKey: .operation)
        case .worktreeRemoveDryRun(let result):
            try container.encode(result, forKey: .result)
        case .agents(let records):
            try container.encode(records, forKey: .agents)
        case .capabilities(let names):
            try container.encode(names, forKey: .capabilities)
        case .chatPermission(let state):
            try container.encode(state, forKey: .state)
        case .worktreeList(let result):
            try container.encode(result, forKey: .worktreeList)
        case .worktreeContext(let result):
            try container.encode(result, forKey: .worktreeContext)
        case .attentionList(let items):
            try container.encode(items, forKey: .attentionItems)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        switch type {
        case "mcp_connections":
            self = .mcpConnections(try container.decode([MCPConnectionStatus].self, forKey: .mcpConnections))
        case "mcp_proxy":
            self = .mcpProxy(try container.decode(MCPProxyResponse.self, forKey: .mcpProxy))
        case "git_relay":
            self = .gitRelay(try container.decode(GitRelayResponse.self, forKey: .gitRelay))
        case "host_file":
            self = .hostFile(try container.decode(HostFileReply.self, forKey: .hostFile))
        case "agent_skills":
            self = .agentSkills(try container.decode(RemoteSkillTransferStatus.self, forKey: .agentSkills))
        case "compute":
            self = .compute(try container.decode(ComputeReply.self, forKey: .compute))
        case "placement":
            self = .placement(try container.decode(HostPlacementRecord.self, forKey: .placement))
        case "linux_setup_identity":
            self = .linuxSetupIdentity(try container.decode(LinuxHostTrustRequest.self, forKey: .identity))
        case "remote_hosts":
            self = .remoteHosts(try container.decode([RemoteMacConnectionSummary].self, forKey: .hosts))
        case "ok":
            self = .ok
        case "error":
            let msg = try container.decode(String.self, forKey: .message)
            let code = try container.decodeIfPresent(String.self, forKey: .code)
            if code == Self.serverBusyCode || msg == Self.serverBusyCode {
                self = .serverBusy
            } else if code == "worktree_status_unavailable" {
                self = .worktreeStatusUnavailable(operationID: try container.decode(String.self, forKey: .operationID), message: msg)
            } else {
                self = .error(msg)
            }
        case "pane_list":
            let panes = try container.decode([PaneInfo].self, forKey: .panes)
            self = .paneList(panes)
        case "worktree_queue":
            self = .worktreeQueue(try container.decodeIfPresent(WorktreeQueue.self, forKey: .state))
        case "pane_show":
            let text = try container.decode(String.self, forKey: .text)
            self = .paneShow(text)
        case "team_list":
            let teamName = try container.decode(String.self, forKey: .teamName)
            let members = try container.decode([TeamListMember].self, forKey: .members)
            self = .teamList(teamName: teamName, members: members)
        case "team_hook_output":
            let output = try container.decode(String.self, forKey: .output)
            self = .teamHookOutput(output)
        case "team_inbox":
            let messages = try container.decode([TeamInboxMessage].self, forKey: .messages)
            let nextBeforeID = try container.decodeIfPresent(String.self, forKey: .nextBeforeID)
            let nextAfterID = try container.decodeIfPresent(String.self, forKey: .nextAfterID)
            let snapshotThroughID = try container.decodeIfPresent(String.self, forKey: .snapshotThroughID)
            self = .teamInbox(messages: messages, nextBeforeID: nextBeforeID, nextAfterID: nextAfterID, snapshotThroughID: snapshotThroughID)
        case "worktree_create_retry":
            let id = try container.decode(String.self, forKey: .operationID)
            self = try container.decodeIfPresent(String.self, forKey: .state) == "pending"
                ? .worktreeSetupPending(operationID: id) : .worktreeCreateRetry(operationID: id)
        case "worktree_create":
            self = .worktreeCreate(
                try container.decode(WorktreeCreateStatus.self, forKey: .operation)
            )
        case "agents":
            self = .agents(try container.decode([AgentControlRecord].self, forKey: .agents))
        case "capabilities":
            self = .capabilities(try container.decode([String].self, forKey: .capabilities))
        case "worktree_remove":
            self = .worktreeRemove(
                try container.decode(WorktreeRemoveStatus.self, forKey: .operation)
            )
        case "worktree_remove_dry_run":
            self = .worktreeRemoveDryRun(
                try container.decode(WorktreeRemoveDryRunResult.self, forKey: .result)
            )
        case "chat_permission":
            self = .chatPermission(try container.decode(ChatPermissionState.self, forKey: .state))
        case "worktree_list":
            self = .worktreeList(try container.decode(WorktreeListResult.self, forKey: .worktreeList))
        case "worktree_context":
            self = .worktreeContext(try container.decode(WorktreeContextShowResult.self, forKey: .worktreeContext))
        case "attention_list":
            self = .attentionList(try container.decode([AttentionListItem].self, forKey: .attentionItems))
        default:
            throw DecodingError.dataCorrupted(.init(codingPath: [CodingKeys.type], debugDescription: "Unknown response type: \(type)"))
        }
    }
}
