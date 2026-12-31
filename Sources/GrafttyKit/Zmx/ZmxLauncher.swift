import Foundation

/// Resolves the bundled `zmx` binary and translates Graftty pane
/// identifiers into zmx invocations.
///
/// # Lifetime
/// Created once at app startup with the resolved executable URL. The
/// UI and control requests use `liveSessionNames()` for asynchronous probes.
/// Run synchronous subprocess operations such as `kill` on a background queue.
public final class ZmxLauncher: Sendable {
    public enum SendError: Swift.Error, Equatable, LocalizedError {
        case unavailable
        case timedOut
        case failed(exitCode: Int32, message: String)

        public var errorDescription: String? {
            switch self {
            case .unavailable:
                return "zmx executable is unavailable"
            case .timedOut:
                return "zmx send timed out"
            case .failed(_, let message):
                return message.isEmpty ? "zmx send failed" : message
            }
        }
    }

    /// Short TTL for `liveSessionNames()` results so back-to-back probes share
    /// a single `zmx list` invocation while still reflecting external
    /// session changes promptly.
    public static let defaultLiveSessionCacheTTL: Duration = .milliseconds(500)

    /// URL to the `zmx` binary. May point to a path that does not exist;
    /// callers should consult `isAvailable` before assuming usability.
    public let executable: URL

    /// `ZMX_DIR` value to pass to every spawned `zmx` invocation. Scopes
    /// our daemons under app support so they don't collide with a
    /// user-private `zmx` running in Terminal.app.
    public let zmxDir: URL

    private let liveSessionCacheTTL: Duration
    private let monotonicNow: @Sendable () -> ContinuousClock.Instant
    private let customSessionQuery: (@Sendable () throws -> Set<String>)?
    private let liveSessionCache = LiveSessionCache()

    public init(executable: URL, zmxDir: URL) {
        self.executable = executable
        self.zmxDir = zmxDir
        self.liveSessionCacheTTL = Self.defaultLiveSessionCacheTTL
        self.monotonicNow = { ContinuousClock.now }
        self.customSessionQuery = nil
    }

    init(
        executable: URL,
        zmxDir: URL,
        liveSessionCacheTTL: Duration = ZmxLauncher.defaultLiveSessionCacheTTL,
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        querySessions: (@Sendable () throws -> Set<String>)? = nil
    ) {
        self.executable = executable
        self.zmxDir = zmxDir
        self.liveSessionCacheTTL = liveSessionCacheTTL
        self.monotonicNow = monotonicNow
        self.customSessionQuery = querySessions
    }

    /// Invalidates the short-TTL `liveSessionNames()` cache and detaches any
    /// in-flight probe so subsequent callers query fresh session state.
    public func invalidateLiveSessionCache() {
        liveSessionCache.invalidate()
    }

    /// The app's `ZMX_DIR`: `~/Library/Application Support/Graftty/zmx/`.
    /// The app and the CLI both derive it here so they agree on where
    /// sessions and their logs live.
    public static var defaultZmxDir: URL {
        let appSupport = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return appSupport
            .appendingPathComponent("Graftty", isDirectory: true)
            .appendingPathComponent("zmx", isDirectory: true)
    }

    /// Convenience init that defaults `zmxDir` to `defaultZmxDir`.
    public convenience init(executable: URL) {
        self.init(executable: executable, zmxDir: Self.defaultZmxDir)
    }

    /// True when the binary at `executable` exists and is executable by
    /// the current process.
    public var isAvailable: Bool {
        FileManager.default.isExecutableFile(atPath: executable.path)
    }

    /// Path to the per-session log file the zmx daemon writes to.
    /// `ZmxPIDLookup` parses these for the `pty spawned session=… pid=<N>`
    /// line to recover the inner-shell PID (used by the right-click
    /// "Move to current worktree" menu, PWD-1.1).
    public func logFile(forSession sessionName: String) -> URL {
        zmxDir
            .appendingPathComponent("logs", isDirectory: true)
            .appendingPathComponent("\(sessionName).log")
    }

    /// Deterministic mapping from a pane session ID to a zmx session name.
    /// **Do not change this mapping** without a migration strategy —
    /// changing it orphans every existing user's daemons.
    ///
    /// Returns `"graftty-" + first-8-hex-of-uuid`. 32 bits of namespace
    /// uniqueness within a single user's `ZMX_DIR` is ample for the
    /// expected concurrent-pane count (dozens, not millions).
    public static func sessionName(for sessionID: PaneSessionID) -> String {
        sessionName(for: sessionID.id)
    }

