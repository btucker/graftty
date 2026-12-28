import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@Suite("@spec AGENT-6.317: When a live Antigravity conversation pauses on a waiting step with a requested permission or user interaction, the application shall raise Needs Attention for that pane and flip its liveness out of busy, and shall clear that attention and restore liveness when the waiting step settles or the conversation leaves the waiting state.")
struct AntigravityAttentionMonitorTests {
    private static func fixtureLines(_ name: String) throws -> [Data] {
        guard let url = Bundle.module.url(
            forResource: name, withExtension: nil, subdirectory: "ChatFixtures/antigravity"
        ) else {
            Issue.record("Missing fixture \(name)")
            return []
        }
        let raw = try String(contentsOf: url, encoding: .utf8)
        return raw.split(separator: "\n").map { Data($0.utf8) }
    }

    private static func frame(
        trajectoryID: String = "traj-1",
        status: String? = "CASCADE_RUN_STATUS_RUNNING",
        steps: [(Int, [String: Any])] = []
    ) throws -> Data {
        var update: [String: Any] = ["trajectoryId": trajectoryID]
        if let status { update["status"] = status }
        if !steps.isEmpty {
            update["mainTrajectoryUpdate"] = [
                "stepsUpdate": [
                    "indices": steps.map(\.0),
                    "steps": steps.map(\.1),
                ] as [String: Any],
            ]
        }
        return try JSONSerialization.data(withJSONObject: ["update": update])
    }

