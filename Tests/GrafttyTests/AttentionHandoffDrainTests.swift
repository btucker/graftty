import Foundation
import Testing
import GrafttyKit
@testable import Graftty

/// A save the test completes by hand, so a drain can be held mid-save.
@MainActor
private final class GatedSave {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var started = 0

    func save() async {
        started += 1
        await withCheckedContinuation { waiters.append($0) }
    }

    func finishAll() {
        let resumed = waiters
        waiters = []
        resumed.forEach { $0.resume() }
    }
}

@MainActor
private func makeHandoff() throws -> (AttentionFileHandoff, URL) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("attention-drain-\(UUID().uuidString)", isDirectory: true)
    let handoff = AttentionFileHandoff(rootDirectory: root)
    try handoff.progress(worktree: "/repo", agentID: "codex-1", runtime: .codex, sessionID: nil)
    return (handoff, root)
}

/// Bounded wait on the main actor.
@MainActor
private func waitUntil(_ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(1))
    }
}

/// REMOTE-23.10 at the app level: the save is now deferred off-main, so the
/// drain must not delete an event file until its result is on disk.
@Suite("Attention handoff drain keeps event files until the state save lands")
@MainActor
struct AttentionHandoffDrainTests {

    @Test func explicitDrainReachesAPermissionBeyondTheFirstBatch() async throws {
        let (handoff, root) = try makeHandoff()
        defer { try? FileManager.default.removeItem(at: root) }
        let request = TeamHookRequest(callerWorktree: "/repo", runtime: .claude, event: .permissionRequest,
            sessionID: "s", paneSessionName: "pane", subagentID: "child")
        for _ in 0..<100 { try handoff.prompt(request) }
        var prompt = request
        prompt.subagentAttentionReason = .permission
        try handoff.prompt(prompt, at: Date().addingTimeInterval(1))
        var sawPermission = false
        let drain = AttentionHandoffDrain(handoff: handoff, apply: { event in
            if case .prompt(let child) = event, child.request.subagentAttentionReason == .permission {
                sawPermission = true
            }
        }, persist: {})
        #expect(await drain.drainAndWait() == .saved)
        #expect(sawPermission)
    }

    @Test func aFailedSaveLeavesTheEventForRetry() async throws {
        let (handoff, root) = try makeHandoff()
        defer { try? FileManager.default.removeItem(at: root) }
        struct DiskFull: Error {}
        let drain = AttentionHandoffDrain(handoff: handoff, apply: { _ in }, persist: { throw DiskFull() })

        #expect(await drain.drain() == false)

        #expect(try handoff.takeActivities { _ in }.count == 1, "the event was deleted although its save failed")
    }

    /// CONTEXT-107: a launch must not bind the caller's turn from a state the failed drain left stale.
    @Test func drainAndWaitReportsAFailedPass() async throws {
        let (handoff, root) = try makeHandoff()
        defer { try? FileManager.default.removeItem(at: root) }
        struct DiskFull: Error {}
        let failing = AttentionHandoffDrain(handoff: handoff, apply: { _ in }, persist: { throw DiskFull() })
        #expect(await failing.drainAndWait() == .saveFailed)
        let working = AttentionHandoffDrain(handoff: handoff, apply: { _ in }, persist: {})
        #expect(await working.drainAndWait() == .saved)
    }

    @Test func drainAndWaitReportsEventsItCouldNotRead() async throws {
        let (handoff, root) = try makeHandoff()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        let drain = AttentionHandoffDrain(handoff: handoff, apply: { _ in }, persist: {})
        #expect(await drain.drainAndWait() == .readFailed)
    }

    /// Its own events arrived after the failed pass had read the folder.
    @Test func aCallerThatJoinsDuringAFailedSaveIsToldItsEventsWereNotRead() async throws {
        let (handoff, root) = try makeHandoff()
        defer { try? FileManager.default.removeItem(at: root) }
        struct DiskFull: Error {}
        let save = GatedSave()
        defer { save.finishAll() }
        var joined = false
        let drain = AttentionHandoffDrain(
            handoff: handoff, applyBatch: { _ in .init(didMutateState: true) },
            persist: { _ in
                await save.save()
                throw DiskFull()
            },
            flushInFlightPersist: { joined = true })
        let first = Task { await drain.drainAndWait() }
        await waitUntil { save.started == 1 }
        try #require(save.started == 1)
        let second = Task { await drain.drainAndWait() }
        await waitUntil { joined }
        try #require(joined)
        save.finishAll()
        #expect(await first.value == .saveFailed)
        #expect(await second.value == .readFailed)
    }

