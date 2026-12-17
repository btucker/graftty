#if os(macOS)
import Foundation

/// One install per host even if Settings and two launch sheets open together.
public actor AnthropicCLI {
    // Homebrew may put a new binary ahead of an existing Apache Ant on PATH.
    // Verify with a fresh lookup even if an earlier probe resolved a binary.
    public static let shared = AnthropicCLI {
        CLIRunner(resolver: ExecutablePathResolver(path: CLIRunner.enrichedEnvironment()["PATH"] ?? ""))
    }
    private let makeExecutor: @Sendable () -> any CLIExecutor
    private var installing: Task<Void, Error>?

    init(makeExecutor: @escaping @Sendable () -> any CLIExecutor) { self.makeExecutor = makeExecutor }

    public func ensureInstalled() async throws {
        if let installing { return try await installing.value }
        let task = Task { [makeExecutor] in
            let executor = makeExecutor()
            if await Self.compatible(executor) { return }
            do {
                _ = try await executor.run(command: "brew", args: ["install", "anthropics/tap/ant"],
                                           at: NSHomeDirectory(), timeout: .seconds(300))
            } catch CLIError.notFound {
                throw ProviderError("Install Homebrew or install Anthropic’s ant CLI manually, then retry.")
            } catch {
                guard await Self.compatible(makeExecutor()) else {
                    throw ProviderError("Couldn’t install Anthropic’s CLI. Run brew install anthropics/tap/ant and check for an Apache Ant conflict, then retry.")
                }
                return
            }
            guard await Self.compatible(makeExecutor()) else {
                throw ProviderError("The ant on PATH doesn’t support Claude sessions. Check for Apache Ant or upgrade anthropics/tap/ant.")
            }
        }
        installing = task
        defer { installing = nil }
        try await task.value
    }

    private static func compatible(_ executor: any CLIExecutor) async -> Bool {
        guard let output = try? await executor.run(command: "ant", args: ["beta:sessions", "connect", "--help"],
                                                    at: NSHomeDirectory(), timeout: .seconds(10)) else { return false }
        let help = output.stdout + output.stderr
        return help.contains("beta:sessions") && help.contains("connect")
    }
}
#endif
