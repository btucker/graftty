import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

/// Stands in for an `agy` language server: answers unary calls from a table,
/// records them, and lets a test push stream messages.
final class FakeAntigravityRPC: AntigravityRPC, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [String: Data] = [:]
    private var calls: [(method: String, body: [String: Any])] = []
    private var held: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var holding: Set<String> = []
    private var failing: [String: Error] = [:]
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var streamBodies: [[String: Any]] = []

    init(history: Data) {
        replies["GetCascadeTrajectorySteps"] = history
    }

    func reply(to method: String, with json: String) { lock.withLock { replies[method] = Data(json.utf8) } }
    func fail(_ method: String, with error: Error?) { lock.withLock { failing[method] = error } }
    func hold(_ method: String) { lock.withLock { _ = holding.insert(method) } }

    func release(_ method: String) {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holding.remove(method)
            return held.removeValue(forKey: method) ?? []
        }
        waiting.forEach { $0.resume() }
    }

    func calls(_ method: String) -> [[String: Any]] {
        lock.withLock { calls.filter { $0.method == method }.map(\.body) }
    }

    var streamRequests: [[String: Any]] { lock.withLock { streamBodies } }

    func push(_ message: Data) { lock.withLock { continuation }?.yield(message) }
    func endStream() { lock.withLock { continuation }?.finish() }

    func call(_ method: String, _ body: Data) async throws -> Data {
        let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        await withCheckedContinuation { continuation in
            let didHold = lock.withLock {
                calls.append((method, object))
                guard holding.contains(method) else { return false }
                held[method, default: []].append(continuation)
                return true
            }
            if !didHold { continuation.resume() }
        }
        if let error = lock.withLock({ failing[method] }) { throw error }
        return lock.withLock { replies[method] } ?? Data("{}".utf8)
    }

    func stream(_ method: String, _ body: Data) -> AsyncThrowingStream<Data, Error> {
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        lock.withLock {
            self.continuation = continuation
            streamBodies.append((try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:])
        }
        return stream
    }
}

@Suite("AntigravityChatSession")
struct AntigravityChatSessionTests {
    private let binding = AgentChatBinding(
        agentID: "agy-1", assignmentID: "A", conversationID: "e55b1718-a07b-4dd5-8792-4f1f6e8f30ce"
    )

    /// The first `count` steps of the recorded history.
    private func history(first count: Int) throws -> Data {
        let full = try AntigravityFixtures.object("steps-history.json")
        let steps = Array((full["steps"] as? [[String: Any]] ?? []).prefix(count))
        return try JSONSerialization.data(withJSONObject: ["steps": steps])
    }

    private func started(_ rpc: FakeAntigravityRPC) async throws -> AntigravityChatSession {
        let session = AntigravityChatSession(binding: binding, conversationID: binding.conversationID, rpc: rpc)
        try await session.start()
        return session
    }

