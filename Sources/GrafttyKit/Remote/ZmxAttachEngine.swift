import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// PTY-backed `zmx attach` engine shared by the `/ws` WebSocket bridge
/// (via the `WebSession` adapter) and the SSH-over-WebRTC `terminal`
/// channel (directly, as a `TerminalByteStream`).
///
/// Originally two engines existed: `WebSession`'s real PTY master (via
/// `ZmxLauncher` + `PtyProcess.spawn`) and `ZmxAttachStream`'s
/// `Process`+`Pipe` duplicate, whose `resize` landed on a pipe fd and
/// silently no-op'd (ENOTTY) — SSH window-change never reached the PTY.
/// This type is the one engine both paths now share, so SSH gets the
/// same real `ioctl(TIOCSWINSZ)` resize as `/ws`.
///
/// The engine spawns the child on `start()`, spawns a reader thread
/// that blocks on `read(masterFD)` and decodes the client's initial source
/// grid. A size-poller retains compatibility with pre-snapshot daemons.
/// It exposes two consumption surfaces:
///   - Callbacks (`onPTYData`/`onExit`/`onPTYSize`) plus synchronous
///     `write(_:)`/`resize(cols:rows:)`/`close()`, used by `WebSession`.
///   - `TerminalByteStream`'s async `send`/`resize`/`close` plus the
///     `inboundBytes` `AsyncStream`, used by the SSH `terminal` channel
///     (`TerminalSessionHandler`).
/// Both surfaces observe the same underlying PTY; output is delivered only
/// through the surface selected at start().
///
/// **Pick exactly one delivery surface per instance.** `start()` locks in
/// which surface `dispatchPTYData` feeds by checking whether `onPTYData`
/// is already installed at that moment: if so, PTY output is delivered to
/// `onPTYData` only and `inboundBytes` receives nothing and buffers
/// nothing; otherwise PTY output goes to `inboundBytes` only. `WebSession`
/// sets `onPTYData` before calling `start()`, so its engine is
/// callback-mode; `TerminalSessionHandler` (the SSH path) never sets
/// `onPTYData`, so its engine is stream-mode. The unselected surface
/// receives nothing. In stream mode, a 2 MiB / 256-frame queue pauses
/// the dedicated attach reader while its SSH consumer is stalled.
/// Setting `onPTYData`
/// AFTER `start()` on a stream-mode engine does not switch surfaces —
/// the choice is made once, at `start()`. `onPTYSize`/`onExit` are not
/// part of this either/or split — they're safe to set regardless of
/// which byte-delivery surface a caller uses.
///
/// On `close()`, sends SIGTERM to the child and closes the master fd.
/// SIGTERM (not SIGKILL) per WEB-4.5 so the client exits gracefully
/// while the daemon survives.
public final class ZmxAttachEngine: TerminalByteStream, TerminalSizeReporting, TerminalSyncResizing, @unchecked Sendable {
    #if canImport(AppKit)
    public var usesHostClipboard: Bool { true }
    #endif
    public var sharesHostFileSystem: Bool { config.spawnConfiguration?.sharesHostFileSystem ?? true }

    public struct Config {
        public let zmxExecutable: URL
        public let zmxDir: URL
        public let sessionName: String
        public let workingDirectory: URL?
        public let spawnConfiguration: ZmxSpawnConfiguration?
        public let initialWindowSize: PtyProcess.WindowSize?
        public init(
            zmxExecutable: URL,
            zmxDir: URL,
            sessionName: String,
            workingDirectory: URL? = nil,
            spawnConfiguration: ZmxSpawnConfiguration? = nil,
            initialWindowSize: PtyProcess.WindowSize? = nil
        ) {
            self.zmxExecutable = zmxExecutable
            self.zmxDir = zmxDir
            self.sessionName = sessionName
            self.workingDirectory = workingDirectory
            self.spawnConfiguration = spawnConfiguration
            self.initialWindowSize = initialWindowSize
        }
    }

