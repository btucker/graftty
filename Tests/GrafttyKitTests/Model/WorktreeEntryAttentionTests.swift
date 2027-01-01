import Foundation
import Testing
@testable import GrafttyKit
import GrafttyProtocol

@Suite("WorktreeEntry attention API")
struct WorktreeEntryAttentionTests {
    private func att(
        _ text: String,
        _ source: AttentionSource,
        providerSessionKey: String? = nil
    ) -> Attention {
        Attention(
            text: text,
            timestamp: Date(timeIntervalSince1970: 1),
            source: source,
            providerSessionKey: providerSessionKey
        )
    }

    @Test func setAttentionScopesByPaneOrWorktree() {
        var e = WorktreeEntry(path: "/wt", branch: "f")
        let slot = PaneSlotID(id: UUID())
        let pane = att("p", .agentStop)
        e.setAttention(pane, pane: slot)
        #expect(e.paneAttention[slot] == pane)
        let wt = att("w", .userNotify)
        e.setAttention(wt, pane: nil)
        #expect(e.attention == wt)
    }

    @Test("""
    @spec AGENT-3.7: While provider-owned needs-input attention remains unacknowledged at a pane or worktree target, repeated signals from the same stable provider session shall keep that attention and its time, name the most recent request, and post no other desktop notification.
    """)
    func repeatedProviderAttentionIsDeduplicated() {
        var e = WorktreeEntry(path: "/wt", branch: "f")
        let slot = PaneSlotID(id: UUID())
        let first = Attention(
            text: "Claude has a question",
            timestamp: Date(timeIntervalSince1970: 1),
            source: .agentStop,
            providerSessionKey: "claude:session:one"
        )
        let duplicate = Attention(
            text: "Claude needs permission",
            timestamp: Date(timeIntervalSince1970: 2),
            source: .agentStop,
            providerSessionKey: "claude:session:one"
        )

        let recordedFirst = e.setAgentStopAttentionIfAbsent(first, pane: slot)
        let recordedDuplicate = e.setAgentStopAttentionIfAbsent(duplicate, pane: slot)

        #expect(recordedFirst)
        #expect(!recordedDuplicate)
        #expect(e.paneAttention[slot]?.text == duplicate.text)
        #expect(e.paneAttention[slot]?.timestamp == first.timestamp)
    }

    @Test func differentProviderSessionCanReplaceAttentionAtTheSameTarget() {
        var e = WorktreeEntry(path: "/wt", branch: "f")
        let slot = PaneSlotID(id: UUID())
        let first = att("Claude has a question", .agentStop, providerSessionKey: "claude:session:one")
        let second = att("Codex has a question", .agentStop, providerSessionKey: "codex:session:two")

        let recordedFirst = e.setAgentStopAttentionIfAbsent(first, pane: slot)
        let recordedSecond = e.setAgentStopAttentionIfAbsent(second, pane: slot)
        #expect(recordedFirst)
        #expect(recordedSecond)
        #expect(e.paneAttention[slot] == second)
    }

    @Test func viewingPanePreservesStoppedAgentAttention() {
        var e = WorktreeEntry(path: "/wt", branch: "f")
        let focused = PaneSlotID(id: UUID())
        let other = PaneSlotID(id: UUID())
        e.attention = att("w", .userNotify)
        e.paneAttention[focused] = att("needs input", .agentStop)
        e.paneAttention[other] = att("needs input", .agentStop)
        e.viewPaneAttention(focused)
        #expect(e.paneAttention[focused] != nil)   // agent still needs input
        #expect(e.paneAttention[other] != nil)      // sibling pane untouched
        #expect(e.attention != nil)                 // worktree-scoped untouched
    }

    @Test("@spec STATE-2.4: When the user views a worktree or pane, the application shall clear its notification overlays while preserving stopped-agent attention, including a finished turn, until the user leaves the worktree, the agent resumes, or the request is explicitly dismissed.")
    func viewingWorktreePreservesStoppedAgents() {
        var e = WorktreeEntry(path: "/wt", branch: "f")
        let slot = PaneSlotID(id: UUID())
        e.attention = att("w", .userNotify)
        e.paneAttention[slot] = att("p", .agentStop)
        let notification = PaneSlotID(id: UUID())
        e.paneAttention[notification] = att("done", .commandFinished)
        let stop = SidebarAgentStop(agentName: "Codex", stoppedAt: Date())
        e.recordAgentStop(stop)
        e.viewAttention()
        #expect(e.attention == nil)
        #expect(e.paneAttention[slot] != nil)
        #expect(e.paneAttention[notification] == nil)
        #expect(e.unseenAgentStop == stop)
    }

