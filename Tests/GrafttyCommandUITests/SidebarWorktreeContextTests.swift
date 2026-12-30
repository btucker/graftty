import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@MainActor
struct SidebarWorktreeContextTests {
    private func stop(_ time: Double = 100) -> SidebarAgentStop {
        .init(agentName: "Codex", stoppedAt: Date(timeIntervalSinceReferenceDate: time),
              recap: .init(title: "Reconnect", context: "Sleeping Mac", completed: "Reproduced", next: "Implement", need: "Retry silently?"),
              providerSessionKey: "agent")
    }

    private func worktree(unseen: SidebarAgentStop? = nil, last: SidebarAgentStop? = nil,
                          progress: [String: Double] = [:], path: String = "/wt", stableID: String? = nil, state: WorktreeWireState = .running, attention: String? = nil,
                          brief: WorktreeBrief? = nil) -> WorktreePanes {
        .init(path: path, displayName: "Task", repoDisplayName: "Project", displayBranch: "task",
              state: state, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: attention,
              layout: nil, sidebar: .init(id: stableID ?? path, projectID: "p", unseenAgentStop: unseen,
                                         lastAgentStop: last, brief: brief, agentProgressTimes: progress))
    }

    @Test("@spec CONTEXT-57.4: If the worktree’s retained report points to a missing pane and exactly one active agent remains, then the application shall use that agent’s pane for the scrollback map and history jumps on Mac and mobile.")
    func transcriptUsesTheLiveAgentAfterTheReviewerCloses() {
        let primary = PaneLayoutNode.leaf(sessionName: "primary", title: "Shell", attentionText: nil,
                                          isBusy: false, attentionSource: nil)
        let codex = PaneLayoutNode.leaf(sessionName: "codex", title: "Codex", attentionText: nil,
                                        isBusy: false, attentionSource: nil)
        let layout = PaneLayoutNode.split(direction: .horizontal, ratio: 0.5, left: primary, right: codex)
        let previousAgent = SidebarAgentStop(agentName: "Claude", stoppedAt: .now, paneSlotID: "closed-slot")
        let failed = AgentSessionInfo(id: "failed", name: "Primary", provider: "codex",
                                      status: "failed", sessionName: "primary")
        let running = AgentSessionInfo(id: "running", name: "Codex", provider: "codex",
                                       status: "running", sessionName: "codex")
        let closed = AgentSessionInfo(id: "closed", name: "Claude", provider: "claude",
                                      status: "closed", sessionName: nil, retainedSessionName: "review")
        let row = WorktreePanes(path: "/wt", displayName: "Task", repoDisplayName: "Project", displayBranch: "task",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: layout,
            sidebar: .init(id: "/wt", projectID: "p", paneIDs: ["primary": "failed-slot", "codex": "live-slot"],
                           lastAgentStop: previousAgent), agents: [failed, running, closed])

        let context = SidebarWorktreeContext(worktree: row)
        #expect(context.agentPaneID == nil)
        #expect(context.transcriptPaneID == "codex")
        #expect(context.item.agentStop == previousAgent)
        #expect(SidebarWorktreeContext(worktree: row.with(agents: [failed, closed])).transcriptPaneID == nil)
    }

