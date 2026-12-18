import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// One subprocess launch. `CLIRunner` and `LinuxHostSSHRunner` both run
/// through `Subprocess.run(_:)`, the shared process wrapper for
/// run-to-completion commands.
struct SubprocessLaunch: Sendable {
    /// Where stdout and stderr go while the child runs.
    enum Capture: Sendable {
        /// Drain both pipes while the child runs.
        case pipes
        /// Write both streams to private temporary files and read them after
        /// exit, so a background job that inherits the descriptors (a login
        /// shell's profile daemons) cannot hold the capture open.
        case files
    }

    var executable: String
    var arguments: [String]
    var directory: String?
    /// An explicit environment replaces the cached CLI defaults.
    var environment: [String: String]?
    /// File connected to the child's stdin; nil inherits the app's stdin.
    var standardInput: URL?
    /// An already open input, e.g. an anonymous file for a private prompt.
    var inputHandle: FileHandle?
    var capture: Capture = .pipes
    /// Optional rolling capture limit and observer, used by worktree creation.
    var captureLimit: Int?
    var onOutput: (@Sendable (Data) -> Void)?
    /// Machine-readable output must not be interleaved with stderr diagnostics.
    var stdoutOnly = false
    var timeout: Duration?
    /// Command named in `CLIError.timedOut`.
    var timeoutLabel: String
    /// Terminate the child, then throw `CancellationError`, when the awaiting
    /// task is cancelled. Off by default: most callers let commands finish.
    var terminatesOnCancellation = false
    /// How long a stopped child may ignore SIGTERM before SIGKILL (CLI-1.3).
    var killGrace: Duration = .seconds(2)
    /// Runs the delayed timeout and SIGKILL actions.
    var scheduler: SubprocessScheduler = .dispatch
    /// Tests can simulate a competing waiter taking the exit status (CLI-1.9).
    var reap: @Sendable (pid_t, UnsafeMutablePointer<Int32>, Int32) -> pid_t = { waitpid($0, $1, $2) }
}

/// Runs a delayed stop action and returns a cancellation closure. Production
/// uses a cancellable timer; tests inject a manual scheduler so they fire the
/// timeout and the SIGKILL escalation themselves instead of waiting on
/// wall-clock timers (CLI-1.3).
struct SubprocessScheduler: Sendable {
    let schedule: @Sendable (_ seconds: TimeInterval, _ action: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)

    init(_ schedule: @escaping @Sendable (_ seconds: TimeInterval, _ action: @escaping @Sendable () -> Void) -> (@Sendable () -> Void)) {
        self.schedule = schedule
    }

    static let dispatch = SubprocessScheduler { seconds, action in
        let timer = DisarmableTimer(seconds: seconds, action: action)
        return { timer.cancel() }
    }
}

private final class DisarmableTimer: @unchecked Sendable {
    private let timer: DispatchSourceTimer

    init(seconds: TimeInterval, action: @escaping @Sendable () -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        self.timer = timer
        timer.schedule(deadline: .now() + seconds, repeating: .never)
        timer.setEventHandler {
            timer.cancel()
            action()
        }
        timer.activate()
    }

    func cancel() {
        timer.cancel()
    }
}

struct SubprocessOutput: Sendable {
    var stdout: Data
    var stderr: Data
    var status: Int32
}

