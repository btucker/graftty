import Foundation
import Testing
@testable import GrafttyKit
import GrafttyProtocol

/// The dispatcher shared by the Mac app and the headless host, driven
/// through a recording platform. Portable: runs on Linux CI.
@MainActor
@Suite("ControlRequestCore")
struct ControlRequestCoreTests {
    @MainActor
    final class RecordingRouting: ControlRemoteTeamRouting {
        var sends: [(caller: String, agent: String?, recipient: String, text: String, priority: TeamInboxPriority)] = []
        var rosterRequests = 0
        let remoteMember = TeamListMember(name: "Studio/remote/main", branch: "main", worktreePath: "graftty-mac://studio/remote",
            isMainWorktree: true, isRunning: true)

        func members() async -> [TeamListMember] {
            rosterRequests += 1
            return [remoteMember]
        }

        func send(callerWorktree: String, callerAgentID: String?, recipient: String,
                  text: String, priority: TeamInboxPriority) async -> ResponseMessage {
            sends.append((callerWorktree, callerAgentID, recipient, text, priority))
            return .ok
        }
    }

    @MainActor
    final class RecordingPlatform: ControlPlatform, CLIWorktreeCreationPlatform, CLIWorktreeRemovalPlatform {
        let root: URL
        var state: AppState
        let teamInbox: TeamInbox
        let teamEventDispatcher: TeamEventDispatcher
        let teamPresence: TeamPresenceStorage
        let attentionRecaps = AttentionRecapCoordinator()
        let attentionAnswerDeduplicator = AttentionAnswerDeduplicator()
        var attributedAnswerHandler: (@MainActor (_ worktreeID: String, _ paneID: String, _ sender: String, _ envelope: String, _ plainText: String) async -> AttributedAnswerChannelResult)?
        var beforePlatformRequest: (@MainActor (NotificationMessage) async -> Void)?
        var cloudTeamRouting: (any ControlCloudTeamRouting)?
        var routing: RecordingRouting? = RecordingRouting()
        var remoteTeamRouting: (any ControlRemoteTeamRouting)? { routing }
        var instructionsDirectory: URL { root }
        var drawingThemeContext: String?
        var stateChanges = 0
        var contextPublications: [String] = []
        var contextHandoff: AttentionFileHandoff { .init(rootDirectory: root.appendingPathComponent("context-handoff")) }
        func publishContextSnapshot(worktree: String) {
            contextPublications.append(worktree)
            try? state.publishContextSnapshot(worktree: worktree, handoff: contextHandoff)
        }
        var hostStart = ProcessIdentityReader.currentProcessStart
        var liveness: [(TeamHookEvent, String)] = []
        var subagentsRunning: [Bool] = []
        var notifications: [AgentStopNotificationContent] = []
        var platformRequests: [NotificationMessage] = []
        var platformResponse: ResponseMessage = .ok
        var closedAgentSlots: [PaneSlotID] = []
        var agentCloseFailure: String?
        var liveAgentSessionNames: Set<String>?
        var finishCreation: ((CLIWorktreeCreationPlan) -> String?)?
        var defaultAgentProvider: TeamHookRuntime? = .codex
        var creationAdmissions: [String] = []
        func creationDidBegin(repoPath: String, worktreePath: String, operationID: String) {
            creationAdmissions.append(operationID)
        }
        var beforeAgentClose: (@MainActor () async -> Void)?
        var beforeCompletionAppend: (@MainActor () async throws -> Void)?
        var controlCapabilities: Set<ControlCapability> = [.worktreeBase]
        var drainCalls = 0
        /// Stands in for pending handoff files the host applies before launching an agent (CONTEXT-107).
        var onDrainAttentionHandoff: (@MainActor () -> Void)?
        /// False stands in for a drain whose apply or save failed.
        var drainSucceeds = true
        func drainAttentionHandoff() async -> Bool {
            drainCalls += 1
            onDrainAttentionHandoff?()
            return drainSucceeds
        }

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("control-core-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            teamInbox = TeamInbox(rootDirectory: root.appendingPathComponent("inbox"))
            teamEventDispatcher = TeamEventDispatcher(inbox: teamInbox, preferencesProvider: { TeamEventRoutingPreferences() },
                                                      templateProvider: { "" })
            teamPresence = TeamPresenceStorage(rootDirectory: root.appendingPathComponent("teams"))
            var worktree = WorktreeEntry(path: "/repo", branch: "main", state: .running)
            let slot = PaneSlotID()
            worktree.splitTree = SplitTree(root: .leaf(slot))
            worktree.paneSessions = [slot: PaneSessionID()]
            state = AppState(repos: [RepoEntry(path: "/repo", displayName: "repo", worktrees: [worktree])])
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        var paneSession: String { ZmxLauncher.sessionName(for: state.repos[0].worktrees[0].paneSessions.values.first!) }

        func stateDidChange() throws { stateChanges += 1 }
        func providerActivity(path: String, paneSessionName: String?, sessionID: String?,
                              activity: ProviderSleepActivity, runtime: TeamHookRuntime) {}
        func recordHookLiveness(runtime: TeamHookRuntime, event: TeamHookEvent, sessionID: String?,
                                paneSessionName: String, attentionReason: AgentHookAttentionReason?,
                                subagentsRunning: Bool) {
            liveness.append((event, paneSessionName))
            self.subagentsRunning.append(subagentsRunning)
        }
        func instructionsDefaultBranch(repoPath: String, hint: String?) -> String? { hint }
        func paneTitle(for slot: PaneSlotID, in worktree: WorktreeEntry) -> String? { "editor" }
        func postAgentNotification(_ content: AgentStopNotificationContent, worktreePath: String) {
            notifications.append(content)
        }
        func hookDeliveryPolicy(presence: [TeamPresenceRecord]) -> TeamHookDeliveryPolicy { TeamHookDeliveryPolicy() }
        var worktreeCreations = CLIWorktreeCreationStore()
        let worktreeRemovals = CLIWorktreeRemovalStore()
        var worktreeCreation: any CLIWorktreeCreationPlatform { self }
        var worktreeRemoval: any CLIWorktreeRemovalPlatform { self }
        var agentPromptDirectory: URL { root }
        var saveStateNowCalls = 0
        var saveStateNowError: (any Error)?
        func saveStateNow() throws {
            saveStateNowCalls += 1
            if let saveStateNowError { throw saveStateNowError }
        }
        func finishWorktreeCreation(_ plan: CLIWorktreeCreationPlan) async -> String? { finishCreation?(plan) }
        func wakeWorktree(_ path: String) -> Bool { true }
        func removeWorktree(_ path: String, force: Bool) async -> Result<WorktreeRemovalOutcome, WorktreeRemovalError> {
            .success(WorktreeRemovalOutcome(dismissed: false))
        }
        func handlePlatformRequest(_ message: NotificationMessage) async -> ResponseMessage? {
            await beforePlatformRequest?(message)
            platformRequests.append(message)
            return platformResponse
        }
        func deliverAttributedAttentionAnswer(
            worktreeID: String,
            paneID: String,
            sender: String,
            formattedEnvelope: String,
            plainText: String
        ) async -> AttributedAnswerChannelResult {
            if let attributedAnswerHandler {
                return await attributedAnswerHandler(worktreeID, paneID, sender, formattedEnvelope, plainText)
            }
            return .unavailable
        }
        func agentSessionNames() async throws -> Set<String> {
            liveAgentSessionNames ?? Set(state.repos.flatMap(\.worktrees).flatMap { $0.paneSessions.values }.map(ZmxLauncher.sessionName(for:)))
        }
        func agentSessionIsAlive(worktree: String, slot: PaneSlotID) async throws -> Bool {
            guard let session = state.worktree(forPath: worktree)?.paneSessions[slot] else { return false }
            return liveAgentSessionNames?.contains(ZmxLauncher.sessionName(for: session)) ?? true
        }
        func closeAgentSession(worktree: String, slot: PaneSlotID) async throws {
            await beforeAgentClose?()
            if let agentCloseFailure { throw NSError(domain: "AgentTest", code: 1, userInfo: [NSLocalizedDescriptionKey: agentCloseFailure]) }
            closedAgentSlots.append(slot)
            if let index = state.indices(forWorktreePath: worktree) {
                state.repos[index.repo].worktrees[index.worktree].splitTree = state.repos[index.repo].worktrees[index.worktree].splitTree.removing(slot)
            }
        }
        func appendAgentCompletion(repo: RepoEntry, parent: TeamInboxEndpoint, completionID: UUID, body: String) async throws {
            try await beforeCompletionAppend?()
            try teamInbox.appendAgentCompletion(teamID: repo.path, teamName: repo.displayName,
                to: parent, completionID: completionID, body: body)
        }
    }

