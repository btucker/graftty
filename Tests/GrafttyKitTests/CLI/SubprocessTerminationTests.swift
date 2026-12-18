import Foundation
import Testing
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
@testable import GrafttyKit

@Suite("Subprocess termination")
struct SubprocessTerminationTests {
    /// Swift concurrency runs `Subprocess.run` on dispatch worker threads,
    /// which block SIGTERM. A Linux child spawned from one inherited that mask,
    /// so every timeout waited out the SIGKILL grace (#736).
    @Test("@spec CLI-1.7: When the application stops a subprocess on timeout or cancellation, the application shall deliver SIGTERM to a child that does not handle it so the child exits without waiting for the SIGKILL escalation, whichever thread launched it.")
    func terminateStopsAChildWithoutTheKillEscalation() async throws {
        let child = try SubprocessTestChild()
        defer { child.finish() }
        let scheduler = ManualSubprocessScheduler()
        defer { scheduler.finish() }
        var launch = SubprocessLaunch(
            executable: "/bin/sh", arguments: child.arguments(),
            directory: child.root.path, timeout: .seconds(30), timeoutLabel: "sh")
        launch.scheduler = scheduler.scheduler
        let run = Task { try await Subprocess.run(launch) }
        try #require(await child.readyPID() != nil)

        let timeout = try #require(await scheduler.nextAction())
        timeout.run() // SIGTERM only; the SIGKILL escalation stays pending.
        let result = try await subprocessResult(run)
        #expect(throws: CLIError.self) { _ = try result.get() }
    }

    @Test("@spec CLI-1.8: If the Linux reaper collects a stopped subprocess while its SIGKILL escalation is checking that the child still runs, then the application shall not signal the PID the reaper released.")
    func escalationNeverSignalsAReleasedPID() throws {
        // Clean up only children this test has not reaped: signalling a
        // reaped PID is the hazard under test.
        var unreaped: [pid_t] = []
        defer {
            for pid in unreaped {
                _ = kill(pid, SIGKILL)
                var status: Int32 = 0
                _ = waitpid(pid, &status, 0)
            }
        }
        let child = try Self.sleeper()
        unreaped.append(child)
        let reused = try Self.sleeper()
        unreaped.append(reused)
        let process = ReapedDuringRunningCheck(childPID: child, reusedPID: reused)
        let scheduler = ManualSubprocessScheduler()
        defer { scheduler.finish() }
        let termination = SubprocessTermination(process: process, scheduler: scheduler.scheduler)
        try termination.start()
        termination.stop(timedOut: true)
        let escalation = try #require(scheduler.pendingAction())
        escalation.run()

        // A SIGKILL sent by the escalation is already pending and outranks
        // this SIGTERM, so the exit signal says which one stopped it.
        _ = kill(reused, SIGTERM)
        var status: Int32 = 0
        let reapedReused = waitpid(reused, &status, 0) == reused
        if reapedReused { unreaped.removeAll { $0 == reused } }
        #expect(reapedReused)
        #expect(status & 0x7F == SIGTERM)
    }

    @Test("@spec CLI-1.9: If another waiter already reaped a subprocess so that its exit status is lost, then the application shall report the lost status as an error instead of exit status 0, or report the timeout or cancellation that stopped the child.")
    func lostExitStatusIsAnError() async throws {
        var exited = SubprocessLaunch(executable: "/bin/sh", arguments: ["-c", "exit 3"], timeoutLabel: "sh")
        exited.reap = Self.lostStatus
        let exit = try await subprocessResult(Task { try await Subprocess.run(exited) })
        #expect(throws: POSIXError(.ECHILD)) { _ = try exit.get() }

        let child = try SubprocessTestChild()
        defer { child.finish() }
        let scheduler = ManualSubprocessScheduler()
        defer { scheduler.finish() }
        var stopped = SubprocessLaunch(
            executable: "/bin/sh", arguments: child.arguments(),
            directory: child.root.path, timeout: .seconds(30), timeoutLabel: "sh")
        stopped.reap = Self.lostStatus
        stopped.scheduler = scheduler.scheduler
        let run = Task { try await Subprocess.run(stopped) }
        try #require(await child.readyPID() != nil)
        try #require(await scheduler.nextAction()).run()
        let timeout = try await subprocessResult(run)
        #expect(throws: CLIError.timedOut(command: "sh", seconds: 30)) { _ = try timeout.get() }
    }

