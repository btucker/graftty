import Foundation
import Testing
@testable import GrafttyKit
import GrafttyTestSupport

@Suite("Native team delivery pipeline")
struct TeamDeliveryPipelineTests {
    @Test("@spec TEAM-11.12: While a native delivery pass is running for a worktree, the application shall coalesce further arrivals for that worktree into at most one follow-up pass after the current pass finishes, and shall keep running passes while each pass acknowledges rows.", .timeLimit(.minutes(1)))
    func arrivalsDuringAPassCoalesceIntoOneFollowUp() async throws {
        // The blocked first pass consumes nothing, so the second pass runs
        // only because arrivals coalesced behind it; later passes each
        // acknowledge one row, so passes continue until the queue drains.
        let firstOffer = MutableBox(true)
        let fixture = try Fixture(blockedCalls: 1, behavior: { pending in
            guard !firstOffer.value else {
                firstOffer.value = false
                return .pending(nil)
            }
            return .acknowledged(Array(pending.prefix(1)).map(\.id), TeamDeliveryLogEntry(outcome: "sent"))
        })
        let first = try fixture.append(body: "first")

        async let delivery: Void = fixture.pipeline.onMessageArrival(team: fixture.teamID, worktree: fixture.worktree)
        await fixture.transport.waitForCallCount(1)

        // Arrivals during the blocked pass return immediately and only mark
        // the worktree dirty; none of them reaches the transport.
        let second = try fixture.append(body: "second")
        let arrivals = (0..<8).map { _ in
            Task { await fixture.pipeline.onMessageArrival(team: fixture.teamID, worktree: fixture.worktree) }
        }
        for arrival in arrivals { await arrival.value }
        #expect(await fixture.transport.calls.count == 1)

        await fixture.transport.release()
        await delivery

        let calls = await fixture.transport.calls
        #expect(calls.map(\.pendingIDs) == [[first.id], [first.id, second.id], [second.id]])
        #expect(try fixture.watermark()?.lastDeliveredToAnySessionID == second.id)
    }

    @Test("A failed pass with arrivals queued behind it retries exactly once, then stops.", .timeLimit(.minutes(1)))
    func failedPassRetriesOnceForQueuedArrivals() async throws {
        let fixture = try Fixture(blockedCalls: 1, behavior: { _ in .pending(nil) })
        _ = try fixture.append(body: "hello")

        async let delivery: Void = fixture.pipeline.onMessageArrival(team: fixture.teamID, worktree: fixture.worktree)
        await fixture.transport.waitForCallCount(1)
        for _ in 0..<4 {
            await fixture.pipeline.onMessageArrival(team: fixture.teamID, worktree: fixture.worktree)
        }
        await fixture.transport.release()
        await delivery

        #expect(await fixture.transport.calls.count == 2)
        #expect(try fixture.watermark() == nil)
    }

    @Test("@spec TEAM-11.13: When a native transport acknowledges only some of the rows it was offered, the application shall advance shared delivery state for exactly those rows, offer the remainder in a follow-up pass, and keep rows reserved for another runtime as pending gaps.")
    func partialAcknowledgementRedeliversTheRemainder() async throws {
        let fixture = try Fixture(behavior: { pending in
            .acknowledged(Array(pending.prefix(1)).map(\.id), TeamDeliveryLogEntry(outcome: "sent"))
        })
        let first = try fixture.append(body: "first")
        let forCodex = try fixture.append(body: "for codex", runtime: "codex")
        let last = try fixture.append(body: "last")

        await fixture.pipeline.onMessageArrival(team: fixture.teamID, worktree: fixture.worktree)

        let calls = await fixture.transport.calls
        #expect(calls.map(\.pendingIDs) == [[first.id, last.id], [last.id]])
        let watermark = try fixture.watermark()
        #expect(watermark?.lastDeliveredToAnySessionID == last.id)
        #expect(watermark?.pendingBeforeWatermarkIDs == [forCodex.id])
        let sent = try fixture.events().filter { $0.detail["outcome"] == "sent" }
        #expect(sent.map { $0.detail["messageIDs"] } == [first.id, last.id])
    }

