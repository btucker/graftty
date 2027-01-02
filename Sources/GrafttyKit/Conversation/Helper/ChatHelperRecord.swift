#if os(macOS)
import Foundation
import GrafttyProtocol

/// Tells the app which helpers run, and in which pane.
struct ChatHelperRecord: Codable, Equatable, Sendable {
    let paneSessionName: String
    let process: ChatHelperClaude.Identity

    func write(to stateDirectory: URL, sessionID: String) throws {
        try PrivateFile.write(JSONEncoder().encode(self), to: Self.file(sessionID, in: stateDirectory))
    }

    static func remove(from stateDirectory: URL, sessionID: String) {
        try? FileManager.default.removeItem(at: file(sessionID, in: stateDirectory))
    }

    /// Helpers that run, by session. Nil when the folder can't be read. `known` stands in for a record that can't be read.
    static func running(in stateDirectory: URL, known: [String: ChatHelperRecord] = [:]) -> [String: ChatHelperRecord]? {
        let folder = stateDirectory.appendingPathComponent("chat")
        guard FileManager.default.fileExists(atPath: folder.path) else { return [:] }
        guard let sessions = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        return sessions.reduce(into: [:]) { running, session in
            let file = file(session, in: stateDirectory)
            let written = try? JSONDecoder().decode(Self.self, from: PrivateFile.read(from: file))
            guard let record = written ?? (FileManager.default.fileExists(atPath: file.path) ? known[session] : nil),
                  record.process.isRunning else { return }
            running[session] = record
        }
    }

    private static func file(_ sessionID: String, in stateDirectory: URL) -> URL {
        stateDirectory.appendingPathComponent("chat/\(sessionID)/helper.json")
    }
}
#endif
