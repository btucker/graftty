import Foundation
import Testing
@testable import GrafttyKit

@Suite("Subprocess pipe capture")
struct SubprocessPipeEOFTests {
    /// Before CLI-1.4 the termination handler blocked until both readability
    /// callbacks reported EOF. On Linux those callbacks can queue behind it,
    /// so commands randomly waited out the five-second EOF timeout (twenty of
    /// these took 25 s in `swift:6.2.3-noble`).
    @Test("@spec CLI-1.4: When a piped subprocess exits, the application shall return all of its output without waiting out an end-of-file timeout.")
    func exitReturnsOutputWithoutAnEOFWait() async throws {
        for _ in 0..<20 {
            let started = ContinuousClock.now
            let output = try await Subprocess.run(SubprocessLaunch(
                executable: "/bin/sh",
                arguments: ["-c", "head -c 200000 /dev/zero | tr '\\0' a; printf tail; printf oops >&2"],
                timeoutLabel: "sh"
            ))
            let elapsed = ContinuousClock.now - started
            #expect(output.stdout.count == 200_004)
            #expect(output.stdout.suffix(4) == Data("tail".utf8))
            #expect(output.stderr == Data("oops".utf8))
            // A fast command; the EOF timeout alone took five seconds.
            #expect(elapsed < .milliseconds(4500), "took \(elapsed)")
        }
    }

