import Foundation

/// An optional, chat-only attachment. There is no terminal or pane to control.
public struct CloudSessionInfo: Codable, Sendable, Identifiable, Hashable {
    public static let prefix = "cloud-"
    public let id: String
    public let name: String
    public let connection: String
    /// Display names and access levels only. Excerpts stay out of the sidebar feed.
    public let memory: [String]?
    /// Earlier hosts offered only Claude sessions, which can be steered mid-turn.
    public var allowsSteering: Bool?
    /// Nil when the session does not accept team messages.
    public var teamInboxCount: Int?

    public init(id: String, name: String, connection: String, memory: [String]? = nil, allowsSteering: Bool? = nil) {
        self.id = id
        self.name = name
        self.connection = connection
        self.memory = memory
        self.allowsSteering = allowsSteering
    }
}
