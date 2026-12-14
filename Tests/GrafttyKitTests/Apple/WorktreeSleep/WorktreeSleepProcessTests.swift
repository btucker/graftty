import Darwin
import Foundation
import Testing
@testable import GrafttyKit

@Suite(.serialized)
struct WorktreeSleepProcessTests {
    @Test("@spec SLEEP-10: When automatic sleep signals an isolated verified process, the application shall preserve its process identity and resume the same process on wake.")
    func isolatedProcessSurvives() throws {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/cat")
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer {
            if process.isRunning { _ = kill(process.processIdentifier, SIGCONT) }
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
        }
        func requireEcho(_ byte: UInt8) throws {
            let message = Data([byte])
            try input.fileHandleForWriting.write(contentsOf: message)
            let reader = output.fileHandleForReading
            var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
            try #require(poll(&descriptor, 1, 5_000) == 1, "Child did not respond")
            let echo = try reader.read(upToCount: 1)
            try #require(echo == message)
        }
        // Wait for startup I/O to finish before sampling the idle child.
        try requireEcho(1)
        let initial = try #require(SleepProcessReader.sample(pid: process.processIdentifier))
        #expect(!initial.isStopped)
        let coordinator = WorktreeSleepCoordinator(read: { SleepProcessReader.sample(pid: $0.pid) },
            signal: SleepProcessReader.signal, persist: { _ in true }, recoveryReady: { true })
        try #require(coordinator.suspend(path: "/isolated-test", processes: [initial], recheck: { true }))
        #expect(SleepProcessReader.sample(pid: process.processIdentifier)?.isStopped == true)
        try #require(coordinator.wake(path: "/isolated-test"))
        try requireEcho(2)
        #expect(SleepProcessReader.sample(pid: process.processIdentifier)?.identity == initial.identity)
        #expect(process.isRunning)
    }

    @Test("@spec SLEEP-11: While a previously observed background process remains alive after reparenting, the application shall keep its original worktree awake until that process identity exits.")
    func detachedJobTracking() {
        let tracker = WorktreeSleepJobTracker()
        let task = SleepProcessIdentity(pid: 100, startTime: 200)
        #expect(!tracker.observe(path: "/w", descendants: [task], isAlive: { _ in true }))
        #expect(!tracker.observe(path: "/w", descendants: [], isAlive: { _ in true }))
        #expect(!tracker.observe(path: "/w", descendants: [], isAlive: { _ in nil }))
        #expect(tracker.observe(path: "/w", descendants: [], isAlive: { _ in false }))
        #expect(!tracker.observe(path: "/w", descendants: nil, isAlive: { _ in false }))
    }
}
