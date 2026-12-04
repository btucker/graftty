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
    var capture: Capture = .pipes
    /// Optional rolling capture limit and observer, used by worktree creation.
    var captureLimit: Int?
    var onOutput: (@Sendable (Data) -> Void)?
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

/// Runs a delayed stop action. Production uses GCD; tests inject a manual
/// scheduler so they fire the timeout and the SIGKILL escalation themselves
/// instead of waiting on wall-clock timers (CLI-1.3).
struct SubprocessScheduler: Sendable {
    let after: @Sendable (_ seconds: TimeInterval, _ action: @escaping @Sendable () -> Void) -> Void

    static let dispatch = SubprocessScheduler { seconds, action in
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: action)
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
        let process = SpawnedSubprocess(reap: launch.reap)
        process.environment = launch.environment
        process.executableURL = URL(fileURLWithPath: launch.executable)
        process.arguments = launch.arguments
        process.currentDirectoryURL = launch.directory.map { URL(fileURLWithPath: $0) }

        var openedHandles: [FileHandle] = []
        defer { for handle in openedHandles { try? handle.close() } }
        if let input = launch.standardInput {
            let handle = try FileHandle(forReadingFrom: input)
            openedHandles.append(handle)
            process.standardInput = handle
        }

        let buffers = PipeBuffers(limit: launch.captureLimit, onOutput: launch.onOutput)
        var files: (directory: URL, stdout: URL, stderr: URL)?
        defer { if let files { try? FileManager.default.removeItem(at: files.directory) } }
        switch launch.capture {
        case .pipes:
            // Drain while the child runs: waiting for exit before reading
            // would leave a child that fills the ~64 KB pipe buffer blocked
            // on write forever. The termination handler then reads what is
            // left (CLI-1.4); each stream's reads share one lock, so the two
            // never interleave chunks.
            let stdout = Pipe()
            let stderr = Pipe()
            buffers.stdout.attach(stdout)
            buffers.stderr.attach(stderr)
            process.standardOutput = stdout
            process.standardError = stderr
        case .files:
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("graftty-process-\(UUID().uuidString)")
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            let stdoutURL = directory.appendingPathComponent("stdout")
            let stderrURL = directory.appendingPathComponent("stderr")
            files = (directory, stdoutURL, stderrURL)
            try Data().write(to: stdoutURL)
            try Data().write(to: stderrURL)
            let stdout = try FileHandle(forWritingTo: stdoutURL)
            openedHandles.append(stdout)
            let stderr = try FileHandle(forWritingTo: stderrURL)
            openedHandles.append(stderr)
            process.standardOutput = stdout
            process.standardError = stderr
        }

