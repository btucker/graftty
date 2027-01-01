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

    public init(model: String? = nil, effort: String? = nil, mode: String? = nil,
                models: [ConversationChoice] = [], modes: [ConversationChoice] = [], contextUsed: Double? = nil,
                commands: [AgentChatCommand] = [], terminalOnlyCommands: [AgentChatCommand] = [],
                suggestion: Suggestion? = nil, capabilities: Set<String> = []) {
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
    }
}

public struct ConversationChoice: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String
    public let efforts: [String]

    public init(id: String, label: String, efforts: [String] = []) {
        self.id = id
        self.label = label
        self.efforts = efforts
    }
}
