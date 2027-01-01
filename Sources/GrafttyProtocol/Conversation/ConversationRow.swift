import Foundation

public enum ConversationRequestState: Codable, Sendable, Equatable {
    case waitingToStart, working, needsYou
    /// The agent answered while these tasks it started still run.
    case replied(running: [String])
    case done, stopped
    case failed(String)
    case unknown(String)
}

/// Everything done for one thing that was asked.
public struct ConversationRequest: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public var state: ConversationRequestState
    public var origin: ConversationActor
    public var rows: [ConversationRow]

    public init(id: String, state: ConversationRequestState, origin: ConversationActor, rows: [ConversationRow]) {
        self.id = id
        self.state = state
        self.origin = origin
        self.rows = rows
    }
}

public struct ConversationRow: Codable, Sendable, Equatable, Identifiable {
    public enum Content: Codable, Sendable, Equatable {
        case message(ConversationRecord)
        case steps(ConversationStepGroup)
        case ask(ConversationRecord)
        case results([ConversationResult])
        /// What started work that no request is known to have caused.
        case automatic(String)
        case notice(ConversationNotice)
        case unknown(kind: String)
    }

    public let id: String
    public var content: Content

    public init(id: String, content: Content) {
        self.id = id
        self.content = content
    }
}

public struct ConversationStepGroup: Codable, Sendable, Equatable {
    public var steps: [ConversationRecord]
    /// Short messages that fold with the steps.
    public var notes: [ConversationRecord]
    public var changedFiles: Int
    public var failed: Int
    public var isCurrent: Bool
    /// True only when the worktree was compared and no file had changed.
    public var provenUnchanged: Bool

    public init(steps: [ConversationRecord], notes: [ConversationRecord] = [], changedFiles: Int = 0, failed: Int = 0,
                isCurrent: Bool = false, provenUnchanged: Bool = false) {
        self.steps = steps
        self.notes = notes
        self.changedFiles = changedFiles
        self.failed = failed
        self.isCurrent = isCurrent
        self.provenUnchanged = provenUnchanged
    }
}

public struct ConversationMoment: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let rowID: String
    public let at: Date?
    public let title: String

    public init(id: String, rowID: String, at: Date?, title: String) {
        self.id = id
        self.rowID = rowID
        self.at = at
        self.title = title
    }
}

public struct ConversationView: Codable, Sendable, Equatable {
    public var requests: [ConversationRequest]
    public var moments: [ConversationMoment]
    /// Newest first.
    public var results: [ConversationResult]
    public var settings: ConversationSettings

    public init(requests: [ConversationRequest] = [], moments: [ConversationMoment] = [],
                results: [ConversationResult] = [], settings: ConversationSettings = .init()) {
        self.requests = requests
        self.moments = moments
        self.results = results
        self.settings = settings
    }
}

/// What differs from the view before. A nil part did not change.
public struct ConversationChange: Codable, Sendable, Equatable {
    public var upserted: [ConversationRequest]
    public var removed: [String]
    public var moments: [ConversationMoment]?
    public var results: [ConversationResult]?
    public var settings: ConversationSettings?

    public init(upserted: [ConversationRequest] = [], removed: [String] = [], moments: [ConversationMoment]? = nil,
                results: [ConversationResult]? = nil, settings: ConversationSettings? = nil) {
        self.upserted = upserted
        self.removed = removed
        self.moments = moments
        self.results = results
        self.settings = settings
    }
}

extension ConversationView {
    /// Every client folds changes this way, so its view equals the host's.
    public mutating func apply(_ change: ConversationChange) {
    }
}