        let termination = SubprocessTermination(
            process: process, killGrace: Subprocess.seconds(of: launch.killGrace), scheduler: launch.scheduler)
        // A lost exit status (CLI-1.9) is reported only after the timeout
        // and cancellation that may have stopped the child.
        let status: Result<Int32, Error> = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { process in
                    termination.finish()
                    // The child is dead, so everything it wrote is already in
                    // the pipes. Read it now instead of waiting for EOF, which
                    // a background child that inherited a pipe, or a
                    // readability callback queued behind a busy dispatch pool,
                    // can hold back (CLI-1.4). A no-op for `.files` capture.
                    buffers.stdout.finish()
                    buffers.stderr.finish()
                    continuation.resume(returning: Result { try process.reapedStatus() })
                }
                do {
                    try termination.start()
                    if let timeout = launch.timeout {
                        termination.armTimeout(after: seconds(of: timeout))
                    }
                } catch {
                    termination.finish()
                    buffers.stdout.finish()
                    buffers.stderr.finish()
                    continuation.resume(throwing: error)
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
    static func drainChunk(fd: Int32, upTo limit: Int? = nil) -> Data? {
        // The final drain already knows how many bytes remain. A live pipe
        // callback can also represent EOF, which still needs one read.
        let available = limit ?? max(1, pendingByteCount(fd) ?? 4096)
        guard available > 0 else { return nil }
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
    /// A closed descriptor reads as empty.
    static func readWithoutBlocking(_ fd: Int32) -> Data {
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else { return Data() }
        // Once the child has exited, everything it wrote is already in the
        // pipe. Read only that much: a background writer refilling the pipe
        // would otherwise keep this loop, and the caller, going (CLI-1.4).
        var remaining = pendingByteCount(fd) ?? 1 << 20
        var result = Data()
        // Stops at EOF, or at EAGAIN when the pipe is empty but still open.
        while remaining > 0, let chunk = drainChunk(fd: fd, upTo: remaining) {
            result.append(chunk)
            remaining -= chunk.count
        }
        return result
    }

    /// `Duration` → seconds as a `Double`, for `DispatchQueue.asyncAfter`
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
/// lock orders launch, stop, and the kill check. The process checks that its
/// child is unreaped under the same lock as its reaper, so a late action
/// cannot signal a PID the reaper released (CLI-1.8).
///
/// Delayed actions capture this object, and it holds the `Process`, weakly.
/// `DispatchQueue.asyncAfter` retains a scheduled closure until its deadline,
/// so a strong capture would keep a fast command's `Process` and pipe
/// descriptors alive for the rest of a long timeout (CLI-1.2). An action that
/// fires after the process finished is a no-op.
final class SubprocessTermination: @unchecked Sendable {
    private let killGrace: TimeInterval
    private let scheduler: SubprocessScheduler

    private let lock = NSLock()
    private weak var process: (any TerminableSubprocess)?
    private var isFinished = false
    private var stopRequested = false
    private var _didTimeout = false

    init(process: any TerminableSubprocess, killGrace: TimeInterval = 2, scheduler: SubprocessScheduler = .dispatch) {
        self.process = process
        self.killGrace = killGrace
        self.scheduler = scheduler
    }

    var didTimeout: Bool { lock.withLock { _didTimeout } }

    /// Launches the process unless a cancellation already stopped it.
    func start() throws {
        try lock.withLock {
            guard !stopRequested else { throw CancellationError() }
            try process?.run()
        }
    }

    func armTimeout(after seconds: Double) {
        guard !lock.withLock({ isFinished }) else { return }
        scheduler.after(seconds) { [weak self] in self?.stop(timedOut: true) }
    }

    /// Called once the process has exited (or failed to launch).
    func finish() {
        lock.withLock { isFinished = true }
    }

    func stop(timedOut: Bool) {
        let signalled = lock.withLock { () -> Bool in
            guard !isFinished else { return false }
            stopRequested = true
            guard let process, process.isRunning else { return false }
            if timedOut { _didTimeout = true }
            process.terminate()
            return true
        }
        if signalled {
            scheduler.after(killGrace) { [weak self] in self?.killIfRunning() }
        }
    }

    private func killIfRunning() {
        lock.withLock {
            guard !isFinished, let process else { return }
            process.killIfRunning()
        }
    }
}

/// Captured stdout and stderr of one piped subprocess.
private final class PipeBuffers: Sendable {
    let stdout: PipeStream
    let stderr: PipeStream

    init(limit: Int?, onOutput: (@Sendable (Data) -> Void)?) {
        stdout = PipeStream(limit: limit, onOutput: onOutput)
        stderr = PipeStream(limit: limit, onOutput: onOutput)
    }
}

/// Serializes live reads with the final drain after the child exits.
private final class PipeStream: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Data()
    private var source: DispatchSourceRead?

    private let limit: Int?
    private let onOutput: (@Sendable (Data) -> Void)?

    init(limit: Int?, onOutput: (@Sendable (Data) -> Void)?) {
        self.limit = limit
        self.onOutput = onOutput
    }

    private func append(_ chunk: Data) {
        bytes.append(chunk)
        if let limit, bytes.count > limit { bytes = Data(bytes.suffix(limit)) }
        onOutput?(chunk)
    }

    var data: Data { lock.withLock { bytes } }

    func attach(_ pipe: Pipe) {
        let fd = pipe.fileHandleForReading.fileDescriptor
        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .utility))
        // libdispatch may still reference the descriptor after cancel() returns.
        reader.setCancelHandler { withExtendedLifetime(pipe) {} }
        reader.setEventHandler { [weak self] in self?.drainAvailable(fd: fd) }
        source = reader
        reader.activate()
    }

    private func drainAvailable(fd: Int32) {
        lock.withLock {
            guard let source else { return }
            // This is the pipe's only reader. The final drain removes the
            // source under this same lock before it consumes any bytes.
            if source.data == 0 {
                // Linux may report hangup while the pipe still holds bytes.
                // Deliver them even if the child closed stdout long before exit.
                append(Subprocess.readWithoutBlocking(fd))
                source.cancel()
                self.source = nil
            } else if let chunk = Subprocess.drainChunk(fd: fd, upTo: Int(source.data)) {
                append(chunk)
            } else {
                source.cancel()
                self.source = nil
            }
        }
    }

