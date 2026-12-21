import Foundation
import GrafttyProtocol

/// One cache per execution host process. Only model IDs leave this service.
/// Suggestions are optional so custom IDs and provider defaults stay available
/// even when a provider is missing or its response format changes.
public actor AgentModelDiscovery {
    public static let shared = AgentModelDiscovery()

    private var cache: [TeamHookRuntime: (ids: [String], expires: ContinuousClock.Instant)] = [:]
    private var pending: [TeamHookRuntime: Task<[String], Never>] = [:]
    private let environment: [String: String]?
    private let timeout: Duration

    init(environment: [String: String]? = nil, timeout: Duration = .seconds(10)) {
        self.environment = environment
        self.timeout = timeout
    }

    public func models(for provider: TeamHookRuntime) async -> [String] {
        if let cached = cache[provider], cached.expires > .now { return cached.ids }
        if let task = pending[provider] { return await task.value }
        let task = Task(priority: .utility) {
            (try? await self.probe(provider)) ?? []
        }
        pending[provider] = task
        let ids = await task.value
        pending[provider] = nil
        cache[provider] = (ids, .now.advanced(by: .seconds(ids.isEmpty ? 30 : 300)))
        return ids
    }

    private func probe(_ provider: TeamHookRuntime) async throws -> [String] {
        var env = environment ?? CLIRunner.enrichedEnvironment()
        let home = env["HOME"] ?? NSHomeDirectory()
        // Avoid the managed launch wrappers: discovery must not register a
        // session or create credentials for an agent that does not exist.
        func resolve(_ path: String) -> String? {
            let absolute = path.split(separator: ":").filter {
                guard $0.hasPrefix("/") else { return false }
                let binary = URL(fileURLWithPath: String($0)).appendingPathComponent(provider.executable)
                return !binary.resolvingSymlinksInPath().deletingLastPathComponent().path.hasSuffix("/agent-hooks/bin")
            }.joined(separator: ":")
            return ExecutablePathResolver(path: absolute).resolve(command: provider.executable, directory: home)?.path
        }
        // Prefer the same installation as the user's execution shell, even if
        // the app also found a different copy in a standard install location.
        if environment == nil,
           let path = try await HostAgentEnvironment.loginPath(shellPath: env["SHELL"] ?? "/bin/bash", home: home, timeout: 2) {
            env["PATH"] = path + ":" + (env["PATH"] ?? "")
        }
        guard let executable = resolve(env["PATH"] ?? "") else { return [] }

        let input = Pipe()
        defer { try? input.fileHandleForReading.close() }
        let arguments: [String]
        switch provider {
        case .codex:
            arguments = ["debug", "models"]
        case .antigravity:
            arguments = ["models"]
        case .claude:
            // Ask for the SDK initialization response, then send EOF. Never
            // send a user message, start a turn or save a conversation.
            arguments = ["--print", "--safe-mode", "--no-session-persistence", "--strict-mcp-config",
                         "--input-format", "stream-json", "--output-format", "stream-json", "--verbose"]
            let request = #"{"type":"control_request","request_id":"graftty-models","request":{"subtype":"initialize"}}"#
            try input.fileHandleForWriting.write(contentsOf: Data((request + "\n").utf8))
        }
        try input.fileHandleForWriting.close()
        let limit = 4 * 1024 * 1024
        let binary = provider == .codex ? CodexDeliveryBinaryResolver.resolve(executable) : executable
        let output = try await Subprocess.run(.init(executable: binary, arguments: arguments, directory: home,
            environment: env, inputHandle: input.fileHandleForReading, captureLimit: limit,
            timeout: timeout, timeoutLabel: provider.executable))
        guard output.status == 0, output.stdout.count < limit else { return [] }

        let excluded = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        var seen = Set<String>()
        var suggestions = [String]()
        for id in identifiers(provider, output.stdout) {
            guard !id.isEmpty, !id.hasPrefix("-"), id.utf8.count <= 256,
                  id.rangeOfCharacter(from: excluded) == nil, seen.insert(id).inserted else { continue }
            suggestions.append(id)
            if suggestions.count == 256 { break }
        }
        return suggestions
    }

    private func identifiers(_ provider: TeamHookRuntime, _ data: Data) -> [String] {
        switch provider {
        case .codex:
            struct Catalog: Decodable {
                struct Model: Decodable { let slug: String; let visibility: String }
                let models: [Model]
            }
            guard let catalog = try? JSONDecoder().decode(Catalog.self, from: data) else { return [] }
            return catalog.models.filter { $0.visibility == "list" }.map(\.slug)
        case .antigravity:
            return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).compactMap { line in
                guard let tab = line.firstIndex(of: "\t") else { return nil }
                return String(line[..<tab])
            }
        case .claude:
            for line in data.split(separator: 10) {
                guard let frame = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                      frame["type"] as? String == "control_response",
                      let response = frame["response"] as? [String: Any],
                      response["request_id"] as? String == "graftty-models",
                      response["subtype"] as? String == "success",
                      let result = response["response"] as? [String: Any],
                      let models = result["models"] as? [[String: Any]] else { continue }
                return models.compactMap { $0["value"] as? String }.filter { $0 != "default" }
            }
            return []
        }
    }
}
