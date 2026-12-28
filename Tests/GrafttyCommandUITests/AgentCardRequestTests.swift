import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@MainActor
struct AgentCardRequestTests {
    @Test("@spec LAYOUT-2.303: While an agent card has a result to review and no question, the application shall show the result as one row at the card's foot that opens in place, and shall keep a question with its options open.")
    func aResultToReviewFoldsToARowAndAQuestionStaysOpen() {
        let asks = PaneLayoutNode.leaf(sessionName: "review", title: "review", attentionText: "Ship now?", isBusy: false, attentionSource: .agentStop)
        let quiet = PaneLayoutNode.leaf(sessionName: "lead", title: "lead", attentionText: nil, isBusy: false, attentionSource: nil)
        let row = WorktreePanes(path: "/wt", displayName: "wt", repoDisplayName: "Project", displayBranch: "wt",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .split(direction: .horizontal, ratio: 0.5, left: quiet, right: asks),
            agents: ["lead", "review"].map { .init(id: $0, name: $0, provider: "codex", status: "running", sessionName: $0) })
        let context = SidebarWorktreeContext(worktree: row)
        #expect(!AgentCardRequest.foldsToARow(context: context, session: "review"))
        #expect(AgentCardRequest.foldsToARow(context: context, session: "lead"))
    }

    @Test("@spec CONTEXT-104: While a worktree has an unread result whose agent has no card, the sidebar shall show that result with its dismissal control between the worktree's panel and the agent cards.")
    func aResultWithNoCardIsStillShown() {
        let notice = SidebarAgentStop(agentName: "Codex", stoppedAt: Date(timeIntervalSinceReferenceDate: 100),
            recap: .init(update: .init(attention: .init(kind: .notice, message: "Ready to review."))), providerSessionKey: "codex:one")
        var metadata = SidebarWorktreeMetadata(id: "wt", projectID: "p")
        metadata.unreadAgentNotices = [notice]
        let row = WorktreePanes(path: "/wt", displayName: "wt", repoDisplayName: "Project", displayBranch: "wt",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .split(direction: .horizontal, ratio: 0.5,
                left: .leaf(sessionName: "lead", title: "lead", attentionText: nil, isBusy: false, attentionSource: nil),
                right: .leaf(sessionName: "review", title: "review", attentionText: nil, isBusy: false, attentionSource: nil)),
            sidebar: metadata, agents: ["lead", "review"].map { .init(id: $0, name: $0, provider: "codex", status: "running", sessionName: $0) })
        let context = SidebarWorktreeContext(worktree: row, isViewed: { _ in true })
        // The notice names no pane and two are open, so no card can claim it.
        #expect(context.notices(session: "lead").isEmpty && context.notices(session: "review").isEmpty)
        #expect(context.notices(outside: ["lead", "review"]).map { $0.agentStop?.notice } == ["Ready to review."])
        #expect(WorktreeUnroutedNotices(context: context, cardSessions: ["lead", "review"], foreground: .white) != nil)
        #expect(WorktreeUnroutedNotices(context: SidebarWorktreeContext(worktree: WorktreePanes(path: "/wt", displayName: "wt",
            repoDisplayName: "Project", displayBranch: "wt", state: .running, isMainCheckout: false, prBadge: nil, stats: nil,
            attentionText: nil, layout: nil)), cardSessions: [], foreground: .white) == nil)
    }

    @Test func aFinishedAgentWithAResultToReviewKeepsItsCardInView() {
        let split = AgentGalleryFinished.awaitingReview(["a", "b", "c"]) { $0 == "b" }
        #expect(split.awaiting == ["b"])
        #expect(split.folded == ["a", "c"])
    }

    @Test func theWorktreeQuestionShowsInFullOnlyOnItsAgentsCard() {
        func leaf(_ name: String, asks: Bool) -> PaneLayoutNode {
            .leaf(sessionName: name, title: name, attentionText: asks ? "Ship now?" : nil, isBusy: false,
                  attentionSource: asks ? .agentStop : nil)
        }
        let row = WorktreePanes(path: "/wt", displayName: "wt", repoDisplayName: "Project", displayBranch: "wt",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .split(direction: .horizontal, ratio: 0.5, left: leaf("lead", asks: false),
                right: .split(direction: .vertical, ratio: 0.5, left: leaf("review", asks: true), right: leaf("tests", asks: true))),
            agents: ["lead", "review", "tests"].map { .init(id: $0, name: $0, provider: "codex", status: "running", sessionName: $0) })
        let context = SidebarWorktreeContext(worktree: row)
        let asking = ["review", "tests"].filter { context.needsInput(session: $0) }
        #expect(asking.count == 2)
        let contents = asking.map { AgentCardRequest.content(context: context, session: $0) }
        // One agent holds the worktree's question with its reply controls; the other shows its own as text.
        #expect(contents.filter { $0 == .ask }.count == 1)
        #expect(contents.contains(.question("Ship now?")))
        #expect(AgentCardRequest.content(context: context, session: "lead") == nil)
        #expect(AgentCardRequest(context: context, session: "lead", foreground: .white) == nil)
    }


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

    @Test func notificationCanCoverAWaitingAgent() throws {
        var sidebar = SidebarWorktreeMetadata(id: "wt", projectID: "p", paneIDs: ["shell": "slot"])
        sidebar.waitingBehindNotification = ["slot"]
        let row = WorktreePanes(path: "/wt", displayName: "wt", repoDisplayName: "Project", displayBranch: "wt",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "shell", title: "", attentionText: "Done", isBusy: false, attentionSource: .userNotify),
            sidebar: sidebar)
        let context = SidebarWorktreeContext(worktree: row)
        #expect(context.pending.first?.title == "Done")
        #expect(context.needsInput(session: "shell"))
        #expect(!context.needsInput(session: "another"))
    }
}
