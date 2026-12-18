#if os(macOS)
import Foundation
import GrafttyProtocol

/// These files live outside provider hooks and the worktree inbox. A local
/// runtime must never consume mail intended for a hosted session.
actor CloudTeamStore {
    private let root: URL

    init(root: URL) { self.root = root }

    private func path(_ id: UUID) -> URL { root.appendingPathComponent(id.uuidString + ".json") }

    private func save(_ rows: [CloudTeamNote], in id: UUID) throws {
        try PrivateFile.write(JSONEncoder().encode(rows), to: path(id))
    }

    func create(_ id: UUID) throws {
        try PrivateFile.ensureDirectory(at: root)
        try save([], in: id)
    }

    func erase(_ id: UUID) throws {
        do { try FileManager.default.removeItem(at: path(id)) }
        catch CocoaError.fileNoSuchFile { return }
    }

    func notes(_ id: UUID) throws -> [CloudTeamNote] {
        try JSONDecoder().decode([CloudTeamNote].self, from: PrivateFile.read(from: path(id)))
    }

    func enqueue(_ note: CloudTeamNote, in id: UUID) throws {
        guard !note.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, note.body.utf8.count <= 16384 else {
            throw ProviderError("Send a nonempty team message of up to 16 KiB.")
        }
        var rows = try notes(id)
        guard rows.count < 32 else { throw ProviderError("The hosted inbox is full. Review pending messages in Cloud Chat.") }
        rows.append(note)
        try save(rows, in: id)
    }

    func claim(_ note: UUID, in id: UUID) throws -> CloudTeamNote {
        var rows = try notes(id)
        guard let index = rows.firstIndex(where: { $0.id == note }), !rows[index].attempted else {
            throw ProviderError("This message was already handled. Refresh the inbox.")
        }
        rows[index].attempted = true
        try save(rows, in: id)
        return rows[index]
    }

    func finish(_ note: UUID, in id: UUID, result: AgentChatSubmissionResult) throws {
        var rows = try notes(id)
        guard let index = rows.firstIndex(where: { $0.id == note }) else { return }
        switch result {
        case .accepted: rows.remove(at: index)
        case .rejected: rows[index].attempted = false
        case .uncertain: return
        }
        try save(rows, in: id)
    }

    func dismiss(_ note: UUID, in id: UUID) throws {
        try save(notes(id).filter { $0.id != note }, in: id)
    }
}
#endif
