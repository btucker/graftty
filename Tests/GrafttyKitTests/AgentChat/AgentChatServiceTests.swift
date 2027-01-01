import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

@MainActor
@Suite("AgentChatService")
struct AgentChatServiceTests {
    /// One repo, one worktree, one Codex tab registered with a live app-server.
    @MainActor
    private final class Fixture {
        let path = "/repo/wt"
        let sessionName: String
        let storage: CodexAppServerSessionStorage
        var state: AppState
        var agent: ManagedAgent
        let servers = Servers()
        private(set) var service: AgentChatService!

        init(conversations: ConversationHost? = nil) throws {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("graftty-agent-chat-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            storage = CodexAppServerSessionStorage(rootDirectory: directory)

            let slot = PaneSlotID(), session = PaneSessionID()
            sessionName = ZmxLauncher.sessionName(for: session)
            agent = ManagedAgent(name: "Codex", provider: .codex, parent: nil)
            agent.paneSlotID = slot
            agent.providerSessionID = "thread-1"
            var worktree = WorktreeEntry(path: path, branch: "wt", state: .running)
            worktree.paneSessions[slot] = session
            worktree.agents = [agent]
            state = AppState(repos: [RepoEntry(path: "/repo", displayName: "Repo", worktrees: [worktree])])
            try register(thread: "thread-1")

            let servers = servers
            service = AgentChatService(
                host: conversations.map {
                    AgentChatHost(makeBackend: { _ in throw AgentChatHostError.missingCredential }, conversations: $0)
                } ?? AgentChatHost(connect: { _ in servers.make() }),
                storage: storage, state: { [unowned self] in self.state }
            )
        }

        func register(thread: String) throws {
            let pid = ProcessInfo.processInfo.processIdentifier
            try storage.write(CodexAppServerSessionRecord(
                teamID: "/repo", worktree: path, paneSessionName: sessionName,
                socketPath: "/tmp/a.sock", realBinaryPath: "/usr/bin/codex", appServerPID: pid,
                appServerProcessStartTimeMicroseconds: ProcessIdentityReader.startTimeMicroseconds(ofPID: pid),
                registeredAt: Date(timeIntervalSince1970: 0), threadID: thread
            ))
        }

        /// The agent's own terminal moved to another conversation.
        func switchConversation(to thread: String) throws {
            state.repos[0].worktrees[0].agents[0].providerSessionID = thread
            try register(thread: thread)
        }

        func binding(_ thread: String = "thread-1") -> AgentChatBinding {
            AgentChatBinding(agentID: agent.id, assignmentID: agent.assignmentID.uuidString, conversationID: thread)
        }

        func submit(_ id: String, thread: String = "thread-1") async -> AgentChatSubmissionResult {
            await service.submit(
                AgentChatSubmission(binding: binding(thread), submissionID: id, text: "hello"),
                worktreePath: path
            )
        }

        func answer(_ requestID: String, thread: String = "thread-1") async -> Bool {
            await service.answer(
                binding: binding(thread), requestID: requestID, decision: .accept,
                worktreePath: path
            )
        }

        func finishTurn(_ server: FakeCodexServer) {
            server.push(#"{"method":"thread/status/changed","params":{"threadId":"thread-1","status":{"type":"idle"}}}"#)
        }
    }

    final class Servers: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [FakeCodexServer] = []
        var all: [FakeCodexServer] { lock.withLock { made } }
        func make() -> FakeCodexServer {
            let server = FakeCodexServer()
            lock.withLock { made.append(server) }
            return server
        }
    }

    private func attached(_ feed: AgentChatFeed) -> AgentChatSnapshot? {
        if case .attached(let snapshot, _) = feed { return snapshot }
        return nil
    }

    private static let asking = [Sample.you("u1"), Sample.start("t1"), Sample.question("q1", turn: "t1")]

    @Test("@spec CHAT-3.15: When the user answers a request on a device that has only today's Chat, the application shall apply the answer to the same request that the new Chat shows.")
    func anAnswerFromTodaysChatReachesTheSameRequest() async throws {
        let connection = ScriptedConnection(history: Self.asking)
        let fixture = try Fixture(conversations: ConversationHost(connect: { _ in connection }))
        let chat = fixture.service.conversation(worktreePath: fixture.path, agentID: fixture.agent.id)
        #expect(Device(await chat.open(nil))?.view.requests.first?.state == .needsYou)
        let today = fixture.service.connection(worktreePath: fixture.path, agentID: fixture.agent.id, features: [])
        let snapshot = try #require(attached(await today.openResuming(nil)))
        #expect(snapshot.requests.map(\.id) == ["q1"])

        #expect(await today.answer(snapshot.binding, "q1", .answers(["q": ["Merge"]])))
        #expect(await chat.perform(.answer(askID: "q1", answerID: "mac", decision: .answers(["q": ["Not yet"]]), mode: nil, note: nil))
            == .alreadyAnswered(summary: "Merge"))
        #expect(await connection.performed.count == 1)
    }