    /// Instance overload for callers that already hold a launcher.
    public func sessionName(for sessionID: PaneSessionID) -> String {
        ZmxLauncher.sessionName(for: sessionID)
    }

    private static let lowercaseHex: [UInt8] = Array("0123456789abcdef".utf8)
    private static let sessionPrefix: [UInt8] = Array("graftty-".utf8)

    /// Temporary compatibility overload for integration tests and callers
    /// not yet migrated to `PaneSessionID`.
    public static func sessionName(for paneID: UUID) -> String {
        let u = paneID.uuid
        return String(unsafeUninitializedCapacity: 16) { buffer in
            for i in 0..<8 { buffer[i] = Self.sessionPrefix[i] }
            let hex = Self.lowercaseHex
            buffer[8]  = hex[Int(u.0 >> 4)]
            buffer[9]  = hex[Int(u.0 & 0x0f)]
            buffer[10] = hex[Int(u.1 >> 4)]
            buffer[11] = hex[Int(u.1 & 0x0f)]
            buffer[12] = hex[Int(u.2 >> 4)]
            buffer[13] = hex[Int(u.2 & 0x0f)]
            buffer[14] = hex[Int(u.3 >> 4)]
            buffer[15] = hex[Int(u.3 & 0x0f)]
            return 16
        }
    }

    /// Instance overload for callers that already hold a launcher.
    public func sessionName(for paneID: UUID) -> String {
        ZmxLauncher.sessionName(for: paneID)
    }

    /// The single-string command to hand to `ghostty_surface_config_s.command`.
    /// Single-quotes the executable path so spaces or shell metacharacters
    /// in the install path don't break the spawn.
    ///
    /// Graftty itself does *not* use this for its panes. Native panes use
    /// host-managed I/O and spawn the argv form directly; this helper stays
    /// around so tests and shell-based survival checks can run zmx through
    /// `sh -c`.
    public func attachCommand(sessionName: String) -> String {
        invalidateLiveSessionCache()
        // Defensively shell-quote the session name even though sessionName(for:)
        // emits only [a-z0-9-] today — future callers may pass user-supplied
        // names, and an unquoted shell-metachar in the command string would
        // be a code-injection footgun for libghostty's spawn path.
        return "\(shellQuote(executable.path)) attach \(shellQuote(sessionName)) $SHELL"
    }

    /// Argv form of the attach invocation when Graftty wants zmx to apply
    /// its documented default behavior of spawning `$SHELL` as a login
    /// shell. The caller is responsible for setting `env["SHELL"]` to the
    /// resolved user shell so zmx exec's the intended binary.
    ///
    /// Use this for every shell EXCEPT bash with agent hooks enabled —
    /// bash login mode ignores `--rcfile` (the mechanism the agent-hooks
    /// shim depends on), so bash-with-hooks must keep an explicit
    /// positional shell pointing at the launcher script. ZMX-6.6, ZMX-6.7.
    public func attachArgv(sessionName: String) -> [String] {
        invalidateLiveSessionCache()
        return [executable.path, "attach", sessionName]
    }

    /// Argv form of the attach invocation with an explicit user-shell
    /// positional. Use this only when zmx's default login-shell spawn is
    /// the wrong choice — currently bash with agent hooks enabled (the
    /// launcher must run with `--rcfile`, which login bash ignores).
    /// Tests that need a deterministic shell binary also use this overload.
    ///
    /// The caller is responsible for supplying the resolved user-shell
    /// path — the function appends it verbatim. `execve` passes argv
    /// without re-expansion, and zmx does not re-interpret shell
    /// metacharacters in the command arg, so any `$SHELL` resolution
    /// must happen on the caller side.
    public func attachArgv(sessionName: String, userShell: String) -> [String] {
        invalidateLiveSessionCache()
        return [executable.path, "attach", sessionName, userShell]
    }

    /// Env additions that should accompany every zmx invocation Graftty
    /// makes (both inline subprocess calls AND the libghostty-spawned
    /// `zmx attach` PTY child). Caller merges with any existing env.
    public func envAdditions() -> [String: String] {
        ["ZMX_DIR": zmxDir.path]
    }

