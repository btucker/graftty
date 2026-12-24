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
    private let inactiveInterval: Duration?
    private let pressure: MacMemoryPressure
    private let criticalBehavior: CriticalBehavior
    private let notificationCenter: NotificationCenter
    private let initialIsActiveProvider: @MainActor () -> Bool
    private let pauseWhenInactive: @MainActor () -> Bool
    private let keepActiveCadence: @MainActor () -> Bool
    private var timer: DispatchSourceTimer?
    private var tickTask: Task<Void, Never>?
    private var observers = Set<AnyCancellable>()
    private var isAppActive: Bool
    private var paused = false
    private var pulseRequested = false
    private var lastTick: ContinuousClock.Instant?

    init(
        interval: Duration,
        inactiveInterval: Duration? = nil,
        pressure: MacMemoryPressure? = nil,
        criticalBehavior: CriticalBehavior = .pause,
        notificationCenter: NotificationCenter = .default,
        initialIsActive: @MainActor @escaping () -> Bool = { true },
        pauseWhenInactive: @MainActor @escaping () -> Bool = { true },
        keepActiveCadence: @MainActor @escaping () -> Bool = { false }
    ) {
        self.interval = interval
        self.inactiveInterval = inactiveInterval
        self.pressure = pressure ?? .shared
        self.criticalBehavior = criticalBehavior
        self.notificationCenter = notificationCenter
        self.initialIsActiveProvider = initialIsActive
        self.isAppActive = initialIsActive()
        self.pauseWhenInactive = pauseWhenInactive
        self.keepActiveCadence = keepActiveCadence
    }

    /// Agent activity also supplies Mobile snapshots while the Mac is inactive.
    static func agentLiveness(interval: Duration = .seconds(2), pressure: MacMemoryPressure? = nil) -> PollingTicker {
        PollingTicker(interval: interval, pressure: pressure, pauseWhenInactive: { false })
    }

    /// Cloud agents keep running while the Mac is inactive, so their list does too, less often.
    static func cloudAgents(pressure: MacMemoryPressure? = nil,
                            isActive: @MainActor @escaping () -> Bool = { NSApp?.isActive ?? true }) -> PollingTicker {
        PollingTicker(interval: .seconds(30), inactiveInterval: .seconds(120), pressure: pressure,
                      initialIsActive: isActive, pauseWhenInactive: { false })
    }

    func start(onTick: @MainActor @escaping () async -> Void) {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        self.timer = timer
        self.isAppActive = initialIsActiveProvider()
        self.paused = !isAppActive && pauseWhenInactive()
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
        isAppActive = initialIsActiveProvider()
    }

    func pulse() {
        pulseRequested = true
        scheduleNextTick()
    }

    /// Re-evaluates `pauseWhenInactive()` and `keepActiveCadence()` against the
    /// current app activation state so external observer transitions (such as a
    /// paired client connecting or disconnecting while the Mac app is inactive)
    /// can wake, pause, or adjust cadence immediately.
    func reevaluatePauseState() {
        paused = !isAppActive && pauseWhenInactive()
        scheduleNextTick()
    }

    func delayUntilTick(after lastTick: ContinuousClock.Instant?, now: ContinuousClock.Instant = .now) -> Duration? {
        guard !paused else { return nil }
        let baseInterval: Duration
        if !isAppActive, let inactiveInterval, !keepActiveCadence() {
            baseInterval = inactiveInterval
        } else {
            baseInterval = interval
        }
        let cadence: Duration
        switch pressure.level {
        case .normal: cadence = baseInterval
        case .warning: cadence = baseInterval * 4
        case .critical:
            guard criticalBehavior == .reconcile else { return nil }
            cadence = baseInterval * 16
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
        let center = notificationCenter
        center.publisher(for: NSApplication.didBecomeActiveNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.isAppActive = true
                self.reevaluatePauseState()
            }.store(in: &observers)
        center.publisher(for: NSApplication.didResignActiveNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.isAppActive = false
                self.reevaluatePauseState()
            }.store(in: &observers)
    }
}
