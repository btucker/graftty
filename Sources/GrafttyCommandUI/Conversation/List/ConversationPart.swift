import Foundation
import GrafttyProtocol

/// What the list draws at once: a whole row, or a piece of a large one.
struct ConversationPart: Identifiable, Equatable {
    let id: String
    let row: ConversationRow
    let place: ConversationPartPlace

    init(row: ConversationRow) {
        self.init(row: row, place: .init(rowID: row.id))
    }

    private init(row: ConversationRow, place: ConversationPartPlace) {
        id = row.id
        self.row = row
        self.place = place
    }

    static func parts(of row: ConversationRow, isOpen: Bool) -> [ConversationPart] {
        let pieces: [(ConversationRow.Content, ConversationPartPlace.Join)]
        switch row.content {
        case .message(let record):
            guard record.actor != .user, case .message(var message) = record.body else { return [.init(row: row)] }
            pieces = ConversationMarkdownParts.split(message.text).map { piece in
                var record = record
                message.text = piece.text
                record.body = .message(message)
                return (.message(record), piece.join)
            }
        case .steps(let group) where isOpen:
            pieces = [(row.content, .none)] + stride(from: 0, to: group.steps.count, by: stepsPerPart).map { start in
                (.steps(.init(steps: Array(group.steps[start ..< min(start + stepsPerPart, group.steps.count)]))), .none)
            }
        default:
            return [.init(row: row)]
        }
        guard pieces.count > 1 else { return [.init(row: row)] }
        return pieces.enumerated().map { index, piece in
            // The first part keeps the row's ID, so a message that outgrows one part is not drawn anew.
            .init(row: .init(id: index == 0 ? row.id : "\(row.id)#\(index)", content: piece.0),
                  place: .init(rowID: row.id, index: index, count: pieces.count, join: piece.1))
        }
    }

    private static let stepsPerPart = 20
}

/// Which piece of its row a view draws.
struct ConversationPartPlace: Equatable {
    enum Join: Equatable {
        case none
        case code(above: Bool, below: Bool)
        /// Each column's share of the width, the same in every part of one table.
        case table(widths: [Double], showsHeader: Bool)
    }

    let rowID: String
    var index = 0
    var count = 1
    var join = Join.none
}
