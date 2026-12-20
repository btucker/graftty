import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

@MainActor
struct WorktreeContextLifecycleTests {
    private let start = Date(timeIntervalSinceReferenceDate: 100)

    @Test("@spec CONTEXT-69: When a provider continues or later completes routine work without a new prompt from the user, the application shall retain unread notices independently of stopped-turn activity until exact acknowledgement.")
    func noticesSurviveResumeAndLaterActivity() throws {
        var entry = WorktreeEntry(path: "/wt", branch: "fix")
        let notice = SidebarAgentStop(agentName: "Codex", stoppedAt: start,
            recap: .init(update: .init(attention: .init(kind: .notice, message: "Ready for review."))),
            providerSessionKey: "codex:one")
        entry.recordAgentStop(notice)
        entry.clearAgentStopAttention(providerSessionKey: "codex:one", progressedAt: start.addingTimeInterval(1))
        entry.recordAgentStop(.init(agentName: "Codex", stoppedAt: start.addingTimeInterval(2)))
        entry = try JSONDecoder().decode(WorktreeEntry.self, from: JSONEncoder().encode(entry))
        #expect(entry.unreadAgentNotices.count == 1)
        #expect(entry.hasAttention)
        #expect(entry.unreadAgentNotices.first?.notice == "Ready for review.")
        entry.acknowledgeAttention()
        #expect(entry.unreadAgentNotices.isEmpty)
        #expect(!entry.hasAttention)
    }

    @Test func noticeOwnerResumesAfterAnotherSessionStops() {
        var entry = WorktreeEntry(path: "/wt", branch: "fix")
        entry.clearAgentStopAttention(providerSessionKey: "one", progressedAt: start)
        entry.recordAgentStop(.init(agentName: "Codex", stoppedAt: start.addingTimeInterval(1),
            recap: .init(update: .init(attention: .init(kind: .notice, message: "Ready."))), providerSessionKey: "one"))
        let other = SidebarAgentStop(agentName: "Claude", stoppedAt: start.addingTimeInterval(2), providerSessionKey: "two")
        entry.recordAgentStop(other)
        entry.clearAgentStopAttention(providerSessionKey: "one", progressedAt: start.addingTimeInterval(3))
        entry.clearAgentStopAttention(providerSessionKey: "one", progressedAt: start.addingTimeInterval(4))
        #expect(entry.agentProgressTimes["one"] == start.timeIntervalSinceReferenceDate + 3)
        #expect(entry.unseenAgentStop == other)
        #expect(entry.unreadAgentNotices.count == 1)
    }

    @Test("@spec CONTEXT-103: When the user submits a prompt to an agent, the application shall dismiss that agent's unread notices from before the prompt and keep other agents' notices.")
    func aPromptToAnAgentDismissesItsNotices() {
        var entry = WorktreeEntry(path: "/wt", branch: "fix")
        func notice(_ text: String, key: String, at offset: TimeInterval) -> SidebarAgentStop {
            .init(agentName: "Codex", stoppedAt: start.addingTimeInterval(offset),
                  recap: .init(update: .init(attention: .init(kind: .notice, message: text))), providerSessionKey: key)
        }
        entry.recordAgentStop(notice("Ready for review.", key: "codex:one", at: 0))
        entry.recordAgentStop(notice("Other agent's result.", key: "claude:two", at: 0.5))
        // Work the agent does on its own leaves its notice unread.
        entry.clearAgentStopAttention(providerSessionKey: "codex:one", progressedAt: start.addingTimeInterval(1))
        #expect(entry.unreadAgentNotices.count == 2)
        entry.dismissNotices(promptedSessionKey: "codex:one", at: start.addingTimeInterval(2))
        #expect(entry.unreadAgentNotices.map(\.notice) == ["Other agent's result."])
    }