    @Test("@spec TEAM-11.14: If no pending row resolves to a reachable agent of a native transport's runtime, then the application shall leave every row pending without contacting that transport.")
    func unreachableAgentIsSkippedWithoutContactingTransport() async throws {
        let fixture = try Fixture(reachable: false)
        _ = try fixture.append(body: "exact", exactAgent: true)
        _ = try fixture.append(body: "default")

        await fixture.pipeline.onMessageArrival(team: fixture.teamID, worktree: fixture.worktree)

        #expect(await fixture.transport.calls.isEmpty)
        #expect(try fixture.watermark() == nil)
        #expect(try fixture.events().map { $0.detail["outcome"] } == ["skipped_unreachable"])
    }

    @Test("A transport that cannot serve the worktree's agents skips before waking the worktree.")
    func unservableWorktreeIsNotWoken() async throws {
        let wakes = MutableBox<[String]>([])
        let fixture = try Fixture(mayServe: false, wake: { path in
            wakes.value.append(path)
            return true
        })
        _ = try fixture.append(body: "hello")

        await fixture.pipeline.onMessageArrival(team: fixture.teamID, worktree: fixture.worktree)

        #expect(wakes.value.isEmpty)
        #expect(await fixture.transport.calls.isEmpty)
        #expect(try fixture.events().isEmpty)
    }

    @Test("An unreadable inbox is logged only by a transport that may serve the worktree.")
    func unreadableInboxIsLoggedOnlyForServableWorktrees() async throws {
        let servable = try Fixture()
        _ = try servable.append(body: "hello")
        try servable.corruptWatermark()
        await servable.pipeline.onMessageArrival(team: servable.teamID, worktree: servable.worktree)
        #expect(try servable.events().map { $0.detail["outcome"] } == ["error_inbox_read"])

        let unservable = try Fixture(mayServe: false)
        _ = try unservable.append(body: "hello")
        try unservable.corruptWatermark()
        await unservable.pipeline.onMessageArrival(team: unservable.teamID, worktree: unservable.worktree)
        #expect(try unservable.events().isEmpty)
    }

    @Test("A watermark write failure after acknowledgement logs error_watermark_write with the transport's detail and the write error, and stops.")
    func acknowledgementFailureIsLogged() async throws {
        let fixture = try Fixture(behavior: { pending in
            .acknowledged(["not-in-inbox"] + pending.map(\.id), TeamDeliveryLogEntry(outcome: "sent", detail: ["agentID": "a"]))
        })
        _ = try fixture.append(body: "hello")

        await fixture.pipeline.onMessageArrival(team: fixture.teamID, worktree: fixture.worktree)

        #expect(await fixture.transport.calls.count == 1)
        #expect(try fixture.watermark() == nil)
        let event = try #require(try fixture.events().last)
        #expect(event.kind == .nativePeerDeliveryAttempt)
        #expect(event.detail["outcome"] == "error_watermark_write")
        #expect(event.detail["agentID"] == "a")
        #expect(event.detail["runtime"] == "claude")
        #expect(event.detail["error"]?.contains("not-in-inbox") == true)
    }

    @Test("""
    @spec TEAM-11.15: When a worktree's pending inbox rows are all marked quiet, the application shall leave them queued without waking the worktree or contacting native delivery transports; when a wake row or a user prompt turn delivers, the application shall include deliverable quiet rows in chronological order and acknowledge them without dropping earlier unconsumed wake rows.
    """)
    func quietOnlySkipsWakeAndPiggybacksOnWakeDelivery() async throws {
        let wakes = MutableBox<[String]>([])
        let fixture = try Fixture(
            wake: { path in
                wakes.value.append(path)
                return true
            },
            systemEventCoalesceDelay: .zero
        )
        let quiet1 = try fixture.append(body: "quiet-1", fromSystem: true, deliveryMode: .quiet)
        let quiet2 = try fixture.append(body: "quiet-2", fromSystem: true, deliveryMode: .quiet)

        // Quiet-only pending rows must not wake the worktree or call the transport.
        await fixture.pipeline.onMessageArrival(team: fixture.teamID, worktree: fixture.worktree)
        #expect(wakes.value.isEmpty)
        #expect(await fixture.transport.calls.isEmpty)
        #expect(try fixture.watermark() == nil)
        #expect(try fixture.events().isEmpty)

        // A wake row for ANOTHER runtime must not wake Claude for Claude's quiet rows.
        _ = try fixture.append(body: "codex-wake", runtime: "codex", deliveryMode: .wake)
        await fixture.pipeline.onMessageArrival(team: fixture.teamID, worktree: fixture.worktree)
        #expect(await fixture.transport.calls.isEmpty)

        // Once a wake row deliverable to Claude arrives, quiet rows piggyback in chronological order.
        let wake = try fixture.append(body: "peer-wake", deliveryMode: .wake)
        await fixture.pipeline.onMessageArrival(team: fixture.teamID, worktree: fixture.worktree)

        let calls = await fixture.transport.calls
        #expect(calls.count == 1)
        #expect(calls[0].pendingIDs == [quiet1.id, quiet2.id, wake.id])
        #expect(try fixture.watermark()?.lastDeliveredToAnySessionID == wake.id)
    }

