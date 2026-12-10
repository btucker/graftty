import AppKit
import Combine
import GrafttyKit

/// Tracks whether any paired device or remote viewer is actively observing
/// this Mac's workspace state (panes-state subscriptions or remote terminal
/// attachments), so background pollers can back off while the Mac is inactive
/// without delaying paired-device updates.
@MainActor
final class RemoteObserverActivity {
    private var activeSources: Set<String> = []
    var onChange: (@MainActor (_ hasActiveObserver: Bool) -> Void)?

    var hasActiveObserver: Bool { !activeSources.isEmpty }

    func setActive(_ active: Bool, for source: String) {
        let wasActive = !activeSources.isEmpty
        if active {
            activeSources.insert(source)
        } else {
            activeSources.remove(source)
        }
        let isActive = !activeSources.isEmpty
        if isActive != wasActive {
            onChange?(isActive)
        }
    }
}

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
    private let pauseWhenInactive: @MainActor () -> Bool
    private let keepActiveCadence: @MainActor () -> Bool
    private let isAppActive: @MainActor () -> Bool
    private var timer: DispatchSourceTimer?
    private var tickTask: Task<Void, Never>?
    private var observers = Set<AnyCancellable>()
    private var isInactive = false
    private var paused = false
    private var pulseRequested = false
    private var lastTick: ContinuousClock.Instant?

    init(
        interval: Duration,
        inactiveInterval: Duration? = nil,
        pressure: MacMemoryPressure? = nil,
        criticalBehavior: CriticalBehavior = .pause,
        pauseWhenInactive: @MainActor @escaping () -> Bool = { true },
        keepActiveCadence: @MainActor @escaping () -> Bool = { false },
        isAppActive: @MainActor @escaping () -> Bool = { !(NSApp?.isRunning == true && NSApp?.isActive == false) }
    ) {
        self.interval = interval
        self.inactiveInterval = inactiveInterval
        self.pressure = pressure ?? .shared
        self.criticalBehavior = criticalBehavior
        self.pauseWhenInactive = pauseWhenInactive
        self.keepActiveCadence = keepActiveCadence
        self.isAppActive = isAppActive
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
        isInactive = !isAppActive()
        paused = isInactive && pauseWhenInactive()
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
        isInactive = false
        paused = false
    }

    func pulse() {
        pulseRequested = true
        scheduleNextTick()
    }

    /// Re-evaluates the scheduled deadline after an external cadence input
    /// (such as a paired device connecting or disconnecting) changes.
    func refreshCadence() {
        scheduleNextTick()
    }

    func delayUntilTick(after lastTick: ContinuousClock.Instant?, now: ContinuousClock.Instant = .now) -> Duration? {
        guard !paused else { return nil }
        let baseInterval: Duration
        if isInactive, let inactiveInterval, !keepActiveCadence() {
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
        let center = NotificationCenter.default
        center.publisher(for: NSApplication.didBecomeActiveNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.isInactive = false
                self?.paused = false
                self?.scheduleNextTick()
            }.store(in: &observers)
        center.publisher(for: NSApplication.didResignActiveNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.isInactive = true
                self.paused = self.pauseWhenInactive()
                self.scheduleNextTick()
            }.store(in: &observers)
    }
}