    @Test("@spec CONTEXT-70: When an agent completes a turn without an ask or notice, the application shall retain its activity and context without marking the worktree as needing attention.")
    func routineCompletionIsOnlyActivity() {
        var entry = WorktreeEntry(path: "/wt", branch: "fix")
        entry.recordAgentStop(.init(agentName: "Codex", stoppedAt: start))
        #expect(entry.lastAgentStop != nil)
        #expect(entry.unseenAgentStop != nil)
        #expect(!entry.hasAttention)
    }

    @Test func attentionAloneDoesNotInventContextAfterRestart() throws {
        var entry = WorktreeEntry(path: "/wt", branch: "fix")
        entry.recordAgentStop(.init(agentName: "Codex", stoppedAt: start,
            recap: .init(update: .init(attention: .init(kind: .notice, message: "Ready to review.")))))
        let restored = try JSONDecoder().decode(WorktreeEntry.self, from: JSONEncoder().encode(entry))
        #expect(restored.brief == nil)
    }

    @Test func drawingFreshnessIsIndependentOfProgress() {
        var state = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [.init(path: "/wt", branch: "fix")])])
        state.recordAgentRecap(.init(title: "Startup fix", completed: "Started.", next: "Test."), callerPath: "/wt", reportedAt: start)
        state.recordAgentRecap(.init(update: .init(now: .init(summary: "Tests passed."))), callerPath: "/wt", reportedAt: start.addingTimeInterval(4))
        var update = WorktreeContextUpdate()
        update.icon = "<svg viewBox='0 0 96 64'><circle cx='48' cy='32' r='20' fill='primary'/></svg>"
        update.iconDescription = "A test circle"
        state.recordAgentRecap(.init(update: update), callerPath: "/wt", reportedAt: start.addingTimeInterval(2))
        #expect(state.repos[0].worktrees[0].drawing != nil)
        #expect(state.repos[0].worktrees[0].brief?.updatedAt == 104)
    }

    @Test("@spec CONTEXT-74: When a notice arrives after newer provider progress or routine activity, the application shall retain the notice without rewinding the latest activity or recreating it on a retried receipt.")
    func delayedNoticeStillNeedsReview() {
        var state = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [.init(path: "/wt", branch: "fix")])])
        _ = state.recordStoppedTurn(callerPath: "/wt", runtime: .codex, callerAgentID: "agent", sessionID: "one",
            paneSessionName: nil, recap: .init(update: .init(unchanged: true)), stoppedAt: start.addingTimeInterval(2),
            recapReportedAt: start.addingTimeInterval(1), turnID: "second", paneTitle: { _, _ in nil })
        state.clearAgentAttention(callerPath: "/wt", callerAgentID: "agent", runtime: .codex, sessionID: "one", progressedAt: start.addingTimeInterval(3))
        let notice = AttentionRecap(update: .init(attention: .init(kind: .notice, message: "Ready to review.")))
        func deliver(_ state: inout AppState) -> AgentStopNotificationContent? {
            state.recordStoppedTurn(callerPath: "/wt", runtime: .codex, callerAgentID: "agent", sessionID: "one",
                paneSessionName: nil, recap: notice,
                stoppedAt: start, recapReportedAt: start.addingTimeInterval(-1), turnID: "first", paneTitle: { _, _ in nil })
        }
        #expect(deliver(&state)?.body == "Ready to review.")
        #expect(state.repos[0].worktrees[0].lastAgentStop?.stoppedAt == start.addingTimeInterval(2))
        #expect(state.repos[0].worktrees[0].unreadAgentNotices.count == 1)
        state.repos[0].worktrees[0].acknowledgeAttention()
        #expect(deliver(&state) == nil)
        #expect(state.repos[0].worktrees[0].unreadAgentNotices.isEmpty)
    }

    @Test("@spec CONTEXT-76: While additional agents share a worktree, the application shall preserve the primary agent's retained context and identity while retaining additional agents' explicit result notices.")
    func additionalAgentCannotReplacePrimaryContext() {
        let primary = ManagedAgent(name: "Primary", provider: .codex, parent: nil, isPrimary: true)
        let reviewer = ManagedAgent(name: "Reviewer", provider: .codex, parent: nil, isPrimary: false)
        var entry = WorktreeEntry(path: "/wt", branch: "fix")
        entry.agents = [primary, reviewer]
        var state = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [entry])])
        state.recordAgentRecap(.init(title: "Startup fix", completed: "Fixed restoration.", next: "Review.", emoji: "🧪"),
            callerPath: "/wt", reportedAt: start, callerAgentID: primary.id)
        let other = AttentionRecap(title: "Review", completed: "Checked the diff.", next: "Finish.", emoji: "🔬", purposeChanged: true)
        state.recordAgentRecap(other, callerPath: "/wt", reportedAt: start.addingTimeInterval(1), callerAgentID: reviewer.id)
        state.recordAgentRecap(other, callerPath: "/wt", reportedAt: start.addingTimeInterval(1), callerAgentID: "native-subagent")
        state.repos[0].worktrees[0].agents[0] = ManagedAgent(name: "Primary", provider: .codex, parent: nil, status: .closed, isPrimary: true)
        state.recordAgentRecap(other, callerPath: "/wt", reportedAt: start.addingTimeInterval(1), callerAgentID: "native-subagent")
        _ = state.recordStoppedTurn(callerPath: "/wt", runtime: .codex, callerAgentID: reviewer.id,
            sessionID: "review", paneSessionName: nil,
            recap: .init(update: .init(attention: .init(kind: .notice, message: "Review notes ready."))),
            stoppedAt: start.addingTimeInterval(2), paneTitle: { _, _ in nil })
        #expect(state.repos[0].worktrees[0].brief?.title == "Startup fix")
        #expect(state.repos[0].worktrees[0].brief?.completed == "Fixed restoration.")
        #expect(state.repos[0].worktrees[0].emoji == "🧪")
        #expect(state.repos[0].worktrees[0].unreadAgentNotices.first?.notice == "Review notes ready.")
    }

    @Test("@spec CONTEXT-77: When another session submits an explicit ask, the application shall make the newest ask actionable while preserving it across other sessions' routine completions.")
    func newestExplicitQuestionReplacesTheCurrentQuestion() {
        var entry = WorktreeEntry(path: "/wt", branch: "fix")
        func question(_ text: String, owner: String, offset: Double) -> SidebarAgentStop {
            .init(agentName: "Codex", stoppedAt: start.addingTimeInterval(offset),
                recap: .init(update: .init(attention: .init(kind: .ask, question: text))), providerSessionKey: owner)
        }
        entry.recordAgentStop(question("First?", owner: "one", offset: 0))
        entry.recordAgentStop(question("Second?", owner: "two", offset: 1))
        #expect(entry.unseenAgentStop?.question == "Second?")
        entry.recordAgentStop(.init(agentName: "Codex", stoppedAt: start.addingTimeInterval(2), providerSessionKey: "one"))
        #expect(entry.unseenAgentStop?.question == "Second?")
    }

    @Test("@spec CONTEXT-86: If a worktree's primary agent has failed or closed, then the application shall accept retained context from the earliest running agent the user launched there, never from a CLI-added additional agent.")
    func userLaunchedAgentTakesOverContextFromAnEndedPrimary() {
        let primary = ManagedAgent(name: "Primary", provider: .codex, parent: nil, status: .failed, isPrimary: true)
        var additional = ManagedAgent(name: "Reviewer", provider: .codex, parent: nil, isPrimary: false)
        additional.launchOrigin = .cliAgentAdd
        var replacement = ManagedAgent(name: "Replacement", provider: .claude, parent: nil, isPrimary: false)
        replacement.launchOrigin = .userInterface
        var entry = WorktreeEntry(path: "/wt", branch: "fix")
        entry.agents = [primary, additional, replacement]
        var state = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [entry])])

        state.recordAgentRecap(.init(title: "Reviewer", completed: "Reviewed.", next: "Finish."),
            callerPath: "/wt", reportedAt: start, callerAgentID: additional.id)
        #expect(state.repos[0].worktrees[0].brief == nil)

        state.recordAgentRecap(.init(title: "Header wash", completed: "Enlarged it.", next: "Review."),
            callerPath: "/wt", reportedAt: start.addingTimeInterval(1), callerAgentID: replacement.id)
        #expect(state.repos[0].worktrees[0].brief?.title == "Header wash")
        #expect(state.repos[0].worktrees[0].isPrimaryAgent(replacement))
        #expect(!state.repos[0].worktrees[0].isPrimaryAgent(additional))
        // Cards mark one lead: the replacement, not the failed primary it took over from.
        let projected = WorktreePanes(entry: state.repos[0].worktrees[0], repo: state.repos[0],
                                      inputs: WorktreeRowInputs(origin: nil, projectID: "/repo", displayName: "wt")).agents ?? []
        #expect(projected.filter { $0.isPrimary == true }.map(\.name) == ["Replacement"])

        // A live primary keeps ownership.
        state.repos[0].worktrees[0].agents[0] = ManagedAgent(name: "Primary", provider: .codex, parent: nil, isPrimary: true)
        #expect(!state.repos[0].worktrees[0].isPrimaryAgent(replacement))
    }

    @Test func anEndedUserAgentDoesNotHoldContextFromARunningSuccessor() {
        let primary = ManagedAgent(name: "Primary", provider: .codex, parent: nil, status: .failed, isPrimary: true)
        let interrupted = ManagedAgent(name: "Interrupted", provider: .codex, parent: nil, status: .interrupted,
                                       launchOrigin: .userInterface, isPrimary: false)
        let running = ManagedAgent(name: "Running", provider: .claude, parent: nil,
                                   launchOrigin: .userInterface, isPrimary: false)
        var entry = WorktreeEntry(path: "/wt", branch: "fix")
        entry.agents = [primary, interrupted, running]
        #expect(entry.isPrimaryAgent(running))
        #expect(!entry.isPrimaryAgent(interrupted))
    }

    @Test("@spec AGENT-3.52: While a linked worktree has no drawing, the application shall adopt the first valid drawing any agent in that worktree reports, while only the context owner may replace an existing drawing or change the rest of the retained context.")
    func anyAgentMayProvideTheFirstDrawing() {
        let primary = ManagedAgent(name: "Primary", provider: .codex, parent: nil, isPrimary: true)
        var helper = ManagedAgent(name: "Helper", provider: .claude, parent: nil, isPrimary: false)
        helper.launchOrigin = .cliAgentAdd
        var entry = WorktreeEntry(path: "/repo/wt", branch: "fix")
        entry.agents = [primary, helper]
        var state = AppState(repos: [.init(path: "/repo", displayName: "Repo",
            worktrees: [WorktreeEntry(path: "/repo", branch: "main"), entry])])
        let first = "<svg viewBox='0 0 96 64'><circle cx='48' cy='32' r='20' fill='primary'/></svg>"
        let second = first.replacingOccurrences(of: "primary", with: "accent")

        var update = WorktreeContextUpdate(purpose: .init(title: "Helper purpose", context: "Not the owner."))
        update.icon = first
        state.repos[0].worktrees[1].awaitingAgentName = true
        update.worktreeName = "helper-label"
        state.recordAgentRecap(.init(update: update), callerPath: "/repo/wt", reportedAt: start, callerAgentID: helper.id)
        #expect(state.repos[0].worktrees[1].customName == nil)
        #expect(state.repos[0].worktrees[1].drawing?.svg == first)
        #expect(state.repos[0].worktrees[1].brief == nil)

        var replacement = WorktreeContextUpdate(purpose: .init(title: "Helper again", context: "Still not the owner."))
        replacement.icon = second
        state.recordAgentRecap(.init(update: replacement), callerPath: "/repo/wt", reportedAt: start.addingTimeInterval(1),
            callerAgentID: helper.id)
        #expect(state.repos[0].worktrees[1].drawing?.svg == first)
    }

    @Test func legacyAndSparseDrawingsUseTheSameClock() {
        var state = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [.init(path: "/wt", branch: "fix")])])
        let first = "<svg viewBox='0 0 96 64'><circle cx='48' cy='32' r='20' fill='primary'/></svg>"
        let second = first.replacingOccurrences(of: "primary", with: "accent")
        var legacy = AttentionRecap(title: "Fix", completed: "Started.", next: "Test.")
        legacy.icon = first
        state.recordAgentRecap(legacy, callerPath: "/wt", reportedAt: start)
        var update = WorktreeContextUpdate(purpose: .init(title: "New purpose", context: "Changed scope."))
        update.icon = second
        state.recordAgentRecap(.init(update: update), callerPath: "/wt", reportedAt: start.addingTimeInterval(1))
        #expect(state.repos[0].worktrees[0].drawing?.svg == second)
    }
}