    /// Env vars whose inherited value, if allowed to leak into any
    /// downstream spawn (libghostty shell, CLIRunner subprocess, zmx
    /// attach), would hijack that spawn to operate on the *parent
    /// shell's* scope instead of the one Graftty asked for. Stripped
    /// once at `GrafttyApp.init()` so every spawn mechanism — direct
    /// or libghostty-mediated — sees a clean env.
    ///
    /// - `ZMX_SESSION`: zmx's `attach <positional>` silently prefers
    ///   `$ZMX_SESSION` over its positional arg. Leaked from a parent
    ///   shell that lived inside a zmx session, every new pane's
    ///   `exec zmx attach 'graftty-<new-hex>' <shell>` hijacks to the
    ///   parent session. User-reported as "new worktree's Claude
    ///   swapped to an older worktree's Claude" (`ZMX-7.4`).
    /// - `GIT_DIR` / `GIT_WORK_TREE`: git's env-var-wins rule trumps
    ///   `currentDirectoryURL`. Every `GitRunner.run(at: repoPath)`
    ///   would redirect to the parent shell's `.git` dir, breaking
    ///   worktree discovery, stats, and PR resolution.
    ///
    /// `subprocessEnv` additionally strips `ZMX_SESSION` for inline
    /// subprocess calls; this sweep covers libghostty-spawned panes
    /// (which can't route through `subprocessEnv`) and all other
    /// consumers of `ProcessInfo.processInfo.environment`.
    public static let leakyEnvKeysToStripAtAppLaunch: Set<String> = [
        "ZMX_SESSION",
        "GIT_DIR",
        "GIT_WORK_TREE",
    ]

    /// Unset the env vars named in `leakyEnvKeysToStripAtAppLaunch`
    /// from the current process. Intended to be called exactly once,
    /// at `GrafttyApp.init()`, before any surface spawns. Modifies
    /// global process state (`unsetenv`), so callers beyond app
    /// startup should think twice — the point is that downstream
    /// `ProcessInfo.processInfo.environment` reads and libghostty's
    /// env inheritance both see the cleaned value (`ZMX-7.4`).
    public static func sanitizeProcessEnvironment() {
        for key in leakyEnvKeysToStripAtAppLaunch {
            _ = unsetenv(key)
        }
    }

    /// Produce a zmx-ready environment from `base`: applies `envAdditions`
    /// and strips `ZMX_SESSION`.
    ///
    /// Stripping ZMX_SESSION matters because zmx's `attach` prefers the
    /// env var over the positional session argument, so an inherited
    /// ZMX_SESSION (from a parent Graftty shell, or the developer's
    /// own terminal when running tests) silently overrides the session
    /// name we're trying to create. Symptom: `zmx attach X` emits
    /// `error: session "<parent's-session>" does not exist` and exits.
    public func subprocessEnv(from base: [String: String]) -> [String: String] {
        var env = base.merging(envAdditions()) { _, new in new }
        env.removeValue(forKey: "ZMX_SESSION")
        return env
    }

    /// `zmx kill --force <session>`. Synchronous; ignores nonzero exit
    /// (the most common nonzero is "session already gone" which is the
    /// successful outcome from our perspective). Logs are caller's
    /// responsibility — pipe stdout/stderr if needed.
    ///
    /// The caller is expected to dispatch this off the main thread.
    public func kill(sessionName: String) {
        invalidateLiveSessionCache()
        guard isAvailable else { return }
        _ = try? ZmxRunner.capture(
            executable: executable,
            args: ["kill", "--force", sessionName],
            env: subprocessEnv(from: ProcessInfo.processInfo.environment),
            timeout: 2.0
        )
        invalidateLiveSessionCache()
    }

    /// `kill(sessionName:)` for a worktree that is going away: also ends the processes
    /// under the shell that `zmx kill` leaves running, because agents start tools in
    /// process groups of their own.
    public func killEndingProcesses(sessionName: String) async {
        await endingProcesses(sessionName: sessionName) {
            try? await ZmxRunner.offload { self.kill(sessionName: sessionName) }
        }
    }

    func endingProcesses<T>(sessionName: String, kill: () async throws -> T) async rethrows -> T {
        let processes = (try? await ZmxRunner.offload { self.shellTree(sessionName: sessionName) }) ?? []
        do {
            let result = try await kill()
            await WorktreeProcesses.end(processes)
            return result
        } catch {
            // The worktree is going away whether or not zmx confirmed the kill.
            await WorktreeProcesses.end(processes)
            throw error
        }
    }