    @Test("""
    @spec TEAM-11.16: When only normal-priority automated system wake rows are pending for a worktree, the application shall coalesce delivery across a fixed system-event coalesce window before invoking the native transport, and shall cancel the wait immediately if a peer-authored or urgent wake row arrives.
    """, .timeLimit(.minutes(1)))
    func normalSystemWakeRowsCoalesceAndCancelImmediatelyOnPeerOrUrgent() async throws {
        // 1. Multiple normal system wake rows arriving within the fixed window collapse into one delivery.
        // The test holds the window open, so a slow machine cannot expire it early.
        let (windowOpened, didOpenWindow) = AsyncStream<Void>.makeStream()
        let (windowExpiry, expireWindow) = AsyncStream<Void>.makeStream()
        let coalesceFixture = try Fixture(systemEventCoalesceDelay: .milliseconds(150), coalesceSleep: { _ in
            didOpenWindow.yield(())
            for await _ in windowExpiry { return }
        })
        let sys1 = try coalesceFixture.append(body: "sys-1", fromSystem: true)
        let firstArrival = Task {
            await coalesceFixture.pipeline.onMessageArrival(
                team: coalesceFixture.teamID,
                worktree: coalesceFixture.worktree
            )
        }
        for await _ in windowOpened { break }
        #expect(await coalesceFixture.transport.calls.isEmpty)
        let sys2 = try coalesceFixture.append(body: "sys-2", fromSystem: true)
        await coalesceFixture.pipeline.onMessageArrival(
            team: coalesceFixture.teamID,
            worktree: coalesceFixture.worktree
        )
        expireWindow.yield(())
        await firstArrival.value

        let coalescedCalls = await coalesceFixture.transport.calls
        #expect(coalescedCalls.count == 1)
        #expect(coalescedCalls[0].pendingIDs == [sys1.id, sys2.id])

        // 2. Peer-authored wake row cancels a long coalesce window immediately.
        let peerCancelFixture = try Fixture(systemEventCoalesceDelay: .seconds(10))
        let sysPending = try peerCancelFixture.append(body: "sys-pending", fromSystem: true)
        let start = ContinuousClock.now
        let waitTask = Task {
            await peerCancelFixture.pipeline.onMessageArrival(
                team: peerCancelFixture.teamID,
                worktree: peerCancelFixture.worktree
            )
        }
        try await Task.sleep(for: .milliseconds(25))
        #expect(await peerCancelFixture.transport.calls.isEmpty)
        let peer = try peerCancelFixture.append(body: "peer-now", fromSystem: false)
        await peerCancelFixture.pipeline.onMessageArrival(
            team: peerCancelFixture.teamID,
            worktree: peerCancelFixture.worktree
        )
        await waitTask.value
        let elapsedPeer = ContinuousClock.now - start
        #expect(elapsedPeer < .seconds(2))
        let peerCalls = await peerCancelFixture.transport.calls
        #expect(peerCalls.count == 1)
        #expect(peerCalls[0].pendingIDs == [sysPending.id, peer.id])

        // 3. Urgent system wake row also cancels a long coalesce window immediately.
        let urgentCancelFixture = try Fixture(systemEventCoalesceDelay: .seconds(10))
        let sysNormal = try urgentCancelFixture.append(body: "sys-normal", fromSystem: true)
        let urgentStart = ContinuousClock.now
        let urgentWaitTask = Task {
            await urgentCancelFixture.pipeline.onMessageArrival(
                team: urgentCancelFixture.teamID,
                worktree: urgentCancelFixture.worktree
            )
        }
        try await Task.sleep(for: .milliseconds(25))
        let sysUrgent = try urgentCancelFixture.append(body: "sys-urgent", priority: .urgent, fromSystem: true)
        await urgentCancelFixture.pipeline.onMessageArrival(
            team: urgentCancelFixture.teamID,
            worktree: urgentCancelFixture.worktree
        )
        await urgentWaitTask.value
        #expect(ContinuousClock.now - urgentStart < .seconds(2))
        let urgentCalls = await urgentCancelFixture.transport.calls
        #expect(urgentCalls.count == 1)
        #expect(urgentCalls[0].pendingIDs == [sysNormal.id, sysUrgent.id])
    }

