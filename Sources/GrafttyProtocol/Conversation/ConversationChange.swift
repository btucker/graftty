import Foundation

/// What differs from the view before. A nil part did not change.
public struct ConversationChange: Codable, Sendable, Equatable {
    /// A request the view does not have yet goes at its end.
    public var requests: [ConversationRequestChange]
    public var removed: [String]
    public var moments: [ConversationMoment]?
    public var results: [ConversationResult]?
    public var settings: ConversationSettings?

    public init(requests: [ConversationRequestChange] = [], removed: [String] = [], moments: [ConversationMoment]? = nil,
                results: [ConversationResult]? = nil, settings: ConversationSettings? = nil) {
        self.requests = requests
        self.removed = removed
        self.moments = moments
        self.results = results
        self.settings = settings
    }
}

public struct ConversationRequestChange: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public var state: ConversationRequestState
    public var origin: ConversationActor
    public var tasks: [ConversationRecord]
    /// Applied in order.
    public var rows: [ConversationRowChange]

    public init(id: String, state: ConversationRequestState, origin: ConversationActor, tasks: [ConversationRecord] = [],
                rows: [ConversationRowChange] = []) {
        self.id = id
        self.state = state
        self.origin = origin
        self.tasks = tasks
        self.rows = rows
    }
}

public enum ConversationRowChange: Codable, Sendable, Equatable {
    /// Adds the row, or replaces and moves the one with its ID. A nil `after` puts it first.
    case upsert(ConversationRow, after: String?)
    /// Adds to a message whose text is `utf16Offset` units long so far.
    case appendText(rowID: String, utf16Offset: Int, text: String)
    /// Replaces or appends steps of a group. `group` has its counts and notes, and no steps.
    case steps(rowID: String, upserted: [ConversationRecord], group: ConversationStepGroup)
    case remove(rowID: String)
    case unknown(String)
}

extension ConversationView {
    /// Folds a change into the view a client holds. False means that the change
    /// does not fit this view, and the client has to open again without a cursor.
    public mutating func apply(_ change: ConversationChange) -> Bool {
        false
    }
}