    @Test func streamVerifiesServerAfterTemporaryClientGoesOutOfScope() async {
        #if os(Linux)
        guard AntigravityAgentClient.permitsDirectLoopback(environment: ProcessInfo.processInfo.environment) else { return }
        #endif
        // As in the monitor's factory, only the stream escapes. An invalid PID
        // must reach ownership verification without connecting to a real server.
        let stream = AntigravityHTTPRPC(port: 9123, token: "test", pid: -1, processStart: 0)
            .stream("StreamAgentStateUpdates", Data("{}".utf8))
        await #expect(throws: AgentChatHostError.missingCredential) {
            for try await _ in stream {}
        }
    }

    @Test func replaysRecordedPermissionFixture() throws {
        var state = AntigravityAttentionState()
        var transitions: [(Int, AntigravityAttentionTransition)] = []
        for (offset, line) in try Self.fixtureLines("stream-permission.jsonl").enumerated() {
            if let transition = state.apply(line) {
                transitions.append((offset + 1, transition))
            }
        }
        #expect(transitions.count == 2)
        #expect(transitions.first?.0 == 22)
        #expect(transitions.first?.1 == .needsAttention(.permission, action: "run curl -s -o page.html https://example.com"))
        #expect(transitions.last?.0 == 23)
        #expect(transitions.last?.1 == .cleared(isRunning: true))
    }

    @Test func recordedNormalTurnEmitsNoAttention() throws {
        var state = AntigravityAttentionState()
        let transitions = try Self.fixtureLines("stream-turn.jsonl").compactMap { state.apply($0) }
        #expect(transitions.isEmpty)
    }

    @Test func classifiesInteractionKindsAndIgnoresEmptyOrNonWaitingSteps() throws {
        let cases: [([String: Any], AgentHookAttentionReason?)] = [
            (["status": "CORTEX_STEP_STATUS_WAITING", "requestedInteraction": ["permission": ["actionDescription": "Run"]]], .permission),
            (["status": "CORTEX_STEP_STATUS_WAITING", "requestedInteraction": ["runCommand": ["commandLine": "make"]]], .permission),
            (["status": "CORTEX_STEP_STATUS_WAITING", "requestedInteraction": ["filePermission": ["path": "/repo/a.swift"]]], .permission),
            (["status": "CORTEX_STEP_STATUS_WAITING", "requestedInteraction": ["askQuestion": ["questions": []]]], .question),
            (["status": "CORTEX_STEP_STATUS_WAITING", "requestedInteraction": ["mcpPermission": ["tool": "fetch"]]], .permission),
            (["status": "CORTEX_STEP_STATUS_WAITING", "requestedInteraction": [:]], nil),
            (["status": "CORTEX_STEP_STATUS_WAITING"], nil),
            (["status": "CORTEX_STEP_STATUS_RUNNING", "requestedInteraction": ["permission": ["actionDescription": "Run"]]], nil),
        ]
        for (step, expected) in cases {
            #expect(AntigravityChatDecoder.waitingAttentionReason(step: step) == expected)
        }
    }

    @Test func deduplicatesSameWaitingStepHandlesOverlapAndClearsOnCancelOrNewTurn() throws {
        var state = AntigravityAttentionState()
        let waiting12: [String: Any] = [
            "status": "CORTEX_STEP_STATUS_WAITING",
            "requestedInteraction": ["permission": ["actionDescription": "Run curl"]],
        ]
        let waiting13: [String: Any] = [
            "status": "CORTEX_STEP_STATUS_WAITING",
            "requestedInteraction": ["filePermission": ["path": "/tmp/out"]],
        ]
        let running: [String: Any] = ["status": "CORTEX_STEP_STATUS_RUNNING"]

        // Initial snapshot already waiting raises attention immediately.
        #expect(state.apply(try Self.frame(steps: [(12, waiting12)])) == .needsAttention(.permission))
        // Repeated updates while the same step stays waiting must not re-alert.
        #expect(state.apply(try Self.frame(steps: [(12, waiting12)])) == nil)
        #expect(state.apply(try Self.frame()) == nil)

        // Second overlapping waiting step keeps attention active until both settle.
        #expect(state.apply(try Self.frame(steps: [(13, waiting13)])) == .needsAttention(.permission, action: "access out"))
        #expect(state.apply(try Self.frame(steps: [(12, running)])) == nil)
        #expect(state.apply(try Self.frame(steps: [(13, running)])) == .cleared(isRunning: true))

        // A later permission prompt in the same turn raises attention again, and idle clears it.
        #expect(state.apply(try Self.frame(steps: [(15, waiting12)])) == .needsAttention(.permission))
        #expect(state.apply(try Self.frame(status: "CASCADE_RUN_STATUS_IDLE")) == .cleared(isRunning: false))
        #expect(state.apply(try Self.frame(status: "CASCADE_RUN_STATUS_IDLE")) == nil)

        // Answering the named prompt names the one that still waits.
        #expect(state.apply(try Self.frame(steps: [(16, waiting12)])) == .needsAttention(.permission))
        #expect(state.apply(try Self.frame(steps: [(17, waiting13)])) == .needsAttention(.permission, action: "access out"))
        #expect(state.apply(try Self.frame(steps: [(17, running)])) == .needsAttention(.permission))
        #expect(state.apply(try Self.frame()) == nil)
        #expect(state.apply(try Self.frame(steps: [(16, running)])) == .cleared(isRunning: true))
    }

    @Test(arguments: [AgentHookAttentionReason.permission, .question])
    @MainActor func monitorRaisesAndClearsAttentionAndLivenessOnPlatform(reason: AgentHookAttentionReason) async throws {
        let worktreePath = "/repo/wt"
        let conversationID = UUID().uuidString
        let paneSessionID = PaneSessionID()
        let slot = PaneSlotID()
        let paneSessionName = ZmxLauncher.sessionName(for: paneSessionID)
        var worktree = WorktreeEntry(path: worktreePath, branch: "feature")
        worktree.state = .running
        worktree.splitTree = SplitTree(root: .leaf(slot))
        worktree.paneSessions[slot] = paneSessionID
        var managed = ManagedAgent(name: "Antigravity", provider: .antigravity, parent: nil, status: .running)
        managed.paneSlotID = slot
        managed.paneSessionID = paneSessionID
        managed.providerSessionID = conversationID
        managed.nativeAgentID = TeamAgentIdentity(runtime: .antigravity, nativeSessionID: conversationID).rawValue
        managed.observeWaiting(false)
        worktree.agents = [managed]

        let platform = FakeControlPlatform(state: AppState(repos: [RepoEntry(path: "/repo", displayName: "repo", worktrees: [worktree])]))
        // Simulate active turn liveness from PreInvocation hook.
        platform.recordHookLiveness(
            runtime: .antigravity, event: .userPromptSubmit, sessionID: conversationID,
            paneSessionName: paneSessionName, attentionReason: nil, subagentsRunning: false
        )
        #expect(platform.liveness.livenessBySession[paneSessionName] == .busy)

        let streamHolder = StreamBox()
        let received = EventRecorder()
        let monitor = AntigravityAttentionMonitor(
            readToken: { path in path.hasSuffix("/4242.token") ? "secret-token" : nil },
            ownsLoopbackPort: { port, pid, start in port == 9123 && pid == 4242 && start == 1000 },
            streamFactory: { endpoint, token in
                #expect(endpoint.conversationID == conversationID)
                #expect(token == "secret-token")
                return streamHolder.makeStream()
            },
            onEvent: { event in
                await MainActor.run {
                    ControlRequestCore.applyAntigravityAttentionEvent(event, platform: platform)
                    received.append(event)
                }
            }
        )
        defer { Task { await monitor.stopAll() } }

        let validRecord = TeamPresenceRecord(
            teamID: "/repo", worktree: worktreePath, runtime: .antigravity,
            paneSessionName: paneSessionName, pid: 4242, processStartTimeMicroseconds: 1000,
            registeredAt: Date(), runtimeSessionID: conversationID,
            transport: .antigravity(port: 9123, conversationID: conversationID, tokenPath: "/tmp/4242.token")
        )
        // Subagents and unverified endpoints must be ignored.
        let subagent = TeamPresenceRecord(
            teamID: "/repo", worktree: worktreePath, runtime: .antigravity,
            paneSessionName: paneSessionName, pid: 4242, processStartTimeMicroseconds: 1000,
            registeredAt: Date(), runtimeSessionID: UUID().uuidString,
            transport: .antigravity(port: 9123, conversationID: UUID().uuidString, tokenPath: "/tmp/4242.token"),
            isSubagent: true
        )
        let unverified = TeamPresenceRecord(
            teamID: "/repo", worktree: worktreePath, runtime: .antigravity,
            paneSessionName: paneSessionName, pid: 9999, processStartTimeMicroseconds: 2000,
            registeredAt: Date(), runtimeSessionID: UUID().uuidString,
            transport: .antigravity(port: 9999, conversationID: UUID().uuidString, tokenPath: "/tmp/9999.token")
        )
        await monitor.reconcile(records: [subagent, unverified, validRecord])
        try await streamHolder.waitUntilOpen()

        let interaction: [String: Any] = reason == .question
            ? ["askQuestion": ["questions": [["question": "Where?"]]]]
            : ["permission": ["actionDescription": "Run command"]]
        streamHolder.yield(try Self.frame(steps: [(12, [
            "status": "CORTEX_STEP_STATUS_WAITING",
            "requestedInteraction": interaction,
        ])]))
        try await received.wait(count: 1)

        #expect(platform.liveness.livenessBySession[paneSessionName] == .idle)
        let expectedText = reason == .question ? "Antigravity has a question" : "Antigravity needs permission"
        let attention = platform.state.worktree(forPath: worktreePath)?.paneAttention[slot]
        #expect(attention?.source == .agentStop)
        #expect(attention?.text == expectedText)
        #expect(attention?.providerSessionKey == "antigravity:session:\(conversationID)")
        #expect(platform.state.worktree(forPath: worktreePath)?.agents.first?.status == .waiting)
        #expect(platform.notifications.count == 1)
        #expect(platform.notifications.first?.title == expectedText)

        // Verify the WorktreePanes projection shared by Mac and GrafttyMobile exposes needs-input attention.
        let repo = try #require(platform.state.repos.first)
        let wt = try #require(repo.worktrees.first)
        let projected = WorktreePanes(entry: wt, repo: repo, inputs: WorktreeRowInputs(
            origin: nil, projectID: repo.path, displayName: wt.displayBranch,
            liveness: platform.liveness.livenessBySession, offersChat: true
        ))
        let leaf = projected.layout?.leaves.first { $0.sessionName == paneSessionName }
        #expect(leaf?.isBusy == false)
        #expect(leaf?.attentionSource == .agentStop)
        #expect(leaf?.attentionText == expectedText)
        #expect(projected.agents?.first?.status == "waiting")
        #expect(projected.chatAgent(session: paneSessionName)?.chatConversationID == conversationID)

        // Answering the prompt resumes the agent.
        streamHolder.yield(try Self.frame(steps: [(12, ["status": "CORTEX_STEP_STATUS_RUNNING"])]))
        try await received.wait(count: 2)

        #expect(platform.liveness.livenessBySession[paneSessionName] == .busy)
        #expect(platform.state.worktree(forPath: worktreePath)?.paneAttention[slot] == nil)
        #expect(platform.state.worktree(forPath: worktreePath)?.agents.first?.status == .running)

        // A permission prompt appears, then the presence record disappears (conversation switched/closed).
        streamHolder.yield(try Self.frame(steps: [(14, [
            "status": "CORTEX_STEP_STATUS_WAITING",
            "requestedInteraction": ["runCommand": ["commandLine": "git push"]],
        ])]))
        try await received.wait(count: 3)
        #expect(platform.state.worktree(forPath: worktreePath)?.paneAttention[slot]?.text == "Antigravity wants to run git push")

        await monitor.reconcile(records: [])
        try await received.wait(count: 4)
        #expect(platform.state.worktree(forPath: worktreePath)?.paneAttention[slot] == nil)
        #expect(platform.liveness.livenessBySession[paneSessionName] == .idle)
        #expect(platform.state.worktree(forPath: worktreePath)?.agents.first?.status == .running)
    }

    @Test @MainActor func clearsAttentionWhenSettledDuringReconnectOrRemovedWhileDisconnected() async throws {
        let conversationID = UUID().uuidString
        let record = TeamPresenceRecord(
            teamID: "/repo", worktree: "/repo/wt", runtime: .antigravity,
            paneSessionName: "pane-1", pid: 4242, processStartTimeMicroseconds: 1000,
            registeredAt: Date(), runtimeSessionID: conversationID,
            transport: .antigravity(port: 9123, conversationID: conversationID, tokenPath: "/tmp/4242.token")
        )
        let clock = MutableClock()
        let streamHolder = StreamBox()
        let received = EventRecorder()
        let monitor = AntigravityAttentionMonitor(
            readToken: { _ in "secret-token" },
            ownsLoopbackPort: { _, _, _ in true },
            streamFactory: { _, _ in streamHolder.makeStream() },
            now: { clock.current },
            onEvent: { event in
                await MainActor.run { received.append(event) }
            }
        )
        defer { Task { await monitor.stopAll() } }

        await monitor.reconcile(records: [record])
        try await streamHolder.waitUntilOpen(count: 1)

        // Waiting permission raises attention, then stream drops transiently.
        streamHolder.yield(try Self.frame(steps: [(12, [
            "status": "CORTEX_STEP_STATUS_WAITING",
            "requestedInteraction": ["permission": ["actionDescription": "Run"]],
        ])]))
        try await received.wait(count: 1)
        #expect(await MainActor.run { received.events.last?.transition } == .needsAttention(.permission))

        streamHolder.finish()
        try await Task.sleep(for: .milliseconds(30))
        // Transient disconnect does not prematurely clear attention.
        #expect(await MainActor.run { received.events.count } == 1)

        // Advance clock past reconnect cooldown; reconnect sees step already settled.
        clock.advance(by: .seconds(5))
        await monitor.reconcile(records: [record])
        try await streamHolder.waitUntilOpen(count: 2)
        streamHolder.yield(try Self.frame(steps: [(12, ["status": "CORTEX_STEP_STATUS_DONE"])]))
        try await received.wait(count: 2)
        #expect(await MainActor.run { received.events.last?.transition } == .cleared(isRunning: true))

        // Wait again, disconnect, then remove record before reconnect -> clears attention.
        streamHolder.yield(try Self.frame(steps: [(14, [
            "status": "CORTEX_STEP_STATUS_WAITING",
            "requestedInteraction": ["permission": ["actionDescription": "Run again"]],
        ])]))
        try await received.wait(count: 3)
        streamHolder.finish()
        try await Task.sleep(for: .milliseconds(30))
        await monitor.reconcile(records: [])
        try await received.wait(count: 4)
        #expect(await MainActor.run { received.events.last?.transition } == .cleared(isRunning: false))
    }
}

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    var current: ContinuousClock.Instant { lock.withLock { instant } }
    func advance(by duration: Duration) { lock.withLock { instant = instant.advanced(by: duration) } }
}

