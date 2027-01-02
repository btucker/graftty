import Foundation

/// @spec REMOTE-13.24
/// While GrafttyMobile views a paired host, the application shall show each
/// saved downstream host's connection state and allow an unavailable
/// downstream host to reconnect from the mobile list.
public struct RemoteMacConnectionSummary: Codable, Sendable, Hashable,
    Identifiable {
    public struct ID: Codable, Sendable, Hashable {
        public let deviceID: RemoteDeviceID
        public let fingerprint: RemoteIdentityFingerprint

        public init(
            deviceID: RemoteDeviceID,
            fingerprint: RemoteIdentityFingerprint
        ) {
            self.deviceID = deviceID
            self.fingerprint = fingerprint
        }
    }

    public enum State: String, Codable, Sendable, Hashable {
        case offline
        case discovered
        case connecting
        case connected
        case failed
        case needsPairing

        public func systemImage(for kind: RemoteDeviceKind?) -> String {
            switch self {
            case .offline: RemoteDeviceKind.hostSymbol(kind)
            case .discovered: "wifi"
            case .connecting: "arrow.triangle.2.circlepath"
            case .connected: "checkmark.circle.fill"
            case .failed: "exclamationmark.triangle"
            case .needsPairing: "key"
            }
        }
    }

    public let deviceID: RemoteDeviceID
    public let fingerprint: RemoteIdentityFingerprint
    public let label: String
    public let kind: RemoteDeviceKind?
    public let lastKnownHost: String?
    public let state: State
    public let resourceObservation: HostResourceObservation?
    public let resourceStatus: String?
    public let computeStatus: String?

    public var id: ID {
        ID(deviceID: deviceID, fingerprint: fingerprint)
    }

    public init(
        deviceID: RemoteDeviceID,
        fingerprint: RemoteIdentityFingerprint,
        label: String,
        lastKnownHost: String?,
        state: State,
        kind: RemoteDeviceKind? = nil,
        resourceObservation: HostResourceObservation? = nil, computeStatus: String? = nil
    ) {
        self.deviceID = deviceID
        self.fingerprint = fingerprint
        self.label = label
        self.kind = kind
        self.lastKnownHost = lastKnownHost
        self.state = state
        self.resourceObservation = state == .connected ? resourceObservation : nil
        self.computeStatus = state == .connected ? computeStatus : nil
        self.resourceStatus = self.resourceObservation.map { $0.isFresh() ? "fresh" : "stale" }
    }
}

public enum RunnerUpdateAction: Codable, Sendable, Equatable {
    case automatic(Bool)
    case checkNow
}

public struct RunnerUpdateStatus: Codable, Sendable, Equatable {
    public enum Phase: String, Codable, Sendable { case idle, checking, waiting, current, failed, updated }
    public let version: String
    public let automatic: Bool
    public let phase: Phase

    public init(version: String, automatic: Bool, phase: Phase) {
        self.version = version
        self.automatic = automatic
        self.phase = phase
    }
}

/// Host appearance and shortcut metadata that mobile clients previously
/// fetched from unauthenticated Web Access HTTP routes. It now rides the
/// mutually-authenticated worktree-management SSH subsystem with the rest of
/// the mobile control plane.
public struct RemoteHostPresentation: Codable, Sendable, Equatable {
    public let runnerUpdate: RunnerUpdateStatus?
    public let ghosttyConfig: String
    public let keybindings: GhosttyKeybindingsResponse

    public init(
        ghosttyConfig: String,
        keybindings: GhosttyKeybindingsResponse,
        runnerUpdate: RunnerUpdateStatus? = nil
    ) {
        self.runnerUpdate = runnerUpdate
        self.ghosttyConfig = ghosttyConfig
        self.keybindings = keybindings
    }
}

/// Repository and branch metadata used by both the native and Mobile
/// Add Worktree flows. Identifiers are opaque round-trip tokens; clients
/// must never infer filesystem paths from them.
public struct RemoteRepositoryInfo: Codable, Sendable, Hashable {
    public struct DefaultBranchStatus: Codable, Sendable, Hashable {
        public let branchName: String
        public let remoteRef: String
        public let behindCount: Int

        public init(branchName: String, remoteRef: String, behindCount: Int) {
            self.branchName = branchName
            self.remoteRef = remoteRef
            self.behindCount = behindCount
        }
    }

    public struct Branch: Codable, Sendable, Hashable {
        public enum Source: String, Codable, Sendable, Hashable {
            case local
            case remoteOnly = "remote_only"
            /// Resolve the exact local or origin-tracking ref on the owning
            /// Mac. Used when a free-form client has no fresh branch snapshot.
            case automatic
        }

        public struct PullRequest: Codable, Sendable, Hashable {
            public let number: Int
            public let title: String

            public init(number: Int, title: String) {
                self.number = number
                self.title = title
            }
        }

        public let name: String
        public let source: Source
        public let lastCommitDate: Date
        public let mountedWorktreeID: String?
        public let pullRequest: PullRequest?

