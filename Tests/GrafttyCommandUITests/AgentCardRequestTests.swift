import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@MainActor
struct AgentCardRequestTests {
    @Test("@spec LAYOUT-2.271: While an agent has an unread result to review, the application shall show that result at the foot of that agent's card and on no other agent's card, finding the agent by the pane the result was reported from.")
    func aNoticeShowsOnTheCardOfTheAgentThatSentIt() {
        let notice = SidebarAgentStop(agentName: "Codex", stoppedAt: Date(timeIntervalSinceReferenceDate: 100),
            recap: .init(update: .init(attention: .init(kind: .notice, message: "Ready to review."))), paneSlotID: "slot-review")
        var metadata = SidebarWorktreeMetadata(id: "wt", projectID: "p", paneIDs: ["lead": "slot-lead", "review": "slot-review"])
        metadata.unreadAgentNotices = [notice]
        let row = WorktreePanes(path: "/wt", displayName: "wt", repoDisplayName: "Project", displayBranch: "wt",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .split(direction: .horizontal, ratio: 0.5,
                left: .leaf(sessionName: "lead", title: "Lead", attentionText: nil, isBusy: false, attentionSource: nil),
                right: .leaf(sessionName: "review", title: "Review", attentionText: nil, isBusy: false, attentionSource: nil)),
            sidebar: metadata)
        let context = SidebarWorktreeContext(worktree: row, isViewed: { _ in true })
        #expect(context.notices(session: "review").map { $0.agentStop?.notice } == ["Ready to review."])
        #expect(context.notices(session: "lead").isEmpty)
        #expect(AgentCardRequest(context: context, session: "review", foreground: .white) != nil)
        #expect(AgentCardRequest(context: context, session: "lead", foreground: .white) == nil)
    }
}
