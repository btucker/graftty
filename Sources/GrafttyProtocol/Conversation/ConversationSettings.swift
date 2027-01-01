import Foundation

public struct ConversationSettings: Codable, Sendable, Equatable {
    /// The agent's guess at the user's next message, made after `turnID` ended.
    public struct Suggestion: Codable, Sendable, Equatable {
        public let text: String
        public let turnID: String

        public init(text: String, turnID: String) {
            self.text = text
            self.turnID = turnID
        }
    }

    /// The capability to go on by itself when a usage limit resets.
    public static let continueAfterLimit = "continueAfterLimit"

    public var model: String?
    public var effort: String?
    public var mode: String?
    public var models: [ConversationChoice]
    public var modes: [ConversationChoice]
    /// From 0 to 1.
    public var contextUsed: Double?
    public var commands: [AgentChatCommand]
    public var terminalOnlyCommands: [AgentChatCommand]
    public var suggestion: Suggestion?
    public var capabilities: Set<String>
    /// When the agent goes on by itself, because the user planned that.
    public var continuesAt: Date?

    public init(model: String? = nil, effort: String? = nil, mode: String? = nil,
                models: [ConversationChoice] = [], modes: [ConversationChoice] = [], contextUsed: Double? = nil,
                commands: [AgentChatCommand] = [], terminalOnlyCommands: [AgentChatCommand] = [],
                suggestion: Suggestion? = nil, capabilities: Set<String> = [], continuesAt: Date? = nil) {
        self.model = model
        self.effort = effort
        self.mode = mode
        self.models = models
        self.modes = modes
        self.contextUsed = contextUsed
        self.commands = commands
        self.terminalOnlyCommands = terminalOnlyCommands
        self.suggestion = suggestion
        self.capabilities = capabilities
        self.continuesAt = continuesAt
    }
}

public struct ConversationChoice: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String
    /// The agent's own description.
    public let about: String?
    public let efforts: [String]

    public init(id: String, label: String, about: String? = nil, efforts: [String] = []) {
        self.id = id
        self.label = label
        self.about = about
        self.efforts = efforts
    }
}
