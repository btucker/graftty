import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

/// A Codex app server with one conversation. It keeps the queue and the order of messages as Codex 0.180.0 does.
private final class ScriptedCodex: @unchecked Sendable {
    typealias JSON = [String: Any]

    static let thread = "00000000-0000-4000-8000-000000000001"

    final class Client: CodexChatTransport, @unchecked Sendable {
        private let codex: ScriptedCodex
        private let stream: AsyncThrowingStream<String, Error>
        fileprivate let continuation: AsyncThrowingStream<String, Error>.Continuation

        init(_ codex: ScriptedCodex) {
            self.codex = codex
            (stream, continuation) = AsyncThrowingStream.makeStream()
        }

        var serverIsRunning: Bool { codex.lock.withLock { codex.isRunning } }
        func messages() -> AsyncThrowingStream<String, Error> { stream }
        func close() async { continuation.finish() }
        func send(_ text: String) async throws {
            let message = ScriptedCodex.object(text)
            codex.lock.withLock { codex.receive(message, from: self) }
            if message["result"] != nil, let wait = codex.lock.withLock({ codex.answersTake }) { try await Task.sleep(for: wait) }
        }
    }

    let lock = NSRecursiveLock()
    private var isRunning = true
    private var clients: [Client] = []
    private var calls: [JSON] = []
    private var replies: [String: JSON] = [:]
    private var errors: [String: String] = [:]
    private var silent: Set<String> = []
    private var late: [String: [() -> Void]] = [:]
    private var beforeCall: [String: () -> Void] = [:]
    private var afterCall: [String: () -> Void] = [:]
    private var queue: [JSON] = []
    private var steered: [JSON] = []
    private var turns: [JSON] = []
    private var count = 0
    private var open: [Int: JSON] = [:]
    private var shortens = false
    private var answersTake: Duration?
    private let version: String

    init(version: String = "0.180.0") { self.version = version }

