import Foundation

/// A role an agent reported, with the time it took effect.
public struct AgentRole: Codable, Sendable, Hashable {
    public let text: String
    public let timestamp: Double
    public init(text: String, timestamp: Double) { self.text = text; self.timestamp = timestamp }

    public static let maximumLength = 80

    /// One trimmed line within the length limit, or nil.
    public static func valid(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= maximumLength,
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }) else { return nil }
        return trimmed
    }
}

/// Additive session classification. The legacy pane inventory remains complete.
public struct AgentSessionInfo: Codable, Sendable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let provider: String
    /// Requested at launch. A provider may subsequently switch models.
    public var requestedModel: String?
    public let status: String
    public var sessionName: String?
    public let assignmentID: String?
    public let completionID: String?
    public var result: String?
    public var previousResults: [String]?
    public var retainedSessionName: String?
    public var retainedSlotID: String?
    public var canResume: Bool?
    /// Absent on older hosts. The host validates this snapshot again when the action arrives.
    public var sidebarAction: AgentConversationAction?
    /// Offered independently of Terminate, including before the provider has a conversation ID.
    public var makeLeadAction: AgentConversationAction?
    public var sidebarActions: [AgentConversationAction] { [makeLeadAction, sidebarAction].compactMap { $0 } }
    public enum ExitRecovery: String, Codable, Sendable { case retryTask, resumeConversation, closeOnly }
    public var exitRecovery: ExitRecovery?
    /// An `AgentSessionEnding`. Absent for a running agent and from older hosts.
    public var ending: String?
    /// Whether a viewer that never showed this agent shows its ended page once.
    public var showsEndedPage: Bool {
        AgentSessionEnding.showsPage(ending.flatMap(AgentSessionEnding.init(rawValue:)), recovery: exitRecovery)
    }
    public var transcriptRevision: String?
    public var presentationSessionName: String? { sessionName ?? retainedSessionName }
    /// The status the host recorded, typed; an unrecognised value from a newer host is `.unknown`.
    /// `AgentAssignmentStatus(agent:needsInput:)` additionally folds in process observation.
    public var recordedStatus: AgentAssignmentStatus { AgentAssignmentStatus(rawValue: status) ?? .unknown }
    public var isCompleted: Bool { completionID != nil || recordedStatus == .closed }
    public var failure: String?
    public var processObservation: AgentProcessObservation?
    public var outcome: String?
    public var resultCount: Int?
    public var resultsAreSummaries: Bool?
    /// Graftty launched this agent, as opposed to observing a provider the
    /// user started in an existing shell. Absent from older hosts.
    public var launched: Bool?
    /// The host can show this tab's conversation in Chat. Absent from hosts
    /// that do not serve Chat.
    public var chatAvailable: Bool?
    /// Pins a terminal selection to the same conversation when the tab is rebound.
    public var chatConversationID: String?
    /// The agent in this worktree that started this one. Absent from older hosts.
    public var parentAgentID: String?
    /// One line on what this agent is here to do: its own report, else the
    /// first sentence of the prompt it was launched with.
    public var role: String?
    public var previousRoles: [AgentRole]?
    /// The name of the agent, or of the other worktree, that started this agent.
    public var startedBy: String?
    /// When this agent finished its assignment. Absent from older hosts and for an unfinished agent.
    public var finishedAt: Date?
    /// This agent's latest one-line progress summary (CONTEXT-102). Absent from older hosts.
    public var nowSummary: String?
    /// When `nowSummary` was last reported (timeIntervalSinceReferenceDate). Absent from older hosts.
    public var nowUpdatedAt: Double?
    /// Explicit milestones reported by this agent, oldest first (CONTEXT-102). Absent from older hosts.
    public var milestones: [WorktreeBrief.Checkpoint]?
    /// A name the host made for an agent that was never given one. Absent from older hosts.
    public var suggestedName: String?
    /// Whether this agent owns the worktree's context. Absent from older hosts.
    public var isPrimary: Bool?
    /// Who launched this agent and the user's words that asked for it (CONTEXT-107). Absent from older hosts.
    public var launchSource: AgentLaunchSource?
    /// Facts this agent reported revising or extending, oldest first (CONTEXT-111). Absent from older hosts.
    public var revisions: [ReportedRevision]?
    /// Exact native team agent identity (e.g. `codex-abcdef012345`) when bound. Absent from older hosts.
    public var nativeAgentID: String?

    public init(id: String, name: String, provider: String, status: String, sessionName: String?,
                assignmentID: String? = nil, completionID: String? = nil, result: String? = nil, previousResults: [String]? = nil,
                failure: String? = nil, processObservation: AgentProcessObservation? = nil,
                outcome: String? = nil, resultCount: Int? = nil, resultsAreSummaries: Bool? = nil, retainedSessionName: String? = nil, retainedSlotID: String? = nil,
                canResume: Bool? = nil, transcriptRevision: String? = nil, launched: Bool? = nil,
                chatAvailable: Bool? = nil) {
        self.launched = launched; self.chatAvailable = chatAvailable
        self.retainedSessionName = retainedSessionName; self.retainedSlotID = retainedSlotID
        self.canResume = canResume; self.transcriptRevision = transcriptRevision
        self.failure = failure; self.processObservation = processObservation; self.outcome = outcome
        self.resultCount = resultCount; self.resultsAreSummaries = resultsAreSummaries
        self.id = id; self.name = name; self.provider = provider; self.status = status
        self.previousResults = previousResults
        self.sessionName = sessionName; self.assignmentID = assignmentID; self.completionID = completionID; self.result = result
    }
}