enum Subprocess {
    /// Runs the command until exit, cancellation, or its deadline.
    static func run(_ launch: SubprocessLaunch) async throws -> SubprocessOutput {
        // Reuse a pooled serial queue targeting `.global(qos: .utility)` so
        // stdout reads, stderr reads, and child exit handling serialize without
        // per-launch `DispatchQueue` allocation or cross-source mutex contention.
        let queue = SubprocessQueuePool.shared.next()
        let process = SpawnedSubprocess(queue: queue, reap: launch.reap)
        process.environment = launch.environment
        process.executablePath = launch.executable
        process.arguments = launch.arguments
        process.currentDirectoryPath = launch.directory

        var openedHandles: [FileHandle] = []
        defer { for handle in openedHandles { try? handle.close() } }
        if let input = launch.inputHandle {
            process.standardInput = input
        } else if let input = launch.standardInput {
            let handle = try FileHandle(forReadingFrom: input)
            openedHandles.append(handle)
            process.standardInput = handle
        }

        let buffers = PipeBuffers(limit: launch.captureLimit, onOutput: launch.onOutput, stdoutOnly: launch.stdoutOnly)
        var files: (directory: URL, stdout: URL, stderr: URL)?
        defer { if let files { try? FileManager.default.removeItem(at: files.directory) } }
        switch launch.capture {
        case .pipes:
            // Drain while the child runs: waiting for exit before reading
            // would leave a child that fills the ~64 KB pipe buffer blocked
            // on write forever. The termination handler then reads what is
            // left (CLI-1.4); all sources share `queue`, so live reads and
            // the final drain never run concurrently.
            let stdout = try RawPipe()
            let stderr = try RawPipe()
            buffers.stdout.attach(readFD: stdout.takeReadFD(), queue: queue)
            buffers.stderr.attach(readFD: stderr.takeReadFD(), queue: queue)
            process.standardOutput = .pipe(stdout)
            process.standardError = .pipe(stderr)
        case .files:
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("graftty-process-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let stdoutURL = directory.appendingPathComponent("stdout", isDirectory: false)
            let stderrURL = directory.appendingPathComponent("stderr", isDirectory: false)
            files = (directory, stdoutURL, stderrURL)
            try Data().write(to: stdoutURL)
            try Data().write(to: stderrURL)
            let stdout = try FileHandle(forWritingTo: stdoutURL)
            openedHandles.append(stdout)
            let stderr = try FileHandle(forWritingTo: stderrURL)
            openedHandles.append(stderr)
            process.standardOutput = .fileHandle(stdout)
            process.standardError = .fileHandle(stderr)
        }

        let termination = SubprocessTermination(
            process: process, killGrace: Subprocess.seconds(of: launch.killGrace), scheduler: launch.scheduler)
        // A lost exit status (CLI-1.9) is reported only after the timeout
        // and cancellation that may have stopped the child.
        let status: Result<Int32, Error> = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { process in
                    termination.finish()
                    // Runs on `queue`, serialized with stdout and stderr read
                    // sources. The child is dead, so everything it wrote is
                    // already in the pipes. Read it now instead of waiting for
                    // EOF, which a background child that inherited a pipe, or a
                    // readability callback queued behind a busy dispatch pool,
                    // can hold back (CLI-1.4). A no-op for `.files` capture.
                    buffers.stdout.finish(drain: true)
                    buffers.stderr.finish(drain: true)
                    continuation.resume(returning: Result { try process.reapedStatus() })
                }
                do {
                    try termination.start()
                    if let timeout = launch.timeout {
                        termination.armTimeout(after: seconds(of: timeout))
                    }
                } catch {
                    termination.finish()
                    process.closeWritePipes()
                    queue.async {
                        buffers.stdout.finish(drain: false)
                        buffers.stderr.finish(drain: false)
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            if launch.terminatesOnCancellation { termination.stop(timedOut: false) }
        }
        // `SubprocessTermination` holds the process weakly; keep it alive
        // until the child has been reaped.
        withExtendedLifetime(process) {}

        if launch.terminatesOnCancellation { try Task.checkCancellation() }
        if termination.didTimeout, let timeout = launch.timeout {
            throw CLIError.timedOut(command: launch.timeoutLabel, seconds: seconds(of: timeout))
        }
        let exitStatus = try status.get()
        if let files {
            return SubprocessOutput(
                stdout: try Data(contentsOf: files.stdout),
                stderr: try Data(contentsOf: files.stderr),
                status: exitStatus)
        }
        return SubprocessOutput(stdout: buffers.stdout.data, stderr: buffers.stderr.data, status: exitStatus)
    }

    /// Crash-safe single-chunk drain of a pipe's read descriptor. Returns the
    /// bytes one `read` returns, or `nil` at EOF, on a closed descriptor, or
    /// when a non-blocking descriptor has nothing to read yet.
    ///
    /// One POSIX `read` returns what the pipe holds now. `FileHandle`'s
    /// `read(upToCount:)` keeps reading until it fills the count or reaches
    /// EOF, so a background child holding the pipe open blocked the callback,
    /// and the output behind it, until that child exited (CLI-1.4).
    /// `FileHandle` reads raise an *uncatchable* `NSFileHandleOperationException`
    /// ("Bad file descriptor") when the fd is already closed (CLI-1.1); a raw
    /// `read` reports EBADF as -1, which reads as EOF here.
    static func drainChunk(fd: Int32) -> Data? {
        // A live pipe callback can also represent EOF, which still needs one read.
        let available = max(1, pendingByteCount(fd) ?? 4096)
        var bytes = Data(count: min(available, 64 * 1024))
        let count = bytes.withUnsafeMutableBytes { buffer in
            var count: Int
            repeat {
                count = read(fd, buffer.baseAddress, buffer.count)
            } while count < 0 && errno == EINTR
            return count
        }
        guard count > 0 else { return nil }
        bytes.count = count
        return bytes
    }

    /// Bytes waiting in a pipe right now (`FIONREAD`), or nil if unknown.
    static func pendingByteCount(_ fd: Int32) -> Int? {
        var count: Int32 = 0
        #if canImport(Darwin)
        // `FIONREAD` is `_IOR('f', 127, int)`, a macro Swift does not import.
        let request: UInt = 0x4004_667F
        #else
        let request = UInt(FIONREAD)
        #endif
        guard ioctl(fd, request, &count) >= 0, count >= 0 else { return nil }
        return Int(count)
    }

    /// What `fd` held when called, without blocking: at most the bytes
    /// `FIONREAD` reported, stopping early at EOF or when the pipe empties.
    /// A closed descriptor reads as empty. Delegates to `PipeStream`'s bounded
    /// exit-drain implementation so tests exercise the production drain path.
    static func readWithoutBlocking(_ fd: Int32) -> Data {
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else { return Data() }
        let stream = PipeStream(limit: nil, onOutput: nil)
        stream.drainRemainingNonBlocking(fd: fd)
        return stream.data
    }

    /// `Duration` → seconds as a `Double`, for `SubprocessScheduler` timers
    /// and the `timedOut` error payload.
    static func seconds(of duration: Duration) -> Double {
        let c = duration.components
        return Double(c.seconds) + Double(c.attoseconds) / 1e18
    }
}

/// What `SubprocessTermination` needs from the process it stops. Tests
/// substitute a process whose reaper runs at a chosen moment (CLI-1.8).
protocol TerminableSubprocess: AnyObject {
    var isRunning: Bool { get }
    func run() throws
    func terminate()
    /// SIGKILL, unless the child has already been reaped.
    func killIfRunning()
}

/// Stops one subprocess on timeout or cancellation: SIGTERM first, then
/// SIGKILL if the child is still running after `killGrace` (CLI-1.3). One
/// lock orders stop requests and the kill check. The process checks that its
/// child is unreaped under the same lock as its reaper, so a late action
/// cannot signal a PID the reaper released (CLI-1.8).
///
/// Delayed timer actions capture this object weakly, and it holds the
/// subprocess weakly, so a fast command's subprocess and pipe descriptors are
/// released immediately even if a timer outlives the scope (CLI-1.2). `finish()`
/// and `deinit` also cancel any armed timers immediately.
final class SubprocessTermination: @unchecked Sendable {
    private let killGrace: TimeInterval
    private let scheduler: SubprocessScheduler

    private let lock = NSLock()
    private weak var process: (any TerminableSubprocess)?
    private var isFinished = false
    private var stopRequested = false
    private var stopDelivered = false
    private var pendingTimedOut = false
    private var _didTimeout = false
    private var cancellations: [@Sendable () -> Void] = []

    init(process: any TerminableSubprocess, killGrace: TimeInterval = 2, scheduler: SubprocessScheduler = .dispatch) {
        self.process = process
        self.killGrace = killGrace
        self.scheduler = scheduler
    }

    deinit {
        for cancel in cancellations { cancel() }
    }

    var didTimeout: Bool { lock.withLock { _didTimeout } }

    /// Launches the process unless a cancellation already stopped it. Releases
    /// `lock` across `process.run()` so fast-exiting children do not contend
    /// on `finish()`, then catches any stop that arrived before `isRunning`.
    func start() throws {
        let process: (any TerminableSubprocess)? = try lock.withLock {
            guard !stopRequested else { throw CancellationError() }
            return self.process
        }
        try process?.run()
        let signalled = lock.withLock { () -> Bool in
            guard !isFinished, stopRequested, !stopDelivered else { return false }
            guard let process, process.isRunning else { return false }
            stopDelivered = true
            if pendingTimedOut { _didTimeout = true }
            process.terminate()
            return true
        }
        if signalled {
            scheduleTimer(after: killGrace) { [weak self] in self?.killIfRunning() }
        }
    }

    func armTimeout(after seconds: Double) {
        guard !lock.withLock({ isFinished || stopRequested }) else { return }
        scheduleTimer(after: seconds) { [weak self] in self?.stop(timedOut: true) }
    }

    /// Called once the process has exited (or failed to launch). Cancels any
    /// armed timeout or SIGKILL escalation timers immediately.
    func finish() {
        let pending = lock.withLock { () -> [@Sendable () -> Void] in
            isFinished = true
            let items = cancellations
            cancellations.removeAll()
            return items
        }
        for cancel in pending { cancel() }
    }

    func stop(timedOut: Bool) {
        let signalled = lock.withLock { () -> Bool in
            guard !isFinished else { return false }
            stopRequested = true
            if timedOut { pendingTimedOut = true }
            guard !stopDelivered, let process, process.isRunning else { return false }
            stopDelivered = true
            if pendingTimedOut { _didTimeout = true }
            process.terminate()
            return true
        }
        if signalled {
            scheduleTimer(after: killGrace) { [weak self] in self?.killIfRunning() }
        }
    }

    private func scheduleTimer(after seconds: TimeInterval, action: @escaping @Sendable () -> Void) {
        let cancel = scheduler.schedule(seconds, action)
        let alreadyFinished = lock.withLock { () -> Bool in
            if isFinished { return true }
            cancellations.append(cancel)
            return false
        }
        if alreadyFinished {
            cancel()
        }
    }

    private func killIfRunning() {
        lock.withLock {
            guard !isFinished, let process else { return }
            process.killIfRunning()
        }
    }
}

/// Raw POSIX pipe with `FD_CLOEXEC` on both ends and `O_NONBLOCK` set once on
/// the read descriptor, avoiding Foundation `Pipe` / `FileHandle` overhead and
/// per-EOF `fcntl` syscalls.
final class RawPipe: @unchecked Sendable {
    private var _readFD: Int32
    private var _writeFD: Int32

    init() throws {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { throw Self.posixError(errno) }
        guard fcntl(fds[0], F_SETFD, FD_CLOEXEC) == 0,
              fcntl(fds[1], F_SETFD, FD_CLOEXEC) == 0,
              fcntl(fds[0], F_SETFL, O_NONBLOCK) == 0 else {
            let code = errno
            close(fds[0])
            close(fds[1])
            throw Self.posixError(code)
        }
        _readFD = fds[0]
        _writeFD = fds[1]
    }

    var writeFD: Int32 { _writeFD }

    /// Transfers ownership of the read descriptor to a `DispatchSourceRead`
    /// whose cancel handler closes it.
    func takeReadFD() -> Int32 {
        let fd = _readFD
        _readFD = -1
        return fd
    }

    func closeWrite() {
        guard _writeFD >= 0 else { return }
        close(_writeFD)
        _writeFD = -1
    }

    deinit {
        if _readFD >= 0 { close(_readFD) }
        if _writeFD >= 0 { close(_writeFD) }
    }

    private static func posixError(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}

/// Captured stdout and stderr of one piped subprocess.
private final class PipeBuffers: Sendable {
    let stdout: PipeStream
    let stderr: PipeStream

    init(limit: Int?, onOutput: (@Sendable (Data) -> Void)?, stdoutOnly: Bool) {
        stdout = PipeStream(limit: limit, onOutput: onOutput)
        stderr = PipeStream(limit: limit, onOutput: stdoutOnly ? nil : onOutput)
    }
}

/// Captures one pipe's bytes entirely on its subprocess's serial queue — no
/// mutex is needed because live reads and `finish(drain:)` run on the same
/// serial queue, and `data` is read only after `continuation.resume` finishes.
private final class PipeStream: @unchecked Sendable {
    private enum ReadResult {
        case bytes(Int)
        case eof
        case wouldBlock
    }

    private static let stackScratchLimit = 4096
    private static let initialHeapScratch = 16 * 1024
    private static let maxChunkSize = 64 * 1024

    private var bytes = Data()
    private var source: DispatchSourceRead?
    private var readFD: Int32 = -1
    private var scratch: UnsafeMutablePointer<UInt8>?
    private var scratchCapacity = 0

    private let limit: Int?
    private let onOutput: (@Sendable (Data) -> Void)?

    init(limit: Int?, onOutput: (@Sendable (Data) -> Void)?) {
        self.limit = limit
        self.onOutput = onOutput
    }

    deinit {
        releaseScratch()
    }

    /// Valid only after `finish(drain:)` has completed on the serial queue.
    var data: Data { bytes }

    func attach(readFD: Int32, queue: DispatchQueue) {
        self.readFD = readFD
        let reader = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: queue)
        // libdispatch may still reference the descriptor after cancel() returns;
        // close it only once the cancel handler fires.
        reader.setCancelHandler { close(readFD) }
        reader.setEventHandler { [weak self] in self?.drainAvailable() }
        source = reader
        reader.activate()
    }

    private func drainAvailable() {
        guard let source else { return }
        let available = source.data
        if available == 0 {
            #if !canImport(Darwin)
            // Linux may report hangup while the pipe still holds bytes.
            // Deliver them even if the child closed stdout long before exit.
            drainRemainingNonBlocking(fd: readFD)
            #endif
            self.source = nil
            source.cancel()
            releaseScratch()
        } else {
            #if canImport(Darwin)
            // Darwin kqueue reports exact bytes waiting in the pipe.
            let readLimit = Int(min(available, UInt(Self.maxChunkSize)))
            #else
            // Linux epoll reports readiness (`1`), not byte count. Size the
            // read from FIONREAD so large pipes drain in full chunks instead of
            // 1 byte per wakeup while small reads still fit on the stack.
            let readLimit = min(Self.maxChunkSize, max(1, Subprocess.pendingByteCount(readFD) ?? Self.stackScratchLimit))
            #endif
            switch readChunkIntoBuffer(fd: readFD, upTo: readLimit) {
            case .bytes, .wouldBlock:
                break
            case .eof:
                self.source = nil
                source.cancel()
                releaseScratch()
            }
        }
    }

    func finish(drain: Bool) {
        guard let source else { return }
        self.source = nil
        if drain {
            drainRemainingNonBlocking(fd: readFD)
        }
        source.cancel()
        releaseScratch()
    }

    func drainRemainingNonBlocking(fd: Int32) {
        // Once the child has exited, everything it wrote is already in the
        // pipe. Read only that much: a background writer refilling the pipe
        // would otherwise keep this loop, and the caller, going (CLI-1.4).
        var remaining = Subprocess.pendingByteCount(fd) ?? (1 << 20)
        while remaining > 0 {
            switch readChunkIntoBuffer(fd: fd, upTo: remaining) {
            case .bytes(let count):
                remaining -= count
            case .eof, .wouldBlock:
                return
            }
        }
    }

    private func readChunkIntoBuffer(fd: Int32, upTo limit: Int) -> ReadResult {
        let toRead = min(limit, Self.maxChunkSize)
        guard toRead > 0 else { return .wouldBlock }
        if toRead <= Self.stackScratchLimit {
            return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: toRead) { buffer in
                readInto(fd: fd, pointer: buffer.baseAddress!, capacity: toRead)
            }
        }
        let buffer = ensureScratch(capacity: toRead)
        return readInto(fd: fd, pointer: buffer, capacity: toRead)
    }

    private func readInto(fd: Int32, pointer: UnsafeMutablePointer<UInt8>, capacity: Int) -> ReadResult {
        var count: Int
        repeat {
            count = read(fd, pointer, capacity)
        } while count < 0 && errno == EINTR
        if count > 0 {
            bytes.append(pointer, count: count)
            if let limit, bytes.count > limit {
                bytes = Data(bytes.suffix(limit))
            }
            if let onOutput {
                onOutput(Data(bytes: pointer, count: count))
            }
            return .bytes(count)
        }
        if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
            return .wouldBlock
        }
        return .eof
    }

