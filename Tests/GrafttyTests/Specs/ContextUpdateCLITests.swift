import Foundation
import Testing
import GrafttyProtocol
import GrafttyKit
@testable import GrafttyCLI

struct ContextUpdateCLITests {
    @Test func onlyAcceptedFinishRequiresTheFinishingAgentsReport() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        var agent = ManagedAgent(name: "reviewer", provider: .claude, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: false)
        agent.nativeAgentID = "native"
        let request = AgentControlRequest(action: .finish, callerWorktree: "/wt", callerAgentID: "caller",
                                          agentID: agent.id, assignmentID: agent.assignmentID, result: "Reviewed")
        #expect(throws: (any Error).self) {
            try AgentFinish.finish(request, handoff: handoff) { _ in throw CocoaError(.fileWriteUnknown) }
        }
        #expect(!handoff.requiresContext(worktree: "/wt", agentID: "native"))
        let records = try AgentFinish.finish(request, handoff: handoff) { _ in
            try agent.finish(assignment: agent.assignmentID, result: "Reviewed")
            return [AgentControlRecord(worktree: "/wt", agent: agent)]
        }
        #expect(records.first?.agent.status == .awaitingCleanup)
        #expect(handoff.requiresContext(worktree: "/wt", agentID: "native"))
        #expect(!handoff.requiresContext(worktree: "/wt", agentID: "caller"))
    }


    @Test("@spec CONTEXT-78: While a valid initialization from the same agent is durably queued, the context command shall accept later sparse updates without waiting for the host snapshot to catch up.")
    func queuedInitializationAllowsSubsequentSparseCommands() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        try handoff.publishContext(nil, worktree: "/wt", emoji: nil)
        let first = AttentionRecap(update: .init(purpose: .init(title: "Fix", context: "Startup fails."), now: .init(summary: "Started.")))
        try ContextUpdate.publish(first, worktree: "/wt", agentID: "one", handoff: handoff)
        try ContextUpdate.publish(.init(update: .init(now: .init(summary: "Tested."))), worktree: "/wt", agentID: "one", handoff: handoff)
        try ContextUpdate.publish(.init(update: .init(unchanged: true)), worktree: "/wt", agentID: "one", handoff: handoff)
        #expect(try handoff.context(worktree: "/wt").brief == nil)
        #expect(try handoff.takeActivities { _ in }.count == 3)
        #expect(throws: (any Error).self) {
            try ContextUpdate.publish(.init(update: .init(unchanged: true)), worktree: "/wt", agentID: "other", handoff: handoff)
        }
    }
    @Test("@spec CONTEXT-97: While a worktree has no retained context yet, the context command shall still accept an update that sets only the reporting agent's role, because a role describes that agent and not the worktree.")
    func aRoleAloneNeedsNoRetainedContext() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        try handoff.publishContext(nil, worktree: "/wt", emoji: nil)
        var role = WorktreeContextUpdate(); role.role = "Reviews each round"
        try ContextUpdate.publish(.init(update: role), worktree: "/wt", agentID: "reviewer", handoff: handoff)
        #expect(try handoff.takeActivities { _ in }.count == 1)
        #expect(throws: (any Error).self) {
            var progress = role; progress.now = .init(summary: "Tested.")
            try ContextUpdate.publish(.init(update: progress), worktree: "/wt", agentID: "reviewer", handoff: handoff)
        }
    }

    @Test("@spec CONTEXT-72: When the context update command receives sparse JSON, the CLI shall validate changed groups without requiring repeated identity fields and reject unknown top-level fields and unsafe drawings.")
    func sparseValidation() throws {
        let recap = try ContextUpdate.decodeUpdate(Data(#"{"now":{"summary":"Tests passed."}}"#.utf8))
        #expect(recap.isValid)
        #expect(recap.contextUpdate?.now?.summary == "Tests passed.")
        #expect(recap.emoji == nil)
        #expect(try ContextUpdate.decodeUpdate(Data(#"{"unchanged":true}"#.utf8)).isValid)
        let revised = try ContextUpdate.decodeUpdate(Data(
            #"{"revisions":[{"kind":"revise","subject":"Mac drops","now":"Route through the upload channel","was":"Leave as they are"}]}"#.utf8))
        #expect(revised.contextUpdate?.revisions?.first?.was == "Leave as they are")
        let named = try ContextUpdate.decodeUpdate(Data(
            #"{"icon":"<svg viewBox='0 0 96 64'><circle cx='48' cy='32' r='8' fill='ink'/></svg>","worktreeName":"parser-cache"}"#.utf8))
        #expect(named.contextUpdate?.worktreeName == "parser-cache")
        let oversized = try JSONEncoder().encode(["icon": try #require(named.icon), "worktreeName": String(repeating: "a", count: 140_000)])
        let cleaned = try ContextUpdate.decodeUpdate(oversized)
        #expect(cleaned.icon == named.icon)
        #expect(cleaned.contextUpdate?.worktreeName == nil)
        for json in [#"{}"#, #"{"worktreeName":"parser-cache"}"#, #"{"now":{"summary":"Done."},"typo":true}"#,
                     #"{"unchanged":true,"attention":{"kind":"ask","question":"Ship?"}}"#,
                     #"{"attention":{"kind":"ask","question":"Ship?","illustration":{"description":"Unsafe","svg":"<svg viewBox='0 0 96 64'><script>x()</script></svg>"}}}"#,
                     #"{"icon":"<svg viewBox='0 0 96 64'><script>x()</script></svg>"}"#] {
            #expect(throws: (any Error).self) { try ContextUpdate.decodeUpdate(Data(json.utf8)) }
        }
    }
}
