import AppKit
import Combine
import GrafttyKit

/// A one-shot GCD timer tracks the next deadline independently of the Swift
/// executor. Only one tick runs at a time, including when a pressure change
/// or an explicit refresh arrives while an asynchronous tick is in flight.
/// @spec PR-8.10
@MainActor
final class PollingTicker: PollingTickerLike {
    enum CriticalBehavior { case pause, reconcile }

    private let interval: Duration
    private let pressure: MacMemoryPressure
    private let criticalBehavior: CriticalBehavior
    private let pauseWhenInactive: @MainActor () -> Bool
    private var timer: DispatchSourceTimer?
    private var tickTask: Task<Void, Never>?
    private var observers = Set<AnyCancellable>()
    private var paused = false
    private var pulseRequested = false
    private var lastTick: ContinuousClock.Instant?

    init(
        interval: Duration,
        pressure: MacMemoryPressure? = nil,
        criticalBehavior: CriticalBehavior = .pause,
        pauseWhenInactive: @MainActor @escaping () -> Bool = { true }
    ) {
        self.interval = interval
        self.pressure = pressure ?? .shared
        self.criticalBehavior = criticalBehavior
        self.pauseWhenInactive = pauseWhenInactive
    }

    /// Agent activity also supplies Mobile snapshots while the Mac is inactive.
    static func agentLiveness(interval: Duration = .seconds(2), pressure: MacMemoryPressure? = nil) -> PollingTicker {
        PollingTicker(interval: interval, pressure: pressure, pauseWhenInactive: { false })
    }

    func start(onTick: @MainActor @escaping () async -> Void) {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        self.timer = timer
        timer.setEventHandler { [weak self, weak timer] in
            guard let self, let timer, self.timer === timer, self.tickTask == nil else { return }
            self.tickTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled else { return }
                // An old deadline can already be on the queue when pressure
                // changes. Check eligibility immediately before starting work.
                if self.delayUntilTick(after: self.lastTick) == .zero {
                    self.pulseRequested = false
                    await onTick()
                    guard !Task.isCancelled else { return }
                    self.lastTick = .now
                }
                self.tickTask = nil
                self.scheduleNextTick()
            }
        }
        installObservers()
        scheduleNextTick()
        timer.activate()
    }

    func stop() {
        timer?.cancel()
        timer = nil
        tickTask?.cancel()
        tickTask = nil
        observers.removeAll()
        lastTick = nil
        pulseRequested = false
        paused = false
    }

    func pulse() {
        pulseRequested = true
        scheduleNextTick()
    }

    func delayUntilTick(after lastTick: ContinuousClock.Instant?, now: ContinuousClock.Instant = .now) -> Duration? {
        guard !paused else { return nil }
        let cadence: Duration
        switch pressure.level {
        case .normal: cadence = interval
        case .warning: cadence = interval * 4
        case .critical:
            guard criticalBehavior == .reconcile else { return nil }
            cadence = interval * 16
        }
        guard let lastTick, !pulseRequested else { return .zero }
        return max(.zero, now.duration(to: lastTick.advanced(by: cadence)))
    }

    private func scheduleNextTick() {
        guard let timer, tickTask == nil else { return }
        guard let delay = delayUntilTick(after: lastTick) else {
            timer.schedule(deadline: .distantFuture)
            return
        }
        let parts = delay.components
        let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        timer.schedule(deadline: .now() + seconds)
    }

    private func installObservers() {
        pressure.changes.removeDuplicates().sink { [weak self] _ in self?.scheduleNextTick() }
            .store(in: &observers)
        let center = NotificationCenter.default
        center.publisher(for: NSApplication.didBecomeActiveNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.paused = false
                self?.scheduleNextTick()
            }.store(in: &observers)
        center.publisher(for: NSApplication.didResignActiveNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.paused = self.pauseWhenInactive()
                self.scheduleNextTick()
            }.store(in: &observers)
    }
}
