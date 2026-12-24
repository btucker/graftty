import Foundation
import AppKit
import Testing
@testable import Graftty

/// Liveness regression tests for `PollingTicker`. The original
/// failure mode was the loop firing one initial tick and then
/// stalling forever — only the on-demand `refresh()` path produced
/// fresh data, observable as "PR / stats status only updates when I
/// click on a worktree tab". `PR-7.13` / `PR-7.14` covered tickers
/// that were alive but failing; this suite covers the case where
/// the ticker itself stops running.
@MainActor
@Suite("""
PollingTicker liveness

@spec PR-8.10: While a ticker is eligible to poll, it shall continue firing on the cadence for the current memory pressure level and run a requested refresh without waiting for the interval to expire.
""", .serialized)
struct PollingTickerTests {

    @Test("@spec MEM-1.11: While macOS reports warning memory pressure, background pollers shall schedule periodic ticks at four times their normal interval. While pressure is critical, they shall pause except for lifecycle reconciliation, which shall run at sixteen times its normal interval.")
    func pressureChangesDeadlinesRelativeToTheLastCompletedTick() {
        let pressure = MacMemoryPressure()
        let background = PollingTicker(interval: .seconds(2), pressure: pressure)
        let lifecycle = PollingTicker(interval: .seconds(2), pressure: pressure, criticalBehavior: .reconcile)
        let lastTick = ContinuousClock.now
        let now = lastTick.advanced(by: .seconds(1))

        pressure.update(.warning)
        #expect(background.delayUntilTick(after: lastTick, now: now) == .seconds(7))
        #expect(lifecycle.delayUntilTick(after: lastTick, now: now) == .seconds(7))
        background.pulse()
        #expect(background.delayUntilTick(after: lastTick, now: now) == .zero)
        pressure.update(.critical)
        background.pulse()
        #expect(background.delayUntilTick(after: lastTick, now: now) == nil)
        #expect(lifecycle.delayUntilTick(after: lastTick, now: now) == .seconds(31))
        pressure.update(.normal)
        #expect(lifecycle.delayUntilTick(after: lastTick, now: now) == .seconds(1))
        #expect(background.delayUntilTick(after: lastTick, now: now) == .zero)
    }

    @Test("@spec MEM-1.12: When macOS memory pressure returns to normal, a paused background poller shall resume on its normal cadence without an external refresh.")
    func recoveryWakesPausedTicker() async throws {
        let pressure = MacMemoryPressure()
        pressure.update(.critical)
        let ticker = PollingTicker(interval: .seconds(3600), pressure: pressure)
        var ticks = 0
        ticker.start {
            #expect(pressure.level == .normal)
            ticks += 1
        }
        defer { ticker.stop() }
        try await Task.sleep(for: .milliseconds(20))
        #expect(ticks == 0)
        pressure.update(.normal)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while ticks == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(ticks == 1)
    }

    @Test("@spec CLOUD-1.37: The Mac shall check cloud connections every 30 seconds while active and every 2 minutes otherwise.")
    func cloudAgentCadence() {
        for (isActive, expected) in [(true, Duration.seconds(30)), (false, .seconds(120))] {
            let ticker = PollingTicker.cloudAgents(pressure: MacMemoryPressure(), isActive: { isActive })
            ticker.start {}
            defer { ticker.stop() }
            let last = ContinuousClock.now
            #expect(ticker.delayUntilTick(after: last, now: last) == expected)
        }
    }

    @Test("@spec DIVERGE-4.8: While the Mac is inactive and memory pressure is below critical, the application shall continue polling divergence stats.")
    func statsTickerBacksOffWhenInactiveAndWakesPromptlyForActiveOrPairedDevice() async throws {
        let pressure = MacMemoryPressure()
        let center = NotificationCenter()
        let observerActivity = PortScanObserverTracker()
        let ticker = PollingTicker(
            interval: .seconds(5),
            inactiveInterval: .seconds(15),
            pressure: pressure,
            notificationCenter: center,
            initialIsActive: { true },
            pauseWhenInactive: { false },
            keepActiveCadence: { observerActivity.hasRemoteObservers }
        )
        observerActivity.addObserver { [weak ticker] _ in
            ticker?.reevaluatePauseState()
        }
        var ticks = 0
        ticker.start { ticks += 1 }
        defer { ticker.stop() }

        let lastTick = ContinuousClock.now
        let atThreeSeconds = lastTick.advanced(by: .seconds(3))
        let atSixSeconds = lastTick.advanced(by: .seconds(6))

        // Active Mac uses the 5-second cadence.
        #expect(ticker.delayUntilTick(after: lastTick, now: atThreeSeconds) == .seconds(2))

        // Inactive Mac without a paired device keeps polling (not paused),
        // backing off to the 15-second inactive cadence.
        center.post(name: NSApplication.didResignActiveNotification, object: nil)
        try await Task.sleep(for: .milliseconds(30))
        #expect(ticker.delayUntilTick(after: lastTick, now: atThreeSeconds) == .seconds(12))
        #expect(ticker.delayUntilTick(after: lastTick, now: atSixSeconds) == .seconds(9))

        // Warning memory pressure still scales the inactive cadence by 4x; critical pauses.
        pressure.update(.warning)
        #expect(ticker.delayUntilTick(after: lastTick, now: atSixSeconds) == .seconds(54))
        pressure.update(.critical)
        #expect(ticker.delayUntilTick(after: lastTick, now: atSixSeconds) == nil)
        pressure.update(.normal)

        // When a paired device / remote observer connects while inactive,
        // cadence returns to 5s immediately (0 delay once >= 5s has elapsed).
        observerActivity.setPanesFeedSubscribers(feed: .local, count: 1)
        #expect(ticker.delayUntilTick(after: lastTick, now: atThreeSeconds) == .seconds(2))
        #expect(ticker.delayUntilTick(after: lastTick, now: atSixSeconds) == .zero)

        // Disconnecting the paired device restores the 15s inactive backoff.
        observerActivity.setPanesFeedSubscribers(feed: .local, count: 0)
        #expect(ticker.delayUntilTick(after: lastTick, now: atSixSeconds) == .seconds(9))

        // Returning to active wakes immediately when >= 5s elapsed since lastTick.
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await Task.sleep(for: .milliseconds(30))
        #expect(ticker.delayUntilTick(after: lastTick, now: atSixSeconds) == .zero)

        // Starting while the app is already inactive immediately uses the 15s cadence.
        let backgroundTicker = PollingTicker(
            interval: .seconds(5),
            inactiveInterval: .seconds(15),
            pressure: pressure,
            notificationCenter: center,
            initialIsActive: { false },
            pauseWhenInactive: { false },
            keepActiveCadence: { false }
        )
        backgroundTicker.start {}
        defer { backgroundTicker.stop() }
        #expect(backgroundTicker.delayUntilTick(after: lastTick, now: atThreeSeconds) == .seconds(12))
    }