    @Test("@spec CLI-1.10: When a running subprocess closes an output pipe, the application shall deliver its buffered output to the streaming observer before the subprocess exits.")
    func closingOutputFlushesProgressBeforeExit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let received = root.appendingPathComponent("received")
        let output = try await Subprocess.run(.init(
            executable: "/bin/sh",
            arguments: ["-c", "printf 'progress!'; exec 1>&-; while [ ! -f received ]; do sleep 0.01; done"],
            directory: root.path,
            onOutput: { chunk in
                if chunk.contains(0x21) { try? Data().write(to: received) }
            },
            timeout: .seconds(5), timeoutLabel: "sh"))
        #expect(output.stdout == Data("progress!".utf8))
        #expect(output.status == 0)
    }

    /// The exit drain reads what the pipe held when the child exited. A
    /// background writer that keeps refilling the pipe must not extend it:
    /// unbounded, it captured tens of megabytes of a descendant's output and
    /// kept the caller waiting on that writer's schedule.
    @Test("The exit drain stops at what the pipe held, however fast a writer refills it")
    func exitDrainIsBoundedByPendingBytes() throws {
        let pipe = Pipe()
        let writer = pipe.fileHandleForWriting.fileDescriptor
        // Non-blocking, so the writer notices `stop` even with the pipe full.
        _ = fcntl(writer, F_SETFL, fcntl(writer, F_GETFL) | O_NONBLOCK)
        let stop = ManagedAtomicFlag()
        let finished = DispatchSemaphore(value: 0)
        let thread = Thread {
            let chunk = [UInt8](repeating: 0x61, count: 4096)
            while !stop.isSet {
                _ = chunk.withUnsafeBytes { write(writer, $0.baseAddress, $0.count) }
            }
            finished.signal()
        }
        thread.start()
        defer {
            stop.set()
            _ = finished.wait(timeout: .now() + 5)
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
        }
        // Let the writer fill the pipe before draining.
        let filled = Date().addingTimeInterval(2)
        var pending: Int32 = 0
        while pending == 0, Date() < filled {
            _ = Subprocess.pendingByteCount(pipe.fileHandleForReading.fileDescriptor).map { pending = Int32($0) }
            Thread.sleep(forTimeInterval: 0.001)
        }

        let drained = Subprocess.readWithoutBlocking(pipe.fileHandleForReading.fileDescriptor)

        // A pipe holds at most a few hundred kilobytes; an unbounded drain
        // keeps up with the writer for megabytes.
        #expect(drained.count > 0)
        #expect(drained.count <= 1 << 20, "drained \(drained.count) bytes")
    }

    /// A background child that inherits the pipes keeps them open after the
    /// command exits. The callback used to block in `read(upToCount:)` until
    /// that child exited, so the command waited out the EOF timeout and came
    /// back with no output. On Linux, swift-corelibs-foundation's `Process`
    /// reports termination only once every process holding the socket it
    /// creates at launch has closed it; the Linux launch path waits on the
    /// command's own PID instead (#736).
    @Test("@spec CLI-1.6: When a subprocess exits while a background descendant still holds its inherited output pipes, the application shall return the command's output and exit status without waiting for that descendant to exit.")
    func heldPipeDoesNotDelayOrLoseOutput() async throws {
        let started = ContinuousClock.now
        let output = try await Subprocess.run(SubprocessLaunch(
            executable: "/bin/sh",
            arguments: ["-c", "echo out; echo err >&2; sleep 8 & exit 3"],
            timeoutLabel: "sh"
        ))
        let elapsed = ContinuousClock.now - started

        #expect(output.status == 3)
        #expect(String(decoding: output.stdout, as: UTF8.self) == "out\n")
        #expect(String(decoding: output.stderr, as: UTF8.self) == "err\n")
        #expect(elapsed < .milliseconds(4500), "returned after \(elapsed)")
    }

    @Test("Concurrent piped subprocesses return exact stdout, stderr, and exit status")
    func concurrentSubprocessesReturnExactOutput() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<40 {
                group.addTask {
                    let expectedOut = "out-\(i)-\(String(repeating: "x", count: (i % 5) * 2048))\n"
                    let expectedErr = "err-\(i)\n"
                    let exitCode = Int32(i % 7)
                    let output = try await Subprocess.run(SubprocessLaunch(
                        executable: "/bin/sh",
                        arguments: ["-c", "printf '%s' \"$1\"; printf '%s' \"$2\" >&2; exit \(exitCode)", "sh", expectedOut, expectedErr],
                        timeout: .seconds(15),
                        timeoutLabel: "sh"
                    ))
                    #expect(output.status == exitCode)
                    #expect(String(decoding: output.stdout, as: UTF8.self) == expectedOut)
                    #expect(String(decoding: output.stderr, as: UTF8.self) == expectedErr)
                }
            }
            try await group.waitForAll()
        }
    }

    @Test("Multi-chunk streaming with rolling captureLimit preserves exact bytes without scratch aliasing")
    func streamingRollingLimitPreservesExactBytes() async throws {
        let streamed = LockedDataCollector()
        let lineCount = 40_000 // ~200 KiB across multiple 64 KiB reads
        let limit = 8192
        let output = try await Subprocess.run(SubprocessLaunch(
            executable: "/bin/sh",
            arguments: ["-c", "awk 'BEGIN { for (i = 0; i < \(lineCount); i++) printf \"%05d\\n\", i }'"],
            captureLimit: limit,
            onOutput: { chunk in streamed.append(chunk) },
            timeout: .seconds(15),
            timeoutLabel: "sh"
        ))
        #expect(output.status == 0)
        let all = streamed.snapshot()
        #expect(all.count == lineCount * 6)
        #expect(output.stdout.count == limit)
        #expect(output.stdout == Data(all.suffix(limit)))
        #expect(String(decoding: all.prefix(12), as: UTF8.self) == "00000\n00001\n")
        #expect(String(decoding: all.suffix(6), as: UTF8.self) == "39999\n")
    }

    @Test("Spawn failure with pipe capture throws ENOENT cleanly without hanging")
    func failedSpawnCleansUpRawPipes() async throws {
        await #expect(throws: POSIXError(.ENOENT)) {
            _ = try await Subprocess.run(SubprocessLaunch(
                executable: "/nonexistent-graftty-\(UUID().uuidString)",
                arguments: [],
                timeout: .seconds(5),
                timeoutLabel: "missing"
            ))
        }
    }
}

private final class LockedDataCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ chunk: Data) { lock.withLock { data.append(chunk) } }
    func snapshot() -> Data { lock.withLock { data } }
}

/// A set-once flag shared with the writer thread.
private final class ManagedAtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
