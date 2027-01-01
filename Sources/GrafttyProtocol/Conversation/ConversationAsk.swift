import Foundation

/// A question, plan or approval the agent waits for.
public struct ConversationAsk: Codable, Sendable, Equatable {
    public enum Kind: Codable, Sendable, Equatable {
        case question, plan, approval
        case unknown(String)
    }

    public enum State: Codable, Sendable, Equatable {
        case open
        case answered(summary: String)
        case withdrawn, interrupted
        case unknown(String)
    }

    public let kind: Kind
    public var state: State
    public var why: String?
    public var questions: [AgentChatQuestion]
    public var command: String?
    public var folder: String?
    public var diff: String?
    public var plan: String?
    /// The plan modes the agent offers.
    public var modes: [String]
    /// The exact rule. Nil hides Allow for this session.
    public var sessionRule: String?
    /// By option label.
    public var effects: [String: ConversationEffect]
    public var answerableInChat: Bool

    public init(kind: Kind, state: State = .open, why: String? = nil, questions: [AgentChatQuestion] = [],
                command: String? = nil, folder: String? = nil, diff: String? = nil, plan: String? = nil,
                modes: [String] = [], sessionRule: String? = nil, effects: [String: ConversationEffect] = [:],
                answerableInChat: Bool = true) {
        self.kind = kind
        self.state = state
        self.why = why
        self.questions = questions
        self.command = command
        self.folder = folder
        self.diff = diff
        self.plan = plan
        self.modes = modes
        self.sessionRule = sessionRule
        self.effects = effects
        self.answerableInChat = answerableInChat
    }
}

/// What choosing an option changes, in the agent's words.
public struct ConversationEffect: Codable, Sendable, Equatable {
    public var removes: [String]
    public var keeps: [String]
    public var unchecked: [String]
    public var limits: [String]
    /// Nil when the agent did not say.
    public var isReversible: Bool?

    public init(removes: [String] = [], keeps: [String] = [], unchecked: [String] = [], limits: [String] = [],
                isReversible: Bool? = nil) {
        self.removes = removes
        self.keeps = keeps
        self.unchecked = unchecked
        self.limits = limits
        self.isReversible = isReversible
    }
}
