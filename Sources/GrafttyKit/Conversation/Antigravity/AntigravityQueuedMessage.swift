import Foundation

/// A message that Antigravity keeps until its agent can read it. Antigravity reports its words only as an encoded step.
struct AntigravityQueuedMessage: Equatable {
    private enum Field {
        static let userInput = 19
        static let userResponse = 2, items = 3, media = 9, clientMessageID = 19
        static let itemText = 1
        static let mediaFile = 5
    }

    /// What Antigravity deletes it by.
    let entryID: String
    let message: CodexConversationMessage
    let isForNextTurn: Bool

    var id: String { message.id }

    init?(_ entry: [String: Any]) {
        guard entry["sender"] as? String == "user", let entryID = entry["id"] as? String,
              let payload = (entry["stepPayload"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let input = Self.fields(payload)?[Field.userInput]?.first.flatMap(Self.fields) else { return nil }
        func words(_ data: Data?) -> String? { data.map { String(decoding: $0, as: UTF8.self) } }
        self.entryID = entryID
        let text = words(input[Field.userResponse]?.first)
            ?? (input[Field.items] ?? []).compactMap { words(Self.fields($0)?[Field.itemText]?.first) }.joined(separator: "\n")
        var message = CodexConversationMessage(id: words(input[Field.clientMessageID]?.first) ?? entryID, input: text.isEmpty ? [] : [["type": "text", "text": text]])
        message.images = (input[Field.media] ?? []).map { words(Self.fields($0)?[Field.mediaFile]?.first) ?? "" }
        self.message = message
        isForNextTurn = entry["deliveryStrategy"] as? String == "MESSAGE_DELIVERY_STRATEGY_WHEN_IDLE"
    }

    /// The fields of a protobuf message that have a length, by number.
    private static func fields(_ data: Data) -> [Int: [Data]]? {
        var rest = data[...], fields: [Int: [Data]] = [:]
        func number() -> Int? {
            var value: UInt64 = 0
            for shift in stride(from: UInt64(0), to: 64, by: 7) {
                guard let byte = rest.popFirst() else { return nil }
                value |= UInt64(byte & 0x7f) << shift
                if byte < 0x80 { return Int(exactly: value) }
            }
            return nil
        }
        func bytes(_ count: Int) -> Data? {
            guard count >= 0, count <= rest.count else { return nil }
            defer { rest.removeFirst(count) }
            return Data(rest.prefix(count))
        }
        while !rest.isEmpty {
            guard let tag = number() else { return nil }
            switch tag & 7 {
            case 0: guard skipNumber() else { return nil }
            case 1: guard bytes(8) != nil else { return nil }
            case 2:
                guard let count = number(), let value = bytes(count) else { return nil }
                fields[tag >> 3, default: []].append(value)
            case 5: guard bytes(4) != nil else { return nil }
            default: return nil
            }
        }
        return fields

        /// A negative number is larger than `Int` holds.
        func skipNumber() -> Bool {
            for _ in 0..<10 {
                guard let byte = rest.popFirst() else { return false }
                if byte < 0x80 { return true }
            }
            return false
        }
    }
}