    static func object(_ text: String) -> JSON { (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? JSON ?? [:] }

    func client() -> Client {
        let client = Client(self)
        lock.withLock { clients.append(client) }
        return client
    }

    // MARK: What a test sets and reads

    func reply(to method: String, _ result: JSON) { lock.withLock { replies[method] = result } }
    func refuse(_ method: String, _ error: String) { lock.withLock { errors[method] = error } }
    /// Codex gets these and does nothing, as when its process is suspended.
    func ignore(_ methods: String...) { lock.withLock { silent = Set(methods) } }
    /// Codex does these only after `release`.
    func hold(_ method: String) { lock.withLock { late[method] = [] } }
    func release(_ method: String) { lock.withLock { late.removeValue(forKey: method)?.forEach { $0() } } }
    func after(_ method: String, _ work: @escaping () -> Void) { lock.withLock { afterCall[method] = work } }
    func stopInTerminal() { lock.withLock { end("interrupted") } }
    func before(_ method: String, _ work: @escaping () -> Void) { lock.withLock { beforeCall[method] = work } }
    /// From now on a turn shortens the conversation, and does not come to its message.
    func shortenFirst() { lock.withLock { shortens = true } }
    /// Codex reacts to an answer before the client knows that the answer went out.
    func letAnswersTake(_ wait: Duration) { lock.withLock { answersTake = wait } }
    func sent(_ method: String) -> [JSON] { lock.withLock { calls.filter { $0["method"] as? String == method }.map { $0["params"] as? JSON ?? [:] } } }
    var results: [JSON] { lock.withLock { calls.filter { $0["result"] != nil } } }
    var queued: [String] { lock.withLock { queue.compactMap { $0["clientUserMessageId"] as? String } } }
    /// The ID of each message that Codex read, in order.
    var read: [String] {
        lock.withLock {
            turns.flatMap { $0["items"] as? [JSON] ?? [] }.filter { $0["type"] as? String == "userMessage" }.map { $0["clientId"] as? String ?? "" }
        }
    }

    func quit() {
        lock.withLock {
            isRunning = false
            clients.forEach { $0.continuation.finish() }
        }
    }

    func push(_ method: String, _ params: JSON = [:], id: Int? = nil) {
        lock.withLock {
            var message: JSON = ["method": method, "params": params.merging(["threadId": Self.thread]) { old, _ in old }]
            if let id { message["id"] = id }
            clients.forEach { deliver(message, to: $0) }
        }
    }

    func ask(_ id: Int, _ method: String, _ params: JSON) {
        lock.withLock {
            let params = params.merging(["threadId": Self.thread, "turnId": turn ?? ""]) { old, _ in old }
            open[id] = ["method": method, "params": params]
            push(method, params, id: id)
        }
    }

    func begin(_ id: String, _ text: String = "Hello") { lock.withLock { start(id, [["type": "text", "text": text]]) } }

    func readSteered() {
        lock.withLock {
            steered.forEach(take)
            steered = []
        }
    }

    func item(_ item: JSON, done: Bool = true) {
        lock.withLock {
            var items = turns[turns.count - 1]["items"] as? [JSON] ?? []
            items.removeAll { $0["id"] as? String == item["id"] as? String }
            turns[turns.count - 1]["items"] = items + [item]
            push(done ? "item/completed" : "item/started", ["turnId": turn ?? "", "item": item])
        }
    }

    /// The turn ends by itself, so Codex takes the next message from its queue.
    func finishTurn() {
        lock.withLock {
            end("completed")
            guard !queue.isEmpty else { return }
            let next = queue.removeFirst()
            push("thread/queue/changed")
            start(next["clientUserMessageId"] as? String, next["input"] as? [JSON] ?? [])
        }
    }

    // MARK: Codex

    private var turn: String? { turns.last.flatMap { $0["status"] as? String == "inProgress" ? $0["id"] as? String : nil } }

    private func start(_ id: String?, _ input: [JSON]) {
        count += 1
        turns.append(["id": "turn-\(count)", "status": "inProgress", "items": [JSON]()])
        push("thread/status/changed", ["status": ["type": "active"]])
        push("turn/started", ["turn": ["id": "turn-\(count)", "status": "inProgress", "items": [JSON]()] as JSON])
        guard !shortens else { return push("item/started", ["turnId": turn ?? "", "item": ["type": "contextCompaction", "id": "shortened-\(count)"]]) }
        take(["clientUserMessageId": id ?? NSNull(), "input": input])
    }

    private func take(_ message: JSON) {
        count += 1
        item(["type": "userMessage", "id": "item-\(count)", "clientId": message["clientUserMessageId"] ?? NSNull(), "content": message["input"] ?? [JSON]()])
    }

    private func end(_ status: String) {
        guard let id = turn else { return }
        turns[turns.count - 1]["status"] = status
        steered = []
        push("thread/status/changed", ["status": ["type": "idle"]])
        push("turn/completed", ["turn": ["id": id, "status": status] as JSON])
    }

    private func deliver(_ message: JSON, to client: Client) {
        client.continuation.yield(String(decoding: try! JSONSerialization.data(withJSONObject: message), as: UTF8.self))
    }

    private func receive(_ call: JSON, from client: Client) {
        calls.append(call)
        if call["result"] != nil, let id = call["id"] as? Int {
            guard open.removeValue(forKey: id) != nil else { return }
            return push("serverRequest/resolved", ["requestId": id])
        }
        guard let method = call["method"] as? String, let id = call["id"], !silent.contains(method) else { return }
        guard late[method] == nil else { return late[method, default: []].append { [self] in carryOut(method, call, id, client) } }
        carryOut(method, call, id, client)
    }

    private func carryOut(_ method: String, _ call: JSON, _ id: Any, _ client: Client) {
        beforeCall.removeValue(forKey: method)?()
        var after: () -> Void = {}
        let result = errors[method].map { .failure(Refusal($0)) } ?? answer(method, call["params"] as? JSON ?? [:], client, after: &after)
        switch result {
        case .success(let result)?: deliver(["id": id, "result": result], to: client)
        case .failure(let refusal)?: deliver(["id": id, "error": ["code": -32600, "message": refusal.message] as JSON], to: client)
        case nil: return
        }
        after()
        afterCall.removeValue(forKey: method)?()
    }

    private struct Refusal: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    private func answer(_ method: String, _ params: JSON, _ client: Client, after: inout () -> Void) -> Result<JSON, Refusal>? {
        if let reply = replies[method] { return .success(reply) }
        let input = params["input"] as? [JSON] ?? [], message = params["clientUserMessageId"] as? String
        let index = queue.firstIndex { $0["id"] as? String == params["queuedSubmissionId"] as? String }
        switch method {
        case "initialize": return .success(["userAgent": "graftty-chat/\(version) (Mac OS)"])
        case "thread/resume":
            after = { [self] in for (id, ask) in open { deliver(ask.merging(["id": id]) { $1 }, to: client) } }
            return .success(["cwd": "/work/project", "model": "m", "thread": [
                "id": Self.thread, "status": ["type": turn == nil ? "idle" : "active"], "turns": turns,
            ] as JSON])
        case "turn/start":
            after = { [self] in start(message, input) }
            return .success(["turn": ["id": "turn-\(count + 1)"]])
        case "turn/steer":
            guard turn != nil else { return .failure(.init("no active turn to steer")) }
            steered.append(params)
            return .success(["turnId": turn ?? ""])
        case "turn/interrupt":
            guard turn == params["turnId"] as? String else { return .failure(.init("no active turn to interrupt")) }
            after = { [self] in end("interrupted") }
            return .success([:])
        case "thread/queue/list": return .success(["data": queue, "nextCursor": NSNull()])
        case "thread/queue/add":
            count += 1
            let entry: JSON = ["id": "entry-\(count)", "clientUserMessageId": message ?? NSNull(), "input": input]
            queue.append(entry)
            after = { [self] in push("thread/queue/changed") }
            return .success(["queuedSubmission": entry])
        case "thread/queue/update":
            guard let index else { return .failure(.init("queued submission not found")) }
            queue[index]["input"] = input
            after = { [self] in push("thread/queue/changed") }
            return .success(["queuedSubmission": queue[index]])
        case "thread/queue/delete":
            guard let index else { return .success(["deleted": false]) }
            queue.remove(at: index)
            after = { [self] in push("thread/queue/changed") }
            return .success(["deleted": true])
        case "thread/loaded/list", "skills/list", "model/list", "thread/backgroundTerminals/list": return .success(["data": [JSON]()])
        case "thread/settings/update", "thread/compact/start": return .success([:])
        default: return .failure(.init("unknown method \(method)"))
        }
    }
}

/// One Graftty that looks at the conversation.
private final class Watcher: @unchecked Sendable {
    let connection: CodexConversationConnection
    private let lock = NSLock()
    private var events: [ConversationEvent] = []
    private var isOver = false

