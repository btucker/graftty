import GrafttyProtocol
import SwiftUI
import Testing
@testable import GrafttyMobileKit

struct WorktreeDetailPolicyTests {
    @Test("@spec IOS-4.69: When a worktree finishes creation with multiple panes, the iPhone detail shall continue accepting snapshots after the host clears the creation operation.")
    func completedCreationAcceptsUpdatesWithoutProgress() {
        var progress = WorktreeCreationProgress(operationID: "creation")
        let pending = row(state: .creating, progress: progress)
        progress.phase = .ready
        let ready = row(state: .running, progress: progress)
        let live = row(state: .running, progress: nil)
        #expect(WorktreeDetailPolicy.accepts(ready, after: pending))
        #expect(WorktreeDetailPolicy.accepts(live, after: ready))
        #expect(!WorktreeDetailPolicy.accepts(row(state: .creating, progress: .init(operationID: "different")), after: pending))
    }

    @Test("@spec IOS-4.70: If the biometric gate locks or the worktree has no pane layout, then the iPhone detail shall suspend preview terminal transport.")
    func previewSuspensionIncludesLockAndMissingLayout() {
        #expect(WorktreeDetailPolicy.suspendsPreviews(scene: .active, gateUnlocked: false, hasLayout: true))
        #expect(WorktreeDetailPolicy.suspendsPreviews(scene: .active, gateUnlocked: true, hasLayout: false))
        #expect(WorktreeDetailPolicy.suspendsPreviews(scene: .background, gateUnlocked: true, hasLayout: true))
        #expect(!WorktreeDetailPolicy.suspendsPreviews(scene: .inactive, gateUnlocked: true, hasLayout: true))
    }

    private func row(state: WorktreeWireState, progress: WorktreeCreationProgress?) -> WorktreePanes {
        let leaf = PaneLayoutNode.leaf(sessionName: "pane", title: "", attentionText: nil, isBusy: false, attentionSource: nil)
        return WorktreePanes(path: "/work", displayName: "work", repoDisplayName: "repo",
            displayBranch: "work", state: state, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: state == .running ? .split(direction: .horizontal, ratio: 0.5, left: leaf,
                right: .leaf(sessionName: "other", title: "", attentionText: nil, isBusy: false, attentionSource: nil)) : nil,
            creationProgress: progress)
    }
}
