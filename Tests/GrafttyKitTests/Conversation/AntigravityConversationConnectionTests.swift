import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import GrafttyProtocol
import Testing
@testable import GrafttyKit

/// An Antigravity with one conversation. It keeps its steps and its queue as Antigravity 1.6.7 does.
private final class ScriptedAntigravity: AntigravityRPC, @unchecked Sendable {
    typealias JSON = [String: Any]

    static let conversation = "00000000-0000-4000-8000-000000000001"

    private let lock = NSRecursiveLock()
    private var isRunning = true
    private var streams: [AsyncThrowingStream<Data, Error>.Continuation] = []
    private var calls: [(method: String, body: JSON)] = []
    private var steps: [JSON] = []
    private var pending: [JSON] = []
    private var status = "IDLE"
    private var isFullyIdle = false
    private var turn = 0
    private var entries = 0
    private var created = 0
    private var trajectory: String
    private var late: [String: [CheckedContinuation<Void, Never>]] = [:]
    private var errors: [String: any Error] = [:]
    private var lost: Set<String> = []
    private var beforeCall: [String: () -> Void] = [:]
    private var details: [Int: JSON] = [:]
    private var hidesStart = false
    private var subagents: [String: any AntigravityRPC] = [:]

    init(trajectory: String = "t") { self.trajectory = trajectory }

    // MARK: What a test sets and reads

    func sent(_ method: String) -> [JSON] { lock.withLock { calls.filter { $0.method == method }.map(\.body) } }
    var order: [String] { lock.withLock { calls.map(\.method) } }
    var queued: [String] { lock.withLock { pending.compactMap { $0["clientMessageId"] as? String } } }
    /// The ID of each message that the agent read, in order.
    var read: [String] { lock.withLock { steps.compactMap { ($0["userInput"] as? JSON)?["clientMessageId"] as? String } } }

    func fail(_ method: String, _ error: (any Error)?) { lock.withLock { errors[method] = error } }
    /// Antigravity does these, and its reply is lost.
    func loseReply(to method: String) { lock.withLock { _ = lost.insert(method) } }
    func before(_ method: String, _ work: @escaping () -> Void) { lock.withLock { beforeCall[method] = work } }
    /// Antigravity does these only after `release`.
    func hold(_ method: String) { lock.withLock { late[method] = [] } }
    func release(_ method: String) { lock.withLock { late.removeValue(forKey: method) }?.forEach { $0.resume() } }
    /// Antigravity does these at once, and replies only after `releaseReply`.
    func holdReply(to method: String) { hold(Self.reply(to: method)) }
    func releaseReply(to method: String) { release(Self.reply(to: method)) }
    private static func reply(to method: String) -> String { "the reply to " + method }
    func give(_ step: JSON, asDetailOf index: Int) { lock.withLock { details[index] = step } }
    /// A long conversation: the first message has only its end.
    func hideStart() { lock.withLock { hidesStart = true } }
    func message(withSteps count: Int) -> Data {
        Self.data(["update": ["trajectoryId": trajectory, "mainTrajectoryUpdate": ["stepsUpdate": ["indices": [Int](), "steps": [JSON](), "totalLength": count] as JSON]] as JSON])
    }

    func quit() {
        lock.withLock { isRunning = false }
        disconnect()
    }

    /// A real one closes its streams first, and answers for a moment longer.
    func quitSlowly() {
        before("GetCascadeModelConfigData") { self.lock.withLock { self.isRunning = false } }
        disconnect()
    }

    func comeBack() { lock.withLock { isRunning = true } }

    func disconnect() {
        lock.withLock {
            streams.forEach { $0.finish() }
            streams = []
        }
    }

    /// Nothing runs any more, in the background either.
    func becomeIdle() {
        lock.withLock {
            (status, isFullyIdle) = ("IDLE", true)
            push(steps: [])
        }
    }

    func rewind(to count: Int) {
        lock.withLock {
            steps.removeSubrange(count...)
            push(steps: [])
        }
    }

    func serve(_ id: String, _ subagent: any AntigravityRPC) { lock.withLock { subagents[id] = subagent } }

    /// A subagent has a conversation of its own on the same server.
    func startSubagent(_ id: String, _ role: String, _ subagent: any AntigravityRPC) {
        serve(id, subagent)
        add("INVOKE_SUBAGENT", ["invokeSubagent": ["subagents": [["role": role]], "results": [["conversationId": id]]]])
    }

    private func subagent(for body: JSON) -> (any AntigravityRPC)? {
        ((body["cascadeId"] ?? body["conversationId"]) as? String).flatMap { id in lock.withLock { subagents[id] } }
    }

    func begin(_ id: String, _ text: String = "Hello") { lock.withLock { start(["clientMessageId": id, "items": [["text": text]]]) } }

    func add(_ type: String, _ fields: JSON, status: String = "DONE") {
        lock.withLock { append(type, fields, status: status) }
    }

    func says(_ text: String) { add("PLANNER_RESPONSE", ["plannerResponse": ["response": text]]) }

    func change(_ index: Int, _ fields: JSON, status: String) {
        lock.withLock {
            steps[index].merge(fields) { $1 }
            steps[index]["status"] = "CORTEX_STEP_STATUS_" + status
            push(steps: [index])
        }
    }

    /// The end of a background command starts a turn that no message asked for.
    func continueAlone() {
        lock.withLock {
            turn += 1
            status = "RUNNING"
            append("SYSTEM_MESSAGE", ["systemMessage": ["message": "A command ended"]])
        }
    }

    /// What joined this turn is read now.
    func readJoined() {
        lock.withLock {
            let joined = pending.filter { !Self.waits($0) }
            pending.removeAll { !Self.waits($0) }
            pushQueue()
            joined.forEach { append("USER_INPUT", ["userInput": $0]) }
        }
    }

    /// The turn ends by itself, so the agent reads what waits.
    func finishTurn() {
        lock.withLock {
            status = "IDLE"
            push(steps: [])
            guard !pending.isEmpty else { return }
            let next = pending.removeFirst()
            pushQueue()
            start(next)
        }
    }

    func typeInTerminal(_ id: String, _ text: String) { lock.withLock { enqueue(["clientMessageId": id, "items": [["text": text]]], waits: true) } }
    func dropFromQueue(_ id: String) {
        lock.withLock {
            pending.removeAll { $0["clientMessageId"] as? String == id }
            pushQueue()
        }
    }
    func repeatQueue(_ work: () -> Void) {
        lock.withLock {
            let before = queueUpdate()
            work()
            push(before)
        }
    }

    func openAnotherConversation() {
        lock.withLock {
            (trajectory, steps) = ("other", [])
            append("USER_INPUT", ["userInput": ["clientMessageId": "other", "items": [["text": "Hi"]]]])
        }
    }

    // MARK: Antigravity

    func stream(_ method: String, _ body: Data) -> AsyncThrowingStream<Data, Error> {
        if let subagent = subagent(for: Self.object(body)) { return subagent.stream(method, body) }
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        lock.withLock {
            calls.append((method, Self.object(body)))
            guard isRunning else { return continuation.finish(throwing: URLError(.cannotConnectToHost)) }
            if let error = errors[method] { return continuation.finish(throwing: error) }
            streams.append(continuation)
            let shown = hidesStart ? Array(steps.indices.dropFirst(1)) : Array(steps.indices)
            var first = stepsUpdate(shown)
            first.merge(queueUpdate()) { $1 }
            continuation.yield(Self.data(["update": first]))
        }
        return stream
    }

    func call(_ method: String, _ body: Data) async throws -> Data {
        if let subagent = subagent(for: Self.object(body)) { return try await subagent.call(method, body) }
        lock.withLock { calls.append((method, Self.object(body))) }
        await waitForRelease(of: method)
        let reply = Result {
            try lock.withLock {
                guard isRunning else { throw URLError(.cannotConnectToHost) }
                beforeCall.removeValue(forKey: method)?()
                if let error = errors[method] { throw error }
                let reply = try carryOut(method, Self.object(body))
                if lost.contains(method) { throw URLError(.networkConnectionLost) }
                return Self.data(reply)
            }
        }
        await waitForRelease(of: Self.reply(to: method))
        return try reply.get()
    }

    private func waitForRelease(of name: String) async {
        await withCheckedContinuation { continuation in
            let isLate = lock.withLock {
                guard late[name] != nil else { return false }
                late[name]?.append(continuation)
                return true
            }
            if !isLate { continuation.resume() }
        }
    }