@MainActor
@Suite("@spec AGENT-3.53: When any agent in a worktree reports a role, the application shall retain it on that agent with the roles it replaced, whether or not the agent owns the worktree's context, and shall send each agent's role, the agent that started it and what started it to every client, using the first sentence of a launch prompt as the role until the agent reports one.")
struct AgentRoleTests {
    private let start = Date(timeIntervalSinceReferenceDate: 100)

    private func state() -> (AppState, primary: ManagedAgent, helper: ManagedAgent) {
        let primary = ManagedAgent(name: "Primary", provider: .codex, parent: nil, isPrimary: true)
        var helper = ManagedAgent(name: "Helper", provider: .claude,
            parent: .init(member: "wt", worktree: "/repo/wt", runtime: "codex", agentID: nil), isPrimary: false)
        helper.launchOrigin = .cliAgentAdd
        helper.parentManagedAgentID = primary.id
        helper.initialPrompt = "Review the rail change. Report findings only.\nDo not edit files."
        var entry = WorktreeEntry(path: "/repo/wt", branch: "fix")
        entry.agents = [primary, helper]
        return (AppState(repos: [.init(path: "/repo", displayName: "Repo",
            worktrees: [WorktreeEntry(path: "/repo", branch: "main"), entry])]), primary, helper)
    }