    /// The session's shell and everything under it. On a busy machine the list can time
    /// out or leave out the shell's PID, and there is no later chance to look.
    private func shellTree(sessionName: String) -> Set<WorktreeProcesses.Identity> {
        for _ in 0..<3 {
            guard let inventory = try? listSessionInventory() else { continue }
            if let shell = inventory.pids[sessionName] { return WorktreeProcesses.tree(of: shell) }
            guard inventory.sessions.contains(sessionName) else { return [] }
        }
        return []
    }

    /// Writes raw bytes to a live zmx session without requiring an attached
    /// Graftty surface. This is the recovery path for a persisted pane whose
    /// daemon survived surface eviction or app-state reconstruction.
    public func send(
        sessionName: String,
        text: String,
        timeout: TimeInterval = 2.0
    ) throws {
        guard isAvailable else { throw SendError.unavailable }
        let result: (stdout: String, stderr: String, exitCode: Int32)
        do {
            result = try ZmxRunner.captureAll(
                executable: executable,
                args: ["send", sessionName, text],
                env: subprocessEnv(from: ProcessInfo.processInfo.environment),
                timeout: timeout
            )
        } catch ZmxRunner.Error.timedOut {
            throw SendError.timedOut
        }
        guard result.exitCode == 0 else {
            throw SendError.failed(
                exitCode: result.exitCode,
                message: result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
    }

    /// `zmx list`. Returns the set of session names known to
    /// the zmx daemon set in our `ZMX_DIR`. Throws on launch failure;
    /// returns an empty set on parse failure or unavailability.
    public func listSessions() throws -> Set<String> {
        guard isAvailable else { return [] }
        let generation = liveSessionCache.currentGeneration()
        let sessions = try querySessionNames()
        liveSessionCache.recordFresh(sessions, ifGenerationMatches: generation, at: monotonicNow())
        return sessions
    }

    private func querySessionNames() throws -> Set<String> {
        if let customSessionQuery {
            return try customSessionQuery()
        }
        // `--short` leaves out a session whose daemon was too busy to answer the probe.
        return parseSessionInventory(try runList()).sessions
    }

    /// A coalesced, short-TTL cached listing for callers on the main actor or
    /// serving control requests. Concurrent callers share one in-flight
    /// `zmx list` subprocess, and local create/kill invalidations drop
    /// the cache immediately.
    public func liveSessionNames() async throws -> Set<String> {
        try await liveSessionCache.resolve(
            now: monotonicNow,
            ttl: liveSessionCacheTTL,
            fetch: { try self.querySessionNames() }
        )
    }

    /// A listing that starts after this call. A cached or in-flight one can predate
    /// a session's creation, so it cannot show that the session ended.
    public func confirmedSessionNames() async throws -> Set<String> {
        guard isAvailable else { throw SendError.unavailable }
        return try await ZmxRunner.offload { try self.listSessions() }
    }

    private func runList() throws -> String {
        try ZmxRunner.run(
            executable: executable,
            args: ["list"],
            env: subprocessEnv(from: ProcessInfo.processInfo.environment),
            timeout: 2.0
        )
    }

    public struct SessionInventory: Sendable, Equatable {
        public let sessions: Set<String>
        public let pids: [String: Int32]
        public init(sessions: Set<String>, pids: [String: Int32]) {
            self.sessions = sessions
            self.pids = pids
        }
    }

    /// Live session names and shell PIDs from a single `zmx list` call.
    public func listSessionInventory() throws -> SessionInventory {
        guard isAvailable else { return SessionInventory(sessions: [], pids: [:]) }
        let generation = liveSessionCache.currentGeneration()
        let inventory = parseSessionInventory(try runList())
        liveSessionCache.recordFresh(inventory.sessions, ifGenerationMatches: generation, at: monotonicNow())
        return inventory
    }

    /// Live shell PIDs from `zmx list`. Current daemons expose the shell
    /// PID here rather than writing a shell-spawn record to their logs.
    public func listSessionShellPIDs() throws -> [String: Int32] {
        try listSessionInventory().pids
    }

    func parseSessionInventory(_ output: String) -> SessionInventory {
        var sessions: Set<String> = []
        var pids: [String: Int32] = [:]
        for line in output.split(separator: Character("\n")) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard let nameField = fields.first(where: { $0.hasPrefix("name=") }) else { continue }
            let name = String(nameField.dropFirst(5))
            // A refused connection is a dead daemon's leftover socket. Any other probe
            // error, such as a timeout, comes from a daemon that is still there.
            guard !name.isEmpty, !fields.contains("err=ConnectionRefused") else { continue }
            sessions.insert(name)
            if let pidField = fields.first(where: { $0.hasPrefix("pid=") }),
               let pid = Int32(pidField.dropFirst(4)), pid > 0 {
                pids[name] = pid
            }
        }
        return SessionInventory(sessions: sessions, pids: pids)
    }

    func parseSessionShellPIDs(_ output: String) -> [String: Int32] {
        parseSessionInventory(output).pids
    }

    /// Whether the zmx daemon for the given session name is *known to be
    /// absent* from our `ZMX_DIR`. Returns `false` (i.e., "not missing")
    /// on any query failure — when zmx itself can't answer, we bias
    /// toward not fabricating a session-loss event, since spurious
    /// restarts are visible to the user and missed restarts are not.
    ///
    /// The legacy attach client's exit callback uses this on a background
    /// queue to distinguish a lost attachment from a completed shell.
    public func isSessionMissing(_ sessionName: String) -> Bool {
        guard isAvailable else { return false }
        guard let sessions = try? listSessions() else { return false }
        return !sessions.contains(sessionName)
    }

    /// Single-quote a string for use as a single shell token. Closes
    /// the quote, escapes any embedded single quotes, then reopens.
    private func shellQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Single-flight coalescing + short-TTL cache for `ZmxLauncher.liveSessionNames()`.
private final class LiveSessionCache: @unchecked Sendable {
    private final class Flight: @unchecked Sendable {
        let generation: UInt64
        var waiters: [CheckedContinuation<Set<String>, Error>] = []

        init(generation: UInt64) {
            self.generation = generation
        }
    }

    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var cached: (sessions: Set<String>, recordedAt: ContinuousClock.Instant)?
    private var activeFlight: Flight?

    func currentGeneration() -> UInt64 {
        lock.withLock { generation }
    }

    func invalidate() {
        lock.withLock {
            generation &+= 1
            cached = nil
            activeFlight = nil
        }
    }

    func recordFresh(_ sessions: Set<String>, ifGenerationMatches expectedGeneration: UInt64, at now: ContinuousClock.Instant) {
        lock.withLock {
            guard generation == expectedGeneration else { return }
            cached = (sessions: sessions, recordedAt: now)
        }
    }

    func resolve(
        now: @escaping @Sendable () -> ContinuousClock.Instant,
        ttl: Duration,
        fetch: @escaping @Sendable () throws -> Set<String>
    ) async throws -> Set<String> {
        if let hit = cachedIfFresh(now: now(), ttl: ttl) {
            return hit
        }

        return try await withCheckedThrowingContinuation { continuation in
            enum Action {
                case immediate(Set<String>)
                case joined
                case start(Flight)
            }

            let action: Action = lock.withLock {
                let currentNow = now()
                if let cached, cached.recordedAt.duration(to: currentNow) < ttl {
                    return .immediate(cached.sessions)
                }
                if let flight = activeFlight {
                    flight.waiters.append(continuation)
                    return .joined
                }
                let flight = Flight(generation: generation)
                flight.waiters.append(continuation)
                activeFlight = flight
                return .start(flight)
            }

            switch action {
            case .immediate(let sessions):
                continuation.resume(returning: sessions)
            case .joined:
                break
            case .start(let flight):
                Task.detached(priority: .utility) { [self] in
                    let result: Result<Set<String>, Error>
                    do {
                        let sessions = try await ZmxRunner.offload { try fetch() }
                        result = .success(sessions)
                    } catch {
                        result = .failure(error)
                    }
                    let waiters = self.lock.withLock { () -> [CheckedContinuation<Set<String>, Error>] in
                        if self.activeFlight === flight {
                            self.activeFlight = nil
                        }
                        if case .success(let sessions) = result, flight.generation == self.generation {
                            self.cached = (sessions: sessions, recordedAt: now())
                        }
                        let current = flight.waiters
                        flight.waiters.removeAll()
                        return current
                    }
                    for waiter in waiters {
                        waiter.resume(with: result)
                    }
                }
            }
        }
    }

    private func cachedIfFresh(now: ContinuousClock.Instant, ttl: Duration) -> Set<String>? {
        lock.withLock {
            guard let cached, cached.recordedAt.duration(to: now) < ttl else { return nil }
            return cached.sessions
        }
    }
}
