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

    /// A running agent whose real Chat session talks to a stand-in for its provider.
    @MainActor
    private final class ControlledAgent {
        let path = "/repo/wt", conversation = "thread-1"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("graftty-chat-control-\(UUID().uuidString)")
        let agent: ManagedAgent
        let sessionName: String
        private(set) var connection: AgentChatConnection!
        private var service: AgentChatService!
        private let codex = FakeCodexServer()
        private let antigravity = FakeAntigravityRPC(history: Data(#"{"steps":[]}"#.utf8))
        private let claude = FakeClaudeTerminal()
        private let permissions = ClaudeChatPermissionRegistry(isAlive: { _ in true })

        var binding: AgentChatBinding {
            AgentChatBinding(agentID: agent.id, assignmentID: agent.assignmentID.uuidString, conversationID: conversation)
        }

        init(_ provider: TeamHookRuntime) throws {
            let slot = PaneSlotID(), pane = PaneSessionID()
            sessionName = ZmxLauncher.sessionName(for: pane)
            var agent = ManagedAgent(name: "Agent", provider: provider, parent: nil)
            agent.paneSlotID = slot
            agent.providerSessionID = conversation
            self.agent = agent
            var worktree = WorktreeEntry(path: path, branch: "wt", state: .running)
            worktree.paneSessions[slot] = pane
            worktree.agents = [agent]
            let state = AppState(repos: [RepoEntry(path: "/repo", displayName: "Repo", worktrees: [worktree])])

            let projects = directory.appendingPathComponent("projects/\(ClaudeTranscriptLocator.slug(path))")
            let sessions = directory.appendingPathComponent("sessions")
            for folder in [projects, sessions] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            let storage = CodexAppServerSessionStorage(rootDirectory: directory), presence = TeamPresenceStorage(rootDirectory: directory)
            let pid = ProcessInfo.processInfo.processIdentifier, start = ProcessIdentityReader.startTimeMicroseconds(ofPID: pid)
            switch provider {
            case .antigravity:
                try presence.write(TeamPresenceRecord(
                    teamID: "/repo", worktree: path, runtime: .antigravity, paneSessionName: sessionName, pid: pid,
                    processStartTimeMicroseconds: start, registeredAt: Date(), runtimeSessionID: conversation,
                    transport: .antigravity(port: 6100, conversationID: conversation, tokenPath: "/t/1.token")))
            case .claude:
                try Data().write(to: projects.appendingPathComponent("\(conversation).jsonl"))
                try Data(#"{"pid":\#(pid),"sessionId":"\#(conversation)","status":"idle"}"#.utf8)
                    .write(to: sessions.appendingPathComponent("\(pid).json"))
            default:
                try storage.write(CodexAppServerSessionRecord(
                    teamID: "/repo", worktree: path, paneSessionName: sessionName, socketPath: "/tmp/a.sock",
                    realBinaryPath: "/usr/bin/codex", appServerPID: pid, appServerProcessStartTimeMicroseconds: start,
                    registeredAt: Date(timeIntervalSince1970: 0), threadID: conversation))
            }
            let host = AgentChatHost(makeBackend: { [codex, antigravity, claude, permissions, conversation] endpoint in
                switch endpoint.target {
                case .codex: return CodexChatSession(binding: endpoint.binding, transport: codex)
                case .antigravity: return AntigravityChatSession(binding: endpoint.binding, conversationID: conversation, rpc: antigravity)
                case .claude(let target):
                    return ClaudeChatSession(binding: endpoint.binding, target: target, pane: claude.io, registry: permissions,
                        tickInterval: .milliseconds(20), sleep: { _ in },
                        readStatus: { ClaudeSessionStatus(pid: target.pid, sessionID: conversation, status: claude.status) },
                        isAlive: { _ in true })
                }
            })
            service = AgentChatService(host: host, storage: storage, presence: presence, claudeDirectory: directory, state: { state })
            connection = service.connection(worktreePath: path, agentID: agent.id, features: .fullChat)
        }

        func message(
            _ id: String, _ text: String, mode: AgentChatSubmissionMode? = nil, documents: [AgentChatDocument] = []
        ) -> AgentChatSubmission {
            AgentChatSubmission(binding: binding, submissionID: id, text: text, mode: mode, documents: documents)
        }

        /// The agent asks for something that Chat can answer.
        func ask() async {
            switch agent.provider {
            case .antigravity:
                antigravity.push(Data("""
                {"update":{"trajectoryId":"story","status":"CASCADE_RUN_STATUS_RUNNING","mainTrajectoryUpdate":{
                  "stepsUpdate":{"indices":[3],"steps":[{"type":"CORTEX_STEP_TYPE_ASK_QUESTION",
                    "status":"CORTEX_STEP_STATUS_WAITING","requestedInteraction":{"askQuestion":{"questions":[
                      {"question":"Where?","options":[{"id":"a","text":"Mac"}]}]}}}]}}}}
                """.utf8))
            case .claude:
                _ = await permissions.register(ChatPermissionRequest(
                    requestID: "req-1", secret: "s", sessionID: conversation, paneSessionName: sessionName,
                    toolName: "Bash", toolInput: ["command": "swift test"], hookPID: 9))
                claude.status = .waiting
            default:
                codex.push(#"{"id":7,"method":"item/commandExecution/requestApproval","params":{"threadId":"thread-1","turnId":"turn-new","itemId":"i","command":"swift test"}}"#)
            }
        }

        /// The latest message as the provider got it.
        var lastMessage: String {
            switch agent.provider {
            case .antigravity: "\(antigravity.calls("SendUserCascadeMessage").last ?? [:])"
            case .claude: claude.messages.last ?? ""
            default: "\(codex.sent("turn/start").last ?? [:])"
            }
        }

        /// What reached the provider: messages, stops and answers, in that order.
        func delivered() async -> [Int] {
            switch agent.provider {
            case .antigravity:
                return ["SendUserCascadeMessage", "CancelCascadeInvocation", "HandleCascadeUserInteraction"].map { antigravity.calls($0).count }
            case .claude:
                let answered = await permissions.poll(requestID: "req-1", secret: "s") == .allow
                return [claude.messages.count, claude.stops, answered ? 1 : 0]
            default:
                return [codex.sent("turn/start").count + codex.sent("turn/steer").count, codex.sent("turn/interrupt").count,
                        codex.sent.filter { $0["method"] == nil && $0["result"] != nil }.count]
            }
        }
    }

    /// Claude Code's input box, as far as Chat reads and types in it.
    private final class FakeClaudeTerminal: @unchecked Sendable {
        private let lock = NSLock()
        private var box = "", leftInsertMode = false, stopped = 0
        private var submitted: [String] = []
        private var current = ClaudeSessionStatus.Status.idle

        var messages: [String] { lock.withLock { submitted } }
        var stops: Int { lock.withLock { stopped } }
        var status: ClaudeSessionStatus.Status {
            get { lock.withLock { current } }
            set { lock.withLock { current = newValue } }
        }

        private static func screen(_ name: String) throws -> String {
            let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("ChatFixtures/claude/screens/\(name).vt")
            return String(decoding: try Data(contentsOf: url), as: UTF8.self)
        }

        var io: ClaudePaneIO {
            ClaudePaneIO(readScreen: { [self] in
                let (text, normal) = lock.withLock { (box, leftInsertMode) }
                // Claude Code indents each line after the first.
                let drawn = text.replacingOccurrences(of: "\n", with: "\r\n  ")
                if !text.isEmpty { return try Self.screen("single-line").replacingOccurrences(of: "fix the login bug", with: drawn) }
                return try Self.screen(normal ? "vim-normal" : "empty-placeholder")
            }, send: { [self] keys in
                lock.withLock {
                    switch keys {
                    case "\r":
                        submitted.append(box)
                        (box, current) = ("", .busy)
                    case "\u{1B}":
                        if leftInsertMode { stopped += 1 } else { leftInsertMode = true }
                    default:
                        box = keys.replacingOccurrences(of: "\u{1B}[200~", with: "").replacingOccurrences(of: "\u{1B}[201~", with: "")
                    }
                }
            })
        }
    }

    @Test("@spec AGENT-6.205: When an authenticated viewer sends a message or a file, steers, stops or answers in the Chat of a Codex, Claude or Antigravity agent, the application shall admit the action without requiring or altering terminal display ownership or the terminal's size.",
          arguments: [TeamHookRuntime.codex, .claude, .antigravity], [false, true])
    func chatActsWhileAnotherDisplayControlsTheTerminal(provider: TeamHookRuntime, attachesFile: Bool) async throws {
        let tab = try ControlledAgent(provider)
        defer { try? FileManager.default.removeItem(at: tab.directory) }
        let ownership = SessionDisplayOwnershipStore(), phone = DisplayClientID("phone")
        let grid = try DisplayGrid(cols: 73, rows: 29)
        _ = ownership.attachClient(sessionName: tab.sessionName, clientID: phone, kind: .ios, role: .interactive, visible: true, grid: grid)
        try #require(ownership.claimOwner(sessionName: tab.sessionName, clientID: phone, kind: .ios, grid: grid).accepted)
        let before = ownership.snapshot(sessionName: tab.sessionName)

        #expect(attached(await tab.connection.open()) != nil)
        let files = attachesFile ? [AgentChatDocument(name: "notes.txt", data: Data("hello".utf8))] : []
        #expect(await tab.connection.submit(tab.message("s1", "Start", documents: files)) == .accepted)
        #expect(tab.lastMessage.contains("notes.txt") == attachesFile)
        #expect(await tab.connection.submit(tab.message("s2", "Redirect", mode: .steer)) == .accepted)
        #expect(await tab.connection.interrupt(tab.binding))
        await tab.ask()
        var request: AgentChatPendingRequest?
        for _ in 0..<400 {
            request = attached(await tab.connection.open())?.requests.first { $0.canAnswerInChat }
            if request != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let asked = try #require(request)
        let decision = asked.questions.map { AgentChatDecision.answers([$0[0].id: ["Mac"]]) } ?? .accept
        #expect(await tab.connection.answer(tab.binding, asked.id, decision))

        #expect(await tab.delivered() == [2, 1, 1])
        #expect(ownership.snapshot(sessionName: tab.sessionName) == before)
    }

    @Test("Chat reads and types in a Claude terminal without attaching to it or sizing it")
    func claudeChatOnlyReadsAndTypes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("graftty-chat-zmx-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let zmx = directory.appendingPathComponent("zmx"), log = directory.appendingPathComponent("log")
        try "#!/bin/sh\necho \"$*\" >> '\(log.path)'\n".write(to: zmx, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: zmx.path)
        let pane = ClaudePaneIO.zmx(launcher: ZmxLauncher(executable: zmx, zmxDir: directory), sessionName: "graftty-abc")
        _ = try await pane.readScreen()
        try await pane.send("hello")
        #expect(try String(contentsOf: log, encoding: .utf8) == "history graftty-abc --vt --screen\nsend graftty-abc hello\n")
    }

    @Test func viewersOfOneAgentShareItsTurnsAndApprovals() async throws {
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

    @Test("@spec AGENT-6.187: When viewers open the Chat of one agent, the application shall share one provider session between them and start no turn.")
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