    @Test("Completed subprocess cancels its armed timeout timer")
    func timeoutTimerIsCancelledWhenSubprocessExitsBeforeDeadline() async throws {
        let child = try SubprocessTestChild()
        defer { child.finish() }
        let scheduler = ManualSubprocessScheduler()
        defer { scheduler.finish() }
        var launch = SubprocessLaunch(
            executable: "/bin/sh",
            arguments: child.arguments(),
            directory: child.root.path,
            timeout: .seconds(30),
            timeoutLabel: "sh"
        )
        launch.scheduler = scheduler.scheduler
        let run = Task { try await Subprocess.run(launch) }
        try #require(await child.readyPID() != nil)
        let timeout = try #require(await scheduler.nextAction())
        #expect(timeout.seconds == 30)
        // Release the child cleanly before its timeout fires.
        child.finish()
        let output = try await subprocessResult(run).get()
        #expect(output.status == 0)
        #expect(scheduler.isCancelled(timeout))
        #expect(scheduler.cancelledCount == 1)

        // Production dispatch scheduler also suppresses cancelled actions.
        let fired = FlagBox()
        let cancel = SubprocessScheduler.dispatch.schedule(0.05) { fired.set() }
        cancel()
        try await Task.sleep(for: .milliseconds(120))
        #expect(!fired.isSet)
    }

    @Test("SubprocessTermination.start releases lock across process.run and catches concurrent stop")
    func terminationLockIsReleasedAcrossProcessRunAndCatchesConcurrentStop() throws {
        // 1. Fast exit during process.run() must not block on termination.lock.
        let fastExitReached = FlagBox()
        let fastProcess = HookedSubprocess()
        let fastTermination = SubprocessTermination(process: fastProcess)
        fastProcess.setOnRun {
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                fastTermination.finish()
                fastExitReached.set()
                done.signal()
            }
            #expect(done.wait(timeout: .now() + 2) == .success)
        }
        try fastTermination.start()
        #expect(fastExitReached.isSet)