    @Test("@spec TEAM-14.32: When a team member query specifies a repository or worktree, the application shall preserve that scope and fetch remote members only for unscoped roster queries.")
    func scopedMembersStayLocal() async throws {
        let platform = try RecordingPlatform()
        let routing = try #require(platform.routing)
        for request in [
            NotificationMessage.teamMembers(callerWorktree: "/repo", worktree: nil, repo: "/repo"),
            .teamMembers(callerWorktree: "/repo", worktree: "/repo", repo: nil)
        ] {
            let response = await ControlRequestCore.handleRequest(request, platform: platform)
            guard case .teamList(_, let members) = response else { Issue.record("Expected roster"); continue }
            #expect(members.map(\.worktreePath) == ["/repo"])
        }
        #expect(routing.rosterRequests == 0)
        for request in [
            NotificationMessage.teamList(callerWorktree: "/repo"),
            .teamMembers(callerWorktree: "/repo", worktree: nil, repo: nil)
        ] {
            let response = await ControlRequestCore.handleRequest(request, platform: platform)
            guard case .teamList(_, let members) = response else { Issue.record("Expected roster"); continue }
            #expect(members.map(\.worktreePath) == ["/repo", routing.remoteMember.worktreePath])
        }
        #expect(routing.rosterRequests == 2)
    }

    /// The hook carries no prompt text, so it cannot tell the user's prompt from a teammate's
    /// delivered message; the staged progress event that carries the prompt decides (CONTEXT-103).
    @Test func aPromptHookWithoutItsTextLeavesAnAgentsUnreadNotice() async throws {
        let platform = try RecordingPlatform()
        let index = try #require(platform.state.indices(forWorktreePath: "/repo"))
        let key = try #require(AgentHookAttentionIdentity.key(runtime: .codex, sessionID: "session", callerAgentID: "one"))
        platform.state.repos[index.repo].worktrees[index.worktree].recordAgentStop(.init(
            agentName: "Codex", stoppedAt: Date().addingTimeInterval(-60),
            recap: .init(update: .init(attention: .init(kind: .notice, message: "Ready for review."))), providerSessionKey: key))
        #expect(platform.state.repos[index.repo].worktrees[index.worktree].unreadAgentNotices.count == 1)
        _ = await ControlRequestCore.handleRequest(.teamHook(callerWorktree: "/repo", callerAgentID: "one", runtime: .codex,
            event: .userPromptSubmit, sessionID: "session", paneSessionName: nil), platform: platform)
        #expect(platform.state.repos[index.repo].worktrees[index.worktree].unreadAgentNotices.count == 1)
    }