    static func refusal(_ code: String, _ message: String, status: Int = 400) -> AntigravityAgentClientError {
        .http(status: status, body: #"{"code":"\#(code)","message":"\#(message)"}"#)
    }

    private func carryOut(_ method: String, _ body: JSON) throws -> JSON {
        switch method {
        case "SendUserCascadeMessage":
            let waits = Self.waits(body)
            if status == "IDLE" { start(body) } else { enqueue(body, waits: waits) }
            return [:]
        case "DeleteAgentMessage":
            guard let index = pending.firstIndex(where: { $0["entry"] as? String == body["messageId"] as? String }) else {
                throw Self.refusal("failed_precondition", "message has already been delivered")
            }
            pending.remove(at: index)
            pushQueue()
            return [:]
        case "CancelCascadeInvocation":
            status = "IDLE"
            push(steps: [], ended: "USER_CANCELED")
            return [:]
        case "GetCascadeTrajectorySteps":
            let from = body["stepOffset"] as? Int ?? 0
            return ["steps": steps.indices.dropFirst(from).map { details[$0] ?? steps[$0] }]
        case "GetCascadeModelConfigData": return ["clientModelConfigs": [["label": "Neon", "modelOrAlias": ["model": "NEON"]]]]
        default: return [:]
        }
    }

    private static func waits(_ message: JSON) -> Bool { (message["deliveryStrategy"] as? String)?.hasSuffix("WHEN_IDLE") == true }

    private func start(_ message: JSON) {
        turn += 1
        status = "RUNNING"
        append("USER_INPUT", ["userInput": message])
    }

    private func append(_ type: String, _ fields: JSON, status: String = "DONE") {
        isFullyIdle = false
        created += 1
        let about: JSON = ["executionId": "run-\(turn)", "createdAt": Date(timeIntervalSince1970: 1_798_794_000 + Double(created)).ISO8601Format()]
        var step: JSON = ["type": "CORTEX_STEP_TYPE_" + type, "status": "CORTEX_STEP_STATUS_" + status].merging(fields) { $1 }
        step["metadata"] = about.merging(fields["metadata"] as? JSON ?? [:]) { $1 }
        steps.append(step)
        push(steps: [steps.count - 1])
    }

    private func enqueue(_ message: JSON, waits: Bool) {
        entries += 1
        pending.append(message.merging(["entry": "entry-\(entries)", "deliveryStrategy": waits ? "MESSAGE_DELIVERY_STRATEGY_WHEN_IDLE" : ""]) { $1 })
        pushQueue()
    }

    private func stepsUpdate(_ indices: [Int]) -> JSON {
        let update: JSON = ["trajectoryId": trajectory, "status": "CASCADE_RUN_STATUS_" + status, "mainTrajectoryUpdate": [
            "stepsUpdate": ["indices": indices, "steps": indices.map { steps[$0] }, "totalLength": steps.count] as JSON,
        ]]
        return isFullyIdle ? update.merging(["fullyIdle": true]) { $1 } : update
    }

    private func queueUpdate() -> JSON {
        ["pendingAgentMessagesUpdate": ["indices": Array(pending.indices), "pendingAgentMessages": pending.map(Self.entry), "totalLength": pending.count] as JSON]
    }

    private func push(steps: [Int], ended: String? = nil) {
        var update = stepsUpdate(steps)
        if let ended { update["executorMetadata"] = ["executionId": "run-\(turn)", "terminationReason": "EXECUTOR_TERMINATION_REASON_" + ended] }
        push(update)
    }

    private func pushQueue() { push(queueUpdate()) }
    private func push(_ update: JSON) { streams.forEach { $0.yield(Self.data(["update": update])) } }

    /// The words of a waiting message are in an encoded step.
    private static func entry(_ message: JSON) -> JSON {
        func field(_ number: Int, _ value: Data) -> Data { varint(number << 3 | 2) + varint(value.count) + value }
        func varint(_ value: Int) -> Data { value < 0x80 ? Data([UInt8(value)]) : Data([UInt8(value & 0x7f | 0x80)]) + varint(value >> 7) }
        let items = (message["items"] as? [JSON] ?? []).map { field(3, field(1, Data(($0["text"] as? String ?? "").utf8))) }
        let media = (message["media"] as? [JSON] ?? []).map { _ in field(9, field(5, Data("/agent/image.png".utf8))) }
        let input = (items + media).reduce(Data(), +) + field(19, Data((message["clientMessageId"] as? String ?? "").utf8))
        return ["id": message["entry"] ?? "", "sender": "user", "deliveryStrategy": message["deliveryStrategy"] ?? "",
                "stepPayload": (Data([8, 14]) + field(19, input)).base64EncodedString()]
    }

    private static func object(_ data: Data) -> JSON { (try? JSONSerialization.jsonObject(with: data)) as? JSON ?? [:] }
    private static func data(_ object: JSON) -> Data { (try? JSONSerialization.data(withJSONObject: object)) ?? Data() }
}

/// Plays what a real Antigravity sent.
private final class RecordedAntigravity: AntigravityRPC, Sendable {
    private let lines: [Data]
    private let rest: AsyncThrowingStream<Data, Error>.Continuation
    private let stream: AsyncThrowingStream<Data, Error>

    init(_ name: String) throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Samples/agy-1.6.7/\(name).jsonl")
        lines = try Data(contentsOf: url).split(separator: UInt8(ascii: "\n")).map { Data($0) }
        (stream, rest) = AsyncThrowingStream.makeStream()
        rest.yield(lines[0])
    }

    func playRest() { lines.dropFirst().forEach { rest.yield($0) } }
    func stream(_ method: String, _ body: Data) -> AsyncThrowingStream<Data, Error> { stream }
    func call(_ method: String, _ body: Data) async throws -> Data { Data("{}".utf8) }
}

/// One Graftty that looks at the conversation.
private final class Watcher: @unchecked Sendable {
    let connection: AntigravityConversationConnection
    private let lock = NSLock()
    private var events: [ConversationEvent] = []
    private var isOver = false

    init(_ connection: AntigravityConversationConnection) async throws {
        self.connection = connection
        let stream = try await connection.start()
        Task { [weak self] in
            for await event in stream { self?.add(event) }
            self?.finish()
        }
    }

    private func add(_ event: ConversationEvent) { lock.withLock { events.append(event) } }
    private func finish() { lock.withLock { isOver = true } }

    var all: [ConversationEvent] { lock.withLock { events } }
    var streamIsOver: Bool { lock.withLock { isOver } }

    /// The ID of a request or a task also has the time of its step.
    private static func isMatch(_ id: String, _ name: String) -> Bool { id == name || id.hasPrefix(name + "@") }

    func full(_ name: String) -> String {
        all.reversed().lazy.compactMap { if case .record(let record) = $0, Self.isMatch(record.id, name) { record.id } else { nil } }.first ?? name
    }

    func record(_ id: String) -> ConversationRecord? {
        for event in all.reversed() {
            if case .record(let record) = event, Self.isMatch(record.id, id) { return record }
            if case .removed(let gone) = event, Self.isMatch(gone, id) { return nil }
        }
        return nil
    }

    func message(_ id: String) -> ConversationMessage? { if case .message(let message) = record(id)?.body { message } else { nil } }
    func delivery(_ id: String) -> ConversationMessage.Delivery? { message(id)?.delivery }
    /// Chat also shows a message as waiting when only the reply came. That record has a date, and the report of the queue has none.
    func isInQueue(_ id: String, as delivery: ConversationMessage.Delivery = .queued) -> Bool { self.delivery(id) == delivery && record(id)?.at == nil }
    func ask(_ id: String) -> ConversationAsk? { if case .ask(let ask) = record(id)?.body { ask } else { nil } }

    func send(_ id: String, _ text: String = "Words", later: Bool = false) async -> ConversationOutcome {
        await connection.perform(.send(id: id, text: text, files: [], images: [], afterThisTurn: later))
    }

    func answer(_ ask: String, _ decision: AgentChatDecision, note: String? = nil) async -> ConversationOutcome {
        await connection.perform(.answer(askID: full(ask), answerID: "answer", decision: decision, mode: nil, note: note))
    }
}

private extension AntigravityConversationConnection {
    /// Tasks that an actor makes start in that order, and child tasks of a test do not.
    func start(_ commands: [ConversationCommand]) -> [Task<ConversationOutcome, Never>] {
        commands.map { command in Task { await self.perform(command) } }
    }
}

private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<600 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

