import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

/// How an agent's end is detected, recorded and shown.
@MainActor
struct AgentEndingTests {
    /// The sessions zmx would list right now.
    private final class Sessions: @unchecked Sendable {
        private let lock = NSLock()
        private var names: Set<String> = []
        var current: Set<String> {
            get { lock.withLock { names } }
            set { lock.withLock { names = newValue } }
        }
    }

    /// The clock never advances, so a cached listing never expires during a test.
    private static func launcher(_ sessions: Sessions) -> ZmxLauncher {
        let start = ContinuousClock.now
        return ZmxLauncher(executable: URL(fileURLWithPath: "/bin/sh"), zmxDir: FileManager.default.temporaryDirectory,
                           monotonicNow: { start }, querySessions: { sessions.current })
    }

    private static func platform(status: ManagedAgent.Status = .running) throws
        -> (ControlRequestCoreTests.RecordingPlatform, ManagedAgent, PaneSlotID) {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let slot = try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        var agent = ManagedAgent(name: "demo", provider: .claude, parent: nil, status: status,
                                 launchOrigin: .userInterface, isPrimary: true)
        agent.paneSlotID = slot
        agent.paneSessionID = platform.state.repos[0].worktrees[0].paneSessions[slot]
        agent.providerSessionID = "conversation"
        platform.state.repos[0].worktrees[0].agents = [agent]
        return (platform, agent, slot)
    }

