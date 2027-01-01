import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@MainActor
@Suite("A Codex prompt follows what its app server reports")
struct CodexPromptRecordTests {
    private typealias Platform = ControlRequestCoreTests.RecordingPlatform

    private let start = Date(timeIntervalSince1970: 2_000_000)

    private func slot(_ platform: Platform) throws -> PaneSlotID {
        try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
    }

    private func isWaiting(_ platform: Platform) throws -> Bool {
        try platform.state.repos[0].worktrees[0].promptOwnsInput(in: slot(platform))
    }

    private func read(_ waiting: [CodexWaitingThread], isComplete: Bool = true, at seconds: TimeInterval,
                      threadID: String? = "main", on platform: Platform) {
        ControlRequestCore.applyCodexPrompts(CodexPromptSweep(panes: [CodexPanePrompts(
            paneSessionName: platform.paneSession, threadID: threadID, agentID: "codex-agent",
            reading: CodexPromptReading(waiting: waiting, isComplete: isComplete), readAt: start + seconds)],
            livePanes: [platform.paneSession]), platform: platform)
    }

    private func hook(_ event: TeamHookEvent, reason: AgentHookAttentionReason? = nil, call: String? = nil,
                      on platform: Platform) async {
        _ = await ControlRequestCore.handleRequest(.teamHook(
            callerWorktree: "/repo", callerAgentID: "codex-agent", runtime: .codex, event: event,
            sessionID: "main", paneSessionName: platform.paneSession, attentionReason: reason, stopHookActive: true,
            toolCall: call), platform: platform)
    }

    private let approval = CodexWaitingThread(threadID: "main", reason: .permission)

    @Test("@spec AGENT-3.75: When a Codex app server reports that a conversation waits for approval or input, the application shall show the prompt once in Needs Attention and treat its pane as waiting until a later complete reading reports that the conversation no longer waits.",
          arguments: [AgentHookAttentionReason.permission, .question])
    func waitingConversationOwnsThePane(reason: AgentHookAttentionReason) async throws {
        let platform = try Platform()
        let waiting = [CodexWaitingThread(threadID: "main", reason: reason)]
        read(waiting, at: 0, on: platform)
        #expect(try isWaiting(platform))
        #expect(platform.state.repos[0].worktrees[0].paneAttention[try slot(platform)]?.source == .agentStop)

        let changes = platform.stateChanges
        read(waiting, at: 2, on: platform)
        #expect(platform.stateChanges == changes)
        #expect(platform.notifications.count == 1)

        await hook(.postToolUse, call: "sibling", on: platform)
        await hook(.postToolUse, on: platform)
        #expect(try isWaiting(platform))

        read([], at: 4, on: platform)
        #expect(try !isWaiting(platform))
        #expect(platform.state.repos[0].worktrees[0].paneAttention.isEmpty)
    }

    /// Codex's hooks report busy until the approved tool finishes, and Needs you skips busy panes.
    @Test func approvalShowsItsBusyPaneAsWaiting() throws {
        let platform = try Platform()
        func pane() throws -> SidebarActivityItem {
            let repo = platform.state.repos[0]
            let row = WorktreePanes(entry: repo.worktrees[0], repo: repo, inputs: .init(
                origin: nil, projectID: "p", displayName: "repo", liveness: [platform.paneSession: .busy]))
            return try #require(SidebarProjection.activity([row]).first { $0.paneID == platform.paneSession })
        }
        #expect(try pane().isBusy)
        read([approval], at: 0, on: platform)
        #expect(try pane().needsAttention)
        #expect(try !pane().isBusy)
        read([], at: 2, on: platform)
        #expect(try pane().isBusy)
    }

    @Test("@spec AGENT-3.76: If an app server cannot be read or reports a state that the application does not know, then the application shall keep that pane's open Codex prompts.")
    func incompleteReadingKeepsThePrompt() throws {
        let platform = try Platform()
        read([approval], at: 0, on: platform)
        read([], isComplete: false, at: 60, on: platform)
        #expect(try isWaiting(platform))
    }

    @Test func incompleteReadingStillReportsAWaitingConversation() throws {
        let platform = try Platform()
        read([approval], isComplete: false, at: 0, on: platform)
        #expect(try isWaiting(platform))
    }

    @Test("@spec AGENT-3.77: While a Codex subagent's conversation waits for the user, the application shall keep its prompt on the pane through the main conversation's own prompts and the end of its turn, and shall end each conversation's prompt on its own.")
    func subagentPromptOutlivesTheMainTurn() async throws {
        let platform = try Platform()
        let child = CodexWaitingThread(threadID: "child", reason: .permission)
        read([approval, child], at: 0, on: platform)
        #expect(platform.state.repos[0].worktrees[0].paneAttention[try slot(platform)]?.openItems.count == 2)
        read([child], at: 2, on: platform)
        #expect(platform.state.repos[0].worktrees[0].paneAttention[try slot(platform)]?.openItems.count == 1)
        await hook(.stop, on: platform)
        #expect(try isWaiting(platform))
        read([], at: 4, on: platform)
        #expect(try !isWaiting(platform))
    }

