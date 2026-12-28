#if os(macOS)
import AppKit
import SwiftUI
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

/// What an agent card offers while its agent waits on a provider request.
@MainActor
struct AgentCardLiveRequestTests {
    private static let binding = AgentChatBinding(agentID: "claude-1", assignmentID: "A", conversationID: "C")
    private static let approval = AgentChatPendingRequest(
        id: "r", kind: .commandApproval, summary: "git push origin main", canAnswerInChat: true, decisions: [.accept, .decline])
    private static let question = AgentChatPendingRequest(id: "q", questions: [
        AgentChatQuestion(id: "store", text: "Which store?", options: [.init(label: "SQLite"), .init(label: "Postgres")]),
    ])

    private func context(_ attention: String) -> SidebarWorktreeContext {
        SidebarNavigationState(prefix: "card-request.\(UUID())").worktreeContext(WorktreePanes(
            path: "/wt", displayName: "task", repoDisplayName: "app", displayBranch: "task", state: .running,
            isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .leaf(sessionName: "pane-1", title: "claude", attentionText: attention, isBusy: false, attentionSource: .agentStop),
            sidebar: .init(id: "/wt", projectID: "p", paneIDs: ["pane-1": "slot"]),
            agents: [.init(id: "claude-1", name: "Claude", provider: "claude", status: "waiting", sessionName: "pane-1", chatAvailable: true)]))
    }

    private func withCard(
        _ attention: String, requests: [AgentChatPendingRequest], turnState: AgentChatTurnState = .waitingOnRequest,
        then events: [AgentChatEvent] = [], chatOnStage: Bool = false,
        onAnswer: @escaping @MainActor (AgentChatDecision) -> Void = { _ in }, _ body: @MainActor (NSView) async throws -> Void
    ) async throws {
        _ = NSApplication.shared
        let snapshot = AgentChatSnapshot(binding: Self.binding, turnState: turnState, requests: requests)
        let (updates, continuation) = AsyncStream<AgentChatUpdate>.makeStream()
        for (index, event) in events.enumerated() { continuation.yield(.init(sequence: snapshot.sequence + index + 1, event: event)) }
        let connection = AgentChatConnection(open: { .attached(snapshot, updates) }, submit: { _ in .rejected(.busy) },
                                             answer: { _, _, decision in await onAnswer(decision); return true })
        let card = try #require(AgentCardRequest(context: context(attention), session: "pane-1", foreground: .primary))
        let host = NSHostingView(rootView: card
            .environment(WorktreeDecisionStore())
            .environment(\.worktreeContextActions, WorktreeContextActions(openWorktree: { _, _ in false }, questionChat: { _, _ in connection }))
            .environment(\.chatSessionsOnStage, chatOnStage ? ["pane-1"] : [])
            .environment(\.accessibilityEnabled, true)
            .frame(width: 300, height: 500))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 300, height: 500),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { continuation.finish(); window.contentView = nil; window.close() }
        try await body(host)
    }

    private func wait(for text: String, in host: NSView) async throws {
        for _ in 0..<150 where !accessibilityContainsText(text, in: host) {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(accessibilityContainsText(text, in: host), "The card never showed \(text)")
    }

    @Test("@spec AGENT-6.424: While a provider waits for a permission that Chat can answer and that agent's Chat is not on stage, its agent card shall show the full request with only the decisions it accepts, and shall not tell the user to answer in the terminal.")
    func approvalIsAnsweredOnTheCard() async throws {
        var answers: [AgentChatDecision] = []
        try await withCard("Claude wants to run git push origin main", requests: [Self.approval], onAnswer: { answers.append($0) }) { host in
            try await wait(for: "git push origin main", in: host)
            try await wait(for: "Decline", in: host)
            #expect(accessibilityContainsText("Approve", in: host))
            #expect(!accessibilityContainsText("Approve for session", in: host))
            #expect(!accessibilityContainsText("terminal", in: host))
            #expect(accessibilityPress("agent.card.approval.decline", in: host))
            for _ in 0..<100 where answers.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
            #expect(answers == [.decline])
        }
    }

    @Test("@spec AGENT-6.421: While an agent's Chat is on stage and shows a provider request that can be answered there, that agent's card and the question banner shall show the request as text that points to Chat, without a second set of answer controls.", arguments: [true, false])
    func chatOnStageOwnsTheControls(isQuestion: Bool) async throws {
        let text = isQuestion ? "Claude has a question" : "Claude wants to run git push origin main"
        try await withCard(text, requests: [isQuestion ? Self.question : Self.approval], chatOnStage: true) { host in
            try await wait(for: "Answer in Chat.", in: host)
            #expect(accessibilityContainsText(text, in: host))
            for control in ["Approve", "Decline", "SQLite", "terminal"] {
                #expect(!accessibilityContainsText(control, in: host), "\(control) shows a second time")
            }
        }
        try await withCard(text, requests: [Self.question]) { host in
            try await wait(for: "SQLite", in: host)
        }
    }

    @Test(arguments: [true, false])
    func theTerminalIsNamedOnlyWhenChatCannotAnswer(chatOnStage: Bool) async throws {
        let terminalOnly = AgentChatPendingRequest(id: "t", kind: .other, summary: "Review the plan", canAnswerInChat: false)
        try await withCard("Claude has a plan to review", requests: [terminalOnly], chatOnStage: chatOnStage) { host in
            try await wait(for: "Answer in the agent's terminal.", in: host)
            #expect(!accessibilityContainsText("Answer in Chat.", in: host))
        }
        // A card is usually open before its agent asks, and follows requests alone (AGENT-6.258).
        try await withCard("Claude has a plan to review", requests: [], turnState: .active, then: [.requestOpened(terminalOnly)],
                           chatOnStage: chatOnStage) { host in
            try await wait(for: "Answer in the agent's terminal.", in: host)
        }
    }

    @Test func aLostConnectionOffersARetryBesideTheRequest() async throws {
        let snapshot = AgentChatSnapshot(binding: Self.binding, turnState: .waitingOnRequest, requests: [Self.approval])
        let (updates, continuation) = AsyncStream<AgentChatUpdate>.makeStream()
        continuation.finish()
        let model = AgentChatModel(retryDelays: [])
        await model.run(AgentChatConnection(open: { .attached(snapshot, updates) }, submit: { _ in .rejected(.busy) },
                                            answer: { _, _, _ in false }))
        let reason = try #require(model.unavailable)
        _ = NSApplication.shared
        var retries = 0
        let host = NSHostingView(rootView: AgentLiveRequestsView(
            model: model, isChatOnStage: false, retry: { retries += 1 }, fallback: { _ in Text("Fallback") })
            .environment(\.accessibilityEnabled, true).frame(width: 300, height: 500))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 300, height: 500),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.contentView = nil; window.close() }
        try await wait(for: "git push origin main", in: host)
        #expect(accessibilityContainsText(reason, in: host))
        #expect(accessibilityPress("agent.card.retry", in: host))
        #expect(retries == 1)
    }

    @Test func aLongCommandShowsInFull() async throws {
        let lines = 20
        let long = AgentChatPendingRequest(id: "r", kind: .commandApproval, summary: (1...lines).map { "echo \($0)" }.joined(separator: "\n"),
                                           canAnswerInChat: true, decisions: [.accept, .decline])
        try await withCard("Claude wants to run echo 1", requests: [long]) { host in
            try await wait(for: "Decline", in: host)
            let approval = try #require(accessibilityFrame("agent.card.approval", in: host))
            #expect(approval.height > CGFloat(lines) * 12, "The card cuts off the command it asks to approve")
        }
    }
}
#endif
