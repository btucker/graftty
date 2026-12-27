import Foundation
import GrafttyProtocol

/// One provider's live conversation behind an agent tab. `AgentChatHost`
/// keeps one per tab and shares it with every viewer of that tab.
protocol AgentChatBackend: Actor {
    var snapshot: AgentChatSnapshot { get }
    /// A disconnected backend needs replacement even if its conversation is still live.
    var canReuse: Bool { get }
    /// Joins the conversation and loads its history. Throws when the
    /// provider cannot be reached, so the viewer falls back to Terminal.
    func start() async throws
    func subscribe(features: AgentChatFeatures) -> (AgentChatSnapshot, AsyncStream<AgentChatUpdate>)
    func subscribe(features: AgentChatFeatures, resume: AgentChatResumeCursor?) -> AgentChatFeed
    /// Starts one turn for the submission, however often it is retried.
    func submit(_ submission: AgentChatSubmission, features: AgentChatFeatures) async -> AgentChatSubmissionResult
    func cancelQueued(submissionID: String) async -> Bool
    func promoteQueued(submissionID: String, features: AgentChatFeatures) async -> Bool
    func editQueued(submissionID: String, text: String) async -> Bool
    func interrupt() async -> Bool
    /// Answers a request that is still pending. False for one already settled.
    func answer(requestID: String, decision: AgentChatDecision) async -> Bool
    /// Ends the session for every viewer before it returns.
    func stop(reason: String) async
}

extension AgentChatBackend {
    var canReuse: Bool { snapshot.endedReason == nil }

    func subscribe(features: AgentChatFeatures, resume: AgentChatResumeCursor?) -> AgentChatFeed {
        let (snapshot, updates) = subscribe(features: features)
        return .attached(snapshot, updates)
    }
}

enum AgentChatBackendReason {
    static let agentExited = "The agent exited."
    static let conversationChanged = "The agent moved to another conversation. Reopen Chat to continue."
}
