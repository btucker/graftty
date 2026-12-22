import Foundation
import Testing
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol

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
}