        public init(
            name: String,
            source: Source,
            lastCommitDate: Date,
            mountedWorktreeID: String?,
            pullRequest: PullRequest?
        ) {
            self.name = name
            self.source = source
            self.lastCommitDate = lastCommitDate
            self.mountedWorktreeID = mountedWorktreeID
            self.pullRequest = pullRequest
        }
    }

    public let id: String
    public let displayName: String
    public let origin: WorktreeOrigin?
    public let defaultBranchStatus: DefaultBranchStatus?
    public let branches: [Branch]
    public var reservedWorktreeNames: [String]?
    /// Normalized git origin. Matches `SidebarProject.originKey`.
    public var originKey: String?
    public var supportsRunnerEnvironment: Bool?
    public var defaultAgentProvider: TeamHookRuntime?
    /// Agent CLIs this host can start. Nil when an older host does not say.
    public var installedAgents: Set<String>?
    public var supportsRunnerClaudeProfile: Bool? = false

    public init(
        id: String,
        displayName: String,
        origin: WorktreeOrigin?,
        defaultBranchStatus: DefaultBranchStatus?,
        branches: [Branch],
        originKey: String? = nil
    ) {
        self.originKey = originKey
        self.id = id
        self.displayName = displayName
        self.origin = origin
        self.defaultBranchStatus = defaultBranchStatus
        self.branches = branches
    }
}

/// Requests on `worktree-management@graftty.dev`.
public enum WorktreeManagementRequest: Sendable, Equatable {
    case compute(ComputeRequest)
    case hostFile(HostFileRequest)
    case hostApproval(HostApprovalRequest)
    case agentSkills(RemoteSkillTransferRequest)
    case placement(HostPlacementRequest)
    case agentModels(provider: String, target: String? = nil)
    case agentCompletions
    case worktreeAgentCompletions(worktreeID: String)
    case agentConversation(worktreeID: String, agentID: String, action: AgentConversationAction)
    case addAgent(worktreeID: String, provider: String?, model: String? = nil, operationID: UUID)
    case openResource(worktreeID: String, request: RemoteOpenRequest)
    /// A nil host ID revokes the calling phone’s Watch grant.
    case watchAccess(hostID: UUID?)
    case tailcatEndpoint
    case wakeOnLAN
    case hostPresentation
    case runnerUpdate(RunnerUpdateAction)
    case listRepositories
    case projectSetup(ProjectSetupAction)
    case setupProject(RemoteProjectSetup)
    case listRemoteMacConnections
    case connectRemoteMac(
        deviceID: RemoteDeviceID,
        fingerprint: RemoteIdentityFingerprint
    )
    case renameRemoteMac(deviceID: RemoteDeviceID, fingerprint: RemoteIdentityFingerprint, name: String)
    case create(repositoryID: String, worktreeName: String, branchName: String, existingSource: RemoteRepositoryInfo.Branch.Source?, launchDefaultAgent: Bool = true, agent: WorktreeAgentConfiguration = .init())
    case pullDefaultBranch(repositoryID: String)
    case open(worktreeID: String)
    case rename(worktreeID: String, name: String)
    case renameByAddress(address: String, name: String)
    /// What the delete confirmation lists. Older hosts answer with an error.
    case deletionPreview(worktreeID: String)
    /// Older hosts ignore `endProcesses` and leave those processes running.
    case delete(worktreeID: String, force: Bool, endProcesses: [DetachedProcess] = [])
    case acknowledge(worktreeID: String, paneID: String?)
    case moveProject(id: String, relativeTo: String, after: Bool)
    case moveWorktree(repositoryID: String, worktreeID: String, relativeTo: String, after: Bool)
    case setWorktreeOrder(repositoryID: String, mode: WorktreeOrderMode)
    case setPinnedRank(repositoryID: String, worktreeID: String, rank: String)
    case setWorktreeQueue(repositoryID: String, worktreeID: String, entryID: UUID, action: WorktreeQueueAction)
    case setWorktreePinned(repositoryID: String, worktreeID: String, isPinned: Bool, rank: String? = nil)
    case setWorktreeAutoTrack(repositoryID: String, worktreeID: String, isEnabled: Bool)
    case setProjectRank(repositoryID: String, rank: String, changedAt: Double)
    case projectIcon(repositoryID: String, revision: String)
    /// A linked worktree's rendered drawing, answered only for the current revision.
    /// When `preferSVG == true`, compatible hosts return compact SVG + hue so
    /// clients render locally; older hosts ignore `preferSVG` and return PNG.
    case worktreeIcon(worktreeID: String, revision: String, preferSVG: Bool? = nil)
    case acknowledgeOccurrence(worktreeID: String, paneID: String?, occurrence: SidebarAttentionOccurrence)
    /// Types `AttentionExplainPrompt` into the pane of an agent that stopped with a question.
    case explainRequest(worktreeID: String, paneID: String)
    /// Types `text` into the pane of an agent stopped on `occurrence`'s question
    /// and submits it; refused once that question changed or cleared.
    /// `sender` is nil for human UI clicks and non-nil for CLI/agent replies so
    /// `WorktreeHistory.UserInput` records `.agent` provenance (`CONTEXT-115`).
    case answerRequest(worktreeID: String, paneID: String, occurrence: SidebarAttentionOccurrence, text: String, sender: String? = nil)
    /// Read the current rendered terminal and recent history without attaching or resizing it.
    case terminalText(worktreeID: String, paneID: String, lines: Int)
    /// Fetch cold worktree detail (history, brief checkpoints, full agent
    /// milestones/results/launchSource, creation output) on demand for `panes-state-v3`.
    case worktreeDetail(worktreeID: String, knownRevision: String? = nil)
}