    private func role(_ text: String) -> AttentionRecap {
        var update = WorktreeContextUpdate()
        update.role = text
        return .init(update: update)
    }

    private func panes(_ state: AppState) -> WorktreePanes {
        WorktreePanes(entry: state.repos[0].worktrees[1], repo: state.repos[0], inputs: WorktreeRowInputs(origin: nil, projectID: "/repo", displayName: "wt"))
    }

    @Test func aHelperRecordsItsRoleAndKeepsEarlierOnes() {
        var (state, _, helper) = state()
        state.recordAgentRecap(role("Reviews the rail"), callerPath: "/repo/wt", reportedAt: start, callerAgentID: helper.id)
        state.recordAgentRecap(role("Reviews the rail"), callerPath: "/repo/wt", reportedAt: start.addingTimeInterval(1), callerAgentID: helper.id)
        state.recordAgentRecap(role("Reviews every round"), callerPath: "/repo/wt", reportedAt: start.addingTimeInterval(2), callerAgentID: helper.id)
        let agent = state.repos[0].worktrees[1].agents[1]
        #expect(agent.role == "Reviews every round")
        #expect(agent.previousRoles == [.init(text: "Reviews the rail", timestamp: 100)])
        #expect(state.repos[0].worktrees[1].agents[0].role == nil)
        #expect(state.repos[0].worktrees[1].brief == nil)
    }