    @Test("External task cancellation during coalesce wait returns without contacting the transport.", .timeLimit(.minutes(1)))
    func externalCancellationDuringCoalesceSkipsTransport() async throws {
        let fixture = try Fixture(systemEventCoalesceDelay: .seconds(10))
        _ = try fixture.append(body: "sys-1", fromSystem: true)
        let start = ContinuousClock.now
        let delivery = Task {
            await fixture.pipeline.onMessageArrival(team: fixture.teamID, worktree: fixture.worktree)
        }
        try await Task.sleep(for: .milliseconds(25))
        delivery.cancel()
        await delivery.value

        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(await fixture.transport.calls.isEmpty)
        #expect(try fixture.watermark() == nil)
    }

    @Test("A peer wake row for a second reachable same-runtime agent bypasses the coalesce window for an earlier system row.", .timeLimit(.minutes(1)))
    func multiAgentSameRuntimePeerWakeBypassesCoalesce() async throws {
        let secondAgentID = TeamAgentIdentity(runtime: .claude, nativeSessionID: "session-2").rawValue
        let secondRecord = TeamPresenceRecord(
            teamID: "/repo",
            worktree: "/repo/feature",
            runtime: .claude,
            paneSessionName: "graftty-second",
            pid: 102,
            processStartTimeMicroseconds: 1_002,
            registeredAt: Date(timeIntervalSince1970: 20),
            runtimeSessionID: "session-2",
            agentID: secondAgentID
        )
        let fixture = try Fixture(
            extraRecords: [secondRecord],
            systemEventCoalesceDelay: .seconds(10)
        )
        let sysForA = try fixture.append(body: "sys-for-a", exactAgent: true, fromSystem: true)
        let peerForB = try fixture.append(body: "peer-for-b", explicitAgentID: secondAgentID, fromSystem: false)

        let start = ContinuousClock.now
        await fixture.pipeline.onMessageArrival(team: fixture.teamID, worktree: fixture.worktree)

        #expect(ContinuousClock.now - start < .seconds(2))
        let calls = await fixture.transport.calls
        #expect(calls.count == 2)
        #expect(calls[0].agentID == fixture.agentID)
        #expect(calls[0].pendingIDs == [sysForA.id])
        #expect(calls[1].agentID == secondAgentID)
        #expect(calls[1].pendingIDs == [peerForB.id])
        #expect(try fixture.watermark()?.lastDeliveredToAnySessionID == peerForB.id)
    }

