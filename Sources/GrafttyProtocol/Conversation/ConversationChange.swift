import Foundation

/// What differs from the view before. A nil part did not change.
public struct ConversationChange: Codable, Sendable, Equatable {
    /// A request the view does not have yet goes at its end.
    public var requests: [ConversationRequestChange]
    public var removed: [String]
    public var moments: [ConversationMoment]?
    public var results: [ConversationResult]?
    public var settings: ConversationSettings?
    public var isTurnRunning: Bool?
    /// For the page's `readRowID`. It is not part of the view.
    public var readRowID: String?

    public init(requests: [ConversationRequestChange] = [], removed: [String] = [], moments: [ConversationMoment]? = nil,
                results: [ConversationResult]? = nil, settings: ConversationSettings? = nil,
                isTurnRunning: Bool? = nil, readRowID: String? = nil) {
        self.requests = requests
        self.removed = removed
        self.moments = moments
        self.results = results
        self.settings = settings
        self.isTurnRunning = isTurnRunning
        self.readRowID = readRowID
    }
}

public struct ConversationRequestChange: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public var state: ConversationRequestState
    public var failureCause: ConversationFailureCause?
    public var origin: ConversationActor
    public var tasks: [ConversationRecord]
    /// Applied in order.
    public var rows: [ConversationRowChange]

    public init(id: String, state: ConversationRequestState, failureCause: ConversationFailureCause? = nil, origin: ConversationActor,
                tasks: [ConversationRecord] = [], rows: [ConversationRowChange] = []) {
        self.id = id
        self.state = state
        self.failureCause = failureCause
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
    /// Replaces or appends steps and notes of a group. `group` has its counts, the changed notes, and no steps.
    case steps(rowID: String, upserted: [ConversationRecord], group: ConversationStepGroup)
    case remove(rowID: String)
    case unknown(String)
}

extension ConversationView {
    /// Folds a change into the view a client holds. False means that the change
    /// does not fit this view, and the client has to open again without a cursor.
    public mutating func apply(_ change: ConversationChange) -> Bool {
        if !change.removed.isEmpty { requests.removeAll { change.removed.contains($0.id) } }
        for request in change.requests {
            let index: Int
            if let known = requests.lastIndex(where: { $0.id == request.id }) {
                index = known
                requests[index].state = request.state
                requests[index].failureCause = request.failureCause
                requests[index].origin = request.origin
                requests[index].tasks = request.tasks
            } else {
                index = requests.endIndex
                requests.append(.init(id: request.id, state: request.state, failureCause: request.failureCause, origin: request.origin,
                                      tasks: request.tasks, rows: []))
            }
            for row in request.rows where !requests[index].apply(row) { return false }
        }
        if let moments = change.moments { self.moments = moments }
        if let results = change.results { self.results = results }
        if let settings = change.settings { self.settings = settings }
        if let isTurnRunning = change.isTurnRunning { self.isTurnRunning = isTurnRunning }
        return true
    }
}

private extension ConversationRequest {
    mutating func apply(_ change: ConversationRowChange) -> Bool {
        switch change {
        case .upsert(let row, let after):
            if let old = index(of: row.id) { rows.remove(at: old) }
            guard let after else { rows.insert(row, at: 0); return true }
            guard let index = index(of: after) else { return false }
            rows.insert(row, at: index + 1)
        case .appendText(let rowID, let offset, let text):
            guard let index = index(of: rowID), case .message(var record) = rows[index].content,
                  case .message(var message) = record.body, message.text.utf16.count == offset else { return false }
            message.text += text
            record.body = .message(message)
            rows[index].content = .message(record)
        case .steps(let rowID, let upserted, var group):
            guard let index = index(of: rowID), case .steps(let old) = rows[index].content else { return false }
            group.steps = old.steps.upserting(upserted)
            group.notes = old.notes.upserting(group.notes)
            rows[index].content = .steps(group)
        case .remove(let rowID):
            guard let index = index(of: rowID) else { return false }
            rows.remove(at: index)
        case .unknown:
            return false
        }
        return true
    }

    /// Changes are nearly always to the newest rows.
    private func index(of rowID: String) -> Int? { rows.lastIndex { $0.id == rowID } }
}

private extension [ConversationRecord] {
    func upserting(_ records: Self) -> Self {
        var result = self
        for record in records {
            if let known = result.lastIndex(where: { $0.id == record.id }) { result[known] = record } else { result.append(record) }
        }
        return result
    }

    /// What `upserting` needs to turn `old` into this. Nil when it cannot.
    func upserts(since old: Self) -> Self? {
        guard old.count <= count, zip(old, self).allSatisfy({ $0.id == $1.id }) else { return nil }
        return enumerated().filter { $0.offset >= old.count || old[$0.offset] != $0.element }.map(\.element)
    }
}

extension ConversationRequestChange {
    /// What turns `old` into `new`. Nil when they are equal.
    init?(from old: ConversationRequest?, to new: ConversationRequest) {
        let rows = Self.rowChanges(from: old?.rows ?? [], to: new.rows)
        if let old, rows.isEmpty, old.state == new.state, old.failureCause == new.failureCause,
           old.origin == new.origin, old.tasks == new.tasks { return nil }
        self.init(id: new.id, state: new.state, failureCause: new.failureCause, origin: new.origin, tasks: new.tasks, rows: rows)
    }

    private static func rowChanges(from old: [ConversationRow], to new: [ConversationRow]) -> [ConversationRowChange] {
        let kept = Set(new.map(\.id))
        var changes = old.filter { !kept.contains($0.id) }.map { ConversationRowChange.remove(rowID: $0.id) }
        var remaining = old.filter { kept.contains($0.id) }[...]
        var previous: String?
        for row in new {
            // Rows move only down. The ones skipped here are put after the rows they passed.
            if let index = remaining.firstIndex(where: { $0.id == row.id }) {
                let current = remaining[index]
                remaining = remaining[(index + 1)...]
                if current != row { changes.append(smallest(from: current, to: row, after: previous)) }
            } else {
                changes.append(.upsert(row, after: previous))
            }
            previous = row.id
        }
        return changes
    }

    private static func smallest(from old: ConversationRow, to new: ConversationRow, after previous: String?) -> ConversationRowChange {
        switch (old.content, new.content) {
        case (.message(var before), .message(let after)):
            guard case .message(var message) = before.body, case .message(let longer) = after.body,
                  longer.text.utf8.starts(with: message.text.utf8) else { break }
            let offset = message.text.utf16.count
            message.text = longer.text
            before.body = .message(message)
            guard before == after else { break }
            return .appendText(rowID: new.id, utf16Offset: offset, text: String(longer.text.utf16.dropFirst(offset)) ?? "")
        case (.steps(let before), .steps(var after)):
            guard let upserted = after.steps.upserts(since: before.steps), let notes = after.notes.upserts(since: before.notes) else { break }
            after.steps = []
            after.notes = notes
            return .steps(rowID: new.id, upserted: upserted, group: after)
        default:
            break
        }
        return .upsert(new, after: previous)
    }
}