    @Test func clientsReceiveRoleParentAndStarter() {
        var (state, primary, helper) = state()
        var info = panes(state).agents ?? []
        #expect(info[0].role == nil && info[0].parentAgentID == nil && info[0].startedBy == nil)
        #expect(info[1].role == "Review the rail change.")
        #expect(info[1].parentAgentID == primary.id)
        #expect(info[1].startedBy == "Primary")
        state.recordAgentRecap(role("Reviews every round"), callerPath: "/repo/wt", reportedAt: start, callerAgentID: helper.id)
        info = panes(state).agents ?? []
        #expect(info[1].role == "Reviews every round")
    }

    @Test func theStartupPromptIsNeverARole() {
        var (state, _, _) = state()
        state.repos[0].worktrees[1].agents[1].initialPrompt = WorktreeAgentLaunchCommand.bootstrapPrompt
        #expect(panes(state).agents?[1].role == nil)
    }

    @Test func anAgentStartedFromAnotherWorktreeNamesThatWorktree() {
        var (state, _, _) = state()
        state.repos[0].worktrees[1].agents[1].parentManagedAgentID = nil
        state.repos[0].worktrees[1].agents[1].parent = .init(member: "main", worktree: "/repo", runtime: "claude", agentID: nil)
        #expect(panes(state).agents?[1].startedBy == "main")
    }

