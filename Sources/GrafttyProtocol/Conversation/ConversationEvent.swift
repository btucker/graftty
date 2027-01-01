import Foundation

/// What an agent's connection emits. A record replaces the one with the same ID.
public enum ConversationEvent: Codable, Sendable, Equatable {
    case record(ConversationRecord)
    /// The user took back a message before the agent saw it.
    case removed(id: String)
    case textDelta(id: String, delta: String)
    case settings(ConversationSettings)
    case ended(reason: String)
    /// Sent once, after the history, also when there is none.
    case historyLoaded
    case unknown(kind: String)
}
