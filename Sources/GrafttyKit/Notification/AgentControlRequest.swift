import Foundation

public struct AgentControlRequest: Codable, Sendable, Equatable {
    public enum Action: String, Codable, Sendable { case add, list, show, lead, finish, close, resume, capability }
    public var offset: Int?
    public var limit: Int?
    public var detailToken: UUID?
    public var action: Action
    public var callerWorktree: String
    public var callerAgentID: String?
    public var paneSessionName: String?
    public var agentID: String?
    public var assignmentID: UUID?
    public var completionID: UUID?
    public var result: String?
    public var name: String?
    public var worktree: String?
    public var provider: TeamHookRuntime?
    public var model: String?
    public var effort: String?
    public var role: String?
    public var selection: AgentLaunchSelection? {
        AgentLaunchSelection(model: model, effort: effort, role: role)
    }
    public var prompt: String?
    public var parent: String?
    public var status: ManagedAgent.Status?
    public var operationID: String?
    public var base: String?
    public var branch: String?
    public var existing: Bool?
    public var selectTab: Bool?
    public var existingBranchSource: BranchSelection.ExistingSource?
    public var launchOrigin: ManagedAgent.LaunchOrigin?

    public init(action: Action, callerWorktree: String, callerAgentID: String? = nil,
                paneSessionName: String? = nil, agentID: String? = nil, assignmentID: UUID? = nil,
                completionID: UUID? = nil, result: String? = nil, name: String? = nil,
                worktree: String? = nil, provider: TeamHookRuntime? = nil, model: String? = nil,
                effort: String? = nil, role: String? = nil, prompt: String? = nil,
                parent: String? = nil, status: ManagedAgent.Status? = nil, operationID: String? = nil,
                base: String? = nil, branch: String? = nil, existing: Bool? = nil, selectTab: Bool? = nil,
                existingBranchSource: BranchSelection.ExistingSource? = nil,
                launchOrigin: ManagedAgent.LaunchOrigin? = nil) {
        self.action = action; self.callerWorktree = callerWorktree; self.callerAgentID = callerAgentID
        self.paneSessionName = paneSessionName; self.agentID = agentID; self.assignmentID = assignmentID
        self.completionID = completionID; self.result = result; self.name = name; self.worktree = worktree
        self.model = model
        self.effort = effort
        self.role = role
        self.provider = provider; self.prompt = prompt; self.parent = parent; self.status = status
        self.selectTab = selectTab
        self.existingBranchSource = existingBranchSource
        self.launchOrigin = launchOrigin
        self.operationID = operationID; self.base = base; self.branch = branch; self.existing = existing
    }
}

public struct AgentControlRecord: Codable, Sendable, Equatable {
    public let worktree: String
    public let agent: ManagedAgent
    public let operationID: String?
    /// The current one-based pane number for this agent's bound terminal.
    public let paneNumber: Int?
    public var detail: Data?
    public var nextOffset: Int?
    public var detailToken: UUID?
    public init(worktree: String, agent: ManagedAgent, operationID: String? = nil,
                paneNumber: Int? = nil,
                detail: Data? = nil, nextOffset: Int? = nil, detailToken: UUID? = nil) {
        self.worktree = worktree; self.agent = agent; self.operationID = operationID
        self.paneNumber = paneNumber
        self.detail = detail; self.nextOffset = nextOffset
        self.detailToken = detailToken
    }
}
