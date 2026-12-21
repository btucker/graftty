import Foundation
import Testing
@testable import GrafttyKit
import GrafttyProtocol

@Suite("Headless host team delivery and routing preferences")
struct HeadlessTeamDeliveryTests {
    @MainActor
    private final class StubTerminalDriver: HostTerminalDriver {
        func sessions() async throws -> Set<String> { [] }
        func start(_ configuration: ZmxSpawnConfiguration) async throws {}
        func kill(_ session: String) async throws {}
        func send(_ text: String, to session: String) async throws {}
        func show(_ session: String, lines: Int) async throws -> String { "" }
        func detachAll() {}
    }

    @MainActor
    @Test("HeadlessHostRuntime uses injected routing preferences and falls back to persisted state-directory preferences.")
    func headlessHostRuntimeUsesInjectedAndPersistedRoutingPreferences() async throws {
        // 1. Injected preferencesProvider routes worktree_blocker_changed to root.
        let injectedRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("headless-prefs-injected-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: injectedRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: injectedRoot) }

        var mutableInjectedPrefs = TeamEventRoutingPreferences()
        mutableInjectedPrefs.worktreeBlockerChanged = [.root]
        let injectedPrefs = mutableInjectedPrefs
        let aliceEntry = WorktreeEntry(path: "/repo/.worktrees/alice", branch: "alice", state: .running)
        let injectedState = AppState(repos: [
            RepoEntry(path: "/repo", displayName: "repo", worktrees: [
                WorktreeEntry(path: "/repo", branch: "main", state: .running),
                aliceEntry,
            ]),
        ])
        let injectedConfig = HostConfiguration(stateDirectory: injectedRoot, runtimeDirectory: injectedRoot)
        let injectedRuntime = try HeadlessHostRuntime(
            configuration: injectedConfig,
            terminals: StubTerminalDriver(),
            initialState: injectedState,
            teamEventRoutingPreferencesProvider: { injectedPrefs }
        )

        _ = await injectedRuntime.handle(.worktreeQueue(
            path: "/repo/.worktrees/alice",
            action: .block(reason: "Waiting on QA", interval: nil, checked: nil),
            agentID: nil
        ))
        let injectedRows = try injectedRuntime.inbox.messages(teamID: "/repo")
            .filter { $0.kind == TeamChannelEvents.WireType.worktreeBlockerChanged }
        #expect(injectedRows.count == 1)
        #expect(injectedRows[0].to.worktree == "/repo")
        #expect(injectedRows[0].body.contains("Waiting on QA"))

        // 2. Persisted team-event-routing-preferences.json in stateDirectory is loaded automatically.
        let persistedRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("headless-prefs-persisted-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: persistedRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: persistedRoot) }

        var persistedPrefs = TeamEventRoutingPreferences()
        persistedPrefs.worktreeBlockerChanged = [.root]
        let persistedConfig = HostConfiguration(stateDirectory: persistedRoot, runtimeDirectory: persistedRoot)
        try JSONEncoder().encode(persistedPrefs).write(to: persistedConfig.teamEventRoutingPreferencesURL)

        let persistedRuntime = try HeadlessHostRuntime(
            configuration: persistedConfig,
            terminals: StubTerminalDriver(),
            initialState: injectedState
        )
        let blockResp = await persistedRuntime.handle(.worktreeQueue(
            path: "/repo/.worktrees/alice",
            action: .block(reason: "Waiting on review", interval: nil, checked: nil),
            agentID: nil
        ))
        guard case .worktreeQueue(let blockedQueue) = blockResp,
              let blocker = blockedQueue?.blocker else {
            Issue.record("Expected blocked queue, got \(blockResp)")
            return
        }
        let unblockResp = await persistedRuntime.manage(.setWorktreeQueue(
            repositoryID: "/repo",
            worktreeID: "/repo/.worktrees/alice",
            entryID: aliceEntry.id,
            action: .unblock(id: blocker.id, reason: nil)
        ))
        guard case .ok = unblockResp else {
            Issue.record("Expected .ok from setWorktreeQueue unblock, got \(unblockResp)")
            return
        }
        let persistedRows = try persistedRuntime.inbox.messages(teamID: "/repo")
            .filter { $0.kind == TeamChannelEvents.WireType.worktreeBlockerChanged }
        #expect(persistedRows.count == 2)
        #expect(persistedRows.allSatisfy { $0.to.worktree == "/repo" })
        #expect(persistedRows[0].body.contains("Waiting on review"))
        #expect(persistedRows[1].body.contains("unblocked"))
    }

    @Test("HostTeamDeliveryDispatcher decouples per-worktree delivery and coalesce waits without blocking polling or sibling worktrees.", .timeLimit(.minutes(1)))
    func decoupledPerWorktreeDeliveryDoesNotStallPollingOrSiblings() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("headless-delivery-decoupled-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let inbox = TeamInbox(rootDirectory: root)
        let teamID = "/repo"
        let wtSlow = "/repo/.worktrees/slow"
        let wtFast = "/repo/.worktrees/fast"

        let slowAgentID = TeamAgentIdentity(runtime: .claude, nativeSessionID: "slow-session").rawValue
        let fastAgentID = TeamAgentIdentity(runtime: .claude, nativeSessionID: "fast-session").rawValue
        let records = [
            TeamPresenceRecord(
                teamID: teamID,
                worktree: wtSlow,
                runtime: .claude,
                paneSessionName: "graftty-slow",
                pid: 101,
                processStartTimeMicroseconds: 1_001,
                registeredAt: Date(timeIntervalSince1970: 10),
                runtimeSessionID: "slow-session",
                agentID: slowAgentID,
                transport: .claude(socketPath: "/tmp/slow.sock", protocolVersion: 1)
            ),
            TeamPresenceRecord(
                teamID: teamID,
                worktree: wtFast,
                runtime: .claude,
                paneSessionName: "graftty-fast",
                pid: 102,
                processStartTimeMicroseconds: 1_002,
                registeredAt: Date(timeIntervalSince1970: 11),
                runtimeSessionID: "fast-session",
                agentID: fastAgentID,
                transport: .claude(socketPath: "/tmp/fast.sock", protocolVersion: 1)
            ),
        ]

        // wtSlow gets a normal system wake row that enters a 10s coalesce wait;
        // wtFast gets an immediate peer wake row.
        _ = try inbox.appendMessage(
            teamID: teamID,
            teamName: "repo",
            repoPath: teamID,
            from: .system(repoPath: teamID),
            to: TeamInboxEndpoint(member: "slow", worktree: wtSlow, runtime: "claude", agentID: slowAgentID),
            priority: .normal,
            body: "slow-system-wake"
        )
        _ = try inbox.appendMessage(
            teamID: teamID,
            teamName: "repo",
            repoPath: teamID,
            from: TeamInboxEndpoint(member: "main", worktree: teamID, runtime: nil),
            to: TeamInboxEndpoint(member: "fast", worktree: wtFast, runtime: "claude", agentID: fastAgentID),
            priority: .normal,
            body: "fast-peer-wake"
        )

        let client = RecordingClaudeClient()
        let claude = ClaudePeerDeliveryService(
            inbox: inbox,
            presenceRecords: { records },
            agentReachability: { _ in true },
            client: client,
            eventLog: nil,
            systemEventCoalesceDelay: .seconds(10)
        )
        let dispatcher = HostTeamDeliveryDispatcher(deliveries: [claude])
        let targets = [
            HostTeamDeliveryTarget(team: teamID, worktree: wtSlow),
            HostTeamDeliveryTarget(team: teamID, worktree: wtFast),
        ]

        let start = ContinuousClock.now
        await dispatcher.dispatch(targets: targets)
        // Dispatch returns immediately without waiting for wtSlow's 10s coalesce wait.
        #expect(ContinuousClock.now - start < .seconds(2))

        // wtFast delivers immediately while wtSlow is still coalescing.
        await client.waitForSocket("/tmp/fast.sock")
        #expect(ContinuousClock.now - start < .seconds(2))
        let sentSoFar = await client.calls
        #expect(sentSoFar.count == 1)
        #expect(sentSoFar[0].socketPath == "/tmp/fast.sock")

        // Now a peer wake arrives on wtSlow; the next poll tick nudges wtSlow's
        // coalesce waiter so wtSlow finishes promptly without waiting 10s.
        _ = try inbox.appendMessage(
            teamID: teamID,
            teamName: "repo",
            repoPath: teamID,
            from: TeamInboxEndpoint(member: "main", worktree: teamID, runtime: nil),
            to: TeamInboxEndpoint(member: "slow", worktree: wtSlow, runtime: "claude", agentID: slowAgentID),
            priority: .normal,
            body: "slow-peer-override"
        )
        await dispatcher.dispatch(targets: targets)
        await dispatcher.waitForInFlight()
        #expect(ContinuousClock.now - start < .seconds(3))

        let allSent = await client.calls
        let slowCalls = allSent.filter { $0.socketPath == "/tmp/slow.sock" }
        #expect(slowCalls.count == 2)
        #expect(slowCalls.contains { $0.body.contains("slow-system-wake") })
        #expect(slowCalls.contains { $0.body.contains("slow-peer-override") })
        #expect(try inbox.worktreePendingMessages(teamID: teamID, recipientWorktree: wtSlow).isEmpty)
        #expect(try inbox.worktreePendingMessages(teamID: teamID, recipientWorktree: wtFast).isEmpty)
    }

    private actor RecordingClaudeClient: ClaudePeerClienting {
        struct Call: Sendable {
            let socketPath: String
            let body: String
        }

        private(set) var calls: [Call] = []
        private var waiters: [(socket: String, continuation: CheckedContinuation<Void, Never>)] = []

        func send(body: String, socketPath: String, replySocketPath: String?, senderName: String?) async throws -> UUID {
            calls.append(Call(socketPath: socketPath, body: body))
            let matched = waiters.filter { $0.socket == socketPath }
            waiters.removeAll { $0.socket == socketPath }
            matched.forEach { $0.continuation.resume() }
            return UUID()
        }

        func waitForSocket(_ socketPath: String) async {
            if calls.contains(where: { $0.socketPath == socketPath }) { return }
            await withCheckedContinuation { waiters.append((socketPath, $0)) }
        }
    }
}
