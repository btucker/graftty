import Foundation

/// What a cloud agent is doing, whichever provider runs it.
public enum CloudAgentPhase: String, Codable, Sendable, Hashable {
    case working, needsApproval, budgetReached, finished, ended
}