    init(_ connection: CodexConversationConnection) async throws {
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
    /// As the devices see it.
    func shown(_ id: String) -> ConversationMessage.Delivery? {
        var deriver = ConversationDeriver()
        _ = deriver.apply(all)
        guard case .message(let message)? = deriver.record(id)?.body else { return nil }
        return message.delivery
    }
    var streamIsOver: Bool { lock.withLock { isOver } }

    func record(_ id: String) -> ConversationRecord? {
        for event in all.reversed() {
            if case .record(let record) = event, record.id == id { return record }
            if case .removed(let gone) = event, gone == id { return nil }
        }
        return nil
    }

    func message(_ id: String) -> ConversationMessage? { if case .message(let message) = record(id)?.body { message } else { nil } }
    func delivery(_ id: String) -> ConversationMessage.Delivery? { message(id)?.delivery }
    func ask(_ id: String) -> ConversationAsk? { if case .ask(let ask) = record(id)?.body { ask } else { nil } }
    var ends: Int { all.filter { if case .record(let record) = $0, case .turn(.ended) = record.body { true } else { false } }.count }
    var settings: ConversationSettings? { all.reversed().lazy.compactMap { if case .settings(let settings) = $0 { settings } else { nil } }.first }

    func send(_ id: String, _ text: String = "Words", later: Bool = false) async -> ConversationOutcome {
        await connection.perform(.send(id: id, text: text, files: [], images: [], afterThisTurn: later))
    }
}

private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<600 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

@Suite("Chat's connection to Codex")
struct CodexConversationConnectionTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("codex-chat-\(UUID().uuidString)")
    private static let waiting = "chat/codex-\(ScriptedCodex.thread)/waiting.json"

    private func join(_ codex: ScriptedCodex, in folder: URL? = nil, patience: Duration = .seconds(5)) async throws -> Watcher {
        let connection = try await CodexConversationConnection.connect(
            threadID: ScriptedCodex.thread, transport: codex.client(), stateDirectory: folder ?? self.folder, patience: patience)
        return try await Watcher(try #require(connection))
    }

    private var savedFile: String? { try? String(contentsOf: folder.appendingPathComponent(Self.waiting), encoding: .utf8) }

    private func withFolder(_ work: () async throws -> Void) async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try await work()
    }

    // MARK: Connecting

    @Test("@spec CHAT-5.25: If the Codex of a conversation is older than 0.180.0, then the application shall keep the earlier Chat for it.")
    func olderCodex() async throws {
        try await withFolder {
            let old = try await CodexConversationConnection.connect(
                threadID: ScriptedCodex.thread, transport: ScriptedCodex(version: "0.179.4").client(), stateDirectory: folder)
            #expect(old == nil)
        }
    }

    @Test("@spec CHAT-5.26: When Chat opens a Codex conversation, the application shall join it with its history and never start another conversation.")
    func joinsWithHistory() async throws {
        try await withFolder {
            let codex = ScriptedCodex()
            codex.begin("typed", "From the terminal")
            let chat = try await join(codex)
            #expect(await eventually { chat.all.contains(.historyLoaded) })
            #expect(chat.message("typed")?.text == "From the terminal")
            #expect(codex.sent("thread/start").isEmpty)
            codex.item(["type": "agentMessage", "id": "a", "text": "Hi.", "phase": "final_answer"])
            #expect(await eventually { chat.message("a")?.finalAnswer == .reported })
        }
    }