    @Test("Partial acknowledgement drains both [quiet, wake] and [wake, quiet] batches without stranding trailing quiet rows.", .timeLimit(.minutes(1)))
    func partialAckDrainsQuietWakeAndWakeQuietOrders() async throws {
        // Order 1: [quiet, wake] where transport accepts 1 row per pass.
        let quietFirst = try Fixture(behavior: { pending in
            .acknowledged(Array(pending.prefix(1)).map(\.id), TeamDeliveryLogEntry(outcome: "sent"))
        })
        let q1 = try quietFirst.append(body: "quiet-prefix", fromSystem: true, deliveryMode: .quiet)
        let w1 = try quietFirst.append(body: "wake-suffix", deliveryMode: .wake)
        await quietFirst.pipeline.onMessageArrival(team: quietFirst.teamID, worktree: quietFirst.worktree)

        let qfCalls = await quietFirst.transport.calls
        #expect(qfCalls.map(\.pendingIDs) == [[q1.id, w1.id], [w1.id]])
        #expect(try quietFirst.inbox.worktreePendingMessages(teamID: quietFirst.teamID, recipientWorktree: quietFirst.worktree).isEmpty)

        // Order 2: [wake, quiet1, quiet2] where transport accepts 1 row per pass.
        // Trailing quiet rows from the already-woken batch must not strand.
        let wakeFirst = try Fixture(behavior: { pending in
            .acknowledged(Array(pending.prefix(1)).map(\.id), TeamDeliveryLogEntry(outcome: "sent"))
        })
        let w2 = try wakeFirst.append(body: "wake-prefix", deliveryMode: .wake)
        let q2a = try wakeFirst.append(body: "quiet-suffix-1", fromSystem: true, deliveryMode: .quiet)
        let q2b = try wakeFirst.append(body: "quiet-suffix-2", fromSystem: true, deliveryMode: .quiet)
        await wakeFirst.pipeline.onMessageArrival(team: wakeFirst.teamID, worktree: wakeFirst.worktree)

        let wfCalls = await wakeFirst.transport.calls
        #expect(wfCalls.map(\.pendingIDs) == [[w2.id, q2a.id, q2b.id], [q2a.id, q2b.id], [q2b.id]])
        #expect(try wakeFirst.inbox.worktreePendingMessages(teamID: wakeFirst.teamID, recipientWorktree: wakeFirst.worktree).isEmpty)
        #expect(try wakeFirst.watermark()?.lastDeliveredToAnySessionID == q2b.id)
    }

    @Test("Simultaneous userPromptSubmit quiet claim racing with native delivery neither drops rows nor duplicates delivery.", .timeLimit(.minutes(1)))
    func simultaneousQuietClaimRaceNeverDropsOrDuplicates() async throws {
        // Case 1: [quiet, wake] — transport holds Pass 1 open while it is delivering
        // the offer. A simultaneous userPromptSubmit claim must not duplicate the
        // in-flight quiet row; both rows deliver exactly once.
        let inFlightRace = try Fixture(blockedCalls: 1, behavior: { pending in
            .acknowledged(Array(pending.prefix(1)).map(\.id), TeamDeliveryLogEntry(outcome: "sent"))
        })
        let qInFlight = try inFlightRace.append(body: "quiet-in-flight", fromSystem: true, deliveryMode: .quiet)
        let wInFlight = try inFlightRace.append(body: "wake-in-flight", deliveryMode: .wake)

        async let delivery1: Void = inFlightRace.pipeline.onMessageArrival(
            team: inFlightRace.teamID,
            worktree: inFlightRace.worktree
        )
        await inFlightRace.transport.waitForCallCount(1)

        let claimedDuringFlight = try inFlightRace.inbox.claimPendingMessages(
            teamID: inFlightRace.teamID,
            worktree: inFlightRace.worktree
        ) { pending in pending.filter(\.isQuiet) }
        #expect(claimedDuringFlight.isEmpty)

        await inFlightRace.transport.release()
        await delivery1

        let calls1 = await inFlightRace.transport.calls
        #expect(calls1.map(\.pendingIDs) == [[qInFlight.id, wInFlight.id], [wInFlight.id]])
        #expect(try inFlightRace.inbox.worktreePendingMessages(teamID: inFlightRace.teamID, recipientWorktree: inFlightRace.worktree).isEmpty)

        // Case 2: [wake, quiet] — userPromptSubmit claims quiet BEFORE native delivery
        // reserves its offer. Native delivery then delivers only the wake row once.
        let preReserveRace = try Fixture(behavior: { pending in
            .acknowledged(pending.map(\.id), TeamDeliveryLogEntry(outcome: "sent"))
        })
        let wBefore = try preReserveRace.append(body: "wake-before", deliveryMode: .wake)
        let qBefore = try preReserveRace.append(body: "quiet-before", fromSystem: true, deliveryMode: .quiet)

        let claimedBefore = try preReserveRace.inbox.claimPendingMessages(
            teamID: preReserveRace.teamID,
            worktree: preReserveRace.worktree
        ) { pending in pending.filter(\.isQuiet) }
        #expect(claimedBefore.map(\.id) == [qBefore.id])

        await preReserveRace.pipeline.onMessageArrival(
            team: preReserveRace.teamID,
            worktree: preReserveRace.worktree
        )

        let calls2 = await preReserveRace.transport.calls
        #expect(calls2.map(\.pendingIDs) == [[wBefore.id]])
        #expect(try preReserveRace.inbox.worktreePendingMessages(teamID: preReserveRace.teamID, recipientWorktree: preReserveRace.worktree).isEmpty)
    }