    @Test func aSuccessfulSaveRemovesTheEvent() async throws {
        let (handoff, root) = try makeHandoff()
        defer { try? FileManager.default.removeItem(at: root) }
        var applied = 0
        let drain = AttentionHandoffDrain(handoff: handoff, apply: { _ in applied += 1 }, persist: {})

        await drain.drain()

        #expect(applied == 1)
        #expect(try handoff.takeActivities { _ in }.isEmpty)
    }

    @Test func aDrainRequestedDuringTheSaveDoesNotReapplyTheBatch() async throws {
        let (handoff, root) = try makeHandoff()
        defer { try? FileManager.default.removeItem(at: root) }
        let save = GatedSave()
        var applied = 0
        let drain = AttentionHandoffDrain(handoff: handoff, apply: { _ in applied += 1 }, persist: { await save.save() })

        let first = Task { _ = await drain.drain() }
        await waitUntil { save.started == 1 }
        // The observer fires again (file write or its 1 s timer) mid-save.
        var secondReturned = false
        let second = Task {
            await drain.drain()
            secondReturned = true
        }
        await waitUntil { secondReturned || save.started == 2 }
        save.finishAll()
        await first.value
        save.finishAll()
        await second.value

        #expect(applied == 1, "the batch was applied again while its save was in flight")
    }
    /// An agent launch must see a turn-start file written while another pass was mid-save (CONTEXT-107).
    @Test func drainAndWaitReturnsOnlyAfterTheFollowUpPassApplies() async throws {
        let (handoff, root) = try makeHandoff()
        defer { try? FileManager.default.removeItem(at: root) }
        let save = GatedSave()
        defer { save.finishAll() }
        var applied = 0
        var waiterRegistered = false
        let drain = AttentionHandoffDrain(
            handoff: handoff,
            applyBatch: { events in
                applied += events.count
                return .init(didMutateState: true)
            },
            persist: { _ in await save.save() },
            flushInFlightPersist: { waiterRegistered = true }
        )

        let first = Task { _ = await drain.drain() }
        await waitUntil { save.started == 1 }
        try #require(save.started == 1)
        try handoff.progress(worktree: "/repo", agentID: "codex-2", runtime: .codex, sessionID: nil)
        var waited = false
        let launch = Task {
            let succeeded = await drain.drainAndWait()
            waited = true
            return succeeded
        }
        await waitUntil { waiterRegistered }
        try #require(waiterRegistered)
        #expect(!waited, "the waiter returned while a pass was still saving")
        save.finishAll()
        await waitUntil { save.started == 2 }
        try #require(save.started == 2)
        #expect(!waited, "the waiter returned before the follow-up pass saved")
        #expect(applied == 2)
        save.finishAll()
        await first.value
        #expect(await launch.value == .saved)
        #expect(waited)
        #expect(try handoff.takeActivities { _ in }.isEmpty)
    }

    @Test func batchApplySkipsPersistWhenNoStateChangedAndStillRemovesFiles() async throws {
        let (handoff, root) = try makeHandoff()
        defer { try? FileManager.default.removeItem(at: root) }
        try handoff.progress(worktree: "/repo", agentID: "codex-2", runtime: .codex, sessionID: nil)
        var batches: [[AttentionFileActivityEvent]] = []
        var persistCalls = 0
        var contextFlushes = 0
        let drain = AttentionHandoffDrain(
            handoff: handoff,
            applyBatch: { events in
                batches.append(events)
                return .init(didMutateState: false, enqueuedContextWrites: true)
            },
            persist: { _ in persistCalls += 1 },
            finishContextWrites: { contextFlushes += 1 }
        )

        #expect(await drain.drain() == true)
        #expect(batches.count == 1)
        #expect(batches[0].count == 2)
        #expect(persistCalls == 0, "no-op batch should skip persisting state.json")
        #expect(contextFlushes == 1, "context writes must still flush when state did not mutate")
        #expect(try handoff.takeActivities { _ in }.isEmpty)
    }

