import Foundation
import Testing
@testable import GrafttyKit
import GrafttyProtocol

struct HybridContextTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var handoff: AttentionFileHandoff { AttentionFileHandoff(rootDirectory: root) }
    let now = Date()

    func retain(age: TimeInterval = 0) throws -> WorktreeBrief {
        let brief = WorktreeBrief(recap: AttentionRecap(title: "Task", completed: "Ready", next: "Review", emoji: "🔔"),
                                  at: now.addingTimeInterval(-age))
        try handoff.publishContext(brief, worktree: "/repo", emoji: nil)
        return brief
    }

    func stop(_ id: String, agent: String = "a", after seconds: TimeInterval = 0) throws -> AttentionFileStopAction {
        try handoff.stop(worktree: "/repo", agentID: agent, runtime: .codex, sessionID: agent,
                         paneSessionName: nil, stopHookActive: false, turnID: id, stoppedAt: now.addingTimeInterval(seconds))
    }

    @Test("@spec CONTEXT-117: When a conversational turn ends with fresh context, the application shall complete silently without a recap or a change to retained context or its timestamp.")
    func conversation() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try retain()
        for i in 1...6 {
            #expect(try stop("chat-\(i)", after: Double(i)) == .queued)
        }
        let count = try handoff.consumeStops { event in #expect(event.recap == nil) }
        #expect(count == 6)
        #expect(try handoff.context(worktree: "/repo").brief == original)
    }

    @Test("@spec CONTEXT-118: When retained context reaches 24 hours without an update or confirmation, the application shall request one report and accept explicit confirmation without changing the brief.")
    func stale() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try retain(age: 86_399)
        #expect(try stop("fresh") == .queued)
        #expect(try stop("stale", after: 1) == .requestRecap)
        try handoff.publish(AttentionRecap(update: .init(unchanged: true)), worktree: "/repo", agentID: "a")
        #expect(try stop("stale", after: 2) == .queued)
        #expect(try stop("next", after: 3) == .queued)
        #expect(try stop("expired", after: 90_000) == .requestRecap)
        #expect(try handoff.context(worktree: "/repo").brief == original)
    }

    @Test("@spec CONTEXT-119: When this agent changes files or completes an assignment, the application shall require a report for that turn without prompting peers or later conversations.", arguments: ["Edit", "Write", "apply_patch"])
    func requiredTurn(signal: String) throws {
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try retain()
        #expect(ContextReporting.changedFiles(["tool_name": signal]))
        try handoff.requireContext(worktree: "/repo", agentID: "a")
        #expect(try stop("peer", agent: "b") == .queued)
        #expect(try stop("own") == .requestRecap)
        #expect(try handoff.stop(worktree: "/repo", agentID: "a", runtime: .codex, sessionID: "a",
                                 paneSessionName: nil, stopHookActive: true, turnID: "own") == .queued)
        #expect(try stop("next") == .queued)
        try handoff.requireContext(worktree: "/repo", agentID: "a")
        try handoff.progress(worktree: "/repo", agentID: "a", runtime: .codex, sessionID: "a", startsTurn: true)
        #expect(try stop("reset") == .queued)
    }

    @Test func transcriptWritesSurviveIntermediateHooks() {
        for event in TeamHookEvent.allCases {
            let newTurn = event == .sessionStart || event == .userPromptSubmit
            #expect(ContextReporting.changedFiles([:], event: event, transcriptWrite: true) == !newTurn)
        }
        #expect(!ContextReporting.changedFiles(["tool_name": "Edit"], event: .preToolUse, transcriptWrite: false))
    }

    @Test func readOnlyAndFailedTools() {
        #expect(!ContextReporting.changedFiles(["tool_name": "Read"]))
        #expect(!ContextReporting.changedFiles(["tool_name": "Bash", "tool_input": ["command": "git status"]]))
        #expect(!ContextReporting.changedFiles(["tool_name": "Edit", "tool_response": ["success": false]]))
    }

    @Test func codexPatchEvidenceSkipsHistoricalAndFailedPatches() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try retain()
        let file = root.appendingPathComponent("session.jsonl")
        let success = #"{"type":"event_msg","payload":{"type":"patch_apply_end","success":true}}"# + "\n"
        let failure = success.replacingOccurrences(of: "true", with: "false")
        let capture = AgentResponseCapture(handoff: handoff)
        var writes = 0
        for text in [success, success + failure, success + failure + success] {
            try Data(text.utf8).write(to: file)
            try capture.capture(payload: ["transcript_path": file.path], runtime: .codex,
                                worktree: "/repo", sessionID: "s", onFileChange: { writes += 1 })
        }
        #expect(writes == 1)
    }

    @Test func representativeTurns() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var reminders = 0
        func turn(_ id: String, required: Bool) throws {
            let action = try stop(id)
            #expect(action == (required ? .requestRecap : .queued))
            if action == .requestRecap {
                reminders += 1
                let corrected = try handoff.stop(worktree: "/repo", agentID: "a", runtime: .codex,
                    sessionID: "a", paneSessionName: nil, stopHookActive: true, turnID: id)
                #expect(corrected == .queued)
            }
        }
        try turn("missing", required: true)
        _ = try retain()
        for i in 1...6 { try turn("chat-\(i)", required: false) }
        for id in ["edit", "finish"] {
            try handoff.requireContext(worktree: "/repo", agentID: "a")
            try turn(id, required: true)
        }
        _ = try retain(age: 90_000)
        try turn("stale", required: true)
        #expect(reminders == 4) // Previously all ten unreported turns requested correction.
    }

    @Test func delayedSocketAcknowledgmentPreservesNewEditAndConfirmation() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try retain(age: 90_000)
        try handoff.publish(AttentionRecap(update: .init(unchanged: true)), worktree: "/repo", agentID: "a")
        #expect(try stop("confirmed") == .queued)
        try handoff.requireContext(worktree: "/repo", agentID: "a")
        let previous = handoff.requirementID(worktree: "/repo", agentID: "a")
        try handoff.requireContext(worktree: "/repo", agentID: "a")
        try handoff.acknowledgeSocketStop(worktree: "/repo", agentID: "a", sessionID: "a",
                                          turnID: "old", reportedAt: now.addingTimeInterval(-90_000), requirementID: previous)
        #expect(handoff.requiresContext(worktree: "/repo", agentID: "a"))
        try handoff.progress(worktree: "/repo", agentID: "a", runtime: .codex, sessionID: "a", startsTurn: true)
        #expect(try stop("chat") == .queued)
    }

    @Test func acceptedSocketConfirmationSurvivesTurnReset() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try retain(age: 90_000)
        try handoff.requireContext(worktree: "/repo", agentID: "a")
        let previous = try #require(handoff.requirementID(worktree: "/repo", agentID: "a"))
        try handoff.progress(worktree: "/repo", agentID: "a", runtime: .codex, sessionID: "a", startsTurn: true)
        try handoff.acknowledgeSocketStop(worktree: "/repo", agentID: "a", sessionID: "a",
                                          turnID: "old", reportedAt: now, requirementID: previous)
        #expect(try stop("chat") == .queued)
    }

    @Test func emptyTranscriptEstablishesPatchBaseline() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try retain()
        let file = root.appendingPathComponent("empty.jsonl")
        let capture = AgentResponseCapture(handoff: handoff)
        var writes = 0
        for text in ["", #"{"type":"event_msg","payload":{"type":"patch_apply_end","success":true}}"# + "\n"] {
            try Data(text.utf8).write(to: file)
            try capture.capture(payload: ["transcript_path": file.path], runtime: .codex,
                                worktree: "/repo", sessionID: "s", onFileChange: { writes += 1 })
        }
        #expect(writes == 1)
    }
}
