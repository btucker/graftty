import Foundation

/// One request waiting for a person, as a paired iPhone or iPad shows it.
public struct HostApprovalCard: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let title: String
    public let reason: String
    /// What remembering the approval would allow, or the standing terms of an extra compute request.
    public let scope: String?
    public let offersRemember: Bool
    public let rememberByDefault: Bool
    /// The project and worktree that asked, when the Mac could verify them.
    public let source: String?
    /// False once the command gave up. An approval then waits for the agent to run it again.
    public let commandIsWaiting: Bool

    public init(id: UUID, title: String, reason: String, scope: String?, offersRemember: Bool,
                rememberByDefault: Bool, source: String?, commandIsWaiting: Bool) {
        self.id = id
        self.title = title
        self.reason = reason
        self.scope = scope
        self.offersRemember = offersRemember
        self.rememberByDefault = rememberByDefault
        self.source = source
        self.commandIsWaiting = commandIsWaiting
    }
}

public enum HostApprovalDecision: String, Codable, Sendable {
    case deny, once, remember
}

public enum HostApprovalRequest: Codable, Sendable, Equatable {
    case list
    case answer(id: UUID, decision: HostApprovalDecision)

    /// The card expired, or someone already answered it.
    public static let goneCode = "approval-gone"
    public static let goneMessage = "This request expired or was already answered."
    public static let forbiddenCode = "approval-forbidden"
}
