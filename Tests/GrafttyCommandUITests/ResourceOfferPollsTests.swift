import Foundation
@testable import GrafttyCommandUI
import GrafttyProtocol
import Testing

@MainActor
struct ResourceOfferPollsTests {
    @Test("@spec PREVIEW-4.1: While several controls show one worktree's open resources, such as a preview button and a preview window, or each mobile pane's browser button and the worktree preview menu, the application shall poll the host for that worktree's resources once per interval, listing at once when another control appears, and shall stop polling when the last control goes away.", .timeLimit(.minutes(1)))
    func controlsOnOneWorktreeShareOnePoll() async throws {
        let polls = ResourceOfferPolls()
        let sleeper = ManualSleeper()
        var requests = 0
        let fetch: ResourceOfferPolls.Fetch = { requests += 1; return [] }
        let button = Task { await polls.watch("tree", sleep: sleeper.sleep, fetch: fetch) }
        try await waitUntil { polls.snapshot(for: "tree")?.responses == 1 && sleeper.pending == 1 }
        // A control that appears later restarts the poll, so it lists at once.
        let window = Task { await polls.watch("tree", sleep: sleeper.sleep, fetch: fetch) }
        try await waitUntil { polls.snapshot(for: "tree")?.responses == 2 && sleeper.pending == 2 }
        #expect(requests == 2)
        // The replaced poll's sleep ends without fetching; one poll remains.
        sleeper.wake()
        try await waitUntil { polls.snapshot(for: "tree")?.responses == 3 && sleeper.pending == 1 }
        #expect(requests == 3)

        button.cancel()
        sleeper.wake()
        try await waitUntil { polls.snapshot(for: "tree")?.responses == 4 && sleeper.pending == 1 }
        window.cancel()
        try await waitUntil { polls.snapshot(for: "tree") == nil }
        sleeper.wake()
        try await Task.sleep(for: .milliseconds(50))
        #expect(requests == 4)
    }

    @Test("A host that can't list resources stops the shared poll", .timeLimit(.minutes(1)))
    func unsupportedHostStopsPolling() async throws {
        let polls = ResourceOfferPolls()
        let sleeper = ManualSleeper()
        var requests = 0
        let watcher = Task { await polls.watch("tree", sleep: sleeper.sleep, fetch: { requests += 1; return nil }) }
        defer { watcher.cancel() }
        try await waitUntil { requests == 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(sleeper.pending == 0)
        #expect(polls.snapshot(for: "tree") == nil)
    }

    @Test("A listing for one worktree doesn't invalidate controls watching another", .timeLimit(.minutes(1)))
    func listingsInvalidateOnlyTheirOwnWorktree() async throws {
        let polls = ResourceOfferPolls()
        let sleeper = ManualSleeper()
        let first = Task { await polls.watch("a", sleep: sleeper.sleep, fetch: { [] }) }
        let second = Task { await polls.watch("b", sleep: sleeper.sleep, fetch: { [] }) }
        defer { first.cancel(); second.cancel() }
        try await waitUntil { polls.snapshot(for: "a") != nil && polls.snapshot(for: "b") != nil && sleeper.pending == 2 }
        let invalidated = Flag()
        withObservationTracking { _ = polls.snapshot(for: "a") } onChange: { invalidated.set() }
        let before = try #require(polls.snapshot(for: "b")).responses
        sleeper.wake()
        try await waitUntil { (polls.snapshot(for: "b")?.responses ?? 0) > before && (polls.snapshot(for: "a")?.responses ?? 0) > before }
        #expect(invalidated.value, "a's own listing still invalidates it")
        let invalidatedAgain = Flag()
        withObservationTracking { _ = polls.snapshot(for: "a") } onChange: { invalidatedAgain.set() }
        second.cancel()
        try await waitUntil { polls.snapshot(for: "b") == nil }
        #expect(!invalidatedAgain.value, "b's last control leaving doesn't invalidate a")
    }

    @Test("When the control whose fetch the poll uses leaves, the poll continues with a remaining control's fetch", .timeLimit(.minutes(1)))
    func departingControlHandsThePollToARemainingOne() async throws {
        let polls = ResourceOfferPolls()
        let sleeper = ManualSleeper()
        var buttonRequests = 0, windowRequests = 0
        let button = Task { await polls.watch("tree", sleep: sleeper.sleep, fetch: { buttonRequests += 1; return [] }) }
        defer { button.cancel() }
        try await waitUntil { buttonRequests == 1 && sleeper.pending == 1 }
        let window = Task { await polls.watch("tree", sleep: sleeper.sleep, fetch: { windowRequests += 1; return [] }) }
        try await waitUntil { windowRequests == 1 && sleeper.pending == 2 }
        window.cancel()
        // The window's poll stops and the button's fetch lists again at once.
        try await waitUntil { buttonRequests == 2 }
        sleeper.wake()
        try await waitUntil { buttonRequests == 3 }
        #expect(windowRequests == 1)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Condition not met in time")
    }
}

/// Set from an observation callback, which may run off the main actor.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false
    var value: Bool { lock.withLock { isSet } }
    func set() { lock.withLock { isSet = true } }
}

/// Sleeps that last until the test wakes them.
@MainActor
private final class ManualSleeper {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    var pending: Int { continuations.count }

    nonisolated var sleep: ResourceOfferPolls.Sleep {
        { _ in await self.wait() }
    }

    private func wait() async {
        await withCheckedContinuation { continuations.append($0) }
    }

    func wake() {
        let waiting = continuations
        continuations = []
        waiting.forEach { $0.resume() }
    }
}
