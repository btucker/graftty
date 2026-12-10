import Foundation
import GrafttyProtocol
import NIOConcurrencyHelpers

/// Keeps one observable store across pane-only channel renewals. Each generation
/// has its own store and queue. Its drain must finish before the next generation
/// can publish, so late frames and closes cannot affect the replacement.
final class RenewingPanesStateDriver: PanesStateSubscriptionDriver, SidebarSnapshotProviding, PanesStateRevisionProviding, PanesStateV3SessionControlling, PanesStateResourcesConfigurable, @unchecked Sendable {
    typealias MakeFeed = @Sendable (AsyncStream<PanesStateMessage>.Continuation) async throws -> WorktreePanesStore

    private struct Feed: Sendable {
        let store: WorktreePanesStore
        let frames: AsyncStream<PanesStateMessage>
    }

    private enum Outcome: Sendable { case renew, ended, cancelled }
    private enum HealthError: Error { case renewalDue, initialSnapshotTimedOut, channelClosed, keepaliveTimedOut }

    private let health: PanesStateHealthPolicy
    private let makeFeed: MakeFeed
    private let lock = NIOLock()
    private var started = false
    private var stopReason: String?
    private var replacingFeed = false
    private var task: Task<Void, Never>?
    private var activeStore: WorktreePanesStore?
    private var onSnapshot: PanesStateChannelClient.OnSnapshot = { _ in }
    private var onResources: PanesStateChannelClient.OnResources = { _ in }
    private var onClosed: PanesStateChannelClient.OnClosed = { _ in }
    private var sidebar: SidebarSnapshot?
    private var revision: String?
    private var latestDirectDeviceIDs: [RemoteDeviceID]?

    var sidebarSnapshot: SidebarSnapshot? { lock.withLock { sidebar } }
    var currentRevision: String? { lock.withLock { revision } }
    var observedCloseReason: String? {
        lock.withLock { stopReason ?? (replacingFeed ? nil : activeStore?.observedCloseReason) }
    }

    init(health: PanesStateHealthPolicy, makeFeed: @escaping MakeFeed) {
        self.health = health
        self.makeFeed = makeFeed
    }

    func setCallbacks(onSnapshot: @escaping PanesStateChannelClient.OnSnapshot,
                      onClosed: @escaping PanesStateChannelClient.OnClosed) {
        lock.withLock { self.onSnapshot = onSnapshot; self.onClosed = onClosed }
    }

    func setOnResources(_ onResources: @escaping PanesStateChannelClient.OnResources) {
        lock.withLock { self.onResources = onResources }
    }

    func updateDirectDeviceIDs(_ ids: [RemoteDeviceID]) async {
        let store = lock.withLock { () -> WorktreePanesStore? in
            latestDirectDeviceIDs = ids
            return activeStore
        }
        await store?.updateDirectDeviceIDs(ids)
    }

    func open() async throws {
        try lock.withLock {
            guard !started, stopReason == nil else { throw PanesStateChannelClient.ClientError.channelClosed }
            started = true
        }
        let feed = try await createFeed()
        do { try Task.checkCancellation() }
        catch { await feed.store.unsubscribe(); throw error }
        let accepted = lock.withLock {
            guard stopReason == nil else { return false }
            task = Task { await self.run(feed) }
            return true
        }
        if !accepted {
            await feed.store.unsubscribe()
            throw PanesStateChannelClient.ClientError.channelClosed
        }
    }

    func close() {
        let task = lock.withLock {
            stopReason = stopReason ?? "unsubscribed"
            defer { self.task = nil }
            return self.task
        }
        task?.cancel()
    }

    func shutdown() async {
        close()
        let store = lock.withLock { activeStore }
        await store?.unsubscribe()
    }

    private func createFeed() async throws -> Feed {
        let (frames, continuation) = AsyncStream<PanesStateMessage>.makeStream()
        do {
            let store = try await makeFeed(continuation)
            let (accepted, replayDirectIDs) = lock.withLock { () -> (Bool, [RemoteDeviceID]?) in
                guard stopReason == nil, !Task.isCancelled else { return (false, nil) }
                activeStore = store
                replacingFeed = false
                return (true, latestDirectDeviceIDs)
            }
            guard accepted else { await store.unsubscribe(); throw CancellationError() }
            if let replayDirectIDs {
                await store.updateDirectDeviceIDs(replayDirectIDs)
            }
            return Feed(store: store, frames: frames)
        } catch { continuation.finish(); throw error }
    }

