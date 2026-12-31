#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import GrafttyProtocol

/// Finds and ends the processes that would outlive a deleted worktree. `zmx kill`
/// signals only the shell's own process group, and agents run tools in others.
public enum WorktreeProcesses {
    /// How long a process may take to exit after SIGTERM before SIGKILL.
    static let grace: Duration = .seconds(2)

    /// A process that cannot be mistaken for a later one with its PID.
    struct Identity: Hashable {
        let pid: pid_t
        let startTime: Int64

        init(pid: pid_t, startTime: Int64) {
            self.pid = pid
            self.startTime = startTime
        }

        init?(pid: pid_t) {
            guard let startTime = Self.startTime(of: pid) else { return nil }
            self.init(pid: pid, startTime: startTime)
        }

        init(_ process: DetachedProcess) { self.init(pid: process.pid, startTime: process.startTime) }

        var isRunning: Bool { Self.startTime(of: pid) == startTime }

        /// Nil for a process that has exited. Linux keeps its entry until its parent
        /// reaps it, which a container's first process may never do.
        private static func startTime(of pid: pid_t) -> Int64? {
            #if os(Linux)
            guard LinuxProcessStat.read(pid: pid)?.hasExited == false else { return nil }
            #endif
            return ProcessIdentityReader.startTimeMicroseconds(ofPID: pid)
        }
    }

    // MARK: - Processes under a terminal

    /// `root` and everything under it. Take this before ending `root`: its children
    /// move to launchd when it exits, which loses the link between them.
    static func tree(of root: pid_t) -> Set<Identity> {
        guard root > 1 else { return [] }
        return Set(ProcessTreeWalker().descendants(of: root).compactMap(Identity.init(pid:)))
    }

    /// Ends `processes` and anything they start meanwhile, except Graftty itself and
    /// the processes it runs under, as when a development build runs in a terminal.
    static func end(_ processes: Set<Identity>, grace: Duration = grace) async {
        let spared = ownProcessChain()
        var remaining = processes.filter { !spared.contains($0.pid) }
        signal(remaining, SIGTERM)
        let deadline = ContinuousClock.now + grace
        while ContinuousClock.now < deadline {
            let children = startedMeanwhile(by: remaining, sparing: spared)
            signal(children, SIGTERM)
            remaining = remaining.union(children).filter(\.isRunning)
            guard !remaining.isEmpty else { return }
            // Finish even if the caller was canceled, so that no process gets half the cleanup.
            await Task.detached { try? await Task.sleep(for: .milliseconds(50)) }.value
        }
        signal(remaining.union(startedMeanwhile(by: remaining, sparing: spared)), SIGKILL)
    }

    private static func startedMeanwhile(by processes: Set<Identity>, sparing spared: Set<pid_t>) -> Set<Identity> {
        let running = processes.filter(\.isRunning)
        let trees = ProcessTreeWalker().descendants(rootedAt: running.map(\.pid))
        return Set(trees.values.joined().compactMap(Identity.init(pid:)))
            .subtracting(processes).filter { !spared.contains($0.pid) }
    }

    private static func signal(_ processes: Set<Identity>, _ number: Int32) {
        for process in processes where process.isRunning { _ = kill(process.pid, number) }
    }

    private static func ownProcessChain() -> Set<pid_t> {
        var chain: Set<pid_t> = []
        var pid = getpid()
        while pid > 1, chain.insert(pid).inserted, let entry = ProcessAncestryReader.entry(forPID: pid) {
            pid = entry.parentPID
        }
        return chain
    }

    // MARK: - Detached processes

    /// Processes without a terminal or parent that came from this worktree: they
    /// carry one of its session names, or run in its directory.
    public static func detached(worktreePath: String, sessionNames: Set<String>) async -> [DetachedProcess] {
        await Task.detached {
            findDetached(worktreePath: worktreePath, sessionNames: sessionNames)
        }.value
    }

    /// What a removal does with the detached processes. Take it before Git deletes the
    /// directory, because Linux can't tell afterwards which processes ran there.
    public struct DetachedCleanup: Sendable {
        private let ending: [DetachedProcess]
        private let keeping: [DetachedProcess]

