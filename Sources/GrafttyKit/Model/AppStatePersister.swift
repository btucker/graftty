import Foundation

/// @spec PERSIST-2.3
/// When `AppState` changes, the application shall coalesce the changes into
/// one `state.json` write that runs off the main thread no later than the
/// save delay after the first unsaved change.
///
/// Single owner of `state.json` writes for the app. Callers hand it the
/// current state on every mutation; the first unsaved mark arms a trailing
/// timer and later marks only replace the pending snapshot, so a steady
/// stream of mutations still saves once per delay instead of starving.
///
/// Every write (timer, `flushNow`, termination) goes through one serial
/// queue, so snapshots reach disk in the order they were taken and an older
/// snapshot can never land after a newer one (PERSIST-2.4). A dedicated
/// queue rather than `OffMainIO`: that queue serializes team-inbox work that
/// can block on an inter-process lock, which would delay saves behind it.
@MainActor
public final class AppStatePersister {
    public typealias Write = @Sendable (AppState) throws -> Void
    /// Runs `action` on the main actor after `delay`; returns a cancel handle.
    public typealias Schedule = @MainActor @Sendable (
        _ delay: Duration,
        _ action: @escaping @MainActor () -> Void
    ) -> @MainActor () -> Void

    public nonisolated static let defaultDelay: Duration = .seconds(1)

    private let delay: Duration
    private let write: Write
    private let schedule: Schedule
    private let queue = DispatchQueue(label: "com.graftty.app-state-persister", qos: .utility)
    private let snapshots = Snapshots()
    private var cancelTimer: (@MainActor () -> Void)?

    /// @spec PERSIST-2.8
    /// When `AppState` is marked for saving, the application shall notify the
    /// registered change observer on every mark, whether or not a window is
    /// open.
    ///
    /// Called on every `markDirty`, with or without a window, so it is a
    /// window-independent change signal for paths that mark the persister.
    public var onMarkDirty: (@MainActor () -> Void)?

    public convenience init(directory: URL, delay: Duration = AppStatePersister.defaultDelay) {
        let historySync = WorktreeHistorySyncCache()
        self.init(delay: delay, write: { try $0.save(to: directory, historySync: historySync) })
    }

    public init(
        delay: Duration = AppStatePersister.defaultDelay,
        write: @escaping Write,
        schedule: @escaping Schedule = AppStatePersister.taskSchedule
    ) {
        self.delay = delay
        self.write = write
        self.schedule = schedule
    }

    deinit {
        snapshots.cancelWaiters()
    }

    public nonisolated static let taskSchedule: Schedule = { delay, action in
        let task = Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            action()
        }
        return { task.cancel() }
    }

    /// Record `state` as the newest unsaved snapshot.
    public func markDirty(_ state: AppState) {
        snapshots.replace(with: state)
        onMarkDirty?()
        guard cancelTimer == nil else { return }
        cancelTimer = schedule(delay) { [weak self] in
            guard let self else { return }
            self.cancelTimer = nil
            guard snapshots.claimTimerWrite() else { return }
            self.queue.async { [write, snapshots] in
                try? snapshots.persistLatest(using: write, retryFailed: false)
            }
        }
    }

    /// @spec PERSIST-2.15
    /// When a caller waits for the next coalesced `AppState` save, the
    /// application shall preserve the armed debounce timer, resume once that
    /// snapshot or a newer one is durably written, and propagate any write
    /// failure.
    ///
    /// Unlike `flushNow()`, this does not cancel the armed debounce timer, so
    /// high-frequency handoff drains preserve REMOTE-23.10 durability while
    /// still coalescing writes across the save window.
    public func waitForNextSave() async throws {
        let timerIsArmed = cancelTimer != nil
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            switch snapshots.registerWaiter(continuation: continuation, timerIsArmed: timerIsArmed) {
            case .resumeImmediately:
                continuation.resume()
            case .wait:
                break
            case .dispatchRetry:
                queue.async { [write, snapshots] in
                    _ = try? snapshots.persistLatest(using: write, retryFailed: true)
                }
            }
        }
    }

    /// @spec PERSIST-2.5
    /// When a request launches an agent whose CLI hooks read `state.json`,
    /// the application shall write every marked state change to disk before
    /// replying.
    ///
    /// Writes the newest marked snapshot now, after any write already in
    /// flight, and returns once it is on disk. With nothing new pending it
    /// still waits for the in-flight write and retries it if it failed, so a
    /// successful return always means the newest marked state is on disk.
    public func flushNow() async throws {
        cancelScheduledSave()
        snapshots.beginDirectJob()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [write, snapshots] in
                continuation.resume(with: Result { try snapshots.persistLatest(using: write) })
            }
        }
    }

    /// @spec PERSIST-2.6
    /// When the application terminates, it shall synchronously write the
    /// newest state after any in-flight write completes, so quitting never
    /// loses the last change.
    ///
    /// Blocks the caller. Reserved for `applicationWillTerminate` and the
    /// rare request paths that must not suspend before replying.
    public func flushSynchronously() throws {
        cancelScheduledSave()
        snapshots.beginDirectJob()
        try queue.sync { [write, snapshots] in
            try snapshots.persistLatest(using: write)
        }
    }

    private func cancelScheduledSave() {
        cancelTimer?()
        cancelTimer = nil
    }
}

