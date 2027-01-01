import Foundation

extension ConversationView {
    public struct RowPlace: Comparable, Sendable {
        public let request: Int
        public let row: Int

        public static func < (left: Self, right: Self) -> Bool { (left.request, left.row) < (right.request, right.row) }
    }

    /// The row that stands for `rowID` in a read position. The results move down when the agent
    /// writes more, so the row before them stands for them.
    public func readingRowID(for rowID: String) -> String? {
        guard let place = place(ofRow: rowID) else { return nil }
        guard requests[place.request].rows[place.row].isResults else { return rowID }
        let before = requests[..<place.request].flatMap(\.rows) + requests[place.request].rows[..<place.row]
        return before.last { !$0.isResults }?.id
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
    var isResults: Bool { if case .results = content { true } else { false } }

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
