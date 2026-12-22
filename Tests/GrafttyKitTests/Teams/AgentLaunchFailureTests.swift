import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

@MainActor
struct AgentLaunchFailureTests {
    private static func starting(_ provider: TeamHookRuntime = .claude) -> ManagedAgent {
        var agent = ManagedAgent(name: "demo", provider: provider, parent: nil, status: .starting,
                                 launchOrigin: .cliAgentAdd, isPrimary: true)
        agent.paneSlotID = PaneSlotID()
        agent.paneSessionID = PaneSessionID()
        return agent
    }

    @Test("A background launch that failed before its worktree was opened is on stage when the worktree opens.")
    func unopenedWorktreeShowsItsFailedLaunch() throws {
        var agent = Self.starting()
        let slot = try #require(agent.paneSlotID)
        agent.launchFailed(reason: "Claude exited with status 127.")
        var worktree = WorktreeEntry(path: "/repo/demo", branch: "demo", state: .closed)
        worktree.agents = [agent]
        worktree.recordManagedSessionEnd(slot: slot, reason: "Terminal session ended")
        worktree.ensureWorkspaceLayout()
        #expect(worktree.presentationPane == slot)
        #expect(worktree.canvasTree.allLeaves == [slot])
        #expect(worktree.exitRecovery(for: worktree.agents[0]) == .retryTask)

        let dismissed = worktree.dismissCompletedTab(slot)
        #expect(dismissed)
        worktree.ensureWorkspaceLayout()
        #expect(worktree.workspaceLayout?.sessions.isEmpty == true)
    }

    @Test("@spec AGENT-6.341: When an agent's launch fails, the application shall mark its worktree with a notice that names the provider, so that it appears in Needs you, without replacing a waiting agent request.")
    func failedLaunchRaisesNotice() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.controlCapabilities.insert(.paneAgent)
        platform.platformResponse = .error("Could not start the agent's terminal backend.")
        func add() async {
            _ = await AgentControl.handle(.init(action: .add, callerWorktree: "/repo", name: "demo", worktree: "/repo",
                provider: .claude, launchOrigin: .userInterface), platform: platform)
        }
        await add()
        let worktree = platform.state.repos[0].worktrees[0]
        #expect(worktree.attention?.text == "Claude could not start")
        #expect(worktree.attention?.source != .commandFinished)
        // The page needs a place in the workspace even though the pane never opened.
        #expect(worktree.agents.last?.presentationSlotID != nil)

        let request = Attention(text: "Claude needs input", timestamp: Date(), source: .agentStop)
        platform.state.repos[0].worktrees[0].attention = request
        await add()
        #expect(platform.state.repos[0].worktrees[0].attention == request)
    }

    @Test("A terminal that closes because its agent could not start records a failed launch, with the exit status when it was reported.",
          arguments: [true, false])
    func exitedTerminalRecordsFailedLaunch(reported: Bool) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let agent = Self.starting()
        let slot = try #require(agent.paneSlotID)
        platform.state.repos[0].worktrees[0].agents = [agent]
        if reported {
            try AgentLifecycleHandoff(directory: platform.agentPromptDirectory.appendingPathComponent("lifecycle"))
                .publish(.init(agentID: agent.id, assignmentID: agent.assignmentID,
                               sessionID: #require(agent.paneSessionID), exitCode: 127))
        }
        try await AgentControl.terminalExited(path: "/repo", slot: slot, preserveView: true, platform: platform)
        let worktree = platform.state.repos[0].worktrees[0]
        #expect(worktree.exitRecovery(for: worktree.agents[0]) == .retryTask)
        #expect(worktree.attention?.text == "Claude could not start")
        #expect(worktree.agents[0].failure?.contains("PATH") == reported)
    }

    @Test("Closing one failed agent keeps the notice while another agent of the same provider still needs a retry.")
    func noticeOutlivesOneOfTwoFailures() throws {
        var worktree = WorktreeEntry(path: "/repo/demo", branch: "demo", state: .running)
        var additional = Self.starting()
        additional.isPrimary = false
        worktree.agents = [Self.starting(), additional]
        for agent in worktree.agents {
            worktree.recordManagedSessionEnd(slot: try #require(agent.paneSlotID), reason: "Terminal session ended")
        }
        #expect(worktree.attention?.text == "Claude could not start")
        func close(_ index: Int) throws {
            let previous = worktree.agents[index]
            try worktree.agents[index].beginClose(completion: #require(previous.completion?.id))
            worktree.updateLaunchFailureNotice(previous: previous, current: worktree.agents[index])
        }
        try close(1)
        #expect(worktree.attention?.text == "Claude could not start")
        try close(0)
        #expect(worktree.attention == nil)
    }

    @Test("A terminal that closes while its agent is still starting raises the notice once.")
    func closedTerminalRaisesNoticeOnce() throws {
        let agent = Self.starting(.codex)
        let slot = try #require(agent.paneSlotID)
        var worktree = WorktreeEntry(path: "/repo/demo", branch: "demo", state: .running)
        worktree.agents = [agent]
        worktree.recordManagedSessionEnd(slot: slot, reason: "Terminal session ended", preserveView: true)
        #expect(worktree.attention?.text == "Codex could not start")
        worktree.attention = nil
        worktree.recordManagedSessionEnd(slot: slot, reason: "Terminal session ended")
        #expect(worktree.attention == nil)
    }
}
