import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

@Suite("@spec CONTEXT-111: When an agent reports revisions, the host shall retain them on that agent with their time, keep the newest 32, and ignore a repeat with the same receipt, subject and now.")
@MainActor
struct ReportedRevisionTests {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)
    private let revise = ContextRevision(kind: .revise, subject: "Mac drops",
                                         now: "Route through the upload channel", was: "Leave as they are")

    private func state() -> (AppState, primary: ManagedAgent, reviewer: ManagedAgent) {
        let primary = ManagedAgent(name: "Primary", provider: .codex, parent: nil, isPrimary: true)
        let reviewer = ManagedAgent(name: "Reviewer", provider: .codex, parent: nil, isPrimary: false)
        var entry = WorktreeEntry(path: "/wt", branch: "fix")
        entry.agents = [primary, reviewer]
        return (AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [entry])]), primary, reviewer)
    }

    private func recap(_ revisions: [ContextRevision]) -> AttentionRecap {
        var update = WorktreeContextUpdate()
        update.revisions = revisions
        return AttentionRecap(update: update)
    }

    @Test func aNonOwnerAgentsRevisionsAreStoredOnThatAgent() throws {
        var (state, _, reviewer) = state()
        let report = recap([revise])
        state.recordAgentRecap(report, callerPath: "/wt", reportedAt: start, callerAgentID: reviewer.id)
        let agents = state.repos[0].worktrees[0].agents
        #expect(agents[0].revisions == nil)
        let stored = try #require(agents[1].revisions)
        #expect(stored.count == 1)
        #expect(stored[0].kind == .revise)
        #expect(stored[0].subject == "Mac drops")
        #expect(stored[0].now == "Route through the upload channel")
        #expect(stored[0].was == "Leave as they are")
        #expect(stored[0].receiptID == report.contextUpdate?.receiptID)
        #expect(stored[0].timestamp == start.timeIntervalSinceReferenceDate)
        #expect(state.repos[0].worktrees[0].brief == nil)
    }

    @Test func aRepeatedReceiptIsRecordedOnce() throws {
        var (state, primary, _) = state()
        let report = recap([revise])
        state.recordAgentRecap(report, callerPath: "/wt", reportedAt: start, callerAgentID: primary.id)
        state.recordAgentRecap(report, callerPath: "/wt", reportedAt: start.addingTimeInterval(5), callerAgentID: primary.id)
        #expect(state.repos[0].worktrees[0].agents[0].revisions?.count == 1)
    }

    @Test func keepsTheNewest32() throws {
        var agent = ManagedAgent(name: "Primary", provider: .codex, parent: nil)
        for index in 1...40 {
            agent.recordRevisions([.init(kind: .extend, subject: "Step \(index)", now: "Added \(index)")],
                                  receiptID: UUID(), at: start.addingTimeInterval(Double(index)))
        }
        let stored = try #require(agent.revisions)
        #expect(stored.count == 32)
        #expect(stored.first?.subject == "Step 9")
        #expect(stored.last?.subject == "Step 40")
    }

    @Test func projectsOntoSessionInfoAndDecodesOlderRecords() throws {
        var agent = ManagedAgent(name: "Primary", provider: .codex, parent: nil)
        agent.recordRevisions([revise], receiptID: UUID(), at: start)
        let roundTripped = try JSONDecoder().decode(ManagedAgent.self, from: JSONEncoder().encode(agent))
        #expect(roundTripped.revisions == agent.revisions)
        var entry = WorktreeEntry(path: "/repo", branch: "main", state: .running)
        entry.agents = [agent]
        let repo = RepoEntry(path: "/repo", displayName: "repo", worktrees: [entry])
        let panes = WorktreePanes(entry: entry, repo: repo, inputs: .init(origin: nil, projectID: "/repo", displayName: "main"))
        let info = try #require(panes.agents?.first)
        #expect(info.revisions == agent.revisions)
        let decodedInfo = try JSONDecoder().decode(AgentSessionInfo.self, from: JSONEncoder().encode(info))
        #expect(decodedInfo.revisions == agent.revisions)
        let legacy = try JSONDecoder().decode(AgentSessionInfo.self, from: Data(
            #"{"id":"a","name":"A","provider":"codex","status":"running"}"#.utf8))
        #expect(legacy.revisions == nil)
    }
}
