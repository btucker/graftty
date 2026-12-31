import Foundation
import Testing
@testable import GrafttyKit
import GrafttyProtocol

@MainActor
@Suite("Lifecycle event routing integration")
struct LifecycleEventRoutingTests {
    @MainActor
    private final class StubPlatform: ControlPlatform, CLIWorktreeCreationPlatform, CLIWorktreeRemovalPlatform {
        let root: URL
        var state: AppState
        let teamInbox: TeamInbox
        let teamEventDispatcher: TeamEventDispatcher
        let teamPresence: TeamPresenceStorage
        let attentionRecaps = AttentionRecapCoordinator()
        var remoteTeamRouting: (any ControlRemoteTeamRouting)? = nil
        var cloudTeamRouting: (any ControlCloudTeamRouting)? = nil
        var instructionsDirectory: URL { root }
        var drawingThemeContext: String? = nil
        var hostStart = ProcessIdentityReader.currentProcessStart
        var controlCapabilities: Set<ControlCapability> = [.worktreeBase, .managedAgents, .paneAgent]
        var worktreeCreations = CLIWorktreeCreationStore()
        let worktreeRemovals = CLIWorktreeRemovalStore()
        var worktreeCreation: any CLIWorktreeCreationPlatform { self }
        var worktreeRemoval: any CLIWorktreeRemovalPlatform { self }
        var agentPromptDirectory: URL { root }
        var defaultAgentProvider: TeamHookRuntime? = .codex
        var saveStateNowError: (any Error)?
        let preferences: TeamEventRoutingPreferences
        let dispatchMainThreadChecks = ThreadCheckRecorder()

        final class ThreadCheckRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var mainThreadFlags: [Bool] = []
            func record(_ isMain: Bool) { lock.withLock { mainThreadFlags.append(isMain) } }
            var values: [Bool] { lock.withLock { mainThreadFlags } }
        }

