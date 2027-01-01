import Foundation

/// The clock for a `SidebarStepController` whose pauses end only when the test
/// moves time on, so a slow machine cannot end one early.
@MainActor
public final class ManualStepClock {
    private var time = ContinuousClock.now
    private var presses = 0
    private var startedSleeps = 0
    private var deadlines: [UUID: ContinuousClock.Instant] = [:]

    public init() {}

    /// The controller reads the clock once for each press.
    public func pressTime() -> ContinuousClock.Instant {
        presses += 1
        return time
    }

    /// Gives up after a while, so a sleep nobody ends cannot poll forever.
    public func sleep(for duration: Duration) async throws {
        let id = UUID(), deadline = time + duration, limit = ContinuousClock.now + .seconds(40)
        startedSleeps += 1
        deadlines[id] = deadline
        defer { deadlines[id] = nil }
        while time < deadline {
            guard ContinuousClock.now < limit else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    /// Moves time on, then waits for the sleeps that end by then.
    public func advance(_ milliseconds: Int) async throws {
        // Each press starts two sleeps, one for the pause and one for the hold.
        try await wait { startedSleeps >= presses * 2 }
        time += .milliseconds(milliseconds)
        try await wait { !deadlines.values.contains { $0 <= time } }
        // What follows a sleep runs on the main actor's next turns.
        try await Task.sleep(for: .milliseconds(10))
    }

    private func wait(until condition: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(1)) }
    }
}
