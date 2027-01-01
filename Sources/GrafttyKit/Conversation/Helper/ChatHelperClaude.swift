#if os(macOS)
import Darwin
import Foundation

/// One running Claude in a process group of its own.
final class ChatHelperClaude: Sendable {
    enum Output: Sendable { case line(Data), ended }

    /// Names one process, also after its number went to another.
    struct Identity: Codable, Equatable, Sendable {
        let pid: pid_t
        let start: Int64

        init(pid: pid_t, start: Int64) {
            self.pid = pid
            self.start = start
        }

        init?(pid: pid_t) {
            guard let start = ProcessIdentityReader.startTimeMicroseconds(ofPID: pid) else { return nil }
            self.init(pid: pid, start: start)
        }

        var isRunning: Bool { ProcessIdentityReader.startTimeMicroseconds(ofPID: pid) == start }
    }

    let identity: Identity
    /// What it wrote until it ended, and then its end.
    let output: AsyncStream<Output>
    private let input: FileHandle
    private let errors: LineReader
    private let writing = DispatchQueue(label: "com.graftty.chat-helper.claude-input")

    init(executable: URL, arguments: [String], environment: [String: String], directory: String) throws {
        let pipes = [Pipe(), Pipe(), Pipe()]
        let handles = pipes.flatMap { [$0.fileHandleForReading, $0.fileHandleForWriting] }
        for handle in handles where fcntl(handle.fileDescriptor, F_SETFD, FD_CLOEXEC) != 0 { throw LocalIPC.posixError() }
        input = pipes[0].fileHandleForWriting
        guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw LocalIPC.posixError() }
        let pid = try SpawnedProcessGroup.spawn(
            executable: executable, args: arguments, env: environment, directory: directory, resetsSignals: true,
            standardInput: pipes[0].fileHandleForReading.fileDescriptor, standardOutput: pipes[1].fileHandleForWriting.fileDescriptor,
            standardError: pipes[2].fileHandleForWriting.fileDescriptor, closeDescriptors: [])
        // The system no longer tells when a process started that has ended already.
        identity = Identity(pid: pid) ?? Identity(pid: pid, start: 0)
        for handle in [pipes[0].fileHandleForReading, pipes[1].fileHandleForWriting, pipes[2].fileHandleForWriting] { try? handle.close() }

        let (output, continuation) = AsyncStream<Output>.makeStream()
        self.output = output
        let lines = LineReader(pipes[1].fileHandleForReading) { continuation.yield(.line($0)) }
        errors = LineReader(pipes[2].fileHandleForReading) { _ in }
        Thread.detachNewThread { [errors] in
            var info = siginfo_t()
            while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == -1, errno == EINTR {}
            // Until it is waited for, no other group can get its number.
            killpg(pid, SIGKILL)
            for reader in [lines, errors] { reader.finish(within: 1) }
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1, errno == EINTR {}
            continuation.yield(.ended)
            continuation.finish()
        }
    }

    func write(_ line: Data) {
        // It can take long to read, and when it is gone `output` says so.
        writing.async { [input] in try? input.write(contentsOf: line + [10]) }
    }

    /// The end of what it wrote to its error output.
    var complaint: String { errors.tail }

    func end(patience: Duration) async { await Self.end(identity, patience: patience) }

    /// Ends a Claude with everything that it started. Commands in the background have groups of their own.
    static func end(_ claude: Identity, patience: Duration) async {
        guard claude.isRunning else { return }
        let started = ProcessTreeWalker().descendants(of: claude.pid).filter { $0 != claude.pid }.compactMap(Identity.init)
        let leadsGroup = getpgid(claude.pid) == claude.pid
        func signal(_ number: Int32) { _ = leadsGroup ? killpg(claude.pid, number) : kill(claude.pid, number) }
        signal(SIGTERM)
        let deadline = SuspendingClock.now + patience
        while claude.isRunning, SuspendingClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        if claude.isRunning { signal(SIGKILL) }
        for process in started where process.isRunning { kill(process.pid, SIGKILL) }
        while claude.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
    }
}

/// Reads lines on a thread of its own until the other side closes, or for a short time after nobody is left to write.
private final class LineReader: @unchecked Sendable {
    private static let tailBytes = 4096

    private let lock = NSLock()
    private let done = DispatchSemaphore(value: 0)
    private var isStopped = false
    private var end = Data()

    init(_ handle: FileHandle, onLine: @escaping @Sendable (Data) -> Void) {
        Thread.detachNewThread { [self] in
            read(handle, onLine)
            try? handle.close()
            done.signal()
        }
    }

    var tail: String { lock.withLock { String(decoding: end, as: UTF8.self) } }

    func finish(within seconds: Double) {
        if done.wait(timeout: .now() + seconds) == .success { return }
        lock.withLock { isStopped = true }
        done.wait()
    }

    private func read(_ handle: FileHandle, _ onLine: (Data) -> Void) {
        var pending = Data(), bytes = [UInt8](repeating: 0, count: 64 * 1024)
        while !lock.withLock({ isStopped }) {
            var descriptor = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 200) != 0 else { continue }
            let count = Darwin.read(handle.fileDescriptor, &bytes, bytes.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            lock.withLock { end = Data((end + bytes[..<count]).suffix(Self.tailBytes)) }
            var unread = bytes[..<count]
            while let newline = unread.firstIndex(of: 10) {
                onLine(pending + unread[..<newline])
                pending = Data()
                unread = unread[(newline + 1)...]
            }
            pending += unread
        }
        if !pending.isEmpty { onLine(pending) }
    }
}
#endif
