import Foundation

/// Turns an agent's events into requests, rows and states. The owning Mac runs
/// one for each agent, and every device draws its view.
public struct ConversationDeriver: Sendable {
    public private(set) var view = ConversationView()

    public init() {}

    public mutating func apply(_ events: [ConversationEvent]) -> ConversationChange {
        ConversationChange()
    }
}