    private func ensureScratch(capacity: Int) -> UnsafeMutablePointer<UInt8> {
        if let scratch, scratchCapacity >= capacity {
            return scratch
        }
        let nextCapacity = min(Self.maxChunkSize, max(capacity, max(scratchCapacity * 2, Self.initialHeapScratch)))
        scratch?.deallocate()
        let allocated = UnsafeMutablePointer<UInt8>.allocate(capacity: nextCapacity)
        scratch = allocated
        scratchCapacity = nextCapacity
        return allocated
    }

    private func releaseScratch() {
        scratch?.deallocate()
        scratch = nil
        scratchCapacity = 0
    }
}

/// Fixed pool of serial queues targeting `.global(qos: .utility)` to eliminate
/// per-launch `DispatchQueue` creation and teardown overhead.
private final class SubprocessQueuePool: @unchecked Sendable {
    static let shared = SubprocessQueuePool(count: 16)

    private let queues: [DispatchQueue]
    private let lock = NSLock()
    private var nextIndex = 0

    init(count: Int) {
        queues = (0..<count).map { index in
            DispatchQueue(label: "com.graftty.subprocess.\(index)", target: .global(qos: .utility))
        }
    }

    func next() -> DispatchQueue {
        let index = lock.withLock { () -> Int in
            let current = nextIndex
            nextIndex = (nextIndex + 1) % queues.count
            return current
        }
        return queues[index]
    }
}