extension WorktreeManagementRequest: Codable {
    private enum CodingKeys: String, CodingKey {
        case projectSetup, setupProject, compute, hostApproval, openResource, placement, hostFile, agentSkills, agentID, action, conversation, provider, model, target, operationID, launchDefaultAgent, agent
        case type, repositoryID, worktreeID, worktreeName, branchName, name, address,
             existingSource, force, endProcesses, paneID, deviceID, fingerprint, id, relativeTo, after, revision, knownRevision, occurrence, mode, rank, isPinned, isEnabled, entryID, queueAction, changedAt, text, lines, preferSVG, sender
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .terminalText(worktreeID, paneID, lines):
            try c.encode("terminal_text", forKey: .type)
            try c.encode(worktreeID, forKey: .worktreeID)
            try c.encode(paneID, forKey: .paneID)
            try c.encode(lines, forKey: .lines)
        case let .worktreeDetail(worktreeID, knownRevision):
            try c.encode("worktree_detail", forKey: .type)
            try c.encode(worktreeID, forKey: .worktreeID)
            try c.encodeIfPresent(knownRevision, forKey: .knownRevision)
        case let .agentModels(provider, target):
            try c.encode("agent_models", forKey: .type)
            try c.encode(provider, forKey: .provider)
            try c.encodeIfPresent(target, forKey: .target)
        case let .addAgent(worktreeID, provider, model, operationID):
            try c.encode(model == nil ? "add_agent" : "add_agent_with_model", forKey: .type)
            try c.encodeIfPresent(model, forKey: .model)
            try c.encode(worktreeID, forKey: .worktreeID)
            try c.encodeIfPresent(provider, forKey: .provider)
            try c.encode(operationID, forKey: .operationID)
        case .compute(let request):
            try c.encode("compute", forKey: .type)
            try c.encode(request, forKey: .compute)
        case .hostFile(let request):
            try c.encode("host_file", forKey: .type)
            try c.encode(request, forKey: .hostFile)
        case .hostApproval(let request):
            try c.encode("host_approval", forKey: .type)
            try c.encode(request, forKey: .hostApproval)
        case .agentSkills(let request):
            try c.encode("agent_skills", forKey: .type)
            try c.encode(request, forKey: .agentSkills)
        case .projectSetup(let action):
            try c.encode("project_setup_action", forKey: .type)
            try c.encode(action, forKey: .projectSetup)
        case .setupProject(let setup):
            try c.encode("setup_project", forKey: .type)
            try c.encode(setup, forKey: .setupProject)
        case .placement(let request):
            try c.encode("placement", forKey: .type)
            try c.encode(request, forKey: .placement)
        case let .agentConversation(worktreeID, agentID, action):
            try c.encode("agent_conversation", forKey: .type)
            try c.encode(worktreeID, forKey: .worktreeID)
            try c.encode(agentID, forKey: .agentID)
            try c.encode(action, forKey: .action)
        case .agentCompletions:
            try c.encode("agent_completions", forKey: .type)
        case .worktreeAgentCompletions(let worktreeID):
            try c.encode("worktree_agent_completions", forKey: .type)
            try c.encode(worktreeID, forKey: .worktreeID)
        case let .openResource(worktreeID, request):
            try c.encode("open_resource", forKey: .type)
            try c.encode(worktreeID, forKey: .worktreeID)
            try c.encode(request, forKey: .openResource)
        case let .moveProject(id, relativeTo, after):
            try c.encode("move_project", forKey: .type)
            try c.encode(id, forKey: .id)
            try c.encode(relativeTo, forKey: .relativeTo)
            try c.encode(after, forKey: .after)
        case let .moveWorktree(repositoryID, worktreeID, relativeTo, after):
            try c.encode("move_worktree", forKey: .type)
            try c.encode(repositoryID, forKey: .repositoryID)
            try c.encode(worktreeID, forKey: .worktreeID)
            try c.encode(relativeTo, forKey: .relativeTo)
            try c.encode(after, forKey: .after)
        case let .setWorktreeOrder(repositoryID, mode):
            try c.encode("set_worktree_order", forKey: .type)
            try c.encode(repositoryID, forKey: .repositoryID)
            try c.encode(mode, forKey: .mode)
        case let .setPinnedRank(repositoryID, worktreeID, rank):
            try c.encode("set_pinned_rank", forKey: .type)
            try c.encode(repositoryID, forKey: .repositoryID)
            try c.encode(worktreeID, forKey: .worktreeID)
            try c.encode(rank, forKey: .rank)
        case let .setWorktreeQueue(repositoryID, worktreeID, entryID, action):
            try c.encode("set_worktree_queue", forKey: .type)
            try c.encode(repositoryID, forKey: .repositoryID)
            try c.encode(worktreeID, forKey: .worktreeID)
            try c.encode(entryID, forKey: .entryID)
            try c.encode(action, forKey: .queueAction)
        case let .setWorktreePinned(repositoryID, worktreeID, isPinned, rank):
            try c.encode("set_worktree_pinned", forKey: .type)
            try c.encode(repositoryID, forKey: .repositoryID)
            try c.encode(worktreeID, forKey: .worktreeID)
            try c.encode(isPinned, forKey: .isPinned)
            try c.encodeIfPresent(rank, forKey: .rank)
        case let .setWorktreeAutoTrack(repositoryID, worktreeID, isEnabled):
            try c.encode("set_worktree_auto_track", forKey: .type)
            try c.encode(repositoryID, forKey: .repositoryID)
            try c.encode(worktreeID, forKey: .worktreeID)
            try c.encode(isEnabled, forKey: .isEnabled)
        case let .setProjectRank(repositoryID, rank, changedAt):
            try c.encode("set_project_rank", forKey: .type)
            try c.encode(repositoryID, forKey: .repositoryID)
            try c.encode(rank, forKey: .rank)
            try c.encode(changedAt, forKey: .changedAt)
        case let .projectIcon(repositoryID, revision):
            try c.encode("project_icon", forKey: .type)
            try c.encode(repositoryID, forKey: .repositoryID)
            try c.encode(revision, forKey: .revision)
        case let .worktreeIcon(worktreeID, revision, preferSVG):
            try c.encode("worktree_icon", forKey: .type)
            try c.encode(worktreeID, forKey: .worktreeID)
            try c.encode(revision, forKey: .revision)
            try c.encodeIfPresent(preferSVG, forKey: .preferSVG)
        case let .explainRequest(worktreeID, paneID):
            try c.encode("explain_request", forKey: .type)
            try c.encode(worktreeID, forKey: .worktreeID)
            try c.encode(paneID, forKey: .paneID)
        case let .answerRequest(worktreeID, paneID, occurrence, text, sender):
            try c.encode("answer_request", forKey: .type)
            try c.encode(worktreeID, forKey: .worktreeID)
            try c.encode(paneID, forKey: .paneID)
            try c.encode(occurrence, forKey: .occurrence)
            try c.encode(text, forKey: .text)
            try c.encodeIfPresent(sender, forKey: .sender)
        case let .acknowledgeOccurrence(worktreeID, paneID, occurrence):
            try c.encode("acknowledge_occurrence", forKey: .type)
            try c.encode(worktreeID, forKey: .worktreeID)
            try c.encodeIfPresent(paneID, forKey: .paneID)
            try c.encode(occurrence, forKey: .occurrence)
        case .watchAccess(let hostID):
            try c.encode("watch_access", forKey: .type)
            try c.encodeIfPresent(hostID, forKey: .id)
        case .tailcatEndpoint:
            try c.encode("tailcat_endpoint", forKey: .type)
        case .wakeOnLAN:
            try c.encode("wake_on_lan", forKey: .type)
        case .runnerUpdate(let action):
            try c.encode("runner_update", forKey: .type)
            try c.encode(action, forKey: .action)
        case .hostPresentation:
            try c.encode("host_presentation", forKey: .type)
        case .listRepositories:
            try c.encode("list_repositories", forKey: .type)
        case .listRemoteMacConnections:
            try c.encode("list_remote_mac_connections", forKey: .type)
        case let .connectRemoteMac(deviceID, fingerprint):
            try c.encode("connect_remote_mac", forKey: .type)
            try c.encode(deviceID, forKey: .deviceID)
            try c.encode(fingerprint, forKey: .fingerprint)
        case let .renameRemoteMac(deviceID, fingerprint, name):
            try c.encode("rename_remote_mac", forKey: .type)
            try c.encode(deviceID, forKey: .deviceID)
            try c.encode(fingerprint, forKey: .fingerprint)
            try c.encode(name, forKey: .name)
        case let .create(repositoryID, worktreeName, branchName, existingSource, launchDefaultAgent, agent):
            // Older peers ignore unknown fields on `create`. Require them to
            // reject configured launches before they can discard the task.
            guard launchDefaultAgent || agent.model == nil else {
                throw EncodingError.invalidValue(agent, .init(codingPath: encoder.codingPath, debugDescription: "A model requires an agent."))
            }
            var type = "create"
            if launchDefaultAgent {
                if agent.model != nil { type = "create_with_model" }
                else if !agent.promptFiles.isEmpty { type = "create_with_prompt_files" }
                else if !agent.promptImages.isEmpty { type = "create_with_prompt_images" }
                else if agent != .init() { type = "create_with_agent" }
                try c.encode(agent, forKey: .agent)
            }
            try c.encode(type, forKey: .type)
            try c.encode(repositoryID, forKey: .repositoryID)
            try c.encode(worktreeName, forKey: .worktreeName)
            try c.encode(branchName, forKey: .branchName)
            try c.encodeIfPresent(existingSource, forKey: .existingSource)
            try c.encode(launchDefaultAgent, forKey: .launchDefaultAgent)
        case .pullDefaultBranch(let repositoryID):
            try c.encode("pull_default_branch", forKey: .type)
            try c.encode(repositoryID, forKey: .repositoryID)
        case .open(let worktreeID):
            try c.encode("open", forKey: .type)
            try c.encode(worktreeID, forKey: .worktreeID)
        case let .rename(worktreeID, name):
            try c.encode("rename", forKey: .type)
            try c.encode(worktreeID, forKey: .worktreeID)
            try c.encode(name, forKey: .name)
        case let .renameByAddress(address, name):
            try c.encode("rename_by_address", forKey: .type)
            try c.encode(address, forKey: .address)
            try c.encode(name, forKey: .name)
        case .deletionPreview(let worktreeID):
            try c.encode("deletion_preview", forKey: .type)
            try c.encode(worktreeID, forKey: .worktreeID)
        case let .delete(worktreeID, force, endProcesses):
            try c.encode("delete", forKey: .type)
            try c.encode(worktreeID, forKey: .worktreeID)
            try c.encode(force, forKey: .force)
            if !endProcesses.isEmpty { try c.encode(endProcesses, forKey: .endProcesses) }
        case let .acknowledge(worktreeID, paneID):
            try c.encode("acknowledge", forKey: .type)
            try c.encode(worktreeID, forKey: .worktreeID)
            try c.encodeIfPresent(paneID, forKey: .paneID)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let requestType = try c.decode(String.self, forKey: .type)
        switch requestType {
        case "runner_update": self = .runnerUpdate(try c.decode(RunnerUpdateAction.self, forKey: .action))
        case "agent_models":
            self = .agentModels(provider: try c.decode(String.self, forKey: .provider),
                                target: try c.decodeIfPresent(String.self, forKey: .target))
        case "add_agent", "add_agent_with_model":
            self = .addAgent(worktreeID: try c.decode(String.self, forKey: .worktreeID),
                provider: try c.decodeIfPresent(String.self, forKey: .provider),
                model: requestType == "add_agent_with_model"
                    ? try c.decode(String.self, forKey: .model) : nil,
                operationID: try c.decode(UUID.self, forKey: .operationID))
        case "compute": self = .compute(try c.decode(ComputeRequest.self, forKey: .compute))
        case "host_approval":
            self = .hostApproval(try c.decode(HostApprovalRequest.self, forKey: .hostApproval))
        case "host_file": self = .hostFile(try c.decode(HostFileRequest.self, forKey: .hostFile))
        case "agent_skills": self = .agentSkills(try c.decode(RemoteSkillTransferRequest.self, forKey: .agentSkills))
        case "project_setup_action": self = .projectSetup(try c.decode(ProjectSetupAction.self, forKey: .projectSetup))
        case "setup_project": self = .setupProject(try c.decode(RemoteProjectSetup.self, forKey: .setupProject))
        case "placement": self = .placement(try c.decode(HostPlacementRequest.self, forKey: .placement))
        case "agent_conversation":
            self = .agentConversation(worktreeID: try c.decode(String.self, forKey: .worktreeID),
                agentID: try c.decode(String.self, forKey: .agentID), action: try c.decode(AgentConversationAction.self, forKey: .action))
        case "agent_completions": self = .agentCompletions
        case "worktree_agent_completions":
            self = .worktreeAgentCompletions(worktreeID: try c.decode(String.self, forKey: .worktreeID))
        case "open_resource":
            self = .openResource(worktreeID: try c.decode(String.self, forKey: .worktreeID), request: try c.decode(RemoteOpenRequest.self, forKey: .openResource))
        case "move_project":
            self = .moveProject(id: try c.decode(String.self, forKey: .id), relativeTo: try c.decode(String.self, forKey: .relativeTo), after: try c.decode(Bool.self, forKey: .after))
        case "move_worktree":
            self = .moveWorktree(repositoryID: try c.decode(String.self, forKey: .repositoryID), worktreeID: try c.decode(String.self, forKey: .worktreeID), relativeTo: try c.decode(String.self, forKey: .relativeTo), after: try c.decode(Bool.self, forKey: .after))
        case "set_worktree_order":
            self = .setWorktreeOrder(repositoryID: try c.decode(String.self, forKey: .repositoryID), mode: try c.decode(WorktreeOrderMode.self, forKey: .mode))
        case "set_pinned_rank":
            self = .setPinnedRank(repositoryID: try c.decode(String.self, forKey: .repositoryID), worktreeID: try c.decode(String.self, forKey: .worktreeID), rank: try c.decode(String.self, forKey: .rank))
        case "set_worktree_queue":
            self = .setWorktreeQueue(repositoryID: try c.decode(String.self, forKey: .repositoryID),
                                     worktreeID: try c.decode(String.self, forKey: .worktreeID),
                                     entryID: try c.decode(UUID.self, forKey: .entryID),
                                     action: try c.decode(WorktreeQueueAction.self, forKey: .queueAction))
        case "set_worktree_pinned":
            self = .setWorktreePinned(
                repositoryID: try c.decode(String.self, forKey: .repositoryID),
                worktreeID: try c.decode(String.self, forKey: .worktreeID),
                isPinned: try c.decode(Bool.self, forKey: .isPinned),
                rank: try c.decodeIfPresent(String.self, forKey: .rank)
            )
        case "set_worktree_auto_track":
            self = .setWorktreeAutoTrack(repositoryID: try c.decode(String.self, forKey: .repositoryID),
                                         worktreeID: try c.decode(String.self, forKey: .worktreeID),
                                         isEnabled: try c.decode(Bool.self, forKey: .isEnabled))
        case "set_project_rank":
            self = .setProjectRank(repositoryID: try c.decode(String.self, forKey: .repositoryID), rank: try c.decode(String.self, forKey: .rank), changedAt: try c.decode(Double.self, forKey: .changedAt))
        case "worktree_icon":
            self = .worktreeIcon(
                worktreeID: try c.decode(String.self, forKey: .worktreeID),
                revision: try c.decode(String.self, forKey: .revision),
                preferSVG: try c.decodeIfPresent(Bool.self, forKey: .preferSVG)
            )
        case "project_icon":
            self = .projectIcon(repositoryID: try c.decode(String.self, forKey: .repositoryID), revision: try c.decode(String.self, forKey: .revision))
        case "acknowledge_occurrence":
            self = .acknowledgeOccurrence(worktreeID: try c.decode(String.self, forKey: .worktreeID), paneID: try c.decodeIfPresent(String.self, forKey: .paneID), occurrence: try c.decode(SidebarAttentionOccurrence.self, forKey: .occurrence))
        case "explain_request":
            self = .explainRequest(worktreeID: try c.decode(String.self, forKey: .worktreeID),
                                   paneID: try c.decode(String.self, forKey: .paneID))
        case "terminal_text":
            self = .terminalText(worktreeID: try c.decode(String.self, forKey: .worktreeID),
                                 paneID: try c.decode(String.self, forKey: .paneID),
                                 lines: try c.decode(Int.self, forKey: .lines))
        case "worktree_detail":
            self = .worktreeDetail(worktreeID: try c.decode(String.self, forKey: .worktreeID),
                                   knownRevision: try c.decodeIfPresent(String.self, forKey: .knownRevision))
        case "answer_request":
            self = .answerRequest(worktreeID: try c.decode(String.self, forKey: .worktreeID),
                                  paneID: try c.decode(String.self, forKey: .paneID),
                                  occurrence: try c.decode(SidebarAttentionOccurrence.self, forKey: .occurrence),
                                  text: try c.decode(String.self, forKey: .text),
                                  sender: try c.decodeIfPresent(String.self, forKey: .sender))
        case "watch_access":
            self = .watchAccess(hostID: try c.decodeIfPresent(UUID.self, forKey: .id))
        case "tailcat_endpoint":
            self = .tailcatEndpoint
        case "wake_on_lan":
            self = .wakeOnLAN
        case "host_presentation":
            self = .hostPresentation
        case "list_repositories":
            self = .listRepositories
        case "list_remote_mac_connections":
            self = .listRemoteMacConnections
        case "connect_remote_mac":
            self = .connectRemoteMac(
                deviceID: try c.decode(RemoteDeviceID.self, forKey: .deviceID),
                fingerprint: try c.decode(
                    RemoteIdentityFingerprint.self,
                    forKey: .fingerprint
                )
            )
        case "rename_remote_mac":
            self = .renameRemoteMac(deviceID: try c.decode(RemoteDeviceID.self, forKey: .deviceID),
                                    fingerprint: try c.decode(RemoteIdentityFingerprint.self, forKey: .fingerprint),
                                    name: try c.decode(String.self, forKey: .name))
        case "create", "create_with_model", "create_with_agent", "create_with_prompt_images", "create_with_prompt_files":
            let launch = try c.decodeIfPresent(Bool.self, forKey: .launchDefaultAgent) ?? true
            let agent = try c.decodeIfPresent(WorktreeAgentConfiguration.self, forKey: .agent) ?? .init()
            guard requestType != "create_with_model" || (launch && agent.launchAgent && agent.model != nil) else {
                throw DecodingError.dataCorruptedError(forKey: .agent, in: c, debugDescription: "An agent and model are required.")
            }
            self = .create(
                repositoryID: try c.decode(String.self, forKey: .repositoryID),
                worktreeName: try c.decode(String.self, forKey: .worktreeName),
                branchName: try c.decode(String.self, forKey: .branchName),
                existingSource: try c.decodeIfPresent(
                    RemoteRepositoryInfo.Branch.Source.self,
                    forKey: .existingSource
                ),
                launchDefaultAgent: launch, agent: agent
            )
        case "pull_default_branch":
            self = .pullDefaultBranch(
                repositoryID: try c.decode(String.self, forKey: .repositoryID)
            )
        case "open":
            self = .open(
                worktreeID: try c.decode(String.self, forKey: .worktreeID)
            )
        case "rename":
            self = .rename(worktreeID: try c.decode(String.self, forKey: .worktreeID),
                           name: try c.decode(String.self, forKey: .name))
        case "rename_by_address":
            self = .renameByAddress(address: try c.decode(String.self, forKey: .address),
                                    name: try c.decode(String.self, forKey: .name))
        case "deletion_preview":
            self = .deletionPreview(worktreeID: try c.decode(String.self, forKey: .worktreeID))
        case "delete":
            self = .delete(
                worktreeID: try c.decode(String.self, forKey: .worktreeID),
                force: try c.decodeIfPresent(Bool.self, forKey: .force) ?? false,
                endProcesses: try c.decodeIfPresent([DetachedProcess].self, forKey: .endProcesses) ?? []
            )
        case "acknowledge":
            self = .acknowledge(
                worktreeID: try c.decode(String.self, forKey: .worktreeID),
                paneID: try c.decodeIfPresent(String.self, forKey: .paneID)
            )
        case let type:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: c,
                debugDescription: "unknown WorktreeManagementRequest type: \(type)"
            )
        }
    }
}

