import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

struct CodexCloudTests {
    private let thread = "0199a213-81c0-7800-8aa1-bbab2a035a53"

    @Test("@spec AGENT-6.268: When a user configures Codex Cloud, the Mac shall use the Codex CLI login and keep Claude credentials, repositories and memory stores out of Codex requests.")
    func separateProviders() throws {
        var config = CloudConnection()
        config.auth = .codex
        #expect(config.platform == "Codex Cloud")
        #expect(!config.usesKeychain)
        #expect(throws: ProviderError.self) { try config.request("agents", key: "sample") }
        var launch = CloudLaunch(connectionID: config.id, task: "Investigate")
        launch.excerpts = ["Only this excerpt"]
        let request = try CodexCloudCommand(config: config, input: launch, path: "/repo")
        #expect(request.prompt == launch.prompt)
        #expect(!request.arguments.contains(launch.prompt))
        #expect(request.arguments == ["exec", "--cloud", "--json", "-"])
        launch.stores = ["mem_demo": .read]
        #expect(throws: ProviderError.self) { try CodexCloudCommand(config: config, input: launch, path: "/repo") }
        launch.stores = [:]
        launch.githubToken = "example"
        #expect(throws: ProviderError.self) { try CodexCloudCommand(config: config, input: launch, path: "/repo") }
    }

    @Test("@spec AGENT-6.269: When starting or resuming a Codex Cloud thread, the application shall send the prompt through standard input, select a configured environment only for new threads and resume only by explicit UUID.")
    func command() throws {
        var config = CloudConnection()
        config.auth = .codex
        config.environment = "environment_123"
        let input = CloudLaunch(connectionID: config.id, task: "Test")
        let start = try CodexCloudCommand(config: config, input: input, path: "/repo")
        #expect(start.arguments == ["exec", "--cloud", "--json", "--env", "environment_123", "-"])
        let resume = try CodexCloudCommand(thread: thread, prompt: "Next", path: "/repo")
        #expect(resume.arguments == ["exec", "resume", "--cloud", "--json", thread, "-"])
        #expect(throws: ProviderError.self) { try CodexCloudCommand(thread: "--last", prompt: "Hi", path: "/repo") }
        #expect(throws: ProviderError.self) { try CodexCloudCommand(thread: "", prompt: "Hi", path: "/repo") }
        config.environment = "--last"
        #expect(throws: ProviderError.self) { try CodexCloudCommand(config: config, input: input, path: "/repo") }
    }

    @Test("@spec AGENT-6.270: While Codex Cloud runs a turn, the host shall stream its output into Chat, reject overlapping turns and deduplicate retries from paired viewers.")
    @MainActor func chat() async throws {
        let runner = FakeRunner()
        let session = CloudSession(connectionID: UUID(), sessionID: thread, path: "/repo", name: "Example")
        let chat = CodexCloudChat(session: session, run: runner.run)
        let connection = chat.connection(paired: true)
        let turn = AgentChatSubmission(binding: session.binding, submissionID: "first", text: "hello")
        runner.output.yield(.thread(thread))
        runner.output.yield(.turnStarted)
        #expect(await connection.submit(turn) == .accepted)
        #expect(await connection.submit(turn) == .accepted)
        let second = AgentChatSubmission(binding: session.binding, submissionID: "second", text: "follow up")
        #expect(await connection.submit(second) == .rejected(.busy))
        #expect(runner.calls.count == 1)
        #expect(runner.calls.first?.arguments.contains(thread) == true)
        guard case .attached(let initial, let stream) = await connection.open() else {
            Issue.record("Expected a live feed")
            return
        }
        #expect(initial.turnState == .active)
        runner.output.yield(.message("item_0", "Fix ready"))
        runner.output.yield(.completed)
        runner.output.finish()
        var transcript = AgentChatTranscript(snapshot: initial)
        for await update in stream {
            transcript.apply(update)
            if transcript.snapshot.turnState == .idle { break }
        }
        #expect(transcript.snapshot.items.contains { $0.kind == .agent && $0.text == "Fix ready" })
        chat.stop()
        #expect(await connection.submit(second) == .rejected(.staleBinding))
    }