    private static func reportExit(_ code: Int, of agent: ManagedAgent,
                                   on platform: ControlRequestCoreTests.RecordingPlatform) async throws {
        try AgentLifecycleHandoff(directory: platform.agentPromptDirectory.appendingPathComponent("lifecycle"))
            .publish(.init(agentID: agent.id, assignmentID: agent.assignmentID,
                           sessionID: #require(agent.paneSessionID), exitCode: code))
        await AgentControl.reconcileOutbox(platform: platform)
    }

    @Test("@spec AGENT-6.386: When an agent's terminal session is missing from a session list, the application shall confirm the absence with a list started after that check before it records an exit.")
    func registrationDuringACachedListingKeepsTheAgentRunning() async throws {
        let (platform, _, _) = try Self.platform(status: .starting)
        let sessions = Sessions()
        let launcher = Self.launcher(sessions)
        platform.zmxLauncher = launcher
        // Another reader lists the sessions after the launch began and before its terminal existed.
        #expect(try await launcher.liveSessionNames().isEmpty)
        sessions.current = [platform.paneSession]

        _ = try await AgentControl.sessionContext(path: "/repo", agentID: "claude-123456789abc",
            paneSessionName: platform.paneSession, provider: .claude, providerSessionID: "conversation",
            isSessionStart: true, platform: platform)

        let current = platform.state.repos[0].worktrees[0].agents[0]
        #expect(current.status == .running)
        #expect(current.completion == nil)
        #expect(current.processObservation != .exited)
    }

    /// Resume keeps the terminal's session name, so a list read while the agent was stopped
    /// correctly lacks a name that is live again a moment later.
    @Test("An agent resumed after Stop stays running although the list from while it was stopped is still cached, and a mistaken end of it is restored.")
    func resumeAfterStopWithAReusedSessionName() async throws {
        let (platform, original, slot) = try Self.platform()
        var agent = try Self.runningProvider(original, on: platform)
        let sessions = Sessions()
        let launcher = Self.launcher(sessions)
        platform.zmxLauncher = launcher
        agent.requestSessionClose(reason: "Terminated by user.")
        agent.sessionEnded(reason: "Terminal closed", ending: .stopped)
        try agent.beginClose(completion: #require(agent.completion?.id))
        agent.didClose()
        #expect(try await launcher.liveSessionNames().isEmpty)

        try agent.restartConversation()
        #expect(agent.paneSessionID == original.paneSessionID)
        platform.state.repos[0].worktrees[0].agents = [agent]
        sessions.current = [platform.paneSession]
        func current() -> ManagedAgent { platform.state.repos[0].worktrees[0].agents[0] }
        _ = try await AgentControl.sessionContext(path: "/repo", agentID: "claude-123456789abc",
            paneSessionName: platform.paneSession, provider: .claude, providerSessionID: "conversation",
            isSessionStart: true, platform: platform)
        #expect(current().status == .running)
        #expect(current().completion == nil)

        // What an earlier version recorded for the resumed agent.
        try AgentControl.sessionEnded(path: "/repo", slot: slot, reason: "Terminal process exited",
                                      preserveView: true, ending: .sessionMissing, platform: platform)
        #expect(platform.state.repos[0].worktrees[0].attention?.text == "Claude ended unexpectedly")
        launcher.invalidateLiveSessionCache()
        await AgentControl.reconcileOutbox(platform: platform)
        #expect(current().status == .running)
        #expect(current().completion == nil)
        #expect(platform.state.repos[0].worktrees[0].attention == nil)
    }

    @Test("An agent that dies before its worktree is opened is on stage, with its reason and Resume, when the worktree opens.")
    func unopenedWorktreeShowsItsEndedAgent() async throws {
        let (platform, agent, slot) = try Self.platform()
        // A new worktree starts with an empty layout, which only opening the page fills.
        platform.state.repos[0].worktrees[0].workspaceLayout = WorkspaceLayout()
        try await Self.reportExit(1, of: agent, on: platform)

        var worktree = platform.state.repos[0].worktrees[0]
        worktree.ensureWorkspaceLayout()
        #expect(worktree.presentationPane == slot)
        #expect(worktree.canvasTree.allLeaves == [slot])
        #expect(worktree.exitRecovery(for: worktree.agents[0]) == .resumeConversation)
        #expect(worktree.agents[0].failure == "Claude exited with status 1.")

        let dismissed = worktree.dismissCompletedTab(slot)
        #expect(dismissed)
        worktree.ensureWorkspaceLayout()
        #expect(worktree.workspaceLayout?.sessions.isEmpty == true)
    }

    @Test("@spec AGENT-6.382: When an ongoing agent exits unexpectedly, the application shall mark its worktree with a notice that names the provider, so that it appears in Needs you, and shall withdraw the notice when the user resumes or closes that agent.")
    func unexpectedExitRaisesNotice() async throws {
        let (platform, agent, _) = try Self.platform()
        try await Self.reportExit(1, of: agent, on: platform)
        #expect(platform.state.repos[0].worktrees[0].attention?.text == "Claude ended unexpectedly")

        var worktree = platform.state.repos[0].worktrees[0]
        let crashed = worktree.agents[0]
        #expect(crashed.ending == .crashed)
        worktree.agents[0].requestSessionClose(reason: "Closed")
        #expect(worktree.agents[0].ending == .stopped)
        worktree.updateEndNotice(previous: crashed, current: worktree.agents[0])
        #expect(worktree.attention == nil)
    }

    @Test("An ordinary exit, a termination signal and an exit from a stopped worktree raise no notice.",
          arguments: [(0, true), (143, true), (137, false)])
    func expectedExitRaisesNoNotice(code: Int, bound: Bool) async throws {
        let (platform, agent, slot) = try Self.platform()
        if !bound { platform.state.repos[0].worktrees[0].paneSessions[slot] = nil }
        try await Self.reportExit(code, of: agent, on: platform)
        #expect(platform.state.repos[0].worktrees[0].agents[0].ending == .exited)
        #expect(platform.state.repos[0].worktrees[0].attention == nil)
    }

    @Test("A provider's own exit report replaces an end inferred from a missing terminal.")
    func reportReplacesInference() async throws {
        let (platform, original, slot) = try Self.platform()
        try AgentControl.sessionEnded(path: "/repo", slot: slot, reason: "Terminal process exited",
                                      preserveView: true, ending: .sessionMissing, platform: platform)
        let inferred = platform.state.repos[0].worktrees[0].agents[0]
        #expect(inferred.ending == .sessionMissing)
        try await Self.reportExit(1, of: original, on: platform)
        let reported = platform.state.repos[0].worktrees[0].agents[0]
        #expect(reported.ending == .crashed)
        #expect(reported.failure == "Claude exited with status 1.")
        #expect(reported.completion?.id == inferred.completion?.id)
        #expect(reported.results.count == 1)
    }

    @Test("A late exit report leaves a close in progress able to finish.")
    func lateReportKeepsACloseInProgress() throws {
        var (_, agent, _) = try Self.platform()
        agent.sessionEnded(reason: "Terminal process exited", ending: .sessionMissing)
        try agent.beginClose(completion: #require(agent.completion?.id))
        agent.sessionEnded(reason: "Claude exited with status 1.", ending: .crashed)
        #expect(agent.status == .closing)
        agent.didClose()
        #expect(agent.status == .closed)
    }

    @Test("Closing an agent that its host could not restart records that the user stopped it.")
    func closeAfterHostRestartAttemptIsAStop() throws {
        var (_, agent, _) = try Self.platform()
        agent.sessionEnded(reason: "Terminal process was absent after restart", ending: .hostStopped)
        agent.hostRestartAttempted()
        agent.requestSessionClose(reason: "Closed")
        #expect(agent.ending == .stopped)
        #expect(!AgentSessionEnding.showsPage(agent.ending, recovery: agent.exitRecovery))
    }

    @Test("Dismissing a tab leaves the layout of a worktree that does not hold it unchanged.")
    func dismissalLeavesOtherWorktreesAlone() {
        let slot = PaneSlotID()
        var worktree = WorktreeEntry(path: "/repo/other", branch: "other", state: .running)
        worktree.splitTree = SplitTree(root: .leaf(slot))
        let before = worktree.workspaceLayout
        let dismissed = [PaneSlotID(), slot].map { worktree.dismissCompletedTab($0) }
        #expect(dismissed == [false, false])
        #expect(worktree.workspaceLayout == before)
    }

    @Test("@spec AGENT-6.383: When an agent's provider exits, the application shall stop showing its pane as working, even if the provider never reported the end of its turn.")
    func endedAgentStopsWorking() async throws {
        let (platform, agent, _) = try Self.platform()
        try await Self.reportExit(1, of: agent, on: platform)
        #expect(platform.endedAgentSessions == [platform.paneSession])
    }

    /// The agent's provider is registered and running, in a terminal that is listed.
    private static func runningProvider(_ agent: ManagedAgent, on platform: ControlRequestCoreTests.RecordingPlatform,
                                        registeredIn terminal: String? = nil) throws -> ManagedAgent {
        var agent = agent
        agent.nativeAgentID = "claude-123456789abc"
        try platform.teamPresence.write(.init(teamID: "/repo", worktree: "/repo", runtime: .claude,
            paneSessionName: terminal ?? platform.paneSession, pid: ProcessInfo.processInfo.processIdentifier,
            registeredAt: Date(), agentID: "claude-123456789abc"))
        let sessions = Sessions()
        sessions.current = [platform.paneSession]
        platform.zmxLauncher = Self.launcher(sessions)
        return agent
    }

    @Test("@spec AGENT-6.384: While an ongoing agent is recorded as ended only because its terminal was missing from a session list, when its provider proves to be running in that terminal, the application shall restore the agent as running, and shall not restore one that the user stopped or whose provider reported its exit.",
          arguments: [true, false])
    func mistakenEndIsRestored(savedByEarlierVersion: Bool) async throws {
        let (platform, original, _) = try Self.platform()
        var agent = try Self.runningProvider(original, on: platform)
        agent.sessionEnded(reason: "Terminal process exited", ending: .sessionMissing)
        if savedByEarlierVersion {
            var record = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(agent)) as? [String: Any])
            #expect(record.removeValue(forKey: "ending") != nil)
            agent = try JSONDecoder().decode(ManagedAgent.self, from: JSONSerialization.data(withJSONObject: record))
        }
        platform.state.repos[0].worktrees[0].agents = [agent]
        await AgentControl.reconcileOutbox(platform: platform)

        let current = platform.state.repos[0].worktrees[0].agents[0]
        #expect(current.status == .running)
        #expect(current.completion == nil)
        #expect(current.results.isEmpty)
        #expect(current.failure == nil)
        #expect(current.assignmentID == original.assignmentID)
    }

    @Test("An agent whose conversation now runs in another terminal stays ended in the terminal it left.")
    func providerInAnotherTerminalIsNotRestored() async throws {
        let (platform, original, _) = try Self.platform()
        var agent = try Self.runningProvider(original, on: platform, registeredIn: "graftty-bbbb2222")
        agent.sessionEnded(reason: "Terminal process exited", ending: .sessionMissing)
        platform.state.repos[0].worktrees[0].agents = [agent]
        await AgentControl.reconcileOutbox(platform: platform)
        #expect(platform.state.repos[0].worktrees[0].agents[0].status == .interrupted)
    }

    @Test func deliberateEndIsNotRestored() async throws {
        let (platform, original, _) = try Self.platform()
        var stopped = try Self.runningProvider(original, on: platform)
        stopped.requestSessionClose(reason: "Terminal closure requested before assignment completion.")
        stopped.sessionEnded(reason: "Terminal process exited")
        platform.state.repos[0].worktrees[0].agents = [stopped]
        await AgentControl.reconcileOutbox(platform: platform)
        #expect(platform.state.repos[0].worktrees[0].agents[0].status == .interrupted)
        #expect(platform.state.repos[0].worktrees[0].attention == nil)
    }

    @Test func reportedExitIsNotRestored() async throws {
        let (platform, original, _) = try Self.platform()
        let agent = try Self.runningProvider(original, on: platform)
        platform.state.repos[0].worktrees[0].agents = [agent]
        try await Self.reportExit(1, of: agent, on: platform)
        await AgentControl.reconcileOutbox(platform: platform)
        #expect(platform.state.repos[0].worktrees[0].agents[0].status == .interrupted)
    }

    @Test("@spec AGENT-6.385: When an ongoing agent's session ends before a Mac, a paired Mac or a mobile device ever showed its tab, the application shall show its Session ended page there once, and shall not show it for an agent that the user stopped.",
          arguments: [true, false])
    func remoteViewerShowsUnseenEnd(stopped: Bool) async throws {
        let (platform, agent, _) = try Self.platform()
        if stopped {
            platform.state.repos[0].worktrees[0].agents[0].requestSessionClose(reason: "Closed.")
        }
        // The viewer drew this worktree before the agent existed.
        var layout = WorkspaceLayout<String>()
        try await Self.reportExit(1, of: agent, on: platform)
        let repo = platform.state.repos[0]
        let panes = WorktreePanes(entry: repo.worktrees[0], repo: repo,
                                  inputs: .init(origin: nil, projectID: "p", displayName: "demo"))
        layout.reconcile(with: panes, preservingSelection: true)
        #expect(layout.canvasSessions == (stopped ? [] : [platform.paneSession]))
        layout.remove(platform.paneSession)
        layout.reconcile(with: panes, preservingSelection: true)
        #expect(layout.sessions.isEmpty)
    }
}
