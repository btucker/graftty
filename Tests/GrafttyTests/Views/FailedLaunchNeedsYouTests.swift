import Foundation
import Testing
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
@testable import Graftty

@MainActor
struct FailedLaunchNeedsYouTests {
    @Test("A worktree whose agent failed to start is listed in Needs you, for a pinned worktree too.", arguments: [false, true])
    func failedLaunchIsInNeedsYou(pinned: Bool) throws {
        var agent = ManagedAgent(name: "demo", provider: .claude, parent: nil, status: .starting,
                                 launchOrigin: .cliAgentAdd, isPrimary: true)
        let slot = PaneSlotID()
        agent.paneSlotID = slot
        agent.paneSessionID = PaneSessionID()
        var worktree = WorktreeEntry(path: "/repo/demo", branch: "demo", state: .running)
        worktree.agents = [agent]

        func needsYou() -> [String] {
            let repo = RepoEntry(path: "/repo", displayName: "repo", worktrees: [worktree])
            let panes = WorktreePanes(entry: worktree, repo: repo,
                                      inputs: .init(origin: nil, projectID: "p", displayName: "demo"))
            let built = MergedWorktreeList.build(rows: [panes], availability: { _ in .reachable }, projectIsOnSeveralHosts: false)
            let rows = built.pinned + built.temporary
            return WorktreeActivitySections.make(pinned: pinned ? rows : [], temporary: pinned ? [] : rows,
                context: { SidebarWorktreeContext(worktree: $0) }, holding: nil).needsYou.map(\.row.displayName)
        }
        #expect(needsYou().isEmpty)
        worktree.recordManagedSessionEnd(slot: slot, reason: "Claude exited with status 127.")
        #expect(needsYou() == ["demo"])
    }

    @Test("@spec GIT-5.57: If a new worktree's agent could not start, then the application shall not show Creation complete on that worktree's row on Mac, a paired Mac or mobile, and shall not show a creation failure beside the notice that the agent could not start.",
          arguments: [WorktreeCreationProgress.Phase.ready, .failed])
    func failedLaunchReplacesTheCreationStatus(phase: WorktreeCreationProgress.Phase) throws {
        var agent = ManagedAgent(name: "demo", provider: .claude, parent: nil, status: .starting,
                                 launchOrigin: .userInterface, isPrimary: true)
        let slot = PaneSlotID()
        agent.paneSlotID = slot
        agent.paneSessionID = PaneSessionID()
        var worktree = WorktreeEntry(path: "/repo/demo", branch: "demo", state: .closed)
        worktree.agents = [agent]
        worktree.creationProgress = WorktreeCreationProgress()
        worktree.creationProgress?.transition(to: phase)

        /// What a local or mobile row shows, and what a paired Mac's row shows.
        func shown(isCached: Bool = false) -> [WorktreeCreationProgress.Phase?] {
            let panes = WorktreePanes(entry: worktree, repo: RepoEntry(path: "/repo", displayName: "repo", worktrees: [worktree]),
                                      inputs: .init(origin: nil, projectID: "p", displayName: "demo"))
            let status = SidebarRowStatus.resolve(context: SidebarWorktreeContext(worktree: panes), worktree: panes, isCached: isCached)
            return [status.creationProgress(for: panes), RemoteMacsSection.sidebarEntry(for: panes, status: status).creationProgress]
                .map { $0?.phase }
        }
        #expect(shown() == [phase, phase])
        worktree.recordManagedSessionEnd(slot: slot, reason: "Claude exited with status 127.")
        #expect(worktree.attention?.text == "Claude could not start")
        #expect(shown() == [nil, nil])

        // A failed creation is hidden only by a launch notice that the row really shows.
        let remaining: WorktreeCreationProgress.Phase? = phase == .failed ? .failed : nil
        #expect(shown(isCached: true) == [remaining, remaining], "A sleeping host's row shows no notices")
        worktree.queue = .archived
        #expect(shown() == [remaining, remaining], "A row outside the active list shows its queue instead")
        worktree.queue = nil
        worktree.attention = Attention(text: "Auto-track pull failed", timestamp: Date())
        #expect(shown() == [remaining, remaining])
        worktree.attention = nil
        #expect(shown() == [remaining, remaining])
    }

    @Test("A creation that is still running stays visible while an earlier launch failure is recorded.")
    func pendingCreationStaysVisible() {
        #expect(WorktreeCreationProgress().sidebarStatus(launchFailed: true, hasNotice: true)?.phase == .preparing)
    }
}
