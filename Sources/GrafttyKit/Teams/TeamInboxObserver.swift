import Foundation
#if canImport(os)
import os
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// @spec TEAM-7.4
/// Watches a team's `messages.jsonl` file and emits the parsed message
/// list on every append. Survives the "file-not-yet-created" case by
/// also watching the parent directory for `.write`, reattaching the
/// file watcher when the file appears.
///
/// One observer per `(rootDirectory, teamID)` pair. View-only — does
/// not advance any cursor or watermark.
///
/// Concurrency: the callback fires on the observer's private dispatch
/// queue (utility QoS), not the main actor. Consumers that mutate
/// SwiftUI / `@Observable` state must hop to `MainActor` before
/// touching shared state.
public final class TeamInboxObserver: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.btucker.graftty", category: "TeamInboxObserver")

    public final class Cancellable: @unchecked Sendable {
        private let onCancel: () -> Void
        init(onCancel: @escaping () -> Void) { self.onCancel = onCancel }
        public func cancel() { onCancel() }
    }

    /// Default fallback poll cadence when kqueue vnode monitoring is unavailable
    /// (Linux, disabled in tests, or descriptor open failure).
    static let defaultFallbackPollInterval: DispatchTimeInterval = .milliseconds(900)
    static let defaultFallbackPollLeeway: DispatchTimeInterval = .milliseconds(100)
    /// Relaxed safety backstop cadence while kqueue vnode monitoring is attached.
    static let defaultVnodeBackstopPollInterval: DispatchTimeInterval = .seconds(15)
    static let defaultVnodeBackstopPollLeeway: DispatchTimeInterval = .seconds(2)

    private enum PollCadence: Equatable {
        case fallback
        case vnodeBackstop
    }

    private let messagesURL: URL
    private let messagesPath: [CChar]
    private let readMessages: () throws -> [TeamInboxMessage]?
    private let queue: DispatchQueue
    /// Backstop poll cadence when kqueue vnode monitoring is unavailable.
    private let pollInterval: DispatchTimeInterval
    private let pollLeeway: DispatchTimeInterval
    /// Relaxed safety poll cadence when kqueue vnode monitoring is attached.
    private let vnodeBackstopPollInterval: DispatchTimeInterval
    private let vnodeBackstopPollLeeway: DispatchTimeInterval
    /// Test seam: when false, `attach` skips the kqueue sources so a test can
    /// verify the polling backstop alone detects a late-created file. Always
    /// true in production.
    private let installEventSources: Bool
    /// Test seam for opening vnode descriptors (`O_EVTONLY`).
    private let openEventDescriptor: @Sendable (String) -> (fd: Int32, error: Int32)
    /// Dispatch sources own their descriptors through their cancel handlers.
    /// The injectable closer lets tests verify that reattachment never closes
    /// the same descriptor twice.
    private let closeDescriptor: @Sendable (Int32) -> Int32

    // Mutated only on `queue`.
    #if !os(Linux)
    private var fileSource: DispatchSourceFileSystemObject?
    private var dirSource: DispatchSourceFileSystemObject?
    #endif
    private var pollTimer: DispatchSourceTimer?
    private var activePollCadence: PollCadence?
    private var fileFD: Int32 = -1
    private var dirFD: Int32 = -1
    /// Size signature of the file at the last emit, or `.absent` when the file
    /// did not exist. The poll re-emits only when this changes, so a healthy
    /// vnode-driven run produces no redundant emits.
    private var lastSignature: FileSignature = .absent

    private enum FileSignature: Equatable {
        case absent
        case present(size: Int64)
    }

    public convenience init(rootDirectory: URL, teamID: String) {
        // Leave room for timer coalescing within the one-second fallback budget,
        // and relax to a 15-second safety backstop while kqueue vnode monitoring is active.
        self.init(
            rootDirectory: rootDirectory,
            teamID: teamID,
            pollInterval: Self.defaultFallbackPollInterval,
            pollLeeway: Self.defaultFallbackPollLeeway,
            vnodeBackstopPollInterval: Self.defaultVnodeBackstopPollInterval,
            vnodeBackstopPollLeeway: Self.defaultVnodeBackstopPollLeeway
        )
    }

    init(
        rootDirectory: URL,
        teamID: String,
        pollInterval: DispatchTimeInterval,
        pollLeeway: DispatchTimeInterval = .nanoseconds(0),
        vnodeBackstopPollInterval: DispatchTimeInterval? = nil,
        vnodeBackstopPollLeeway: DispatchTimeInterval? = nil,
        installEventSources: Bool = true,
        openEventDescriptor: (@Sendable (String) -> (fd: Int32, error: Int32))? = nil,
        closeDescriptor: @escaping @Sendable (Int32) -> Int32 = { close($0) },
        readMessages: (() throws -> [TeamInboxMessage]?)? = nil
    ) {
        let inbox = TeamInbox(rootDirectory: rootDirectory)
        messagesURL = TeamInbox.messagesURLFor(rootDirectory: rootDirectory, teamID: teamID)
        messagesPath = Array(messagesURL.path.utf8CString)
        self.readMessages = readMessages ?? { try inbox.messagesIfFileExists(teamID: teamID) }
        self.queue = DispatchQueue(label: "com.btucker.graftty.TeamInboxObserver", qos: .utility)
        self.pollInterval = pollInterval
        self.pollLeeway = pollLeeway
        self.vnodeBackstopPollInterval = vnodeBackstopPollInterval ?? pollInterval
        self.vnodeBackstopPollLeeway = vnodeBackstopPollLeeway ?? pollLeeway
        self.installEventSources = installEventSources
        self.openEventDescriptor = openEventDescriptor ?? { path in
            #if !os(Linux)
            let fd = open(path, O_EVTONLY)
            return (fd, fd >= 0 ? 0 : errno)
            #else
            return (-1, ENOTSUP)
            #endif
        }
        self.closeDescriptor = closeDescriptor
    }

    /// Starts watching the inbox file. The callback is invoked on the
    /// observer's private dispatch queue (not main). The first
    /// invocation delivers the current on-disk state (which may be
    /// empty if the file does not yet exist).
    ///
    /// Calling `start` twice without an intervening `cancel()` is a
    /// programmer error — the second call is a no-op (returns a
    /// no-op `Cancellable`).
    public func start(_ callback: @escaping ([TeamInboxMessage]) -> Void) -> Cancellable {
        queue.async { [weak self] in
            guard let self else { return }
            self.attach(callback: callback)
            // Initial emit reflects the current on-disk state.
            self.maybeEmit(callback: callback, force: true, initial: true)
        }
        return Cancellable { [weak self] in self?.tearDown() }
    }

    private func attach(callback: @escaping ([TeamInboxMessage]) -> Void) {
        // Idempotent guard: if a previous `start` is still active, leave
        // its sources in place rather than orphaning their file
        // descriptors. `pollTimer` is always installed, so it's the reliable
        // "already attached" sentinel (dirSource may be nil when event
        // sources are disabled for tests).
        guard pollTimer == nil else { return }

        let parentURL = messagesURL.deletingLastPathComponent()

        // Ensure parent dir exists so we can watch it before any append
        // ever creates the messages file.
        try? FileManager.default.createDirectory(
            at: parentURL,
            withIntermediateDirectories: true
        )

        #if !os(Linux)
        var fileAbsentAtAttach = false
        if installEventSources {
            // Watch parent directory: a new entry (the messages.jsonl file
            // appearing for the first time) fires `.write`, at which point
            // we reattach the per-file source.
            dirFD = openEventDescriptor(parentURL.path).fd
            if dirFD >= 0 {
                let src = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: dirFD,
                    eventMask: [.write],
                    queue: queue
                )
                src.setEventHandler { [weak self] in
                    guard let self else { return }
                    self.attachFileSource(callback: callback)
                    self.maybeEmit(callback: callback, force: true)
                }
                // Explicitly close the dir fd in the cancel handler; the
                // dispatch source does not own the fd by default.
                let dirFDCopy = dirFD
                let closeDescriptor = closeDescriptor
                src.setCancelHandler {
                    _ = closeDescriptor(dirFDCopy)
                }
                src.resume()
                dirSource = src
            }

            fileAbsentAtAttach = attachFileSource(callback: callback)
        }
        #else
        let fileAbsentAtAttach = false
        #endif
        // Polling backstop: a change-gated re-read on a repeating timer so a
        // dropped kqueue `NOTE_WRITE` or a starved queue can't leave the
        // observer permanently stale. Uses the relaxed cadence while kqueue
        // vnode monitoring is attached and the fast fallback cadence otherwise.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.setEventHandler { [weak self] in
            self?.maybeEmit(callback: callback, force: false)
        }
        pollTimer = timer
        updatePollCadence(fileAbsent: fileAbsentAtAttach)
        timer.resume()
    }

    @discardableResult
    private func attachFileSource(callback: @escaping ([TeamInboxMessage]) -> Void) -> Bool {
        #if !os(Linux)
        // Tear down any existing file source — covers both the
        // first-time attach (no-op) and the inode-replaced-by-truncate
        // case where the previous fd points at a stale inode. Its cancel
        // handler is the sole owner of closing the old descriptor. Closing it
        // here as well creates a delayed double-close: the descriptor can be
        // reused by an unrelated subprocess before the cancel handler runs.
        fileSource?.cancel()
        fileSource = nil
        fileFD = -1

        let opened = openEventDescriptor(messagesURL.path)
        fileFD = opened.fd
        guard fileFD >= 0 else {
            let fileAbsent = opened.error == ENOENT
            updatePollCadence(fileAbsent: fileAbsent)
            return fileAbsent
        }

        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fileFD,
            eventMask: [.write, .extend, .delete, .rename],
            queue: queue
        )
        src.setEventHandler { [weak self, weak src] in
            guard let self, let src else { return }
            // On delete/rename, the file watch is now bound to a stale
            // inode; reattach via the parent dir watcher's pathway. The
            // next `.write` to the parent will trigger a fresh attach.
            if src.data.contains(.delete) || src.data.contains(.rename) {
                self.attachFileSource(callback: callback)
                return
            }
            self.maybeEmit(callback: callback, force: true)
        }
        let fileFDCopy = fileFD
        let closeDescriptor = closeDescriptor
        src.setCancelHandler {
            _ = closeDescriptor(fileFDCopy)
        }
        src.resume()
        fileSource = src
        updatePollCadence(fileAbsent: false)
        return false
        #else
        return false
        #endif
    }

    private func updatePollCadence(fileAbsent: Bool) {
        guard let pollTimer else { return }
        let desired: PollCadence
        #if !os(Linux)
        if fileSource != nil || (dirSource != nil && fileAbsent) {
            desired = .vnodeBackstop
        } else {
            desired = .fallback
        }
        #else
        desired = .fallback
        #endif
        guard desired != activePollCadence else { return }
        activePollCadence = desired
        switch desired {
        case .vnodeBackstop:
            pollTimer.schedule(
                deadline: .now() + vnodeBackstopPollInterval,
                repeating: vnodeBackstopPollInterval,
                leeway: vnodeBackstopPollLeeway
            )
        case .fallback:
            pollTimer.schedule(
                deadline: .now() + pollInterval,
                repeating: pollInterval,
                leeway: pollLeeway
            )
        }
    }

