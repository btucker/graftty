import Foundation

@MainActor
public protocol HostTerminalDriver: AnyObject {
    func sessions() async throws -> Set<String>
    func sessionInventory() async throws -> ZmxLauncher.SessionInventory?
    func start(_ configuration: ZmxSpawnConfiguration) async throws
    func kill(_ session: String) async throws
    /// `kill(_:)` for a worktree that is going away. Also ends the processes under the
    /// session's shell that would outlive it.
    func killEndingProcesses(_ session: String) async throws
    func send(_ text: String, to session: String) async throws
    func show(_ session: String, lines: Int) async throws -> String
    func detachAll()
}

public extension HostTerminalDriver {
    func sessionInventory() async throws -> ZmxLauncher.SessionInventory? { nil }
    func killEndingProcesses(_ session: String) async throws { try await kill(session) }
}

/// Bootstraps zmx daemons and detaches once each daemon is live, leaving the
/// daemon and shell running without a redundant PTY or attach process per pane.
/// Each SSH viewer creates its own attach engine on demand.
@MainActor
public final class ZmxHostTerminalDriver: HostTerminalDriver {
    private final class InFlightStart {
        let engine: ZmxAttachEngine
        var task: Task<Void, Error>?
        var cancelled = false
        init(engine: ZmxAttachEngine) { self.engine = engine }
    }

    private let launcher: ZmxLauncher
    private var starting: [String: InFlightStart] = [:]

    public init(launcher: ZmxLauncher) { self.launcher = launcher }

    public func sessions() async throws -> Set<String> {
        let launcher = launcher
        return try await Task.detached { try launcher.listSessions() }.value
    }

    public func sessionInventory() async throws -> ZmxLauncher.SessionInventory? {
        let launcher = launcher
        return try await Task.detached(priority: .utility) { try launcher.listSessionInventory() }.value
    }

    public func start(_ configuration: ZmxSpawnConfiguration) async throws {
        let name = configuration.sessionName
        if let existing = starting[name], let task = existing.task {
            return try await task.value
        }
        let engine = ZmxAttachEngine(config: .init(zmxExecutable: launcher.executable,
            zmxDir: launcher.zmxDir, sessionName: name,
            workingDirectory: configuration.workingDirectory, spawnConfiguration: configuration,
            initialWindowSize: configuration.initialWindowSize))
        let stateLock = NSLock()
        var handshakeCompleted = false
        var childExited = false
        // Consume bootstrap output without retaining history in an AsyncStream.
        engine.onPTYData = { _ in stateLock.withLock { handshakeCompleted = true } }
        engine.onPTYSize = { _, _ in stateLock.withLock { handshakeCompleted = true } }
        engine.onExit = { stateLock.withLock { childExited = true } }
        let entry = InFlightStart(engine: engine)
        starting[name] = entry
        let task = Task<Void, Error> { @MainActor [weak self] in
            defer {
                if self?.starting[name] === entry {
                    self?.starting.removeValue(forKey: name)
                }
            }
            do {
                guard let self, !entry.cancelled else { throw CancellationError() }
                if (try? await self.sessions())?.contains(name) == true { return }
                guard !entry.cancelled else { throw CancellationError() }
                if let failure = configuration.shellLaunchFailure { throw HostRuntimeError.invalid(failure) }
                try await Task.detached { try engine.start() }.value
                // PTY spawn alone is not a successful daemon startup. Bound the
                // check so a bad shell/zmx executable produces a useful failure.
                let deadline = Date().addingTimeInterval(5)
                while !(try await self.sessions()).contains(name) {
                    if entry.cancelled { throw CancellationError() }
                    if stateLock.withLock({ childExited }) {
                        if (try await self.sessions()).contains(name) { break }
                        throw HostRuntimeError.invalid("zmx session exited before starting")
                    }
                    guard Date() < deadline else { throw HostRuntimeError.invalid("zmx session did not start") }
                    try await Task.sleep(for: .milliseconds(50))
                }
                // Wait briefly for the bootstrap client's Init handshake (which
                // seeds initialWindowSize) before detaching.
                let handshakeDeadline = Date().addingTimeInterval(0.25)
                while !entry.cancelled,
                      !stateLock.withLock({ handshakeCompleted || childExited }),
                      Date() < handshakeDeadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                await Task.detached { engine.close() }.value
            } catch {
                await Task.detached { engine.close() }.value
                throw error
            }
        }
        entry.task = task
        try await task.value
    }

    public func kill(_ session: String) async throws {
        if let entry = starting.removeValue(forKey: session) {
            entry.cancelled = true
            await Task.detached { entry.engine.close() }.value
        }
        let launcher = launcher
        let result = try await Task.detached {
            try ZmxRunner.captureAll(executable: launcher.executable, args: ["kill", "--force", session],
                env: launcher.subprocessEnv(from: ProcessInfo.processInfo.environment), timeout: 2)
        }.value
        let remaining = try await sessions()
        guard !remaining.contains(session) else {
            throw HostRuntimeError.invalid(result.stderr)
        }
    }

    public func killEndingProcesses(_ session: String) async throws {
        try await launcher.endingProcesses(sessionName: session) { try await kill(session) }
    }

    public func send(_ text: String, to session: String) async throws {
        let launcher = launcher
        try await Task.detached { try launcher.send(sessionName: session, text: text) }.value
    }

    public func show(_ session: String, lines: Int) async throws -> String {
        let launcher = launcher
        return try await Task.detached {
            let result = try ZmxRunner.captureAll(executable: launcher.executable,
                args: ["history", session], env: launcher.subprocessEnv(from: ProcessInfo.processInfo.environment), timeout: 2)
            guard result.exitCode == 0 else { throw HostRuntimeError.invalid(result.stderr) }
            return ScrollbackTail.tail(result.stdout, lines: lines)
        }.value
    }

    public func detachAll() {
        for entry in starting.values {
            entry.cancelled = true
            let close: () -> Void = entry.engine.close
            close()
        }
        starting.removeAll()
    }
}