    private func run(_ initial: Feed) async {
        var feed = initial
        do {
            switch try await feed.store.waitForFirstSnapshot(deadline: health.initialSnapshot) {
            case .received: break
            case .closed: throw HealthError.channelClosed
            case .timedOut: throw HealthError.initialSnapshotTimedOut
            }
            while !Task.isCancelled {
                let usesKeepalive = await feed.store.supportsKeepalive
                let outcome = await relay(feed, usesKeepalive: usesKeepalive)
                // The old drain has finished, including any awaited owner
                // callback. Close its channel before installing another.
                if case .renew = outcome {
                    // Keep the store for shutdown while excluding its
                    // intentional close from the enclosing open decision.
                    lock.withLock { replacingFeed = true }
                }
                await feed.store.unsubscribe()
                try Task.checkCancellation()
                guard case .renew = outcome else { throw HealthError.channelClosed }
                feed = try await renewedFeed()
            }
            await feed.store.unsubscribe()
        } catch {
            // A replacement may have opened just as its deadline won. It
            // may not yet be assigned to `feed`, but still needs teardown.
            let active = lock.withLock { activeStore }
            await active?.unsubscribe()
            if !Task.isCancelled { await fail(error) }
        }
    }

    private func relay(_ feed: Feed, usesKeepalive: Bool) async -> Outcome {
        await withTaskGroup(of: Outcome.self) { group in
            group.addTask {
                for await frame in feed.frames {
                    guard !Task.isCancelled else { return .cancelled }
                    switch frame {
                    case let .snapshot(rows, sidebar, rev):
                        let callback = self.lock.withLock { () -> PanesStateChannelClient.OnSnapshot? in
                            guard self.stopReason == nil else { return nil }
                            self.sidebar = sidebar
                            self.revision = rev
                            return self.onSnapshot
                        }
                        guard let callback else { return .cancelled }
                        await callback(rows)
                    case .resources(let sample):
                        let callback = self.lock.withLock { () -> PanesStateChannelClient.OnResources? in
                            guard self.stopReason == nil else { return nil }
                            if var current = self.sidebar {
                                current.hostResources = sample.isValid ? sample : nil
                                self.sidebar = current
                            }
                            return self.onResources
                        }
                        guard let callback else { return .cancelled }
                        await callback(sample)
                    case .ping, .pong, .hello, .delta, .resyncRequired:
                        break
                    }
                }
                return .ended
            }
            if usesKeepalive {
                // Keep the compressed channel alive with 15-byte ping/pong probes
                // instead of tearing down and re-downloading full snapshots every 60s.
                group.addTask {
                    while !Task.isCancelled {
                        do {
                            try await SSHReplyWaiter<Void>().wait(
                                scheduleTimeout: self.health.keepalive.schedule,
                                timeoutError: HealthError.renewalDue, onAbort: {}, start: {})
                        } catch HealthError.renewalDue {
                            do {
                                try await feed.store.ping(deadline: self.health.keepaliveReply)
                            } catch {
                                return .ended
                            }
                        } catch {
                            return .cancelled
                        }
                    }
                    return .cancelled
                }
            } else {
                group.addTask {
                    do {
                        try await SSHReplyWaiter<Void>().wait(
                            scheduleTimeout: self.health.renewal.schedule,
                            timeoutError: HealthError.renewalDue, onAbort: {}, start: {})
                        return .renew
                    } catch HealthError.renewalDue { return .renew }
                    catch { return .cancelled }
                }
            }
            let outcome = await group.next() ?? .cancelled
            group.cancelAll()
            return outcome
        }
    }

    /// One deadline covers replacement channel creation, V2→V1 negotiation,
    /// and its first snapshot. Thus a previously healthy feed converges or
    /// fails within `renewal` + `initialSnapshot` (60 + 30 seconds) of its
    /// previous fresh initial snapshot,
    /// including channel creation and negotiation. Uses Swift's clock, including over WebRTC.
    private func renewedFeed() async throws -> Feed {
        try await withThrowingTaskGroup(of: Feed.self) { group in
            group.addTask {
                let feed = try await self.createFeed()
                do {
                    // The sibling owns the end-to-end deadline. This wait
                    // only needs snapshot, close, and cancellation signals.
                    let outcome = try await feed.store.waitForFirstSnapshot(deadline: ReplyDeadline { _ in {} })
                    try Task.checkCancellation()
                    guard outcome == .received else { throw HealthError.channelClosed }
                    return feed
                } catch {
                    await feed.store.unsubscribe()
                    throw error
                }
            }
            group.addTask {
                try await SSHReplyWaiter<Feed>().wait(
                    scheduleTimeout: self.health.initialSnapshot.schedule,
                    timeoutError: HealthError.initialSnapshotTimedOut, onAbort: {}, start: {})
            }
            defer { group.cancelAll() }
            guard let feed = try await group.next() else { throw HealthError.channelClosed }
            return feed
        }
    }

    private func fail(_ error: any Error) async {
        let reason: String
        switch error {
        case HealthError.initialSnapshotTimedOut: reason = "panes-state initial snapshot timed out"
        case HealthError.channelClosed: reason = "panes-state channel closed"
        default: reason = "panes-state renewal failed: \(error)"
        }
        let callback = lock.withLock { () -> PanesStateChannelClient.OnClosed? in
            guard stopReason == nil else { return nil }
            stopReason = reason
            task = nil
            return onClosed
        }
        await callback?(reason)
    }
}
