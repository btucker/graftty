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
        try await waitUntil { polls.snapshots["tree"]?.responses == 1 && sleeper.pending == 1 }
        // A control that appears later restarts the poll, so it lists at once.
        let window = Task { await polls.watch("tree", sleep: sleeper.sleep, fetch: fetch) }
        try await waitUntil { polls.snapshots["tree"]?.responses == 2 && sleeper.pending == 2 }
        #expect(requests == 2)
        // The replaced poll's sleep ends without fetching; one poll remains.
        sleeper.wake()
        try await waitUntil { polls.snapshots["tree"]?.responses == 3 && sleeper.pending == 1 }
        #expect(requests == 3)

        button.cancel()
        sleeper.wake()
        try await waitUntil { polls.snapshots["tree"]?.responses == 4 && sleeper.pending == 1 }
        window.cancel()
        try await waitUntil { polls.snapshots["tree"] == nil }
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
        #expect(polls.snapshots["tree"] == nil)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Condition not met in time")
    }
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
