import Foundation
import GrafttyProtocol

/// How far the user has read each conversation, on any device.
public actor ConversationReadStore {
    struct Position: Codable, Sendable, Equatable {
        let rowID: String
        /// Places the row when it is no longer in the conversation.
        let at: Date?
        var savedAt = Date()
    }

    private static let maximumConversations = 1000

    private let file: URL?
    private var positions: [String: Position]?

    /// Without a file, positions last as long as the app.
    public init(file: URL? = nil) {
        self.file = file
    }

    func position(in conversationID: String) -> Position? { load()[conversationID] }

    func save(_ position: Position, in conversationID: String) {
        var positions = load()
        positions[conversationID] = position
        if positions.count > Self.maximumConversations, let oldest = positions.min(by: { $0.value.savedAt < $1.value.savedAt }) {
            positions[oldest.key] = nil
        }
        self.positions = positions
        guard let file, let data = try? JSONEncoder().encode(positions) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    private func load() -> [String: Position] {
        if let positions { return positions }
        let saved = file.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([String: Position].self, from: $0) }
        positions = saved ?? [:]
        return saved ?? [:]
    }
}

extension ConversationView {
    /// The row that shows a record, also when the record folded into a group of steps.
    struct RowPlace: Comparable {
        let request: Int
        let row: Int

        static func < (left: Self, right: Self) -> Bool { (left.request, left.row) < (right.request, right.row) }
    }

    func place(ofRow id: String) -> RowPlace? {
        for request in requests.indices.reversed() {
            if let row = requests[request].rows.lastIndex(where: { $0.id == id || $0.groups(id) }) {
                return .init(request: request, row: row)
            }
        }
        return nil
    }

    /// When the newest dated record up to this row was made.
    func date(upTo place: RowPlace) -> Date? {
        requests[place.request].rows[...place.row].reversed().lazy.compactMap(\.date).first
    }
}

private extension ConversationRow {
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
