import Foundation
import GrafttyProtocol

/// One row of `~/.claude/sessions/<pid>.json`, which a running Claude Code
/// process rewrites as its turn state changes.
struct ClaudeSessionStatus: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case idle, busy
        /// A permission dialog is open in the terminal.
        case waiting
        case unknown
    }

    let pid: Int32
    let sessionID: String
    let status: Status
    /// When Claude wrote the row for its process, and when `status` last changed. Older versions omit the second.
    var startedAt: Date?
    var changedAt: Date?

    /// An unknown status counts as a running turn, so Chat does not type
    /// into a terminal it cannot read.
    var turnState: AgentChatTurnState {
        switch status {
        case .idle: .idle
        case .busy, .unknown: .active
        case .waiting: .waitingOnRequest
        }
    }

    private struct Row: Decodable {
        let pid: Int32
        let sessionId: String
        let status: String?
        let startedAt: Double?
        let statusUpdatedAt: Double?
    }

    static func read(pid: Int32, in directory: URL) -> ClaudeSessionStatus? {
        decode(at: directory.appendingPathComponent("\(pid).json"))
    }

    /// The live process running `sessionID`, if any.
    static func find(
        sessionID: String, in directory: URL, isAlive: (Int32) -> Bool
    ) -> ClaudeSessionStatus? {
        rows(in: directory).first { $0.sessionID == sessionID && isAlive($0.pid) }
    }

    static func rows(in directory: URL) -> some Sequence<ClaudeSessionStatus> {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls.lazy.filter { $0.pathExtension == "json" }.compactMap(decode(at:))
    }

    private static func decode(at url: URL) -> ClaudeSessionStatus? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        // Claude rewrites rows in place; only the leading object is current.
        let row = (try? decoder.decode(Row.self, from: data))
            ?? ClaudePeerSessionRegistry.leadingObjectEnd(in: data).flatMap {
                try? decoder.decode(Row.self, from: data.prefix($0))
            }
        guard let row else { return nil }
        let status: Status = switch row.status {
        // `shell`: the turn is over, and a command it started in the background is still running.
        case "idle", "shell": .idle
        case "busy": .busy
        case "waiting": .waiting
        default: .unknown
        }
        return ClaudeSessionStatus(pid: row.pid, sessionID: row.sessionId, status: status,
                                   startedAt: date(row.startedAt), changedAt: date(row.statusUpdatedAt))
    }

    private static func date(_ milliseconds: Double?) -> Date? {
        milliseconds.map { Date(timeIntervalSince1970: $0 / 1000) }
    }
}