private final class StreamBox: @unchecked Sendable {
    private let lock = NSLock()
    private var openCount = 0
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?

    func makeStream() -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            lock.withLock {
                self.openCount += 1
                self.continuation = continuation
            }
        }
    }

    func waitUntilOpen(count: Int = 1) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while lock.withLock({ openCount < count }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(lock.withLock { openCount } >= count)
    }

    func yield(_ data: Data) {
        lock.withLock { continuation }?.yield(data)
    }

    func finish() {
        lock.withLock {
            let current = continuation
            continuation = nil
            return current
        }?.finish()
    }
}

@MainActor
private final class EventRecorder {
    private(set) var events: [AntigravityAttentionEvent] = []

    func append(_ event: AntigravityAttentionEvent) {
        events.append(event)
    }

    func wait(count: Int) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while events.count < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(events.count >= count)
    }
}

@MainActor
private final class FakeControlPlatform: ControlPlatform {
    var state: AppState
    let liveness = ClaudeSessionRegistry()
    var notifications: [AgentStopNotificationContent] = []
    var stateChanges = 0

    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("graftty-agy-attn-\(UUID().uuidString)", isDirectory: true)
    var teamInbox: TeamInbox { TeamInbox(rootDirectory: tempDir.appendingPathComponent("inbox")) }
    var teamPresence: TeamPresenceStorage { TeamPresenceStorage(rootDirectory: tempDir.appendingPathComponent("presence")) }
    var remoteTeamRouting: (any ControlRemoteTeamRouting)? { nil }
    var teamEventDispatcher: TeamEventDispatcher {
        TeamEventDispatcher(inbox: teamInbox, preferencesProvider: { .init() }, templateProvider: { "" })
    }
    var attentionRecaps = AttentionRecapCoordinator()
    var instructionsDirectory: URL { tempDir }
    var controlCapabilities: Set<ControlCapability> { [] }
    var worktreeCreation: any CLIWorktreeCreationPlatform { fatalError("unused") }
    var worktreeRemoval: any CLIWorktreeRemovalPlatform { fatalError("unused") }