    @Test("@spec CONTEXT-57.6: While several agent panes are open in a worktree, the application shall offer a scrollback map in each live agent pane, independent of which agent submitted the latest report.")
    func codexAndClaudeBothGetRailsWhenClaudeLastReported() {
        let shell = PaneLayoutNode.leaf(sessionName: "shell", title: "Shell", attentionText: nil, isBusy: false, attentionSource: nil)
        let claude = PaneLayoutNode.leaf(sessionName: "claude", title: "Claude", attentionText: nil, isBusy: false, attentionSource: nil)
        let codex = PaneLayoutNode.leaf(sessionName: "codex", title: "Codex", attentionText: nil, isBusy: true, attentionSource: nil)
        let layout = PaneLayoutNode.split(direction: .horizontal, ratio: 0.5, left: shell,
            right: .split(direction: .horizontal, ratio: 0.5, left: claude, right: codex))
        let agents = [
            AgentSessionInfo(id: "a", name: "Claude", provider: "claude", status: "waiting", sessionName: "claude"),
            AgentSessionInfo(id: "b", name: "Codex", provider: "codex", status: "running", sessionName: "codex"),
            AgentSessionInfo(id: "c", name: "Failed", provider: "codex", status: "failed", sessionName: "shell"),
        ]
        let stop = SidebarAgentStop(agentName: "Claude", stoppedAt: .now, paneSlotID: "claude-slot")
        let row = WorktreePanes(path: "/wt", displayName: "Task", repoDisplayName: "Project", displayBranch: "task",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: layout,
            sidebar: .init(id: "/wt", projectID: "p", paneIDs: ["claude": "claude-slot", "codex": "codex-slot"],
                           lastAgentStop: stop), agents: agents)
        let context = SidebarWorktreeContext(worktree: row)
        #expect(context.transcriptPaneID == "claude")
        #expect(context.scrollbackPaneIDs == ["claude", "codex"])

        // Each rail looks only for the messages that its own agent received (CONTEXT-133).
        var identified = agents
        identified[0].nativeAgentID = "claude-1"
        identified[1].nativeAgentID = "codex-1"
        let timeline = WorktreeTimeline(context)
        #expect(["claude", "codex", "shell"].map { timeline.inTerminal($0, of: row.with(agents: identified)).terminalAgentID }
            == ["claude-1", "codex-1", nil])
    }

    @Test func launchingAgentPanesKeepTheirRailThroughStartup() {
        let shell = PaneLayoutNode.leaf(sessionName: "shell", title: "Shell", attentionText: nil, isBusy: false, attentionSource: nil)
        let codex = PaneLayoutNode.leaf(sessionName: "codex", title: "Codex", attentionText: nil, isBusy: false, attentionSource: nil)
        let layout = PaneLayoutNode.split(direction: .horizontal, ratio: 0.5, left: shell, right: codex)
        func row(_ status: String) -> WorktreePanes {
            WorktreePanes(path: "/wt", displayName: "Task", repoDisplayName: "Project", displayBranch: "task",
                state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: layout,
                sidebar: .init(id: "/wt", projectID: "p", paneIDs: ["codex": "codex-slot"]),
                agents: [AgentSessionInfo(id: "a", name: "Codex", provider: "codex", status: status, sessionName: "codex")])
        }
        // The rail's gutter narrows the terminal, so it must not appear only once the provider reports in.
        for status in ["starting", "running", "waiting", "awaiting-cleanup"] {
            #expect(SidebarWorktreeContext(worktree: row(status)).scrollbackPaneIDs == ["codex"], "status \(status)")
        }
        #expect(SidebarWorktreeContext(worktree: row("starting")).transcriptPaneID == nil)
        #expect(SidebarWorktreeContext(worktree: row("running")).transcriptPaneID == "codex")
    }

    @Test("@spec LAYOUT-2.191: When an agent publishes a routine stopped-turn recap without an explicit request for the user, the application shall retain the recap without marking the worktree as needing input.")
    func routineStopsAreUpdatesNotRequests() {
        for need: String? in [nil, "", " \n"] {
            let report = SidebarAgentStop(agentName: "Codex", stoppedAt: Date(),
                recap: .init(title: "Workspace design", completed: "Installed on phone", next: "Check layout", need: need))
            let context = SidebarWorktreeContext(worktree: worktree(unseen: report, last: report))
            #expect(context.pending.isEmpty)
            #expect(context.question == nil)
            #expect(context.brief?.completed == "Installed on phone")
        }
        let unknown = SidebarAgentStop(agentName: "Codex", stoppedAt: Date())
        #expect(SidebarWorktreeContext(worktree: worktree(unseen: unknown)).pending.isEmpty)
        #expect(SidebarWorktreeContext(worktree: worktree(unseen: stop())).question == "Retry silently?")
    }

    @Test("@spec LAYOUT-2.125: When a worktree has a pending agent question, the application shall keep a two-line question preview inline after opening the worktree until it is explicitly dismissed, superseded, or its agent resumes, while retaining the recap for preview.")
    func questionFollowsPendingOccurrence() throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let navigation = SidebarNavigationState(prefix: "context", defaults: defaults)
        let row = worktree(unseen: stop(), last: stop())
        let initial = navigation.worktreeContext(row)
        #expect(initial.question == "Retry silently?")
        #expect(initial.pending.count == 1)
        let failed = navigation.beginOpening(initial.item)
        navigation.finishOpening(failed, succeeded: false)
        #expect(navigation.worktreeContext(row).question != nil)
        let opening = navigation.beginOpening(initial.item)
        navigation.finishOpening(opening, succeeded: true)
        #expect(navigation.worktreeContext(row).question == "Retry silently?")
        #expect(navigation.worktreeContext(row).pending.count == 1)
        let restored = SidebarNavigationState(prefix: "context", defaults: defaults)
        #expect(restored.worktreeContext(row).question == "Retry silently?")
        #expect(navigation.worktreeContext(row).item.agentStop?.recap == stop().recap)
        #expect(navigation.worktreeContext(worktree(unseen: stop(101), last: stop(101))).question != nil)
        #expect(navigation.worktreeContext(worktree(last: stop(), progress: ["agent": 110])).question == nil)
        #expect(navigation.worktreeContext(worktree(last: stop(), progress: ["agent": 110])).isRunning)
    }

    @Test("@spec LAYOUT-2.126: When a remote client receives a retained agent recap, the application shall expose its context without counting it as a pending request and decode snapshots from older hosts without a retained recap.")
    func retainedReportAndOldSnapshots() throws {
        let row = worktree(last: stop())
        let restored = try JSONDecoder().decode(WorktreePanes.self, from: JSONEncoder().encode(row))
        let context = SidebarWorktreeContext(worktree: restored)
        #expect(context.item.agentStop == stop())
        #expect(context.pending.isEmpty)
        #expect(context.question == nil)
        let old = try JSONDecoder().decode(SidebarWorktreeMetadata.self, from: Data(#"{"id":"a","projectID":"p","folders":[]}"#.utf8))
        #expect(old.lastAgentStop == nil)
    }

    @Test("@spec LAYOUT-2.127: When worktree search matches a retained report or current brief field, the application shall include that worktree without acknowledging its pending request.")
    func searchReportFields() {
        let context = SidebarWorktreeContext(worktree: worktree(unseen: stop(), last: stop()))
        for query in ["Reconnect", "Sleeping", "Reproduced", "Implement", "silently", "Task"] {
            #expect(context.matches(query: query))
        }
        #expect(!context.matches(query: "unrelated"))
        #expect(context.pending.count == 1)
    }

    @Test func searchRetainsPurposeAndDecisionsAcrossLaterStops() {
        let initial = stop()
        var brief = WorktreeBrief(recap: initial.recap!, at: initial.stoppedAt)
        let routine = AttentionRecap(title: "Tests passed", completed: "Implemented recovery", next: "Verify devices",
                                    decisions: ["Keep the terminal mounted"])
        brief.update(routine, at: initial.stoppedAt.addingTimeInterval(1))
        for recap in [routine, nil] {
            let latest = SidebarAgentStop(agentName: "Codex", stoppedAt: initial.stoppedAt.addingTimeInterval(2), recap: recap)
            let row = worktree(unseen: latest, last: latest, brief: brief)
            let context = SidebarWorktreeContext(worktree: row)
            for query in ["Reconnect", "Sleeping", "recovery", "devices", "mounted"] {
                #expect(context.matches(query: query))
            }
            #expect(context.pending.isEmpty)
            #expect(!context.matches(query: "unrelated"))
        }
    }

    @Test("@spec LAYOUT-2.128: When pending-worktree navigation is invoked, the application shall select the next pending worktree in displayed order within the requested project and wrap at the end.")
    func pendingNavigationKeepsStoppedAgentsAndWraps() throws {
        let navigation = SidebarNavigationState(prefix: UUID().uuidString)
        let a = worktree(unseen: stop(), path: "/a")
        let b = worktree(unseen: stop(), path: "/b")
        #expect(navigation.nextPendingWorktree(in: [a,b], projectID: "p", after: "/a")?.worktreeID == "/b")
        #expect(navigation.nextPendingWorktree(in: [a,a,b], projectID: "p", after: "/a")?.worktreeID == "/b")
        #expect(navigation.nextPendingWorktree(in: [a,b], projectID: "p", after: "/b")?.worktreeID == "/a")
        navigation.opened(navigation.worktreeContext(b).item)
        #expect(navigation.nextPendingWorktree(in: [a,b], projectID: "p", after: "/a")?.worktreeID == "/b")
        navigation.updateAttentionItems(SidebarProjection.activity([a,b]))
        navigation.dismissRequest(in: navigation.worktreeContext(b))
        #expect(navigation.nextPendingWorktree(in: [a,b], projectID: "p", after: "/a")?.worktreeID == "/a")
        #expect(navigation.nextPendingWorktree(in: [a,b], projectID: "other", after: nil) == nil)
    }

    /// The selected host can stop delivering the current row, for example
    /// when a relayed host starts answering directly.
    @Test func pendingNavigationFallsBackToThePathWhenNoRowIsCurrent() {
        let navigation = SidebarNavigationState(prefix: UUID().uuidString)
        let a = worktree(unseen: stop(), path: "/a")
        let b = worktree(unseen: stop(), path: "/b")
        #expect(navigation.nextPendingWorktree(in: [a, b], projectID: "p", after: "/a", isCurrent: { _ in false })?.worktreeID == "/b")
    }

    @Test func dismissalAndResumeDoNotHideNewReports() {
        let navigation = SidebarNavigationState(prefix: UUID().uuidString)
        let row = worktree(unseen: stop(), last: stop())
        navigation.reconcile(worktrees: [row], projects: [.init(id: "p", repositoryID: "r", name: "Project")])
        navigation.forget(navigation.worktreeContext(row).item.id)
        #expect(navigation.worktreeContext(row).question == nil)
        #expect(navigation.worktreeContext(worktree(unseen: stop(101), last: stop(101))).question != nil)
        #expect(SidebarWorktreeContext(worktree: worktree(unseen: stop(), last: stop(), progress: ["agent": 110])).pending.isEmpty)
    }

    @Test func olderHostKeepsDismissedReportAfterResumeAndRelaunch() throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let navigation = SidebarNavigationState(prefix: "legacy", defaults: defaults)
        let projects = [SidebarProject(id: "p", repositoryID: "r", name: "Project")]
        let row = worktree(unseen: stop())
        navigation.reconcile(worktrees: [row], projects: projects)
        navigation.forget(navigation.worktreeContext(row).item.id)
        let resumed = worktree(progress: ["agent": 110])
        navigation.reconcile(worktrees: [resumed], projects: projects)
        #expect(navigation.worktreeContext(resumed).item.agentStop?.recap == stop().recap)
        #expect(navigation.worktreeContext(resumed).question == nil)
        let restored = SidebarNavigationState(prefix: "legacy", defaults: defaults)
        #expect(restored.worktreeContext(resumed).item.agentStop?.recap == stop().recap)
    }

    @Test func delayedStopCannotBecomeAPendingTarget() {
        let navigation = SidebarNavigationState(prefix: UUID().uuidString)
        navigation.updateAttentionItems(SidebarProjection.activity([worktree(unseen: stop(110))]))
        let context = navigation.worktreeContext(worktree(unseen: stop(100)))
        #expect(context.item.agentStop?.timestamp == 110)
        #expect(context.pending.isEmpty)
    }
    @Test func frozenOrderRetainsMembershipAndLiveContent() {
        func row(_ path: String, pinned: Bool = false, folders: [String] = [], last: SidebarAgentStop? = nil, ports: [WorktreePort] = [], portBindings: [String: [PortBinding]]? = nil) -> WorktreePanes {
            .init(path: path, displayName: path, repoDisplayName: "Project", displayBranch: path,
                  state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
                  sidebar: .init(id: path, projectID: "p", folders: folders, lastAgentStop: last, isPinned: pinned), ports: ports, portBindings: portBindings)
        }
        let a = row("a", folders: ["folder"]), b = row("b"), c = row("c", folders: ["folder"])
        let order = SidebarWorktreeReportOrder(worktrees: [a, b, c])
        let ports = [WorktreePort(port: 3000, scope: .loopback, processName: "vite", host: "127.0.0.1")]
        let bindings = ["session": [PortBinding(port: 3000, scope: .loopback, processName: "vite", pid: 12, targetHost: "127.0.0.1")]]
        let current = row("a", pinned: true, folders: ["moved"], last: stop(120), ports: ports, portBindings: bindings)
        let frozen = order.orderedWorktrees([b, current, c])
        #expect(frozen.map(\.path) == ["a", "b", "c"])
        #expect(frozen[0].sidebar?.isPinned == false)
        #expect(frozen[0].sidebar?.folders == ["folder"])
        #expect(frozen[0].sidebar?.lastAgentStop == stop(120))
        #expect(frozen[0].ports == ports)
        #expect(frozen[0].portBindings == bindings)
        #expect(order.orderedWorktrees([a, b, c])[0].ports.isEmpty)
        #expect(SidebarWorktreeReportOrder.displayedWorktrees(frozen).map(\.path) == ["a", "c", "b"])
        #expect(order.orderedWorktrees([b, c]).map(\.path) == ["b", "c"])
    }

    @Test func retainedReportsFollowStableIdentityAcrossMovesAndPathReuse() {
        let navigation = SidebarNavigationState(prefix: UUID().uuidString)
        let projects = [SidebarProject(id: "p", repositoryID: "r", name: "Project")]
        let original = worktree(unseen: stop(), path: "/old", stableID: "stable")
        navigation.reconcile(worktrees: [original], projects: projects)
        navigation.forget(navigation.worktreeContext(original).item.id)
        let relocated = worktree(path: "/new", stableID: "stable")
        navigation.reconcile(worktrees: [relocated], projects: projects)
        #expect(navigation.worktreeContext(relocated).item.agentStop == stop())
        let replacement = worktree(path: "/new", stableID: "replacement")
        navigation.reconcile(worktrees: [replacement], projects: projects)
        #expect(navigation.worktreeContext(replacement).item.agentStop == nil)
    }

    @Test func closedWorktreeDoesNotShowRunningFromHistoricalProgress() {
        let context = SidebarWorktreeContext(worktree: worktree(unseen: stop(), last: stop(), progress: ["agent": 110], state: .closed))
        #expect(!context.isRunning)
        #expect(context.pending.isEmpty)
    }

    @Test("@spec LAYOUT-2.150: While a stopped agent request remains pending, the application shall display its inline question and waiting glyph even in the selected worktree when pane liveness still reports busy, until the request is dismissed or its provider reports progress.")
    func pendingStopOverridesStaleBusyLiveness() {
        func row(progress: [String: Double] = [:]) -> WorktreePanes {
            .init(path: "/wt", displayName: "Task", repoDisplayName: "Project", displayBranch: "task",
                  state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
                  layout: .leaf(sessionName: "pane", title: "Codex", attentionText: nil, isBusy: true, attentionSource: nil),
                  sidebar: .init(id: "/wt", projectID: "p", unseenAgentStop: stop(), lastAgentStop: stop(),
                                 agentProgressTimes: progress))
        }
        let navigation = SidebarNavigationState(prefix: UUID().uuidString)
        let context = navigation.worktreeContext(row())
        #expect(context.question == "Retry silently?")
        #expect(context.questionPaneID == "pane")
        #expect(context.pending.count == 1)
        #expect(!context.isRunning)
        navigation.opened(context.item)
        #expect(navigation.worktreeContext(row()).question == context.question)
        #expect(navigation.worktreeContext(row()).pending.count == 1)
        let resumed = navigation.worktreeContext(row(progress: ["agent": 110]))
        #expect(resumed.question == nil)
        #expect(resumed.pending.isEmpty)
        #expect(resumed.isRunning)
        navigation.dismissRequest(in: context)
        #expect(navigation.worktreeContext(row()).question == nil)
    }

    @Test func dismissTargetsPendingRequestAndPreservesNewerOccurrence() {
        let navigation = SidebarNavigationState(prefix: UUID().uuidString)
        let notification = worktree(last: stop(), attention: "Choose a device")
        let report = navigation.worktreeContext(notification)
        navigation.dismissRequest(in: report)
        #expect(navigation.worktreeContext(notification).pending.isEmpty)

        let old = navigation.worktreeContext(worktree(unseen: stop(120)))
        let newer = worktree(unseen: stop(130))
        navigation.updateAttentionItems(SidebarProjection.activity([newer]))
        navigation.dismissRequest(in: old)
        #expect(navigation.worktreeContext(newer).pending.count == 1)

        let another = SidebarNavigationState(prefix: UUID().uuidString)
        let captured = another.worktreeContext(notification)
        let incoming = worktree(unseen: stop(140), attention: "Choose a device")
        another.updateAttentionItems(SidebarProjection.activity([incoming]))
        another.dismissRequest(in: captured)
        #expect(another.worktreeContext(incoming).pending.contains { $0.agentStop?.timestamp == 140 })
    }

    @Test("@spec LAYOUT-2.193: While an agent has a live input request, the application shall use the same waiting state in its sidebar and tab, retain the question when its worktree opens, and clear that state when the request is dismissed or its provider resumes.")
    func sharedInputStateTracksTheRequestingSession() {
        let navigation = SidebarNavigationState(prefix: UUID().uuidString)
        func row(progress: [String: Double] = [:]) -> WorktreePanes {
            .init(path: "/wt", displayName: "Task", repoDisplayName: "Project", displayBranch: "task",
                state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
                layout: .leaf(sessionName: "pane", title: "Question", attentionText: nil, isBusy: true, attentionSource: nil),
                sidebar: .init(id: "/wt", projectID: "p", unseenAgentStop: stop(), lastAgentStop: stop(), agentProgressTimes: progress))
        }
        let context = navigation.worktreeContext(row())
        #expect(context.needsInput(session: "pane"))
        #expect(!context.needsInput(session: "other"))
        navigation.opened(context.item)
        #expect(navigation.worktreeContext(row()).needsInput(session: "pane"))
        #expect(!navigation.worktreeContext(row(progress: ["agent": 110])).needsInput(session: "pane"))
        navigation.dismissRequest(in: context)
        #expect(!navigation.worktreeContext(row()).needsInput(session: "pane"))
    }

}
