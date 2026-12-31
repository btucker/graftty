#if os(macOS)
import AppKit
import SwiftUI
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@MainActor
struct AgentTerminalVisitStripTests {
    @Test("@spec AGENT-6.481: While an agent that offers Chat shows its terminal in Chat mode, the application shall show a strip above the terminal that reads Answering in Terminal. Other agents stay in Chat. for a terminal the user opened, or Chat is ready. Other agents are in Chat. for one the user was typing in, with a Back to Chat button.",
          arguments: [
              (AgentTerminalVisit.Reason.prompt, "Answering in Terminal. Other agents stay in Chat."),
              (.chosen, "Answering in Terminal. Other agents stay in Chat."),
              (.typing, "Chat is ready. Other agents are in Chat."),
          ])
    func theStripSaysWhyThisAgentShowsATerminal(reason: AgentTerminalVisit.Reason, text: String) async throws {
        _ = NSApplication.shared
        let tab = AgentTabKey(host: nil, worktreePath: "/wt", session: "one")
        var state = AgentViewState(mode: .chat)
        state.visit(tab, reason: reason)
        let visit = try #require(state.shownVisit(tab, chatAvailable: true))
        var returns = 0
        let host = NSHostingView(rootView: AgentTerminalVisitStrip(visit: visit, theme: .fallback) { returns += 1 }
            .environment(\.accessibilityEnabled, true).frame(width: 500))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 500, height: 60),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.contentView = nil; window.close() }
        for _ in 0..<100 where !accessibilityContainsText(text, in: host) {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(accessibilityContainsText(text, in: host))
        #expect(accessibilityContainsText("Back to Chat", in: host))
        #expect(accessibilityPress("agent.terminalVisit.backToChat", in: host))
        #expect(returns == 1)
    }

    @Test("@spec AGENT-6.486: When the user opens the terminal from Chat, the application shall pass on whether a prompt that Chat could not answer sent them there or they chose the terminal themselves.",
          arguments: [AgentTerminalVisit.Reason.prompt, .chosen])
    func chatSaysWhyItOpensTheTerminal(reason: AgentTerminalVisit.Reason) async throws {
        _ = NSApplication.shared
        let snapshot = AgentChatSnapshot(binding: .init(agentID: "a", assignmentID: "A", conversationID: "C"),
            turnState: .waitingOnRequest,
            requests: [AgentChatPendingRequest(id: "r", kind: .other, summary: "Read", canAnswerInChat: false)])
        let (updates, continuation) = AsyncStream<AgentChatUpdate>.makeStream()
        let connection = AgentChatConnection(open: {
            reason == .prompt ? .attached(snapshot, updates) : .unavailable("No conversation yet.")
        }, submit: { _ in .accepted }, answer: { _, _, _ in true })
        var reasons: [AgentTerminalVisit.Reason] = []
        let host = NSHostingView(rootView: AgentChatView(model: AgentChatModel(retryDelays: []), tabID: "t", agentName: "Claude",
            connection: connection, theme: .fallback, showTerminal: { reasons.append($0) })
            .environment(WorktreeDecisionStore()).environment(\.accessibilityEnabled, true).frame(width: 600, height: 500))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 500),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { continuation.finish(); window.contentView = nil; window.close() }
        let identifier = reason == .prompt ? "agent.chat.answerInTerminal" : "agent.chat.showTerminal"
        for _ in 0..<150 where accessibilityFrame(identifier, in: host) == nil {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(accessibilityPress(identifier, in: host))
        #expect(reasons == [reason])
    }
}
#endif