    init(state: AppState) { self.state = state }

    func stateDidChange() throws { stateChanges += 1 }
    func drainAttentionHandoff() async -> Bool { true }
    func worktreeCodeChurn(for path: String) -> WorktreeBrief.CodeChurn? { nil }
    func providerActivity(path: String, paneSessionName: String?, sessionID: String?,
                          activity: ProviderSleepActivity, runtime: TeamHookRuntime) {}
    func recordHookLiveness(runtime: TeamHookRuntime, event: TeamHookEvent, sessionID: String?,
                            paneSessionName: String, attentionReason: AgentHookAttentionReason?,
                            subagentsRunning: Bool) {
        liveness.recordHook(runtime: runtime, event: event, sessionID: sessionID,
                            paneSessionName: paneSessionName, attentionReason: attentionReason,
                            subagentsRunning: subagentsRunning)
    }
    func instructionsDefaultBranch(repoPath: String, hint: String?) -> String? { nil }
    func paneTitle(for slot: PaneSlotID, in worktree: WorktreeEntry) -> String? { nil }
    func postAgentNotification(_ content: AgentStopNotificationContent, worktreePath: String) {
        notifications.append(content)
    }
    func hookDeliveryPolicy(presence: [TeamPresenceRecord]) -> TeamHookDeliveryPolicy { .init() }
    func agentSessionNames() async throws -> Set<String> { [] }
    func agentSessionIsAlive(worktree path: String, slot: PaneSlotID) async throws -> Bool { false }
    func recentAgentOutput(session: PaneSessionID) async -> String? { nil }
    func closeAgentSession(worktree path: String, slot: PaneSlotID, terminating: ManagedAgent?) async throws {}
    func handlePlatformRequest(_ message: NotificationMessage) async -> ResponseMessage? { nil }
}
