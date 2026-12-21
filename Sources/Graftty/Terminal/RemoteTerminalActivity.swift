import Foundation

/// Remote keystrokes don't count as local UI interaction for App Nap.
/// Share one activity across panes and let it expire even if a viewer
/// stays attached indefinitely. Keep Mac Awake owns system sleep separately.
final class RemoteTerminalActivity: @unchecked Sendable {
    private let lock = NSLock()
    private let now: () -> ContinuousClock.Instant
    private let begin: (ProcessInfo.ActivityOptions) -> NSObjectProtocol
    private let end: (NSObjectProtocol) -> Void
    private let schedule: (Duration, @escaping @Sendable () -> Void) -> Void
    // The SSH input writers and the expiry callback share this lock.
    private var token: NSObjectProtocol?
    private var deadline: ContinuousClock.Instant = .now

    init(
        now: @escaping () -> ContinuousClock.Instant = { .now },
        begin: @escaping (ProcessInfo.ActivityOptions) -> NSObjectProtocol = {
            ProcessInfo.processInfo.beginActivity(options: $0, reason: "Handling remote terminal input")
        },
        end: @escaping (NSObjectProtocol) -> Void = { ProcessInfo.processInfo.endActivity($0) },
        schedule: @escaping (Duration, @escaping @Sendable () -> Void) -> Void = { delay, check in
            Task {
                try? await Task.sleep(for: delay)
                check()
            }
        }
    ) {
        self.now = now
        self.begin = begin
        self.end = end
        self.schedule = schedule
    }

    deinit {
        if let token { end(token) }
    }

    func recordInput() {
        lock.withLock {
            let interval = Duration.seconds(5)
            deadline = now() + interval
            guard token == nil else { return }
            // User-initiated activity alone still leaves the hidden host
            // CPU-throttled. Limit the stronger request to the input burst.
            token = begin([.userInitiatedAllowingIdleSystemSleep, .latencyCritical])
            schedule(interval) { [weak self] in self?.checkExpiry() }
        }
    }

    private func checkExpiry() {
        lock.withLock {
            guard let token else { return }
            let remaining = now().duration(to: deadline)
            if remaining > .zero {
                schedule(remaining) { [weak self] in self?.checkExpiry() }
            } else {
                end(token)
                self.token = nil
            }
        }
    }
}