/// Queue jobs carry no snapshot. Even a job submitted before a burst takes
/// the latest value when the serial writer is ready for it.
private final class Snapshots: @unchecked Sendable {
    enum WaiterAction {
        case resumeImmediately
        case wait
        case dispatchRetry
    }

    private let lock = NSLock()
    private var pending: AppState?
    private var dirtyGeneration: UInt64 = 0
    private var completedGeneration: UInt64 = 0
    private var hasFailedWrite = false
    private var timerWriteQueued = false
    private var queuedOrActiveJobs = 0
    private var waiters: [(targetGeneration: UInt64, continuation: CheckedContinuation<Void, Error>)] = []
    // Only the serial writer accesses these two snapshots.
    private var failed: AppState?
    private var saved: AppState?

    func replace(with state: AppState) {
        lock.withLock {
            dirtyGeneration &+= 1
            pending = state
        }
    }

    func claimTimerWrite() -> Bool {
        lock.withLock {
            guard pending != nil, !timerWriteQueued else { return false }
            timerWriteQueued = true
            queuedOrActiveJobs += 1
            return true
        }
    }

    func beginDirectJob() {
        lock.withLock { queuedOrActiveJobs += 1 }
    }

    func registerWaiter(
        continuation: CheckedContinuation<Void, Error>,
        timerIsArmed: Bool
    ) -> WaiterAction {
        lock.withLock {
            let target = dirtyGeneration
            if pending == nil, queuedOrActiveJobs == 0, !hasFailedWrite, completedGeneration >= target {
                return .resumeImmediately
            }
            waiters.append((target, continuation))
            if (timerIsArmed && pending != nil) || queuedOrActiveJobs > 0 {
                return .wait
            }
            queuedOrActiveJobs += 1
            return .dispatchRetry
        }
    }

    func cancelWaiters() {
        let pendingWaiters = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            let current = waiters.map(\.continuation)
            waiters = []
            return current
        }
        for continuation in pendingWaiters {
            continuation.resume(throwing: CancellationError())
        }
    }

    func persistLatest(using write: AppStatePersister.Write, retryFailed: Bool = true) throws {
        var shouldRetryFailed = retryFailed
        while true {
            let (newest, claimedGeneration, hasWaiters) = lock.withLock { () -> (AppState?, UInt64, Bool) in
                if !retryFailed { timerWriteQueued = false }
                let snapshot = pending
                pending = nil
                return (snapshot, dirtyGeneration, !waiters.isEmpty)
            }
            var writeError: (any Error)?
            let target = newest ?? ((shouldRetryFailed || hasWaiters) ? failed : nil)
            if let target {
                // A failed publication can throw after rename. Force the next write
                // even if the model was changed back to the last successful value.
                if failed != nil || saved == nil || !target.canReuseSave(of: saved!) {
                    do {
                        try write(target)
                        saved = target
                        failed = nil
                    } catch {
                        failed = target
                        writeError = error
                        NSLog("[Graftty] AppState.save failed: %@", String(describing: error))
                    }
                }
            }
            let hasFailed = failed != nil
            let (readyWaiters, loopToRetry): ([CheckedContinuation<Void, Error>], Bool) = lock.withLock {
                hasFailedWrite = hasFailed
                if writeError == nil && !hasFailed {
                    completedGeneration = max(completedGeneration, claimedGeneration)
                }
                // If this job skipped writing (target == nil) while a prior write had
                // failed and a waiter registered before we completed, retry once before
                // dropping queuedOrActiveJobs to 0 so no waiter can ever be stranded.
                if target == nil, hasFailed, queuedOrActiveJobs == 1, pending == nil, !waiters.isEmpty {
                    return ([], true)
                }
                queuedOrActiveJobs -= 1
                guard writeError != nil || !hasFailed else { return ([], false) }
                var remaining: [(targetGeneration: UInt64, continuation: CheckedContinuation<Void, Error>)] = []
                var ready: [CheckedContinuation<Void, Error>] = []
                for waiter in waiters {
                    if waiter.targetGeneration <= claimedGeneration {
                        ready.append(waiter.continuation)
                    } else {
                        remaining.append(waiter)
                    }
                }
                waiters = remaining
                return (ready, false)
            }
            if loopToRetry {
                shouldRetryFailed = true
                continue
            }
            if let writeError {
                for continuation in readyWaiters { continuation.resume(throwing: writeError) }
                throw writeError
            }
            for continuation in readyWaiters { continuation.resume() }
            return
        }
    }
}
