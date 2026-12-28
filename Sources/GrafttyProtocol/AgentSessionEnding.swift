import Foundation

/// How an agent's assignment ended. Absent while it runs, and in records from before endings were tracked.
public enum AgentSessionEnding: String, Codable, Sendable, Hashable {
    /// The agent delivered its result.
    case finished
    /// The user, or an operation the user asked for, ended it.
    case stopped
    /// The provider reported an ordinary exit or a termination signal.
    case exited
    /// The provider reported an error exit.
    case crashed
    /// The provider never started.
    case launchFailed
    /// No exit was reported. The terminal was absent from the session list, so this is
    /// an inference that a running provider disproves.
    case sessionMissing
    /// The provider ended with an earlier host process. The host restarts its conversation once.
    case hostStopped
    /// The host used its one restart, so only the user can resume.
    case hostRestartAttempted

    /// The notice a worktree shows when its agent ends unexpectedly.
    public static func unexpectedEndNotice(provider: String) -> String { provider + " ended unexpectedly" }

    /// Whether a workspace shows the ended agent's page even if it never showed the agent running.
    /// An agent that was stopped or that finished is never brought back.
    public static func showsPage(_ ending: Self?, recovery: AgentSessionInfo.ExitRecovery?) -> Bool {
        guard let recovery else { return false }
        if recovery == .retryTask { return true }
        switch ending {
        case .exited, .crashed, .sessionMissing, .hostStopped, .hostRestartAttempted: return true
        // A failed launch without a retry was replaced by another agent.
        case .launchFailed: return recovery == .resumeConversation
        case .finished, .stopped, nil: return false
        }
    }
}
