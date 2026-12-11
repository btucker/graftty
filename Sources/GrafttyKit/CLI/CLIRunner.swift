import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Production `CLIExecutor` that resolves external commands against the
/// enriched `PATH` and caches the resolved absolute executable path so target
/// binaries spawn directly without double-execing `/usr/bin/env`.
/// Prepends common install directories so Finder-launched apps can find
/// Homebrew-installed tools like `gh` and `glab`.
public struct CLIRunner: CLIExecutor {
    private let terminatesOnCancellation: Bool
    private let scheduler: SubprocessScheduler
    private let resolver: ExecutablePathResolver

    public init(terminatesOnCancellation: Bool = false) {
        self.init(scheduler: .dispatch, resolver: .default, terminatesOnCancellation: terminatesOnCancellation)
    }

    init(
        scheduler: SubprocessScheduler = .dispatch,
        resolver: ExecutablePathResolver = .default,
        terminatesOnCancellation: Bool = false
    ) {
        self.scheduler = scheduler
        self.resolver = resolver
        self.terminatesOnCancellation = terminatesOnCancellation
    }

    public func run(
        command: String,
        args: [String],
        at directory: String
    ) async throws -> CLIOutput {
        try await run(command: command, args: args, at: directory, timeout: nil)
    }

    public func run(
        command: String,
        args: [String],
        at directory: String,
        timeout: Duration?
    ) async throws -> CLIOutput {
        let out = try await execute(command: command, args: args, at: directory, timeout: timeout)
        guard out.exitCode == 0 else {
            throw CLIError.nonZeroExit(
                command: command,
                exitCode: out.exitCode,
                stderr: out.stderr
            )
        }
        return out
    }

    public func capture(
        command: String,
        args: [String],
        at directory: String
    ) async throws -> CLIOutput {
        try await capture(command: command, args: args, at: directory, timeout: nil)
    }

    public func capture(
        command: String,
        args: [String],
        at directory: String,
        timeout: Duration?
    ) async throws -> CLIOutput {
        try await execute(command: command, args: args, at: directory, timeout: timeout)
    }

    private static let defaultEnvironment = enrichedEnvironment(base: ProcessInfo.processInfo.environment)

    static func enrichedEnvironment() -> [String: String] { defaultEnvironment }