    @Test func everyAgentRecordsItsOwnNowSummaryAndMilestonesWithoutMutatingWorktreeBrief() {
        var (state, primary, helper) = state()
        let leadUpdate = AttentionRecap(update: .init(
            purpose: .init(title: "Sidebar sprint", context: "Make cards glanceable."),
            now: .init(summary: "Pushed fix for phone-header tests.", next: "Merge once green."),
            historyEntry: .init(headline: "Fixed phone-header tests", detail: "Updated two assertions.")
        ))
        state.recordAgentRecap(leadUpdate, callerPath: "/repo/wt", reportedAt: start, callerAgentID: primary.id,
                               codeChurn: .init(insertions: 42, deletions: 12))

        let helperUpdate = AttentionRecap(update: .init(
            now: .init(summary: "Auditing MobileAgentGallery diff."),
            historyEntry: .init(headline: "Verified 14 @spec annotations", detail: "All passing.")
        ))
        state.recordAgentRecap(helperUpdate, callerPath: "/repo/wt", reportedAt: start.addingTimeInterval(5),
                               callerAgentID: helper.id, codeChurn: .init(insertions: 42, deletions: 12))

        // Worktree brief stays owned by primary (AGENT-3.52).
        #expect(state.repos[0].worktrees[1].brief?.completed == "Pushed fix for phone-header tests.")
        #expect(state.repos[0].worktrees[1].brief?.history.count == 1)
        #expect(state.repos[0].worktrees[1].brief?.history.first?.agentID == primary.id)
        #expect(state.repos[0].worktrees[1].brief?.history.first?.insertions == 42)
        #expect(state.repos[0].worktrees[1].brief?.history.first?.deletions == 12)

        // Both agents project their own live nowSummary and milestones to clients.
        let projected = panes(state).agents ?? []
        #expect(projected[0].nowSummary == "Pushed fix for phone-header tests.")
        #expect(projected[0].milestones?.map(\.title) == ["Fixed phone-header tests"])
        #expect(projected[1].nowSummary == "Auditing MobileAgentGallery diff.")
        #expect(projected[1].milestones?.map(\.title) == ["Verified 14 @spec annotations"])
        // Only the agent that edits the checkout is credited with its lines.
        #expect(projected[0].milestones?.first?.insertions == 42)
        #expect(projected[1].milestones?.first?.insertions == nil)
        #expect(projected[0].isPrimary == true)
        #expect(projected[1].isPrimary == false)
    }
}