    @Test func promptReturnsWhileItsConversationStillWaits() async throws {
        let platform = try Platform()
        read([approval], at: 0, on: platform)
        await hook(.stop, on: platform)
        read([approval], at: 2, on: platform)
        #expect(try isWaiting(platform))
    }

    @Test func approvalJoinsAnOpenQuestion() async throws {
        let platform = try Platform()
        await hook(.preToolUse, reason: .question, call: "asked", on: platform)
        read([approval], at: 0, on: platform)
        await hook(.postToolUse, call: "asked", on: platform)
        #expect(try isWaiting(platform))
        read([], at: 2, on: platform)
        #expect(try !isWaiting(platform))
    }

    @Test func dismissedPromptStaysDismissedAndKeepsThePane() throws {
        let platform = try Platform()
        read([approval], at: 0, on: platform)
        platform.state.applyUserClear(path: "/repo", paneSessionName: platform.paneSession)
        read([approval], at: 2, on: platform)
        #expect(platform.state.repos[0].worktrees[0].paneAttention.isEmpty)
        #expect(try isWaiting(platform))
        read([], at: 4, on: platform)
        #expect(try !isWaiting(platform))
    }

    @Test("@spec AGENT-3.78: When a Codex question that a hook reported is no longer waiting five seconds after it was asked, the application shall end it, including one the user declined.")
    func declinedQuestionEnds() async throws {
        let platform = try Platform()
        await hook(.preToolUse, reason: .question, call: "asked", on: platform)
        let asked = Date().timeIntervalSince(start)
        read([], at: asked + 2, on: platform)
        #expect(try isWaiting(platform))
        read([], at: asked + 8, on: platform)
        #expect(try !isWaiting(platform))
    }

    @Test("@spec AGENT-3.79: When a pane's Codex app server is no longer running, the application shall end the prompts that the server reported.")
    func endedServerEndsItsPrompts() async throws {
        let platform = try Platform()
        read([approval, CodexWaitingThread(threadID: "child", reason: .permission)], at: 0, on: platform)
        ControlRequestCore.applyCodexPrompts(CodexPromptSweep(panes: [], livePanes: nil), platform: platform)
        #expect(try isWaiting(platform))
        ControlRequestCore.applyCodexPrompts(CodexPromptSweep(panes: [], livePanes: []), platform: platform)
        #expect(try !isWaiting(platform))

        // Codex can also run without an app server, where only its hooks report a question.
        await hook(.preToolUse, reason: .question, call: "asked", on: platform)
        ControlRequestCore.applyCodexPrompts(CodexPromptSweep(panes: [], livePanes: []), platform: platform)
        #expect(try isWaiting(platform))
    }

    @Test func unboundConversationIsReportedUnderItsOwnID() throws {
        let platform = try Platform()
        read([approval], at: 0, threadID: nil, on: platform)
        #expect(try isWaiting(platform))
        read([], at: 2, threadID: "main", on: platform)
        #expect(try !isWaiting(platform))
    }

    /// Until a hook binds the pane's conversation, nothing tells which of these is the main one.
    @Test func unboundConversationsWaitSideBySide() throws {
        let platform = try Platform()
        func openItems() throws -> Int {
            platform.state.repos[0].worktrees[0].paneAttention[try slot(platform)]?.openItems.count ?? 0
        }
        let child = CodexWaitingThread(threadID: "child", reason: .permission)
        read([approval, child], at: 0, threadID: nil, on: platform)
        #expect(try openItems() == 2)
        let changes = platform.stateChanges
        read([child, approval], at: 2, threadID: nil, on: platform)
        #expect(platform.stateChanges == changes)
        #expect(platform.notifications.count == 2)
        read([child], at: 4, threadID: nil, on: platform)
        #expect(try openItems() == 1)
        #expect(platform.notifications.count == 2)
        read([], at: 6, threadID: nil, on: platform)
        #expect(try !isWaiting(platform))
    }

    @Test func unboundQuestionFromAHookIsReportedOnce() async throws {
        let platform = try Platform()
        await hook(.preToolUse, reason: .question, call: "asked", on: platform)
        read([CodexWaitingThread(threadID: "main", reason: .question)], at: Date().timeIntervalSince(start),
             threadID: nil, on: platform)
        #expect(platform.notifications.count == 1)
    }

    @Test func readingLeavesAnotherProvidersPromptOpen() async throws {
        let platform = try Platform()
        _ = platform.state.recordAgentAttention(
            callerPath: "/repo", callerAgentID: "claude-agent", runtime: .claude, reason: .permission, sessionID: "main",
            paneSessionName: platform.paneSession, toolCall: "asked", now: start)
        read([], at: 60, on: platform)
        #expect(try isWaiting(platform))
    }
}