    /// Augmented PATH that includes common install locations. Finder-launched
    /// apps inherit a minimal PATH (/usr/bin:/bin:/usr/sbin:/sbin), which
    /// misses Homebrew-installed tools. Prepending keeps user overrides
    /// winning when the app is launched from the terminal.
    static func enrichedEnvironment(base: [String: String]) -> [String: String] {
        var env = base
        let extras = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(NSHomeDirectory())/.local/bin",
            "\(NSHomeDirectory())/.bun/bin"
        ]
        let existing = env["PATH"] ?? ""
        let existingParts = existing.split(separator: Character(":")).map(String.init)
        let combined = (extras + existingParts).reduce(into: [String]()) { acc, p in
            if !p.isEmpty && !acc.contains(p) { acc.append(p) }
        }
        env["PATH"] = combined.joined(separator: ":")
        // Force English output from every external tool so our parsers
        // (git diff --shortstat "insertion"/"deletion", gh pr checks
        // bucket names, zmx status text) keep working for Andy on
        // `LANG=de_DE.UTF-8` or any other non-English locale. LC_ALL
        // trumps LANG/LC_MESSAGES/LC_*, so one assignment suffices.
        env["LC_ALL"] = "C"
        return env
    }

    func capturePrefix(command: String, args: [String], at directory: String, limit: Int) async throws -> String {
        let result = try await execute(command: command, args: args, at: directory, timeout: .seconds(5), capturePrefix: true, captureLimit: limit)
        guard result.exitCode == 0 else { throw CLIError.nonZeroExit(command: command, exitCode: result.exitCode, stderr: result.stderr) }
        return result.stdout
    }

    func captureStreaming(command: String, args: [String], at directory: String,
                          limit: Int, onOutput: @escaping @Sendable (Data) -> Void) async throws -> CLIOutput {
        try await execute(command: command, args: args, at: directory, timeout: nil,
                          captureLimit: limit, onOutput: onOutput)
    }

    private func execute(
        command: String,
        args: [String],
        at directory: String,
        timeout: Duration?,
        capturePrefix: Bool = false,
        captureLimit: Int? = nil,
        onOutput: (@Sendable (Data) -> Void)? = nil
    ) async throws -> CLIOutput {
        guard let resolution = resolver.resolve(command: command, directory: directory) else {
            throw CLIError.notFound(command: command)
        }
        let output = try await runResolved(
            command: command,
            resolution: resolution,
            args: args,
            at: directory,
            timeout: timeout,
            capturePrefix: capturePrefix,
            captureLimit: captureLimit,
            onOutput: onOutput
        )
        func decode(_ bytes: Data) -> String {
            // A rolling capture may start inside a scalar. Preserve legacy
            // decoding for callers that requested a complete capture.
            if captureLimit != nil { return String(decoding: bytes, as: UTF8.self) }
            return String(data: bytes, encoding: .utf8) ?? ""
        }
        let stdout = decode(output.stdout)
        let stderr = decode(output.stderr)
        return CLIOutput(stdout: stdout, stderr: stderr, exitCode: output.status)
    }

    private func runResolved(
        command: String,
        resolution: ExecutablePathResolver.Resolution,
        args: [String],
        at directory: String,
        timeout: Duration?,
        capturePrefix: Bool,
        captureLimit: Int?,
        onOutput: (@Sendable (Data) -> Void)?
    ) async throws -> SubprocessOutput {
        func launch(executable: String, arguments: [String]) async throws -> SubprocessOutput {
            var launch = SubprocessLaunch(
                executable: executable,
                arguments: arguments,
                directory: directory,
                capturePrefix: capturePrefix,
                captureLimit: captureLimit,
                onOutput: onOutput,
                timeout: timeout,
                timeoutLabel: command,
                terminatesOnCancellation: terminatesOnCancellation
            )
            launch.scheduler = scheduler
            return try await Subprocess.run(launch)
        }

        let resolvedDirectory = ExecutablePathResolver.resolvedDirectory(directory)
        var current = resolution
        for attempt in 0..<2 {
            do {
                return try await launch(executable: current.path, arguments: args)
            } catch let error as POSIXError where error.code == .ENOEXEC {
                // Match POSIX `execvp` / `/usr/bin/env`: execute shebang-less
                // executable scripts through `/bin/sh`.
                do {
                    return try await launch(executable: "/bin/sh", arguments: [current.path] + args)
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as CLIError {
                    throw error
                } catch {
                    throw CLIError.launchFailed(command: command, message: error.localizedDescription)
                }
            } catch let error as POSIXError
                where error.code == .ENOENT || error.code == .ENOTDIR || error.code == .EACCES || error.code == .ELOOP {
                // `posix_spawn` reports ENOENT/ENOTDIR/EACCES for both a bad
                // working directory (`addchdir_np`) and a missing or unusable
                // executable. Preserve `.launchFailed` and keep valid cache
                // entries when the working directory is absent or unreadable.
                guard ExecutablePathResolver.isDirectory(resolvedDirectory) else {
                    throw CLIError.launchFailed(command: command, message: error.localizedDescription)
                }
                let executableUsable = ExecutablePathResolver.isExecutableRegularFile(current.path)
                if current.isPathCached, !executableUsable {
                    if attempt == 0 {
                        guard let refreshed = resolver.reResolve(
                            command: command,
                            directory: directory,
                            invalidating: current.path
                        ) else {
                            throw CLIError.notFound(command: command)
                        }
                        current = refreshed
                        continue
                    }
                    resolver.invalidate(command: command, matching: current.path)
                    throw CLIError.notFound(command: command)
                }
                if (error.code == .ENOENT || error.code == .ENOTDIR), !executableUsable {
                    throw CLIError.notFound(command: command)
                }
                throw CLIError.launchFailed(command: command, message: error.localizedDescription)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as CLIError {
                throw error
            } catch {
                throw CLIError.launchFailed(command: command, message: error.localizedDescription)
            }
        }
        throw CLIError.notFound(command: command)
    }
}

/// Resolves bare command names against a `PATH` string and caches successful
/// absolute lookups so `CLIRunner` spawns target binaries directly without
/// double-execing `/usr/bin/env`. Missing commands are never negatively cached.
final class ExecutablePathResolver: @unchecked Sendable {
    static let `default` = ExecutablePathResolver(path: CLIRunner.enrichedEnvironment()["PATH"] ?? "")

    struct Resolution: Sendable {
        let path: String
        let isPathCached: Bool
    }

    private let searchPaths: [String]
    private let hasRelativeSearchPath: Bool
    private let lock = NSLock()
    private var cache: [String: String] = [:]
    private var generation: UInt64 = 0

    init(path: String) {
        let parts = path.split(separator: Character(":")).map(String.init)
        self.searchPaths = parts
        self.hasRelativeSearchPath = parts.contains { !$0.hasPrefix("/") }
    }

    func resolve(command: String, directory: String) -> Resolution? {
        guard !command.isEmpty else { return nil }
        if command.contains("/") {
            let resolved = command.hasPrefix("/")
                ? command
                : Self.joinPath(Self.resolvedDirectory(directory), command)
            return Resolution(path: resolved, isPathCached: false)
        }
        if hasRelativeSearchPath {
            return resolveWithRelativePaths(command: command, directory: directory)
        }
        let (cached, snapshot) = lock.withLock { (cache[command], generation) }
        if let cached {
            return Resolution(path: cached, isPathCached: true)
        }
        guard let found = searchAbsolutePath(for: command) else { return nil }
        lock.withLock {
            if generation == snapshot, cache[command] == nil {
                cache[command] = found
            }
        }
        return Resolution(path: found, isPathCached: true)
    }

    /// Removes a stale cached entry (only if it still matches `stalePath`)
    /// without re-scanning `PATH`.
    func invalidate(command: String, matching stalePath: String) {
        lock.withLock {
            if cache[command] == stalePath {
                cache.removeValue(forKey: command)
                generation &+= 1
            }
        }
    }

    /// Invalidates a stale cached entry (only if it still matches `stalePath`)
    /// and re-scans `PATH` for a replacement executable. If another thread
    /// already refreshed the entry to a different path, returns that path.
    func reResolve(command: String, directory: String, invalidating stalePath: String) -> Resolution? {
        if hasRelativeSearchPath {
            invalidate(command: command, matching: stalePath)
            return resolveWithRelativePaths(command: command, directory: directory)
        }
        let (existing, snapshot): (String?, UInt64) = lock.withLock {
            if let current = cache[command], current != stalePath {
                return (current, generation)
            }
            if cache[command] == stalePath {
                cache.removeValue(forKey: command)
            }
            generation &+= 1
            return (nil, generation)
        }
        if let existing { return Resolution(path: existing, isPathCached: true) }
        guard let found = searchAbsolutePath(for: command) else { return nil }
        lock.withLock {
            if generation == snapshot, cache[command] == nil {
                cache[command] = found
            }
        }
        return Resolution(path: found, isPathCached: true)
    }

    /// Visible for testing cache population and invalidation.
    func cachedPath(for command: String) -> String? {
        lock.withLock { cache[command] }
    }

    /// Walks `PATH` when relative entries are present: relative entries resolve
    /// against `directory` without caching, and an absolute hit is cached only
    /// if no earlier relative entry could shadow it in another directory.
    private func resolveWithRelativePaths(command: String, directory: String) -> Resolution? {
        let (cached, snapshot) = lock.withLock { (cache[command], generation) }
        if let cached {
            return Resolution(path: cached, isPathCached: true)
        }
        let base = Self.resolvedDirectory(directory)
        var sawRelative = false
        for dir in searchPaths {
            if dir.hasPrefix("/") {
                let candidate = Self.joinPath(dir, command)
                if Self.isExecutableRegularFile(candidate) {
                    if !sawRelative {
                        lock.withLock {
                            if generation == snapshot, cache[command] == nil {
                                cache[command] = candidate
                            }
                        }
                        return Resolution(path: candidate, isPathCached: true)
                    }
                    return Resolution(path: candidate, isPathCached: false)
                }
            } else {
                sawRelative = true
                let resolvedDir = Self.joinPath(base, dir)
                let candidate = Self.joinPath(resolvedDir, command)
                if Self.isExecutableRegularFile(candidate) {
                    return Resolution(path: candidate, isPathCached: false)
                }
            }
        }
        return nil
    }

    private func searchAbsolutePath(for command: String) -> String? {
        for dir in searchPaths where dir.hasPrefix("/") {
            let candidate = Self.joinPath(dir, command)
            if Self.isExecutableRegularFile(candidate) {
                return candidate
            }
        }
        return nil
    }

    /// Anchors empty or relative working directories to the current working
    /// directory while preserving symlinks in already-absolute paths.
    static func resolvedDirectory(_ directory: String) -> String {
        directory.hasPrefix("/") ? directory : URL(fileURLWithPath: directory).path
    }

    /// Concatenates path components without lexically collapsing `..`, so the
    /// kernel traverses symlinks in `base` identically to `chdir(base)` + `exec`.
    private static func joinPath(_ base: String, _ component: String) -> String {
        base.hasSuffix("/") ? base + component : base + "/" + component
    }

    static func isExecutableRegularFile(_ path: String) -> Bool {
        var info = stat()
        guard stat(path, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { return false }
        return access(path, X_OK) == 0
    }

    static func isDirectory(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFDIR)
    }
}
