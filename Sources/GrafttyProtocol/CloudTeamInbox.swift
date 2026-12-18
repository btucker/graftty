import Foundation

/// The host chooses the destination and constructs the prompt. Paired
/// devices only act on a note ID within their authenticated Cloud Chat.
public enum CloudTeamRequest: Codable, Equatable, Sendable {
    case list
    case deliver(UUID)
    case dismiss(UUID)
}

public enum CloudTeamResponse: Codable, Equatable, Sendable {
    case notes([CloudTeamNote])
    case failure(String)
    case unavailable
}

public struct CloudTeamNote: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let sender: String
    public let body: String
    public let urgent: Bool
    public let createdAt: Date
    /// Persisted before contacting a provider. A crash or a dropped reply
    /// must leave a visible question about delivery, never a fresh Send button.
    public package(set) var attempted: Bool

    public init(sender: String, body: String, urgent: Bool) {
        self.id = UUID()
        self.sender = sender
        self.body = body
        self.urgent = urgent
        self.createdAt = Date()
        self.attempted = false
    }
}
