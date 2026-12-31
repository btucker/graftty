import Foundation
import GrafttyCommandUI
import GrafttyProtocol
import Testing
@testable import GrafttyMobileKit

@MainActor
struct MobileWorkspaceSelectionTests {
    @Test("@spec IPAD-2.31: When the user picks a completed agent from the title menu, the application shall focus its retained conversation without requesting terminal input.")
    func selectRetainedConversation() throws {
        let suite = "MobileWorkspaceSelectionTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MobileWorkspaceStore(defaults: defaults)
        let host = UUID()
        let row = worktree()
        store.stage("done", hostID: host, worktree: row)
        let views = AgentViewStore(defaults: defaults)
        #expect(store.select("done", hostID: host, worktree: row, views: views) == false)
        #expect(store.layout(hostID: host, worktree: row).focusedSession == "done")
        #expect(store.select("missing", hostID: host, worktree: row, views: views) == nil)
    }

    @Test("@spec IPAD-2.32: When the user cycles focus between iPad panes, the application shall follow the visible device-local pane order, including completed agents on stage.")
    func navigationFollowsVisibleWorkspace() throws {
        let suite = "MobileWorkspaceSelectionTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MobileWorkspaceStore(defaults: defaults)
        let host = UUID()
        let row = worktree()
        store.stage("done", hostID: host, worktree: row)
        let group = try #require(store.layout(hostID: host, worktree: row).focusedGroupID)
        store.update(hostID: host, worktree: row) { layout in
            layout.split("a", beside: group, edge: .right)
            layout.split("b", beside: group, edge: .left)
        }
        #expect(store.nextPane(hostID: host, worktree: row, from: "b", forward: true) == "done")
        #expect(store.nextPane(hostID: host, worktree: row, from: "done", forward: true) == "a")
        #expect(store.nextPane(hostID: host, worktree: row, from: "done", forward: false, excluding: ["b"]) == "a")
    }

    private func worktree() -> WorktreePanes {
        let done = AgentSessionInfo(id: "done", name: "Done", provider: "codex", status: "closed", sessionName: nil,
            completionID: "completion", retainedSessionName: "done", retainedSlotID: UUID().uuidString, canResume: true)
        let live = ["a", "b"].map { AgentSessionInfo(id: $0, name: $0, provider: "codex", status: "running", sessionName: $0) }
        func leaf(_ session: String) -> PaneLayoutNode {
            .leaf(sessionName: session, title: session, attentionText: nil, isBusy: false, attentionSource: nil)
        }
        return WorktreePanes(path: "/work", displayName: "work", repoDisplayName: "repo",
            displayBranch: "work", state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .split(direction: .horizontal, ratio: 0.5, left: leaf("a"), right: leaf("b")), agents: live + [done])
    }
}