    @Test func promptHonorsConfirmationBeforeHostDrainsStop() async throws {
        let platform = try RecordingPlatform()
        let handoff = platform.contextHandoff
        let recap = AttentionRecap(title: "Task", completed: "Ready", next: "Review")
        platform.state.recordAgentRecap(recap, callerPath: "/repo", reportedAt: Date().addingTimeInterval(-90_000))
        let prompt = NotificationMessage.teamHook(callerWorktree: "/repo", callerAgentID: "one", runtime: .codex,
                                                   event: .userPromptSubmit, sessionID: "s", paneSessionName: nil)
        let before = await ControlRequestCore.handleRequest(prompt, platform: platform)
        guard case .teamHookOutput(let first) = before else { Issue.record("Missing hook output"); return }
        #expect(first.contains("Context check is due"))
        try handoff.publish(.init(update: .init(unchanged: true)), worktree: "/repo", agentID: "one")
        _ = try handoff.stop(worktree: "/repo", agentID: "one", runtime: .codex, sessionID: "s",
                             paneSessionName: nil, stopHookActive: false)
        let after = await ControlRequestCore.handleRequest(prompt, platform: platform)
        guard case .teamHookOutput(let next) = after else { Issue.record("Missing hook output"); return }
        #expect(next.contains("Context is fresh"))
    }

    @Test("@spec CONTEXT-83: When a socket report persists retained context, the application shall refresh its read-back snapshot without requiring another hook, while unchanged tool hooks shall not republish the snapshot.")
    func socketReportsRefreshSnapshotsWithoutPerToolPublication() async throws {
        let platform = try RecordingPlatform()
        try platform.state.publishContextSnapshot(worktree: "/repo", handoff: platform.contextHandoff)
        let recap = AttentionRecap(title: "Fix", completed: "Tested.", next: "Review.")
        _ = await ControlRequestCore.handleRequest(.attentionReport(callerWorktree: "/repo", callerAgentID: "one", recap: recap), platform: platform)
        #expect(try platform.contextHandoff.context(worktree: "/repo").brief?.completed == "Tested.")
        #expect(platform.contextPublications == ["/repo"])
        _ = await ControlRequestCore.handleRequest(.teamHook(callerWorktree: "/repo", callerAgentID: "one", runtime: .codex, event: .postToolUse, sessionID: "session", paneSessionName: nil), platform: platform)
        _ = await ControlRequestCore.handleRequest(.teamHook(callerWorktree: "/repo", callerAgentID: "one", runtime: .codex, event: .preToolUse, sessionID: "session", paneSessionName: nil), platform: platform)
        #expect(platform.contextPublications == ["/repo"])
    }

    @Test("@spec AGENT-3.30: When the app receives an Attention recap, it shall persist the brief immediately while reserving stopped attention and its notification for the actual Stop hook.")
    func recapPublishesBeforeCompletion() async throws {
        let platform = try RecordingPlatform()
        let recap = AttentionRecap(title: "Immediate report", completed: "Published", next: "Review", need: "Approve?", emoji: "🔇")
        #expect(await ControlRequestCore.handleRequest(.attentionReport(callerWorktree: "/repo", callerAgentID: "codex-a", recap: recap), platform: platform) == .ok)
        #expect(platform.state.worktree(forPath: "/repo")?.brief?.completed == "Published")
        #expect(platform.state.worktree(forPath: "/repo")?.emoji == "🔇")
        #expect(platform.state.worktree(forPath: "/repo")?.unseenAgentStop == nil)
        #expect(platform.notifications.isEmpty)
        #expect(platform.stateChanges == 1)
        _ = await ControlRequestCore.handleRequest(.teamHook(callerWorktree: "/repo", callerAgentID: "codex-a", runtime: .codex, event: .postToolUse, sessionID: "s", paneSessionName: nil), platform: platform)
        let result = await ControlRequestCore.handleRequest(.teamHook(callerWorktree: "/repo", callerAgentID: "codex-a", runtime: .codex, event: .stop, sessionID: "s", paneSessionName: nil, turnID: "turn"), platform: platform)
        #expect(result == .teamHookOutput("{}"))
        #expect(platform.state.worktree(forPath: "/repo")?.unseenAgentStop?.recap?.need == "Approve?")
        #expect(platform.notifications.count == 1)
    }

    /// CONTEXT-107: only an agent's launch reads its caller's turn, so a launch with no caller agent skips the drain.
    @Test("A launch without a caller agent does not wait for the Attention handoff")
    func callerlessLaunchSkipsTheHandoffDrain() async throws {
        let platform = try RecordingPlatform()
        platform.controlCapabilities.insert(.paneAgent)
        let response = await ControlRequestCore.handleRequest(.agent(.init(action: .add, callerWorktree: "/repo",
            name: "Uploader", worktree: "/repo", provider: .claude)), platform: platform)
        guard case .agents = response else {
            Issue.record("Expected agent launch, got \(String(describing: response))")
            return
        }
        #expect(platform.drainCalls == 0)
    }

