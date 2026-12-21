import Testing
@testable import GrafttyKit

@Suite("RoutableEvent classifier")
struct RoutableEventTests {

    @Test func prStateChangedNonMergeIsState() {
        let event = RoutableEvent(channelEventType: "pr_state_changed", attrs: ["to": "open"])
        #expect(event == .prStateChanged)
    }

    @Test func prStateChangedToMergedIsMerged() {
        let event = RoutableEvent(channelEventType: "pr_state_changed", attrs: ["to": "merged"])
        #expect(event == .prMerged)
    }

    @Test func prStateChangedClosedIsState() {
        let event = RoutableEvent(channelEventType: "pr_state_changed", attrs: ["to": "closed"])
        #expect(event == .prStateChanged)
    }

    @Test func ciConclusionChangedClassifies() {
        let event = RoutableEvent(channelEventType: "ci_conclusion_changed", attrs: [:])
        #expect(event == .ciConclusionChanged)
    }

    @Test func mergeStateChangedClassifies() {
        let event = RoutableEvent(channelEventType: "merge_state_changed", attrs: [:])
        #expect(event == .mergabilityChanged)
    }

    @Test func optInLifecycleWireTypesClassifyAndFormat() {
        #expect(RoutableEvent(channelEventType: TeamChannelEvents.WireType.autoTrackFailed, attrs: [:]) == .autoTrackFailed)
        #expect(RoutableEvent(channelEventType: TeamChannelEvents.WireType.worktreeAskPending, attrs: [:]) == .worktreeAskPending)
        #expect(RoutableEvent(channelEventType: TeamChannelEvents.WireType.worktreeBlockerChanged, attrs: [:]) == .worktreeBlockerChanged)
        #expect(RoutableEvent(channelEventType: TeamChannelEvents.WireType.agentLifecycle, attrs: [:]) == .agentLifecycle)

        #expect(RoutableEvent.autoTrackFailed.wireType == "auto_track_failed")
        #expect(RoutableEvent.worktreeAskPending.wireType == "worktree_ask_pending")
        #expect(RoutableEvent.worktreeBlockerChanged.wireType == "worktree_blocker_changed")
        #expect(RoutableEvent.agentLifecycle.wireType == "agent_lifecycle")

        #expect(RoutableEvent.autoTrackFailed.defaultDeliveryMode == .quiet)
        #expect(RoutableEvent.worktreeAskPending.defaultDeliveryMode == .quiet)
        #expect(RoutableEvent.worktreeBlockerChanged.defaultDeliveryMode == .quiet)
        #expect(RoutableEvent.agentLifecycle.defaultDeliveryMode == .quiet)
        #expect(RoutableEvent.prMerged.defaultDeliveryMode == .wake)

        #expect(RoutableEvent.autoTrackFailed.defaultBody(attrs: ["mode": "merge", "branch": "feat", "detail": "conflict"]).contains("feat"))
        #expect(RoutableEvent.worktreeAskPending.defaultBody(attrs: ["worktree_name": "feat", "agent": "Claude", "question": "Proceed?"]).contains("Proceed?"))
        #expect(RoutableEvent.worktreeBlockerChanged.defaultBody(attrs: ["worktree_name": "feat", "transition": "blocked", "reason": "CI"]).contains("blocked"))
        #expect(RoutableEvent.agentLifecycle.defaultBody(attrs: ["agent_name": "Codex", "worktree_name": "feat", "status": "failed", "detail": "exit 1"]).contains("failed"))
    }

    @Test func autoTrackFailedReportsAffectedWorktreeAndSanitizesBoundedDiagnostics() {
        let noisyDetail = "\u{1B}[31mgit merge exited with status 1.\u{1B}[0m\nCONFLICT in a.swift\n"
            + String(repeating: "secret-diff-line ", count: 100)
        let handoff = GitAutoTracking.Handoff(
            path: "/repo/.worktrees/alice",
            branch: "main",
            stash: nil,
            detail: noisyDetail,
            repoPath: "/repo"
        )
        let event = TeamChannelEvents.autoTrackFailed(handoff, worktreeBranch: "alice", worktreeName: "alice")
        guard case let .event(_, attrs, body) = event else {
            Issue.record("Expected event")
            return
        }
        #expect(attrs["worktree"] == "/repo/.worktrees/alice")
        #expect(attrs["branch"] == "alice")
        #expect(attrs["upstream_branch"] == "main")
        #expect(body.contains("alice (/repo/.worktrees/alice)"))
        #expect(!body.contains("failed on main"))
        #expect(!body.contains("\n"))
        #expect(!body.contains("\u{1B}"))
        #expect((attrs["detail"] ?? "").utf8.count <= 200)
        #expect(attrs["detail"]?.hasSuffix("…") == true)

        // Even without an explicit worktreeBranch override, merge handoffs
        // never blame the upstream branch (`main`).
        let fallbackEvent = TeamChannelEvents.autoTrackFailed(handoff)
        guard case let .event(_, fallbackAttrs, fallbackBody) = fallbackEvent else {
            Issue.record("Expected fallback event")
            return
        }
        #expect(fallbackAttrs["branch"] == nil)
        #expect(fallbackBody.contains("alice (/repo/.worktrees/alice)"))
        #expect(!fallbackBody.contains("failed on main"))
    }

    @Test func unknownTypeReturnsNil() {
        #expect(RoutableEvent(channelEventType: "team_message", attrs: [:]) == nil)
        #expect(RoutableEvent(channelEventType: "made_up", attrs: [:]) == nil)
    }
}