    func finish() {
        lock.withLock {
            guard let source else { return }
            self.source = nil
            append(Subprocess.readWithoutBlocking(Int32(source.handle)))
            source.cancel()
        }
    }
}

/// Waits for the command's PID, independently of any descendants that
/// inherited its pipes. Both platforms spawn with the same signal and fd rules.
final class SpawnedSubprocess: TerminableSubprocess, @unchecked Sendable {
    var executableURL: URL?
    var arguments: [String]?
    var currentDirectoryURL: URL?
    var environment: [String: String]?
    /// Nil inherits the app's stdin.
    var standardInput: FileHandle?
    /// A `Pipe` or `FileHandle`; nil inherits the app's stream.
    var standardOutput: Any?
    var standardError: Any?
    var terminationHandler: (@Sendable (SpawnedSubprocess) -> Void)?

    private let lock = NSLock()
    private var pid: pid_t = 0
    private var running = false
    /// Nil until exit, and after it when another waiter reaped the child.
    private var status: Int32?
    /// `waitpid(2)`; tests inject one whose status another waiter took (CLI-1.9).
    private let reap: @Sendable (pid_t, UnsafeMutablePointer<Int32>, Int32) -> pid_t

    init(reap: @escaping @Sendable (pid_t, UnsafeMutablePointer<Int32>, Int32) -> pid_t = { waitpid($0, $1, $2) }) {
        self.reap = reap
    }

    var isRunning: Bool { lock.withLock { running } }

    /// The exit status as `Process.terminationStatus` reports it. Throws
    /// ECHILD when another waiter reaped the child first, losing it (CLI-1.9).
    func reapedStatus() throws -> Int32 {
        guard let status = lock.withLock({ status }) else { throw POSIXError(.ECHILD) }
        return status
    }

    func run() throws {
        guard let executableURL else { throw POSIXError(.ENOENT) }
        let spawned = try SpawnedProcessGroup.spawn(
            executable: executableURL, args: arguments ?? [],
            env: environment,
            directory: currentDirectoryURL?.path, resetsSignals: true,
            standardInput: standardInput?.fileDescriptor,
            standardOutput: Self.writeDescriptor(standardOutput) ?? STDOUT_FILENO,
            standardError: Self.writeDescriptor(standardError) ?? STDERR_FILENO,
            closeDescriptors: [])
        // The child holds its own copies; the readers see EOF once it and
        // any descendants close them.
        for case let pipe as Pipe in [standardOutput, standardError] {
            try? pipe.fileHandleForWriting.close()
        }
        lock.withLock {
            pid = spawned
            running = true
        }
        #if canImport(Darwin)
        let exit = DispatchSource.makeProcessSource(identifier: spawned, eventMask: .exit, queue: .global(qos: .utility))
        exit.setEventHandler {
            exit.cancel()
            self.collectExit()
        }
        exit.activate()
        #else
        // Linux has no dispatch process source. Wait outside the dispatch pool.
        Thread {
            var info = siginfo_t()
            while waitid(P_PID, id_t(spawned), &info, WEXITED | WNOWAIT) == -1, errno == EINTR {}
            self.collectExit()
        }.start()
        #endif
    }

    /// SIGTERM, as `Process.terminate()` sends; a no-op once the child exited.
    func terminate() { signal(SIGTERM) }

    func killIfRunning() { signal(SIGKILL) }

    /// The reaper releases the PID under the same lock.
    private func signal(_ signal: Int32) {
        lock.withLock {
            guard running else { return }
            _ = kill(pid, signal)
        }
    }

    /// The child has exited but still owns its PID until this locked wait.
    private func collectExit() {
        var raw: Int32 = 0
        lock.withLock {
            running = false
            var reaped: pid_t
            repeat { reaped = reap(pid, &raw, 0) } while reaped == -1 && errno == EINTR
            guard reaped == pid else { return }
            // Exit code, or the signal number for an uncaught signal, as
            // `Process.terminationStatus` reports them.
            let signal = raw & 0x7F
            status = signal == 0 ? (raw >> 8) & 0xFF : signal
        }
        let handler = terminationHandler
        terminationHandler = nil
        handler?(self)
    }

    private static func writeDescriptor(_ stream: Any?) -> Int32? {
        switch stream {
        case let pipe as Pipe: pipe.fileHandleForWriting.fileDescriptor
        case let handle as FileHandle: handle.fileDescriptor
        default: nil
        }
    }
}