    @Test("@spec AGENT-2.11: While the Mac application is inactive and memory pressure is below critical, the application shall continue polling provider activity so Mobile receives current Working status.")
    func agentActivityContinuesWhileMacIsInactive() async throws {
        let ticker = PollingTicker.agentLiveness(interval: .milliseconds(20), pressure: MacMemoryPressure())
        var ticks = 0
        ticker.start { ticks += 1 }
        defer {
            ticker.stop()
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        }
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: nil)
        // Let the notification's actor hop and any initial tick finish.
        try await Task.sleep(for: .milliseconds(100))
        let before = ticks
        let deadline = Date().addingTimeInterval(60)
        while ticks == before && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(ticks > before, "Agent activity must refresh after the Mac becomes inactive")
    }

    /// Multiple ticks must fire over time without external pulses —
    /// the loop has to keep itself alive between sleep cycles.
    @Test
    func tickFiresMultipleTimesWithoutPulse() async throws {
        let counter = TickCounter()
        let ticker = PollingTicker(
            interval: .milliseconds(40),
            pressure: MacMemoryPressure(),
            pauseWhenInactive: { false }
        )
        ticker.start { await counter.increment() }
        defer { ticker.stop() }

        // Liveness, not cadence: ≥2 falsifies the "fires once then
        // stalls forever" regression. Strict cadence isn't asserted —
        // a loaded scheduler can stretch any specific tick budget.
        //
        // 60s deadline: the test was previously calibrated to 10s,
        // which proved too tight under CI parallelism — observed
        // counts of exactly 1 on macos-26 indicate the loop fires
        // and then gets scheduler-starved by parallel @MainActor
        // suites, NOT that it's deadlocked. Bumping the deadline
        // re-anchors the assertion on actual "stalls forever"
        // semantics; a deadlocked loop will still time out at 60s.
        let deadline = Date().addingTimeInterval(60.0)
        while await counter.value < 2 && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        let count = await counter.value
        #expect(count >= 2, "expected ≥2 ticks within 60s; got \(count) (loop must keep firing between sleep cycles)")
    }

    /// `pulse()` cancels the active sleep and the loop fires the
    /// next tick immediately. Without this, the only way to wake
    /// the ticker early would be to wait for the full interval.
    @Test
    func pulseFiresNextTickEarly() async throws {
        let counter = TickCounter()
        let ticker = PollingTicker(
            // Long enough that an unpulsed second tick can't land
            // within the test window — only `pulse()` can produce one.
            interval: .seconds(5),
            pressure: MacMemoryPressure(),
            pauseWhenInactive: { false }
        )
        ticker.start { await counter.increment() }
        defer { ticker.stop() }

        // Wait for the initial tick to fire and the loop to enter
        // its sleep phase.
        for _ in 0..<50 {
            if await counter.value >= 1 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await counter.value == 1, "initial tick should have fired")

        ticker.pulse()

        // The pulse cancels the in-progress sleep; the next tick
        // should land within a few ms, well under the 5-second
        // interval.
        for _ in 0..<100 {
            if await counter.value >= 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await counter.value >= 2, "pulse should produce a second tick")
    }

    /// Many pulse-and-sleep cycles in succession must not stall the
    /// loop. The previous implementation leaked one pulse-iterator
    /// Task per iteration; the deadlock surfaced after the first
    /// sleep-wins iteration. This test exercises the cycle
    /// sufficiently that any "one-iteration-then-stuck" regression
    /// would fail it.
    @Test
    func surviveManyPulseSleepCycles() async throws {
        let counter = TickCounter()
        let ticker = PollingTicker(
            interval: .milliseconds(50),
            pressure: MacMemoryPressure(),
            pauseWhenInactive: { false }
        )
        ticker.start { await counter.increment() }
        defer { ticker.stop() }

        for _ in 0..<10 {
            try await Task.sleep(for: .milliseconds(15))
            ticker.pulse()
        }

        // Wait a beat for the trailing ticks to land.
        try await Task.sleep(for: .milliseconds(80))

        let count = await counter.value
        #expect(count >= 5, "expected the loop to survive multiple pulse cycles; got \(count) ticks")
    }
}

actor TickCounter {
    private(set) var value: Int = 0
    func increment() { value += 1 }
}
