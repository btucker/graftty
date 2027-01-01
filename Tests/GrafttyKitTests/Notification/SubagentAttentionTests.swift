import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

/// Claude runs PermissionRequest inside subagents with the parent's session ID
/// plus `agent_id`, so the prompt needs an owner of its own.
@MainActor
@Suite("Subagent permission prompts reach Attention")
struct SubagentAttentionTests {
    private func hook(_ event: TeamHookEvent, reason: AgentHookAttentionReason? = nil, subagent: String? = nil,
                      call: String? = nil, subagentsRunning: Bool = false, session: String = "session",
                      stopHookActive: Bool = true, contextRequired: Bool? = nil, agentsInFlight: Bool? = false,
                      runtime: TeamHookRuntime = .claude, worktree: String = "/repo",
                      on platform: ControlRequestCoreTests.RecordingPlatform) async {
        _ = await ControlRequestCore.handleRequest(.teamHook(
            callerWorktree: worktree, callerAgentID: "claude-parent", runtime: runtime, event: event,
            sessionID: session, paneSessionName: platform.paneSession, attentionReason: subagent == nil ? reason : nil,
            stopHookActive: stopHookActive, subagentsRunning: subagentsRunning, contextRequired: contextRequired,
            subagentID: subagent, subagentToolCall: call, subagentAttentionReason: subagent == nil ? nil : reason,
            agentsInFlight: agentsInFlight), platform: platform)
    }

    private func listed(_ platform: ControlRequestCoreTests.RecordingPlatform) async throws -> [AttentionListItem] {
        let response = await ControlRequestCore.handleRequest(
            .listAttention(worktree: "/repo", project: nil, remote: nil, localOnly: true), platform: platform)
        guard case .attentionList(let items)? = response else {
            Issue.record("expected attentionList")
            return []
        }
        return items
    }

    /// The pane's row as every sidebar receives it, with the parent's own hooks reporting busy.
    private func sidebarItem(_ platform: ControlRequestCoreTests.RecordingPlatform) throws -> SidebarActivityItem {
        let repo = platform.state.repos[0]
        let row = WorktreePanes(entry: repo.worktrees[0], repo: repo, inputs: .init(
            origin: nil, projectID: "p", displayName: "repo", liveness: [platform.paneSession: .busy]))
        return try #require(SidebarProjection.activity([row]).first { $0.paneID == platform.paneSession })
    }

    @Test("@spec AGENT-3.61: When a permission prompt surfaces inside a Claude subagent, the application shall raise needs-input attention on the parent session's pane and show that pane as waiting, keep the attention while the parent, another subagent, or another of that subagent's tool calls makes progress or raises and clears attention of its own, and clear it when the prompted tool call, its batch of tool calls, or its subagent finishes, the parent stops with no subagent, teammate, or workflow running, a different Claude session starts in that pane, or the pane's shell reports a finished command.")
    func subagentPromptOutlivesOtherProgress() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", on: platform)
        #expect(try await listed(platform).map(\.paneID) == [platform.paneSession])
        #expect(platform.notifications.count == 1)
        #expect(platform.stateChanges == 1)

        await hook(.postToolUse, on: platform)
        await hook(.postToolUse, subagent: "sub-b", on: platform)
        await hook(.stop, subagentsRunning: true, on: platform)
        #expect(try await listed(platform).count == 1)

