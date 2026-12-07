import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@Suite("AgentChatApproval")
struct AgentChatApprovalTests {
    @Test("@spec AGENT-6.239: When a pending request names the decisions it accepts, Chat shall offer only those approval buttons.")
    func onlyAcceptedDecisionsAreOffered() {
        let claude = AgentChatPendingRequest(id: "r", kind: .commandApproval, summary: "ls", canAnswerInChat: true,
                                             decisions: [.accept, .decline])
        #expect(AgentChatView.approvalDecisions(for: claude) == [.accept, .decline])
        let codex = AgentChatPendingRequest(id: "c", kind: .commandApproval, summary: "ls", canAnswerInChat: true)
        #expect(AgentChatView.approvalDecisions(for: codex) == [.accept, .acceptForSession, .decline])
        let terminal = AgentChatPendingRequest(id: "t", kind: .other, summary: "Read", canAnswerInChat: false)
        #expect(AgentChatView.approvalDecisions(for: terminal).isEmpty)
    }
}
