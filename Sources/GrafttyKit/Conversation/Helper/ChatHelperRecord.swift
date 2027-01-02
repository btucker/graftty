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

    /// Helpers that run, by session. Nil when the folder can't be read.
    static func running(in stateDirectory: URL) -> [String: ChatHelperRecord]? {
        let folder = stateDirectory.appendingPathComponent("chat")
        guard FileManager.default.fileExists(atPath: folder.path) else { return [:] }
        guard let sessions = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        return sessions.reduce(into: [:]) { running, session in
            guard let data = try? PrivateFile.read(from: file(session, in: stateDirectory)),
                  let record = try? JSONDecoder().decode(Self.self, from: data), record.process.isRunning else { return }
            running[session] = record
        }
    }

    private static func file(_ sessionID: String, in stateDirectory: URL) -> URL {
        stateDirectory.appendingPathComponent("chat/\(sessionID)/helper.json")
    }
}
#endif
