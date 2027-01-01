import Foundation

/// What an agent's connection emits. A record replaces the one with the same ID.
public enum ConversationEvent: Codable, Sendable, Equatable {
    case record(ConversationRecord)
    case textDelta(id: String, delta: String)
    case settings(ConversationSettings)
    case ended(reason: String)
    case unknown(kind: String)
}
