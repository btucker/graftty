import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@Suite("@spec CONTEXT-106: When a user-prompt hook records input from the user for an agent, the host shall record that input's agent and session and mark it as that agent's active turn input until the agent stops or starts a turn not from the user.")
struct ActiveTurnInputTests {
    private func entry(afterUserPrompt text: String = "fix it", agent: String = "claude-aaa") -> WorktreeEntry {
        var row = WorktreeEntry(path: "/repo/task", branch: "task")
        row.recordTurnProgress(input: .init(text: text, at: .now), agentID: agent, sessionID: "s1", hookEvent: .userPromptSubmit)
        return row
    }

    @Test func userPromptFromUserSetsActiveTurn() throws {
        let row = entry()
        let input = try #require(row.activeTurnInput(for: "claude-aaa"))
        #expect(input.text == "fix it")
        #expect(input.agentID == "claude-aaa")
        #expect(input.sessionID == "s1")
    }

    @Test func stopClearsActiveTurn() {
        var row = entry()
        row.recordTurnStop(agentID: "claude-aaa")
        #expect(row.activeTurnInput(for: "claude-aaa") == nil)
        #expect(row.activeTurnInputs?.isEmpty != false)
    }

    @Test func peerTurnClearsActiveTurn() {
        var row = entry()
        let envelope = "<graftty-peer-message from=\"peer\">hello</graftty-peer-message>"
        let peer = WorktreeHistory.UserInput(text: envelope, at: .now.addingTimeInterval(1), runtime: "claude")
        #expect(!peer.isFromUser)
        row.recordTurnProgress(input: peer, agentID: "claude-aaa", sessionID: "s1", hookEvent: .userPromptSubmit)
        #expect(row.activeTurnInput(for: "claude-aaa") == nil)
    }

    @Test func userPromptWithoutUserInputClearsActiveTurn() {
        var row = entry()
        row.recordTurnProgress(input: nil, agentID: "claude-aaa", sessionID: "s1", hookEvent: .userPromptSubmit)
        #expect(row.activeTurnInput(for: "claude-aaa") == nil)
    }

    @Test func otherProgressWithoutInputKeepsActiveTurn() {
        var row = entry()
        for event in [TeamHookEvent.sessionStart, .postToolUse, nil] {
            row.recordTurnProgress(input: nil, agentID: "claude-aaa", sessionID: "s1", hookEvent: event)
        }
        #expect(row.activeTurnInput(for: "claude-aaa")?.text == "fix it")
    }

    @Test func transcriptInputDoesNotSetActiveTurn() {
        var row = WorktreeEntry(path: "/repo/task", branch: "task")
        row.recordTurnProgress(input: .init(text: "fix it", at: .now), agentID: nil, sessionID: "s1", hookEvent: nil)
        #expect(row.activeTurnInputs?.isEmpty != false)
        #expect(row.history?.inputs.count == 1)
    }

    @Test func activeTurnPersistsWithEntry() throws {
        let row = entry()
        let decoded = try JSONDecoder().decode(WorktreeEntry.self, from: JSONEncoder().encode(row))
        #expect(decoded.activeTurnInputs == row.activeTurnInputs)
    }

    @Test func oldInputDecodesWithoutAgent() throws {
        let input = WorktreeHistory.UserInput(text: "old", at: .now)
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(input)) as? [String: Any])
        object["agentID"] = nil
        object["sessionID"] = nil
        let decoded = try JSONDecoder().decode(WorktreeHistory.UserInput.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.agentID == nil)
        #expect(decoded.sessionID == nil)
        #expect(decoded.text == "old")
    }
}
