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
    /// What the choices change, drawn.
    public var picture: ConversationPicture?

    public init(kind: Kind, state: State = .open, why: String? = nil, questions: [AgentChatQuestion] = [],
                command: String? = nil, folder: String? = nil, diff: String? = nil, plan: String? = nil,
                modes: [String] = [], sessionRule: String? = nil, effects: [String: ConversationEffect] = [:],
                answerableInChat: Bool = true, picture: ConversationPicture? = nil) {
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
        self.picture = picture
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(kind: fields.decode(Kind.self, forKey: .kind), state: fields.decode(State.self, forKey: .state),
                      why: fields.decodeIfPresent(String.self, forKey: .why),
                      questions: fields.decode([AgentChatQuestion].self, forKey: .questions),
                      command: fields.decodeIfPresent(String.self, forKey: .command),
                      folder: fields.decodeIfPresent(String.self, forKey: .folder),
                      diff: fields.decodeIfPresent(String.self, forKey: .diff), plan: fields.decodeIfPresent(String.self, forKey: .plan),
                      modes: fields.decode([String].self, forKey: .modes),
                      sessionRule: fields.decodeIfPresent(String.self, forKey: .sessionRule),
                      effects: fields.decode([String: ConversationEffect].self, forKey: .effects),
                      answerableInChat: fields.decode(Bool.self, forKey: .answerableInChat),
                      // A picture that this version can't read must not take its question with it.
                      picture: try? fields.decodeIfPresent(ConversationPicture.self, forKey: .picture))
    }
}

/// One drawing of today and of what each choice makes of it.
public struct ConversationPicture: Codable, Sendable, Equatable {
    public struct State: Codable, Sendable, Equatable {
        public var title: String
        public var status: String?
        /// True for what is not built, and false for what works today. Nil when the agent did not say.
        public var isPlanned: Bool?
        /// From an agent, so it is checked before it is drawn.
        public var svg: String
        /// The drawing in words.
        public var about: String?

        public init(title: String, status: String? = nil, isPlanned: Bool? = nil, svg: String, about: String? = nil) {
            self.title = title
            self.status = status
            self.isPlanned = isPlanned
            self.svg = svg
            self.about = about
        }
    }

    /// Before a choice is picked.
    public var start: State
    /// By option label.
    public var states: [String: State]

    public init(start: State, states: [String: State] = [:]) {
        self.start = start
        self.states = states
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