public enum WorktreeManagementResponse: Sendable, Equatable {
    case projectSetup(ProjectSetupReply)
    case terminalText(String)
    case compute(ComputeReply)
    case hostFile(HostFileReply)
    /// The cards still open, for both listing and answering.
    case hostApprovals([HostApprovalCard])
    case agentSkills(RemoteSkillTransferStatus)
    case placement(HostPlacementRecord)
    case agentModels([String])
    case agentCompletions([AgentCompletionCandidate])
    case agentConversation(AgentConversationDetail)
    case openResource(RemoteOpenResponse)
    case watchAccess(Data)
    case tailcatEndpoint(TailcatEndpoint?)
    case wakeOnLAN(WakeOnLANAdvertisement?)
    case hostPresentation(RemoteHostPresentation)
    case repositories([RemoteRepositoryInfo])
    case remoteMacConnections([RemoteMacConnectionSummary])
    case created(worktreeID: String, paneID: String)
    case deletionPreview(WorktreeDeletionPreview)
    case deleted(dismissed: Bool)
    case icon(Data?)
    case worktreeDetail(WorktreeDetailResult)
    /// Compact validated SVG + hue drawing returned when the client passed
    /// `preferSVG: true` on `.worktreeIcon`.
    case worktreeDrawing(svg: String, hue: Double)
    case ok
    case error(code: String, message: String, forceAllowed: Bool, shortStatus: String?)
}