    /// CONTEXT-106: a stop that reaches the host through the socket fallback ends the agent's turn too.
    @Test("A socket Stop ends the agent's active turn")
    func socketStopEndsActiveTurn() async throws {
        let platform = try RecordingPlatform()
        let recap = AttentionRecap(title: "Fix", completed: "Tested.", next: "Review.")
        _ = await ControlRequestCore.handleRequest(.attentionReport(callerWorktree: "/repo", callerAgentID: "codex-a", recap: recap), platform: platform)
        platform.state.repos[0].worktrees[0].recordTurnProgress(input: .init(text: "fix it", at: .now), agentID: "codex-a",
                                                                 sessionID: "s", hookEvent: .userPromptSubmit)
        try #require(platform.state.repos[0].worktrees[0].activeTurnInput(for: "codex-a") != nil)
        let result = await ControlRequestCore.handleRequest(.teamHook(callerWorktree: "/repo", callerAgentID: "codex-a", runtime: .codex, event: .stop, sessionID: "s", paneSessionName: nil, turnID: "turn"), platform: platform)
        #expect(result == .teamHookOutput("{}"))
        #expect(platform.state.repos[0].worktrees[0].activeTurnInput(for: "codex-a") == nil)
    }

    @Test("Completing an earlier report preserves a newer brief and does not repeat its history entry")
    func completionDoesNotRepublishOldBrief() async throws {
        let platform = try RecordingPlatform()
        let first = AttentionRecap(title: "Reports", completed: "First", next: "Review", need: "Approve first?",
            emoji: "🔇", historyEntry: .init(headline: "First report"))
        let second = AttentionRecap(title: "Reports", completed: "Second", next: "Review", emoji: "🔇",
            historyEntry: .init(headline: "Second report"))
        _ = await ControlRequestCore.handleRequest(.attentionReport(callerWorktree: "/repo", callerAgentID: "codex-a", recap: first), platform: platform)
        _ = await ControlRequestCore.handleRequest(.attentionReport(callerWorktree: "/repo", callerAgentID: "codex-b", recap: second), platform: platform)
        _ = await ControlRequestCore.handleRequest(.teamHook(callerWorktree: "/repo", callerAgentID: "codex-a", runtime: .codex, event: .stop, sessionID: "s", paneSessionName: nil, turnID: "turn"), platform: platform)
        #expect(platform.state.worktree(forPath: "/repo")?.brief?.completed == "Second")
        #expect(platform.state.worktree(forPath: "/repo")?.brief?.history.map(\.title) == ["First report", "Second report"])
        #expect(platform.state.worktree(forPath: "/repo")?.unseenAgentStop?.recap?.need == "Approve first?")
    }

    @Test("Socket Stop fallback carries a file-published report without a correction or stale reuse")
    func socketFallbackVerifiesFileReport() async throws {
        let platform = try RecordingPlatform()
        let handoff = AttentionFileHandoff(rootDirectory: platform.root.appendingPathComponent("handoff"))
        let recap = AttentionRecap(title: "Fallback", completed: "Published", next: "Review", need: "Approve?", emoji: "🔇")
        try handoff.publish(recap, worktree: "/repo", agentID: "codex-a")
        let report = try #require(handoff.publishedReport(worktree: "/repo", agentID: "codex-a"))
        let request = NotificationMessage.teamHook(callerWorktree: "/repo", callerAgentID: "codex-a", runtime: .codex, event: .stop, sessionID: "s", paneSessionName: nil, turnID: "first", fallbackReport: report)
        let roundTripped = try JSONDecoder().decode(NotificationMessage.self, from: JSONEncoder().encode(request))
        #expect(await ControlRequestCore.handleRequest(roundTripped, platform: platform) == .teamHookOutput("{}"))
        #expect(platform.state.worktree(forPath: "/repo")?.unseenAgentStop?.recap?.need == "Approve?")
        #expect(platform.notifications.count == 1)
        #expect(await ControlRequestCore.handleRequest(roundTripped, platform: platform) == .teamHookOutput("{}"))
        #expect(platform.notifications.count == 1)
        let restarted = try RecordingPlatform()
        restarted.state = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(platform.state))
        #expect(await ControlRequestCore.handleRequest(roundTripped, platform: restarted) == .teamHookOutput("{}"))
        #expect(restarted.notifications.isEmpty)
        let next = await ControlRequestCore.handleRequest(.teamHook(callerWorktree: "/repo", callerAgentID: "codex-a", runtime: .codex, event: .stop, sessionID: "s", paneSessionName: nil, turnID: "second", fallbackReport: report), platform: restarted)
        #expect(next == .teamHookOutput("{}"))
        #expect(restarted.state.worktree(forPath: "/repo")?.unseenAgentStop?.recap == nil)
        #expect(restarted.notifications.isEmpty)
    }