#if DEBUG
    /// Runs one observation on the same queue without timers or vnode delivery.
    func pollForTesting(force: Bool = false, callback: @escaping ([TeamInboxMessage]) -> Void) async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.maybeEmit(callback: callback, force: force)
                continuation.resume()
            }
        }
    }

    /// Deterministically exercises the file-source replacement path without
    /// relying on vnode delivery timing.
    func reattachFileSourceForTesting() async {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                self?.attachFileSource(callback: { _ in })
                continuation.resume()
            }
        }
    }

    /// Reports the currently scheduled backstop poll interval on the observer's queue.
    func activePollIntervalForTesting() async -> DispatchTimeInterval? {
        await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self, let cadence = self.activePollCadence else {
                    continuation.resume(returning: nil)
                    return
                }
                switch cadence {
                case .vnodeBackstop:
                    continuation.resume(returning: self.vnodeBackstopPollInterval)
                case .fallback:
                    continuation.resume(returning: self.pollInterval)
                }
            }
        }
    }
#endif

    /// Emit when `force` (a vnode/initial event, preserving per-event
    /// semantics) or when the file's signature changed since the last emit
    /// (the polling backstop). Runs only on `queue`.
    private func maybeEmit(
        callback: @escaping ([TeamInboxMessage]) -> Void,
        force: Bool,
        initial: Bool = false
    ) {
        let signature = currentSignature()
        #if !os(Linux)
        if installEventSources {
            if case .present = signature, fileSource == nil {
                attachFileSource(callback: callback)
            } else if case .absent = signature, fileSource == nil {
                updatePollCadence(fileAbsent: true)
            }
        }
        #endif
        guard force || signature != lastSignature else { return }
        if case .absent = signature, !initial {
            lastSignature = .absent
            return
        }
        do {
            // The file can disappear after stat(). Preserve absence in the
            // read result instead of turning it into an empty message batch.
            guard let messages = try readMessages() else {
                lastSignature = .absent
                if initial { callback([]) }
                return
            }
            lastSignature = signature
            callback(messages)
        } catch {
            Self.logger.error("inbox read failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Size-based change signature. `messages.jsonl` is append-only (writes go
    /// through `open(O_APPEND)`), so its size is monotonic and a size delta is
    /// a sufficient "content changed" signal; `.absent` covers the
    /// not-yet-created case.
    private func currentSignature() -> FileSignature {
        var info = stat()
        guard stat(messagesPath, &info) == 0 else { return .absent }
        return .present(size: Int64(info.st_size))
    }

    private func tearDown() {
        queue.async { [weak self] in
            guard let self else { return }
            self.pollTimer?.cancel()
            self.pollTimer = nil
            self.activePollCadence = nil
            #if !os(Linux)
            self.fileSource?.cancel()
            self.fileSource = nil
            self.fileFD = -1
            self.dirSource?.cancel()
            self.dirSource = nil
            self.dirFD = -1
            #endif
        }
    }

    deinit {
        // Tear down synchronously: by deinit, no Cancellable is alive to
        // call cancel(), but the dispatch sources still hold the fds.
        // Cancel inline (no `queue.async`) since `self` is going away.
        pollTimer?.cancel()
        #if !os(Linux)
        fileSource?.cancel()
        dirSource?.cancel()
        #endif
    }
}
