import Foundation
import GrafttyProtocol

/// Where a conversation opens.
enum ConversationOpening {
    /// The first row that the user has not read and did not write. Nil when nothing is new.
    static func firstNew(in requests: [ConversationRequest], isRead: (String) -> Bool) -> String? {
        requests.lazy.flatMap(\.rows).first { !$0.isOwnMessage && !isRead($0.id) }?.id
    }
}

/// What was on screen while someone was here.
struct ConversationReading {
    private var seen: Set<String> = []
    /// Where the reading of a conversation that was `neverRead` began. Nobody has to go back to what is above it.
    private var beginning: String?

    mutating func saw(_ rowIDs: [String], isUsed: Bool) { if isUsed { seen.formUnion(rowIDs) } }

    /// The rows that became read. The last one is the new reading position. They end before the first row nobody saw,
    /// and begin at the first row not read, or at the first one seen if this conversation was `neverRead`.
    mutating func newlyRead(in requests: [ConversationRequest], neverRead: Bool, isRead: (String) -> Bool) -> [String] {
        let rows = requests.flatMap(\.rows)
        let begun = neverRead ? beginning.flatMap { id in rows.firstIndex { $0.id == id } } : rows.startIndex
        let start = rows[(begun ?? rows.startIndex)...].firstIndex { !isRead($0.id) && (begun == nil ? seen.contains($0.id) : !$0.isOwnMessage) }
        guard let start else { return [] }
        if begun == nil { beginning = rows[start].id }
        return rows[start...].prefix { seen.contains($0.id) || $0.isOwnMessage || isRead($0.id) }.map(\.id)
    }
}

private extension ConversationRow {
    var isOwnMessage: Bool { if case .message(let record) = content { record.actor == .user } else { false } }
}
