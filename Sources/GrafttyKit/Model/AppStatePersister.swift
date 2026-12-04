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

    public nonisolated static let defaultDelay: Duration = .milliseconds(300)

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
        self.init(delay: delay, write: { try $0.save(to: directory) })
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
    private let lock = NSLock()
    private var pending: AppState?
    private var timerWriteQueued = false
    // Only the serial writer accesses these two snapshots.
    private var failed: AppState?
    private var saved: AppState?

    func replace(with state: AppState) {
        lock.withLock { pending = state }
    }

    func claimTimerWrite() -> Bool {
        lock.withLock {
            guard pending != nil, !timerWriteQueued else { return false }
            timerWriteQueued = true
            return true
        }
    }

    func persistLatest(using write: AppStatePersister.Write, retryFailed: Bool = true) throws {
        let newest = lock.withLock {
            if !retryFailed { timerWriteQueued = false }
            defer { pending = nil }
            return pending
        }
        guard let target = newest ?? (retryFailed ? failed : nil) else { return }
        // A failed publication can throw after rename. Force the next write
        // even if the model was changed back to the last successful value.
        if failed == nil, let saved, target.canReuseSave(of: saved) { return }
        do {
            try write(target)
            saved = target
            failed = nil
        } catch {
            failed = target
            NSLog("[Graftty] AppState.save failed: %@", String(describing: error))
            throw error
        }
    }
}
