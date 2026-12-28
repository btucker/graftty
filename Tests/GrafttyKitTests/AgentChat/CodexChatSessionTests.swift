import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

/// Stands in for a Codex app-server: records what the client sends and
/// answers each request from a table.
final class FakeCodexServer: CodexChatTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<String, Error>.Continuation?
    private var sentMessages: [[String: Any]] = []
    private var replies: [String: Any] = [:]
    private var errors: [String: String] = [:]
    private var held: Set<String> = []
    private var failing: Set<String> = []
    private let stream: AsyncThrowingStream<String, Error>
    let serverIsRunning: Bool

    init(history: String = #"{"thread":{"id":"thread-1","status":{"type":"idle"},"turns":[]}}"#,
         serverIsRunning: Bool = true) {
        self.serverIsRunning = serverIsRunning
        var captured: AsyncThrowingStream<String, Error>.Continuation?
        stream = AsyncThrowingStream { captured = $0 }
        continuation = captured
        replies = [
            "initialize": [String: Any](),
            "thread/resume": Self.object(history),
            "skills/list": ["data": [[String: Any]]()],
            "turn/start": ["turn": ["id": "turn-new"]],
            "turn/steer": [String: Any](),
            "turn/interrupt": [String: Any](),
        ]
    }

    static func object(_ text: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }

    func reply(to method: String, with result: String) {
        lock.withLock { replies[method] = Self.object(result) }
    }

    func refuse(_ method: String, with error: String) {
        lock.withLock { errors[method] = error }
    }

    /// Leaves requests for `method` unanswered until `release`.
    func hold(_ method: String) { lock.withLock { _ = held.insert(method) } }
    func failSends(of method: String) { lock.withLock { _ = failing.insert(method) } }
    func allowSends(of method: String) { lock.withLock { _ = failing.remove(method) } }

    func release(_ method: String) {
        let pending = lock.withLock { () -> [[String: Any]] in
            held.remove(method)
            return sentMessages.filter { $0["method"] as? String == method }
        }
        for message in pending { answer(message) }
    }

    var sent: [[String: Any]] { lock.withLock { sentMessages } }
    func sent(_ method: String) -> [[String: Any]] { sent.filter { $0["method"] as? String == method } }

    func push(_ text: String) { lock.withLock { continuation }?.yield(text) }
    func disconnect() { lock.withLock { continuation }?.finish() }

    func send(_ text: String) async throws {
        let message = Self.object(text)
        let method = message["method"] as? String ?? ""
        let (shouldFail, shouldHold) = lock.withLock { () -> (Bool, Bool) in
            sentMessages.append(message)
            return (failing.contains(method), held.contains(method))
        }
        if shouldFail { throw CodexChatTransportError.closed }
        if !shouldHold { answer(message) }
    }

    private func answer(_ message: [String: Any]) {
        guard let id = message["id"], let method = message["method"] as? String else { return }
        let reply: [String: Any]? = lock.withLock {
            if let error = errors[method] { return ["id": id, "error": ["message": error]] }
            return replies[method].map { ["id": id, "result": $0] }
        }
        guard let reply, let data = try? JSONSerialization.data(withJSONObject: reply) else { return }
        push(String(decoding: data, as: UTF8.self))
    }

    func messages() -> AsyncThrowingStream<String, Error> { stream }
    func close() async { disconnect() }
}

@Suite("CodexChatSession")
struct CodexChatSessionTests {
    private let binding = AgentChatBinding(agentID: "codex-1", assignmentID: "A", conversationID: "thread-1")

    private func started(_ server: FakeCodexServer) async throws -> CodexChatSession {
        let session = CodexChatSession(binding: binding, transport: server)
        try await session.start()
        return session
    }