    @Test("@spec STATE-2.13: When the user leaves a worktree for another one, the application shall clear that worktree's finished turn that asks nothing, while a turn that asks a question stays until it is answered or dismissed.")
    func leavingAWorktreeClearsItsFinishedTurn() {
        var e = WorktreeEntry(path: "/wt", branch: "f")
        e.recordAgentStop(SidebarAgentStop(agentName: "Codex", stoppedAt: Date()))
        e.leaveAttention()
        #expect(e.unseenAgentStop == nil)

        let question = SidebarAgentStop(agentName: "Codex", stoppedAt: Date(),
            recap: .init(title: "Ship", completed: "Built", next: "Ship", need: "Ship it?"))
        e.recordAgentStop(question)
        e.leaveAttention()
        #expect(e.unseenAgentStop == question)
    }

    @Test("""
    @spec AGENT-3.4: When a provider reports SessionStart, UserPromptSubmit, PostToolUse, or PostToolUseFailure, the application shall clear that session's stopped-turn attention and the prompts that AGENT-3.68 says are over, and older unowned legacy attention, while preserving other identified sessions, user notifications, and command-finished markers.
    """)
    func providerProgressClearsOnlyMatchingSessionAttention() {
        var e = WorktreeEntry(path: "/wt", branch: "f")
        let target = PaneSlotID(id: UUID())
        let notify = PaneSlotID(id: UUID())
        let sibling = PaneSlotID(id: UUID())
        e.attention = att("needs input", .agentStop, providerSessionKey: "claude:session:one")
        e.paneAttention[target] = att("needs input", .agentStop, providerSessionKey: "claude:session:one")
        e.paneAttention[notify] = att("user ping", .userNotify)
        e.paneAttention[sibling] = att("needs input", .agentStop, providerSessionKey: "claude:session:two")
        e.unseenAgentStop = SidebarAgentStop(agentName: "Claude", stoppedAt: Date(),
                                              providerSessionKey: "claude:session:one")

        e.clearAgentStopAttention(providerSessionKey: "claude:session:one")

        #expect(e.attention == nil)
        #expect(e.paneAttention[target] == nil)
        #expect(e.paneAttention[notify] != nil)
        #expect(e.paneAttention[sibling] != nil)
        #expect(e.unseenAgentStop == nil)
    }

    @Test("Restored legacy agent attention stays visible until timestamp-eligible provider progress")
    func legacyAgentAttentionClearsOnProviderProgress() throws {
        var worktree = WorktreeEntry(path: "/wt", branch: "task")
        let legacyPane = PaneSlotID(id: UUID())
        let siblingPane = PaneSlotID(id: UUID())
        let newerPane = PaneSlotID(id: UUID())
        let notificationPane = PaneSlotID(id: UUID())
        let commandPane = PaneSlotID(id: UUID())
        worktree.attention = att("Choose a branch", .agentStop)
        worktree.paneAttention[legacyPane] = att("Approve this", .agentStop)
        worktree.paneAttention[siblingPane] = att("Other agent", .agentStop, providerSessionKey: "claude:other")
        worktree.paneAttention[newerPane] = Attention(text: "New question", timestamp: Date(timeIntervalSince1970: 20), source: .agentStop)
        var restored = try JSONDecoder().decode(WorktreeEntry.self, from: JSONEncoder().encode(worktree))
        restored.viewAttention()
        restored.viewPaneAttention(legacyPane)
        #expect(restored.attention != nil)
        #expect(restored.paneAttention[legacyPane] != nil)
        restored.paneAttention[notificationPane] = att("Review", .userNotify)
        restored.paneAttention[commandPane] = att("Done", .commandFinished)
        restored.clearAgentStopAttention(providerSessionKey: "codex:session:one", progressedAt: Date(timeIntervalSince1970: 10))
        #expect(restored.attention == nil)
        #expect(restored.paneAttention[legacyPane] == nil)
        #expect(restored.paneAttention[siblingPane] != nil)
        #expect(restored.paneAttention[newerPane] != nil)
        #expect(restored.paneAttention[notificationPane] != nil)
        #expect(restored.paneAttention[commandPane] != nil)
    }

    @Test func finishedToolCallClearsLegacyAttention() {
        var e = WorktreeEntry(path: "/wt", branch: "f")
        e.attention = att("needs input", .agentStop)
        e.clearAgentStopAttention(providerSessionKey: "claude:session:one", ended: .toolCall("call"))
        #expect(e.attention == nil)
    }

    @Test func missingProviderIdentityDoesNotClearPersistedAttention() {
        var e = WorktreeEntry(path: "/wt", branch: "f")
        e.attention = att("needs input", .agentStop)
        e.clearAgentStopAttention(providerSessionKey: nil)
        #expect(e.attention != nil)
    }

