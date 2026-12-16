#if os(macOS)
import Foundation

/// One install per host even if Settings and two launch sheets open together.
public actor AnthropicCLI {
    public static let shared = AnthropicCLI(executor: CLIRunner())
    private let executor: any CLIExecutor
    private var installing: Task<Void, Error>?

    init(executor: any CLIExecutor) { self.executor = executor }

    public func ensureInstalled() async throws {
        if let installing { return try await installing.value }
        let task = Task { [executor] in
            if await Self.compatible(executor) { return }
            do {
                _ = try await executor.run(command: "brew", args: ["install", "anthropics/tap/ant"],
                                           at: NSHomeDirectory(), timeout: .seconds(300))
            } catch CLIError.notFound {
                throw ProviderError("Install Homebrew or install Anthropic’s ant CLI manually, then retry.")
            } catch {
                guard await Self.compatible(executor) else {
                    throw ProviderError("Couldn’t install Anthropic’s CLI. Run brew install anthropics/tap/ant and check for an Apache Ant conflict, then retry.")
                }
                return
            }
            guard await Self.compatible(executor) else {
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
