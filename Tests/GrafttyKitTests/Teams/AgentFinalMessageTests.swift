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

    /// Claude writes its transcript in the background, so Stop can run before the last reply is in it.
    @Test func stopReportsAReplyTheTranscriptLacks() throws {
        try withCapture("I'll read the parser first.") { capture, payload in
            func message(_ reported: String, transcript: Bool = true, completed: Bool = true) throws -> String? {
                var payload = payload
                payload["last_assistant_message"] = reported
                if !transcript { payload["transcript_path"] = "/missing.jsonl" }
                return try capture.capture(payload: payload, runtime: .claude, worktree: "/task", sessionID: "session",
                                           turnCompleted: completed)?.text
            }
            let blank = try message(" \n"), unfinished = try message("Not done yet.", completed: false)
            #expect(blank == "I'll read the parser first.", "Use the transcript when the hook has no reply")
            let reported = try message("The whole design."), withoutTranscript = try? message("The whole design.", transcript: false)
            #expect(reported == "The whole design.")
            #expect(withoutTranscript == "The whole design.")
            #expect(unfinished == nil)
        }
    }

    @Test func aTurnWithoutAReplyHasNoMessage() throws {
        try withCapture("The first turn's answer.") { capture, payload in
            func stop() throws -> String? {
                try capture.capture(payload: payload, runtime: .claude, worktree: "/task", sessionID: "session", turnCompleted: true)?.text
            }
            let first = try stop(), second = try stop()
            #expect(first == "The first turn's answer.")
            #expect(second == nil, "An earlier turn's reply is not this turn's")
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

    /// Stop can send the agent back to update its context. What it says then is not its answer.
    @Test func contextCorrectionKeepsTheAnswer() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        func stop(_ text: String?, turn: String, correcting: Bool) throws -> AttentionFileStopAction {
            try handoff.stop(worktree: "/task", agentID: "claude-a", runtime: .claude, sessionID: "session",
                             paneSessionName: nil, stopHookActive: correcting, turnID: turn,
                             finalMessage: text.map { AgentFinalMessage(text: $0, timestamp: 1) })
        }
        func delivered() throws -> [String?] {
            var texts: [String?] = []
            try handoff.consumeStops { texts.append($0.finalMessage?.text) }
            return texts
        }
        #expect(try stop("The whole design, in detail.", turn: "1", correcting: false) == .requestRecap)
        #expect(try stop("Context updated.", turn: "1", correcting: true) == .queued)
        #expect(try delivered() == ["The whole design, in detail."])

        #expect(try stop("The next answer, at length.", turn: "2", correcting: false) == .requestRecap)
        #expect(try stop(nil, turn: "2", correcting: true) == .queued)
        #expect(try delivered() == ["The next answer, at length."])

        // An interrupted correction must not leave its answer for a later turn.
        #expect(try stop("An answer the user interrupted.", turn: "3", correcting: false) == .requestRecap)
        try handoff.progress(worktree: "/task", agentID: "claude-a", runtime: .claude, sessionID: "session", startsTurn: true)
        #expect(try stop("Short reply.", turn: "4", correcting: true) == .queued)
        #expect(try delivered() == ["Short reply."])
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