        /// `chosen` can come from another device, so only processes of this worktree count.
        public init(worktreePath: String, sessionNames: Set<String>, ending chosen: [DetachedProcess]) async {
            let found = await detached(worktreePath: worktreePath, sessionNames: sessionNames)
            ending = found.filter { process in chosen.contains { $0.isSameProcess(as: process) } }
            keeping = found.filter { process in !chosen.contains { $0.isSameProcess(as: process) } }
        }

        /// Ends the chosen processes with everything under them. Returns those left running.
        public func finish() async -> [DetachedProcess] {
            var processes: Set<Identity> = []
            for process in ending where Identity(process).isRunning { processes.formUnion(tree(of: process.pid)) }
            if !processes.isEmpty { await end(processes) }
            return keeping.filter { Identity($0).isRunning }
        }
    }

    private static func findDetached(worktreePath: String, sessionNames: Set<String>) -> [DetachedProcess] {
        let paths = Set([worktreePath, CanonicalPath.canonicalize(worktreePath)])
        let spared = ownProcessChain()
        let children = ProcessTreeWalker().children()
        return adopters(children).flatMap { children[$0, default: []] }.sorted().compactMap { pid in
            // An updated program's old executable has no path any more, but it keeps its name.
            guard !spared.contains(pid), let identity = Identity(pid: pid),
                  let executable = SleepProcessReader.executable(pid: pid) ?? ProcessAncestryReader.processName(forPID: pid)
            else { return nil }
            // A session's own daemon. `zmx kill` ends it.
            guard programName(executable) != "zmx" else { return nil }
            let arguments = ProcessArguments.read(pid: pid)
            guard isFrom(paths, sessionNames, cwd: PIDCwdReader.cwd(ofPID: pid), environment: arguments?.environment ?? [:]) else { return nil }
            let tree = ProcessTreeWalker.subtree(of: pid, children: children)
            return DetachedProcess(pid: pid, startTime: identity.startTime,
                                   name: displayName(executable: executable, arguments: arguments?.arguments ?? []),
                                   ports: Set(tree.flatMap(ProcessListeningPortReader.listeningTCPPorts(ofPID:))).sorted())
        }
    }

    /// The processes that adopt orphans: launchd or init, and a systemd user manager.
    private static func adopters(_ children: [pid_t: [pid_t]]) -> [pid_t] {
        #if os(Linux)
        return [1] + children[1, default: []].filter { LinuxProcessStat.read(pid: $0)?.commandName == "systemd" }
        #else
        return [1]
        #endif
    }

    static func isFrom(_ worktreePaths: Set<String>, _ sessionNames: Set<String>, cwd: String?, environment: [String: String]) -> Bool {
        if let session = environment["ZMX_SESSION"], sessionNames.contains(session) { return true }
        guard let cwd else { return false }
        return worktreePaths.contains { cwd == $0 || cwd.hasPrefix($0 + "/") }
    }

    /// Linux adds a suffix to the path of a program that an update replaced.
    private static func programName(_ executable: String) -> String {
        let name = (executable as NSString).lastPathComponent
        let suffix = " (deleted)"
        return name.hasSuffix(suffix) ? String(name.dropLast(suffix.count)) : name
    }

    private static let interpreters: Set<String> = ["node", "bun", "deno", "ruby", "perl", "java", "sh", "bash", "zsh", "tsx", "python"]

    /// The program, and the script when an interpreter runs one: `node server.ts`.
    static func displayName(executable: String, arguments: [String]) -> String {
        let program = programName(executable)
        let family = String(program.lowercased().prefix { $0.isLetter })
        guard interpreters.contains(family) else { return program }
        for argument in arguments.dropFirst() {
            if hidesScript(argument, family: family) { break }
            guard !argument.hasPrefix("-") else { continue }
            return "\(program) \((argument as NSString).lastPathComponent)"
        }
        return program
    }

    /// Whether code or the script's own arguments follow `option`, rather than a
    /// script's path. Either can hold secrets. Short options combine, as in `-euxc`.
    private static func hidesScript(_ option: String, family: String) -> Bool {
        // A lone hyphen reads the script from standard input.
        if ["-", "--eval", "--print"].contains(option.prefix { $0 != "=" }) { return true }
        guard option.hasPrefix("-"), !option.hasPrefix("--") else { return false }
        let codeOptions: String = switch family {
        case "sh", "bash", "zsh": "cs"
        case "python": "c"
        case "java": ""
        case "perl": "eE"
        default: "ep"
        }
        return option.contains { codeOptions.contains($0) }
    }
}
