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
    }

    private let webLeaseDuration: Duration
    private let clock: () -> ContinuousClock.Instant
    private var panesFeedCounts: [PanesFeed: Int] = [:]
    private var activeRemotePeerCount = 0
    private var hasRemoteAttachments = false
    private var webPanesLeaseUntil: ContinuousClock.Instant?
    private var webLeaseExpiryTask: Task<Void, Never>?
    private var lastPublishedPresence = false

    var onChange: (@MainActor (Bool) -> Void)?

    init(
        webLeaseDuration: Duration = .seconds(30),
        clock: @escaping () -> ContinuousClock.Instant = { .now }
    ) {
        self.webLeaseDuration = webLeaseDuration
        self.clock = clock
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

    func recordWebPanesPoll(scheduleExpiry: Bool = true) {
        let deadline = clock().advanced(by: webLeaseDuration)
        webPanesLeaseUntil = deadline
        notifyIfChanged()
        webLeaseExpiryTask?.cancel()
        guard scheduleExpiry else {
            webLeaseExpiryTask = nil
            return
        }
        let duration = webLeaseDuration
        webLeaseExpiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.refreshWebLeaseExpiration()
        }
    }

    func refreshWebLeaseExpiration() {
        if let deadline = webPanesLeaseUntil, clock() >= deadline {
            webPanesLeaseUntil = nil
            webLeaseExpiryTask = nil
        }
        notifyIfChanged()
    }

    private func notifyIfChanged() {
        let current = hasRemoteObservers
        guard current != lastPublishedPresence else { return }
        lastPublishedPresence = current
        onChange?(current)
    }

    deinit {
        webLeaseExpiryTask?.cancel()
    }
}
