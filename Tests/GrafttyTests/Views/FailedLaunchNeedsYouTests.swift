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

        /// What the Mac row, the paired Mac's row and the mobile row show.
        func shown() -> [WorktreeCreationProgress.Phase?] {
            let panes = WorktreePanes(entry: worktree, repo: RepoEntry(path: "/repo", displayName: "repo", worktrees: [worktree]),
                                      inputs: .init(origin: nil, projectID: "p", displayName: "demo"))
            return [worktree.sidebarCreationProgress, RemoteMacsSection.sidebarEntry(for: panes).sidebarCreationProgress,
                    panes.sidebarCreationProgress].map { $0?.phase }
        }
        #expect(shown() == [phase, phase, phase])
        worktree.recordManagedSessionEnd(slot: slot, reason: "Claude exited with status 127.")
        #expect(worktree.attention?.text == "Claude could not start")
        #expect(shown() == [nil, nil, nil])

        // Dismissing the notice doesn't turn the launch into a success, and leaves a failed creation visible.
        worktree.attention = nil
        let remaining: WorktreeCreationProgress.Phase? = phase == .failed ? .failed : nil
        #expect(shown() == [remaining, remaining, remaining])
    }

    @Test("A creation that is still running stays visible while an earlier launch failure is recorded.")
    func pendingCreationStaysVisible() {
        #expect(WorktreeCreationProgress().sidebarStatus(launchFailed: true, hasNotice: true)?.phase == .preparing)
    }
}
