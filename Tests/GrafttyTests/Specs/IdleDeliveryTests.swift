import Foundation
import Testing
@testable import Graftty
@testable import GrafttyKit
import GrafttyProtocol

@Suite("GrafttyApp — native inbox delivery wiring")
struct CodexAppServerInboxDeliveryWiringTests {
    @Test("New inbox messages trigger exactly one native delivery attempt per recipient worktree when that attempt leaves the inbox unchanged, regardless of concurrent fan-out order.")
    func newMessagesTriggerDeliveryPerRecipientWorktree() async throws {
        let delivery = RecordingCodexDelivery()
        let state = GrafttyApp.CodexAppServerInboxObserverDeliveryState(lastSeenCount: 1)
        let messages = [
            Self.message(id: "old", worktree: "/repo/.worktrees/alice"),
            Self.message(id: "new-1", worktree: "/repo/.worktrees/alice"),
            Self.message(id: "new-2", worktree: "/repo/.worktrees/bob"),
            Self.message(id: "new-3", worktree: "/repo/.worktrees/alice"),
        ]

        let recipientWorktrees = await state.claimRecipientWorktrees(in: messages)
        await GrafttyApp.drainNativeDeliveryMessages(
            teamID: "/repo",
            recipientWorktrees: recipientWorktrees,
            inbox: try Self.makeInbox(),
            deliveries: [delivery]
        )

        let calls = await delivery.calls
        #expect(calls.count == 2)
        #expect(Set(calls) == Set([
            .init(team: "/repo", worktree: "/repo/.worktrees/alice"),
            .init(team: "/repo", worktree: "/repo/.worktrees/bob"),
        ]))
    }

    @Test("Production observer state treats its initial full inbox snapshot as already seen.")
    func initialObserverSnapshotIsMarkedSeenWithoutDelivery() async {
        let state = GrafttyApp.CodexAppServerInboxObserverDeliveryState(skipInitialSnapshot: true)
        let initialMessages = [
            Self.message(id: "old-1", worktree: "/repo/.worktrees/alice"),
            Self.message(id: "old-2", worktree: "/repo/.worktrees/bob"),
        ]

        let initialWorktrees = await state.claimRecipientWorktrees(in: initialMessages)
        let appendedWorktrees = await state.claimRecipientWorktrees(in: initialMessages + [
            Self.message(id: "new-1", worktree: "/repo/.worktrees/alice"),
        ])

        #expect(initialWorktrees.isEmpty)
        #expect(appendedWorktrees == ["/repo/.worktrees/alice"])
    }

    @Test("Rapid successive observer callbacks do not redeliver already claimed messages while delivery is suspended.")
    func rapidCallbacksClaimMessageRangesBeforeAwaitingDelivery() async throws {
        let delivery = BlockingCodexDelivery(blockFirstCall: true)
        let inbox = try Self.makeInbox()
        let state = GrafttyApp.CodexAppServerInboxObserverDeliveryState()
        let firstMessages = [
            Self.message(id: "new-1", worktree: "/repo/.worktrees/alice"),
        ]
        let secondMessages = [
            Self.message(id: "new-1", worktree: "/repo/.worktrees/alice"),
            Self.message(id: "new-2", worktree: "/repo/.worktrees/bob"),
        ]

        async let first: Void = Self.claimAndDeliver(
            state: state,
            teamID: "/repo",
            messages: firstMessages,
            inbox: inbox,
            delivery: delivery
        )
        let firstStarted = await Self.waitUntil { await delivery.callCount() >= 1 }

        async let second: Void = Self.claimAndDeliver(
            state: state,
            teamID: "/repo",
            messages: secondMessages,
            inbox: inbox,
            delivery: delivery
        )
        let secondStarted = await Self.waitUntil { await delivery.callCount() >= 2 }

        await delivery.unblockAll()
        await first
        await second

        #expect(firstStarted)
        #expect(secondStarted)
        #expect(await delivery.calls == [
            .init(team: "/repo", worktree: "/repo/.worktrees/alice"),
            .init(team: "/repo", worktree: "/repo/.worktrees/bob"),
        ])
    }

    @Test("A slow delivery for one worktree does not block another worktree in the same batch from starting.")
    func batchDeliveryFansOutAcrossRecipientWorktrees() async throws {
        let delivery = BlockingCodexDelivery(blockWorktree: "/repo/.worktrees/alice")

        let inbox = try Self.makeInbox()
        async let batch: Void = GrafttyApp.drainNativeDeliveryMessages(
            teamID: "/repo",
            recipientWorktrees: ["/repo/.worktrees/alice", "/repo/.worktrees/bob"],
            inbox: inbox,
            deliveries: [delivery]
        )

        let bothStarted = await Self.waitUntil { await delivery.callCount() >= 2 }
        await delivery.unblockAll()
        await batch

        #expect(bothStarted)
        #expect(await delivery.callSet() == Set([
            .init(team: "/repo", worktree: "/repo/.worktrees/alice"),
            .init(team: "/repo", worktree: "/repo/.worktrees/bob"),
        ]))
    }

    @MainActor
    @Test("""
    @spec TEAM-12.1: When a direct `team send` message arrives for a live Codex agent whose running worktree is in the background with no mounted terminal surface, the application shall wake and deliver to the agent without selecting or foregrounding that worktree.
    """)
    func directMessageDeliversToBackgroundAgentWithoutMountedSurface() async throws {
        let fixture = try BackgroundDeliveryFixture()
        #expect(fixture.terminalManager.handle(forSessionName: fixture.sessionName) == nil)

        _ = try fixture.dispatcher.dispatchTeamMessage(
            fromWorktree: fixture.repo.path,
            to: "alice",
            text: "direct background message",
            priority: .normal,
            repos: [fixture.repo]
        )
        await fixture.deliverAppendedMessages()

        #expect(await fixture.delivery.calls == [
            .init(team: fixture.teamID, worktree: fixture.backgroundWorktree),
        ])
    }

    @MainActor
    @Test("""
    @spec TEAM-12.2: When an automated team lifecycle or state event arrives for a live Codex agent whose running worktree is in the background with no mounted terminal surface, the application shall wake and deliver to the agent without selecting or foregrounding that worktree.
    """)
    func automatedEventDeliversToBackgroundAgentWithoutMountedSurface() async throws {
        let fixture = try BackgroundDeliveryFixture()
        #expect(fixture.terminalManager.handle(forSessionName: fixture.sessionName) == nil)
        let event = ChannelServerMessage.event(
            type: TeamChannelEvents.WireType.prStateChanged,
            attrs: [
                "worktree": fixture.backgroundWorktree,
                "to": "open",
                "from": "draft",
                "pr_number": "42",
                "pr_url": "https://example.test/pr/42",
                "provider": "github",
                "repo": "example/repo",
            ],
            body: "PR #42 state changed: draft → open"
        )

        try fixture.dispatcher.dispatchRoutableEvent(
            event,
            subjectWorktreePath: fixture.backgroundWorktree,
            repos: [fixture.repo]
        )
        await fixture.deliverAppendedMessages()

        #expect(await fixture.delivery.calls == [
            .init(team: fixture.teamID, worktree: fixture.backgroundWorktree),
        ])
    }

    @MainActor
    @Test("""
    @spec TEAM-12.3: On application launch, the immediate retry of preexisting unread messages shall refresh automatic-delivery liveness after restoring pane-session metadata, so a live background Codex agent is not delayed until the periodic presence retry.
    """)
    func startupRetryUsesRestoredBackgroundPaneMetadata() async throws {
        let teamID = "/repo"
        let worktree = "/repo/.worktrees/alice"
        let paneSlot = PaneSlotID()
        let paneSession = PaneSessionID()
        let sessionName = ZmxLauncher.sessionName(for: paneSession)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-startup-delivery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let terminalManager = TerminalManager(
            socketPath: root.appendingPathComponent("graftty.sock").path
        )
        let presence = TeamPresenceRecord(
            teamID: teamID,
            worktree: worktree,
            runtime: .codex,
            paneSessionName: sessionName,
            pid: 123,
            processStartTimeMicroseconds: 456,
            registeredAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let inbox = TeamInbox(rootDirectory: root)
        _ = try Self.appendMessage(to: worktree, inbox: inbox)

        #expect(GrafttyApp.livePaneSessionNamesForAutomaticDelivery(
            records: [presence],
            terminalManager: terminalManager
        ).isEmpty)

        // Mirrors restoreRunningWorktrees installing pane metadata before
        // startup refreshes liveness and schedules its immediate retry.
        terminalManager.recordPaneSession(
            paneSession,
            for: paneSlot,
            worktreePath: worktree
        )
        let restoredSessionNames = GrafttyApp.livePaneSessionNamesForAutomaticDelivery(
            records: [presence],
            terminalManager: terminalManager
        )
        let delivery = OwnerGatedRecordingDelivery(
            presence: presence,
            liveSessionNames: restoredSessionNames
        )

        await GrafttyApp.retryNativeDeliveryForPresenceWorktrees(
            inbox: inbox,
            records: [presence],
            deliveries: [delivery]
        )

        #expect(terminalManager.handle(forSessionName: sessionName) == nil)
        #expect(await delivery.calls == [
            .init(team: teamID, worktree: worktree),
        ])
    }

    @Test("Presence refresh skips Codex worktrees with no pending unread messages.")
    func presenceRefreshSkipsWhenNoPendingUnreadMessages() async throws {
        let delivery = RecordingCodexDelivery()
        let inbox = try Self.makeInbox()
        let delivered = try Self.appendMessage(to: "/repo/.worktrees/alice", inbox: inbox)
        try inbox.writeWorktreeWatermark(
            TeamInboxWorktreeWatermark(
                worktree: "/repo/.worktrees/alice",
                lastDeliveredToAnySessionID: delivered.id
            ),
            teamID: "/repo"
        )
        let records = [
            Self.presence(team: "/repo", worktree: "/repo/.worktrees/alice", runtime: .codex, pane: "graftty-a"),
        ]

        await GrafttyApp.retryNativeDeliveryForPresenceWorktrees(
            inbox: inbox,
            records: records,
            deliveries: [delivery]
        )

        #expect(await delivery.calls.isEmpty)
    }

    @Test("Presence refresh retries only Codex or transport-backed Claude worktrees with pending unread messages.")
    func presenceRefreshRetriesOnlyPendingNativePresenceWorktrees() async throws {
        let delivery = RecordingCodexDelivery()
        let inbox = try Self.makeInbox()
        let bobDelivered = try Self.appendMessage(to: "/repo/.worktrees/bob", inbox: inbox)
        try inbox.writeWorktreeWatermark(
            TeamInboxWorktreeWatermark(
                worktree: "/repo/.worktrees/bob",
                lastDeliveredToAnySessionID: bobDelivered.id
            ),
            teamID: "/repo"
        )
        _ = try Self.appendMessage(to: "/repo/.worktrees/alice", inbox: inbox)
        // Pending, but this Claude presence has no peer transport to deliver through.
        _ = try Self.appendMessage(
            to: "/repo/.worktrees/claude",
            runtime: TeamHookRuntime.claude.rawValue,
            inbox: inbox
        )
        _ = try Self.appendMessage(to: "/other/.worktrees/dan", teamID: "/other", inbox: inbox)
        let records = [
            Self.presence(team: "/repo", worktree: "/repo/.worktrees/alice", runtime: .codex, pane: "graftty-a"),
            Self.presence(team: "/repo", worktree: "/repo/.worktrees/alice", runtime: .codex, pane: "graftty-a2"),
            Self.presence(team: "/repo", worktree: "/repo/.worktrees/bob", runtime: .codex, pane: "graftty-b"),
            Self.presence(team: "/repo", worktree: "/repo/.worktrees/claude", runtime: .claude, pane: "graftty-c"),
            Self.presence(team: "/other", worktree: "/other/.worktrees/dan", runtime: .codex, pane: "graftty-d"),
        ]

        await GrafttyApp.retryNativeDeliveryForPresenceWorktrees(
            inbox: inbox,
            records: records,
            deliveries: [delivery]
        )

        #expect(await delivery.callSet() == Set([
            .init(team: "/repo", worktree: "/repo/.worktrees/alice"),
            .init(team: "/other", worktree: "/other/.worktrees/dan"),
        ]))
    }

    @Test("Presence refresh retries Codex when another runtime has an earlier pending message.")
    func presenceRefreshSkipsRuntimeTargetedGap() async throws {
        let delivery = RecordingCodexDelivery()
        let inbox = try Self.makeInbox()
        let worktree = "/repo/.worktrees/alice"
        _ = try Self.appendMessage(
            to: worktree,
            runtime: TeamHookRuntime.claude.rawValue,
            inbox: inbox
        )
        _ = try Self.appendMessage(to: worktree, inbox: inbox)
        let records = [
            Self.presence(
                team: "/repo",
                worktree: worktree,
                runtime: .codex,
                pane: "graftty-a"
            ),
        ]

        await GrafttyApp.retryNativeDeliveryForPresenceWorktrees(
            inbox: inbox,
            records: records,
            deliveries: [delivery]
        )
        #expect(await delivery.calls == [
            .init(team: "/repo", worktree: worktree),
        ])
    }

    @Test("""
    @spec AGENT-6.13: When one worktree has pending exact-agent rows for different runtimes, the application shall retry all available native delivery transports while shared delivery state changes so each provider can consume its rows without waiting for another provider or the presence ticker.
    """)
    func nativeDrainCrossesRuntimeBoundariesWithoutTickerDelay() async throws {
        let inbox = try Self.makeInbox()
        let worktree = "/repo/.worktrees/alice"
        _ = try Self.appendMessage(
            to: worktree,
            runtime: TeamHookRuntime.claude.rawValue,
            inbox: inbox
        )
        let codex = try Self.appendMessage(
            to: worktree,
            runtime: TeamHookRuntime.codex.rawValue,
            inbox: inbox
        )
        let claudeDelivery = RuntimeAdvancingDelivery(
            runtime: .claude,
            inbox: inbox
        )
        let codexDelivery = RuntimeAdvancingDelivery(
            runtime: .codex,
            inbox: inbox
        )

        await GrafttyApp.drainNativeDeliveryMessages(
            teamID: "/repo",
            recipientWorktrees: [worktree],
            inbox: inbox,
            deliveries: [codexDelivery, claudeDelivery]
        )

        #expect(try inbox.worktreeWatermark(
            teamID: "/repo",
            worktree: worktree
        )?.lastDeliveredToAnySessionID == codex.id)
        #expect(await claudeDelivery.deliveryCount == 1)
        #expect(await codexDelivery.deliveryCount == 1)
    }

    @Test("Presence retry drains a claude-targeted head row through the native claude transport.")
    func presenceRetryDrainsClaudeTargetedHead() async throws {
        let inbox = try Self.makeInbox()
        let worktree = "/repo/.worktrees/alice"
        let claude = try Self.appendMessage(
            to: worktree,
            runtime: TeamHookRuntime.claude.rawValue,
            inbox: inbox
        )
        let claudeDelivery = RuntimeAdvancingDelivery(runtime: .claude, inbox: inbox)
        let record = TeamPresenceRecord(
            teamID: "/repo",
            worktree: worktree,
            runtime: .claude,
            paneSessionName: "graftty-claude",
            pid: 101,
            processStartTimeMicroseconds: 1_001,
            registeredAt: Date(timeIntervalSince1970: 10),
            transport: .claude(socketPath: "/tmp/cc-socks/101.sock", protocolVersion: 1)
        )

        await GrafttyApp.retryNativeDeliveryForPresenceWorktrees(
            inbox: inbox,
            records: [record],
            deliveries: [claudeDelivery]
        )

        #expect(await claudeDelivery.deliveryCount == 1)
        #expect(try inbox.worktreeWatermark(
            teamID: "/repo",
            worktree: worktree
        )?.lastDeliveredToAnySessionID == claude.id)
    }

    @Test("""
    @spec AGENT-6.177: While rows remain unread for a worktree whose Antigravity presence records a local agent server, the application shall retry native delivery on every presence refresh, so rows that arrived before a hook recorded the server or whose send failed are delivered without waiting for another message.
    """)
    func presenceRetryDrainsAntigravityRowAfterServerIsRecorded() async throws {
        let inbox = try Self.makeInbox()
        let worktree = "/repo/.worktrees/alice"
        let conversationID = "33baee6d-e7b9-450b-88d5-739d941230bf"
        let pending = try Self.appendMessage(
            to: worktree,
            runtime: TeamHookRuntime.antigravity.rawValue,
            inbox: inbox
        )
        let antigravityDelivery = RuntimeAdvancingDelivery(runtime: .antigravity, inbox: inbox)
        let record = TeamPresenceRecord(
            teamID: "/repo",
            worktree: worktree,
            runtime: .antigravity,
            paneSessionName: "graftty-agy",
            pid: 101,
            processStartTimeMicroseconds: 1_001,
            registeredAt: Date(timeIntervalSince1970: 10),
            runtimeSessionID: conversationID,
            transport: .antigravity(port: 50_201, conversationID: conversationID, tokenPath: "/tokens/101.token")
        )

        await GrafttyApp.retryNativeDeliveryForPresenceWorktrees(
            inbox: inbox,
            records: [record],
            deliveries: [antigravityDelivery]
        )

        #expect(await antigravityDelivery.deliveryCount == 1)
        #expect(try inbox.worktreeWatermark(
            teamID: "/repo",
            worktree: worktree
        )?.lastDeliveredToAnySessionID == pending.id)
    }

    @Test("Presence retry skips an Antigravity worktree whose agent has no recorded agent server.")
    func presenceRetrySkipsAntigravityWithoutRecordedServer() async throws {
        let inbox = try Self.makeInbox()
        let worktree = "/repo/.worktrees/alice"
        _ = try Self.appendMessage(
            to: worktree,
            runtime: TeamHookRuntime.antigravity.rawValue,
            inbox: inbox
        )
        let delivery = RecordingCodexDelivery()

        await GrafttyApp.retryNativeDeliveryForPresenceWorktrees(
            inbox: inbox,
            records: [Self.presence(team: "/repo", worktree: worktree, runtime: .antigravity, pane: "graftty-agy")],
            deliveries: [delivery]
        )

        #expect(await delivery.calls.isEmpty)
    }

    @Test("Observer state and presence retry ignore quiet-only inbox rows so sleeping worktrees are not woken.")
    func observerAndPresenceRetrySkipQuietOnlyRows() async throws {
        let state = GrafttyApp.CodexAppServerInboxObserverDeliveryState()
        let quietMsg = TeamInboxMessage(
            id: "q1",
            batchID: nil,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            team: "repo",
            repoPath: "/repo",
            from: .system(repoPath: "/repo"),
            to: TeamInboxEndpoint(member: "main", worktree: "/repo", runtime: nil),
            priority: .normal,
            kind: TeamChannelEvents.WireType.agentLifecycle,
            body: "quiet event",
            deliveryMode: .quiet
        )
        let claimedQuietOnly = await state.claimRecipientWorktrees(in: [quietMsg])
        #expect(claimedQuietOnly.isEmpty)

        let wakeMsg = Self.message(id: "w1", worktree: "/repo")
        let claimedWithWake = await state.claimRecipientWorktrees(in: [quietMsg, wakeMsg])
        #expect(claimedWithWake == ["/repo"])

        let inbox = try Self.makeInbox()
        _ = try inbox.appendMessage(
            teamID: "/repo",
            teamName: "repo",
            repoPath: "/repo",
            from: .system(repoPath: "/repo"),
            to: TeamInboxEndpoint(member: "alice", worktree: "/repo/.worktrees/alice", runtime: "codex"),
            priority: .normal,
            kind: TeamChannelEvents.WireType.worktreeAskPending,
            body: "unanswered ask",
            deliveryMode: .quiet
        )
        let delivery = RecordingCodexDelivery()
        await GrafttyApp.retryNativeDeliveryForPresenceWorktrees(
            inbox: inbox,
            records: [Self.presence(team: "/repo", worktree: "/repo/.worktrees/alice", runtime: .codex, pane: "graftty-a")],
            deliveries: [delivery]
        )
        #expect(await delivery.calls.isEmpty)
    }

    private static func waitUntil(
        timeout: TimeInterval = 1.0,
        condition: () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return await condition()
    }

    private static func claimAndDeliver(
        state: GrafttyApp.CodexAppServerInboxObserverDeliveryState,
        teamID: String,
        messages: [TeamInboxMessage],
        inbox: TeamInbox,
        delivery: CodexAppServerDeliveryTrigger
    ) async {
        let recipientWorktrees = await state.claimRecipientWorktrees(in: messages)
        await GrafttyApp.drainNativeDeliveryMessages(
            teamID: teamID,
            recipientWorktrees: recipientWorktrees,
            inbox: inbox,
            deliveries: [delivery]
        )
    }

    private static func message(id: String, worktree: String) -> TeamInboxMessage {
        TeamInboxMessage(
            id: id,
            batchID: nil,
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            team: "repo",
            repoPath: "/repo",
            from: TeamInboxEndpoint(member: "main", worktree: "/repo", runtime: nil),
            to: TeamInboxEndpoint(member: "member", worktree: worktree, runtime: "codex"),
            priority: .normal,
            body: "hello"
        )
    }

    private static func makeInbox() throws -> TeamInbox {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-presence-retry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var nextID = 0
        return TeamInbox(
            rootDirectory: dir,
            idGenerator: {
                nextID += 1
                return "generated-\(nextID)"
            },
            now: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
    }

    @discardableResult
    private static func appendMessage(
        to worktree: String,
        teamID: String = "/repo",
        runtime: String? = "codex",
        inbox: TeamInbox
    ) throws -> TeamInboxMessage {
        return try inbox.appendMessage(
            teamID: teamID,
            teamName: teamID == "/repo" ? "repo" : "other",
            repoPath: teamID,
            from: TeamInboxEndpoint(member: "main", worktree: teamID, runtime: nil),
            to: TeamInboxEndpoint(member: "member", worktree: worktree, runtime: runtime),
            priority: .normal,
            body: "hello"
        )
    }

    private static func presence(
        team: String,
        worktree: String,
        runtime: TeamHookRuntime,
        pane: String
    ) -> TeamPresenceRecord {
        TeamPresenceRecord(
            teamID: team,
            worktree: worktree,
            runtime: runtime,
            paneSessionName: pane,
            pid: 123,
            processStartTimeMicroseconds: 456,
            registeredAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    actor RecordingCodexDelivery: CodexAppServerDeliveryTrigger {
        struct Call: Equatable, Hashable {
            let team: String
            let worktree: String
        }

        private var recordedCalls: [Call] = []

        var calls: [Call] {
            recordedCalls
        }

        func callCount() -> Int {
            recordedCalls.count
        }

        func callSet() -> Set<Call> {
            Set(recordedCalls)
        }

        func onMessageArrival(team: String, worktree: String) async {
            recordedCalls.append(.init(team: team, worktree: worktree))
        }
    }

    actor RuntimeAdvancingDelivery: CodexAppServerDeliveryTrigger {
        let runtime: TeamHookRuntime
        let inbox: TeamInbox
        private(set) var deliveryCount = 0

        init(runtime: TeamHookRuntime, inbox: TeamInbox) {
            self.runtime = runtime
            self.inbox = inbox
        }

        func onMessageArrival(team: String, worktree: String) async {
            guard let next = try? inbox.worktreePendingMessages(
                teamID: team,
                recipientWorktree: worktree
            ).first(where: { $0.to.runtime == runtime.rawValue }) else {
                return
            }
            if (try? inbox.acknowledgeMessages(
                teamID: team,
                worktree: worktree,
                messageIDs: [next.id]
            )) == true {
                deliveryCount += 1
            }
        }
    }

    actor BlockingCodexDelivery: CodexAppServerDeliveryTrigger {
        typealias Call = RecordingCodexDelivery.Call

        private var recordedCalls: [Call] = []
        private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
        private var releaseCount = 0
        private let blockFirstCall: Bool
        private let blockWorktree: String?

        init(blockFirstCall: Bool = false, blockWorktree: String? = nil) {
            self.blockFirstCall = blockFirstCall
            self.blockWorktree = blockWorktree
        }

        var calls: [Call] {
            recordedCalls
        }

        func callCount() -> Int {
            recordedCalls.count
        }

        func callSet() -> Set<Call> {
            Set(recordedCalls)
        }

        func onMessageArrival(team: String, worktree: String) async {
            let callNumber = recordedCalls.count + 1
            recordedCalls.append(.init(team: team, worktree: worktree))
            if (blockFirstCall && callNumber == 1) || blockWorktree == worktree {
                await waitForRelease()
            }
        }

        func unblock() {
            if releaseWaiters.isEmpty {
                releaseCount += 1
            } else {
                releaseWaiters.removeFirst().resume()
            }
        }

        func unblockAll() {
            if releaseWaiters.isEmpty {
                releaseCount += 1
                return
            }
            let waiters = releaseWaiters
            releaseWaiters.removeAll()
            for waiter in waiters {
                waiter.resume()
            }
        }

        private func waitForRelease() async {
            if releaseCount > 0 {
                releaseCount -= 1
                return
            }
            await withCheckedContinuation { continuation in
                releaseWaiters.append(continuation)
            }
        }

    }

    @MainActor
    struct BackgroundDeliveryFixture {
        let teamID = "/repo"
        let backgroundWorktree = "/repo/.worktrees/alice"
        let sessionName: String
        let repo: RepoEntry
        let inbox: TeamInbox
        let dispatcher: TeamEventDispatcher
        let terminalManager: TerminalManager
        let observerState = GrafttyApp.CodexAppServerInboxObserverDeliveryState()
        let delivery: OwnerGatedRecordingDelivery

        init() throws {
            let paneSlot = PaneSlotID()
            let paneSession = PaneSessionID()
            self.sessionName = ZmxLauncher.sessionName(for: paneSession)
            self.repo = RepoEntry(
                path: teamID,
                displayName: "repo",
                worktrees: [
                    WorktreeEntry(path: teamID, branch: "main", state: .running),
                    WorktreeEntry(path: backgroundWorktree, branch: "alice", state: .running),
                ]
            )

            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("graftty-background-delivery-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            self.inbox = TeamInbox(rootDirectory: root)
            self.dispatcher = TeamEventDispatcher(
                inbox: inbox,
                preferencesProvider: {
                    TeamEventRoutingPreferences(
                        prStateChanged: [.worktree],
                        prMerged: [.root],
                        ciConclusionChanged: [.worktree],
                        mergabilityChanged: [.worktree]
                    )
                },
                templateProvider: { "" }
            )

            let terminalManager = TerminalManager(
                socketPath: root.appendingPathComponent("graftty.sock").path
            )
            terminalManager.recordPaneSession(
                paneSession,
                for: paneSlot,
                worktreePath: backgroundWorktree
            )
            self.terminalManager = terminalManager

            let presence = TeamPresenceRecord(
                teamID: teamID,
                worktree: backgroundWorktree,
                runtime: .codex,
                paneSessionName: sessionName,
                pid: 123,
                processStartTimeMicroseconds: 456,
                registeredAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
            let liveSessionNames = GrafttyApp.livePaneSessionNamesForAutomaticDelivery(
                records: [presence],
                terminalManager: terminalManager
            )
            self.delivery = OwnerGatedRecordingDelivery(
                presence: presence,
                liveSessionNames: liveSessionNames
            )
        }

        func deliverAppendedMessages() async {
            let messages = (try? inbox.messages(teamID: teamID)) ?? []
            let recipientWorktrees = await observerState.claimRecipientWorktrees(in: messages)
            await GrafttyApp.drainNativeDeliveryMessages(
                teamID: teamID,
                recipientWorktrees: recipientWorktrees,
                inbox: inbox,
                deliveries: [delivery]
            )
        }
    }

    actor OwnerGatedRecordingDelivery: CodexAppServerDeliveryTrigger {
        typealias Call = RecordingCodexDelivery.Call

        private let presence: TeamPresenceRecord
        private let liveSessionNames: Set<String>
        private var recordedCalls: [Call] = []

        init(
            presence: TeamPresenceRecord,
            liveSessionNames: Set<String>
        ) {
            self.presence = presence
            self.liveSessionNames = liveSessionNames
        }

        var calls: [Call] {
            recordedCalls
        }

        func onMessageArrival(team: String, worktree: String) async {
            let resolver = TeamDeliveryOwnershipResolver(
                records: { [presence] in [presence] },
                liveness: BackgroundDeliveryLiveness(
                    liveSessionNames: liveSessionNames,
                    processStartTimeMicroseconds: presence.processStartTimeMicroseconds
                )
            )
            let owner = resolver.owner(for: TeamDeliveryOwnerKey(
                teamID: team,
                worktree: worktree,
                runtime: .codex
            ))
            guard owner != nil else { return }
            recordedCalls.append(.init(team: team, worktree: worktree))
        }
    }

    struct BackgroundDeliveryLiveness: TeamDeliveryLivenessChecking {
        let liveSessionNames: Set<String>
        let processStartTimeMicroseconds: Int64?

        func isLivePaneSession(_ sessionName: String) -> Bool {
            liveSessionNames.contains(sessionName)
        }

        func processStartTimeMicroseconds(ofPID pid: Int32) -> Int64? {
            processStartTimeMicroseconds
        }
    }
}

@Suite("GrafttyApp — attention-only team hooks")
struct AttentionOnlyTeamHookTests {
    /// Codex has no PostToolUse context channel: the team handler renders
    /// `{}` for it unconditionally, so the app answers before scanning
    /// presence records or resolving team context on every Codex tool call.
    @Test("Codex PostToolUse is answered as an attention-only hook; Claude PostToolUse still delivers.")
    func codexPostToolUseIsAttentionOnly() {
        #expect(ControlRequestCore.isAttentionOnlyTeamHook(runtime: .codex, event: .postToolUse))
        #expect(!ControlRequestCore.isAttentionOnlyTeamHook(runtime: .claude, event: .postToolUse))
        for runtime in [TeamHookRuntime.codex, .claude] {
            for event in [TeamHookEvent.preToolUse, .permissionRequest, .userPromptSubmit, .postToolUseFailure] {
                #expect(ControlRequestCore.isAttentionOnlyTeamHook(runtime: runtime, event: event))
            }
            #expect(!ControlRequestCore.isAttentionOnlyTeamHook(runtime: runtime, event: .sessionStart))
            #expect(!ControlRequestCore.isAttentionOnlyTeamHook(runtime: runtime, event: .stop))
        }
    }
}
