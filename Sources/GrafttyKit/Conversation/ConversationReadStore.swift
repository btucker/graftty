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