    public enum Error: Swift.Error {
        case invalidSessionName
        case notStarted
        case alreadyStarted
        case spawnFailed(Swift.Error)
        case wakeFailed
    }

    /// Called on each chunk read from the PTY. Invoked off the caller's
    /// thread (from the reader thread). Caller is responsible for thread
    /// safety in the callback (e.g., dispatching onto NIO's event loop).
    public var onPTYData: ((Data) -> Void)?

    /// Called when the PTY reader observes EOF or an error, signaling
    /// that the zmx attach child exited (shell exit, session ended,
    /// or error). The caller should initiate WS close.
    public var onExit: (() -> Void)?

    /// Called with the decoded snapshot's source grid before replay bytes.
    /// Daemons without snapshot metadata retain legacy PTY-size polling.
    /// Once a source grid is known, local PTY resizes cannot overwrite it.
    /// Ongoing owner grids come from the caller's ownership events.
    /// The caller forwards this to the
    /// client as a `WebControlEnvelope.grid` text frame so it can size
    /// its rendering surface to match the server.
    ///
    /// Lock-guarded (unlike `onPTYData`/`onExit`, whose only writer —
    /// `WebSession` — assigns them before `start()` spawns any thread):
    /// the SSH path (`TerminalSessionHandler`, via `TerminalSizeReporting`)
    /// installs this callback from a NIO event loop AFTER `start()`, so
    /// an unguarded write would race the size-poller thread's read and
    /// `closeSync()`'s clear. Installing a callback while a size is
    /// already known immediately re-emits that size to the new callback
    /// (outside the lock), so a late installer doesn't miss the
    /// initial-attach emission the poller may have already delivered to
    /// nobody.
    public var onPTYSize: ((_ cols: UInt16, _ rows: UInt16) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return _onPTYSize
        }
        set {
            stateLock.lock()
            _onPTYSize = newValue
            let known = lastKnownSize
            let closed = isClosed
            stateLock.unlock()
            if !closed, let newValue, let known {
                newValue(known.cols, known.rows)
            }
        }
    }
    private var _onPTYSize: ((_ cols: UInt16, _ rows: UInt16) -> Void)?

    /// `TerminalByteStream.inboundBytes`: the same PTY bytes delivered
    /// to `onPTYData`, for consumers that prefer the async-stream
    /// surface (the SSH `terminal` channel) over the callback surface.
    /// Reader EOF drains queued bytes; explicit close or cancellation discards them.
    public let inboundBytes: AsyncStream<Data>
    private let outputBuffer: TerminalOutputBuffer

    private let config: Config
    private var spawned: PtyProcess.Spawned?
    private var readerThread: Thread?
    private var sizePoller: Thread?
    private var lastKnownSize: (cols: UInt16, rows: UInt16)?
    private var allowsLegacySizePolling = false
    private let stateLock = NSLock()
    private var isClosed = false

    /// Which delivery surface `dispatchPTYData` feeds bytes to, locked in
    /// exactly once by `start()` before the reader thread that would call
    /// `dispatchPTYData` even exists. Determined by whether `onPTYData` is
    /// already installed at that moment: `WebSession`/`WebServer` always
    /// assign `onPTYData` before calling `start()`, and the SSH path
    /// (`TerminalSessionHandler`) never assigns it at all — so this read
    /// is a deterministic snapshot, not a race against whichever surface
    /// a caller installs later.
    private enum DeliverySurface {
        case callback
        case stream
    }
    private var deliverySurface: DeliverySurface = .stream

    /// Test seam: count of PTY chunks yielded into `inboundBytes`. Exists
    /// so tests can assert the unselected delivery surface buffers
    /// nothing without reaching into `AsyncStream` internals (which don't
    /// expose buffer contents). Incremented only inside `dispatchPTYData`,
    /// guarded by `stateLock` like the rest of the dispatch state.
    var streamYieldCountForTesting: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _streamYieldCountForTesting
    }
    private var _streamYieldCountForTesting = 0

    var sizePollerStartedForTesting: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return sizePoller != nil
    }

    /// Per-session typed-but-uncommitted-byte tracker (TEAM-IDLE-2.2). Optional
    /// because not all callers need it (tests, future non-Codex uses); set by
    /// the caller that owns the shared instance. When non-nil, each
    /// `write(_:)` chunk is reported under `config.sessionName` and
    /// `close()` clears the entry.
    public var inputState: ZmxInputState?

    /// TERM-11.5: per-session remote attach counts. Set by the owning
    /// caller before `start()`; `start()` registers this attach and
    /// `close()` deregisters it exactly once (`spawned != nil` is the
    /// registered-attach marker — both are set by the same successful
    /// spawn, and `isClosed` makes close() single-entry).
    public var attachmentRegistry: RemoteAttachmentRegistry?

    /// Test seam: override the env `start()` reads for terminal-capability
    /// resolution. Production callers leave this nil and `start()` reads
    /// `ProcessInfo.processInfo.environment` directly. Tests inject SHELL
    /// and GHOSTTY_RESOURCES_DIR through here so the test doesn't depend on
    /// the CI runner's environment.
    var processEnvForTesting: [String: String]?

    public init(config: Config) {
        self.config = config
        let buffer = TerminalOutputBuffer()
        self.outputBuffer = buffer
        self.inboundBytes = AsyncStream(
            unfolding: { await buffer.next() },
            onCancel: { buffer.onCancel?(); buffer.finish(discard: true) }
        )
        buffer.onCancel = { [weak self] in self?.closeSync() }
    }

    public static func isValidSessionName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name.utf8.first != UInt8(ascii: "-")
            && !name.utf8.contains(0) && !name.utf8.contains(UInt8(ascii: "/"))
            && !name.unicodeScalars.contains { $0.properties.isWhitespace }
    }

    public func start() throws {
        guard Self.isValidSessionName(config.sessionName) else { throw Error.invalidSessionName }
        guard attachmentRegistry?.prepareToAttach(sessionName: config.sessionName) != false else { throw Error.wakeFailed }
        stateLock.lock()
        defer { stateLock.unlock() }
        guard spawned == nil, !isClosed else { throw Error.alreadyStarted }

        // Lock in the delivery surface before any thread that could call
        // dispatchPTYData exists (startReaderThread(), below, is the
        // first). See `deliverySurface`'s doc for why this snapshot is
        // deterministic rather than racy.
        deliverySurface = (onPTYData == nil) ? .stream : .callback

        let launcher = ZmxLauncher(executable: config.zmxExecutable, zmxDir: config.zmxDir)
        let processEnv = processEnvForTesting ?? ProcessInfo.processInfo.environment
        // subprocessEnv strips ZMX_SESSION in addition to setting ZMX_DIR —
        // see ZmxLauncher for why that matters (an inherited ZMX_SESSION
        // silently overrides the positional session arg).
        var env = launcher.subprocessEnv(from: processEnv)
        // WEB-4.10: this `zmx attach` may win the create-session race
        // against the host pane's own attach (which is delayed behind
        // `git worktree add` + discovery). Whichever attach reaches the
        // daemon first sets the user shell's permanent env, so propagate
        // the same shell-integration env the host pane uses — without
        // this, the mobile-created shell spawns with no TERM (no color)
        // and no ZDOTDIR (no OSC PWD → no `onShellReady` → no default
        // command).
        let ghosttyResourcesDir = processEnv["GHOSTTY_RESOURCES_DIR"]
        ZmxSpawnConfiguration.applyTerminalCapabilities(
            env: &env,
            ghosttyResourcesDir: ghosttyResourcesDir
        )
        ZmxSpawnConfiguration.applyZshShellIntegration(
            env: &env,
            userShellPath: processEnv["SHELL"] ?? "/bin/sh",
            ghosttyResourcesDir: ghosttyResourcesDir
        )
        if let spawnConfiguration = config.spawnConfiguration {
            if let reason = spawnConfiguration.shellLaunchFailure, launcher.isSessionMissing(config.sessionName) {
                throw Error.spawnFailed(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT),
                    userInfo: [NSLocalizedDescriptionKey: reason]))
            }
            env = spawnConfiguration.env
        }
        do {
            var argv = config.spawnConfiguration?.argv ?? launcher.attachArgv(sessionName: config.sessionName)
            argv.insert("--replay-grid", at: 2)
            spawned = try PtyProcess.spawn(
                argv: argv,
                env: env,
                currentDirectory: config.workingDirectory,
                initialWindowSize: config.initialWindowSize
            )
        } catch {
            throw Error.spawnFailed(error)
        }
        // TERM-11.5: only a successful spawn counts as a remote attach —
        // a failed spawn throws above and never registers, so close()
        // has nothing to deregister. Safe under stateLock because attach
        // fires no observer (unlike detach, which close() calls unlocked).
        attachmentRegistry?.attach(sessionName: config.sessionName)
        startReaderThread()
    }

    public func write(_ data: Data) {
        guard !data.isEmpty,
              attachmentRegistry?.prepareForInput(sessionName: config.sessionName) != false else { return }
        // Admission may wait for recovery. Acquire only afterwards, and pin
        // the open file description so concurrent close cannot redirect
        // this write to a reused descriptor number.
        stateLock.lock()
        let fd = isClosed ? -1 : (spawned.map { fcntl($0.masterFD, F_DUPFD_CLOEXEC, 0) } ?? -1)
        stateLock.unlock()
        guard fd >= 0 else { return }
        defer { GrafttyPOSIX.close(fd) }
        // Track the chunk before we hand it to the PTY so web-session
        // typing state reflects writes even if the PTY consumer reacts
        // immediately.
        inputState?.recordInput(data, forSession: config.sessionName)
        try? data.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            let typed = base.assumingMemoryBound(to: UInt8.self)
            try SocketIO.writeAll(fd: fd, bytes: typed, count: buf.count)
        }
    }

    /// `TerminalByteStream.send`: same PTY write as `write(_:)`, exposed
    /// as an async throwing method for the `terminal`-channel consumer.
    public func send(_ bytes: Data) async throws {
        write(bytes)
    }

    /// `TerminalSyncResizing`'s synchronous entry point — see `write(_:)`'s
    /// comment for why a closed-fd guard is needed here too (the
    /// size-poller thread's own `isClosed`-under-lock check, just above,
    /// documents the identical fd-reuse race for reads).
    public func resize(cols: UInt16, rows: UInt16) {
        try? resize(windowSize: PtyProcess.WindowSize(cols: cols, rows: rows))
    }

    /// REMOTE-9.12: set the attach PTY's grid and pixel size together, so
    /// `zmx attach` forwards the owner's real pixel geometry to the session.
    public func resize(windowSize: PtyProcess.WindowSize) throws {
        // The ioctls run under stateLock, like the size poller's, so
        // close() cannot free the fd number for reuse between the
        // isClosed check and the resize.
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !isClosed, let fd = spawned?.masterFD else { return }
        // Zero pixels mean unspecified. XNU raises SIGWINCH on any winsize
        // field change, so a grid-only resize to the current grid (a
        // takeControl after a pixel-carrying ownerResize) keeps the pixels
        // rather than bouncing them through zero.
        if windowSize.xpixel == 0 || windowSize.ypixel == 0,
           let current = PtyProcess.currentWindowSize(masterFD: fd),
           current.cols == windowSize.cols, current.rows == windowSize.rows {
            return
        }
        try PtyProcess.resize(masterFD: fd, windowSize: windowSize)
    }

    /// `TerminalByteStream.resize`: the behavioral upgrade this engine
    /// delivers to the SSH path — an `ioctl(TIOCSWINSZ)` on the real PTY
    /// master, replacing `ZmxAttachStream`'s ENOTTY no-op on a pipe fd.
    public func resize(cols: Int, rows: Int) async {
        resize(cols: UInt16(clamping: cols), rows: UInt16(clamping: rows))
    }

    public func close() {
        closeSync()
    }

    /// `TerminalByteStream.close`: callers rely on `inboundBytes`
    /// finishing synchronously with this call (see the protocol doc) —
    /// `closeSync()` finishes the output queue before returning, so
    /// awaiting this is sufficient.
    public func close() async {
        closeSync()
    }

    private func closeSync() {
        stateLock.lock()
        if isClosed { stateLock.unlock(); return }
        isClosed = true
        let spawned = self.spawned
        // Drop callback references under the lock so a reader-thread EOF that
        // races with close() can't re-enter the channel after the caller has
        // already handled the close path. (`_onPTYSize` directly — the
        // computed `onPTYSize` setter takes stateLock, which is already
        // held here and is not recursive.)
        onPTYData = nil
        onExit = nil
        _onPTYSize = nil
        stateLock.unlock()

        // TERM-11.5: a non-nil spawned means start() registered an attach;
        // the isClosed guard above makes this deregistration single-entry.
        // Detach OUTSIDE stateLock: the registry's onLastDetach observer
        // may take other locks (the host-managed backend does), and
        // holding stateLock across it risks deadlock.
        if spawned != nil {
            attachmentRegistry?.detach(sessionName: config.sessionName)
        }

        // TEAM-IDLE-2.2: drop our slot in the shared tracker so a future
        // session that reuses this name doesn't inherit a stale byte count.
        inputState?.removeSession(config.sessionName)

        // Release queued output and wake both the consumer and a blocked reader.
        outputBuffer.finish(discard: true)

        if let spawned {
            // WEB-4.5: SIGTERM (not SIGKILL) so `zmx attach` gets a chance
            // to exit cleanly — flush its read side, log the disconnect,
            // detach from the daemon gracefully. The daemon itself
            // survives either way per ZMX-4.4; this signal targets the
            // short-lived client process we spawned for the web frame.
            // The 500ms waitpid window below accommodates SIGTERM's
            // slightly-slower convergence.
            //
            // Closing masterFD afterwards unblocks the reader thread's
            // read() — it returns -1/EIO and the thread exits.
            _ = kill(spawned.pid, SIGTERM)
            GrafttyPOSIX.close(spawned.masterFD)
            // Bounded nonblocking reap (≤500ms). If waitpid doesn't see
            // the child marked dead in that window, give up and leave it
            // as a zombie rather than block NIO's event loop thread —
            // this is the close() path called from channelInactive.
            var status: Int32 = 0
            for _ in 0..<10 {
                if waitpid(spawned.pid, &status, WNOHANG) != 0 { break }
                usleep(50_000)
            }
        }
    }

    private func startReaderThread() {
        guard let fd = spawned?.masterFD else { return }
        let thread = Thread { [weak self] in
            var buf = [UInt8](repeating: 0, count: 8192)
            var decoder = ZmxReplayGridDecoder()
            while true {
                guard let engine = self else { break }
                engine.stateLock.lock()
                let closed = engine.isClosed
                engine.stateLock.unlock()
                if closed { break }
                let n = buf.withUnsafeMutableBufferPointer { GrafttyPOSIX.read(fd, $0.baseAddress, $0.count) }
                if n <= 0 { break }
                self?.dispatchDecodedOutput(decoder.consume(Data(buf[0..<n])))
            }
            self?.dispatchDecodedOutput(decoder.consume(Data(), endOfStream: true), endOfStream: true)
            self?.dispatchExit()
        }
        thread.name = "ZmxAttachEngine.reader(\(config.sessionName))"
        #if canImport(Darwin)
        thread.qualityOfService = .userInitiated
        #endif
        thread.start()
        readerThread = thread
    }

    private func dispatchDecodedOutput(_ output: ZmxReplayGridDecoder.Output, endOfStream: Bool = false) {
        if output.started {
            stateLock.lock()
            guard !isClosed else { stateLock.unlock(); return }
            allowsLegacySizePolling = !endOfStream && output.grid == nil
            if let grid = output.grid {
                lastKnownSize = (grid.cols, grid.rows)
            } else if !endOfStream, let fd = spawned?.masterFD {
                // Explicit compatibility fallback for pre-snapshot daemons.
                lastKnownSize = PtyProcess.currentSize(masterFD: fd)
            }
            let size = lastKnownSize
            let callback = _onPTYSize
            if allowsLegacySizePolling, sizePoller == nil {
                startSizePoller()
            }
            stateLock.unlock()
            if let size { callback?(size.cols, size.rows) }
        }
        if !output.bytes.isEmpty { dispatchPTYData(output.bytes) }
    }

    private func dispatchPTYData(_ data: Data) {
        stateLock.lock()
        guard !isClosed else { stateLock.unlock(); return }
        let cb = onPTYData
        let surface = deliverySurface
        if surface == .stream { _streamYieldCountForTesting += 1 }
        stateLock.unlock()
        // Exhaustive switch, not an unconditional `cb?(data)` alongside a
        // separate `if surface == .stream` for the stream branch: the two
        // used to be independent, so a stream-mode engine (the SSH path
        // never sets `onPTYData` before `start()`, locking in `.stream`)
        // that later had `onPTYData` assigned anyway — e.g. by a caller
        // that doesn't realize `start()` already locked in the other
        // surface — would double-deliver every chunk: once via `cb?(data)`
        // and once via `outputBuffer.append(data)`. The switch makes each
        // surface's bytes go through exactly the branch `start()` selected.
        switch surface {
        case .callback:
            cb?(data)
        case .stream:
            // A stalled SSH writer backpressures this dedicated reader thread.
            if !outputBuffer.append(data) { closeSync() }
        }
    }

    private func dispatchExit() {
        stateLock.lock()
        let cb = onExit
        stateLock.unlock()
        cb?()
        // Reader EOF means the PTY closed; finish the AsyncStream even if
        // the caller never calls close() (e.g. a `TerminalByteStream`
        // consumer whose only close signal is the stream ending).
        outputBuffer.finish()
    }

    /// For attachments without snapshot metadata, polls the PTY winsize
    /// on a background thread. Each change is
    /// forwarded to `onPTYSize` so the WebSocket bridge can push a
    /// `grid` control envelope to the client. 250 ms cadence is a
    /// compromise: slow enough to be free CPU-wise, fast enough that a
    /// Mac-side window drag feels responsive to the iOS viewer.
    /// kevent-on-winsize would be cleaner but PTY fds don't support it;
    /// SIGWINCH handling in the parent requires a global signal
    /// disposition change that conflicts with the rest of Graftty.
    private func startSizePoller() {
        guard let fd = spawned?.masterFD else { return }
        let thread = Thread { [weak self] in
            while true {
                guard let self else { break }
                // Single critical section per iteration: check that the
                // session hasn't been closed (the `close()` path sets
                // isClosed=true then GrafttyPOSIX.close(fd)) AND read the last
                // known size. Doing the ioctl *inside* the lock prevents
                // the close+fd-reuse race where a freshly-opened fd of
                // the same integer value would get a spurious TIOCGWINSZ.
                self.stateLock.lock()
                let closed = self.isClosed
                guard !closed else {
                    self.stateLock.unlock()
                    break
                }
                let size = self.allowsLegacySizePolling ? PtyProcess.currentSize(masterFD: fd) : nil
                var emit: (UInt16, UInt16)?
                if let size {
                    let changed = (self.lastKnownSize?.cols != size.cols)
                                || (self.lastKnownSize?.rows != size.rows)
                    if changed {
                        self.lastKnownSize = size
                        emit = (size.cols, size.rows)
                    }
                }
                let cb = self._onPTYSize
                self.stateLock.unlock()
                if let (cols, rows) = emit { cb?(cols, rows) }
                Thread.sleep(forTimeInterval: 0.25)
            }
        }
        thread.name = "ZmxAttachEngine.sizePoller(\(config.sessionName))"
        thread.start()
        sizePoller = thread
    }
}
