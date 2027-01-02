#if os(macOS)
import Darwin
import Foundation

/// Claude in its own terminal, in the helper's pane.
final class ChatHelperTerminal: Sendable {
    let identity: ChatHelperClaude.Identity
    /// Gives its exit status, as a shell would report it.
    let exit: Task<Int32, Never>

    init(executable: URL, arguments: [String], environment: [String: String], directory: String, pane: ChatHelperPage) throws {
        let pid = try SpawnedProcessGroup.spawn(
            executable: executable, args: arguments, env: environment, directory: directory, resetsSignals: true,
            standardInput: pane.input, standardOutput: pane.output, standardError: pane.output, closeDescriptors: [])
        identity = ChatHelperClaude.Identity(pid: pid) ?? .init(pid: pid, start: 0)
        pane.give(to: pid)
        let (ended, continuation) = AsyncStream<Int32>.makeStream()
        exit = Task {
            for await status in ended { return status }
            return 1
        }
        Thread.detachNewThread {
            var info = siginfo_t(), status: Int32 = 0
            while true {
                let result = waitid(P_PID, id_t(pid), &info, WEXITED | WSTOPPED | WNOWAIT)
                if result == -1, errno == EINTR { continue }
                guard result == 0, info.si_code == CLD_STOPPED else { break }
                // No shell is in front of it that could continue it.
                killpg(pid, SIGCONT)
            }
            // Until it is waited for, no other group can get its number.
            killpg(pid, SIGKILL)
            while waitpid(pid, &status, 0) == -1, errno == EINTR {}
            let signal = status & 0x7F
            continuation.yield(signal == 0 ? (status >> 8) & 0xFF : 128 + signal)
            continuation.finish()
        }
    }
}
#endif
