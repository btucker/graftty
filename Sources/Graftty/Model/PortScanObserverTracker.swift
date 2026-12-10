import Foundation

/// Tracks whether any remote or paired client is observing Mac worktree ports
/// (SSH/Tailcat `panes-state` subscribers, authenticated remote peers, attached
/// remote terminals, or active Web Access `/worktrees/panes` pollers).
///
/// While the Mac app is inactive and `hasRemoteObservers` is `false`,
/// `portsTicker` pauses instead of waking every 2 seconds for zero observers.
@MainActor
final class PortScanObserverTracker {
    enum PanesFeed: Hashable {
        case local
        case relayed
        case relayedV3
    }

    private let webLeaseDuration: Duration
    private let clock: () -> ContinuousClock.Instant
    private let sleep: @Sendable (Duration) async throws -> Void
    private var panesFeedCounts: [PanesFeed: Int] = [:]
    private var activeRemotePeerCount = 0
    private var hasRemoteAttachments = false
    private var webPanesLeaseUntil: ContinuousClock.Instant?
    private var webLeaseExpiryTask: Task<Void, Never>?
    private var lastPublishedPresence = false

    var onChange: (@MainActor (Bool) -> Void)?
    private var observers: [@MainActor (Bool) -> Void] = []

    func addObserver(_ observer: @escaping @MainActor (Bool) -> Void) {
        observers.append(observer)
    }

    init(
        webLeaseDuration: Duration = .seconds(30),
        clock: @escaping () -> ContinuousClock.Instant = { .now },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.webLeaseDuration = webLeaseDuration
        self.clock = clock
        self.sleep = sleep
    }

    var hasRemoteObservers: Bool {
        panesFeedCounts.values.contains { $0 > 0 }
            || activeRemotePeerCount > 0
            || hasRemoteAttachments
            || (webPanesLeaseUntil.map { clock() < $0 } ?? false)
    }

    func setPanesFeedSubscribers(feed: PanesFeed, count: Int) {
        panesFeedCounts[feed] = max(0, count)
        notifyIfChanged()
    }

    func setActiveRemotePeerCount(_ count: Int) {
        activeRemotePeerCount = max(0, count)
        notifyIfChanged()
    }

    func setHasRemoteAttachments(_ attached: Bool) {
        hasRemoteAttachments = attached
        notifyIfChanged()
    }

    func recordWebPanesPoll() {
        webPanesLeaseUntil = clock().advanced(by: webLeaseDuration)
        notifyIfChanged()
        guard webLeaseExpiryTask == nil else { return }
        let sleep = self.sleep
        webLeaseExpiryTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled, let deadline = self.webPanesLeaseUntil {
                let remaining = self.clock().duration(to: deadline)
                if remaining <= .zero {
                    self.webPanesLeaseUntil = nil
                    self.webLeaseExpiryTask = nil
                    self.notifyIfChanged()
                    return
                }
                try? await sleep(remaining)
            }
            if let self {
                self.webLeaseExpiryTask = nil
                self.notifyIfChanged()
            }
        }
    }

    private func notifyIfChanged() {
        let current = hasRemoteObservers
        guard current != lastPublishedPresence else { return }
        lastPublishedPresence = current
        onChange?(current)
        for observer in observers {
            observer(current)
        }
    }

    deinit {
        webLeaseExpiryTask?.cancel()
    }
}