    /// Waits until the session's snapshot satisfies `condition`.
    private func eventually(
        _ session: CodexChatSession, _ condition: @Sendable (AgentChatSnapshot) -> Bool
    ) async -> AgentChatSnapshot {
        for _ in 0..<400 {
            let snapshot = await session.snapshot
            if condition(snapshot) { return snapshot }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return await session.snapshot
    }

    @Test("@spec AGENT-6.252: When Codex requests user input, Chat shall present the questions and return one complete set of answers keyed by question ID to the pending request.")
    func codexQuestions() async throws {
        let server = FakeCodexServer()
        let session = try await started(server)
        let message = """
        {"id":42,"method":"item/tool/requestUserInput","params":{"threadId":"thread-1","questions":[
          {"id":"color","header":"Color","question":"Which color?","isOther":false,
           "options":[{"label":"Teal","description":"Cool"},{"label":"Gold","description":"Warm"}]},
          {"id":"why","question":"Why?","options":null}]}}
        """
        server.push(message)
        let snapshot = await eventually(session) { !$0.requests.isEmpty }
        let request = try #require(snapshot.requests.first)
        #expect(request.canAnswerInChat)
        #expect(!request.allows(.accept))
        #expect(request.questions?.first?.options.first?.description == "Cool")
        let draft = AgentChatSubmission(binding: binding, submissionID: "draft", text: "Wait")
        #expect(await session.submit(draft, features: []) == .rejected(.busy))
        #expect(await session.answer(requestID: request.id, decision: .accept) == false)
        #expect(await session.answer(requestID: request.id, decision: .answers(["color": ["Teal"]])) == false)
        #expect(await session.answer(requestID: request.id, decision: .answers(["color": ["Blue"], "why": ["Sky"]])) == false)
        let answers = ["color": ["Gold"], "why": ["Sunrise"]]
        server.failSends(of: "")
        #expect(await session.answer(requestID: request.id, decision: .answers(answers)) == false)
        server.allowSends(of: "")
        #expect(await session.answer(requestID: request.id, decision: .answers(answers)))
        #expect(await session.answer(requestID: request.id, decision: .answers(answers)) == false)
        let response = try #require(server.sent.last { $0["result"] != nil })
        #expect(response["id"] as? Int == 42)
        let result = try #require(response["result"] as? [String: Any])
        #expect(result["answers"] as? [String: [String: [String]]] == answers.mapValues { ["answers": $0] })
        server.push(#"{"method":"serverRequest/resolved","params":{"threadId":"thread-1","requestId":42}}"#)
        server.push(message)
        let next = await eventually(session) { $0.requests.first?.id != request.id && !$0.requests.isEmpty }
        #expect(next.requests.count == 1)
        #expect(next.requests.first?.id != request.id)
        #expect(await session.answer(requestID: request.id, decision: .answers(answers)) == false)
        await session.stop()
    }

    @Test func attachingRejoinsTheRunningThreadAndLoadsItsHistory() async throws {
        let server = FakeCodexServer(history: """
        {"thread":{"id":"thread-1","status":{"type":"active","activeFlags":[]},"turns":[
          {"id":"t1","status":"inProgress","items":[
            {"type":"userMessage","id":"u1","clientId":null,"content":[{"type":"text","text":"typed in the TUI"}]}]}]}}
        """)
        server.reply(to: "skills/list", with: """
        {"data":[{"cwd":"/repo","skills":[{"name":"review","description":"Review changes","enabled":true}]}]}
        """)
        let session = try await started(server)

        let resume = try #require(server.sent("thread/resume").first?["params"] as? [String: Any])
        #expect(resume["threadId"] as? String == "thread-1")
        #expect(server.sent("thread/start").isEmpty)

        let snapshot = await eventually(session) { !$0.commands.isEmpty }
        #expect(snapshot.items.map(\.text) == ["typed in the TUI"])
        #expect(snapshot.turnState == .active)
        #expect(snapshot.commands.map(\.name) == ["review"])
    }

    @Test func aJoinReplyWithoutTheConversationFailsTheAttach() async throws {
        let server = FakeCodexServer(history: "{}")
        let session = CodexChatSession(binding: binding, transport: server)
        await #expect(throws: CodexChatTransportError.self) { try await session.start() }
    }

    @Test func aLongConversationOpensWithItsLatestRows() async throws {
        let items = (1...450).map {
            #"{"type":"userMessage","id":"u\#($0)","clientId":null,"content":[{"type":"text","text":"message \#($0)"}]}"#
        }.joined(separator: ",")
        let server = FakeCodexServer(history: """
        {"thread":{"id":"thread-1","status":{"type":"idle"},"turns":[{"id":"t1","status":"completed","items":[\(items)]}]}}
        """)
        let session = try await started(server)

        let (snapshot, _) = await session.subscribe()
        #expect(snapshot.items.count == 400)
        #expect(snapshot.items.first?.text == "message 51")
        #expect(snapshot.items.last?.text == "message 450")
    }

    @Test("@spec AGENT-6.184: When a user switches views during a turn, the application shall continue displaying that turn in the selected view and show each submitted message exactly once.")
    func aTurnEnteredInTheTerminalAppearsOnceForEverySubscriber() async throws {
        let server = FakeCodexServer()
        let session = try await started(server)
        let (initial, updates) = await session.subscribe()
        #expect(initial.items.isEmpty)

        let completed = """
        {"method":"item/completed","params":{"threadId":"thread-1","turnId":"t2","completedAtMs":1,
         "item":{"type":"userMessage","id":"u2","clientId":null,"content":[{"type":"text","text":"from TUI"}]}}}
        """
        server.push(#"{"method":"item/started","params":{"threadId":"thread-1","turnId":"t2","startedAtMs":1,"item":{"type":"userMessage","id":"u2","clientId":null,"content":[{"type":"text","text":"from TUI"}]}}}"#)
        server.push(completed)
        server.push(#"{"method":"item/agentMessage/delta","params":{"threadId":"thread-1","turnId":"t2","itemId":"a2","delta":"BRAVO"}}"#)

        var viewer = AgentChatTranscript(snapshot: initial)
        for await update in updates {
            viewer.apply(update)
            if viewer.snapshot.items.count == 2 { break }
        }
        #expect(viewer.snapshot.items.map(\.text) == ["from TUI", "BRAVO"])
        #expect(await session.snapshot.items == viewer.snapshot.items)
    }

    @Test("@spec AGENT-6.282: When a viewer submits a queued message while a turn is active, the host shall store it in the shared session queue, broadcast the updated queue to every midTurnSteering viewer, and automatically submit the head queued message once the turn returns to idle with no pending requests.")
    func queueBroadcastsAndDrainsOnce() async throws {
        let server = FakeCodexServer()
        let session = try await started(server)
        server.push(#"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"t1"}}}"#)
        _ = await eventually(session) { $0.turnState == .active }
        let (_, first) = await session.subscribe(features: .midTurnSteering)
        let (_, second) = await session.subscribe(features: .midTurnSteering)
        let message = AgentChatSubmission(binding: binding, submissionID: "q", text: "Follow up", mode: .queue)
        #expect(await session.submit(message, features: .midTurnSteering) == .accepted)
        #expect(await session.submit(message, features: .midTurnSteering) == .accepted)
        #expect(await session.snapshot.queuedMessages?.map(\.id) == ["q"])
        #expect(server.sent("turn/start").isEmpty)
        server.push(#"{"id":4,"method":"item/commandExecution/requestApproval","params":{"threadId":"thread-1","command":"ls"}}"#)
        server.push(#"{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"t1"}}}"#)
        let pending = await eventually(session) { $0.turnState == .idle && !$0.requests.isEmpty }
        #expect(pending.queuedMessages?.map(\.id) == ["q"])
        #expect(server.sent("turn/start").isEmpty)
        server.push(#"{"method":"serverRequest/resolved","params":{"threadId":"thread-1","requestId":4}}"#)
        _ = await eventually(session) { $0.queuedMessages?.isEmpty == true }
        #expect(server.sent("turn/start").count == 1)
        await session.stop(reason: "done")
        for stream in [first, second] {
            var queues: [[String]] = []
            for await update in stream {
                if case .queuedMessages(let queue) = update.event { queues.append(queue.map(\.id)) }
            }
            #expect(queues == [["q"], []])
        }
    }

    @Test func terminalWhyWaitsForInitialSkillDiscovery() async throws {
        let server = FakeCodexServer()
        server.hold("skills/list")
        server.reply(to: "skills/list", with: #"{"data":[{"skills":[{"name":"graftty-why","description":"Explain","path":"/skills/graftty-why/SKILL.md","enabled":true}]}]}"#)
        let session = try await started(server)
        let submit = Task { await session.submit(submissionID: "why", text: AgentChatWhy.invocation(UUID())) }
        try await Task.sleep(for: .milliseconds(60))
        #expect(server.sent("turn/start").isEmpty)
        server.release("skills/list")
        #expect(await submit.value == .accepted)
        let params = try #require(server.sent("turn/start").first?["params"] as? [String: Any])
        #expect((params["input"] as? [[String: Any]])?.map { $0["type"] as? String } == ["text", "skill"])
        server.disconnect()
    }

    @Test("@spec AGENT-6.284: When a viewer sends a mid-turn steer to an active Codex Chat tab, the application shall send turn/steer with the active turn's expectedTurnId, retry once with turn/start if the turn completed in flight, and send turn/interrupt on Stop.")
    func steerAndInterruptUseTheActiveTurnID() async throws {
        let server = FakeCodexServer(history: #"{"thread":{"id":"thread-1","turns":[{"id":"t1","status":"inProgress","items":[]}]}}"#)
        server.reply(to: "skills/list", with: #"{"data":[{"skills":[{"name":"review","description":"Review","path":"/skills/review/SKILL.md","enabled":true}]}]}"#)
        let session = try await started(server)
        _ = await eventually(session) { $0.commands.first?.invocation == "$review" }
        let message = AgentChatSubmission(binding: binding, submissionID: "s", text: "$review the changes", mode: .steer)
        #expect(await session.submit(message, features: .midTurnSteering) == .accepted)
        let steer = server.sent("turn/steer").first?["params"] as? [String: Any]
        #expect(steer?["expectedTurnId"] as? String == "t1")
        #expect(steer?["clientUserMessageId"] as? String == "s")
        #expect((steer?["input"] as? [[String: Any]])?.map { $0["type"] as? String } == ["text", "skill"])
        server.push(#"{"method":"item/completed","params":{"threadId":"thread-1","turnId":"t1","item":{"type":"userMessage","id":"echo","content":[{"type":"text","text":"$review the changes"},{"type":"skill","name":"review","path":"/skills/review/SKILL.md"}]}}}"#)
        let echo = await eventually(session) { $0.items.last?.id == "echo" }
        #expect(echo.items.last?.isSteer == true)
        #expect(echo.items.last?.submissionID == "s")
        #expect(await session.interrupt())
        let stop = server.sent("turn/interrupt").first?["params"] as? [String: Any]
        #expect(stop?["turnId"] as? String == "t1")
    }

    @Test func aLegacyEchoSkipsARepeatedItemWithTheSameText() async throws {
        let server = FakeCodexServer(history: """
        {"thread":{"id":"thread-1","turns":[{"id":"t1","status":"inProgress","items":[
          {"type":"userMessage","id":"terminal","content":[{"type":"text","text":"Continue"}]}]}]}}
        """)
        let session = try await started(server)
        let message = AgentChatSubmission(binding: binding, submissionID: "s", text: "Continue", mode: .steer)
        #expect(await session.submit(message, features: .midTurnSteering) == .accepted)

        for id in ["terminal", "echo"] {
            server.push("""
            {"method":"item/completed","params":{"threadId":"thread-1","turnId":"t1","item":{
              "type":"userMessage","id":"\(id)","content":[{"type":"text","text":"Continue"}]}}}
            """)
        }
        let snapshot = await eventually(session) { $0.items.count == 2 }
        #expect(snapshot.items.map(\.submissionID) == [nil, "s"])
        #expect(snapshot.items.map(\.isSteer) == [nil, true])
    }

    @Test func aLateStartReplyDoesNotResurrectATurnAfterAnIdleStatus() async throws {
        let server = FakeCodexServer()
        server.hold("turn/start")
        let session = try await started(server)
        async let starting = session.submit(submissionID: "s", text: "Quick task")
        for _ in 0..<400 where server.sent("turn/start").isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(server.sent("turn/start").count == 1)
        server.push(#"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"turn-new"}}}"#)
        #expect(await eventually(session) { $0.turnState == .active }.turnState == .active)
        server.push(#"{"method":"thread/status/changed","params":{"threadId":"thread-1","status":{"type":"idle"}}}"#)
        #expect(await eventually(session) { $0.turnState == .idle }.turnState == .idle)
        server.release("turn/start")
        let result = await starting
        #expect(result == .accepted)
        #expect(await session.snapshot.turnState == .idle)
        #expect(await session.interrupt() == false)
    }

    @Test func aSteerRefusedAfterTheTurnCompletesStartsOneNewTurn() async throws {
        let server = FakeCodexServer()
        let session = try await started(server)
        server.push(#"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"t1"}}}"#)
        _ = await eventually(session) { $0.turnState == .active }
        server.hold("turn/steer")
        server.refuse("turn/steer", with: "Turn has already completed")
        let message = AgentChatSubmission(binding: binding, submissionID: "s", text: "Redirect", mode: .steer)

        let steering = Task { await session.submit(message, features: .midTurnSteering) }
        for _ in 0..<400 where server.sent("turn/steer").isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(server.sent("turn/steer").count == 1)
        server.push(#"{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"t1"}}}"#)
        _ = await eventually(session) { $0.turnState == .idle }
        server.release("turn/steer")

        #expect(await steering.value == .accepted)
        #expect(await session.submit(message, features: .midTurnSteering) == .accepted)
        let turn = try #require(server.sent("turn/start").first?["params"] as? [String: Any])
        #expect(turn["clientUserMessageId"] as? String == "s")
        #expect(server.sent("turn/start").count == 1)
    }

    @Test func aRefusedSteerNeverRestartsAClosedThread() async throws {
        let server = FakeCodexServer(history: #"{"thread":{"id":"thread-1","turns":[{"id":"t1","status":"inProgress","items":[]}]}}"#)
        let session = try await started(server)
        server.hold("turn/steer")
        server.refuse("turn/steer", with: "Thread closed")
        let message = AgentChatSubmission(binding: binding, submissionID: "s", text: "Redirect", mode: .steer)
        async let steering = session.submit(message, features: .midTurnSteering)
        for _ in 0..<400 where server.sent("turn/steer").isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        server.push(#"{"method":"thread/closed","params":{"threadId":"thread-1"}}"#)
        #expect(await eventually(session) { $0.endedReason != nil }.endedReason != nil)
        server.release("turn/steer")
        let result = await steering
        #expect(result == .rejected(.ended))
        #expect(server.sent("turn/start").isEmpty)
    }

    @Test func aChatSubmissionStartsOneTurnOnTheBoundThread() async throws {
        let server = FakeCodexServer()
        let session = try await started(server)

        #expect(await session.submit(submissionID: "s1", text: "/review the diff") == .accepted)
        // A retry after a lost acknowledgment must not start a second turn.
        #expect(await session.submit(submissionID: "s1", text: "/review the diff") == .accepted)

        let turns = server.sent("turn/start")
        #expect(turns.count == 1)
        let params = try #require(turns.first?["params"] as? [String: Any])
        #expect(params["threadId"] as? String == "thread-1")
        #expect(params["clientUserMessageId"] as? String == "s1")
        let input = try #require((params["input"] as? [[String: Any]])?.first)
        #expect(input["text"] as? String == "/review the diff")
    }

    @Test func onlyOneOfTwoSimultaneousSubmissionsIsAdmitted() async throws {
        let server = FakeCodexServer()
        server.hold("turn/start")
        let session = try await started(server)

        async let first = session.submit(submissionID: "phone", text: "one")
        async let second = session.submit(submissionID: "mac", text: "two")
        while server.sent("turn/start").isEmpty { try await Task.sleep(nanoseconds: 2_000_000) }
        try await Task.sleep(nanoseconds: 20_000_000)
        server.release("turn/start")
        let results = await [first, second]

        #expect(results.filter { $0 == .accepted }.count == 1)
        #expect(results.filter { $0 == .rejected(.busy) }.count == 1)
        #expect(server.sent("turn/start").count == 1)
    }

    @Test func aSubmissionDuringATurnIsRejectedAndNothingIsSent() async throws {
        let server = FakeCodexServer()
        let session = try await started(server)
        server.push(#"{"method":"thread/status/changed","params":{"threadId":"thread-1","status":{"type":"active","activeFlags":[]}}}"#)
        _ = await eventually(session) { $0.turnState == .active }

        #expect(await session.submit(submissionID: "s2", text: "next") == .rejected(.busy))
        #expect(server.sent("turn/start").isEmpty)
    }

    @Test func aSubmissionThatMayHaveBeenDeliveredIsNeverResent() async throws {
        let server = FakeCodexServer()
        let session = try await started(server)
        server.hold("turn/start")

        async let result = session.submit(submissionID: "s3", text: "maybe")
        while server.sent("turn/start").isEmpty { try await Task.sleep(nanoseconds: 2_000_000) }
        server.disconnect()

        #expect(await result == .uncertain)
        #expect(await session.submit(submissionID: "s3", text: "maybe") == .uncertain)
        #expect(server.sent("turn/start").count == 1)
    }

    @Test("@spec AGENT-6.185: When a user switches views with a provider request pending, the application shall preserve the request for an explicit answer and remove its action from Chat once the provider resolves it.")
    func anApprovalIsAnsweredOnceAndClearedWhenTheProviderResolvesIt() async throws {
        let server = FakeCodexServer()
        let session = try await started(server)
        server.push("""
        {"id":7,"method":"item/commandExecution/requestApproval","params":{"kind":"command",
         "threadId":"thread-1","turnId":"t","itemId":"exec-1","startedAtMs":1,"command":"touch f"}}
        """)
        let pending = await eventually(session) { !$0.requests.isEmpty }
        #expect(pending.requests.map(\.id) == ["7"])

        #expect(await session.answer(requestID: "7", decision: .accept))
        #expect(await session.answer(requestID: "7", decision: .decline) == false)

        let replies = server.sent.filter { $0["method"] == nil && ($0["id"] as? Int) == 7 }
        #expect(replies.count == 1)
        #expect((replies.first?["result"] as? [String: Any])?["decision"] as? String == "accept")

        server.push(#"{"method":"serverRequest/resolved","params":{"threadId":"thread-1","requestId":7}}"#)
        let cleared = await eventually(session) { $0.requests.isEmpty }
        #expect(cleared.requests.isEmpty)
    }

    @Test("@spec AGENT-6.379: When Codex asks for approval, Chat shall name the step that cannot run until it is answered, unless Codex asks about input to a running command or a command inside a running script.")
    func anApprovalNamesTheStepThatWaits() async throws {
        let server = FakeCodexServer()
        let session = try await started(server)
        func ask(_ id: Int, _ command: String, _ extra: String = "") {
            server.push(#"{"id":\#(id),"method":"item/commandExecution/requestApproval","params":{"threadId":"thread-1","turnId":"t","itemId":"exec-1","startedAtMs":1,"command":"\#(command)"\#(extra)}}"#)
        }
        server.push(#"{"method":"item/started","params":{"threadId":"thread-1","turnId":"t","item":{"type":"commandExecution","id":"exec-1","command":"make","status":"inProgress"}}}"#)
        ask(1, "make", #","kind":"command""#)
        ask(2, "make", #","approvalId":"retry""#)
        ask(3, "rm f", #","approvalId":"inner""#)
        ask(4, "make", #","kind":"writeStdin","approvalId":"input""#)
        server.push(#"{"id":5,"method":"item/fileChange/requestApproval","params":{"threadId":"thread-1","turnId":"t","itemId":"p1","startedAtMs":1}}"#)
        let requests = await eventually(session) { $0.requests.count == 5 }.requests
        #expect(requests.map(\.itemID) == ["exec-1", "exec-1", nil, nil, "p1"])
    }

    @Test func aRequestAnsweredInTheTerminalCannotBeAnsweredFromChat() async throws {
        let server = FakeCodexServer()
        let session = try await started(server)
        server.push("""
        {"id":8,"method":"item/fileChange/requestApproval","params":{"threadId":"thread-1","turnId":"t",
         "itemId":"p1","startedAtMs":1}}
        """)
        _ = await eventually(session) { !$0.requests.isEmpty }
        server.push(#"{"method":"serverRequest/resolved","params":{"threadId":"thread-1","requestId":8}}"#)
        _ = await eventually(session) { $0.requests.isEmpty }

        #expect(await session.answer(requestID: "8", decision: .accept) == false)
        #expect(server.sent.filter { $0["method"] == nil }.isEmpty)
    }

    @Test func aChangedSkillListReplacesTheCommands() async throws {
        let server = FakeCodexServer()
        server.reply(to: "skills/list", with: """
        {"data":[{"cwd":"/repo","skills":[{"name":"old","description":"Old","enabled":true}]}]}
        """)
        let session = try await started(server)
        _ = await eventually(session) { $0.commands.map(\.name) == ["old"] }

        server.reply(to: "skills/list", with: #"{"data":[{"cwd":"/repo","skills":[]}]}"#)
        server.push(#"{"method":"skills/changed","params":{}}"#)
        let updated = await eventually(session) { $0.commands.isEmpty }
        #expect(updated.commands.isEmpty)
    }

    @Test func afterTheAgentExitsNothingCanBeSent() async throws {
        let server = FakeCodexServer(serverIsRunning: false)
        let session = try await started(server)
        server.disconnect()
        let ended = await eventually(session) { $0.endedReason != nil }
        #expect(ended.endedReason != nil)

        #expect(await session.submit(submissionID: "late", text: "hello") == .rejected(.ended))
        #expect(server.sent("turn/start").isEmpty)
    }
}