    /// REMOTE-23.10: if pass 1 mutates state and fails to persist, pass 2's
    /// idempotent replay (`didMutateState == false`) must still retry persist
    /// before removing the event files.
    @Test func retryAfterFailedPersistStillPersistsBeforeDeletingIdempotentReplay() async throws {
        let (handoff, root) = try makeHandoff()
        defer { try? FileManager.default.removeItem(at: root) }
        struct DiskFull: Error {}
        var applyCount = 0
        var persistCount = 0
        var shouldFail = true
        let drain = AttentionHandoffDrain(
            handoff: handoff,
            applyBatch: { _ in
                applyCount += 1
                // Pass 1 mutates memory; pass 2 replays idempotently as a no-op.
                return .init(didMutateState: applyCount == 1)
            },
            persist: { _ in
                persistCount += 1
                if shouldFail { throw DiskFull() }
            }
        )

        #expect(await drain.drain() == false)
        #expect(persistCount == 1)
        #expect(try handoff.takeActivities { _ in }.count == 1)

        shouldFail = false
        #expect(await drain.drain() == true)
        #expect(persistCount == 2, "retry pass must persist prior unpersisted mutations before deleting files")
        #expect(try handoff.takeActivities { _ in }.isEmpty)
    }

    /// The prompt can end before the retry, and no event says so.
    @Test func aRetryAfterAFailedSaveDoesNotReopenAPrompt() async throws {
        let (handoff, root) = try makeHandoff()
        defer { try? FileManager.default.removeItem(at: root) }
        try handoff.prompt(TeamHookRequest(callerWorktree: "/repo", runtime: .claude, event: .permissionRequest,
            sessionID: "s", paneSessionName: "pane", attentionReason: .permission))
        struct DiskFull: Error {}
        var prompts = 0
        var diskIsFull = true
        let drain = AttentionHandoffDrain(
            handoff: handoff,
            apply: { if case .prompt = $0 { prompts += 1 } },
            persist: { if diskIsFull { throw DiskFull() } })

        #expect(await drain.drainAndWait() == .saveFailed)
        diskIsFull = false
        #expect(await drain.drainAndWait() == .saved)

        #expect(prompts == 1)
        #expect(try handoff.takeActivities { _ in }.isEmpty)
    }

    /// CONTEXT-107: drainAndWait resumes as soon as its pass finishes without
    /// starving behind new observer drain requests arriving during that pass.
    @Test func drainAndWaitResumesAfterItsPassWithoutStarvingBehindLaterDrains() async throws {
        let (handoff, root) = try makeHandoff()
        defer { try? FileManager.default.removeItem(at: root) }
        let save = GatedSave()
        defer { save.finishAll() }
        var urgentFlags: [Bool] = []
        var waiterRegistered = false
        let drain = AttentionHandoffDrain(
            handoff: handoff,
            applyBatch: { _ in .init(didMutateState: true) },
            persist: { urgent in
                urgentFlags.append(urgent)
                await save.save()
            },
            flushInFlightPersist: { waiterRegistered = true }
        )

        let first = Task { _ = await drain.drain() }
        await waitUntil { save.started == 1 }
        try #require(save.started == 1)
        try handoff.progress(worktree: "/repo", agentID: "codex-2", runtime: .codex, sessionID: nil)
        let waiter = Task { await drain.drainAndWait() }
        await waitUntil { waiterRegistered }
        try #require(waiterRegistered)
        save.finishAll()
        await waitUntil { save.started == 2 }
        try #require(save.started == 2)
        // Another background event arrives while pass 2 is saving, scheduling pass 3.
        try handoff.progress(worktree: "/repo", agentID: "codex-3", runtime: .codex, sessionID: nil)
        _ = await drain.drain()
        save.finishAll()
        #expect(await waiter.value == .saved, "waiter should resume once pass 2 finishes, not wait for pass 3")
        await waitUntil { save.started == 3 }
        try #require(save.started == 3)
        save.finishAll()
        await first.value
        #expect(urgentFlags == [false, true, false])
    }
}
