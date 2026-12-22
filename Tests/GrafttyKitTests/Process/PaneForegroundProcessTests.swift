#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Testing
@testable import GrafttyKit

// PtyProcessTests is serialized because concurrent forks can deadlock.
extension PtyProcessTests {
    @Test("@spec TERM-5.22: When the application checks whether a pane is running something, it shall read the terminal's foreground process from the kernel, treating a shell at its prompt or an exited shell as idle.")
    func foregroundProcessFollowsTheShell() async throws {
        let child = try PtyProcess.spawn(argv: ["/bin/sh", "-i"], env: ["PATH": "/bin:/usr/bin", "PS1": "$ "])
        try await expect(.idle, pid: child.pid)
        write(child.masterFD, "sleep 60\n", 9)
        try await expect(.running(name: "sleep"), pid: child.pid)
        write(child.masterFD, "\u{3}", 1)
        try await expect(.idle, pid: child.pid)
        end(child)
        #expect(PaneForegroundProcess.read(rootPID: child.pid) == .idle)
    }

    @Test func aPaneWithoutAShellIsRunningItsCommand() async throws {
        let child = try PtyProcess.spawn(argv: ["/bin/sleep", "60"], env: [:])
        defer { end(child) }
        try await expect(.running(name: "sleep"), pid: child.pid)
    }

    /// A headless host starts a command this way when the user's shell is not
    /// zsh or bash. Without job control the command stays in the shell's group.
    @Test func aCommandInANonInteractiveShellIsRunning() async throws {
        let child = try PtyProcess.spawn(argv: ["/bin/sh", "-c", "/bin/cat\nexec /bin/sh -i"], env: ["PATH": "/bin:/usr/bin"])
        defer { end(child) }
        try await expect(.running(name: "cat"), pid: child.pid)
        write(child.masterFD, "\u{4}", 1)
        try await expect(.idle, pid: child.pid)
    }

    /// macOS keeps a killed session leader in exit until its output is read or
    /// the master closes, so waiting first would hang.
    private func end(_ child: PtyProcess.Spawned) {
        kill(child.pid, SIGKILL)
        close(child.masterFD)
        var status: Int32 = 0
        waitpid(child.pid, &status, 0)
    }

    private func expect(_ expected: PaneForegroundProcess, pid: pid_t) async throws {
        for _ in 0..<100 where PaneForegroundProcess.read(rootPID: pid) != expected {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(PaneForegroundProcess.read(rootPID: pid) == expected)
    }
}