/// Waits for the command's PID, independently of any descendants that
/// inherited its pipes. Both platforms spawn with the same signal and fd rules.
final class SpawnedSubprocess: TerminableSubprocess, @unchecked Sendable {
    enum OutputTarget: Sendable {
        case pipe(RawPipe)
        case fileHandle(FileHandle)

        var writeDescriptor: Int32 {
            switch self {
            case .pipe(let pipe): pipe.writeFD
            case .fileHandle(let handle): handle.fileDescriptor
            }
        }
    }

    var executablePath: String?
    var arguments: [String]?
    var currentDirectoryPath: String?
    var environment: [String: String]?
    /// Nil inherits the app's stdin.
    var standardInput: FileHandle?
    /// Nil inherits the app's stream.
    var standardOutput: OutputTarget?
    var standardError: OutputTarget?
    var terminationHandler: (@Sendable (SpawnedSubprocess) -> Void)?

    private let queue: DispatchQueue
    private let lock = NSLock()
    private var pid: pid_t = 0
    private var running = false
    /// Nil until exit, and after it when another waiter reaped the child.
    private var status: Int32?
    /// `waitpid(2)`; tests inject one whose status another waiter took (CLI-1.9).
    private let reap: @Sendable (pid_t, UnsafeMutablePointer<Int32>, Int32) -> pid_t

