import Foundation
import Observation
import GrafttyProtocol

/// Which agent CLIs this host can start.
///
/// Reading the user's login shell PATH can take seconds, so that value is kept
/// for a while. The search along it is a few file checks and is repeated often,
/// so a CLI the user just installed is noticed quickly.
@MainActor @Observable
public final class InstalledAgents {
    public static let shared = InstalledAgents()

    /// Agents found so far. A missing one may still be installed until `latest` is known.
    public private(set) var found: Set<TeamHookRuntime> = []
    /// Nil until the login shell's PATH has been searched, so a failed or
    /// pending search never reports an agent as missing.
    public private(set) var latest: Set<TeamHookRuntime>?

    @ObservationIgnored private var loginPath: (value: String, expires: ContinuousClock.Instant)?
    @ObservationIgnored private var lastPathRead: ContinuousClock.Instant?
    @ObservationIgnored private var nextScan: ContinuousClock.Instant
    @ObservationIgnored private var pending: Task<Void, Never>?
    private let readEnvironment: @MainActor () -> [String: String]
    private let now: @MainActor () -> ContinuousClock.Instant
    private let readLoginPath: @MainActor (_ shell: String, _ home: String) async -> String?

    init(readEnvironment: @escaping @MainActor () -> [String: String] = { CLIRunner.enrichedEnvironment() },
         now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
         readLoginPath: @escaping @MainActor (_ shell: String, _ home: String) async -> String? = { shell, home in
             try? await HostAgentEnvironment.loginPath(shellPath: shell, home: home, timeout: 10)
         }) {
        self.readEnvironment = readEnvironment
        self.now = now
        self.readLoginPath = readLoginPath
        nextScan = now()
    }

    /// The latest known answer for a view. Also starts a new search if the answer is old.
    public func current() -> Set<TeamHookRuntime>? {
        if nextScan <= now(), pending == nil { Task { await refresh() } }
        return latest
    }

    public func refresh() async {
        if let pending { return await pending.value }
        guard nextScan <= now() else { return }
        let task = Task {
            let environment = readEnvironment()
            let home = environment["HOME"] ?? NSHomeDirectory()
            if loginPath.map({ $0.expires <= now() }) ?? true {
                let read = await readLoginPath(environment["SHELL"] ?? "/bin/bash", home)
                lastPathRead = now()
                // After a failed read, keep the last PATH so known agents are not forgotten.
                loginPath = (read ?? loginPath?.value).map { ($0, now().advanced(by: .seconds(read == nil ? 30 : 600))) }
            }
            let login = loginPath?.value
            let path = [login, environment["PATH"]].compactMap { $0 }.joined(separator: ":")
            let agents = await OffMainIO.run { Self.scan(path: path, home: home) }
            // The first agent may be installed into a directory that only a new shell has on its PATH.
            if agents.isEmpty, let cached = loginPath, let lastPathRead {
                loginPath?.expires = min(cached.expires, lastPathRead.advanced(by: .seconds(120)))
            }
            // Observers redraw on every write, so write changes only.
            if found != agents { found = agents }
            if login != nil, latest != agents { latest = agents }
            nextScan = now().advanced(by: .seconds(login == nil ? 30 : 5))
            // Cleared here, so a caller that joined this search can start another one at once.
            pending = nil
        }
        pending = task
        await task.value
    }

    /// Searches until this host has one of `agents`, so that an agent the user
    /// installs later is noticed even while nothing on screen asks. Returns nil if cancelled.
    public func waitForAny(
        of agents: Set<TeamHookRuntime>,
        pause: @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(10)) }
    ) async -> Set<TeamHookRuntime>? {
        while true {
            await refresh()
            if !found.isDisjoint(with: agents) { return found }
            do { try await pause() } catch { return nil }
        }
    }

    /// Looks harder for `wanted`, or for any agent if nil. If it is not known, the user may have
    /// just installed it into a directory that only a new shell has on its PATH, so read that PATH
    /// again. Views never do this: each read starts a login shell.
    public func refreshForLaunch(of wanted: TeamHookRuntime? = nil) async {
        await refresh()
        let missing = wanted.map { !found.contains($0) } ?? found.isEmpty
        guard missing, let lastPathRead, lastPathRead.advanced(by: .seconds(5)) <= now() else { return }
        loginPath?.expires = now()
        nextScan = now()
        await refresh()
    }

    nonisolated static func scan(path: String, home: String) -> Set<TeamHookRuntime> {
        Set(TeamHookRuntime.allCases.filter { executable(for: $0, path: path, home: home) != nil })
    }

    /// The agent's own CLI. Graftty's launch wrappers do not count: running one
    /// registers a session, and it is present even when the agent is not.
    nonisolated static func executable(for provider: TeamHookRuntime, path: String, home: String) -> String? {
        let absolute = path.split(separator: ":").filter {
            guard $0.hasPrefix("/") else { return false }
            let binary = URL(fileURLWithPath: String($0)).appendingPathComponent(provider.executable)
            return !binary.resolvingSymlinksInPath().deletingLastPathComponent().path.hasSuffix("/agent-hooks/bin")
        }.joined(separator: ":")
        return ExecutablePathResolver(path: absolute).resolve(command: provider.executable, directory: home)?.path
    }
}
