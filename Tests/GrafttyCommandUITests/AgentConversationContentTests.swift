import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

@MainActor
struct AgentConversationContentTests {
    private let agent = AgentSessionInfo(id: "agent", name: "Review", provider: "codex", status: "closed",
        sessionName: nil, assignmentID: "assignment", completionID: "completion", canResume: true)

    private func response(_ transcript: String) -> WorktreeManagementResponse {
        .agentConversation(.init(agentID: agent.id, assignmentID: "assignment", result: "Done",
            transcript: transcript, failure: nil, canResume: true))
    }

    @Test("@spec AGENT-6.143: When a newer completed-tab read overtakes an earlier read, the application shall display only the newest archive and keep any resume operation independently guarded.")
    func supersededReadCannotOverwriteArchiveOrReleaseResume() async throws {
        let content = AgentConversationContent()
        var pendingRead: CheckedContinuation<WorktreeManagementResponse, Never>?
        let oldRead = Task { await content.read(agent: agent) { _ in
            await withCheckedContinuation { pendingRead = $0 }
        } }
        while pendingRead == nil { await Task.yield() }
        var pendingResume: CheckedContinuation<WorktreeManagementResponse, Never>?
        let resume = Task { await content.resume(agent: agent) { _ in
            await withCheckedContinuation { pendingResume = $0 }
        } }
        while pendingResume == nil { await Task.yield() }
        await content.read(agent: agent) { _ in response("New archive") }
        #expect(content.resuming)
        await content.resume(agent: agent) { _ in Issue.record("Duplicate resume"); return response("Unexpected") }
        pendingRead?.resume(returning: response("Old archive"))
        await oldRead.value
        #expect(content.detail?.transcript == "New archive")
        pendingResume?.resume(returning: response("New assignment"))
        await resume.value
        #expect(content.resumed)
        #expect(!content.resuming)
    }

    @Test("@spec AGENT-6.144: When a user changes completed tabs while a read is pending, the application shall clear the previous tab's content and ignore its late response.")
    func changedTabRejectsLateRead() async {
        let content = AgentConversationContent()
        var pending: CheckedContinuation<WorktreeManagementResponse, Never>?
        let oldRead = Task { await content.read(agent: agent) { _ in
            await withCheckedContinuation { pending = $0 }
        } }
        while pending == nil { await Task.yield() }
        let other = AgentSessionInfo(id: "other", name: "Other", provider: "claude", status: "closed", sessionName: nil, assignmentID: "other-assignment")
        await content.read(agent: other) { _ in .agentConversation(.init(agentID: "other", assignmentID: "other-assignment",
            result: "Other result", transcript: nil, failure: nil, canResume: false)) }
        pending?.resume(returning: response("Old archive"))
        await oldRead.value
        #expect(content.detail?.agentID == "other")
        #expect(content.detail?.transcript == nil)
    }
}

#if os(macOS)
import AppKit
import SwiftUI

extension AgentConversationContentTests {
    @Test("@spec AGENT-6.318: While an exited agent offers recovery, the header shall distinguish resuming a saved conversation from resending the task, omit unavailable restart actions, and keep New agent and Close accessible in narrow panes.",
          arguments: [AgentSessionInfo.ExitRecovery.resumeConversation, .retryTask, .closeOnly], [CGFloat(220), 700])
    func recoveryHeader(recovery: AgentSessionInfo.ExitRecovery, width: CGFloat) async throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: width, height: 220),
            styleMask: .borderless, backing: .buffered, defer: false)
        var operations: [AgentConversationAction.RecoveryOperation] = []
        let menu = NewAgentMenu(label: AnyView(Text("New agent"))) { _, _, _ in }
        let host = NSHostingView(rootView: AgentRecoveryControls(recovery: recovery, chooseAgent: AnyView(menu)) {
            operations.append($0)
        }.frame(width: width, height: 220).environment(\.accessibilityEnabled, true))
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(50))

        #expect(accessibilityContainsText("Resume", in: host) == (recovery == .resumeConversation))
        #expect(accessibilityContainsText("Retry launch", in: host) == (recovery == .retryTask))
        let menuFrame = try #require(accessibilityFrame("workspace.agent.add", in: host))
        let closeFrame = try #require(accessibilityFrame("agent.recovery.close", in: host))
        #expect(window.frame.contains(menuFrame))
        #expect(window.frame.contains(closeFrame))
        #expect(!menuFrame.intersects(closeFrame))
        if recovery == .closeOnly {
            #expect(accessibilityFrame("agent.recovery.restart", in: host) == nil)
        } else {
            let restartFrame = try #require(accessibilityFrame("agent.recovery.restart", in: host))
            #expect(window.frame.contains(restartFrame))
            #expect(!restartFrame.intersects(menuFrame))
            #expect(!restartFrame.intersects(closeFrame))
            if width == 700 {
                #expect(abs(restartFrame.midY - closeFrame.midY) < 2)
            }
            #expect(accessibilityPress("agent.recovery.restart", in: host))
            #expect(operations == [.restart])
        }
        #expect(accessibilityPress("agent.recovery.close", in: host))
        #expect(operations.last == .close)
    }
}
#endif