    @Test("@spec AGENT-3.31: When a report recovers after completion through another delivery path, the application shall ignore duplicate completion and record newer provider turns without reusing the consumed recap.", arguments: ["first", "second"])
    func recoveredReceiptCannotCompleteTwice(recoveredTurn: String) async throws {
        let platform = try RecordingPlatform()
        let handoff = AttentionFileHandoff(rootDirectory: platform.root.appendingPathComponent("handoff"))
        let recap = AttentionRecap(title: "Recovery", completed: "Published", next: "Review", need: "Approve?", emoji: "🔇")
        try handoff.publish(recap, worktree: "/repo", agentID: "codex-a")
        let report = try #require(handoff.publishedReport(worktree: "/repo", agentID: "codex-a"))
        let lock = handoff.rootDirectory.appendingPathComponent(".handoff.lock")
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createDirectory(at: lock, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) {
            try handoff.stop(worktree: "/repo", agentID: "codex-a", runtime: .codex,
                sessionID: "s", paneSessionName: nil, stopHookActive: false, turnID: "first")
        }
        #expect(await ControlRequestCore.handleRequest(.teamHook(callerWorktree: "/repo", callerAgentID: "codex-a", runtime: .codex, event: .stop, sessionID: "s", paneSessionName: nil, turnID: "first", fallbackReport: report), platform: platform) == .teamHookOutput("{}"))
        #expect(throws: (any Error).self) {
            try handoff.acknowledgeSocketStop(worktree: "/repo", agentID: "codex-a", sessionID: "s", turnID: "first", reportedAt: report.reportedAt)
        }
        // The completion fence must survive an app restart, independently
        // of both the in-memory coordinator and the broken handoff directory.
        platform.state = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(platform.state))
        try FileManager.default.removeItem(at: lock)
        _ = try handoff.stop(worktree: "/repo", agentID: "codex-a", runtime: .codex,
            sessionID: "s", paneSessionName: nil, stopHookActive: false, turnID: recoveredTurn)
        _ = try handoff.consumeStops { event in
            ControlRequestCore.recordStoppedTurn(callerPath: event.worktree, runtime: event.runtime, callerAgentID: event.agentID,
                sessionID: event.sessionID, paneSessionName: event.paneSessionName, recap: event.recap, stoppedAt: event.stoppedAt,
                recapReportedAt: event.recapReportedAt, turnID: event.turnID, platform: platform)
        }
        #expect(platform.notifications.count == 1)
        if recoveredTurn == "second" {
            #expect(platform.state.worktree(forPath: "/repo")?.unseenAgentStop?.recap == nil)
            ControlRequestCore.recordStoppedTurn(callerPath: "/repo", runtime: .codex, callerAgentID: "codex-a",
                sessionID: "s", paneSessionName: nil, recap: recap, stoppedAt: Date().addingTimeInterval(1),
                recapReportedAt: report.reportedAt.addingTimeInterval(-60), turnID: "third", platform: platform)
            #expect(platform.state.hasConsumedAgentReport(callerPath: "/repo", runtime: .codex,
                callerAgentID: "codex-a", sessionID: "s", reportedAt: report.reportedAt))
        }
    }

    @Test("A failed socket correction updates the persisted turn fence before restart")
    func genericSocketRecoverySurvivesRestart() async throws {
        let platform = try RecordingPlatform()
        let handoff = AttentionFileHandoff(rootDirectory: platform.root.appendingPathComponent("handoff"))
        let recap = AttentionRecap(title: "Recovery", completed: "Published", next: "Review", need: "Approve?", emoji: "🔇")
        try handoff.publish(recap, worktree: "/repo", agentID: "codex-a")
        let report = try #require(handoff.publishedReport(worktree: "/repo", agentID: "codex-a"))
        _ = await ControlRequestCore.handleRequest(.teamHook(callerWorktree: "/repo", callerAgentID: "codex-a", runtime: .codex, event: .stop, sessionID: "s", paneSessionName: nil, turnID: "first", fallbackReport: report), platform: platform)
        #expect(await ControlRequestCore.handleRequest(.teamHook(callerWorktree: "/repo", callerAgentID: "codex-a", runtime: .codex, event: .stop, sessionID: "s", paneSessionName: nil, turnID: "second", fallbackReport: report, contextRequired: true), platform: platform) == .teamHookOutput(TeamHookRenderer.requestRecap()))
        let failedCorrection = NotificationMessage.teamHook(callerWorktree: "/repo", callerAgentID: "codex-a", runtime: .codex, event: .stop, sessionID: "s", paneSessionName: nil, stopHookActive: true, turnID: "second", fallbackReport: report, contextRequired: true)
        #expect(await ControlRequestCore.handleRequest(failedCorrection, platform: platform) == .teamHookOutput("{}"))
        #expect(platform.notifications.count == 1)
        #expect(platform.state.worktree(forPath: "/repo")?.unseenAgentStop?.recap == nil)
        let restarted = try RecordingPlatform()
        restarted.state = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(platform.state))
        #expect(await ControlRequestCore.handleRequest(failedCorrection, platform: restarted) == .teamHookOutput("{}"))
        #expect(restarted.notifications.isEmpty)
    }

    @Test("fire-and-forget messages apply only on the message path and answer nil on the request path")
    func fireAndForgetSplit() async throws {
        let platform = try RecordingPlatform()
        #expect(await ControlRequestCore.handleRequest(.notify(path: "/repo", text: "hi"), platform: platform) == nil)
        #expect(platform.state.worktree(forPath: "/repo")?.attention == nil)
        #expect(ControlRequestCore.handleMessage(.notify(path: "/repo", text: "hi"), platform: platform))
        #expect(platform.state.worktree(forPath: "/repo")?.attention?.text == "hi")
        #expect(platform.stateChanges == 1)
        #expect(!ControlRequestCore.handleMessage(.listPanes(path: "/repo"), platform: platform))
    }

    @Test("notify auto-clear removes only the attention it set")
    func notifyAutoClear() async throws {
        let platform = try RecordingPlatform()
        ControlRequestCore.handleMessage(.notify(path: "/repo", text: "soon", clearAfter: 0.05), platform: platform)
        #expect(platform.state.worktree(forPath: "/repo")?.attention?.clearAfter == 0.05)
        for _ in 0..<100 where platform.state.worktree(forPath: "/repo")?.attention != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(platform.state.worktree(forPath: "/repo")?.attention == nil)

        ControlRequestCore.handleMessage(.notify(path: "/repo", text: "old", clearAfter: 0.05), platform: platform)
        ControlRequestCore.handleMessage(.notify(path: "/repo", text: "new"), platform: platform)
        try await Task.sleep(for: .milliseconds(200))
        #expect(platform.state.worktree(forPath: "/repo")?.attention?.text == "new")
    }

    @MainActor
    final class ManualTimer {
        var now = ContinuousClock.now
        var deadlines: [ContinuousClock.Instant] = []
    }

    @Test("notify auto-clear fixes its deadline when the notify arrives, so a busy main actor cannot postpone it")
    func notifyAutoClearDeadlineIsFixedAtArrival() async throws {
        let platform = try RecordingPlatform()
        let timer = ManualTimer()
        let arrival = timer.now
        ControlRequestCore.handleMessage(.notify(path: "/repo", text: "soon", clearAfter: 1), platform: platform,
                                         now: { timer.now }, sleepUntil: { timer.deadlines.append($0) })
        // The main actor stays busy for five seconds before the timer task runs.
        timer.now = arrival + .seconds(5)
        for _ in 0..<1000 where platform.state.worktree(forPath: "/repo")?.attention != nil { await Task.yield() }
        #expect(timer.deadlines == [arrival + .seconds(1)])
        #expect(platform.state.worktree(forPath: "/repo")?.attention == nil)
    }

    @Test("requests the core does not own reach the platform unchanged")
    func platformRequestsForwarded() async throws {
        let platform = try RecordingPlatform()
        for message: NotificationMessage in [.listPanes(path: "/repo"), .closePane(path: "/repo", index: 1),
                                             .reconnectRemoteClient(target: "mac")] {
            #expect(await ControlRequestCore.handleRequest(message, platform: platform) == .ok)
        }
        #expect(platform.platformRequests == [.listPanes(path: "/repo"), .closePane(path: "/repo", index: 1),
                                              .reconnectRemoteClient(target: "mac")])
        _ = await ControlRequestCore.handleRequest(.teamList(callerWorktree: "/repo"), platform: platform)
        #expect(platform.platformRequests.count == 3)
    }

    @Test("graftty-mac sends forward through remote routing after caller checks")
    func remoteForwarding() async throws {
        let platform = try RecordingPlatform()
        let address = "graftty-mac://device/Users/peer/api"
        #expect(await ControlRequestCore.handleRequest(.teamSend(callerWorktree: "/repo", callerAgentID: "codex-a",
            recipient: address, text: "hello", priority: .urgent), platform: platform) == .ok)
        #expect(await ControlRequestCore.handleRequest(.teamSend(callerWorktree: "/repo", recipient: address,
            text: "hi", priority: .normal), platform: platform) == .ok)
        let routing = try #require(platform.routing)
        #expect(routing.sends.map(\.text) == ["hello", "hi"])
        #expect(routing.sends.map(\.agent) == ["codex-a", nil])
        #expect(routing.sends.map(\.priority) == [.urgent, .normal])

        #expect(await ControlRequestCore.handleRequest(.teamSend(callerWorktree: "/untracked", recipient: address,
            text: "x", priority: .normal), platform: platform) == .error(TeamInboxRequestError.callerNotTracked.description))
        #expect(routing.sends.count == 2)
        platform.routing = nil
        #expect(await ControlRequestCore.handleRequest(.teamSend(callerWorktree: "/repo", recipient: address,
            text: "x", priority: .normal), platform: platform) == .error("remote team connection is unavailable"))
        #expect(routing.sends.count == 2)
    }

    @Test("team hooks record liveness only for panes tracked in the caller's worktree and record routine stops silently")
    func teamHookPlatformEffects() async throws {
        let platform = try RecordingPlatform()
        let pane = platform.paneSession
        _ = await ControlRequestCore.handleRequest(.teamHook(callerWorktree: "/repo", runtime: .codex, event: .preToolUse,
            sessionID: "s", paneSessionName: pane), platform: platform)
        _ = await ControlRequestCore.handleRequest(.teamHook(callerWorktree: "/elsewhere", runtime: .codex, event: .preToolUse,
            sessionID: "s", paneSessionName: pane), platform: platform)
        #expect(platform.liveness.map(\.0) == [.preToolUse])

        _ = await ControlRequestCore.handleRequest(.teamHook(callerWorktree: "/repo", callerAgentID: "codex-a",
            runtime: .codex, event: .stop, sessionID: "s", paneSessionName: pane, stopHookActive: true),
            platform: platform)
        let stop = try #require(platform.state.worktree(forPath: "/repo")?.lastAgentStop)
        #expect(stop.agentName == "Codex")
        #expect(stop.paneTitle == "editor")
        #expect(platform.notifications.isEmpty)

        _ = await ControlRequestCore.handleRequest(.teamHook(callerWorktree: "/repo", runtime: .claude, event: .stop,
            sessionID: "c", paneSessionName: pane, stopHookActive: true, subagentsRunning: true), platform: platform)
        #expect(platform.subagentsRunning == [false, false, true])
    }

    @Test("no-op PostToolUse hooks preserve persistenceRevision and skip stateDidChange")
    func noOpPostToolUseSkipsStateDidChange() async throws {
        let platform = try RecordingPlatform()
        let pane = platform.paneSession
        // First PostToolUse records initial progress timestamp and mutates state once.
        _ = await ControlRequestCore.handleRequest(.teamHook(
            callerWorktree: "/repo", callerAgentID: "codex-a", runtime: .codex,
            event: .postToolUse, sessionID: "s", paneSessionName: pane
        ), platform: platform)
        let changesAfterFirst = platform.stateChanges
        let revisionAfterFirst = platform.state.persistenceRevision

        // Subsequent PostToolUse with no stop/attention change must be a pure no-op.
        _ = await ControlRequestCore.handleRequest(.teamHook(
            callerWorktree: "/repo", callerAgentID: "codex-a", runtime: .codex,
            event: .postToolUse, sessionID: "s", paneSessionName: pane
        ), platform: platform)
        #expect(platform.state.persistenceRevision == revisionAfterFirst)
        #expect(platform.stateChanges == changesAfterFirst)
    }

    @Test("worktree list, context show, and attention control work locally and report a clear error for remote on headless hosts")
    func crossWorktreeReadAndAttentionCore() async throws {
        let platform = try RecordingPlatform()
        let slot = try #require(platform.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        var recap = AttentionRecap(title: "Auth", context: "Login cleanup", completed: "Refactored tokens", next: "Ship", need: "Ship now?")
        recap.options = [.init(label: "Ship", suggested: true), .init(label: "Hold")]
        let askStop = SidebarAgentStop(
            agentName: "Codex",
            stoppedAt: Date(timeIntervalSinceReferenceDate: 100),
            recap: recap,
            paneSlotID: slot.id.uuidString,
            providerSessionKey: "codex-1"
        )
        var noticeRecap = AttentionRecap(title: "Auth", completed: "Refactored tokens", next: "Ship")
        noticeRecap.notice = "Migration passed"
        let noticeStop = SidebarAgentStop(
            agentName: "Codex",
            stoppedAt: Date(timeIntervalSinceReferenceDate: 110),
            recap: noticeRecap,
            paneSlotID: slot.id.uuidString,
            providerSessionKey: "codex-1"
        )
        platform.state.repos[0].worktrees[0].recordAgentRecap(recap, at: Date(timeIntervalSinceReferenceDate: 100))
        platform.state.repos[0].worktrees[0].unseenAgentStop = askStop
        platform.state.repos[0].worktrees[0].unreadAgentNotices = [noticeStop]

        guard case .worktreeList(let list)? = await ControlRequestCore.handleRequest(
            .listWorktrees(project: nil, remote: nil, localOnly: false, includeGit: false),
            platform: platform
        ) else { Issue.record("expected worktreeList"); return }
        #expect(list.hosts.count == 1)
        #expect(list.hosts[0].isLocal && list.hosts[0].status == .connected)
        #expect(list.worktrees.count == 1)
        #expect(list.worktrees[0].brief?.title == "Auth")
        #expect(list.worktrees[0].attention.pendingAsk?.question == "Ship now?")
        #expect(list.worktrees[0].attention.unreadNotices.map(\.message) == ["Migration passed"])

        // Remote requests without a remote platform return a clear error (Linux headless runner behavior).
        guard case .error(let remoteErr)? = await ControlRequestCore.handleRequest(
            .listWorktrees(project: nil, remote: "Studio", localOnly: false, includeGit: false),
            platform: platform
        ) else { Issue.record("expected error for --remote on headless platform"); return }
        #expect(remoteErr.lowercased().contains("remote"))

        // context show returns retained brief + attention without mutating state.
        let changesBeforeShow = platform.stateChanges
        guard case .worktreeContext(let ctx)? = await ControlRequestCore.handleRequest(
            .showWorktreeContext(target: "/repo", remote: nil),
            platform: platform
        ) else { Issue.record("expected worktreeContext"); return }
        #expect(ctx.brief?.title == "Auth")
        #expect(ctx.attention.pendingAsk?.question == "Ship now?")
        #expect(platform.stateChanges == changesBeforeShow)

        // attention list returns ask + notice with deterministic occurrence tokens.
        guard case .attentionList(let attnItems)? = await ControlRequestCore.handleRequest(
            .listAttention(worktree: nil, project: nil, remote: nil, localOnly: true),
            platform: platform
        ) else { Issue.record("expected attentionList"); return }
        #expect(attnItems.map(\.kind) == [.ask, .notice])
        let askOcc = attnItems[0].occurrenceID
        let noticeOcc = attnItems[1].occurrenceID
        #expect(askOcc == AttentionOccurrenceToken.id(for: askStop.occurrence))
        #expect(noticeOcc == AttentionOccurrenceToken.id(for: noticeStop.occurrence))

        // Invalid option is rejected before touching any pane.
        guard case .error(let badOpt)? = await ControlRequestCore.handleRequest(
            .answerAttention(target: "/repo", remote: nil, paneID: nil, occurrence: askOcc,
                             text: "Wrong", option: "Wrong", callerWorktree: "/repo/main", callerAgentID: "codex-main"),
            platform: platform
        ) else { Issue.record("expected error for invalid option"); return }
        #expect(badOpt.contains("Available options"))
        #expect(platform.platformRequests.isEmpty)

        // Stale occurrence is rejected.
        #expect(await ControlRequestCore.handleRequest(
            .answerAttention(target: "/repo", remote: nil, paneID: nil, occurrence: "deadbeef00000000",
                             text: "Ship", option: "Ship", callerWorktree: "/repo/main", callerAgentID: "codex-main"),
            platform: platform
        ) == .error("This request has changed or already cleared."))

        // Valid option delivers wrapped <graftty-peer-message> for .agent provenance.
        #expect(await ControlRequestCore.handleRequest(
            .answerAttention(target: "/repo", remote: nil, paneID: nil, occurrence: askOcc,
                             text: "Ship", option: "Ship", callerWorktree: "/repo/main", callerAgentID: "codex-main"),
            platform: platform
        ) == .ok)
        guard case .sendPane("/repo", 1, let sent, true)? = platform.platformRequests.last else {
            Issue.record("expected sendPane")
            return
        }
        #expect(sent == "\u{1B}[200~<graftty-peer-message agent=\"/repo/main#codex-main\" graftty-history-encoding=\"xml-v1\">Ship</graftty-peer-message>\u{1B}[201~")

        // Dismiss all notices leaves the pending ask intact and persists state.
        #expect(await ControlRequestCore.handleRequest(
            .dismissAttention(target: "/repo", remote: nil, paneID: nil, occurrence: nil, allNotices: true),
            platform: platform
        ) == .ok)
        #expect(platform.state.repos[0].worktrees[0].unreadAgentNotices.isEmpty)
        #expect(platform.state.repos[0].worktrees[0].unseenAgentStop?.occurrence == askStop.occurrence)

        // Dismissing the ask by exact occurrence + asking pane clears it; mismatched pane is rejected.
        #expect(await ControlRequestCore.handleRequest(
            .dismissAttention(target: "/repo", remote: nil, paneID: "wrong-pane", occurrence: askOcc, allNotices: false),
            platform: platform
        ) == .error("This request has changed or already cleared."))
        #expect(await ControlRequestCore.handleRequest(
            .dismissAttention(target: "/repo", remote: nil, paneID: platform.paneSession, occurrence: askOcc, allNotices: false),
            platform: platform
        ) == .ok)
        #expect(platform.state.repos[0].worktrees[0].unseenAgentStop == nil)

        // `--local-only` rejects remote `graftty-mac://` targets in both `listAttention` and `listWorktrees`.
        #expect(await ControlRequestCore.handleRequest(
            .listAttention(worktree: "graftty-mac://studio/repo", project: nil, remote: nil, localOnly: true),
            platform: platform
        ) == .error("--local-only cannot be combined with a remote target."))
        #expect(await ControlRequestCore.handleRequest(
            .listWorktrees(project: "graftty-mac://studio/repo", remote: nil, localOnly: true, includeGit: false),
            platform: platform
        ) == .error("--local-only cannot be combined with a remote target."))

        // Pane-scoped `paneAttention` notifications appear in `attention list` with their paneSessionName
        // and occurrence so `graftty attention dismiss --pane` can target and clear them cleanly.
        let paneNotifyTime = Date(timeIntervalSinceReferenceDate: 200)
        platform.state.repos[0].worktrees[0].paneAttention[slot] = Attention(
            text: "Build finished in pane 1",
            timestamp: paneNotifyTime,
            source: .userNotify
        )
        guard case .attentionList(let paneItems)? = await ControlRequestCore.handleRequest(
            .listAttention(worktree: "/repo", project: nil, remote: nil, localOnly: true),
            platform: platform
        ) else { Issue.record("expected pane attention list"); return }
        #expect(paneItems.count == 1)
        #expect(paneItems[0].kind == .userNotify)
        #expect(paneItems[0].paneID == platform.paneSession)
        #expect(paneItems[0].text == "Build finished in pane 1")
        #expect(await ControlRequestCore.handleRequest(
            .dismissAttention(target: "/repo", remote: nil, paneID: paneItems[0].paneID,
                              occurrence: paneItems[0].occurrenceID, allNotices: false),
            platform: platform
        ) == .ok)
        #expect(platform.state.repos[0].worktrees[0].paneAttention[slot] == nil)
    }

    @Test("WorktreeGitStatus caps changed files at 200, ignores branch headers, and parses staged, unstaged, untracked, and renames")
    func gitStatusPorcelainParserCapsAt200() {
        var entries: [String] = [
            "## main...origin/main",
            "M  staged.swift",
            " M unstaged.swift",
            "MM both.swift",
            "R  new-name.swift\0old-name.swift",
        ]
        for i in 0..<205 {
            entries.append("?? file-\(i).txt")
        }
        let raw = entries.joined(separator: "\0") + "\0"
        let status = WorktreeGitStatus.parsePorcelainZ(raw, aheadOfDefault: 3, behindDefault: 1)
        #expect(status.isDirty)
        #expect(status.stagedCount == 3)
        #expect(status.unstagedCount == 2)
        #expect(status.untrackedCount == 205)
        #expect(status.aheadOfDefault == 3)
        #expect(status.behindDefault == 1)
        #expect(status.changedFiles.count == WorktreeGitStatus.maxChangedFiles)
        #expect(status.changedFilesTruncated)
        #expect(status.changedFiles.prefix(4) == ["staged.swift", "unstaged.swift", "both.swift", "new-name.swift"])
        #expect(!status.changedFiles.contains("old-name.swift"))
    }
}