extension WorktreeManagementResponse: Codable {
    private enum CodingKeys: String, CodingKey {
        case projectSetup, agentCompletions, agentModels, hostApprovals
        case openResource, compute, placement, hostFile, agentSkills, agentID, action, conversation
        case type, watchAccess, endpoint, wakeOnLAN, presentation, repositories, remoteMacConnections,
             worktreeID, paneID, dismissed, code, message, forceAllowed,
             shortStatus, imageData, text, detailResult, svg, hue, deletionPreview
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .projectSetup(let reply):
            try c.encode("project_setup_reply", forKey: .type)
            try c.encode(reply, forKey: .projectSetup)
        case .terminalText(let text):
            try c.encode("terminal_text", forKey: .type)
            try c.encode(text, forKey: .text)
        case .agentConversation(let detail):
            try c.encode("agent_conversation", forKey: .type)
            try c.encode(detail, forKey: .conversation)
        case .compute(let reply):
            try c.encode("compute", forKey: .type)
            try c.encode(reply, forKey: .compute)
        case .hostFile(let reply):
            try c.encode("host_file", forKey: .type)
            try c.encode(reply, forKey: .hostFile)
        case .hostApprovals(let cards):
            try c.encode("host_approvals", forKey: .type)
            try c.encode(cards, forKey: .hostApprovals)
        case .agentSkills(let status):
            try c.encode("agent_skills", forKey: .type)
            try c.encode(status, forKey: .agentSkills)
        case .placement(let record):
            try c.encode("placement", forKey: .type)
            try c.encode(record, forKey: .placement)
        case .agentModels(let models):
            try c.encode("agent_models", forKey: .type)
            try c.encode(models, forKey: .agentModels)
        case .agentCompletions(let candidates):
            try c.encode("agent_completions", forKey: .type)
            try c.encode(candidates, forKey: .agentCompletions)
        case .openResource(let response):
            try c.encode("open_resource", forKey: .type)
            try c.encode(response, forKey: .openResource)
        case .watchAccess(let grant):
            try c.encode("watch_access", forKey: .type)
            try c.encode(grant, forKey: .watchAccess)
        case .tailcatEndpoint(let endpoint):
            try c.encode("tailcat_endpoint", forKey: .type)
            try c.encodeIfPresent(endpoint, forKey: .endpoint)
        case .wakeOnLAN(let advertisement):
            try c.encode("wake_on_lan", forKey: .type)
            try c.encodeIfPresent(advertisement, forKey: .wakeOnLAN)
        case .hostPresentation(let presentation):
            try c.encode("host_presentation", forKey: .type)
            try c.encode(presentation, forKey: .presentation)
        case .repositories(let repositories):
            try c.encode("repositories", forKey: .type)
            try c.encode(repositories, forKey: .repositories)
        case .remoteMacConnections(let connections):
            try c.encode("remote_mac_connections", forKey: .type)
            try c.encode(connections, forKey: .remoteMacConnections)
        case let .created(worktreeID, paneID):
            try c.encode("created", forKey: .type)
            try c.encode(worktreeID, forKey: .worktreeID)
            try c.encode(paneID, forKey: .paneID)
        case .deletionPreview(let preview):
            try c.encode("deletion_preview", forKey: .type)
            try c.encode(preview, forKey: .deletionPreview)
        case .deleted(let dismissed):
            try c.encode("deleted", forKey: .type)
            try c.encode(dismissed, forKey: .dismissed)
        case .icon(let data):
            try c.encode("icon", forKey: .type)
            try c.encodeIfPresent(data, forKey: .imageData)
        case .worktreeDetail(let result):
            try c.encode("worktree_detail", forKey: .type)
            try c.encode(result, forKey: .detailResult)
        case let .worktreeDrawing(svg, hue):
            try c.encode("worktree_drawing", forKey: .type)
            try c.encode(svg, forKey: .svg)
            try c.encode(hue, forKey: .hue)
        case .ok:
            try c.encode("ok", forKey: .type)
        case let .error(code, message, forceAllowed, shortStatus):
            try c.encode("error", forKey: .type)
            try c.encode(code, forKey: .code)
            try c.encode(message, forKey: .message)
            try c.encode(forceAllowed, forKey: .forceAllowed)
            try c.encodeIfPresent(shortStatus, forKey: .shortStatus)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(String.self, forKey: .type) {
        case "project_setup_reply": self = .projectSetup(try c.decode(ProjectSetupReply.self, forKey: .projectSetup))
        case "terminal_text": self = .terminalText(try c.decode(String.self, forKey: .text))
        case "compute": self = .compute(try c.decode(ComputeReply.self, forKey: .compute))
        case "host_approvals":
            self = .hostApprovals(try c.decode([HostApprovalCard].self, forKey: .hostApprovals))
        case "host_file": self = .hostFile(try c.decode(HostFileReply.self, forKey: .hostFile))
        case "agent_skills": self = .agentSkills(try c.decode(RemoteSkillTransferStatus.self, forKey: .agentSkills))
        case "placement": self = .placement(try c.decode(HostPlacementRecord.self, forKey: .placement))
        case "agent_conversation":
            self = .agentConversation(try c.decode(AgentConversationDetail.self, forKey: .conversation))
        case "agent_models": self = .agentModels(try c.decode([String].self, forKey: .agentModels))
        case "agent_completions":
            self = .agentCompletions(try c.decode([AgentCompletionCandidate].self, forKey: .agentCompletions))
        case "open_resource":
            self = .openResource(try c.decode(RemoteOpenResponse.self, forKey: .openResource))
        case "watch_access":
            self = .watchAccess(try c.decode(Data.self, forKey: .watchAccess))
        case "tailcat_endpoint":
            self = .tailcatEndpoint(try c.decodeIfPresent(TailcatEndpoint.self, forKey: .endpoint))
        case "wake_on_lan":
            self = .wakeOnLAN(try c.decodeIfPresent(WakeOnLANAdvertisement.self, forKey: .wakeOnLAN))
        case "host_presentation":
            self = .hostPresentation(
                try c.decode(
                    RemoteHostPresentation.self,
                    forKey: .presentation
                )
            )
        case "repositories":
            self = .repositories(
                try c.decode([RemoteRepositoryInfo].self, forKey: .repositories)
            )
        case "remote_mac_connections":
            self = .remoteMacConnections(
                try c.decode(
                    [RemoteMacConnectionSummary].self,
                    forKey: .remoteMacConnections
                )
            )
        case "created":
            self = .created(
                worktreeID: try c.decode(String.self, forKey: .worktreeID),
                paneID: try c.decode(String.self, forKey: .paneID)
            )
        case "deletion_preview":
            self = .deletionPreview(try c.decode(WorktreeDeletionPreview.self, forKey: .deletionPreview))
        case "deleted":
            self = .deleted(
                dismissed: try c.decodeIfPresent(Bool.self, forKey: .dismissed) ?? false
            )
        case "icon":
            self = .icon(try c.decodeIfPresent(Data.self, forKey: .imageData))
        case "worktree_detail":
            self = .worktreeDetail(try c.decode(WorktreeDetailResult.self, forKey: .detailResult))
        case "worktree_drawing":
            self = .worktreeDrawing(
                svg: try c.decode(String.self, forKey: .svg),
                hue: try c.decode(Double.self, forKey: .hue)
            )
        case "ok":
            self = .ok
        case "error":
            self = .error(
                code: try c.decode(String.self, forKey: .code),
                message: try c.decode(String.self, forKey: .message),
                forceAllowed: try c.decodeIfPresent(Bool.self, forKey: .forceAllowed) ?? false,
                shortStatus: try c.decodeIfPresent(String.self, forKey: .shortStatus)
            )
        case let type:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: c,
                debugDescription: "unknown WorktreeManagementResponse type: \(type)"
            )
        }
    }
}