    @Test func expiredQuestionsReleaseTheirIllustration() throws {
        var entry = WorktreeEntry(path: "/wt", branch: "task")
        var recap = AttentionRecap(title: "Pins", completed: "Compared drops.", next: "Decide.", need: "Split?")
        recap.illustration = .init(svg: "<svg viewBox='0 0 96 64'><circle cx='8' cy='8' r='5' fill='ink'/></svg>",
                                   description: "The drop is on the left.")
        entry.recordAgentStop(.init(agentName: "Codex", stoppedAt: Date(timeIntervalSince1970: 100),
                                    recap: recap, providerSessionKey: "agent"))
        #expect(entry.unseenAgentStop?.recap?.illustration == recap.illustration)
        #expect(entry.lastAgentStop == entry.unseenAgentStop)
        var acknowledged = entry
        acknowledged.acknowledgeAttention()
        entry.clearAgentStopAttention(providerSessionKey: "agent")
        for expired in [entry, acknowledged] {
            let restored = try JSONDecoder().decode(WorktreeEntry.self, from: JSONEncoder().encode(expired))
            #expect(restored.unseenAgentStop == nil)
            #expect(restored.lastAgentStop?.question == "Split?")
            #expect(restored.lastAgentStop?.recap?.illustration == nil)
        }
    }

    @Test func providerProgressClearsLegacyUnownedStop() {
        var e = WorktreeEntry(path: "/wt", branch: "f")
        e.unseenAgentStop = SidebarAgentStop(agentName: "Codex", stoppedAt: Date())
        e.clearAgentStopAttention(providerSessionKey: "codex:session:one")
        #expect(e.unseenAgentStop == nil)
    }

    @Test func olderProgressCannotClearNewerStop() {
        var e = WorktreeEntry(path: "/wt", branch: "f")
        let stop = SidebarAgentStop(agentName: "Codex", stoppedAt: Date(timeIntervalSince1970: 200),
                                    providerSessionKey: "codex:session:one")
        e.unseenAgentStop = stop
        e.attention = Attention(text: "Approve", timestamp: Date(timeIntervalSince1970: 200),
                                source: .agentStop, providerSessionKey: "codex:session:one")
        e.clearAgentStopAttention(providerSessionKey: "codex:session:one",
                                  progressedAt: Date(timeIntervalSince1970: 100))
        #expect(e.unseenAgentStop == stop)
        #expect(e.attention?.text == "Approve")
    }

    @Test func progressTimestampSurvivesViewedStopAndRelaunch() throws {
        var e = WorktreeEntry(path: "/wt", branch: "f")
        let stop = SidebarAgentStop(agentName: "Codex", stoppedAt: Date(timeIntervalSince1970: 100),
                                    providerSessionKey: "codex:session:one")
        e.recordAgentStop(stop)
        e.acknowledgeAttention()
        e.clearAgentStopAttention(providerSessionKey: "codex:session:one",
                                  progressedAt: Date(timeIntervalSince1970: 200))
        e.clearAgentStopAttention(providerSessionKey: "codex:session:one",
                                  progressedAt: Date(timeIntervalSince1970: 300))
        let restored = try JSONDecoder().decode(WorktreeEntry.self, from: JSONEncoder().encode(e))
        #expect(restored.agentProgressTimes["codex:session:one"]
                == Date(timeIntervalSince1970: 200).timeIntervalSinceReferenceDate)
        #expect(restored.lastAgentStop == stop)

        var resumed = restored
        resumed.recordAgentStop(SidebarAgentStop(agentName: "Codex", stoppedAt: Date(timeIntervalSince1970: 400),
                                               providerSessionKey: "codex:session:one"))
        resumed.acknowledgeAttention()
        resumed.clearAgentStopAttention(providerSessionKey: "codex:session:one",
                                        progressedAt: Date(timeIntervalSince1970: 500))
        #expect(resumed.agentProgressTimes["codex:session:one"]
                == Date(timeIntervalSince1970: 500).timeIntervalSinceReferenceDate)
    }

    @Test func clearAgentStopAttentionReturnsFalseAndPreservesAppStateRevisionOnNoOp() {
        var entry = WorktreeEntry(path: "/wt", branch: "f")
        let first = entry.clearAgentStopAttention(
            providerSessionKey: "codex:session:one",
            progressedAt: Date(timeIntervalSince1970: 100)
        )
        #expect(first == true, "recording initial progress timestamp mutates entry")
        let second = entry.clearAgentStopAttention(
            providerSessionKey: "codex:session:one",
            progressedAt: Date(timeIntervalSince1970: 200)
        )
        #expect(second == false, "repeated progress with no stop or attention is a no-op")

        var state = AppState(repos: [RepoEntry(path: "/wt", displayName: "wt", worktrees: [entry])])
        let revBefore = state.persistenceRevision
        let changed = state.clearAgentStopAttention(
            worktreePath: "/wt",
            providerSessionKey: "codex:session:one",
            progressedAt: Date(timeIntervalSince1970: 300)
        )
        #expect(changed == false)
        #expect(state.persistenceRevision == revBefore, "no-op clearAgentStopAttention must not bump persistenceRevision")
    }
}