    init(
        queue: DispatchQueue = SubprocessQueuePool.shared.next(),
        reap: @escaping @Sendable (pid_t, UnsafeMutablePointer<Int32>, Int32) -> pid_t = { waitpid($0, $1, $2) }
    ) {
        self.queue = queue
        self.reap = reap
    }

    var isRunning: Bool { lock.withLock { running } }

    /// The exit status as `Process.terminationStatus` reports it. Throws
    /// ECHILD when another waiter reaped the child first, losing it (CLI-1.9).
    func reapedStatus() throws -> Int32 {
        guard let status = lock.withLock({ status }) else { throw POSIXError(.ECHILD) }
        return status
    }

    func closeWritePipes() {
        if case .pipe(let pipe) = standardOutput { pipe.closeWrite() }
        if case .pipe(let pipe) = standardError { pipe.closeWrite() }
    }

    func run() throws {
        guard let executablePath else { throw POSIXError(.ENOENT) }
        let spawned = try SpawnedProcessGroup.spawn(
            executablePath: executablePath, args: arguments ?? [],
            env: environment,
            directory: currentDirectoryPath, resetsSignals: true,
            standardInput: standardInput?.fileDescriptor,
            standardOutput: standardOutput?.writeDescriptor ?? STDOUT_FILENO,
            standardError: standardError?.writeDescriptor ?? STDERR_FILENO,
            closeDescriptors: [])
        // The child holds its own copies; the readers see EOF once it and
        // any descendants close them.
        closeWritePipes()
        lock.withLock {
            pid = spawned
            running = true
        }
        #if canImport(Darwin)
        let exit = DispatchSource.makeProcessSource(identifier: spawned, eventMask: .exit, queue: queue)
        exit.setEventHandler {
            exit.cancel()
            self.collectExit()
        }
        exit.activate()
        #else
        // Linux has no dispatch process source. Wait outside the dispatch pool,
        // then hop onto `queue` so exit handling serializes with pipe reads.
        Thread {
            var info = siginfo_t()
            while waitid(P_PID, id_t(spawned), &info, WEXITED | WNOWAIT) == -1, errno == EINTR {}
            self.queue.async {
                self.collectExit()
            }
        }.start()
        #endif
    }