    @Test("@spec CHAT-3.19: While no device shows an agent's conversation, the application shall still send an answer to one of its requests to the agent, and count only the first answer.")
    func aRequestIsAnsweredWithoutAnOpenViewer() async throws {
        let connection = ScriptedConnection(history: Self.asking)
        let fixture = try Fixture(conversations: ConversationHost(connect: { _ in connection }))
        func answer(_ id: String, _ option: String, ask: String = "q1") async -> ConversationOutcome {
            await fixture.service.answer(worktreePath: fixture.path, agentID: fixture.agent.id, askID: ask, answerID: id,
                                         decision: .answers(["q": [option]]))
        }
        #expect(await answer("first", "Merge") == .accepted)
        #expect(await answer("second", "Not yet") == .alreadyAnswered(summary: "Merge"))
        guard case .refused = await answer("third", "Merge", ask: "other") else { Issue.record("An unknown request was answered"); return }
        #expect(await connection.performed.count == 1)
    }

    @Test func aConversationTheAgentLeftTakesNoCommands() async throws {
        let connection = ScriptedConnection(history: Self.asking)
        let fixture = try Fixture(conversations: ConversationHost(connect: { _ in connection }))
        let chat = fixture.service.conversation(worktreePath: fixture.path, agentID: fixture.agent.id)
        guard case .refused = await chat.perform(.stop) else { Issue.record("It was not open"); return }
        #expect(Device(await chat.open(nil)) != nil)
        try fixture.switchConversation(to: "thread-2")
        guard case .refused = await chat.perform(.stop) else { Issue.record("The other conversation was stopped"); return }
        #expect(await connection.performed.isEmpty)
    }

    @Test func theNewChatIsOfferedOnlyToDevicesThatKnowIt() async throws {
        let fixture = try Fixture()
        #expect(fixture.service.connection(worktreePath: fixture.path, agentID: fixture.agent.id, features: []).conversation == nil)
        let new = fixture.service.connection(worktreePath: fixture.path, agentID: fixture.agent.id, features: [.conversation])
        guard case .olderHost? = await new.conversation?.open(nil) else { Issue.record("This agent has only today's Chat"); return }
    }

