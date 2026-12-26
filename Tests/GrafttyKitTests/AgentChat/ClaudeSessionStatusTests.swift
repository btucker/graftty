import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

@Suite("ClaudeSessionStatus")
struct ClaudeSessionStatusTests {
    private let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("claude-sessions-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func write(pid: Int32, _ json: String) throws {
        try Data(json.utf8).write(to: directory.appendingPathComponent("\(pid).json"))
    }

    @Test("@spec AGENT-6.223: While Chat follows a Claude tab, the application shall show the session file's idle, busy, and waiting status as an idle, active, and waiting-on-request turn, and the shell status of a finished turn with background commands still running as idle.")
    func statusMapsToTurnState() throws {
        for (raw, state) in [("idle", AgentChatTurnState.idle), ("busy", .active), ("waiting", .waitingOnRequest), ("shell", .idle)] {
            try write(pid: 41, #"{"pid":41,"sessionId":"s-1","status":"\#(raw)","messagingSocketPath":"/tmp/x","extra":{"a":[1]}}"#)
            let status = try #require(ClaudeSessionStatus.read(pid: 41, in: directory))
            #expect(status.turnState == state)
            #expect(status.sessionID == "s-1")
        }
        try write(pid: 41, #"{"pid":41,"sessionId":"s-1","status":"thinking-hard"}"#)
        #expect(ClaudeSessionStatus.read(pid: 41, in: directory)?.status == .unknown)
        #expect(ClaudeSessionStatus.read(pid: 41, in: directory)?.turnState == .active)
    }

    @Test func findMatchesALiveProcessForTheSession() throws {
        try write(pid: 41, #"{"pid":41,"sessionId":"s-1","status":"idle"}"#)
        try write(pid: 42, #"{"pid":42,"sessionId":"s-2","status":"busy"}"#)
        // A shorter rewrite can leave bytes of the previous row behind.
        try write(pid: 43, #"{"pid":43,"sessionId":"s-3","status":"idle"}}"#)
        try Data("not a row".utf8).write(to: directory.appendingPathComponent("41.key"))

        #expect(ClaudeSessionStatus.find(sessionID: "s-2", in: directory, isAlive: { _ in true })?.pid == 42)
        #expect(ClaudeSessionStatus.find(sessionID: "s-3", in: directory, isAlive: { _ in true })?.status == .idle)
        #expect(ClaudeSessionStatus.find(sessionID: "s-1", in: directory, isAlive: { $0 != 41 }) == nil)
        #expect(ClaudeSessionStatus.find(sessionID: "s-9", in: directory, isAlive: { _ in true }) == nil)
        #expect(ClaudeSessionStatus.read(pid: 99, in: directory) == nil)
    }
}