@Suite("Chat's connection to Antigravity")
struct AntigravityConversationConnectionTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agy-chat-\(UUID().uuidString)")
    private static let waiting = "chat/antigravity-\(ScriptedAntigravity.conversation)/waiting.json"

    private func join(_ agy: any AntigravityRPC, grace: Duration = .milliseconds(50)) async throws -> Watcher {
        try await Watcher(AntigravityConversationConnection.connect(
            conversationID: ScriptedAntigravity.conversation, rpc: agy, stateDirectory: folder, grace: grace))
    }

    private var savedFile: String? { try? String(contentsOf: folder.appendingPathComponent(Self.waiting), encoding: .utf8) }

    private func withFolder(_ work: () async throws -> Void) async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try await work()
    }

    private func isHeld(_ id: String, in chat: Watcher) -> Bool { chat.delivery(id) == .held(blocked: nil) }

    // MARK: Connecting

    @Test("@spec CHAT-9.14: When Chat opens a conversation of Antigravity, the application shall join it with its history and never start another conversation.")
    func joinsWithHistory() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity()
            agy.begin("typed", "From the terminal")
            let chat = try await join(agy)
            #expect(await eventually { chat.all.contains(.historyLoaded) })
            #expect(chat.message("typed")?.text == "From the terminal")
            agy.says("Hi.")
            agy.finishTurn()
            #expect(await eventually { chat.message("t:1")?.finalAnswer == .position })
            #expect(!agy.order.contains { $0.hasPrefix("Start") })
            #expect(agy.sent("StreamAgentStateUpdates").first?["conversationId"] as? String == ScriptedAntigravity.conversation)
            #expect(await eventually { chat.all.contains { if case .settings(let settings) = $0 { settings.models.map(\.label) == ["Neon"] } else { false } } })
        }
    }

    @Test func aRecordedSessionPlaysThrough() async throws {
        try await withFolder {
            let agy = try RecordedAntigravity("rejoin"), chat = try await join(agy)
            #expect(await eventually { chat.all.contains(.historyLoaded) })
            let asks = chat.all.filter { if case .record(let record) = $0, case .ask = record.body { true } else { false } }
            #expect(asks.count == 1)
            agy.playRest()
            #expect(await eventually {
                chat.all.contains { if case .record(let record) = $0, case .message(let message) = record.body { message.finalAnswer == .position } else { false } }
            })
            #expect(!chat.streamIsOver)
        }
    }

    @Test func aLongHistoryIsReadWhole() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity()
            agy.begin("first", "The start")
            agy.says("The end")
            agy.hideStart()
            let chat = try await join(agy)
            #expect(await eventually { chat.message("first")?.text == "The start" && chat.message("t:1")?.text == "The end" })
        }
    }

    @Test func aConversationThatGrowsWhileItIsReadStaysOpen() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity()
            agy.begin("first", "The start")
            agy.says("One")
            agy.hideStart()
            agy.before("GetCascadeTrajectorySteps") {
                agy.says("Two")
                agy.says("Three")
            }
            let chat = try await join(agy)
            #expect(await eventually { chat.message("t:2")?.text == "Two" && chat.message("t:3")?.text == "Three" })
            #expect(!chat.streamIsOver)
        }
    }

    @Test func antigravityAnswersWhileItEnds() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            #expect(await eventually { agy.order.contains("GetCascadeModelConfigData") })
            agy.quitSlowly()
            #expect(await eventually { chat.streamIsOver })
            #expect(chat.all.last == .ended(reason: AgentChatBackendReason.agentExited))
        }
    }

    @Test("@spec CHAT-9.15: When Antigravity ends, the application shall report that the agent is gone; when only the connection closes, or the user opens another conversation in the terminal, it shall let the devices open the conversation again.")
    func antigravityEnds() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.quit()
            #expect(await eventually { chat.streamIsOver })
            #expect(chat.all.last == .ended(reason: AgentChatBackendReason.agentExited))

            let second = ScriptedAntigravity(), other = try await join(second)
            second.disconnect()
            #expect(await eventually { other.streamIsOver })
            #expect(!other.all.contains(.ended(reason: AgentChatBackendReason.agentExited)))

            let third = ScriptedAntigravity(), moved = try await join(third)
            third.openAnotherConversation()
            #expect(await eventually { moved.streamIsOver })
            #expect(moved.message("other") == nil)
        }
    }

    @Test("@spec CHAT-9.16: If Chat can not reach the Antigravity of a conversation, then the application shall say what the user can do and that the terminal still works.")
    func anUnreachableAntigravitySaysWhatToDo() async throws {
        let tokenPath = folder.appendingPathComponent("1.token").path
        await #expect(throws: ConversationUnavailable.self) {
            _ = try await AntigravityConversationConnection.connect(
                conversationID: ScriptedAntigravity.conversation, port: 1, tokenPath: tokenPath, pid: 1, processStart: 0, stateDirectory: folder)
        }
        let host = ConversationHost { _ in throw AntigravityConversationConnection.unreachable }
        let endpoint = AgentChatEndpoint(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"), socketPath: "/none")
        let feed = await ConversationViewer(host: host, resolve: { .endpoint(endpoint) }).client.open(nil)
        guard case .unavailable(let reason) = feed else {
            Issue.record("Chat opened")
            return
        }
        #expect(reason == "Chat can't reach this Antigravity. Quit Antigravity and start it again, or continue in its terminal.")
    }

    // MARK: Sending

    @Test("@spec CHAT-9.17: When the user sends a message with an ID that Antigravity already has, the application shall not give it to Antigravity again.")
    func aMessageGoesOutOnce() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            #expect(await chat.send("m1") == .accepted)
            #expect(await chat.send("m1") == .accepted)
            #expect(await eventually { chat.delivery("m1") == .seen })
            #expect(await chat.send("m2", later: true) == .accepted)
            #expect(await eventually { chat.isInQueue("m2") })
            #expect(await chat.send("m2", later: true) == .accepted)
            #expect(agy.sent("SendUserCascadeMessage").count == 2)
        }
    }

    @Test("@spec CHAT-9.18: While Antigravity works, the application shall give it a message at once, or after this turn when the user chose that.")
    func messagesJoinTheTurnOrWait() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.begin("m1")
            #expect(await eventually { chat.delivery("m1") == .seen })
            #expect(await chat.send("now") == .accepted)
            #expect(await chat.send("later", later: true) == .accepted)
            #expect(await eventually { chat.isInQueue("now", as: .sent) && chat.isInQueue("later") })
            #expect(chat.message("later")?.startsNextTurn == true)
            #expect(agy.sent("SendUserCascadeMessage").map { $0["deliveryStrategy"] as? String } == [nil, "MESSAGE_DELIVERY_STRATEGY_WHEN_IDLE"])
            agy.readJoined()
            #expect(await eventually { chat.record("now")?.turnID == "run-1" })
            agy.finishTurn()
            #expect(await eventually { chat.record("later")?.turnID == "run-2" })
            #expect(savedFile == nil)
        }
    }

    @Test("@spec CHAT-9.19: If Antigravity does not confirm a message, then the application shall show that it may have arrived, and never send it again; when Antigravity later shows the message, it shall show it as sent.")
    func anUnclearMessageIsNotRepeated() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.fail("SendUserCascadeMessage", URLError(.timedOut))
            #expect(await chat.send("lost") == .uncertain)
            #expect(await eventually { chat.delivery("lost") == .uncertain })
            agy.fail("SendUserCascadeMessage", nil)
            #expect(await chat.send("lost") == .uncertain)
            #expect(await chat.connection.perform(.takeBack(id: "lost")) != .accepted)
            #expect(agy.sent("SendUserCascadeMessage").count == 1)
            agy.begin("lost", "Words")
            #expect(await eventually { chat.delivery("lost") == .seen })
            #expect(await eventually { savedFile == nil })

            let arrived = await {
                agy.loseReply(to: "SendUserCascadeMessage")
                return await chat.send("waits", later: true)
            }()
            #expect(arrived != .refused("Graftty couldn't save this message."))
            var deriver = ConversationDeriver()
            #expect(await eventually { chat.isInQueue("waits") })
            _ = deriver.apply(chat.all)
            #expect(agy.queued == ["waits"])
        }
    }

    @Test func aRefusedMessageSaysWhy() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.fail("SendUserCascadeMessage", ScriptedAntigravity.refusal("invalid_argument", "This is too long."))
            #expect(await chat.send("m1") == .refused("This is too long."))
            #expect(await chat.send("empty", "  ") == .refused("There is nothing to send."))
            agy.fail("SendUserCascadeMessage", AgentChatHostError.missingCredential)
            #expect(await chat.send("m1") == .refused("Chat is no longer connected to this agent."))
            agy.fail("SendUserCascadeMessage", nil)
            #expect(await chat.send("m1") == .accepted)
            #expect(await eventually { chat.delivery("m1") == .seen && savedFile == nil })
        }
    }

    @Test func aMessageRefusedDuringStopCanWaitLater() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.begin("m1")
            #expect(await eventually { chat.delivery("m1") == .seen })
            agy.fail("SendUserCascadeMessage", ScriptedAntigravity.refusal("resource_exhausted", "Too many messages."))
            agy.hold("SendUserCascadeMessage")
            async let sending = chat.send("a", later: true)
            #expect(await eventually { agy.sent("SendUserCascadeMessage").count == 1 })
            #expect(await chat.connection.perform(.stop) == .accepted)
            agy.release("SendUserCascadeMessage")
            #expect(await sending == .refused("Too many messages."))

            agy.fail("SendUserCascadeMessage", nil)
            agy.begin("m2")
            #expect(await eventually { chat.delivery("m2") == .seen })
            for id in ["a", "b"] { #expect(await chat.send(id, later: true) == .accepted) }
            #expect(await eventually { chat.isInQueue("b") })
            #expect(chat.delivery("a") == .queued)
            #expect(agy.queued == ["a", "b"])
        }
    }

    @Test func attachmentsGoWithTheMessage() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy), png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
            let outcome = await chat.connection.perform(.send(
                id: "files", text: "Look", files: [.init(name: "notes.txt", data: Data("Hi".utf8))], images: [png], afterThisTurn: false))
            #expect(outcome == .accepted)
            #expect(await eventually { chat.delivery("files") == .seen })
            #expect(chat.message("files")?.text == "Look")
            #expect(chat.message("files")?.attachments == ["notes.txt", "Image"])
            let media = try #require(agy.sent("SendUserCascadeMessage").first?["media"] as? [[String: Any]])
            #expect(media.map { $0["mimeType"] as? String } == ["image/png"])
            #expect(media.map { $0["inlineData"] as? String } == [png.base64EncodedString()])
        }
    }

    // MARK: The queue

    @Test("@spec CHAT-9.20: When the user edits or takes back a message that waits in the queue of Antigravity, the application shall change it there, and if Antigravity already reads the message, then the application shall refuse in plain words.")
    func aWaitingMessageCanChange() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.begin("m1")
            #expect(await eventually { chat.delivery("m1") == .seen })
            for id in ["a", "b", "c"] { #expect(await chat.send(id, later: true) == .accepted) }
            #expect(await eventually { ["a", "b", "c"].allSatisfy { chat.isInQueue($0) } })
            #expect(await chat.connection.perform(.edit(id: "a", text: "Other words")) == .accepted)
            #expect(await eventually { chat.message("a")?.text == "Other words" && chat.isInQueue("a") })
            #expect(await chat.connection.perform(.takeBack(id: "b")) == .accepted)
            #expect(await eventually { chat.record("b") == nil })
            #expect(agy.queued == ["a", "c"])
            agy.fail("DeleteAgentMessage", ScriptedAntigravity.refusal("failed_precondition", "message has already been delivered"))
            #expect(await chat.connection.perform(.takeBack(id: "c")) == .refused("Antigravity is already reading this message."))
            #expect(await chat.connection.perform(.edit(id: "c", text: "No")) == .refused("Antigravity is already reading this message."))
            #expect(savedFile?.contains("No") != true)
            #expect(await chat.connection.perform(.takeBack(id: "gone")) == .refused("This message is no longer there."))
        }
    }

    @Test func anEditedMessageKeepsItsPlace() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.begin("m1")
            #expect(await eventually { chat.delivery("m1") == .seen })
            for id in ["a", "b", "c"] { #expect(await chat.send(id, later: true) == .accepted) }
            #expect(await eventually { ["a", "b", "c"].allSatisfy { chat.isInQueue($0) } })
            #expect(await chat.connection.perform(.edit(id: "a", text: "Other words")) == .accepted)
            #expect(agy.queued == ["a", "b", "c"])
            agy.finishTurn()
            #expect(await eventually { chat.delivery("a") == .seen })
            #expect(agy.read == ["m1", "a"])
            #expect(chat.message("a")?.text == "Other words")
            #expect(["b", "c"].allSatisfy { chat.delivery($0) == .queued })
        }
    }

    @Test func stopHoldsMessagesThatFollowAnEditedOne() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.begin("m1")
            #expect(await eventually { chat.delivery("m1") == .seen })
            for id in ["a", "b"] { #expect(await chat.send(id, later: true) == .accepted) }
            #expect(await eventually { ["a", "b"].allSatisfy { chat.isInQueue($0) } })
            agy.holdReply(to: "SendUserCascadeMessage")
            async let editing = chat.connection.perform(.edit(id: "a", text: "Other words"))
            #expect(await eventually { chat.message("a")?.text == "Other words" })
            #expect(await chat.connection.perform(.stop) == .accepted)
            agy.releaseReply(to: "SendUserCascadeMessage")
            #expect(await editing == .accepted)
            #expect(await eventually { isHeld("a", in: chat) && isHeld("b", in: chat) })
            #expect(savedFile?.contains("Other words") == true)
            #expect(agy.queued.isEmpty)
            #expect(agy.read == ["m1"])
        }
    }

    @Test("@spec CHAT-9.21: The application shall show each message that waits in the queue of Antigravity, also when it came from the terminal, and change only those that Graftty put there.")
    func terminalMessagesShowAndStay() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.begin("m1")
            agy.typeInTerminal("typed", "From the terminal")
            #expect(await eventually { chat.isInQueue("typed") })
            #expect(await chat.connection.perform(.takeBack(id: "typed")) != .accepted)
            #expect(await chat.connection.perform(.edit(id: "typed", text: "No")) != .accepted)
            #expect(await chat.connection.perform(.stop) == .accepted)
            #expect(agy.queued == ["typed"])
            #expect(chat.delivery("typed") == .queued)
            #expect(agy.sent("DeleteAgentMessage").isEmpty)
        }
    }

    @Test func aMessageRemovedInTheTerminalDisappears() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.begin("m1")
            agy.typeInTerminal("typed", "From the terminal")
            #expect(await eventually { chat.isInQueue("typed") })
            agy.dropFromQueue("typed")
            #expect(await eventually { chat.record("typed") == nil })
        }
    }

    /// Reports and replies come over different connections, so a report can be older than a reply.
    @Test func anOldReportDoesNotBringAMessageBack() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.begin("m1")
            #expect(await eventually { chat.delivery("m1") == .seen })
            #expect(await chat.send("a", later: true) == .accepted)
            #expect(await eventually { chat.isInQueue("a") })
            #expect(await chat.connection.perform(.stop) == .accepted)
            #expect(await eventually { isHeld("a", in: chat) })
            let count = chat.all.count
            agy.repeatQueue {}
            agy.says("Later")
            #expect(await eventually { chat.all.count > count })
            #expect(isHeld("a", in: chat))
            #expect(savedFile?.contains("Words") == true)
        }
    }

    // MARK: Stop

    @Test("@spec CHAT-9.22: When the user stops Antigravity in Chat, the application shall save each waiting message from Graftty, then take it out of the queue of Antigravity, then stop the turn, and send none of them until the user does.")
    func stopHoldsWhatWaits() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.begin("m1")
            #expect(await eventually { chat.delivery("m1") == .seen })
            #expect(await chat.send("now", "First") == .accepted)
            #expect(await chat.send("later", "Second", later: true) == .accepted)
            #expect(await eventually { chat.isInQueue("now", as: .sent) && chat.isInQueue("later") })
            let file = folder.appendingPathComponent(Self.waiting)
            let saved = Locked("")
            agy.before("DeleteAgentMessage") { saved.set((try? String(contentsOf: file, encoding: .utf8)) ?? "") }
            #expect(await chat.connection.perform(.stop) == .accepted)
            #expect(saved.value.contains("First") && saved.value.contains("Second"))
            #expect(agy.order.suffix(3) == ["DeleteAgentMessage", "DeleteAgentMessage", "CancelCascadeInvocation"])
            #expect(await eventually { isHeld("now", in: chat) && isHeld("later", in: chat) })
            #expect(agy.queued.isEmpty)
            #expect(agy.read == ["m1"])
            #expect(await chat.send("now", "First") == .accepted)
            #expect(await eventually { chat.delivery("now") == .seen })
            #expect(isHeld("later", in: chat))
        }
    }

    @Test("@spec CHAT-9.23: If Antigravity already read a message when the user presses Stop, then the application shall show the message as sent and not hold it.")
    func aDeliveredMessageIsNotHeld() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.begin("m1")
            #expect(await eventually { chat.delivery("m1") == .seen })
            #expect(await chat.send("now") == .accepted)
            #expect(await eventually { chat.isInQueue("now", as: .sent) })
            agy.before("DeleteAgentMessage") { agy.readJoined() }
            #expect(await chat.connection.perform(.stop) == .accepted)
            #expect(await eventually { chat.delivery("now") == .seen })
            #expect(!chat.all.contains { if case .record(let record) = $0, case .message(let message) = record.body { message.delivery == .held(blocked: nil) } else { false } })
            #expect(await eventually { savedFile == nil })
        }
    }

    @Test("@spec CHAT-9.24: If Antigravity does not confirm that it removed a message from its queue, then the application shall show the message as waiting there and not hold it.")
    func anUnconfirmedDeleteStaysQueued() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.begin("m1")
            #expect(await eventually { chat.delivery("m1") == .seen })
            #expect(await chat.send("a", later: true) == .accepted)
            #expect(await eventually { chat.isInQueue("a") })
            agy.fail("DeleteAgentMessage", URLError(.timedOut))
            #expect(await chat.connection.perform(.takeBack(id: "a")) == .refused("Antigravity is not responding. Try again."))
            #expect(await chat.connection.perform(.stop) == .accepted)
            #expect(chat.delivery("a") == .queued)
            #expect(savedFile?.contains("Words") == false)
            #expect(agy.queued == ["a"])
        }
    }

    @Test func aMessageThatArrivesDuringStopIsHeld() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.begin("m1")
            #expect(await eventually { chat.delivery("m1") == .seen })
            agy.hold("SendUserCascadeMessage")
            agy.hold("CancelCascadeInvocation")
            async let sending = chat.send("a", later: true)
            #expect(await eventually { agy.sent("SendUserCascadeMessage").count == 1 })
            let next = await chat.connection.start([.send(id: "b", text: "Words", files: [], images: [], afterThisTurn: true), .stop])
            #expect(await eventually { agy.sent("CancelCascadeInvocation").count == 1 })
            agy.release("SendUserCascadeMessage")
            #expect(await sending == .accepted)
            agy.release("CancelCascadeInvocation")
            for command in next { #expect(await command.value == .accepted) }
            #expect(await eventually { isHeld("a", in: chat) && isHeld("b", in: chat) })
            #expect(agy.queued.isEmpty)
            #expect(agy.read == ["m1"])
        }
    }

    /// The report of the queue can come long before the reply to the message.
    @Test(arguments: [false, true])
    func aLateReplyDoesNotDropAHeldMessage(replyIsLost: Bool) async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.begin("m1")
            #expect(await eventually { chat.delivery("m1") == .seen })
            if replyIsLost { agy.loseReply(to: "SendUserCascadeMessage") }
            agy.holdReply(to: "SendUserCascadeMessage")
            async let sending = chat.send("a", later: true)
            #expect(await eventually { chat.isInQueue("a") })
            #expect(await chat.connection.perform(.stop) == .accepted)
            agy.releaseReply(to: "SendUserCascadeMessage")
            #expect(await sending == .accepted)
            #expect(savedFile?.contains("Words") == true)
            #expect(await chat.connection.perform(.edit(id: "a", text: "Other words")) == .accepted)
            #expect(await eventually { chat.message("a")?.text == "Other words" && isHeld("a", in: chat) })
        }
    }

    @Test func aRemovalWithoutAReplyIsHeld() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.begin("m1")
            #expect(await eventually { chat.delivery("m1") == .seen })
            #expect(await chat.send("a", later: true) == .accepted)
            #expect(await eventually { chat.isInQueue("a") })
            agy.loseReply(to: "DeleteAgentMessage")
            #expect(await chat.connection.perform(.stop) == .accepted)
            #expect(agy.queued.isEmpty)
            #expect(await eventually { isHeld("a", in: chat) })
            #expect(savedFile?.contains("Words") == true)
        }
    }

    @Test func aRemovalThatShowsLateIsHeld() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.begin("m1")
            #expect(await eventually { chat.delivery("m1") == .seen })
            #expect(await chat.send("a", later: true) == .accepted)
            #expect(await eventually { chat.isInQueue("a") })
            agy.fail("DeleteAgentMessage", URLError(.timedOut))
            #expect(await chat.connection.perform(.stop) == .accepted)
            #expect(!isHeld("a", in: chat))
            agy.dropFromQueue("a")
            #expect(await eventually { isHeld("a", in: chat) })
            #expect(savedFile?.contains("Words") == true)
        }
    }

    @Test func stopDuringAnEditHoldsTheNewWords() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.begin("m1")
            #expect(await eventually { chat.delivery("m1") == .seen })
            #expect(await chat.send("a", later: true) == .accepted)
            #expect(await eventually { chat.isInQueue("a") })
            agy.holdReply(to: "SendUserCascadeMessage")
            async let editing = chat.connection.perform(.edit(id: "a", text: "Other words"))
            #expect(await eventually { chat.message("a")?.text == "Other words" })
            #expect(await chat.connection.perform(.stop) == .accepted)
            #expect(agy.queued.isEmpty)
            agy.releaseReply(to: "SendUserCascadeMessage")
            #expect(await editing == .accepted)
            #expect(await eventually { isHeld("a", in: chat) })
            #expect(savedFile?.contains("Other words") == true)
        }
    }

    @Test func aMessageTakenBackDuringStopIsNotHeld() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.begin("m1")
            #expect(await eventually { chat.delivery("m1") == .seen })
            #expect(await chat.send("a", later: true) == .accepted)
            #expect(await eventually { chat.isInQueue("a") })
            agy.hold("DeleteAgentMessage")
            async let takingBack = chat.connection.perform(.takeBack(id: "a"))
            #expect(await eventually { agy.sent("DeleteAgentMessage").count == 1 })
            async let stopping = chat.connection.perform(.stop)
            #expect(await eventually { agy.sent("DeleteAgentMessage").count == 2 || agy.sent("CancelCascadeInvocation").count == 1 })
            agy.release("DeleteAgentMessage")
            #expect(await takingBack == .accepted)
            #expect(await stopping == .accepted)
            #expect(agy.sent("DeleteAgentMessage").count == 1)
            #expect(await eventually { chat.record("a") == nil })
            #expect(savedFile == nil)
        }
    }

    // MARK: Restarts

    @Test("@spec CHAT-9.25: When Graftty starts again after the user stopped Antigravity, the application shall show the held messages and send each one only when the user does.")
    func heldMessagesSurviveARestart() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), before = try await join(agy)
            agy.begin("m1")
            #expect(await eventually { before.delivery("m1") == .seen })
            #expect(await before.send("a", later: true) == .accepted)
            #expect(await eventually { before.isInQueue("a") })
            #expect(await before.connection.perform(.stop) == .accepted)
            await before.connection.stop()

            let chat = try await join(agy)
            #expect(await eventually { isHeld("a", in: chat) })
            #expect(await chat.connection.perform(.edit(id: "a", text: "Better words")) == .accepted)
            #expect(agy.read == ["m1"])
            #expect(await chat.send("a", "Better words") == .accepted)
            #expect(await eventually { chat.message("a")?.text == "Better words" && chat.delivery("a") == .seen })
            #expect(savedFile == nil)
        }
    }

    @Test("@spec CHAT-9.26: If a message is both saved by Graftty and in the queue of Antigravity when Graftty starts, then the application shall show it as waiting there and not send it.")
    func theQueueDecidesAfterARestart() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), before = try await join(agy)
            agy.begin("m1")
            #expect(await eventually { before.delivery("m1") == .seen })
            #expect(await before.send("a", later: true) == .accepted)
            #expect(await eventually { before.isInQueue("a") })
            agy.hold("DeleteAgentMessage")
            let stopping = Task { await before.connection.perform(.stop) }
            #expect(await eventually { savedFile?.contains("Words") == true })

            let chat = try await join(agy)
            #expect(await eventually { chat.all.contains(.historyLoaded) })
            #expect(chat.delivery("a") == .queued)
            #expect(await chat.send("a") == .accepted)
            #expect(agy.sent("SendUserCascadeMessage").count == 1)
            agy.release("DeleteAgentMessage")
            _ = await stopping.value
        }
    }

    @Test func aHeldMessageThatWasReadMeanwhileIsGone() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), before = try await join(agy)
            agy.fail("SendUserCascadeMessage", URLError(.timedOut))
            #expect(await before.send("a") == .uncertain)
            await before.connection.stop()
            agy.fail("SendUserCascadeMessage", nil)
            agy.begin("a")
            let chat = try await join(agy)
            #expect(await eventually { chat.delivery("a") == .seen })
            #expect(await chat.send("a") == .accepted)
            #expect(agy.sent("SendUserCascadeMessage").count == 1)
            #expect(savedFile == nil)
        }
    }

    @Test("@spec CHAT-9.27: When Antigravity ends before it read a message from Graftty, the application shall keep the message and send it only when the user does.")
    func messagesSurviveTheEndOfAntigravity() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), before = try await join(agy)
            agy.begin("m1")
            #expect(await eventually { before.delivery("m1") == .seen })
            #expect(await before.send("now", "First") == .accepted)
            #expect(await before.send("later", "Second", later: true) == .accepted)
            #expect(await eventually { before.isInQueue("now", as: .sent) && before.isInQueue("later") })
            agy.quit()
            #expect(await eventually { before.streamIsOver })
            let next = ScriptedAntigravity(), chat = try await join(next)
            #expect(await eventually { isHeld("now", in: chat) && isHeld("later", in: chat) })
            #expect(next.sent("SendUserCascadeMessage").isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func anEndThatGrafttyCanNotSeeKeepsWhatWaits(chatIsClosed: Bool) async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), before = try await join(agy)
            agy.begin("m1")
            #expect(await eventually { before.delivery("m1") == .seen })
            #expect(await before.send("a", later: true) == .accepted)
            #expect(await eventually { before.isInQueue("a") })
            if chatIsClosed {
                await before.connection.stop()
            } else {
                agy.fail("GetCascadeModelConfigData", URLError(.networkConnectionLost))
                agy.disconnect()
            }
            #expect(await eventually { before.streamIsOver })
            let chat = try await join(ScriptedAntigravity())
            #expect(await eventually { isHeld("a", in: chat) })
        }
    }

    @Test func aRemovalThatShowsAsTheChatClosesIsHeld() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), before = try await join(agy, grace: .seconds(60))
            agy.begin("m1")
            #expect(await eventually { before.delivery("m1") == .seen })
            #expect(await before.send("a", later: true) == .accepted)
            #expect(await eventually { before.isInQueue("a") })
            agy.fail("DeleteAgentMessage", URLError(.timedOut))
            #expect(await before.connection.perform(.stop) == .accepted)
            agy.dropFromQueue("a")
            agy.says("Later")
            #expect(await eventually { before.message("t:1") != nil })
            await before.connection.stop()
            let chat = try await join(ScriptedAntigravity())
            #expect(await eventually { isHeld("a", in: chat) })
        }
    }

    @Test func aStopThatOutlivesTheChatKeepsWhatWaits() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), before = try await join(agy)
            agy.begin("m1")
            #expect(await eventually { before.delivery("m1") == .seen })
            #expect(await before.send("a", later: true) == .accepted)
            #expect(await eventually { before.isInQueue("a") })
            agy.hold("DeleteAgentMessage")
            agy.fail("DeleteAgentMessage", URLError(.networkConnectionLost))
            async let stopping = before.connection.perform(.stop)
            #expect(await eventually { agy.sent("DeleteAgentMessage").count == 1 })
            await before.connection.stop()
            agy.release("DeleteAgentMessage")
            _ = await stopping
            let chat = try await join(ScriptedAntigravity())
            #expect(await eventually { isHeld("a", in: chat) })
        }
    }

    // MARK: Answers

    private func askForCommand(_ agy: ScriptedAntigravity) {
        agy.begin("m1")
        agy.add("RUN_COMMAND", ["runCommand": ["commandLine": "make"], "requestedInteraction": [
            "permission": ["resource": ["action": "command", "target": "make"], "actionDescription": "Build"] as [String: Any],
        ]], status: "WAITING")
    }

    @Test("@spec CHAT-9.28: When the user answers a request of Antigravity, the application shall give Antigravity the answer with its note; if Antigravity no longer waits, then the application shall say so and not change the answer that counts.")
    func answersGoToTheStepThatAsked() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            askForCommand(agy)
            #expect(await eventually { chat.ask("t:1-ask")?.state == .open })
            #expect(await chat.answer("t:1-ask", .decline, note: "Use ninja") == .accepted)
            let interaction = try #require(agy.sent("HandleCascadeUserInteraction").first?["interaction"] as? [String: Any])
            #expect(interaction["trajectoryId"] as? String == "t")
            #expect(interaction["stepIndex"] as? Int == 1)
            let permission = interaction["permission"] as? [String: Any]
            #expect(permission?["allow"] as? Bool == false)
            #expect(permission?["userDenyInstruction"] as? String == "Use ninja")
            #expect(chat.ask("t:1-ask")?.state == .open)

            agy.fail("HandleCascadeUserInteraction", ScriptedAntigravity.refusal("failed_precondition", "input not registered for step"))
            #expect(await chat.answer("t:1-ask", .accept) == .refused("Antigravity no longer waits for this."))
            agy.change(1, ["completedInteractions": [["request": [:], "response": ["permission": ["allow": true, "scope": "PERMISSION_SCOPE_ONCE"]]]]], status: "DONE")
            #expect(await eventually { chat.ask("t:1-ask")?.state == .answered(summary: "Allowed") })
            #expect(await chat.answer("t:1-ask", .accept) == .refused("Antigravity no longer waits for this."))
            #expect(agy.sent("HandleCascadeUserInteraction").count == 2)
        }
    }

    @Test("@spec CHAT-9.33: When a subagent of Antigravity asks the user something, the application shall show the request with the name of the subagent, and give the answer to that subagent.")
    func aSubagentCanAsk() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), runner = ScriptedAntigravity(trajectory: "s"), chat = try await join(agy)
            agy.begin("m1")
            runner.begin("task")
            runner.says("I will build it.")
            agy.startSubagent("runner", "Runner", runner)
            runner.add("RUN_COMMAND", ["runCommand": ["commandLine": "make"], "requestedInteraction": [
                "permission": ["resource": ["action": "command", "target": "make"], "actionDescription": "Build"] as [String: Any],
            ]], status: "WAITING")
            #expect(await eventually { chat.ask("s:2-ask")?.state == .open })
            #expect(chat.record("s:2-ask")?.actor == .subagent(id: "runner", name: "Runner"))
            #expect(chat.record("s:2-ask")?.turnID == "run-1")
            #expect(chat.record("s:1") == nil)
            #expect(chat.message("task") == nil)
            #expect(await chat.answer("s:2-ask", .accept) == .accepted)
            let sent = try #require(runner.sent("HandleCascadeUserInteraction").first)
            #expect(sent["cascadeId"] as? String == "runner")
            #expect((sent["interaction"] as? [String: Any])?["trajectoryId"] as? String == "s")
            #expect(agy.sent("HandleCascadeUserInteraction").isEmpty)
            runner.give(["type": "CORTEX_STEP_TYPE_RUN_COMMAND", "runCommand": ["combinedOutput": ["full": "Built"]]], asDetailOf: 2)
            #expect(await chat.connection.detail("s:2", offset: 0) == Data("Built".utf8))
            runner.disconnect()
            agy.says("Done.")
            #expect(await eventually { chat.record("t:2") != nil })
            #expect(!chat.streamIsOver)
        }
    }

    private static let waitingBuild: [String: Any] = ["runCommand": ["commandLine": "make"], "requestedInteraction": [
        "permission": ["resource": ["action": "command", "target": "make"], "actionDescription": "Build"] as [String: Any],
    ]]

    @Test func theChecklistOfASubagentCanBeRead() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), runner = ScriptedAntigravity(trajectory: "s"), chat = try await join(agy)
            agy.begin("m1")
            agy.startSubagent("runner", "Runner", runner)
            runner.add("GENERIC", ["metadata": ["executionId": "runner-run", "toolCall": ["name": "update_steps"]] as [String: Any],
                                   "generic": ["result": ["stepRenderInfo": ["markdown": "- [x] build\n- [ ] test"]]]])
            #expect(await eventually { chat.record("runner-run-checklist") != nil })
            #expect(await chat.connection.detail("runner-run-checklist", offset: 0) == Data("✓ build\n· test".utf8))
        }
    }

    @Test func aLostSubagentNoLongerAsks() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), runner = ScriptedAntigravity(trajectory: "s"), chat = try await join(agy)
            agy.begin("m1")
            agy.startSubagent("runner", "Runner", runner)
            runner.add("RUN_COMMAND", Self.waitingBuild, status: "WAITING")
            #expect(await eventually { chat.ask("s:0-ask")?.state == .open })
            runner.quit()
            agy.becomeIdle()
            #expect(await eventually { chat.ask("s:0-ask")?.state == .interrupted })
            #expect(chat.record("s:0-ask")?.actor == .subagent(id: "runner", name: "Runner"))
            #expect(await chat.answer("s:0-ask", .accept) == .refused("Antigravity no longer waits for this."))
            #expect(await eventually { chat.record("s:0")?.body == .step(.init(tool: "Command", command: "make", state: .stopped)) })
            #expect(!chat.streamIsOver)
        }
    }

    @Test func aSubagentIsFollowedAgainAfterItsStreamCloses() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), runner = ScriptedAntigravity(trajectory: "s"), chat = try await join(agy)
            agy.begin("m1")
            agy.startSubagent("runner", "Runner", runner)
            runner.add("RUN_COMMAND", Self.waitingBuild, status: "WAITING")
            #expect(await eventually { chat.ask("s:0-ask")?.state == .open })
            runner.disconnect()
            runner.add("RUN_COMMAND", Self.waitingBuild, status: "WAITING")
            #expect(await eventually { chat.ask("s:1-ask")?.state == .open && chat.ask("s:0-ask")?.state == .open })
            #expect(chat.record("s:0")?.body == .step(.init(tool: "Command", command: "make", state: .running)))
            #expect(await chat.answer("s:1-ask", .accept) == .accepted)
            #expect(!chat.streamIsOver)
        }
    }

    @Test func aSubagentThatStartsOverIsStillFollowed() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), runner = ScriptedAntigravity(trajectory: "s"), chat = try await join(agy)
            agy.begin("m1")
            agy.startSubagent("runner", "Runner", runner)
            runner.add("RUN_COMMAND", Self.waitingBuild, status: "WAITING")
            #expect(await eventually { chat.ask("s:0-ask")?.state == .open })
            runner.openAnotherConversation()
            runner.add("RUN_COMMAND", Self.waitingBuild, status: "WAITING")
            #expect(await eventually { chat.ask("s:0-ask") == nil && chat.ask("other:1-ask")?.state == .open })
            #expect(await chat.answer("other:1-ask", .accept) == .accepted)
            #expect(!chat.streamIsOver)
        }
    }

    private static func sent(to id: String) -> [String: Any] { ["metadata": ["recipient": id, "recipient_name": "Agent"]] }

    private func asksToRun(_ command: String) -> [String: Any] { Self.waitingBuild.merging(["runCommand": ["commandLine": command]]) { $1 } }

    @Test("@spec CHAT-9.35: When a conversation of Antigravity goes back to an earlier step, the application shall use an answer only for the request that it was given for, also in the conversation of a subagent and after Graftty connects again.")
    func anAnswerIsOnlyForItsRequest() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), runner = ScriptedAntigravity(trajectory: "s"), chat = try await join(agy)
            agy.begin("m1")
            agy.startSubagent("runner", "Runner", runner)
            runner.add("RUN_COMMAND", asksToRun("make"), status: "WAITING")
            #expect(await eventually { chat.ask("s:0-ask")?.command == "make" })
            let first = chat.full("s:0-ask")
            runner.rewind(to: 0)
            runner.add("RUN_COMMAND", asksToRun("make clean"), status: "WAITING")
            #expect(await eventually { chat.ask("s:0-ask")?.command == "make clean" })
            #expect(chat.record(first) == nil)
            #expect(await chat.answer(first, .accept) == .refused("Antigravity no longer waits for this."))
            #expect(runner.sent("HandleCascadeUserInteraction").isEmpty)
            #expect(await chat.answer("s:0-ask", .accept) == .accepted)

            agy.add("RUN_COMMAND", asksToRun("make"), status: "WAITING")
            #expect(await eventually { chat.ask("t:2-ask")?.state == .open })
            let second = chat.full("t:2-ask")
            agy.rewind(to: 2)
            #expect(await eventually { chat.streamIsOver })
            agy.add("RUN_COMMAND", asksToRun("make clean"), status: "WAITING")
            let again = try await join(agy)
            #expect(await eventually { again.ask("t:2-ask")?.command == "make clean" })
            #expect(await again.answer(second, .accept) == .refused("Antigravity no longer waits for this."))
            #expect(agy.sent("HandleCascadeUserInteraction").isEmpty)
            #expect(await again.answer("t:2-ask", .accept) == .accepted)
        }
    }

    @Test func anAnswerWaitsUntilTheRequestIsSeenAgain() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), runner = ScriptedAntigravity(trajectory: "s"), chat = try await join(agy, grace: .milliseconds(500))
            agy.begin("m1")
            agy.startSubagent("runner", "Runner", runner)
            runner.add("RUN_COMMAND", asksToRun("make"), status: "WAITING")
            #expect(await eventually { chat.ask("s:0-ask")?.state == .open })
            let first = chat.full("s:0-ask")
            runner.disconnect()
            #expect(await outOfSight("runner", chat))
            #expect(await chat.answer(first, .accept) == .accepted)
            #expect(runner.order.suffix(2) == ["StreamAgentStateUpdates", "HandleCascadeUserInteraction"])
            #expect(!chat.all.contains { if case .record(let record) = $0, case .ask(let ask) = record.body { ask.state == .interrupted } else { false } })

            runner.disconnect()
            #expect(await outOfSight("runner", chat))
            runner.rewind(to: 0)
            runner.add("RUN_COMMAND", asksToRun("make clean"), status: "WAITING")
            #expect(await chat.answer(first, .accept) == .refused("Antigravity no longer waits for this."))
            #expect(runner.sent("HandleCascadeUserInteraction").count == 1)
            #expect(await eventually { chat.ask("s:0-ask")?.command == "make clean" })
            #expect(chat.record(first) == nil)
            #expect(await chat.answer("s:0-ask", .accept) == .accepted)

            agy.add("RUN_COMMAND", asksToRun("make"), status: "WAITING")
            #expect(await eventually { chat.ask("t:2-ask")?.state == .open })
            agy.disconnect()
            #expect(await outOfSight(ScriptedAntigravity.conversation, chat))
            #expect(await chat.answer("t:2-ask", .accept) == .refused("Chat is no longer connected to this agent."))
            #expect(agy.sent("HandleCascadeUserInteraction").isEmpty)
        }
    }

    private func withWaitingSubagent(grace: Duration, _ body: (ScriptedAntigravity, Watcher) async throws -> Void) async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), runner = ScriptedAntigravity(trajectory: "s"), chat = try await join(agy, grace: grace)
            agy.begin("m1")
            agy.startSubagent("runner", "Runner", runner)
            runner.add("RUN_COMMAND", asksToRun("make"), status: "WAITING")
            #expect(await eventually { chat.ask("s:0-ask")?.state == .open })
            try await body(runner, chat)
        }
    }

    @Test func anAnswerWaitsAsSoonAsAConversationGoesBack() async throws {
        try await withWaitingSubagent(grace: .milliseconds(10)) { runner, chat in
            #expect(await !chat.connection.receive(runner.message(withSteps: 0), isFirst: false, from: "runner"))
            #expect(await chat.answer("s:0-ask", .accept) == .refused("Antigravity is not responding. Try again."))
            #expect(runner.sent("HandleCascadeUserInteraction").isEmpty)
        }
    }

    @Test func anAnswerWaitsUntilTheWholeConversationIsRead() async throws {
        try await withWaitingSubagent(grace: .milliseconds(50)) { runner, chat in
            let steps = "GetCascadeTrajectorySteps"
            runner.hideStart()
            runner.fail(steps, URLError(.timedOut))
            runner.disconnect()
            #expect(await eventually { !runner.sent(steps).isEmpty })
            #expect(await chat.answer("s:0-ask", .accept) == .refused("Antigravity is not responding. Try again."))
            #expect(runner.sent("HandleCascadeUserInteraction").isEmpty)
            runner.fail(steps, nil)
            #expect(await outOfSight("runner", chat, is: false))
            #expect(await chat.answer("s:0-ask", .accept) == .accepted)
        }
    }

    @Test func anAnswerArrivesSoonAfterAntigravityIsBack() async throws {
        try await withWaitingSubagent(grace: .milliseconds(100)) { runner, chat in
            runner.quit()
            #expect(await eventually { runner.sent("StreamAgentStateUpdates").count == 5 })
            runner.comeBack()
            #expect(await chat.answer("s:0-ask", .accept) == .accepted)
        }
    }

    @Test func aSubagentThatIsGoneNoLongerAsks() async throws {
        try await withWaitingSubagent(grace: .milliseconds(10)) { runner, chat in
            runner.fail("StreamAgentStateUpdates", AntigravityRPCError.streamEnded("not_found: trajectory not found"))
            runner.disconnect()
            #expect(await eventually { chat.record("t:1-agent-0")?.body == .task(.init(name: "Runner", isRunning: false)) })
            #expect(chat.ask("s:0-ask")?.state == .interrupted)
            #expect(runner.sent("StreamAgentStateUpdates").count == 4)
        }
    }

    @Test func twoSubagentsOfTheSameStepStayApart() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), runner = ScriptedAntigravity(trajectory: "s"), first = ScriptedAntigravity(trajectory: "a"), second = ScriptedAntigravity(trajectory: "b")
            let chat = try await join(agy)
            agy.serve("first", first)
            agy.serve("second", second)
            agy.begin("m1")
            agy.startSubagent("runner", "Runner", runner)
            first.says("Working.")
            runner.startSubagent("first", "First", first)
            #expect(await eventually { first.sent("StreamAgentStateUpdates").count == 1 })
            let task = chat.full("s:0-agent-0")
            runner.rewind(to: 0)
            second.says("Working.")
            runner.startSubagent("second", "Second", second)
            #expect(await eventually { second.sent("StreamAgentStateUpdates").count == 1 && chat.full("s:0-agent-0") != task })
            let other = chat.full("s:0-agent-0")
            first.becomeIdle()
            #expect(await eventually { chat.record(task)?.body == .task(.init(name: "First", isRunning: false)) })
            #expect(chat.record(other)?.body == .task(.init(name: "Second", isRunning: true)))
        }
    }

    private func outOfSight(_ id: String, _ chat: Watcher, is expected: Bool = true) async -> Bool {
        for _ in 0..<600 {
            if await chat.connection.conversationsOutOfSight.contains(id) == expected { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    @Test func aSubagentThatCanNotBeReadIsTriedAgain() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), runner = ScriptedAntigravity(trajectory: "s"), chat = try await join(agy, grace: .milliseconds(10))
            runner.quit()
            agy.begin("m1")
            agy.startSubagent("runner", "Runner", runner)
            #expect(await eventually { runner.sent("StreamAgentStateUpdates").count == 4 })
            #expect(chat.record("t:1-agent-0")?.body == .task(.init(name: "Runner", isRunning: true)))
            runner.comeBack()
            runner.add("RUN_COMMAND", asksToRun("make"), status: "WAITING")
            #expect(await eventually { chat.ask("s:0-ask")?.state == .open })
            #expect(await chat.answer("s:0-ask", .accept) == .accepted)
        }
    }

    @Test func aMessageToASubagentCountsOnce() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), runner = ScriptedAntigravity(trajectory: "s"), helper = ScriptedAntigravity(trajectory: "h"), chat = try await join(agy)
            agy.begin("m1")
            agy.startSubagent("runner", "Runner", runner)
            agy.serve("helper", helper)
            runner.startSubagent("helper", "Helper", helper)
            helper.says("Working.")
            #expect(await eventually { chat.record("s:0-agent-0") != nil && helper.sent("StreamAgentStateUpdates").count == 1 })
            runner.add("GENERIC", ["metadata": ["executionId": "r", "toolCall": ["name": "send_message"]] as [String: Any], "generic": ["result": Self.sent(to: "helper")]])
            helper.becomeIdle()
            #expect(await eventually { chat.record("s:0-agent-0")?.body == .task(.init(name: "Helper", isRunning: false)) })
            runner.disconnect()
            #expect(await eventually { runner.sent("StreamAgentStateUpdates").count == 2 })
            runner.add("RUN_COMMAND", ["runCommand": ["commandLine": "ls"]])
            #expect(await eventually { chat.record("s:2") != nil })
            #expect(chat.record("s:0-agent-0-2").map { $0.body == .task(.init(name: "Helper", isRunning: false)) } ?? true)
            #expect(chat.record("s:0-agent-0-3") == nil)
        }
    }

    @Test func whatASubagentStartedStaysWhenItStartsOver() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), runner = ScriptedAntigravity(trajectory: "s"), helper = ScriptedAntigravity(trajectory: "h"), chat = try await join(agy)
            agy.begin("m1")
            agy.startSubagent("runner", "Runner", runner)
            agy.serve("helper", helper)
            runner.startSubagent("helper", "Helper", helper)
            helper.add("RUN_COMMAND", Self.waitingBuild, status: "WAITING")
            #expect(await eventually { chat.ask("h:0-ask")?.state == .open })
            runner.openAnotherConversation()
            runner.add("RUN_COMMAND", ["runCommand": ["commandLine": "ls"]])
            #expect(await eventually { chat.record("other:1") != nil })
            helper.disconnect()
            #expect(await eventually { helper.sent("StreamAgentStateUpdates").count == 2 })
            #expect(chat.record("s:0-agent-0")?.body == .task(.init(name: "Helper", isRunning: true)))
            #expect(await chat.answer("h:0-ask", .accept) == .accepted)
        }
    }

    @Test func aRecordedSubagentAsks() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), runner = try RecordedAntigravity("subagent"), chat = try await join(agy)
            agy.begin("m1")
            agy.startSubagent("runner", "Runner", runner)
            func asks() -> [ConversationAsk] {
                chat.all.compactMap { if case .record(let record) = $0, case .ask(let ask) = record.body { ask } else { nil } }
            }
            #expect(await eventually { asks().last?.state == .open })
            runner.playRest()
            #expect(await eventually { asks().last?.state == .withdrawn })
        }
    }

    private static let report: [String: Any] = ["systemMessage": ["eventType": "agent_message", "message": "[Message] sender=runner content=Starting"]]

    @Test func aSubagentThatReportedCanStillAsk() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), runner = ScriptedAntigravity(trajectory: "s")
            agy.begin("m1")
            agy.startSubagent("runner", "Runner", runner)
            agy.add("SYSTEM_MESSAGE", Self.report)
            runner.add("RUN_COMMAND", Self.waitingBuild, status: "WAITING")
            let chat = try await join(agy)
            #expect(await eventually { chat.ask("s:0-ask")?.state == .open })
            #expect(chat.record("t:1-agent-0")?.body == .task(.init(name: "Runner", isRunning: true)))
        }
    }

    @Test func aSubagentRunsUntilItIsIdle() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), runner = ScriptedAntigravity(trajectory: "s"), chat = try await join(agy)
            agy.begin("m1")
            agy.startSubagent("runner", "Runner", runner)
            runner.says("Working.")
            agy.add("SYSTEM_MESSAGE", Self.report)
            agy.says("It started.")
            #expect(await eventually { chat.record("t:3") != nil })
            #expect(chat.record("t:1-agent-0")?.body == .task(.init(name: "Runner", isRunning: true)))
            runner.becomeIdle()
            #expect(await eventually { chat.record("t:1-agent-0")?.body == .task(.init(name: "Runner", isRunning: false)) })
            runner.says("More work.")
            #expect(await eventually { chat.record("t:1-agent-0-2")?.body == .task(.init(name: "Runner", isRunning: true)) })
        }
    }

    /// Opening its conversation would only show what is over.
    @Test func aFinishedSubagentIsFollowedWhenItGetsMoreWork() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), runner = ScriptedAntigravity(trajectory: "s")
            agy.begin("m1")
            agy.startSubagent("runner", "Runner", runner)
            agy.becomeIdle()
            let chat = try await join(agy)
            agy.begin("m2")
            agy.says("I will ask it.")
            #expect(await eventually { chat.record("t:3") != nil })
            #expect(runner.sent("StreamAgentStateUpdates").isEmpty)
            agy.add("GENERIC", ["metadata": ["executionId": "run-2", "toolCall": ["name": "send_message"]] as [String: Any],
                                "generic": ["result": Self.sent(to: "runner")]])
            runner.add("RUN_COMMAND", Self.waitingBuild, status: "WAITING")
            #expect(await eventually { chat.ask("s:0-ask")?.state == .open })
        }
    }

    @Test func aBackgroundCommandOfASubagentCanBeStopped() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), runner = ScriptedAntigravity(trajectory: "s"), chat = try await join(agy)
            agy.begin("m1")
            agy.startSubagent("runner", "Runner", runner)
            runner.add("RUN_COMMAND", ["runCommand": ["commandLine": "npm run dev"],
                                       "taskDetails": ["id": "1", "title": "Server", "movedToBackgroundAt": "2027-01-01T09:00:00Z"]], status: "RUNNING")
            #expect(await eventually { chat.record("s:0-task")?.body == .task(.init(name: "Server", isRunning: true, canStop: true)) })
            #expect(chat.record("s:0-task")?.actor == .subagent(id: "runner", name: "Runner"))
            #expect(await chat.connection.perform(.stopTask(id: chat.full("s:0-task"))) == .accepted)
            #expect(runner.sent("CancelCascadeSteps").first?["stepIndices"] as? [Int] == [0])
            #expect(agy.sent("CancelCascadeSteps").isEmpty)
        }
    }

    @Test func questionsSendChoicesAndWords() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.begin("m1")
            agy.add("ASK_QUESTION", ["requestedInteraction": ["askQuestion": ["questions": [
                ["question": "Size?", "options": [["id": "1", "text": "Small"], ["id": "2", "text": "Large"]]],
            ] as [Any]]]], status: "WAITING")
            #expect(await eventually { chat.ask("t:1-ask")?.questions.count == 1 })
            #expect(await chat.answer("t:1-ask", .answers(["0": ["Small"]]), note: "But not too small") == .accepted)
            let interaction = agy.sent("HandleCascadeUserInteraction").first?["interaction"] as? [String: Any]
            let response = ((interaction?["askQuestion"] as? [String: Any])?["responses"] as? [[String: Any]])?.first
            #expect(response?["selectedOptionIds"] as? [String] == ["1"])
            #expect(response?["writeInResponse"] as? String == "But not too small")
        }
    }

    @Test("@spec CHAT-9.29: When the user approves a plan of Antigravity or says what should change, the application shall give Antigravity the decision, and if the user declines without words, then the application shall ask what should change.")
    func plansAreReviewed() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy), file = folder.appendingPathComponent("plan.md")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("# Plan".utf8).write(to: file)
            agy.begin("m1")
            agy.add("CODE_ACTION", ["codeAction": [
                "isArtifactFile": true, "artifactMetadata": ["requestFeedback": true, "summary": "A plan"] as [String: Any],
                "actionResult": ["edit": ["absoluteUri": file.absoluteString]],
            ] as [String: Any]])
            agy.finishTurn()
            #expect(await eventually { chat.ask("t:1-plan")?.plan == "# Plan" })
            #expect(await chat.answer("t:1-plan", .decline) == .refused("Say what should change."))
            #expect(await chat.answer("t:1-plan", .decline, note: " ") == .refused("Say what should change."))
            #expect(agy.sent("SendUserCascadeMessage").isEmpty)
            #expect(await chat.answer("t:1-plan", .decline, note: "Shorter") == .accepted)
            let sent = try #require(agy.sent("SendUserCascadeMessage").first)
            let review = try #require((sent["artifactComments"] as? [[String: Any]])?.first)
            #expect(sent["clientMessageId"] as? String == "answer")
            #expect(review["artifactUri"] as? String == file.absoluteString)
            #expect(review["comment"] as? String == "Shorter")
            #expect(review["approvalStatus"] as? String == "ARTIFACT_APPROVAL_STATUS_REQUESTED_CHANGES")
            #expect(await eventually { chat.ask("t:1-plan")?.state == .answered(summary: "Shorter") })
        }
    }

    @Test func aPlanAnswerThatWaitsIsNoMessage() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy), file = folder.appendingPathComponent("plan.md")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("# Plan".utf8).write(to: file)
            agy.begin("m1")
            agy.add("CODE_ACTION", ["codeAction": [
                "isArtifactFile": true, "artifactMetadata": ["requestFeedback": true, "summary": "A plan"] as [String: Any],
                "actionResult": ["edit": ["absoluteUri": file.absoluteString]],
            ] as [String: Any]])
            agy.finishTurn()
            agy.continueAlone()
            #expect(await eventually { chat.ask("t:1-plan")?.state == .open })
            #expect(await chat.answer("t:1-plan", .accept) == .accepted)
            #expect(agy.queued == ["answer"])
            agy.says("Later")
            #expect(await eventually { chat.message("t:3") != nil })
            #expect(chat.record("answer") == nil)
            agy.finishTurn()
            #expect(await eventually { chat.ask("t:1-plan")?.state == .answered(summary: "Approved") })
            #expect(chat.record("answer") == nil)
        }
    }

    // MARK: Other commands

    @Test("@spec CHAT-9.30: When the user stops a command of Antigravity that runs in the background, the application shall stop only that command.")
    func aBackgroundCommandStopsAlone() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.begin("m1")
            agy.add("RUN_COMMAND", ["runCommand": ["commandLine": "sleep 60"], "taskDetails": ["id": "x", "title": "Sleep", "movedToBackgroundAt": "2027-01-01T09:00:00Z"]], status: "RUNNING")
            #expect(await eventually { chat.record("t:1-task") != nil })
            #expect(await chat.connection.perform(.stopTask(id: chat.full("t:1-task"))) == .accepted)
            #expect(agy.sent("CancelCascadeSteps").first?["stepIndices"] as? [Int] == [1])
            #expect(agy.sent("CancelCascadeInvocation").isEmpty)
            #expect(await chat.connection.perform(.stopTask(id: "t:0-task")) == .refused("This no longer runs."))
            #expect(await chat.connection.perform(.forceStop) == .accepted)
            #expect(agy.sent("CancelCascadeInvocation").first?["killBackgroundTasks"] as? Bool == true)
        }
    }

    @Test("@spec CHAT-9.31: If the user changes the model or the permission mode of Antigravity in Chat, then the application shall refuse and name the terminal as the place to change it.")
    func settingsChangeInTheTerminal() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            for command in [ConversationCommand.setModel("NEON"), .setMode("auto"), .setEffort("high")] {
                #expect(await chat.connection.perform(command) == .refused("Change this in Antigravity's terminal."))
            }
        }
    }

    @Test("@spec CHAT-9.32: When a device asks for the whole output or the whole change of a step, the application shall read it from Antigravity from the requested byte.")
    func detailsComeFromAntigravity() async throws {
        try await withFolder {
            let agy = ScriptedAntigravity(), chat = try await join(agy)
            agy.begin("m1")
            agy.add("RUN_COMMAND", ["runCommand": ["commandLine": "make"]])
            agy.give(["type": "CORTEX_STEP_TYPE_RUN_COMMAND", "runCommand": ["combinedOutput": ["full": "All the output"]]], asDetailOf: 1)
            agy.add("CODE_ACTION", ["codeAction": [:] as [String: Any]])
            agy.give(["type": "CORTEX_STEP_TYPE_CODE_ACTION", "codeAction": ["actionResult": ["edit": ["absoluteUri": "file:///work/a.txt", "diff": ["unifiedDiff": ["lines": [
                ["text": "same", "type": "UNIFIED_DIFF_LINE_TYPE_UNCHANGED"], ["text": "old", "type": "UNIFIED_DIFF_LINE_TYPE_DELETE"],
                ["text": "new", "type": "UNIFIED_DIFF_LINE_TYPE_INSERT"],
            ]]]] as [String: Any]]]], asDetailOf: 2)
            #expect(await eventually { chat.record("t:2") != nil })
            func detail(_ id: String, _ offset: Int = 0) async -> String? { await chat.connection.detail(id, offset: offset).map { String(decoding: $0, as: UTF8.self) } }
            #expect(await detail("t:1") == "All the output")
            #expect(await detail("t:1", 4) == "the output")
            #expect(agy.sent("GetCascadeTrajectorySteps").count == 1)
            #expect(await detail("t:2") == "--- a/work/a.txt\n+++ b/work/a.txt\n same\n-old\n+new\n")
            #expect(await detail("nothing") == nil)
        }
    }
}

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
}
