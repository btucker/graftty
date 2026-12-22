#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import GrafttyProtocol

/// What a pane's terminal is running, read from the kernel.
public enum PaneForegroundProcess: Equatable, Sendable {
    /// The shell itself has the terminal, or it already exited.
    case idle
    case running(name: String?)
    /// The kernel gave no answer.
    case unknown

    private static let shells: Set<String> = [
        "zsh", "bash", "fish", "sh", "dash", "ksh", "tcsh", "csh", "nu", "pwsh", "xonsh", "elvish",
    ]

    /// `rootPID` is the process the pane was started with, normally a shell.
    /// An interactive shell gives each command its own process group and makes
    /// that group the terminal's foreground group.
    public static func read(rootPID: Int32) -> Self {
        guard rootPID > 1 else { return .unknown }
        guard let groups = groups(ofPID: rootPID) else {
            return kill(rootPID, 0) == -1 && errno == ESRCH ? .idle : .unknown
        }
        if let name = ProcessAncestryReader.processName(forPID: rootPID), !shells.contains(name) {
            return .running(name: name)
        }
        guard groups.foreground > 0 else { return .unknown }
        guard groups.foreground != groups.own else { return .idle }
        return .running(name: ProcessAncestryReader.processName(forPID: groups.foreground))
    }

    private static func groups(ofPID pid: Int32) -> (own: Int32, foreground: Int32)? {
        #if os(Linux)
        return LinuxProcessStat.read(pid: pid).map { ($0.processGroup, $0.foregroundGroup) }
        #else
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return (Int32(bitPattern: info.pbi_pgid), Int32(bitPattern: info.e_tpgid))
        #endif
    }
}

/// Work that closing a pane would end.
public struct PaneRunningWork: Equatable, Sendable {
    /// Nil when the terminal is busy but the process has no readable name.
    public var name: String?

    public init(name: String?) { self.name = name }

    public var message: String {
        "\(name.map { "“\($0)”" } ?? "A process") is still running. Closing the pane ends it."
    }

    /// Tells a viewer to ask its user before it repeats the close.
    public var refusal: PaneControlResponse {
        .error(code: PaneControlResponse.runningProcessCode, message: message)
    }
}