    private func eventually(
        _ session: AntigravityChatSession, _ condition: @Sendable (AgentChatSnapshot) -> Bool
    ) async -> AgentChatSnapshot {
        for _ in 0..<400 {
            let snapshot = await session.snapshot
            if condition(snapshot) { return snapshot }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return await session.snapshot
    }

    private func push(_ rpc: FakeAntigravityRPC, _ name: String, lines: Range<Int>? = nil) throws {
        let messages = try AntigravityFixtures.stream(name)
        for message in messages[lines ?? messages.indices] { rpc.push(message) }
    }

    @Test("@spec AGENT-6.212: When a viewer opens Chat on an Antigravity tab, the application shall load the conversation history and follow its live updates, keeping updates that arrive while the history loads.")
    func loadsHistoryAndFollowsTheStream() async throws {
        let rpc = FakeAntigravityRPC(history: try history(first: 2))
        rpc.hold("GetCascadeTrajectorySteps")
        let session = AntigravityChatSession(binding: binding, conversationID: binding.conversationID, rpc: rpc)
        let starting = Task { try await session.start() }
        while rpc.calls("GetCascadeTrajectorySteps").isEmpty { await Task.yield() }
        // The user's next prompt arrives on the stream before history does.
        try push(rpc, "stream-turn.jsonl", lines: 0..<3)
        rpc.release("GetCascadeTrajectorySteps")
        try await starting.value

        let request = try #require(rpc.streamRequests.first)
        #expect(request["conversationId"] as? String == binding.conversationID)
        #expect((request["subscriberId"] as? String)?.hasPrefix("graftty-chat-") == true)
        #expect(rpc.calls("GetCascadeTrajectorySteps").first?["cascadeId"] as? String == binding.conversationID)

        try push(rpc, "stream-turn.jsonl", lines: 3..<21)
        let snapshot = await eventually(session) { $0.items.count == 4 && $0.turnState == .idle }
        #expect(snapshot.items.map(\.kind) == [.user, .agent, .user, .agent])
        #expect(snapshot.items[1].text == "PINEAPPLE")
        #expect(snapshot.items[2].text == "Write a two-sentence description of a lighthouse.")
        #expect(snapshot.items[3].text.hasPrefix("A lighthouse is a tall coastal tower"))
        #expect(snapshot.items[3].isComplete)
        #expect(snapshot.turnState == .idle)
    }

    @Test("@spec AGENT-6.213: When Chat sends a message to an idle Antigravity agent, the application shall send it once with the submission ID as its client message ID and reject a second legacy submission without a mode while the turn runs.")
    func submitSendsOnceAndRejectsWhileBusy() async throws {
        let rpc = FakeAntigravityRPC(history: try history(first: 2))
        let session = try await started(rpc)
        let submission = AgentChatSubmission(
            binding: binding, submissionID: "fixture-submission-1",
            text: "Write a two-sentence description of a lighthouse."
        )
        #expect(await session.submit(submission, features: []) == .accepted)
        #expect(await session.submit(submission, features: []) == .accepted)
        let sent = rpc.calls("SendUserCascadeMessage")
        #expect(sent.count == 1)
        #expect(sent.first?["cascadeId"] as? String == binding.conversationID)
        #expect(sent.first?["clientMessageId"] as? String == "fixture-submission-1")
        #expect((sent.first?["items"] as? [[String: Any]])?.first?["text"] as? String == submission.text)

        let second = AgentChatSubmission(binding: binding, submissionID: "next", text: "and again")
        #expect(await session.submit(second, features: []) == .rejected(.busy))

        // The echoed prompt carries the submission ID.
        try push(rpc, "stream-turn.jsonl")
        let snapshot = await eventually(session) { $0.items.contains { $0.kind == .user && $0.submissionID != nil } }
        #expect(snapshot.items.first { $0.submissionID != nil }?.submissionID == "fixture-submission-1")
    }

    @Test("@spec AGENT-6.285: When a viewer sends a mid-turn steer to an active Antigravity Chat tab, the application shall call SendUserCascadeMessage, falling back to the host queue if refused while busy, and call CancelCascadeInvocation on Stop.")
    func steersWhileRunningAndQueuesAnHTTPRefusal() async throws {
        let rpc = FakeAntigravityRPC(history: try history(first: 2))
        let session = try await started(rpc)
        let first = AgentChatSubmission(binding: binding, submissionID: "initial", text: "Start")
        #expect(await session.submit(first, features: []) == .accepted)
        let steer = AgentChatSubmission(binding: binding, submissionID: "steer", text: "Redirect", mode: .steer)
        #expect(await session.submit(steer, features: .midTurnSteering) == .accepted)
        #expect(rpc.calls("SendUserCascadeMessage").last?["clientMessageId"] as? String == "steer")
        rpc.fail("SendUserCascadeMessage", with: AntigravityAgentClientError.http(status: 409, body: "busy"))
        let fallback = AgentChatSubmission(binding: binding, submissionID: "fallback", text: "Try this", mode: .steer)
        #expect(await session.submit(fallback, features: .midTurnSteering) == .accepted)
        #expect(await session.snapshot.queuedMessages?.map(\.id) == ["fallback"])
        #expect(await session.interrupt())
        #expect(rpc.calls("CancelCascadeInvocation").first?["cascadeId"] as? String == binding.conversationID)

        rpc.fail("SendUserCascadeMessage", with: nil)
        try push(rpc, "stream-turn.jsonl", lines: 20..<21)
        let drained = await eventually(session) { $0.queuedMessages?.isEmpty == true }
        #expect(drained.queuedMessages == [])
        let delivered = rpc.calls("SendUserCascadeMessage").compactMap { $0["clientMessageId"] as? String }
        #expect(delivered == ["initial", "steer", "fallback", "fallback"])
    }

    @Test func aPermanentMidTurnRefusalLeavesTheQueueEmpty() async throws {
        let rpc = FakeAntigravityRPC(history: try history(first: 2))
        let session = try await started(rpc)
        try push(rpc, "stream-turn.jsonl", lines: 1..<2)
        #expect(await eventually(session) { $0.turnState == .active }.turnState == .active)
        rpc.fail("SendUserCascadeMessage", with: AntigravityAgentClientError.http(status: 404, body: "not_found"))
        let message = AgentChatSubmission(binding: binding, submissionID: "missing", text: "Continue", mode: .steer)
        #expect(await session.submit(message, features: .midTurnSteering) == .rejected(.unavailable))
        #expect(await session.snapshot.queuedMessages?.isEmpty != false)
    }

    @Test func aStepWithoutStatusCannotDrainTheQueueDuringANewTurn() async throws {
        let rpc = FakeAntigravityRPC(history: try history(first: 0))
        let session = try await started(rpc)
        let messages = try AntigravityFixtures.stream("stream-turn.jsonl")
        rpc.push(messages[0])
        #expect(await eventually(session) { !$0.items.isEmpty }.turnState == .idle)
        let first = AgentChatSubmission(binding: binding, submissionID: "first", text: "Start")
        let followUp = AgentChatSubmission(binding: binding, submissionID: "next", text: "Later", mode: .queue)
        #expect(await session.submit(first, features: []) == .accepted)
        #expect(await session.submit(followUp, features: .midTurnSteering) == .accepted)

        let envelope = try #require(JSONSerialization.jsonObject(with: messages[2]) as? [String: Any])
        var update = try #require(envelope["update"] as? [String: Any])
        update.removeValue(forKey: "status")
        rpc.push(try JSONSerialization.data(withJSONObject: ["update": update]))
        let snapshot = await eventually(session) { $0.items.contains { $0.submissionID == "fixture-submission-1" } }
        #expect(snapshot.items.contains { $0.submissionID == "fixture-submission-1" })
        #expect(snapshot.turnState == .active)
        #expect(snapshot.queuedMessages?.map(\.id) == ["next"])
        #expect(rpc.calls("SendUserCascadeMessage").count == 1)
    }

    @Test func initialIdleHistoryDuringAdmissionDoesNotCompleteTheNewTurn() async throws {
        let rpc = FakeAntigravityRPC(history: try history(first: 0))
        let session = try await started(rpc)
        rpc.hold("SendUserCascadeMessage")
        let first = AgentChatSubmission(binding: binding, submissionID: "first", text: "Start")
        let sending = Task { await session.submit(first, features: []) }
        while rpc.calls("SendUserCascadeMessage").isEmpty { await Task.yield() }
        let next = AgentChatSubmission(binding: binding, submissionID: "next", text: "Later", mode: .queue)
        #expect(await session.submit(next, features: .midTurnSteering) == .accepted)
        try push(rpc, "stream-turn.jsonl", lines: 0..<1)
        #expect(await eventually(session) { !$0.items.isEmpty }.turnState == .idle)
        rpc.release("SendUserCascadeMessage")
        #expect(await sending.value == .accepted)
        let snapshot = await session.snapshot
        #expect(snapshot.turnState == .active)
        #expect(snapshot.queuedMessages?.map(\.id) == ["next"])
    }

    @Test("@spec AGENT-6.256: When a viewer answers Antigravity questions in Chat, the application shall send the selected option IDs and write-ins to the waiting step in question order.")
    func answersQuestionsInOrder() async throws {
        let rpc = FakeAntigravityRPC(history: try history(first: 0))
        let session = try await started(rpc)
        rpc.push(Data("""
        {"update":{"trajectoryId":"story","status":"CASCADE_RUN_STATUS_RUNNING","mainTrajectoryUpdate":{
          "stepsUpdate":{"indices":[3],"steps":[{"type":"CORTEX_STEP_TYPE_ASK_QUESTION",
            "status":"CORTEX_STEP_STATUS_WAITING","requestedInteraction":{"askQuestion":{"questions":[
              {"question":"Where?","isMultiSelect":true,"options":[{"id":"a","text":"Mac"},{"id":"b","text":"Phone"}]},
              {"question":"Other notes?"}
            ]}}}]}}}}
        """.utf8))
        let snapshot = await eventually(session) { !$0.requests.isEmpty }
        let request = try #require(snapshot.requests.first)
        let questions = try #require(request.questions)
        #expect(request.id == "story:3")
        try #require(questions.count == 2)
        #expect(questions.map(\.text) == ["Where?", "Other notes?"])
        #expect(questions.first?.multiSelect == true)
        #expect(questions.first?.options.map(\.label) == ["Mac", "Phone"])
        #expect(await session.answer(requestID: request.id, decision: .accept) == false)
        let decision = AgentChatDecision.answers([questions[0].id: ["Phone", "Mac"], questions[1].id: ["Ship it"]])
        #expect(await session.answer(requestID: request.id, decision: decision))
        #expect(await session.answer(requestID: request.id, decision: decision) == false)
        let calls = rpc.calls("HandleCascadeUserInteraction")
        #expect(calls.count == 1)
        let interaction = try #require(calls.first?["interaction"] as? [String: Any])
        #expect(interaction["trajectoryId"] as? String == "story")
        #expect(interaction["stepIndex"] as? Int == 3)
        #expect(interaction["permission"] == nil)
        let ask = try #require(interaction["askQuestion"] as? [String: Any])
        let responses = try #require(ask["responses"] as? [[String: Any]])
        #expect(responses.compactMap { $0["question"] as? String } == ["Where?", "Other notes?"])
        #expect(responses.first?["selectedOptionIds"] as? [String] == ["b", "a"])
        #expect(responses.last?["writeInResponse"] as? String == "Ship it")
        #expect(await session.snapshot.requests.isEmpty)
    }

    @Test func trajectoryChangeRetiresPendingQuestions() async throws {
        let rpc = FakeAntigravityRPC(history: try history(first: 0))
        let session = try await started(rpc)
        func ask(_ trajectory: String) -> Data {
            Data("""
            {"update":{"trajectoryId":"\(trajectory)","mainTrajectoryUpdate":{"stepsUpdate":{
              "indices":[0],"steps":[{"status":"CORTEX_STEP_STATUS_WAITING",
              "requestedInteraction":{"askQuestion":{"questions":[{"question":"When?"}]}}}]}}}}
            """.utf8)
        }
        rpc.push(ask("one"))
        let first = await eventually(session) { !$0.requests.isEmpty }
        let old = try #require(first.requests.first)
        let draft = AgentChatSubmission(binding: binding, submissionID: "draft", text: "Wait")
        #expect(await session.submit(draft, features: []) == .rejected(.busy))
        rpc.push(ask("two"))
        let next = await eventually(session) { $0.requests.last?.id == "two:0" }
        #expect(next.requests.map(\.id) == ["two:0"])
        #expect(await session.answer(requestID: old.id, decision: .answers(["0": ["Now"]])) == false)
        #expect(rpc.calls("HandleCascadeUserInteraction").isEmpty)
    }

    @Test func aRefusedSendIsRejectedAndALostReplyIsUncertain() async throws {
        let rpc = FakeAntigravityRPC(history: try history(first: 2))
        let session = try await started(rpc)
        rpc.fail("SendUserCascadeMessage", with: AntigravityAgentClientError.http(status: 400, body: "bad"))
        #expect(await session.submit(AgentChatSubmission(binding: binding, submissionID: "a", text: "x"), features: [])
            == .rejected(.unavailable))
        rpc.fail("SendUserCascadeMessage", with: URLError(.networkConnectionLost))
        #expect(await session.submit(AgentChatSubmission(binding: binding, submissionID: "b", text: "x"), features: [])
            == .uncertain)
    }

    @Test func anUnreadableReplyToASendIsUncertain() async throws {
        let rpc = FakeAntigravityRPC(history: try history(first: 2))
        let session = try await started(rpc)
        // The server accepted the call; only its reply could not be read.
        rpc.reply(to: "SendUserCascadeMessage", with: "[]")
        #expect(await session.submit(AgentChatSubmission(binding: binding, submissionID: "a", text: "x"), features: [])
            == .uncertain)
    }

    @Test("@spec AGENT-6.214: When a viewer answers an Antigravity permission request from Chat, the application shall answer the waiting step once; a request that is already settled shall not be answered.")
    func answeringAPermissionAnswersTheWaitingStepOnce() async throws {
        let rpc = FakeAntigravityRPC(history: try history(first: 2))
        let session = try await started(rpc)
        try push(rpc, "stream-permission.jsonl", lines: 0..<22)
        let waiting = await eventually(session) { !$0.requests.isEmpty }
        let request = try #require(waiting.requests.first)
        #expect(waiting.turnState == .waitingOnRequest)
        #expect(request.canAnswerInChat)

        #expect(await session.answer(requestID: request.id, decision: .accept))
        #expect(await session.answer(requestID: request.id, decision: .accept) == false)
        let answers = rpc.calls("HandleCascadeUserInteraction")
        #expect(answers.count == 1)
        let interaction = try #require(answers.first?["interaction"] as? [String: Any])
        #expect(interaction["stepIndex"] as? Int == 12)
        #expect((interaction["permission"] as? [String: Any])?["allow"] as? Bool == true)

        try push(rpc, "stream-permission.jsonl", lines: 22..<57)
        let done = await eventually(session) { $0.turnState == .idle && $0.requests.isEmpty }
        #expect(done.requests.isEmpty)
        #expect(await session.answer(requestID: "unknown", decision: .accept) == false)
    }

    @Test("@spec AGENT-6.215: When the Antigravity update stream ends, the application shall end the Chat conversation with The agent exited.")
    func theStreamEndingEndsTheConversation() async throws {
        let rpc = FakeAntigravityRPC(history: try history(first: 2))
        let session = try await started(rpc)
        let (_, updates) = await session.subscribe(features: [])
        rpc.endStream()
        var reason: String?
        for await update in updates {
            if case .ended(let ended) = update.event { reason = ended }
        }
        #expect(reason == "The agent exited.")
        #expect(await session.submit(AgentChatSubmission(binding: binding, submissionID: "z", text: "x"), features: [])
            == .rejected(.ended))
    }

    @Test func aFailedHistoryLoadFailsTheStart() async throws {
        let rpc = FakeAntigravityRPC(history: Data())
        rpc.fail("GetCascadeTrajectorySteps", with: AntigravityAgentClientError.http(status: 404, body: "not_found"))
        let session = AntigravityChatSession(binding: binding, conversationID: binding.conversationID, rpc: rpc)
        await #expect(throws: AntigravityAgentClientError.self) { try await session.start() }
    }

    @Test("@spec AGENT-6.240: While an Antigravity response streams monotonically growing text, AntigravityChatSession shall emit incremental textDelta updates rather than resending the full accumulated item on every chunk.")
    func streamingResponseEmitsTextDeltas() async throws {
        let rpc = FakeAntigravityRPC(history: Data(#"{"steps":[]}"#.utf8))
        let session = try await started(rpc)
        let (_, updates) = await session.subscribe(features: [])

        func stepJSON(_ text: String, status: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "update": [
                    "trajectoryId": binding.conversationID,
                    "mainTrajectoryUpdate": [
                        "stepsUpdate": [
                            "indices": [0],
                            "steps": [[
                                "type": "CORTEX_STEP_TYPE_PLANNER_RESPONSE",
                                "status": status,
                                "plannerResponse": ["response": text]
                            ]]
                        ]
                    ]
                ]
            ])
        }

        rpc.push(try stepJSON("Hello", status: "CORTEX_STEP_STATUS_RUNNING"))
        rpc.push(try stepJSON("Hello, world", status: "CORTEX_STEP_STATUS_RUNNING"))
        rpc.push(try stepJSON("Hello, world!", status: "CORTEX_STEP_STATUS_RUNNING"))
        rpc.push(try stepJSON("Hello, world!", status: "CORTEX_STEP_STATUS_DONE"))
        rpc.endStream()

        var events: [AgentChatEvent] = []
        for await update in updates { events.append(update.event) }

        let deltas = events.compactMap { event -> String? in
            if case .textDelta(_, _, _, let delta) = event { return delta }
            return nil
        }
        #expect(deltas == [", world", "!"])
        let finalSnapshot = await session.snapshot
        #expect(finalSnapshot.items.first?.text == "Hello, world!")
        #expect(finalSnapshot.items.first?.isComplete == true)
    }
}
