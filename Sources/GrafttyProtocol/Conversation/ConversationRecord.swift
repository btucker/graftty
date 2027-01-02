import Foundation

/// One typed entry of a conversation, as an agent's connection reports it.
public struct ConversationRecord: Codable, Sendable, Equatable, Identifiable {
    /// Stable across reconnects and restarts. Live events and imported history agree on it.
    public let id: String
    public let turnID: String?
    /// The task, tool or message record that started an automatic turn.
    public let causeID: String?
    public let actor: ConversationActor
    public let at: Date?
    /// Why the turn that this ends failed or was cut off, when the agent reports it.
    public var failureCause: ConversationFailureCause?
    public var body: ConversationBody

    public init(id: String, turnID: String? = nil, causeID: String? = nil, actor: ConversationActor,
                at: Date? = nil, failureCause: ConversationFailureCause? = nil, body: ConversationBody) {
        self.id = id
        self.turnID = turnID
        self.causeID = causeID
        self.actor = actor
        self.at = at
        self.failureCause = failureCause
        self.body = body
    }
}

public enum ConversationActor: Codable, Sendable, Equatable {
    case user, agent
    case subagent(id: String, name: String?)
    case peer(name: String)
    case graftty
    case unknown(String)
}

public enum ConversationBody: Codable, Sendable, Equatable {
    case message(ConversationMessage)
    case step(ConversationStep)
    case ask(ConversationAsk)
    case result(ConversationResult)
    case task(ConversationTask)
    case turn(ConversationTurn)
    case notice(ConversationNotice)
    case unknown(kind: String)
}

public struct ConversationMessage: Codable, Sendable, Equatable {
    public enum Evidence: Codable, Sendable, Equatable {
        case reported, position
        case unknown(String)
    }

    public enum Delivery: Codable, Sendable, Equatable {
        case sending, queued, sent, seen
        /// It waits until the user sends it again, and has no `turnID`. When
        /// that can't be done, `blocked` tells the user why. A connection
        /// reports that it was sent before the turn that takes it starts.
        /// Its history has only the latest state of a message that waits.
        case held(blocked: String?)
        case failed(retrySafe: Bool)
        case uncertain
        case unknown(String)
    }

    public var text: String
    public var isComplete: Bool
    public var submissionID: String?
    public var delivery: Delivery?
    /// The user held it for the next turn. It has no `turnID` until a turn takes it.
    public var startsNextTurn: Bool
    /// Why this is the final answer. Nil while that is not known.
    public var finalAnswer: Evidence?
    /// The names of its files and images, in order.
    public var attachments: [String]
    /// When it goes out by itself. Only a message that is held has it.
    public var waitsUntil: Date?

    public init(text: String, isComplete: Bool = true, submissionID: String? = nil, delivery: Delivery? = nil,
                startsNextTurn: Bool = false, finalAnswer: Evidence? = nil, attachments: [String] = [],
                waitsUntil: Date? = nil) {
        self.text = text
        self.isComplete = isComplete
        self.submissionID = submissionID
        self.delivery = delivery
        self.startsNextTurn = startsNextTurn
        self.finalAnswer = finalAnswer
        self.attachments = attachments
        self.waitsUntil = waitsUntil
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(text: fields.decode(String.self, forKey: .text), isComplete: fields.decode(Bool.self, forKey: .isComplete),
                      submissionID: fields.decodeIfPresent(String.self, forKey: .submissionID),
                      delivery: fields.decodeIfPresent(Delivery.self, forKey: .delivery),
                      startsNextTurn: fields.decode(Bool.self, forKey: .startsNextTurn),
                      finalAnswer: fields.decodeIfPresent(Evidence.self, forKey: .finalAnswer),
                      // Older hosts do not send it.
                      attachments: fields.decodeIfPresent([String].self, forKey: .attachments) ?? [],
                      waitsUntil: fields.decodeIfPresent(Date.self, forKey: .waitsUntil))
    }
}

public struct ConversationStep: Codable, Sendable, Equatable {
    public enum State: Codable, Sendable, Equatable {
        case running
        /// It ended. This claims nothing about success.
        case finished
        case failed, stopped
        case unknown(String)
    }

    public static let maximumOutputTailBytes = 4096

    public let tool: String
    /// The agent's own description. For Graftty's `context_update`, the headline of its history entry, if it has one.
    public var summary: String?
    public var command: String?
    public var folder: String?
    public var paths: [String]
    public var added: Int?
    public var removed: Int?
    public var exitStatus: Int?
    /// The size of the whole output. `ConversationClient.detail` loads it.
    public var outputBytes: Int
    public var outputTail: String
    public var state: State
    /// The agent's own reviewer that approved it without the user.
    public var approvedBy: String?

    public init(tool: String, summary: String? = nil, command: String? = nil, folder: String? = nil,
                paths: [String] = [], added: Int? = nil, removed: Int? = nil, exitStatus: Int? = nil,
                outputBytes: Int = 0, outputTail: String = "", state: State, approvedBy: String? = nil) {
        self.tool = tool
        self.summary = summary
        self.command = command
        self.folder = folder
        self.paths = paths
        self.added = added
        self.removed = removed
        self.exitStatus = exitStatus
        self.outputBytes = outputBytes
        self.outputTail = Self.tail(of: outputTail)
        self.state = state
        self.approvedBy = approvedBy
    }

    private static func tail(of output: String) -> String {
        guard output.utf8.count > maximumOutputTailBytes else { return output }
        var bytes = output.utf8.suffix(maximumOutputTailBytes)
        while let first = bytes.first, first & 0b1100_0000 == 0b1000_0000 { bytes.removeFirst() }
        return String(decoding: bytes, as: UTF8.self)
    }
}

public struct ConversationResult: Codable, Sendable, Equatable {
    public enum Kind: Codable, Sendable, Equatable {
        case files, pullRequest, preview, link
        case unknown(String)
    }

    public let kind: Kind
    public var title: String
    /// What opening it shows. For `.files`, the changed paths, one per line:
    /// an empty target says the worktree was compared and nothing changed.
    public var target: String
    public var added: Int?
    public var removed: Int?
    public var state: String?

    public init(kind: Kind, title: String, target: String, added: Int? = nil, removed: Int? = nil, state: String? = nil) {
        self.kind = kind
        self.title = title
        self.target = target
        self.added = added
        self.removed = removed
        self.state = state
    }
}

public struct ConversationTask: Codable, Sendable, Equatable {
    public let name: String
    public var isRunning: Bool
    public var exitStatus: Int?
    public var canStop: Bool

    public init(name: String, isRunning: Bool, exitStatus: Int? = nil, canStop: Bool = false) {
        self.name = name
        self.isRunning = isRunning
        self.exitStatus = exitStatus
        self.canStop = canStop
    }
}

public enum ConversationTurn: Codable, Sendable, Equatable {
    public enum Reason: Codable, Sendable, Equatable {
        case completed, stopped
        case failed(String)
        case cutOff
        case unknown(String)
    }

    case started
    case ended(Reason)
}

/// A cause that has a next step of its own.
public enum ConversationFailureCause: Codable, Sendable, Equatable {
    case usageLimit(resetsAt: Date?)
    case signedOut, notResponding
    case unknown(String)
}

public struct ConversationNotice: Codable, Sendable, Equatable {
    public let text: String
    public var technicalDetail: String?

    public init(text: String, technicalDetail: String? = nil) {
        self.text = text
        self.technicalDetail = technicalDetail
    }
}
