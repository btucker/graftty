import ArgumentParser
import Foundation
import GrafttyKit

struct AgentLog: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "log",
        abstract: "Print the absolute path to an agent's local Codex or Claude JSONL transcript",
        discussion: "Get the exact managed ID from graftty agent list --json. Run this command on the host that ran the session.")

    @Argument(help: "Exact managed agent ID") var id: String

    func run() throws {
        print(try logPath(request: AgentCLI.request(.list)) { try AgentCLI.exchange($0) })
    }

    func logPath(request: AgentControlRequest, environment: [String: String] = ProcessInfo.processInfo.environment,
                 homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
                 exchange: (AgentControlRequest) throws -> [AgentControlRecord]) throws -> String {
        var request = request
        request.agentID = id
        let records = try exchange(request)
        guard records.count == 1, let record = records.first, record.agent.id == id else {
            throw LookupError.unknownAgent
        }
        let provider = record.agent.provider
        let session = record.agent.providerSessionID.flatMap(UUID.init(uuidString:))

        let transcript: URL?
        switch (provider, session) {
        case (.codex, let session?):
            let home = homeDirectory.appendingPathComponent(".codex", isDirectory: true)
            let roots = Self.configuredHomes(environment["CODEX_HOME"], defaultHome: home)
            transcript = roots.lazy.compactMap {
                CodexScrollbackTranscript.logURL(session: session, worktree: record.worktree, codexHome: $0)
            }.first
        case (.claude, let session?):
            let home = homeDirectory.appendingPathComponent(".claude", isDirectory: true)
            let roots = Self.configuredHomes(environment["CLAUDE_CONFIG_DIR"], defaultHome: home)
            transcript = roots.lazy.compactMap { Self.claudeLog(in: $0, session: session) }.first
        case (.antigravity, _):
            throw LookupError.unsupported(provider)
        case (_, nil):
            throw LookupError.unavailable(provider)
        }
        guard let transcript else { throw LookupError.unavailable(provider) }
        return transcript.resolvingSymlinksInPath().path
    }

    private static func configuredHomes(_ path: String?, defaultHome: URL) -> [URL] {
        guard let path, !path.isEmpty else { return [defaultHome] }
        let configured = URL(fileURLWithPath: path, isDirectory: true)
        return configured == defaultHome ? [defaultHome] : [configured, defaultHome]
    }

    private static func claudeLog(in home: URL, session: UUID) -> URL? {
        let manager = FileManager.default
        let projects = home.appendingPathComponent("projects", isDirectory: true)
        guard let directories = try? manager.contentsOfDirectory(at: projects, includingPropertiesForKeys: nil) else {
            return nil
        }
        let name = session.uuidString.lowercased() + ".jsonl"
        // A top-level transcript lives directly in a project directory.
        return directories.lazy.map { $0.appendingPathComponent(name) }.first {
            (try? manager.attributesOfItem(atPath: $0.path)[.type] as? FileAttributeType) == .typeRegular
                && manager.isReadableFile(atPath: $0.path)
        }
    }

    enum LookupError: LocalizedError, Equatable {
        case unknownAgent
        case unsupported(TeamHookRuntime)
        case unavailable(TeamHookRuntime)

        var errorDescription: String? {
            switch self {
            case .unknownAgent: "No matching managed agent in this project. Run graftty agent list --json."
            case .unsupported(let provider): "Agent log does not support \(provider.displayName) transcripts."
            case .unavailable(let provider): "No readable \(provider.displayName) JSONL transcript for this agent on this host."
            }
        }
    }
}