    /// SIGTERM, as `Process.terminate()` sends; a no-op once the child exited.
    func terminate() { signal(SIGTERM) }

    func killIfRunning() { signal(SIGKILL) }

    /// The reaper clears `running` under the same lock before calling `reap`,
    /// so no late signal can target a PID released by `waitpid` (`CLI-1.8`).
    private func signal(_ signal: Int32) {
        lock.withLock {
            guard running else { return }
            _ = kill(pid, signal)
        }
    }

    /// Transitions `running` to false under `lock` so concurrent signal calls
    /// stop before reaping begins (`CLI-1.8`), then releases `lock` across the
    /// blocking `waitpid` call so `isRunning` and signal checks never stall.
    private func collectExit() {
        let childPID: pid_t? = lock.withLock {
            guard running else { return nil }
            running = false
            return pid
        }
        guard let childPID else { return }
        var raw: Int32 = 0
        var reaped: pid_t
        repeat { reaped = reap(childPID, &raw, 0) } while reaped == -1 && errno == EINTR
        if reaped == childPID {
            // Exit code, or the signal number for an uncaught signal, as
            // `Process.terminationStatus` reports them.
            let signal = raw & 0x7F
            let exitStatus = signal == 0 ? (raw >> 8) & 0xFF : signal
            lock.withLock {
                status = exitStatus
            }
        }
        let handler = terminationHandler
        terminationHandler = nil
        handler?(self)
    }
}
