import Foundation

extension ConversationView {
    public struct RowPlace: Comparable, Sendable {
        public let request: Int
        public let row: Int

        public static func < (left: Self, right: Self) -> Bool { (left.request, left.row) < (right.request, right.row) }
    }

    /// The row that stands for `rowID` in a read position. A row that moves down would take the
    /// position past what the user has not read, so the row before it stands for it.
    public func readingRowID(for rowID: String) -> String? {
        guard let place = place(ofRow: rowID) else { return nil }
        guard requests[place.request].rows[place.row].canMoveDown else { return rowID }
        let before = requests[..<place.request].flatMap(\.rows) + requests[place.request].rows[..<place.row]
        return before.last { !$0.canMoveDown }?.id
    }

    /// The row that shows a record, also when the record folded into a group of steps.
    public func place(ofRow id: String) -> RowPlace? {
        for request in requests.indices.reversed() {
            if let row = requests[request].rows.lastIndex(where: { $0.id == id || $0.groups(id) }) {
                return .init(request: request, row: row)
            }
        }
        return nil
    }

    /// When the newest dated record up to this row was made.
    public func date(upTo place: RowPlace) -> Date? {
        requests[place.request].rows[...place.row].reversed().lazy.compactMap(\.date).first
    }
}

private extension ConversationRow {
    /// The results do when the agent writes more, and a message when it is held or sent again.
    var canMoveDown: Bool {
        switch content {
        case .results: return true
        case .message(let record):
            guard case .message(let message) = record.body else { return false }
            return switch message.delivery {
            case .sending, .queued, .held, .failed, .unknown: true
            case .sent, .seen, .uncertain: false
            case nil: message.startsNextTurn && record.turnID == nil
            }
        case .steps, .ask, .automatic, .notice, .unknown: return false
        }
    }

    func groups(_ recordID: String) -> Bool {
        guard case .steps(let group) = content else { return false }
        return group.steps.contains { $0.id == recordID } || group.notes.contains { $0.id == recordID }
    }

    var date: Date? {
        switch content {
        case .message(let record), .ask(let record): record.at
        case .steps(let group): group.steps.last?.at
        case .results, .automatic, .notice, .unknown: nil
        }
    }
}
