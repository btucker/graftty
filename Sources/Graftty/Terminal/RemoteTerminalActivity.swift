import Foundation
import GrafttyKit

/// Remote terminal traffic does not count as local UI interaction for App Nap.
/// Hold one `.userInitiatedAllowingIdleSystemSleep` activity while any remote
/// terminal is attached so App Nap and timer coalescing stay off for streaming
/// output and first keystrokes, and layer a five-second `.latencyCritical`
/// burst across interactive events (attach, input, resize, paging, resume) to
/// lift hidden-host CPU throttling without holding `.latencyCritical` while an
/// idle viewer stays open. Keep Mac Awake owns system sleep separately.
final class RemoteTerminalActivity: @unchecked Sendable {
    private let lock = NSLock()
    private let now: () -> ContinuousClock.Instant
    private let begin: (ProcessInfo.ActivityOptions) -> NSObjectProtocol
    private let end: (NSObjectProtocol) -> Void
    private let schedule: (Duration, @escaping @Sendable () -> Void) -> Void
    // The SSH event loops, attachment observers, and expiry callback share this lock.
    private var attachmentToken: NSObjectProtocol?
    private var hasRegistryAttachments = false
    private var sessionAttachmentCount = 0
    private var burstToken: NSObjectProtocol?
    private var deadline: ContinuousClock.Instant = .now

    init(
        now: @escaping () -> ContinuousClock.Instant = { .now },
        begin: @escaping (ProcessInfo.ActivityOptions) -> NSObjectProtocol = { options in
            let reason = options.contains(.latencyCritical)
                ? "Handling remote terminal interaction"
                : "Streaming attached remote terminals"
            return ProcessInfo.processInfo.beginActivity(options: options, reason: reason)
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
        if let burstToken { end(burstToken) }
        if let attachmentToken { end(attachmentToken) }
    }

    /// Queries the registry inside `lock` so out-of-order `attach`/`detach`
    /// callbacks cannot apply a stale snapshot. Lock order is strictly
    /// `RemoteTerminalActivity.lock -> RemoteAttachmentRegistry.lock`.
    func syncRegistryAttachments(_ isActive: () -> Bool) {
        let tokenToEnd: NSObjectProtocol? = lock.withLock {
            hasRegistryAttachments = isActive()
            return reconcileAttachmentLocked()
        }
        if let tokenToEnd { end(tokenToEnd) }
    }

    func record(_ event: RemoteTerminalSessionActivity) {
        switch event {
        case .attached:
            let tokenToEnd: NSObjectProtocol? = lock.withLock {
                sessionAttachmentCount += 1
                return reconcileAttachmentLocked()
            }
            if let tokenToEnd { end(tokenToEnd) }
        case .detached:
            let tokenToEnd: NSObjectProtocol? = lock.withLock {
                sessionAttachmentCount = max(0, sessionAttachmentCount - 1)
                return reconcileAttachmentLocked()
            }
            if let tokenToEnd { end(tokenToEnd) }
        case .interactive:
            recordInput()
        }
    }

    func recordInput() {
        let intervalToSchedule: Duration? = lock.withLock {
            let interval = Duration.seconds(5)
            deadline = now() + interval
            guard burstToken == nil else { return nil }
            // User-initiated activity alone still leaves the hidden host
            // CPU-throttled. Limit the stronger request to the interactive burst.
            burstToken = begin([.userInitiatedAllowingIdleSystemSleep, .latencyCritical])
            return interval
        }
        if let intervalToSchedule {
            schedule(intervalToSchedule) { [weak self] in self?.checkExpiry() }
        }
    }

    private func reconcileAttachmentLocked() -> NSObjectProtocol? {
        let shouldHold = hasRegistryAttachments || sessionAttachmentCount > 0
        if shouldHold {
            if attachmentToken == nil {
                attachmentToken = begin(.userInitiatedAllowingIdleSystemSleep)
            }
            return nil
        }
        let existing = attachmentToken
        attachmentToken = nil
        return existing
    }

    private func checkExpiry() {
        let action: (reschedule: Duration?, endToken: NSObjectProtocol?) = lock.withLock {
            guard let token = burstToken else { return (nil, nil) }
            let remaining = now().duration(to: deadline)
            if remaining > .zero {
                return (remaining, nil)
            }
            self.burstToken = nil
            return (nil, token)
        }
        if let remaining = action.reschedule {
            schedule(remaining) { [weak self] in self?.checkExpiry() }
        }
        if let token = action.endToken {
            end(token)
        }
    }
}