    @Test("@spec CHAT-5.27: When Codex ends, the application shall report that the agent is gone; when only the connection closes, it shall let the devices open the conversation again.")
    func codexEnds() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            codex.quit()
            #expect(await eventually { chat.streamIsOver })
            #expect(chat.all.last == .ended(reason: AgentChatBackendReason.agentExited))
            let second = ScriptedCodex(), client = second.client()
            let connection = try #require(try await CodexConversationConnection.connect(threadID: ScriptedCodex.thread, transport: client, stateDirectory: folder))
            let other = try await Watcher(connection)
            await client.close()
            #expect(await eventually { other.streamIsOver })
            #expect(!other.all.contains { if case .ended = $0 { true } else { false } })
        }
    }

    @Test func aRevertInTheTerminalOpensTheConversationAgain() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            codex.push("thread/reverted")
            #expect(await eventually { chat.streamIsOver })
        }
    }

    // MARK: Sending

    @Test("@spec CHAT-5.28: When the user sends a message with an ID that Codex already has, the application shall not give it to Codex again.")
    func sameIDArrivesOnce() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            #expect(await chat.send("one") == .accepted)
            #expect(await eventually { chat.delivery("one") == .seen })
            #expect(await chat.send("one") == .accepted)
            #expect(await chat.send("later", later: true) == .accepted)
            #expect(await chat.send("later", later: true) == .accepted)
            #expect(codex.queued == ["later"])
            #expect(await chat.send("now") == .accepted)
            #expect(await chat.send("now") == .accepted)
            codex.readSteered()
            codex.finishTurn()
            #expect(await eventually { chat.delivery("later") == .seen })
            #expect(codex.read == ["one", "now", "later"])
        }
    }

    @Test("@spec CHAT-5.29: While Codex works, the application shall give it a message at once, or after this turn when the user chose that.")
    func steerAndQueue() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            codex.begin("first")
            #expect(await eventually { chat.delivery("first") == .seen })
            _ = await chat.send("now")
            #expect(await eventually { chat.delivery("now") == .sent })
            _ = await chat.send("later", later: true)
            #expect(await eventually { chat.delivery("later") == .queued })
            #expect(chat.message("later")?.startsNextTurn == true)
            #expect(codex.sent("turn/start").isEmpty)
        }
    }

    @Test func aTurnThatEndsBeforeTheMessageArrivesStartsANewOne() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            codex.begin("first")
            #expect(await eventually { chat.delivery("first") == .seen })
            codex.before("turn/steer") { codex.finishTurn() }
            #expect(await chat.send("now") == .accepted)
            #expect(await eventually { chat.delivery("now") == .seen })
            #expect(codex.read == ["first", "now"])
        }
    }

    @Test("@spec CHAT-5.30: If Codex does not respond to a message, then the application shall report that it may have arrived and not send it again.")
    func noAnswerIsUncertain() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex, patience: .milliseconds(200))
            codex.ignore("turn/start")
            #expect(await chat.send("lost") == .uncertain)
            #expect(await eventually { chat.delivery("lost") == .uncertain })
            #expect(codex.sent("turn/start").count == 1)
        }
    }

    @Test func attachmentsGoAsFilesAndKeepTheirNames() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex), png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
            let outcome = await chat.connection.perform(.send(
                id: "files", text: "Look", files: [.init(name: "notes.txt", data: Data("Hi".utf8))], images: [png], afterThisTurn: false))
            #expect(outcome == .accepted)
            #expect(await eventually { chat.delivery("files") == .seen })
            #expect(chat.message("files")?.text == "Look")
            #expect(chat.message("files")?.attachments == ["notes.txt", "Image"])
            let input = try #require(codex.sent("turn/start").first?["input"] as? [[String: Any]])
            let image = try #require(input.last?["path"] as? String)
            #expect(FileManager.default.contents(atPath: image) == png)
        }
    }

    @Test func compactIsACommandAndNotAMessage() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            #expect(await chat.send("c", "/compact") == .accepted)
            #expect(codex.sent("thread/compact/start").count == 1)
            #expect(codex.sent("turn/start").isEmpty)
        }
    }

    @Test("@spec CHAT-5.44: While Codex works, the application shall refuse to shorten the conversation, because Codex would stop its work.")
    func shorteningDoesNotStopWhatCodexDoes() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            codex.begin("first")
            #expect(await eventually { chat.delivery("first") == .seen })
            guard case .refused = await chat.send("c", "/compact") else { return #expect(Bool(false)) }
            #expect(codex.sent("thread/compact/start").isEmpty)
            codex.finishTurn()
            #expect(await eventually { chat.ends == 1 })
            #expect(await chat.send("d", "/compact") == .accepted)
            #expect(codex.sent("thread/compact/start").count == 1)
        }
    }

    // MARK: The queue

    @Test("@spec CHAT-5.31: When the user edits or takes back a message that waits in the queue of Codex, the application shall change it there.")
    func editAndTakeBack() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            codex.begin("first")
            #expect(await eventually { chat.delivery("first") == .seen })
            for id in ["a", "b"] { #expect(await chat.send(id, later: true) == .accepted) }
            #expect(await chat.connection.perform(.edit(id: "a", text: "Better")) == .accepted)
            #expect(await eventually { chat.message("a")?.text == "Better" })
            #expect(await chat.connection.perform(.takeBack(id: "b")) == .accepted)
            #expect(await eventually { chat.record("b") == nil })
            #expect(codex.queued == ["a"])
            codex.finishTurn()
            #expect(await eventually { chat.delivery("a") == .seen })
            #expect(chat.message("a")?.text == "Better")
            for command in [ConversationCommand.edit(id: "a", text: "No"), .takeBack(id: "a")] {
                guard case .refused = await chat.connection.perform(command) else { Issue.record("\(command)"); continue }
            }
        }
    }

    @Test("@spec CHAT-5.32: The application shall show each message that waits in the queue of Codex on each device, also when it came from the terminal or another device.")
    func sameQueueEverywhere() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex), other = try await join(codex, in: folder.appendingPathComponent("other"))
            codex.begin("first")
            #expect(await eventually { chat.delivery("first") == .seen && other.delivery("first") == .seen })
            _ = await chat.send("later", later: true)
            #expect(await eventually { other.delivery("later") == .queued })
            #expect(await other.connection.perform(.edit(id: "later", text: "Changed")) == .accepted)
            #expect(await eventually { chat.message("later")?.text == "Changed" })
            let third = try await join(codex, in: folder.appendingPathComponent("third"))
            #expect(await eventually { third.message("later")?.text == "Changed" })
            #expect(await other.connection.perform(.takeBack(id: "later")) == .accepted)
            #expect(await eventually { chat.record("later") == nil && third.record("later") == nil })
        }
    }

    @Test func anEditKeepsWhatAnotherClientAttached() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            codex.begin("first")
            let input: [[String: Any]] = [
                ["type": "text", "text": "Look at $gone and $kept"], ["type": "image", "url": "https://example.com/a.png"], ["type": "localAudio", "path": "/x/a.wav"],
                ["type": "mention", "name": "gone", "path": "app://gone"], ["type": "mention", "name": "kept", "path": "app://kept"],
            ]
            let call: [String: Any] = ["id": 1, "method": "thread/queue/add", "params": ["clientUserMessageId": "theirs", "input": input] as [String: Any]]
            try await codex.client().send(String(decoding: JSONSerialization.data(withJSONObject: call), as: UTF8.self))
            #expect(await eventually { chat.delivery("theirs") == .queued })
            #expect(await chat.connection.perform(.edit(id: "theirs", text: "Only $kept")) == .accepted)
            let sent = try #require(codex.sent("thread/queue/update").last?["input"] as? [[String: Any]])
            #expect(sent.map { $0["type"] as? String } == ["text", "image", "localAudio", "mention"])
            #expect(sent.first?["text"] as? String == "Only $kept")
            #expect(sent[1]["url"] as? String == "https://example.com/a.png")
            #expect(sent.last?["name"] as? String == "kept")
        }
    }

    // MARK: Stop

    /// Codex works, one message waits in its queue, and one was given to the turn and is not read yet.
    private func stopped(_ codex: ScriptedCodex, _ chat: Watcher) async -> ConversationOutcome {
        codex.begin("first")
        #expect(await eventually { chat.delivery("first") == .seen })
        #expect(await chat.send("later", later: true) == .accepted)
        #expect(await chat.send("unread") == .accepted)
        return await chat.connection.perform(.stop)
    }

    @Test("@spec CHAT-5.33: When the user stops Codex in Chat, the application shall hold each message from Graftty that Codex did not read, and send none of them until the user does.")
    func stopHoldsWhatWaits() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            #expect(await stopped(codex, chat) == .accepted)
            #expect(await eventually { chat.ends == 1 && chat.delivery("unread") == .held(blocked: nil) })
            #expect(await eventually { chat.delivery("later") == .held(blocked: nil) })
            #expect(codex.queued.isEmpty)
            #expect(await chat.send("next") == .accepted)
            #expect(await eventually { chat.delivery("next") == .seen })
            codex.finishTurn()
            #expect(await eventually { chat.ends == 2 })
            try await Task.sleep(for: .milliseconds(100))
            #expect(codex.read == ["first", "next"])
            #expect(await chat.send("later", "Edited") == .accepted)
            #expect(await eventually { chat.delivery("later") == .seen })
            #expect(chat.message("later")?.text == "Edited")
            #expect(await chat.connection.perform(.takeBack(id: "unread")) == .accepted)
            #expect(await eventually { chat.record("unread") == nil })
            #expect(codex.read == ["first", "next", "later"])
            #expect(savedFile == nil)
        }
    }

    @Test("@spec CHAT-5.34: When Graftty starts again after the user stopped Codex, the application shall show the held messages and send each one only when the user does.")
    func heldMessagesSurviveARestart() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            _ = await stopped(codex, chat)
            #expect(await eventually { chat.ends == 1 })
            await chat.connection.stop()
            let again = try await join(codex)
            #expect(await eventually { again.delivery("later") == .held(blocked: nil) && again.delivery("unread") == .held(blocked: nil) })
            #expect(codex.read == ["first"])
            #expect(await again.send("later") == .accepted)
            #expect(await again.send("later") == .accepted)
            #expect(await eventually { again.delivery("later") == .seen })
            codex.finishTurn()
            #expect(await eventually { again.ends >= 1 })
            #expect(codex.read == ["first", "later"])
            #expect(await again.connection.perform(.takeBack(id: "unread")) == .accepted)
            #expect(savedFile == nil)
        }
    }

    @Test("@spec CHAT-5.35: If Graftty ends after it saved a held message and before Codex removed it from its queue, then the application shall remove it when it starts again and send it one time at most.")
    func restartBetweenSaveAndRemoval() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex, patience: .milliseconds(300))
            codex.ignore("thread/queue/delete")
            _ = await stopped(codex, chat)
            await chat.connection.stop()
            #expect(codex.queued == ["later"])
            #expect(savedFile?.contains("later") == true)
            codex.ignore()
            let again = try await join(codex)
            #expect(await eventually { codex.queued.isEmpty })
            #expect(await eventually { again.delivery("later") == .held(blocked: nil) })
            #expect(await again.send("later") == .accepted)
            #expect(await eventually { again.delivery("later") == .seen })
            codex.finishTurn()
            #expect(codex.read == ["first", "later"])
        }
    }

    @Test func aHeldMessageThatCodexReadMeanwhileIsNotSentAgain() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex, patience: .milliseconds(300))
            codex.ignore("thread/queue/delete")
            _ = await stopped(codex, chat)
            await chat.connection.stop()
            codex.begin("terminal")
            codex.finishTurn()
            codex.finishTurn()
            codex.ignore()
            let again = try await join(codex)
            #expect(await eventually { again.delivery("later") == .seen })
            #expect(await again.send("later") == .accepted)
            #expect(codex.read == ["first", "terminal", "later"])
            #expect(savedFile?.contains("later") != true)
        }
    }

    @Test("@spec CHAT-5.36: If Codex did not confirm that it removed a held message, then the application shall not send that message until Codex responds.")
    func sendWaitsForRemoval() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex, patience: .milliseconds(200))
            codex.ignore("thread/queue/delete")
            _ = await stopped(codex, chat)
            #expect(await chat.send("later") == .refused("Codex is not responding. Try again."))
            #expect(await eventually { chat.delivery("later") == .held(blocked: nil) })
            codex.ignore()
            #expect(await chat.send("later") == .accepted)
            #expect(await eventually { chat.delivery("later") == .seen })
            codex.finishTurn()
            #expect(codex.read == ["first", "later"])
        }
    }

    @Test func aMessageThatJoinsTheQueueDuringStopIsHeld() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            codex.begin("first")
            #expect(await eventually { chat.delivery("first") == .seen })
            codex.hold("thread/queue/add")
            async let send = chat.send("later", later: true)
            #expect(await eventually { !codex.sent("thread/queue/add").isEmpty })
            #expect(await chat.connection.perform(.stop) == .accepted)
            codex.release("thread/queue/add")
            #expect(await send == .accepted)
            #expect(await eventually { codex.queued.isEmpty })
            #expect(await eventually { chat.delivery("later") == .held(blocked: nil) })
            #expect(savedFile?.contains("later") == true)
        }
    }

    @Test func aMessageThatCodexDidNotReadBeforeStopIsHeld() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            codex.shortenFirst()
            #expect(await chat.send("one") == .accepted)
            #expect(await eventually { chat.delivery("one") == .sending })
            #expect(await chat.connection.perform(.stop) == .accepted)
            #expect(await eventually { chat.delivery("one") == .held(blocked: nil) })
            #expect(savedFile?.contains("one") == true)
            #expect(codex.read.isEmpty)
        }
    }

    @Test func aMessageThatShowsAsSentCanBeSentAgainAfterStop() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            codex.begin("first")
            #expect(await eventually { chat.delivery("first") == .seen })
            #expect(await chat.send("now") == .accepted)
            #expect(await eventually { chat.shown("now") == .sent })
            #expect(await chat.connection.perform(.stop) == .accepted)
            #expect(await eventually { chat.shown("now") == .held(blocked: nil) })
        }
    }

    @Test func aMessageThatCodexTookAndDidNotReadStaysAndIsHeldByStop() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            codex.begin("first")
            #expect(await eventually { chat.delivery("first") == .seen })
            #expect(await chat.send("later", later: true) == .accepted)
            codex.shortenFirst()
            codex.finishTurn()
            #expect(codex.queued.isEmpty)
            try await Task.sleep(for: .milliseconds(1500))
            #expect(chat.delivery("later") == .queued)
            #expect(await chat.connection.perform(.stop) == .accepted)
            #expect(await eventually { chat.delivery("later") == .held(blocked: nil) })
            #expect(savedFile?.contains("later") == true)
        }
    }

    @Test func aMessageWhoseTurnEndsBeforeTheReplyStaysHeld() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            codex.begin("first")
            #expect(await eventually { chat.delivery("first") == .seen })
            codex.after("turn/steer") { codex.stopInTerminal() }
            #expect(await chat.send("now") == .accepted)
            #expect(await eventually { chat.ends == 1 })
            #expect(await eventually { chat.shown("now") == .held(blocked: nil) })
            #expect(savedFile?.contains("now") == true)
        }
    }

    @Test func stopHoldsWhatIsStillBeingSent() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            codex.begin("first")
            #expect(await eventually { chat.delivery("first") == .seen })
            codex.hold("turn/steer")
            async let one = chat.send("one")
            #expect(await eventually { !codex.sent("turn/steer").isEmpty })
            async let two = chat.send("two")
            try await Task.sleep(for: .milliseconds(50))
            #expect(await chat.connection.perform(.stop) == .accepted)
            codex.release("turn/steer")
            #expect(await one == .accepted)
            #expect(await two == .accepted)
            #expect(await eventually { chat.delivery("one") == .held(blocked: nil) })
            #expect(await eventually { chat.delivery("two") == .held(blocked: nil) })
            #expect(codex.sent("turn/start").isEmpty)
            #expect(codex.read == ["first"])
        }
    }

    @Test func heldMessagesKeepTheirOrder() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex), ids = (0..<6).map { "message-\($0)" }
            codex.begin("first")
            #expect(await eventually { chat.delivery("first") == .seen })
            for id in ids { #expect(await chat.send(id) == .accepted) }
            #expect(await chat.connection.perform(.stop) == .accepted)
            #expect(await eventually { ids.allSatisfy { chat.delivery($0) == .held(blocked: nil) } })
            let held = chat.all.compactMap { event -> String? in
                guard case .record(let record) = event, case .message(let message) = record.body, message.delivery == .held(blocked: nil) else { return nil }
                return record.id
            }
            #expect(held == ids)
        }
    }

    @Test func messagesFromTheTerminalStayInTheQueueAfterStop() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex), other = try await join(codex, in: folder.appendingPathComponent("other"))
            codex.begin("first")
            #expect(await eventually { other.delivery("first") == .seen })
            _ = await other.send("theirs", later: true)
            #expect(await eventually { chat.delivery("theirs") == .queued })
            _ = await chat.connection.perform(.stop)
            #expect(codex.queued == ["theirs"])
            #expect(chat.delivery("theirs") == .queued)
        }
    }

    // MARK: Requests

    @Test("@spec CHAT-5.37: When another device opens a Codex conversation that waits for an answer, the application shall show the same request there, and accept the answer after the first device left.")
    func lateDeviceAnswers() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            codex.begin("first")
            codex.ask(7, "item/commandExecution/requestApproval", ["itemId": "c", "command": "ls", "availableDecisions": ["accept", "cancel"]])
            #expect(await eventually { chat.ask("turn-1-ask-7")?.state == .open })
            let late = try await join(codex, in: folder.appendingPathComponent("late"))
            #expect(await eventually { late.ask("turn-1-ask-7")?.state == .open })
            await chat.connection.stop()
            let answer = ConversationCommand.answer(askID: "turn-1-ask-7", answerID: "x", decision: .accept, mode: nil, note: nil)
            #expect(await late.connection.perform(answer) == .accepted)
            #expect(codex.results.count == 1)
            #expect(codex.results.first?["id"] as? Int == 7)
            #expect((codex.results.first?["result"] as? [String: String]) == ["decision": "accept"])
            guard case .refused = await late.connection.perform(answer) else { return #expect(Bool(false)) }
            #expect(codex.results.count == 1)
        }
    }

    @Test("@spec CHAT-5.38: When the user declines a request of Codex with a note, the application shall give Codex the note as a message.")
    func declineWithNote() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            codex.begin("first")
            codex.ask(1, "item/commandExecution/requestApproval", ["itemId": "c", "command": "ls"])
            #expect(await eventually { chat.ask("turn-1-ask-1") != nil })
            let answer = ConversationCommand.answer(askID: "turn-1-ask-1", answerID: "note", decision: .decline, mode: nil, note: "Use find")
            #expect(await chat.connection.perform(answer) == .accepted)
            codex.readSteered()
            #expect(await eventually { chat.delivery("note") == .seen })
            #expect(chat.message("note")?.text == "Use find")
        }
    }

    @Test func anAnswerFromChatIsShownAsItsOwn() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            codex.begin("first")
            codex.ask(1, "item/commandExecution/requestApproval", ["itemId": "c", "command": "ls"])
            #expect(await eventually { chat.ask("turn-1-ask-1") != nil })
            codex.letAnswersTake(.milliseconds(100))
            #expect(await chat.connection.perform(.answer(askID: "turn-1-ask-1", answerID: "x", decision: .accept, mode: nil, note: nil)) == .accepted)
            codex.push("thread/status/changed", ["status": ["type": "active"]])
            codex.item(["type": "agentMessage", "id": "a", "text": "Hi."])
            #expect(await eventually { chat.message("a") != nil })
            #expect(chat.ask("turn-1-ask-1")?.state == .answered(summary: "Allowed"))
        }
    }

    @Test func aNoteThatCannotReachAnAgentIsNotLost() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            codex.begin("first")
            codex.item(["type": "collabAgentToolCall", "id": "s", "tool": "spawnAgent", "status": "completed", "prompt": "Count", "receiverThreadIds": ["child"]])
            #expect(await eventually { chat.record("child-task") != nil })
            codex.ask(3, "item/commandExecution/requestApproval", ["threadId": "child", "turnId": "ct", "itemId": "c", "command": "ls"])
            #expect(await eventually { chat.ask("ct-ask-3") != nil })
            func decline(_ note: String?) async -> ConversationOutcome {
                await chat.connection.perform(.answer(askID: "ct-ask-3", answerID: "x", decision: .decline, mode: nil, note: note))
            }
            let withNote = await decline("Use find")
            #expect(withNote != .accepted)
            #expect(codex.results.isEmpty)
            #expect(await decline(nil) == .accepted)
            #expect(codex.results.count == 1)
        }
    }

    // MARK: Settings, tasks and details

    @Test("@spec CHAT-5.39: When the user changes the model, the effort or the permission mode in Chat, the application shall change it in Codex, and refuse a mode that Chat does not offer.")
    func changesSettings() async throws {
        try await withFolder {
            let codex = ScriptedCodex()
            codex.reply(to: "model/list", ["data": [["model": "m", "displayName": "M", "description": "Fast."]]])
            let chat = try await join(codex)
            #expect(await eventually { chat.settings?.models == [.init(id: "m", label: "M", about: "Fast.")] })
            for command in [ConversationCommand.setModel("n"), .setEffort("low"), .setMode(":read-only"), .setMode("plan")] {
                #expect(await chat.connection.perform(command) == .accepted)
            }
            let sent = codex.sent("thread/settings/update")
            try #require(sent.count == 4)
            #expect(sent[0]["model"] as? String == "n")
            #expect(sent[1]["effort"] as? String == "low")
            #expect(sent[2]["permissions"] as? String == ":read-only")
            #expect((sent[3]["collaborationMode"] as? [String: Any])?["mode"] as? String == "plan")
            guard case .refused = await chat.connection.perform(.setMode(CodexConversationProtocol.fullAccess)) else { return #expect(Bool(false)) }
            #expect(codex.sent("thread/settings/update").count == 4)
        }
    }

    @Test("@spec CHAT-5.43: When the user picks a permission mode that needs approvals while Codex is set to never ask, the application shall also set Codex to ask, and otherwise leave unchanged when it asks.")
    func aModeThatNeedsApprovalMakesCodexAsk() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            for policy in ["untrusted", "never"] {
                codex.push("thread/settings/updated", ["threadSettings": ["model": policy, "approvalPolicy": policy]])
                #expect(await eventually { chat.settings?.model == policy })
                for mode in [":read-only", "plan"] { #expect(await chat.connection.perform(.setMode(mode)) == .accepted) }
            }
            #expect(codex.sent("thread/settings/update").map { $0["approvalPolicy"] as? String } == [nil, nil, "on-request", nil])
        }
    }

    @Test func aModelWithoutTheEffortGetsItsOwn() async throws {
        try await withFolder {
            let codex = ScriptedCodex()
            codex.reply(to: "model/list", ["data": [("large", ["low", "max"]), ("small", ["low", "medium"])].map { name, efforts in
                ["model": name, "displayName": name, "defaultReasoningEffort": efforts[efforts.count - 1], "supportedReasoningEfforts": efforts.map { ["reasoningEffort": $0] }] as [String: Any]
            }])
            let chat = try await join(codex)
            codex.push("thread/settings/updated", ["threadSettings": ["model": "large", "effort": "max"]])
            #expect(await eventually { chat.settings?.effort == "max" && chat.settings?.models.count == 2 })
            for model in ["small", "large"] { #expect(await chat.connection.perform(.setModel(model)) == .accepted) }
            #expect(codex.sent("thread/settings/update").map { $0["model"] as? String } == ["small", "large"])
            #expect(codex.sent("thread/settings/update").map { $0["effort"] as? String } == ["medium", nil])
        }
    }

    @Test("@spec CHAT-5.40: When the user stops a command of Codex that runs in the background, the application shall stop only that command.")
    func stopsOneTask() async throws {
        try await withFolder {
            let codex = ScriptedCodex()
            codex.reply(to: "thread/backgroundTerminals/list", ["data": [["itemId": "other", "processId": "1"], ["itemId": "c", "processId": "2"]]])
            let chat = try await join(codex)
            codex.begin("first")
            codex.item(["type": "commandExecution", "id": "c", "command": "sleep 60", "status": "inProgress"], done: false)
            codex.finishTurn()
            #expect(await eventually { chat.record("c-task") != nil })
            codex.reply(to: "thread/backgroundTerminals/terminate", ["terminated": true])
            #expect(await chat.connection.perform(.stopTask(id: "c-task")) == .accepted)
            #expect(codex.sent("thread/backgroundTerminals/terminate").map { $0["processId"] as? String } == ["2"])
        }
    }

    @Test("@spec CHAT-5.41: When a device asks for the whole output of a step, the application shall read it from Codex from the requested byte.")
    func details() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            codex.begin("first")
            let item: [String: Any] = ["type": "commandExecution", "id": "c", "command": "ls", "status": "completed", "exitCode": 0, "aggregatedOutput": "abcdef"]
            codex.item(item)
            #expect(await eventually { chat.record("c") != nil })
            codex.reply(to: "thread/items/read", ["data": [["turnId": "turn-1", "item": item] as [String: Any]]])
            #expect(await chat.connection.detail("c", offset: 0) == Data("abcdef".utf8))
            #expect(await chat.connection.detail("c", offset: 4) == Data("ef".utf8))
            #expect(await chat.connection.detail("none", offset: 0) == nil)
        }
    }

    @Test("@spec CHAT-5.42: When an agent that Codex started is found, the application shall join its conversation so that its requests reach Chat.")
    func followsSubagents() async throws {
        try await withFolder {
            let codex = ScriptedCodex(), chat = try await join(codex)
            codex.begin("first")
            codex.item(["type": "collabAgentToolCall", "id": "s", "tool": "spawnAgent", "status": "completed", "prompt": "Count", "receiverThreadIds": ["child"],
                        "agentsStates": ["child": ["status": "running"]]])
            #expect(await eventually { codex.sent("thread/resume").contains { $0["threadId"] as? String == "child" } })
            codex.ask(3, "item/commandExecution/requestApproval", ["threadId": "child", "turnId": "ct", "itemId": "c", "command": "ls"])
            #expect(await eventually { chat.ask("ct-ask-3") != nil })
            #expect(chat.record("ct-ask-3")?.actor == .subagent(id: "child", name: "Count"))
        }
    }

    @Test func onlyAgentsThatCodexStillHasAreJoined() async throws {
        try await withFolder {
            let codex = ScriptedCodex()
            codex.begin("first")
            codex.item(["type": "collabAgentToolCall", "id": "s", "tool": "spawnAgent", "status": "completed", "prompt": "Count", "receiverThreadIds": ["gone"],
                        "agentsStates": ["gone": ["status": "running"]]])
            codex.reply(to: "thread/loaded/list", ["data": [ScriptedCodex.thread]])
            codex.hold("model/list")
            let chat = try await join(codex)
            codex.item(["type": "agentMessage", "id": "a", "text": "Hi."])
            #expect(await eventually { chat.message("a") != nil })
            codex.release("model/list")
            #expect(await eventually { chat.record("gone-task")?.body == .task(.init(name: "Count", isRunning: false)) })
            #expect(codex.sent("thread/resume").compactMap { $0["threadId"] as? String } == [ScriptedCodex.thread])
        }
    }

    @Test func aCommandThatRanBeforeChatOpenedCanBeStopped() async throws {
        try await withFolder {
            let codex = ScriptedCodex()
            codex.begin("first")
            codex.finishTurn()
            codex.reply(to: "thread/backgroundTerminals/list", ["data": [["itemId": "old", "processId": "9", "command": "/bin/zsh -lc 'npm run dev'"]]])
            codex.reply(to: "thread/backgroundTerminals/terminate", ["terminated": true])
            let chat = try await join(codex)
            #expect(await eventually { chat.record("old-task")?.body == .task(.init(name: "npm run dev", isRunning: true, canStop: true)) })
            #expect(await chat.connection.perform(.stopTask(id: "old-task")) == .accepted)
            #expect(codex.sent("thread/backgroundTerminals/terminate").map { $0["processId"] as? String } == ["9"])
            codex.push("item/completed", ["turnId": "turn-1", "item": ["type": "commandExecution", "id": "old", "command": "npm run dev", "status": "failed", "exitCode": 1] as [String: Any]])
            #expect(await eventually { chat.record("old-task")?.body == .task(.init(name: "npm run dev", isRunning: false, exitStatus: 1)) })
        }
    }
}