    @Test("@spec AGENT-6.271: When a Mac links an existing Codex Cloud thread, the application shall share follow-ups only with opted-in viewers of its worktree and revoke old connections when sharing is disabled.")
    @MainActor func linkedThread() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = CloudLibrary(defaults: defaults)
        var config = CloudConnection()
        config.auth = .codex
        try library.save(config, key: "", replacing: nil)
        let item = try library.linkCodexThread(thread, config: config, path: "/repo", name: "Demo")
        #expect(library.sharedSessions(path: "/repo") == nil)
        var shared = config
        shared.allowPaired = true
        try library.save(shared, key: "", replacing: config)
        #expect(library.sharedSessions(path: "/other") == nil)
        #expect(library.sharedSessions(path: "/repo")?.first?.allowsSteering == false)
        #expect(throws: ProviderError.self) { try library.linkCodexThread(thread, config: shared, path: "/other", name: "Duplicate") }
        let viewer = library.chat(path: "/repo", id: item.id, paired: true)
        let local = library.chat(path: "/repo", id: item.id, paired: false)
        guard case .attached(let snapshot, let updates) = await viewer.open() else {
            Issue.record("Missing paired feed")
            return
        }
        try library.save(config, key: "", replacing: shared)
        var transcript = AgentChatTranscript(snapshot: snapshot)
        for await update in updates { transcript.apply(update) }
        #expect(transcript.snapshot.endedReason != nil)
        if case .unavailable = await local.open() { Issue.record("Revoked the local chat") }
        if case .unavailable = await viewer.open() {} else { Issue.record("Stale viewer retained access") }
        let restored = CloudLibrary(defaults: defaults)
        #expect(restored.sessions == [item])
        #expect(restored.connections == [config])
    }

    @Test @MainActor func newThreadKeepsReadingTheLaunchStream() async throws {
        let runner = FakeRunner()
        var config = CloudConnection()
        config.auth = .codex
        let command = try CodexCloudCommand(config: config, input: CloudLaunch(connectionID: config.id, task: "hello"),
                                            path: "/repo")
        runner.output.yield(.thread(thread))
        let chat = try await CodexCloudChat.launch(command, config: config, name: "Example", memory: [], run: runner.run)
        #expect(chat.session.sessionID == thread)
        guard case .attached(let snapshot, let updates) = await chat.connection(paired: false).open() else {
            Issue.record("Missing launch feed")
            return
        }
        #expect(snapshot.items.map(\.text) == ["hello"])
        runner.output.yield(.message("item_0", "reply"))
        let marker = "graftty-preview: " + String(repeating: "a", count: 32) + " " + String(repeating: "b", count: 64)
        let text = String(repeating: "a", count: 32_001) + "\n" + marker + " demo file.html"
        let data = try JSONSerialization.data(withJSONObject: [
            "type": "item.completed", "item": ["id": "item_1", "type": "agent_message", "text": text]
        ])
        let parsed = try CodexCloudEvent.parse(data)
        runner.output.yield(try #require(parsed))
        runner.output.yield(.completed)
        runner.output.finish()
        var transcript = AgentChatTranscript(snapshot: snapshot)
        for await update in updates {
            transcript.apply(update)
            if transcript.snapshot.turnState == .idle { break }
        }
        #expect(transcript.snapshot.items.prefix(2).map(\.text) == ["hello","reply"])
        let reply = try #require(transcript.snapshot.items.last)
        #expect(reply.text.count == 32_000)
        #expect(chat.previews(for: reply.id)?.first?.filename == "demo file.html")
        #expect(runner.calls.count == 1)
        chat.stop()
    }

    @Test func streamsOnlyJSONFromStdoutWithPrivateInput() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let binary = directory.appendingPathComponent("fake-codex")
        let script = #"""
        #!/bin/sh
        test "$*" = "exec --cloud --json -" || exit 1
        input="$(cat)"
        test "$(printf '%s' "$input" | head -1)" = "private prompt" || exit 2
        printf '%s' "$input" | grep -q '/tmp/graftty-preview-' || exit 3
        echo '{"type":"turn.failed"}' >&2
        echo '{"type":"thread.started","thread_id":"\#(thread)"}'
        printf '%s' '{"type":"item.completed","item":{"type":"agent_message",'
        echo '"id":"item_0","text":"hello"}}'
        printf '%s' '{"type":"turn.completed"}'
        """#
        try script.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        var config = CloudConnection()
        config.auth = .codex
        let command = try CodexCloudCommand(config: config, input: CloudLaunch(connectionID: config.id, task: "private prompt"),
                                            path: directory.path)
        let (events, output) = CodexCloudCLI.Events.makeStream()
        try await CodexCloudCLI.execute(command, binary: binary.path, output: output)
        output.finish()
        var actual = [CodexCloudEvent]()
        for try await event in events { actual.append(event) }
        #expect(actual == [.thread(thread), .message("item_0","hello"), .completed])
    }

    @Test("@spec AGENT-6.272: If Codex Cloud fails to confirm the requested thread and turn, then Chat shall preserve the draft and prevent a duplicate submission.")
    @MainActor func unconfirmedReply() async throws {
        for mismatch in [false, true] {
            let runner = FakeRunner()
            let session = CloudSession(connectionID: UUID(), sessionID: thread, path: "/repo", name: "Example")
            let chat = CodexCloudChat(session: session, run: runner.run)
            let connection = chat.connection(paired: false)
            runner.output.yield(.thread(mismatch ? UUID().uuidString : thread))
            runner.output.yield(mismatch ? .turnStarted : .failed)
            runner.output.finish()
            let turn = AgentChatSubmission(binding: session.binding, submissionID: "reply", text: "hello")
            #expect(await connection.submit(turn) == .uncertain)
            #expect(await connection.submit(turn) == .uncertain)
            #expect(runner.calls.count == 1)
            guard case .attached(let snapshot, _) = await connection.open() else {
                Issue.record("Missing transcript")
                return
            }
            #expect(!snapshot.items.contains { $0.kind == .user })
        }
    }

    @Test("@spec AGENT-6.273: If the Codex CLI stalls before reporting a cloud thread ID, then the Mac shall cancel the launch wait and warn the user to check Codex before retrying.")
    @MainActor func stalledLaunch() async throws {
        let runner = FakeRunner()
        var config = CloudConnection()
        config.auth = .codex
        let command = try CodexCloudCommand(config: config, input: CloudLaunch(connectionID: config.id, task: "hello"), path: "/repo")
        do {
            _ = try await CodexCloudChat.launch(command, config: config, name: "Example", memory: [],
                                                run: runner.run, timeout: .milliseconds(5))
            Issue.record("A stalled launch should time out")
        } catch {
            #expect(error.localizedDescription.contains("Check Codex"))
        }
        if case .terminated = runner.output.yield(.thread(thread)) {} else { Issue.record("Uncancelled stream") }
    }

    @Test("@spec AGENT-6.274: When the user changes cloud providers during setup, the Mac shall reset paired access and provider-specific launch defaults.")
    func changePlatform() {
        var config = CloudConnection()
        config.allowPaired = true
        config.agent = "agent_a"
        config.environment = "env_a"
        config.auth = .codex
        #expect(!config.allowPaired)
        #expect(config.environment.isEmpty)
        #expect(config.agent.isEmpty)
    }

    @Test func checkEventBeforeParsing() throws {
        #expect(try CodexCloudEvent.parse(Data(#"{"type":"turn.started"}"#.utf8)) == .turnStarted)
        #expect(throws: ProviderError.self) {
            try CodexCloudEvent.parse(Data(repeating: 32, count: 16 * 1024 * 1024 + 1))
        }
    }

    @MainActor private final class FakeRunner {
        var calls = [CodexCloudCommand]()
        let (events, output) = AsyncThrowingStream<CodexCloudEvent, Error>.makeStream()
        func run(_ command: CodexCloudCommand) -> AsyncThrowingStream<CodexCloudEvent, Error> {
            calls.append(command)
            return events
        }
    }
}