        await hook(.postToolUse, subagent: "sub-a", on: platform)
        #expect(try await listed(platform).isEmpty)
    }

    /// A denied or cancelled call runs no PostToolUse. SubagentStop is the next hook that proves
    /// nobody waits, because the parent's Stop clears nothing while another agent runs.
    @Test func finishedSubagentClearsItsDeniedPrompt() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", call: "denied", on: platform)
        await hook(.stop, subagentsRunning: true, on: platform)
        await hook(.postToolUseFailure, subagent: "sub-b", on: platform)
        #expect(try await listed(platform).count == 1)
        await hook(.postToolUseFailure, subagent: "sub-a", on: platform)
        #expect(try await listed(platform).isEmpty)
    }

    /// Claude may exempt a subagent from SubagentStop, as it does for web-fetch.
    @Test func parentStopClearsAFinishedSubagentsPrompt() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", on: platform)
        await hook(.stop, agentsInFlight: nil, on: platform)
        #expect(try await listed(platform).count == 1, "A missing registry leaves the owner unknown")
        await hook(.stop, agentsInFlight: true, on: platform)
        #expect(try await listed(platform).count == 1, "A teammate or workflow agent can still own the prompt")
        await hook(.stop, on: platform)
        #expect(platform.state.repos[0].worktrees[0].paneAttention.isEmpty)
    }

    /// Saving the cleared prompt can fail on a full disk, but the parent's turn still finished.
    @Test func failedSaveStillRecordsTheParentsStop() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", call: "one", on: platform)
        platform.saveError = CocoaError(.fileWriteOutOfSpace)
        await hook(.stop, on: platform)
        #expect(platform.state.repos[0].worktrees[0].paneAttention.isEmpty)
        #expect(platform.state.repos[0].worktrees[0].lastAgentStop != nil)
    }

    /// Claude runs reads in parallel, so a sibling can finish while the prompt is still open.
    @Test func parallelToolCallKeepsTheOpenPrompt() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", call: "read-outside", on: platform)
        await hook(.postToolUse, subagent: "sub-a", call: "read-inside", on: platform)
        #expect(try await listed(platform).count == 1)
        await hook(.postToolUse, subagent: "sub-a", call: "read-outside", on: platform)
        #expect(try await listed(platform).isEmpty)
    }

    /// Claude shows queued dialogs in order, so the last prompt raised is the last one answered.
    @Test func secondParallelPromptOutlivesTheFirst() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", call: "first", on: platform)
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", call: "second", on: platform)
        await hook(.postToolUse, subagent: "sub-a", call: "first", on: platform)
        #expect(try await listed(platform).count == 1)
        await hook(.postToolUseFailure, subagent: "sub-a", call: "second", on: platform)
        #expect(try await listed(platform).isEmpty)
    }

    /// A pane shows one prompt at a time. Whichever is answered first, the other must still show.
    @Test(arguments: [true, false], [true, false])
    func parentAndSubagentPromptsBothStayUntilAnswered(parentFirst: Bool, answerParentFirst: Bool) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        func ask(parent: Bool) async {
            await hook(.permissionRequest, reason: parent ? .question : .permission, subagent: parent ? nil : "sub-a",
                       call: parent ? nil : "one", on: platform)
        }
        func answer(parent: Bool) async {
            await hook(.postToolUse, subagent: parent ? nil : "sub-a", call: parent ? nil : "one", on: platform)
        }
        await ask(parent: parentFirst)
        await ask(parent: !parentFirst)
        await ask(parent: true)
        #expect(platform.notifications.count == 2, "A repeated signal is not a new prompt")
        await answer(parent: answerParentFirst)
        let left = try #require(platform.state.repos[0].worktrees[0].paneAttention.values.first)
        #expect(left.isSubagentPrompt == answerParentFirst)
        #expect(left.openItems.count == 1)
        #expect(try await listed(platform).count == 1)
        await answer(parent: !answerParentFirst)
        #expect(try await listed(platform).isEmpty)
    }

    @Test func everySubagentPromptStaysUntilItsOwnAnswer() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let calls = [("sub-a", "one"), ("sub-b", "one"), ("sub-a", "two")]
        for (subagent, call) in calls {
            await hook(.permissionRequest, reason: .permission, subagent: subagent, call: call, on: platform)
        }
        for (index, (subagent, call)) in calls.enumerated() {
            let open = platform.state.repos[0].worktrees[0].paneAttention.values.first?.openItems.count
            #expect(open == calls.count - index)
            await hook(.postToolUse, subagent: subagent, call: call, on: platform)
        }
        #expect(platform.state.repos[0].worktrees[0].paneAttention.isEmpty)
    }

    @Test("@spec AGENT-3.62: When a notification arrives at a pane or worktree where an agent's prompt is unanswered, the application shall show the notification, keep treating the pane as waiting at a prompt, and show the prompt again once the notification clears.",
          arguments: ["sub-a", nil])
    func promptReturnsAfterANotificationOnItsPane(subagent: String?) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let slot = try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        await hook(.permissionRequest, reason: .permission, subagent: subagent, call: "one", on: platform)
        let prompt = try #require(platform.state.repos[0].worktrees[0].paneAttention[slot])
        // Two events can share a clock tick. Only the notification owns its timer.
        let notice = Attention(text: "Build done", timestamp: prompt.timestamp)
        let clears: [(inout WorktreeEntry) -> Void] = [
            { $0.viewAttention() }, { $0.viewPaneAttention(slot) },
            { $0.clearPaneAttentionIfTimestamp(notice.timestamp, for: slot) },
        ]
        for clear in clears {
            var worktree = platform.state.repos[0].worktrees[0]
            worktree.setAttention(notice, pane: slot)
            worktree.setAttention(notice, pane: slot)
            let metadata = SidebarHostNavigation.metadata(for: worktree, projectID: "p", folders: [])
            #expect(metadata.waitingBehindNotification == [slot.id.uuidString])
            #expect(worktree.paneAttention[slot]?.text == "Build done")
            #expect(worktree.paneAttention[slot]?.awaitsAnswer == true, "Typing into the pane would answer the prompt")
            clear(&worktree)
            worktree.clearPaneAttentionIfTimestamp(notice.timestamp, for: slot)
            #expect(worktree.paneAttention[slot]?.timestamp == prompt.timestamp)
            #expect(worktree.paneAttention[slot]?.providerSessionKey == prompt.providerSessionKey)
        }
        platform.state.repos[0].worktrees[0].setAttention(notice, pane: slot)
        platform.state.applyUserClear(path: "/repo", paneSessionName: platform.paneSession)
        let left = try #require(platform.state.repos[0].worktrees[0].paneAttention[slot])
        #expect(left.providerSessionKey == prompt.providerSessionKey)
        #expect(left.openItems.count == 1)
        platform.state.applyUserClear(path: "/repo", paneSessionName: platform.paneSession)
        #expect(platform.state.repos[0].worktrees[0].paneAttention.isEmpty)
    }

    /// The shell reports a finished command once Claude itself has exited, so nobody can answer its prompts.
    @Test func finishedCommandEndsThePromptsInItsPane() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let slot = try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", call: "one", on: platform)
        let badge = Attention(text: "✓", timestamp: Date(), clearAfter: 3, source: .commandFinished)
        platform.state.repos[0].worktrees[0].setAttention(badge, pane: slot)
        #expect(platform.state.repos[0].worktrees[0].paneAttention[slot] == badge)
        platform.state.repos[0].worktrees[0].clearPaneAttentionIfTimestamp(badge.timestamp, for: slot)
        #expect(platform.state.repos[0].worktrees[0].paneAttention.isEmpty)
    }

    /// Mac and mobile sidebars hide whatever is older than their last dismissal at the same pane.
    @Test func dismissingOnePromptShowsTheNext() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        var sidebar = SidebarAttentionWorkspace()
        for subagent in ["sub-a", "sub-b", "sub-c"] {
            await hook(.permissionRequest, reason: .permission, subagent: subagent, call: "one", on: platform)
        }
        for left in [2, 1, 0] {
            let shown = try sidebarItem(platform)
            let occurrence = try #require(shown.occurrence)
            #expect(!sidebar.isDismissed(shown), "The next prompt must not count as already dismissed")
            sidebar.merge([shown])
            sidebar.dismissOccurrence(shown)
            #expect(sidebar.isDismissed(shown))
            #expect(SidebarHostNavigation.acknowledge(
                in: &platform.state, worktreeID: "/repo", paneID: platform.paneSession, occurrence: occurrence))
            #expect((platform.state.repos[0].worktrees[0].paneAttention.values.first?.openItems.count ?? 0) == left)
        }
    }

    @Test func waitingPromptsSurviveARelaunch() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", call: "one", on: platform)
        await hook(.permissionRequest, reason: .question, on: platform)
        let saved = platform.state.repos[0].worktrees[0]
        let restored = try JSONDecoder().decode(WorktreeEntry.self, from: JSONEncoder().encode(saved))
        #expect(restored.paneAttention == saved.paneAttention)
        #expect(restored.paneAttention.values.first?.openItems.count == 2)
    }

    /// The parent's own hooks report busy while its subagent waits, and Needs you skips busy panes.
    @Test func openPromptShowsThePaneAsWaiting() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        func pane() throws -> SidebarActivityItem { try sidebarItem(platform) }
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", call: "one", on: platform)
        #expect(try pane().needsAttention)
        #expect(try pane().isBusy == false)
        await hook(.postToolUse, subagent: "sub-a", call: "one", on: platform)
        #expect(try pane().isBusy)
        await hook(.permissionRequest, reason: .permission, on: platform)
        #expect(try pane().isBusy, "The parent's own prompt already updates liveness")
    }

    /// `/clear` ends the session whose Stop would have cleared the prompt.
    @Test func newSessionInThePaneClearsTheOldSessionsPrompt() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", call: "one", on: platform)
        await hook(.sessionStart, on: platform)
        #expect(try await listed(platform).count == 1, "Compaction keeps the session and its subagents")
        await hook(.sessionStart, session: "new", runtime: .codex, on: platform)
        #expect(try await listed(platform).count == 1, "Another provider does not replace the Claude session")
        await hook(.sessionStart, session: "new", on: platform)
        #expect(try await listed(platform).isEmpty)
    }

    /// `cd` and EnterWorktree move the parent's hooks to another worktree. Its subagents'
    /// prompts stay in the worktree where the session started, which owns the pane.
    @Test(arguments: [TeamHookEvent.stop, .sessionStart])
    func parentInAnotherWorktreeClearsThePrompt(event: TeamHookEvent) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.state.repos[0].worktrees.append(WorktreeEntry(path: "/repo/entered", branch: "entered", state: .running))
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", call: "one", on: platform)
        #expect(platform.state.repos[0].worktrees[0].paneAttention.count == 1)
        await hook(event, session: event == .stop ? "session" : "new", worktree: "/repo/entered", on: platform)
        #expect(platform.state.repos[0].worktrees[0].paneAttention.isEmpty)
    }

    /// No later hook from a terminated session can clear a prompt that no pane owns.
    @Test func terminatedAgentTakesItsSubagentsWorktreePromptAlong() throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let slot = try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        var agent = ManagedAgent(name: "Claude", provider: .claude, parent: nil)
        agent.paneSlotID = slot
        agent.paneSessionID = platform.state.repos[0].worktrees[0].paneSessions[slot]
        let session = UUID().uuidString.lowercased()
        agent.providerSessionID = session
        _ = agent.observeWaiting(false)
        platform.state.repos[0].worktrees[0].agents = [agent]
        for (owner, isCleared) in [("other", false), (session, true)] {
            platform.state.repos[0].worktrees[0].attention = nil
            _ = platform.state.recordAgentAttention(callerPath: "/repo", callerAgentID: nil, runtime: .claude,
                reason: .permission, sessionID: owner, paneSessionName: nil, subagentID: "sub-a", toolCall: "one")
            var worktree = platform.state.repos[0].worktrees[0]
            #expect(worktree.attention != nil)
            try worktree.recordTermination(agent)
            #expect((worktree.attention == nil) == isCleared)
        }
    }

    @Test func stopThatRequestsARecapStillSavesTheClearedPrompt() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", call: "one", on: platform)
        let saves = platform.stateChanges
        await hook(.stop, stopHookActive: false, contextRequired: true, on: platform)
        #expect(platform.state.repos[0].worktrees[0].lastAgentStop == nil, "The Stop asked for a recap")
        #expect(platform.state.repos[0].worktrees[0].paneAttention.isEmpty)
        #expect(platform.stateChanges == saves + 1)
    }

    @Test func subagentHooksDoNotReportParentActivity() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "sub-a", on: platform)
        await hook(.postToolUse, subagent: "sub-a", on: platform)
        #expect(platform.liveness.isEmpty)
        #expect(platform.state.repos[0].worktrees[0].agents.isEmpty)
        #expect(platform.state.repos[0].worktrees[0].agentProgressTimes.isEmpty)
    }

    @Test func onlyAttentionHooksAreForwardedForSubagents() {
        let payload: [String: Any] = ["session_id": "session", "agent_id": "sub-a"]
        func forwarded(_ event: TeamHookEvent, _ reason: AgentHookAttentionReason? = nil,
                       runtime: TeamHookRuntime = .claude, payload: [String: Any]) -> String? {
            AgentStopHookFilter.attentionSubagentID(runtime: runtime, event: event, reason: reason, stdinJSON: payload)
        }
        #expect(forwarded(.permissionRequest, .permission, payload: payload) == "sub-a")
        #expect(forwarded(.postToolUse, payload: payload) == "sub-a")
        #expect(forwarded(.postToolUseFailure, payload: payload) == "sub-a")
        #expect(forwarded(.stop, payload: payload) == "sub-a")
        for event: TeamHookEvent in [.sessionStart, .userPromptSubmit, .preToolUse] {
            #expect(forwarded(event, payload: payload) == nil)
        }
        // A teammate's plan goes to the lead agent, so its ExitPlanMode call asks the user nothing.
        // Claude runs PermissionRequest as well when a plan or a question does reach the user.
        #expect(forwarded(.preToolUse, .planReview, payload: payload) == nil)
        #expect(forwarded(.permissionRequest, .planReview, payload: payload) == "sub-a")
        #expect(forwarded(.permissionRequest, .permission, payload: ["session_id": "session"]) == nil)
        #expect(forwarded(.postToolUse, runtime: .codex, payload: payload) == nil)
    }

    @Test func subagentIDSurvivesTheWire() throws {
        let request = TeamHookRequest(callerWorktree: "/repo", runtime: .claude, event: .permissionRequest,
                                      sessionID: "session", paneSessionName: nil, subagentID: "sub-a",
                                      subagentToolCall: "call", subagentAttentionReason: .question, agentsInFlight: true)
        let data = try JSONEncoder().encode(request)
        #expect(try JSONDecoder().decode(TeamHookRequest.self, from: data) == request)
    }

    @Test("@spec AGENT-3.63: When a covered permission becomes visible again, the application shall order it after the previous display while preserving its original time for cleanup and notifications.")
    func intermediateSnapshotCanBeSkipped() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        var sidebar = SidebarAttentionWorkspace()
        await hook(.permissionRequest, reason: .permission, subagent: "a", on: platform)
        let original = try sidebarItem(platform)
        for id in ["b", "c"] {
            await hook(.permissionRequest, reason: .permission, subagent: id, on: platform)
        }
        let shown = try sidebarItem(platform)
        let occurrence = try #require(shown.occurrence)
        sidebar.merge([shown])
        sidebar.dismissOccurrence(shown)
        #expect(SidebarHostNavigation.acknowledge(in: &platform.state, worktreeID: "/repo",
            paneID: platform.paneSession, occurrence: occurrence))
        await hook(.postToolUse, subagent: "b", on: platform)
        let restored = try sidebarItem(platform)
        #expect(restored.occurrence?.timestamp == original.occurrence?.timestamp)
        sidebar.merge([restored])
        #expect(!sidebar.isDismissed(restored))
        #expect(sidebar.items.count == 1)
    }

    @Test func dismissalDoesNotFenceAnEarlierStop() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "a", on: platform)
        let initial = try sidebarItem(platform)
        let raised = try #require(initial.occurrence?.timestamp)
        _ = platform.state.applyUserNotify(path: "/repo", text: "done", clearAfter: nil,
            paneSessionName: platform.paneSession, now: raised.addingTimeInterval(2))
        platform.state.applyUserClear(path: "/repo", paneSessionName: platform.paneSession)
        #expect(try sidebarItem(platform).occurrence?.timestamp == raised)
        let cleared = platform.state.clearSubagentAttention(callerAgentID: nil, runtime: .claude,
            sessionID: "session", progressedAt: raised.addingTimeInterval(1))
        #expect(cleared)
    }

    @Test func parentPaneOwnsThePromptAfterChangingDirectories() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.state.repos[0].worktrees.append(WorktreeEntry(path: "/other", branch: "other", state: .running))
        await hook(.permissionRequest, reason: .permission, subagent: "child", worktree: "/other", on: platform)
        #expect(platform.state.worktree(forPath: "/other")?.attention == nil)
        #expect(try await listed(platform).map(\.paneID) == [platform.paneSession])
        #expect(platform.notifications.first?.userInfo["worktree_path"] == "/repo")
    }

    @Test(arguments: [true, false])
    func identicalConcurrentRequestsWaitForBatchCompletion(dismissFirst: Bool) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let request = TeamHookRequest(callerWorktree: "/repo", runtime: .claude, event: .permissionRequest,
            sessionID: "session", paneSessionName: platform.paneSession, subagentID: "a",
            subagentToolCall: "read", subagentAttentionReason: .permission)
        let t = Date(timeIntervalSinceReferenceDate: 100)
        platform.state.applyPromptHook(request, at: t)
        if dismissFirst { platform.state.applyUserClear(path: "/repo", paneSessionName: platform.paneSession) }
        platform.state.applyPromptHook(request, at: t.addingTimeInterval(1))
        await hook(.postToolUse, subagent: "a", call: "read", on: platform)
        #expect(try await listed(platform).count == 1)
        await hook(.postToolUse, subagent: "a", on: platform)
        #expect(try await listed(platform).isEmpty)
    }

    @Test(arguments: ["a", nil])
    func delayedPermissionRespectsNewerPaneEvents(subagent: String?) throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let slot = try #require(platform.state.worktree(forPath: "/repo")?.splitTree.allLeaves.first)
        let request = TeamHookRequest(callerWorktree: "/repo", runtime: .claude, event: .permissionRequest,
            sessionID: "session", paneSessionName: platform.paneSession, attentionReason: subagent == nil ? .permission : nil,
            subagentID: subagent, subagentAttentionReason: subagent == nil ? nil : .permission)
        let t = Date()
        for source: AttentionSource in [.userNotify, .commandFinished] {
            let newer = Attention(text: "Finished", timestamp: t, source: source)
            platform.state.repos[0].worktrees[0].setAttention(newer, pane: slot)
            platform.state.applyPromptHook(request, at: t.addingTimeInterval(-1))
            let shown = try #require(platform.state.worktree(forPath: "/repo")?.paneAttention[slot])
            #expect(shown.source == source)
            #expect(shown.awaitsAnswer == (source == .userNotify))
        }
    }

    @Test func pendingAndDismissedPermissionsStillOwnTerminalInput() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let session = platform.paneSession
        let request = TeamHookRequest(callerWorktree: "/repo", runtime: .claude, event: .permissionRequest,
            sessionID: "session", paneSessionName: session, subagentID: "a", subagentAttentionReason: .permission)
        platform.onDrainAttentionHandoff = { [unowned platform] in
            platform.state.applyPromptHook(request)
        }
        func explain() async -> WorktreeManagementResponse {
            await AttentionExplainDelivery.deliver(worktreeID: "/repo", paneID: session, platform: platform)
        }
        guard case .error = await explain() else { Issue.record("sent Enter to a pending permission"); return }
        platform.onDrainAttentionHandoff = nil
        let occurrence = try #require(sidebarItem(platform).occurrence)
        #expect(SidebarHostNavigation.acknowledge(in: &platform.state, worktreeID: "/repo",
            paneID: session, occurrence: occurrence))
        #expect(try await listed(platform).isEmpty)
        guard case .error = await explain() else { Issue.record("sent Enter to a dismissed permission"); return }
        #expect(platform.platformRequests.isEmpty)
        await hook(.postToolUse, subagent: "a", on: platform)
        #expect(await explain() == .ok)
    }

    @Test func unknownReasonDoesNotClearAPermission() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "a", on: platform)
        let request = TeamHookRequest(callerWorktree: "/repo", runtime: .claude, event: .permissionRequest,
            sessionID: "session", paneSessionName: platform.paneSession, subagentID: "a", subagentAttentionReason: .question)
        let future = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
            .replacingOccurrences(of: "question", with: "future")
        let decoded = try JSONDecoder().decode(TeamHookRequest.self, from: Data(future.utf8))
        #expect(decoded.subagentAttentionReason == nil)
        platform.state.applyPromptHook(decoded)
        #expect(try await listed(platform).count == 1)
    }

    @Test func batchedNotificationsTrackTheirOwnPrompt() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        await hook(.permissionRequest, reason: .permission, subagent: "a", on: platform)
        await hook(.permissionRequest, reason: .question, subagent: "b", on: platform)
        await hook(.postToolUse, subagent: "b", on: platform)
        let shown = try #require(platform.state.worktree(forPath: "/repo")?.paneAttention.values.first)
        let current = platform.notifications.filter { $0.isOpenPrompt(in: shown) }
        #expect(current == [platform.notifications[0]])
    }

    @Test func dismissingAParentDoesNotGiveInputToItsChild() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let slot = try #require(platform.state.worktree(forPath: "/repo")?.splitTree.allLeaves.first)
        await hook(.permissionRequest, reason: .permission, subagent: "child", on: platform)
        await hook(.permissionRequest, reason: .question, on: platform)
        platform.state.applyUserClear(path: "/repo", paneSessionName: platform.paneSession)
        await hook(.postToolUse, subagent: "child", on: platform)
        #expect(try await listed(platform).isEmpty)
        #expect(platform.state.repos[0].worktrees[0].promptOwnsInput(in: slot))
        await hook(.postToolUse, on: platform)
        #expect(!platform.state.repos[0].worktrees[0].promptOwnsInput(in: slot))
    }
}
