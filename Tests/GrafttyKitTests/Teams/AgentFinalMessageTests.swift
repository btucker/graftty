import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@Suite("Full final message of a stopped turn")
struct AgentFinalMessageTests {
    private func record(_ text: String) throws -> Data {
        var data = try JSONSerialization.data(withJSONObject: ["type": "assistant", "uuid": "reply", "sessionId": "session",
            "timestamp": "2026-10-28T18:30:00.000Z",
            "message": ["role": "assistant", "content": [["type": "text", "text": text]]]])
        data.append(0x0A)
        return data
    }

    /// Runs `body` with a capture whose transcript holds one Claude reply.
    private func withCapture(_ text: String, _ body: (AgentResponseCapture, [String: Any]) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("session.jsonl")
        try record(text).write(to: file)
        try body(AgentResponseCapture(handoff: AttentionFileHandoff(rootDirectory: root.appendingPathComponent("handoff"))),
                 ["transcript_path": file.path])
    }

    @Test func finalMessageKeepsLongDesigns() throws {
        try withCapture(String(repeating: "a", count: 10_000)) { capture, payload in
            let message = try #require(try capture.capture(payload: payload, runtime: .claude, worktree: "/task",
                                                           sessionID: "session", turnCompleted: true))
            #expect(message.text.count == 10_000)
            #expect(message.timestamp == 814_905_000)
            var history: [WorktreeHistory.AgentResponse] = []
            try capture.handoff.consumeActivities { if case .response(let event) = $0 { history.append(event.response) } }
            #expect(history.last?.text.count == 4000)
        }
    }

    @Test func finalMessageSurvivesAnEarlierCapture() throws {
        let text = String(repeating: "b", count: 10_000)
        try withCapture(text) { capture, payload in
            #expect(try capture.capture(payload: payload, runtime: .claude, worktree: "/task", sessionID: "session") == nil)
            let message = try capture.capture(payload: payload, runtime: .claude, worktree: "/task",
                                              sessionID: "session", turnCompleted: true)
            #expect(message?.text == text)
        }
    }

    @Test func finalMessageIsBounded() throws {
        try withCapture("a" + String(repeating: "é", count: 50_000)) { capture, payload in
            let message = try #require(try capture.capture(payload: payload, runtime: .claude, worktree: "/task",
                                                           sessionID: "session", turnCompleted: true))
            #expect(message.text.utf8.count == AgentFinalMessage.maximumBytes - 1)
            #expect(message.text.last == "é")
        }
    }

    @Test func stopWithoutMessageDecodes() throws {
        let json = #"{"worktree":"/task","runtime":"claude","stoppedAt":0}"#
        #expect(try JSONDecoder().decode(AttentionFileStopEvent.self, from: Data(json.utf8)).finalMessage == nil)
    }

    /// A message full of escaped characters must not push its question past the event size limit.
    @Test func largestMessageStillDeliversTheStop() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        let message = AgentFinalMessage(text: String(repeating: "\u{1}", count: 100_000), timestamp: 1)
        _ = try handoff.stop(worktree: "/task", agentID: nil, runtime: .claude, sessionID: "session",
                             paneSessionName: nil, stopHookActive: true, finalMessage: message)
        var stops: [AttentionFileStopEvent] = []
        try handoff.consumeStops { stops.append($0) }
        #expect(stops.first?.finalMessage == message)
        #expect(message.text.utf8.count == AgentFinalMessage.maximumBytes)
    }
}