    @Test func whyDiscardsExpiredRequestsLeftByARestart() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? files.removeItem(at: root) }
        let question = AgentChatWhy(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"),
                                    passage: "Result", evidence: [], previous: [])
        struct SavedRequest: Encodable {
            let worktree = "/repo"
            let question: AgentChatWhy
            let expires: Date
        }
        func mailbox(expires: Date) throws -> URL {
            let path = root.appendingPathComponent("why-\(UUID().uuidString)", isDirectory: true)
            try files.createDirectory(at: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(SavedRequest(question: question, expires: expires))
            try data.write(to: path.appendingPathComponent("request"))
            return path
        }
        try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let expired = try mailbox(expires: .distantPast)
        let active = try mailbox(expires: .distantFuture)
        let result = await WhyHandoff(id: UUID(), root: root).request(question, worktree: "/repo") { .rejected(.busy) }
        #expect(result == .busy)
        #expect(!files.fileExists(atPath: expired.path))
        #expect(files.fileExists(atPath: active.path))
    }

    @Test func whyTimeoutIncludesSubmissionAndRemovesTheMailbox() async {
        let handoff = WhyHandoff(id: UUID())
        let question = AgentChatWhy(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"),
                                    passage: "Result", evidence: [], previous: [])
        let result = await handoff.request(question, worktree: "/repo", timeout: 0.05) {
            try? await Task.sleep(for: .seconds(2))
            return .rejected(.unavailable)
        }
        #expect(result == .timedOut)
        #expect(throws: (any Error).self) { try handoff.question(worktree: "/repo", environment: [:]) }
    }

    @Test func whyDoesNotWaitForAnAcknowledgementAfterTheCLIAnswers() async {
        let handoff = WhyHandoff(id: UUID())
        let question = AgentChatWhy(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"),
                                    passage: "Result", evidence: [], previous: [])
        let response = await handoff.request(question, worktree: "/repo") {
            try? handoff.answer("Cause", nextQuestion: "Why this?", worktree: "/repo", environment: [:])
            try? await Task.sleep(for: .seconds(2))
            return .rejected(.unavailable)
        }
        #expect(response == .answer("Cause", nextQuestion: "Why this?"))
    }

    @Test func whyCallsTheBoundSkillAndReturnsOnlyItsCLIAnswer() async throws {
        let fixture = try Fixture()
        let binding = fixture.binding()
        let connection = fixture.service.connection(worktreePath: fixture.path, agentID: binding.agentID, features: [])
        #expect(attached(await connection.open()) != nil)
        let question = AgentChatWhy(binding: binding, passage: "Result", evidence: ["Test"], previous: ["Cause"])
        var earlyResult: AgentChatWhy.Result?
        let task = Task {
            let result = await connection.explain(question)
            earlyResult = result
            return result
        }
        defer { task.cancel() }
        let server = try #require(fixture.servers.all.first)
        while server.sent("turn/start").isEmpty, earlyResult == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(earlyResult == nil)
        let params = try #require(server.sent("turn/start").first?["params"] as? [String: Any])
        let input = try #require(params["input"] as? [[String: Any]])
        let prompt = try #require(input.first?["text"] as? String)
        #expect(prompt.contains("graftty-why"))
        #expect(!prompt.contains("Cause"))
        let id = try #require(AgentChatWhy.requestID(in: prompt))
        let handoff = WhyHandoff(id: id)
        #expect(throws: (any Error).self) { try handoff.question(worktree: "/other", environment: [:]) }
        #expect(try handoff.question(worktree: fixture.path, environment: [:]) == question)
        #expect(throws: (any Error).self) {
            try handoff.question(worktree: fixture.path, environment: ["CODEX_THREAD_ID": "another-thread"])
        }
        #expect(try handoff.question(worktree: fixture.path, environment: [
            "CODEX_THREAD_ID": binding.conversationID, "CLAUDE_SESSION_ID": "inherited"
        ]) == question)
        #expect(throws: (any Error).self) {
            try handoff.answer("Other", nextQuestion: "Why?", worktree: fixture.path, environment: ["GRAFTTY_ASSIGNMENT_ID": "other"])
        }
        #expect(throws: (any Error).self) { try handoff.answer("Cause", nextQuestion: "Why?", worktree: fixture.path, environment: [:]) }
        #expect(throws: (any Error).self) {
            try handoff.answer("Constraint", nextQuestion: " ", worktree: fixture.path, environment: [:])
        }
        try handoff.answer("Constraint", nextQuestion: "Why was the buffer bounded?", worktree: fixture.path, environment: [:])
        #expect(await task.value == .answer("Constraint", nextQuestion: "Why was the buffer bounded?"))
        #expect(throws: (any Error).self) { try handoff.answer("Late", nextQuestion: "Why?", worktree: fixture.path, environment: [:]) }
        try fixture.switchConversation(to: "other")
        #expect(await connection.explain(question) == .unavailable)
        #expect(server.sent("turn/start").count == 1)
    }

    @Test func submittingStartsATurnOnTheBoundSession() async throws {
        let fixture = try Fixture()
        #expect(attached(await fixture.service.open(worktreePath: fixture.path, agentID: fixture.agent.id)) != nil)
        #expect(await fixture.submit("s1") == .accepted)
        #expect(fixture.servers.all.first?.sent("turn/start").count == 1)
    }

    @Test func submissionsRequireTheOpenedTabAndNegotiatedMode() async throws {
        let fixture = try Fixture()
        let binding = fixture.binding()
        let legacy = fixture.service.connection(worktreePath: fixture.path, agentID: binding.agentID, features: [])
        let other = fixture.service.connection(worktreePath: fixture.path, agentID: "another-tab",
                                               features: .midTurnSteering)
        #expect(attached(await legacy.open()) != nil)
        let message = AgentChatSubmission(binding: binding, submissionID: "q1", text: "follow up", mode: .queue)
        #expect(await other.submit(message) == .rejected(.staleBinding))
        #expect(await legacy.submit(message) == .rejected(.unavailable))
        #expect(fixture.servers.all.first?.sent("turn/start").isEmpty == true)
    }

    @Test("@spec AGENT-6.205: When an authenticated viewer submits a message or answers an approval in agent Chat, the application shall admit the action without requiring or altering terminal display ownership.")
    func authenticatedViewersActWithoutTerminalDisplayOwnership() async throws {
        let fixture = try Fixture()
        let first = fixture.service.connection(worktreePath: fixture.path, agentID: fixture.agent.id, features: .terminalDraft)
        let second = fixture.service.connection(worktreePath: fixture.path, agentID: fixture.agent.id, features: .terminalDraft)
        guard case .attached(_, let updates) = await first.open(),
              attached(await second.open()) != nil else {
            Issue.record("Expected both viewer connections to attach"); return
        }
        let server = try #require(fixture.servers.all.first)
        #expect(fixture.servers.all.count == 1)

        // First viewer submits without any terminal display ownership claim.
        #expect(await first.submit(.init(binding: fixture.binding(), submissionID: "s1", text: "from phone")) == .accepted)
        fixture.finishTurn(server)
        for await update in updates {
            if case .turnState(.idle) = update.event { break }
        }

        // Second viewer submits to the same shared session without claiming display ownership.
        #expect(await second.submit(.init(binding: fixture.binding(), submissionID: "s2", text: "from mac")) == .accepted)
        #expect(server.sent("turn/start").count == 2)

        // Pending approval can be answered by any authenticated viewer connection.
        server.push(#"{"id":7,"method":"item/commandExecution/requestApproval","params":{"threadId":"thread-1","turnId":"t","itemId":"i","command":"swift test"}}"#)
        for await update in updates {
            if case .requestOpened(let req) = update.event, req.id == "7" { break }
        }
        #expect(await second.answer(fixture.binding(), "7", .accept) == true)
    }

    @Test("@spec AGENT-6.187: When a paired viewer selects Chat or Terminal, the application shall change only that viewer's presentation and preserve the terminal's display ownership.")
    func openingChatSendsNoTurnsAndSharesOneSession() async throws {
        let fixture = try Fixture()
        let viewer = fixture.service.connection(worktreePath: fixture.path, agentID: fixture.agent.id, features: .terminalDraft)
        #expect(attached(await viewer.open()) != nil)
        #expect(attached(await fixture.service.open(worktreePath: fixture.path, agentID: fixture.agent.id)) != nil)
        #expect(fixture.servers.all.count == 1)
        #expect(fixture.servers.all.first?.sent("turn/start").isEmpty == true)
    }

    @Test func aConversationChangedInTheTerminalRejectsTheOldDraft() async throws {
        let fixture = try Fixture()
        _ = await fixture.service.open(worktreePath: fixture.path, agentID: fixture.agent.id)
        try fixture.switchConversation(to: "thread-2")

        #expect(await fixture.submit("s1") == .rejected(.staleBinding))
        #expect(fixture.servers.all.first?.sent("turn/start").isEmpty == true)

        let reopened = attached(await fixture.service.open(worktreePath: fixture.path, agentID: fixture.agent.id))
        #expect(reopened?.binding == fixture.binding("thread-2"))
        #expect(await fixture.submit("s2", thread: "thread-2") == .accepted)
    }

    @Test func aTabWithNoRegisteredServerIsUnavailable() async throws {
        let fixture = try Fixture()
        try fixture.storage.delete(teamID: "/repo", worktree: fixture.path, paneSessionName: fixture.sessionName)

        #expect(attached(await fixture.service.open(worktreePath: fixture.path, agentID: fixture.agent.id)) == nil)
        #expect(attached(await fixture.service.open(worktreePath: fixture.path, agentID: "codex-unknown")) == nil)
    }

    @Test func anAntigravityTabOpensFromItsPresenceRecord() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-agent-chat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let slot = PaneSlotID(), pane = PaneSessionID()
        let sessionName = ZmxLauncher.sessionName(for: pane)
        var agent = ManagedAgent(name: "Antigravity", provider: .antigravity, parent: nil)
        agent.paneSlotID = slot
        agent.providerSessionID = "conv-1"
        var worktree = WorktreeEntry(path: "/repo/wt", branch: "wt", state: .running)
        worktree.paneSessions[slot] = pane
        worktree.agents = [agent]
        let state = AppState(repos: [RepoEntry(path: "/repo", displayName: "Repo", worktrees: [worktree])])
        let presence = TeamPresenceStorage(rootDirectory: directory)
        let pid = ProcessInfo.processInfo.processIdentifier
        let start = try #require(ProcessIdentityReader.startTimeMicroseconds(ofPID: pid))
        try presence.write(TeamPresenceRecord(
            teamID: "/repo", worktree: "/repo/wt", runtime: .antigravity, paneSessionName: sessionName, pid: pid,
            processStartTimeMicroseconds: start,
            registeredAt: Date(), runtimeSessionID: "conv-1",
            transport: .antigravity(port: 6100, conversationID: "conv-1", tokenPath: "/t/1.token")
        ))
        let opened = Targets()
        let service = AgentChatService(
            host: AgentChatHost(makeBackend: { endpoint in
                opened.append(endpoint.target)
                return AntigravityChatSession(
                    binding: endpoint.binding, conversationID: "conv-1",
                    rpc: FakeAntigravityRPC(history: Data(#"{"steps":[]}"#.utf8))
                )
            }),
            storage: CodexAppServerSessionStorage(rootDirectory: directory), presence: presence,
            state: { state }
        )
        #expect(attached(await service.open(worktreePath: "/repo/wt", agentID: agent.id)) != nil)
        #expect(opened.all == [.antigravity(port: 6100, conversationID: "conv-1", tokenPath: "/t/1.token", pid: pid, processStart: start)])
    }

    @Test("@spec AGENT-6.234: When a viewer opens Chat on a Claude tab, the application shall attach only when Claude's live session file and transcript for the tab's conversation exist, and otherwise report that the session is not connected.")
    func aClaudeTabOpensFromItsSessionFileAndTranscript() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("graftty-claude-\(UUID().uuidString)")
        let worktreePath = "/repo/wt"
        let projects = root.appendingPathComponent("projects/\(ClaudeTranscriptLocator.slug(worktreePath))")
        let sessions = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let slot = PaneSlotID(), pane = PaneSessionID()
        var agent = ManagedAgent(name: "Claude", provider: .claude, parent: nil)
        agent.paneSlotID = slot
        agent.providerSessionID = "session-1"
        var worktree = WorktreeEntry(path: worktreePath, branch: "wt", state: .running)
        worktree.paneSessions[slot] = pane
        worktree.agents = [agent]
        let state = AppState(repos: [RepoEntry(path: "/repo", displayName: "Repo", worktrees: [worktree])])
        let opened = Targets()
        let service = AgentChatService(
            host: AgentChatHost(makeBackend: { endpoint in
                opened.append(endpoint.target)
                return AntigravityChatSession(
                    binding: endpoint.binding, conversationID: "x",
                    rpc: FakeAntigravityRPC(history: Data(#"{"steps":[]}"#.utf8))
                )
            }),
            storage: CodexAppServerSessionStorage(rootDirectory: root), claudeDirectory: root,
            state: { state }
        )
        let notConnected = "This Claude session is not connected to Graftty, so Chat cannot attach to it."

        if case .unavailable(let reason) = await service.open(worktreePath: worktreePath, agentID: agent.id) {
            #expect(reason == notConnected)
        } else {
            Issue.record("expected Chat to be unavailable without a transcript")
        }

        let transcript = projects.appendingPathComponent("session-1.jsonl")
        try Data().write(to: transcript)
        let pid = ProcessInfo.processInfo.processIdentifier
        if case .unavailable(let reason) = await service.open(worktreePath: worktreePath, agentID: agent.id) {
            #expect(reason == notConnected)
        } else {
            Issue.record("expected Chat to be unavailable without a live session file")
        }

        try Data(#"{"pid":\#(pid),"sessionId":"session-1","status":"idle"}"#.utf8)
            .write(to: sessions.appendingPathComponent("\(pid).json"))
        #expect(attached(await service.open(worktreePath: worktreePath, agentID: agent.id)) != nil)
        guard case .claude(let target)? = opened.all.first else {
            Issue.record("expected a Claude target")
            return
        }
        #expect(target.sessionID == "session-1")
        #expect(target.transcriptURL.standardizedFileURL.path == transcript.standardizedFileURL.path)
        #expect(target.sessionsDirectory.standardizedFileURL.path == sessions.standardizedFileURL.path)
        #expect(target.paneSessionName == ZmxLauncher.sessionName(for: pane))
        #expect(target.pid == pid)
    }

    final class Targets: @unchecked Sendable {
        private let lock = NSLock()
        private var targets: [AgentChatEndpoint.Target] = []
        var all: [AgentChatEndpoint.Target] { lock.withLock { targets } }
        func append(_ target: AgentChatEndpoint.Target) { lock.withLock { targets.append(target) } }
    }
}