        // 2. Concurrent stop() during process.run() before isRunning flips true
        //    must not deadlock and must still deliver SIGTERM + schedule SIGKILL.
        let scheduler = ManualSubprocessScheduler()
        defer { scheduler.finish() }
        let stoppingProcess = HookedSubprocess()
        let stopTermination = SubprocessTermination(process: stoppingProcess, scheduler: scheduler.scheduler)
        stoppingProcess.setOnRun {
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                stopTermination.stop(timedOut: false)
                done.signal()
            }
            #expect(done.wait(timeout: .now() + 2) == .success)
        }
        try stopTermination.start()
        #expect(stoppingProcess.terminateCount == 1)
        let escalation = try #require(scheduler.pendingAction())
        #expect(escalation.seconds == 2)
    }

    @Test("""
    @spec PERF-1.94: When SpawnedSubprocess reaps an exited child in collectExit(), it shall clear running under its lock before calling waitpid and release the lock across waitpid so concurrent isRunning and signal checks never block while still preventing signals to a reaped PID.
    """)
    func collectExitReleasesLockAcrossBlockingWaitpid() async throws {
        try Self.verifyCollectExitReleasesLockAcrossBlockingWaitpid()

        // Also verify pooled Subprocess.run launches work cleanly with String paths.
        let output = try await Subprocess.run(SubprocessLaunch(
            executable: "/bin/sh",
            arguments: ["-c", "printf ok"],
            directory: NSTemporaryDirectory(),
            timeoutLabel: "sh"
        ))
        #expect(output.status == 0)
        #expect(String(decoding: output.stdout, as: UTF8.self) == "ok")
    }

    private static func verifyCollectExitReleasesLockAcrossBlockingWaitpid() throws {
        let enteredReap = DispatchSemaphore(value: 0)
        let releaseReap = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)

        let process = SpawnedSubprocess(reap: { pid, status, options in
            enteredReap.signal()
            _ = releaseReap.wait(timeout: .now() + 5)
            return waitpid(pid, status, options)
        })
        process.executablePath = "/bin/sh"
        process.arguments = ["-c", "exit 7"]
        process.terminationHandler = { _ in
            finished.signal()
        }
        try process.run()

        // Wait until collectExit() is parked inside reap().
        #expect(enteredReap.wait(timeout: .now() + 5) == .success)

        // While reap() is blocked, isRunning and terminate()/killIfRunning() must
        // return immediately without contending on the process lock.
        let probeDone = DispatchSemaphore(value: 0)
        let observedRunning = FlagBox()
        DispatchQueue.global().async {
            if process.isRunning { observedRunning.set() }
            process.terminate()
            process.killIfRunning()
            probeDone.signal()
        }
        #expect(probeDone.wait(timeout: .now() + 2) == .success, "collectExit must not hold lock across blocking waitpid")
        #expect(!observedRunning.isSet, "running must already be false before waitpid begins")

        releaseReap.signal()
        #expect(finished.wait(timeout: .now() + 5) == .success)
        #expect(try process.reapedStatus() == 7)
    }

    /// Another waiter collects the status first.
    private static let lostStatus: @Sendable (pid_t, UnsafeMutablePointer<Int32>, Int32) -> pid_t = { pid, status, options in
        _ = waitpid(pid, status, options)
        errno = ECHILD
        return -1
    }

    private static func sleeper() throws -> pid_t {
        // Corelibs' `FileHandle.nullDevice` has no usable descriptor.
        let null = open("/dev/null", O_WRONLY | O_CLOEXEC)
        guard null >= 0 else { throw POSIXError(.EIO) }
        defer { close(null) }
        return try SpawnedProcessGroup.spawn(
            executable: URL(fileURLWithPath: "/bin/sleep"), args: ["30"], env: [:], resetsSignals: true,
            standardOutput: null, standardError: nil, closeDescriptors: [])
    }
}

/// A stopped child whose reaper runs, releasing its PID to `reusedPID`, just
/// after the first `isRunning` check that follows SIGTERM.
private final class ReapedDuringRunningCheck: TerminableSubprocess, @unchecked Sendable {
    private let lock = NSLock()
    private let childPID: pid_t
    private let reusedPID: pid_t
    private var terminated = false
    private var reaped = false

    init(childPID: pid_t, reusedPID: pid_t) {
        self.childPID = childPID
        self.reusedPID = reusedPID
    }

    var isRunning: Bool {
        lock.withLock {
            defer { if terminated { reaped = true } }
            return !reaped
        }
    }

    /// What a PID read separate from the running check would see.
    var processIdentifier: Int32 { lock.withLock { reaped ? reusedPID : childPID } }

    func run() {}

    func terminate() { lock.withLock { terminated = true } }

    func killIfRunning() {
        lock.withLock {
            if !reaped { _ = kill(childPID, SIGKILL) }
        }
    }
}

private final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// Calls a test hook during `run()` before marking itself running, so tests can
/// verify `SubprocessTermination.start()` does not hold its lock across `run()`.
private final class HookedSubprocess: TerminableSubprocess, @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var terminated = 0
    private var onRun: (@Sendable () -> Void)?

    var isRunning: Bool { lock.withLock { running } }
    var terminateCount: Int { lock.withLock { terminated } }

    func setOnRun(_ hook: @escaping @Sendable () -> Void) {
        lock.withLock { onRun = hook }
    }

    func run() {
        let hook: (@Sendable () -> Void)? = lock.withLock {
            let current = onRun
            onRun = nil
            return current
        }
        hook?()
        lock.withLock { running = true }
    }

    func terminate() { lock.withLock { terminated += 1 } }
    func killIfRunning() {}
}
