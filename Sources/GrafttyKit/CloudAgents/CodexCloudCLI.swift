#if os(macOS)
import Darwin
import Foundation
import GrafttyProtocol

struct CodexCloudCommand: Sendable {
    let arguments: [String]
    let prompt: String
    let path: String

    static func validEnvironment(_ value: String) -> Bool {
        value.isEmpty || (CloudConnection.validID(value) && !value.hasPrefix("-"))
    }

    init(config: CloudConnection, input: CloudLaunch, path: String) throws {
        guard config.isCodex, config.id == input.connectionID,
              input.repository.isEmpty, input.githubToken.isEmpty,
              input.stores.values.allSatisfy({ $0 == .off }) else {
            throw ProviderError("Review the Codex Cloud connection and memory choices.")
        }
        guard Self.validEnvironment(config.environment) else { throw ProviderError("Enter a valid Codex environment ID.") }
        guard !input.task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProviderError("Enter a task.")
        }
        let environment = config.environment.isEmpty ? [] : ["--env", config.environment]
        arguments = ["exec", "--cloud", "--json"] + environment + ["-"]
        self.path = path
        prompt = input.prompt
    }

    init(thread: String, prompt: String, path: String) throws {
        guard UUID(uuidString: thread) != nil else { throw ProviderError("Enter a Codex Cloud thread UUID.") }
        arguments = ["exec", "resume", "--cloud", "--json", thread, "-"]
        self.prompt = prompt
        self.path = path
    }
}

enum CodexCloudEvent: Equatable, Sendable {
    static let maximumBytes = 16 * 1024 * 1024
    case thread(String)
    case turnStarted
    case message(String, String, [CloudPreviewReference]? = nil)
    case activity(String, String, Bool)
    case completed
    case failed

    static func parse(_ line: Data) throws -> Self? {
        guard line.count <= maximumBytes else { throw ProviderError("Codex returned an oversized event.") }
        guard let event = try JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
        switch event["type"] as? String {
        case "thread.started":
            guard let id = event["thread_id"] as? String, UUID(uuidString: id) != nil else {
                throw ProviderError("Codex returned an invalid Cloud thread ID.")
            }
            return .thread(id.lowercased())
        case "turn.started": return .turnStarted
        case "turn.completed": return .completed
        case "turn.failed": return .failed
        case "item.started", "item.updated", "item.completed":
            guard let item = event["item"] as? [String: Any], let id = item["id"] as? String else { return nil }
            let complete = event["type"] as? String == "item.completed"
            switch item["type"] as? String {
            case "agent_message":
                guard complete, let text = item["text"] as? String else { return nil }
                var row = AgentChatItem(id: id, turnID: nil, kind: .agent, text: text, isComplete: true)
                CloudPreview.parse(&row)
                return .message(id, String(row.text.prefix(32000)), row.cloudPreviews)
            case "command_execution": return .activity(id, "Cloud command", complete)
            case "file_change": return .activity(id, "Cloud file changes", complete)
            case "mcp_tool_call": return .activity(id, "Tool call", complete)
            default: return nil
            }
        default: return nil
        }
    }
}

/// The CLI owns ChatGPT authentication and the remote checkout. Graftty reads
/// only the structured stdout stream, never the CLI's credential files.
public enum CodexCloudCLI {
    typealias Events = AsyncThrowingStream<CodexCloudEvent, Error>
    typealias Runner = @MainActor (CodexCloudCommand) -> Events

    private static func executable() async throws -> String {
        let home = NSHomeDirectory()
        let path = CLIRunner.enrichedEnvironment()["PATH"] ?? ""
        func resolve(_ path: String) -> String? {
            let absolute = path.split(separator: ":").filter { $0.hasPrefix("/") }.joined(separator: ":")
            guard let binary = ExecutablePathResolver(path: absolute).resolve(command: "codex", directory: home) else { return nil }
            return CodexDeliveryBinaryResolver.resolve(binary.path)
        }
        if let binary = resolve(path) { return binary }
        if let login = try? await RemoteProjectEnvironment.providerPath(), let binary = resolve(login) { return binary }
        throw ProviderError("Install the Codex CLI on this Mac and run codex login with ChatGPT.")
    }

    public static func check(environment: String) async throws {
        guard CodexCloudCommand.validEnvironment(environment) else { throw ProviderError("Enter a valid Codex environment ID.") }
        let binary = try await executable()
        let runner = CLIRunner()
        let help = try await runner.capture(command: binary, args: ["exec", "--help"], at: NSHomeDirectory(), timeout: .seconds(15))
        guard help.exitCode == 0, help.stdout.contains("--cloud"), help.stdout.contains("--json"),
              environment.isEmpty || help.stdout.contains("--env ") else {
            throw ProviderError("Update the Codex CLI to a version that supports codex exec --cloud.")
        }
        let status = try await runner.capture(command: binary, args: ["login","status"], at: NSHomeDirectory(), timeout: .seconds(15))
        guard status.exitCode == 0, (status.stdout + status.stderr).contains("Logged in using ChatGPT") else {
            throw ProviderError("Run codex login and sign in with ChatGPT on this Mac, then retry.")
        }
    }

    static func run(_ command: CodexCloudCommand) -> Events {
        Events { output in
            let task = Task {
                do {
                    try await execute(command, binary: executable(), output: output)
                    output.finish()
                } catch { output.finish(throwing: error) }
            }
            output.onTermination = { _ in task.cancel() }
        }
    }

    static func execute(_ command: CodexCloudCommand, binary: String, output: Events.Continuation) async throws {
        // tmpfile is unlinked when closed. Never put a prompt in argv or a
        // named worktree file. The child reads the descriptor on standard input.
        guard let temporary = tmpfile() else { throw ProviderError("Couldn’t prepare the Codex prompt.") }
        defer { fclose(temporary) }
        let input = FileHandle(fileDescriptor: fileno(temporary), closeOnDealloc: false)
        let prompt = command.prompt + "\n\n" + CloudPreview.instructions(codex: true)
        try input.write(contentsOf: Data(prompt.utf8))
        try input.seek(toOffset: 0)
        let (stream, bytes) = AsyncStream<Data>.makeStream()
        let launch = SubprocessLaunch(executable: binary, arguments: command.arguments, directory: command.path,
                                      inputHandle: input, captureLimit: 8192, onOutput: { bytes.yield($0) },
                                      stdoutOnly: true, timeoutLabel: "codex", terminatesOnCancellation: true)
        try Task.checkCancellation()
        async let process: SubprocessOutput = {
            defer { bytes.finish() }
            return try await Subprocess.run(launch)
        }()
        var pending = Data()
        for await chunk in stream {
            pending.append(chunk)
            while let newline = pending.firstIndex(of: 10) {
                let line = pending[..<newline]
                if !line.isEmpty, let event = try CodexCloudEvent.parse(line) { output.yield(event) }
                pending.removeSubrange(...newline)
            }
            guard pending.count <= CodexCloudEvent.maximumBytes else { throw ProviderError("Codex returned an oversized event.") }
        }
        if !pending.isEmpty, let event = try CodexCloudEvent.parse(pending) { output.yield(event) }
        let result = try await process
        guard result.status == 0 else {
            throw ProviderError("Codex Cloud couldn’t finish. Check your ChatGPT login, Cloud environment and any requests in Codex.")
        }
    }
}
#endif