    @Test("If the wake row is acknowledged before reservation leaves only quiet rows, the pipeline skips transport delivery and leaves quiet rows pending.")
    func wakeAcknowledgedBeforeReservationDoesNotDeliverQuietOnlySuffix() async throws {
        let inboxBox = MutableBox<TeamInbox?>(nil)
        let wakeIDBox = MutableBox<String?>(nil)
        let fixture = try Fixture(
            wake: { path in
                if let inbox = inboxBox.value, let wakeID = wakeIDBox.value {
                    _ = try? inbox.acknowledgeMessages(teamID: "/repo", worktree: path, messageIDs: [wakeID])
                }
                return true
            },
            systemEventCoalesceDelay: .zero
        )
        inboxBox.value = fixture.inbox
        let wake = try fixture.append(body: "wake-claimed-concurrently", deliveryMode: .wake)
        let quiet = try fixture.append(body: "quiet-only-after-claim", fromSystem: true, deliveryMode: .quiet)
        wakeIDBox.value = wake.id

        await fixture.pipeline.onMessageArrival(team: fixture.teamID, worktree: fixture.worktree)

        #expect(await fixture.transport.calls.isEmpty)
        let remaining = try fixture.inbox.worktreePendingMessages(teamID: fixture.teamID, recipientWorktree: fixture.worktree)
        #expect(remaining.map(\.id) == [quiet.id])
    }

    private struct Fixture {
        let teamID = "/repo"
        let worktree = "/repo/feature"
        let root: URL
        let inbox: TeamInbox
        let transport: StubTransport
        let pipeline: TeamDeliveryPipeline<StubTransport>
        let agentID = TeamAgentIdentity(runtime: .claude, nativeSessionID: "session-1").rawValue

        init(
            blockedCalls: Int = 0,
            reachable: Bool = true,
            mayServe: Bool = true,
            extraRecords: [TeamPresenceRecord] = [],
            wake: @escaping @Sendable (String) -> Bool = { _ in true },
            systemEventCoalesceDelay: Duration = .zero,
            coalesceSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
            behavior: @escaping @Sendable ([TeamInboxMessage]) -> TeamDeliveryOutcome = { pending in
                .acknowledged(pending.map(\.id), TeamDeliveryLogEntry(outcome: "sent"))
            }
        ) throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("graftty-delivery-pipeline-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let ids = TeamTestFixtures.SequentialMessageIDs()
            inbox = TeamInbox(rootDirectory: root, idGenerator: { ids.next() })
            transport = StubTransport(blockedCalls: blockedCalls, mayServe: mayServe, behavior: behavior)
            let record = TeamPresenceRecord(
                teamID: teamID,
                worktree: worktree,
                runtime: .claude,
                paneSessionName: "graftty-aabbccdd",
                pid: 101,
                processStartTimeMicroseconds: 1_001,
                registeredAt: Date(timeIntervalSince1970: 10),
                runtimeSessionID: "session-1",
                agentID: agentID
            )
            let allRecords = [record] + extraRecords
            pipeline = TeamDeliveryPipeline(
                inbox: inbox,
                presenceRecords: { allRecords },
                isReachable: { _ in reachable },
                wakeBeforeDelivery: wake,
                logger: TeamDeliveryEventLogger(
                    eventLog: TeamEventLog(rootDirectory: root),
                    kind: .nativePeerDeliveryAttempt,
                    runtime: .claude
                ),
                transport: transport,
                systemEventCoalesceDelay: systemEventCoalesceDelay,
                coalesceSleep: coalesceSleep
            )
        }

