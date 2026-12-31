import Foundation
import GrafttyProtocol

/// Row fixtures shared by the sidebar section and stepping tests.
@MainActor
protocol WorktreeRowBuilders {}

extension WorktreeRowBuilders {
    func question(at time: Double) -> SidebarAgentStop {
        .init(agentName: "Codex", stoppedAt: Date(timeIntervalSinceReferenceDate: time),
              recap: .init(title: "Ask", completed: "Done", next: "Next", need: "Which one?"), providerSessionKey: "agent")
    }

    func worktree(_ name: String, pinned: Bool = false, asked: Double? = nil, unreadStop: Bool = false, busy: Bool = false,
                  activity: Double? = nil, state: WorktreeWireState = .running) -> WorktreePanes {
        let routine = SidebarAgentStop(agentName: "Codex", stoppedAt: Date(timeIntervalSinceReferenceDate: 1),
                                       recap: .init(title: "Stop", completed: "Finished", next: "Next"))
        return .init(path: "/" + name, displayName: name, repoDisplayName: "app", displayBranch: name, state: state,
                     isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
                     layout: busy ? .leaf(sessionName: name + "-pane", title: "Running tests", attentionText: nil, isBusy: true, attentionSource: nil) : nil,
                     sidebar: .init(id: name, projectID: "p", unseenAgentStop: asked.map(question) ?? (unreadStop ? routine : nil),
                                    isPinned: pinned, activityTime: activity))
    }

    func row(_ worktree: WorktreePanes, availability: HostAvailability = .reachable) -> MergedWorktreeRow {
        let built = MergedWorktreeList.build(rows: [worktree], availability: { _ in availability }, projectIsOnSeveralHosts: false)
        return built.pinned.first ?? built.temporary[0]
    }
}
