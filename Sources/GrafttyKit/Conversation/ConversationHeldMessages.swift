import Foundation
import GrafttyProtocol

/// The messages of one conversation that only the user's Send may send, on disk.
struct ConversationHeldMessages {
    /// Not private: Swift 6.4.4 crashes when a struct that other files use stores a generic of its private type.
    struct Saved: Codable {
        var held: [ConversationUserMessage] = []
        /// What Graftty put in the queue of the agent. The terminal uses the same queue.
        var queued: [String] = []
    }

    private static let keptAttachments: TimeInterval = 7 * 24 * 60 * 60

    private let directory: URL
    private let store: JSONFileStore<Saved>
    private var saved = Saved()

    init(directory: URL) throws {
        self.directory = directory
        store = JSONFileStore(fileURL: directory.appendingPathComponent("waiting.json"), ownsDirectory: true, posixPermissions: 0o600,
                              readData: { try PrivateFile.read(from: $0) })
        saved = try store.loadMovingAsideCorruptFile() ?? .init()
        removeOldAttachments()
    }

    var held: [ConversationUserMessage] { saved.held }
    var queued: [String] { saved.queued }

    subscript(id: String) -> ConversationUserMessage? { saved.held.first { $0.id == id } }

    func isQueuedByGraftty(_ id: String) -> Bool { saved.queued.contains(id) }

    mutating func willQueue(_ id: String) throws {
        try change { if !$0.queued.contains(id) { $0.queued.append(id) } }
    }

    mutating func hold(_ messages: [ConversationUserMessage]) throws {
        try change { saved in
            for message in messages {
                saved.queued.removeAll { $0 == message.id }
                if let index = saved.held.firstIndex(where: { $0.id == message.id }) { saved.held[index] = message } else { saved.held.append(message) }
            }
        }
    }

    mutating func forget(_ id: String) throws {
        guard self[id] != nil || isQueuedByGraftty(id) else { return }
        try change { saved in
            saved.held.removeAll { $0.id == id }
            saved.queued.removeAll { $0 == id }
        }
    }

    mutating func forgetHeld(_ id: String) throws {
        guard self[id] != nil else { return }
        try change { $0.held.removeAll { $0.id == id } }
    }

    private mutating func change(_ edit: (inout Saved) -> Void) throws {
        var changed = saved
        edit(&changed)
        if changed.held.isEmpty, changed.queued.isEmpty { try store.remove() } else { try store.save(changed) }
        saved = changed
    }

    // MARK: Attachments

    private var attachments: URL { directory.appendingPathComponent("files", isDirectory: true) }

    func keep(files: [AgentChatDocument], images: [Data]) throws -> (files: [String], images: [String]) {
        guard !files.isEmpty || !images.isEmpty else { return ([], []) }
        let folder = attachments.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try PrivateFile.ensureDirectory(at: directory)
        func write(_ data: Data, _ name: String, _ index: Int) throws -> String {
            guard AgentChatDocument.validName(name) else { throw CocoaError(.fileWriteInvalidFileName) }
            let file = folder.appendingPathComponent("\(index)/\(name)")
            try PrivateFile.write(data, to: file)
            return file.path
        }
        return (try files.enumerated().map { try write($1.data, $1.name, $0) },
                try images.enumerated().map { try write($1, "image.png", files.count + $0) })
    }

    private func removeOldAttachments() {
        let manager = FileManager.default, needed = saved.held.flatMap { $0.files + $0.images }
        for folder in (try? manager.contentsOfDirectory(at: attachments, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            guard let changed = try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  -changed.timeIntervalSinceNow > Self.keptAttachments,
                  !needed.contains(where: { $0.contains("/\(folder.lastPathComponent)/") }) else { continue }
            try? manager.removeItem(at: folder)
        }
    }
}
