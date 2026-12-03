import Foundation
import GrafttyProtocol
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// One foreground Git process. Reading the PTY master respects the slave's
/// echo settings, including Git disabling echo when it prompts for a token.
final class ProjectSetupTerminal {
    private let child: PtyProcess.Spawned
    private var pending = Data()
    private var grid = PtyProcess.WindowSize(cols: 80, rows: 24)
    private(set) var exitStatus: Int32?

    init(arguments: [String], directory: URL) throws {
        var environment = CLIRunner.enrichedEnvironment()
        environment["TERM"] = "xterm-256color"
        environment["GIT_TERMINAL_PROMPT"] = "1"
        environment.removeValue(forKey: "GIT_ASKPASS")
        environment.removeValue(forKey: "SSH_ASKPASS")
        environment["SSH_ASKPASS_REQUIRE"] = "never"
        child = try PtyProcess.spawn(argv: arguments, env: environment, currentDirectory: directory,
                                     initialSize: (80, 24))
        let flags = fcntl(child.masterFD, F_GETFL)
        guard flags >= 0, fcntl(child.masterFD, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw POSIXError(.EIO)
        }
    }

    deinit {
        if exitStatus == nil {
            _ = kill(-child.pid, SIGKILL)
            _ = kill(child.pid, SIGKILL)
            while waitpid(child.pid, nil, 0) < 0 && errno == EINTR {}
        }
        _ = GrafttyPOSIX.close(child.masterFD)
    }

    func exchange(input: Data, cols: UInt16, rows: UInt16) throws -> ProjectTerminalOutput {
        guard input.count <= 8192, pending.count + input.count <= 65536 else {
            throw LinuxHostSetupError.invalidPlan("Terminal input exceeded the buffer.")
        }
        if exitStatus == nil {
            let newGrid = PtyProcess.WindowSize(cols: cols, rows: rows)
            if cols > 0, rows > 0, newGrid != grid {
                try? PtyProcess.resize(masterFD: child.masterFD, windowSize: newGrid)
                grid = newGrid
            }
            pending.append(input)
            if !pending.isEmpty {
                let written = pending.withUnsafeBytes { GrafttyPOSIX.write(child.masterFD, $0.baseAddress, $0.count) }
                if written > 0 { pending.removeFirst(written) }
                else if errno != EAGAIN && errno != EINTR && errno != EIO { throw POSIXError(.EIO) }
            }
            var status: Int32 = 0
            let waited = waitpid(child.pid, &status, WNOHANG)
            if waited < 0 && errno == ECHILD {
                exitStatus = 1
            } else if waited == child.pid {
                exitStatus = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
            }
        }
        let output = Subprocess.drainChunk(fd: child.masterFD) ?? Data()
        // Return all trailing PTY output before announcing the exit.
        return .init(bytes: output, exitStatus: output.isEmpty ? exitStatus : nil)
    }
}