        func append(
            body: String,
            runtime: String? = nil,
            exactAgent: Bool = false,
            explicitAgentID: String? = nil,
            priority: TeamInboxPriority = .normal,
            fromSystem: Bool = false,
            deliveryMode: TeamInboxDeliveryMode? = nil
        ) throws -> TeamInboxMessage {
            try inbox.appendMessage(
                teamID: teamID,
                teamName: "repo",
                repoPath: teamID,
                from: fromSystem
                    ? .system(repoPath: teamID)
                    : TeamInboxEndpoint(member: "main", worktree: teamID, runtime: nil),
                to: TeamInboxEndpoint(
                    member: "feature",
                    worktree: worktree,
                    runtime: runtime,
                    agentID: explicitAgentID ?? (exactAgent ? agentID : nil)
                ),
                priority: priority,
                body: body,
                deliveryMode: deliveryMode
            )
        }

        func watermark() throws -> TeamInboxWorktreeWatermark? {
            try inbox.worktreeWatermark(teamID: teamID, worktree: worktree)
        }

        /// Makes every inbox read for the worktree throw while appends work.
        func corruptWatermark() throws {
            let directory = root
                .appendingPathComponent(TeamInbox.fileComponent(teamID), isDirectory: true)
                .appendingPathComponent("worktrees", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("not json".utf8).write(
                to: directory.appendingPathComponent(TeamInbox.fileComponent(worktree) + ".json")
            )
        }

        func events() throws -> [TeamEvent] {
            try TeamTestFixtures.events(root: root, teamID: teamID)
        }
    }

    /// Records each offer and can hold the first `blockedCalls` offers open
    /// until `release()` so tests observe arrivals during an in-flight pass
    /// without wall-clock waits.
    private actor StubTransportState {
        struct Call: Sendable {
            let agentID: String
            let pendingIDs: [String]
        }

        private(set) var calls: [Call] = []
        private var callWaiters: [(count: Int, continuation: CheckedContinuation<Void, Never>)] = []
        private var releaseWaiter: CheckedContinuation<Void, Never>?
        private var released = false
        let blockedCalls: Int

        init(blockedCalls: Int) { self.blockedCalls = blockedCalls }

        func record(_ call: Call) async {
            calls.append(call)
            let ready = callWaiters.filter { calls.count >= $0.count }
            callWaiters.removeAll { calls.count >= $0.count }
            ready.forEach { $0.continuation.resume() }
            guard calls.count <= blockedCalls, !released else { return }
            await withCheckedContinuation { releaseWaiter = $0 }
        }

        func waitForCallCount(_ count: Int) async {
            guard calls.count < count else { return }
            await withCheckedContinuation { callWaiters.append((count, $0)) }
        }

        func release() {
            released = true
            releaseWaiter?.resume()
            releaseWaiter = nil
        }
    }

    private struct StubTransport: TeamDeliveryTransport {
        let runtime = TeamHookRuntime.claude
        let state: StubTransportState
        let servesWorktree: Bool
        let behavior: @Sendable ([TeamInboxMessage]) -> TeamDeliveryOutcome

        init(
            blockedCalls: Int,
            mayServe: Bool,
            behavior: @escaping @Sendable ([TeamInboxMessage]) -> TeamDeliveryOutcome
        ) {
            state = StubTransportState(blockedCalls: blockedCalls)
            servesWorktree = mayServe
            self.behavior = behavior
        }

        var calls: [StubTransportState.Call] { get async { await state.calls } }
        func waitForCallCount(_ count: Int) async { await state.waitForCallCount(count) }
        func release() async { await state.release() }

        func mayServe(_ records: [TeamPresenceRecord]) -> Bool { servesWorktree }

        func deliver(
            _ pending: [TeamInboxMessage],
            to agent: TeamAgentDescriptor,
            team: String,
            worktree: String
        ) async -> TeamDeliveryOutcome {
            await state.record(.init(agentID: agent.id.rawValue, pendingIDs: pending.map(\.id)))
            return behavior(pending)
        }
    }
}