        init(preferences: TeamEventRoutingPreferences = TeamEventRoutingPreferences()) throws {
            self.preferences = preferences
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("lifecycle-routing-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            teamInbox = TeamInbox(rootDirectory: root.appendingPathComponent("inbox"))
            teamPresence = TeamPresenceStorage(rootDirectory: root.appendingPathComponent("teams"))
            let recorder = dispatchMainThreadChecks
            teamEventDispatcher = TeamEventDispatcher(
                inbox: teamInbox,
                preferencesProvider: {
                    recorder.record(Thread.isMainThread)
                    return preferences
                },
                templateProvider: { "" }
            )
            var main = WorktreeEntry(path: "/repo", branch: "main", state: .running)
            let mainSlot = PaneSlotID()
            main.splitTree = SplitTree(root: .leaf(mainSlot))
            main.paneSessions = [mainSlot: PaneSessionID()]

            var alice = WorktreeEntry(path: "/repo/.worktrees/alice", branch: "alice", state: .running)
            let aliceSlot = PaneSlotID()
            alice.splitTree = SplitTree(root: .leaf(aliceSlot))
            alice.paneSessions = [aliceSlot: PaneSessionID()]

            state = AppState(repos: [
                RepoEntry(path: "/repo", displayName: "repo", worktrees: [main, alice]),
            ])
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func stateDidChange() throws {}
        func saveStateNow() throws {
            if let saveStateNowError { throw saveStateNowError }
        }
        func drainAttentionHandoff() async -> Bool { true }
        func providerActivity(path: String, paneSessionName: String?, sessionID: String?,
                              activity: ProviderSleepActivity, runtime: TeamHookRuntime) {}
        func recordHookLiveness(runtime: TeamHookRuntime, event: TeamHookEvent, sessionID: String?,
                                paneSessionName: String, attentionReason: AgentHookAttentionReason?,
                                subagentsRunning: Bool) {}
        func instructionsDefaultBranch(repoPath: String, hint: String?) -> String? { hint }
        func paneTitle(for slot: PaneSlotID, in worktree: WorktreeEntry) -> String? { "shell" }
        func postAgentNotification(_ content: AgentStopNotificationContent, worktreePath: String) {}
        func hookDeliveryPolicy(presence: [TeamPresenceRecord]) -> TeamHookDeliveryPolicy { TeamHookDeliveryPolicy() }
        func finishWorktreeCreation(_ plan: CLIWorktreeCreationPlan) async -> String? { nil }
        func wakeWorktree(_ path: String) -> Bool { true }
        func removeWorktree(
            _ path: String,
            force: Bool,
            endProcesses: [DetachedProcess],
            beforeGitRemove: (@MainActor () async -> WorktreeRemovalError?)?
        ) async -> Result<WorktreeRemovalOutcome, WorktreeRemovalError> {
            if let rejection = await beforeGitRemove?() {
                return .failure(rejection)
            }
            return .success(WorktreeRemovalOutcome(dismissed: false))
        }
        func handlePlatformRequest(_ message: NotificationMessage) async -> ResponseMessage? { .ok }
        func agentSessionNames() async throws -> Set<String> { [] }
        func agentSessionIsAlive(worktree: String, slot: PaneSlotID) async throws -> Bool { true }
        func closeAgentSession(worktree: String, slot: PaneSlotID, terminating: ManagedAgent?) async throws {}
        func appendAgentCompletion(repo: RepoEntry, parent: TeamInboxEndpoint, completionID: UUID, body: String) async throws {
            try teamInbox.appendAgentCompletion(
                teamID: repo.path,
                teamName: repo.displayName,
                to: parent,
                completionID: completionID,
                body: body
            )
        }
    }

    @Test("UserPromptSubmit delivers and acknowledges quiet rows while preserving earlier unconsumed wake rows in pendingBeforeWatermarkIDs.")
    func userPromptSubmitDeliversQuietRowsWithoutDroppingEarlierWakeRows() async throws {
        let platform = try StubPlatform()
        let recipient = TeamInboxEndpoint(member: "main", worktree: "/repo", runtime: nil)
        let wake = try platform.teamInbox.appendMessage(
            teamID: "/repo",
            teamName: "repo",
            repoPath: "/repo",
            from: TeamInboxEndpoint(member: "alice", worktree: "/repo/.worktrees/alice", runtime: nil),
            to: recipient,
            priority: .normal,
            body: "unconsumed wake row"
        )
        let quiet = try platform.teamInbox.appendMessage(
            teamID: "/repo",
            teamName: "repo",
            repoPath: "/repo",
            from: .system(repoPath: "/repo"),
            to: recipient,
            priority: .normal,
            kind: TeamChannelEvents.WireType.worktreeBlockerChanged,
            body: "Worktree alice blocker blocked: Waiting on review",
            deliveryMode: .quiet
        )

        let first = await ControlRequestCore.handleRequest(
            .teamHook(
                callerWorktree: "/repo",
                callerAgentID: nil,
                runtime: .claude,
                event: .userPromptSubmit,
                sessionID: "session-1",
                paneSessionName: nil
            ),
            platform: platform
        )
        guard case .teamHookOutput(let json) = first else {
            Issue.record("Expected teamHookOutput, got \(first)")
            return
        }
        #expect(json.contains("Worktree alice blocker blocked: Waiting on review"))
        #expect(!json.contains("unconsumed wake row"))

        let watermark = try #require(try platform.teamInbox.worktreeWatermark(teamID: "/repo", worktree: "/repo"))
        #expect(watermark.lastDeliveredToAnySessionID == quiet.id)
        #expect(watermark.pendingBeforeWatermarkIDs == [wake.id])

        // A second UserPromptSubmit does not redeliver the acknowledged quiet row.
        let second = await ControlRequestCore.handleRequest(
            .teamHook(
                callerWorktree: "/repo",
                callerAgentID: nil,
                runtime: .claude,
                event: .userPromptSubmit,
                sessionID: "session-1",
                paneSessionName: nil
            ),
            platform: platform
        )
        guard case .teamHookOutput(let secondJSON) = second else {
            Issue.record("Expected teamHookOutput, got \(second)")
            return
        }
        #expect(!secondJSON.contains("Worktree alice blocker blocked"))
    }

    @Test("worktreeQueue transitions dispatch worktree_blocker_changed for blocked, check_failed, and unblocked.")
    func worktreeQueueDispatchesBlockerTransitions() async throws {
        var prefs = TeamEventRoutingPreferences()
        prefs.worktreeBlockerChanged = [.root]
        let platform = try StubPlatform(preferences: prefs)

        // Block
        let blockResp = await ControlRequestCore.handleRequest(
            .worktreeQueue(
                path: "/repo/.worktrees/alice",
                action: .block(reason: "Waiting on vendor", interval: nil, checked: nil),
                agentID: nil
            ),
            platform: platform
        )
        guard case .worktreeQueue(let blockedQueue) = blockResp,
              let blocker = blockedQueue?.blocker else {
            Issue.record("Expected blocked queue, got \(blockResp)")
            return
        }

        // Passing check does not emit a blocker-changed event.
        _ = await ControlRequestCore.handleRequest(
            .worktreeQueue(
                path: "/repo/.worktrees/alice",
                action: .checked(id: blocker.id, result: "Still pending", failed: false),
                agentID: nil
            ),
            platform: platform
        )

        // Failed check emits check_failed.
        _ = await ControlRequestCore.handleRequest(
            .worktreeQueue(
                path: "/repo/.worktrees/alice",
                action: .checked(id: blocker.id, result: "Auth expired", failed: true),
                agentID: nil
            ),
            platform: platform
        )

        // Unblock emits unblocked.
        _ = await ControlRequestCore.handleRequest(
            .worktreeQueue(
                path: "/repo/.worktrees/alice",
                action: .unblock(id: blocker.id, reason: "Vendor replied"),
                agentID: nil
            ),
            platform: platform
        )

        let messages = try platform.teamInbox.messages(teamID: "/repo")
            .filter { $0.kind == TeamChannelEvents.WireType.worktreeBlockerChanged }
        #expect(messages.count == 3)
        #expect(messages.allSatisfy { $0.to.worktree == "/repo" && $0.isQuiet })
        #expect(messages[0].body.contains("blocked"))
        #expect(messages[1].body.contains("check_failed"))
        #expect(messages[2].body.contains("unblocked"))
        #expect(platform.dispatchMainThreadChecks.values == [false, false, false])
    }

    @Test("AgentControl.save dispatches agent_lifecycle off the main actor only after saveStateNow succeeds.")
    func agentControlSaveDispatchesLifecycleAfterPersistence() async throws {
        var prefs = TeamEventRoutingPreferences()
        prefs.agentLifecycle = [.root]
        let platform = try StubPlatform(preferences: prefs)

        let aliceIndex = try #require(platform.state.indices(forWorktreePath: "/repo/.worktrees/alice"))
        let slot = try #require(platform.state.repos[aliceIndex.repo].worktrees[aliceIndex.worktree].paneSessions.keys.first)
        let session = try #require(platform.state.repos[aliceIndex.repo].worktrees[aliceIndex.worktree].paneSessions[slot])
        var agent = ManagedAgent(name: "Worker", provider: .claude, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: false)
        agent.paneSlotID = slot
        agent.paneSessionID = session
        platform.state.repos[aliceIndex.repo].worktrees[aliceIndex.worktree].agents.append(agent)

        // Failed persistence must not emit an event.
        platform.saveStateNowError = NSError(domain: "Test", code: 1)
        _ = try? AgentControl.sessionEnded(
            path: "/repo/.worktrees/alice",
            slot: slot,
            reason: "rolled back",
            platform: platform
        )
        await OffMainIO.drain()
        #expect(try platform.teamInbox.messages(teamID: "/repo").isEmpty)
        #expect(platform.dispatchMainThreadChecks.values.isEmpty)

        // Succeeding persistence emits exited off the main actor.
        platform.saveStateNowError = nil
        try AgentControl.sessionEnded(
            path: "/repo/.worktrees/alice",
            slot: slot,
            reason: "Process exited unexpectedly",
            platform: platform
        )
        await OffMainIO.drain()
        let events = try platform.teamInbox.messages(teamID: "/repo")
            .filter { $0.kind == TeamChannelEvents.WireType.agentLifecycle }
        #expect(events.count == 1)
        #expect(events[0].to.worktree == "/repo")
        #expect(events[0].isQuiet)
        #expect(events[0].body.contains("Worker"))
        #expect(events[0].body.contains("exited"))
        #expect(platform.dispatchMainThreadChecks.values == [false])
    }

    @Test("Simultaneous UserPromptSubmit hook and Claude peer delivery on [wake, quiet] neither drops nor duplicates rows.", .timeLimit(.minutes(1)))
    func userPromptSubmitRaceWithClaudeDeliveryNeitherDropsNorDuplicates() async throws {
        let platform = try StubPlatform()
        let recipient = TeamInboxEndpoint(member: "main", worktree: "/repo", runtime: nil)
        let wake = try platform.teamInbox.appendMessage(
            teamID: "/repo",
            teamName: "repo",
            repoPath: "/repo",
            from: TeamInboxEndpoint(member: "alice", worktree: "/repo/.worktrees/alice", runtime: nil),
            to: recipient,
            priority: .normal,
            body: "peer wake payload"
        )
        let quiet = try platform.teamInbox.appendMessage(
            teamID: "/repo",
            teamName: "repo",
            repoPath: "/repo",
            from: .system(repoPath: "/repo"),
            to: recipient,
            priority: .normal,
            kind: TeamChannelEvents.WireType.worktreeBlockerChanged,
            body: "quiet blocker update",
            deliveryMode: .quiet
        )

        let agentID = TeamAgentIdentity(runtime: .claude, nativeSessionID: "session-1").rawValue
        let presence = TeamPresenceRecord(
            teamID: "/repo",
            worktree: "/repo",
            runtime: .claude,
            paneSessionName: "graftty-main",
            pid: 101,
            processStartTimeMicroseconds: 1_001,
            registeredAt: Date(timeIntervalSince1970: 10),
            runtimeSessionID: "session-1",
            agentID: agentID,
            transport: .claude(socketPath: "/tmp/cc.sock", protocolVersion: 1)
        )
        try platform.teamPresence.write(presence)

        let client = BlockingClaudeClient()
        let claudeService = ClaudePeerDeliveryService(
            inbox: platform.teamInbox,
            presenceRecords: { [presence] },
            agentReachability: { _ in true },
            client: client,
            eventLog: nil,
            systemEventCoalesceDelay: .zero
        )

        // Start native delivery; it holds frame 1 (wake) open while in flight.
        async let nativeDelivery: Void = claudeService.onMessageArrival(team: "/repo", worktree: "/repo")
        await client.waitForFirstSend()

        // UserPromptSubmit fires while native delivery is mid-flight.
        let hookResponse = await ControlRequestCore.handleRequest(
            .teamHook(
                callerWorktree: "/repo",
                callerAgentID: agentID,
                runtime: .claude,
                event: .userPromptSubmit,
                sessionID: "session-1",
                paneSessionName: "graftty-main"
            ),
            platform: platform
        )
        await client.releaseFirstSend()
        await nativeDelivery

        let hookBody: String
        if case .teamHookOutput(let json) = hookResponse { hookBody = json } else { hookBody = "" }
        let sentBodies = await client.bodies
        let wakeDeliveries = sentBodies.filter { $0.contains("peer wake payload") }.count
        let quietDeliveries = sentBodies.filter { $0.contains("quiet blocker update") }.count
            + (hookBody.contains("quiet blocker update") ? 1 : 0)

        #expect(wakeDeliveries == 1)
        #expect(quietDeliveries == 1)
        #expect(try platform.teamInbox.worktreePendingMessages(teamID: "/repo", recipientWorktree: "/repo").isEmpty)
        let watermark = try platform.teamInbox.worktreeWatermark(teamID: "/repo", worktree: "/repo")
        #expect(watermark?.lastDeliveredToAnySessionID == quiet.id || watermark?.lastDeliveredToAnySessionID == wake.id)
    }

    private actor BlockingClaudeClient: ClaudePeerClienting {
        private(set) var bodies: [String] = []
        private var firstStarted = false
        private var startWaiter: CheckedContinuation<Void, Never>?
        private var releaseWaiter: CheckedContinuation<Void, Never>?
        private var released = false

        func send(body: String, socketPath: String, replySocketPath: String?, senderName: String?) async throws -> UUID {
            bodies.append(body)
            if bodies.count == 1 {
                firstStarted = true
                startWaiter?.resume()
                startWaiter = nil
                if !released {
                    await withCheckedContinuation { releaseWaiter = $0 }
                }
            }
            return UUID()
        }

        func waitForFirstSend() async {
            guard !firstStarted else { return }
            await withCheckedContinuation { startWaiter = $0 }
        }

        func releaseFirstSend() {
            released = true
            releaseWaiter?.resume()
            releaseWaiter = nil
        }
    }
}
