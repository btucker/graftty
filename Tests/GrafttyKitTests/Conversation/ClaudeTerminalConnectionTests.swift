import Foundation
@testable import GrafttyKit
import GrafttyProtocol
import GrafttyTestSupport
import Testing

/// A made-up Claude in a made-up terminal: what it saves, its status, and its input box.
final class TerminalClaude: @unchecked Sendable {
    typealias JSON = [String: Any]

    static let sessionID = "99999999-9999-4999-8999-999999999999"
    static let paneSession = "graftty-made-up"

    let folder: URL
    let registry = ClaudeChatPermissionRegistry(isAlive: { _ in true })
    private let lock = NSLock()
    private var box = ""
    private var faint: String?
    private var written: [String] = []
    private var status = ClaudeSessionStatus(pid: 501, sessionID: TerminalClaude.sessionID, status: .idle)
    private var isAlive = true
    private var onStatusRead: (@Sendable (TerminalClaude) -> Void)?
    private var onReturn: (@Sendable () async -> Void)?
    /// What Claude does with a submitted message.
    private var onSubmit: @Sendable (TerminalClaude, String) -> Void = { claude, text in
        claude.set(.busy)
        try? claude.save([claude.asked(UUID().uuidString, text)])
    }

    init() throws {
        folder = try makeTempDir(prefix: "claude-terminal")
        try Data().write(to: transcript)
    }

    var transcript: URL { folder.appendingPathComponent("\(Self.sessionID).jsonl") }
    var typed: [String] { lock.withLock { written } }
    var draft: String { lock.withLock { box } }

    func set(_ new: ClaudeSessionStatus.Status, session: String = TerminalClaude.sessionID) {
        lock.withLock { status = .init(pid: 501, sessionID: session, status: new, startedAt: Date(timeIntervalSince1970: 0)) }
    }
    func exit() { lock.withLock { isAlive = false } }
    func type(_ text: String) { lock.withLock { box = text } }
    func suggest(_ text: String?) { lock.withLock { faint = text } }
    func whenSubmitted(_ action: @escaping @Sendable (TerminalClaude, String) -> Void) { lock.withLock { onSubmit = action } }

    /// Runs once, just before Graftty's next look at the status.
    func beforeNextStatus(_ action: @escaping @Sendable (TerminalClaude) -> Void) { lock.withLock { onStatusRead = action } }

    /// Runs once, when Graftty presses Return and before Claude gets it.
    func beforeReturn(_ action: @escaping @Sendable () async -> Void) { lock.withLock { onReturn = action } }

    private func type(byGraftty text: String) async {
        if text == "\r" {
            let action = lock.withLock {
                defer { onReturn = nil }
                return onReturn
            }
            await action?()
        }
        receive(text)
    }

    private func readStatus() -> ClaudeSessionStatus {
        let action = lock.withLock {
            defer { onStatusRead = nil }
            return onStatusRead
        }
        action?(self)
        return lock.withLock { status }
    }

    private var screen: String {
        lock.withLock {
            let rule = String(repeating: "─", count: 120)
            let text = box.isEmpty ? faint.map { "\u{1B}[2m\($0)\u{1B}[0m" } ?? "" : box.replacingOccurrences(of: "\n", with: "\n  ")
            return "\(rule)\n❯\u{A0}\(text)\n\(rule)\n"
        }
    }

    private func receive(_ text: String) {
        let submitted: (String, @Sendable (TerminalClaude, String) -> Void)? = lock.withLock {
            written.append(text)
            if text == "\r" {
                defer { box = "" }
                return (box, onSubmit)
            }
            if text.contains("\u{1B}[200~") {
                box += text.replacingOccurrences(of: "\u{1B}[200~", with: "").replacingOccurrences(of: "\u{1B}[201~", with: "")
            }
            return nil
        }
        if let (text, action) = submitted { action(self, text) }
    }

    func save(_ rows: [JSON]) throws {
        let handle = try FileHandle(forWritingTo: transcript)
        defer { try? handle.close() }
        try handle.seekToEnd()
        for row in rows { try handle.write(contentsOf: JSONSerialization.data(withJSONObject: row, options: .sortedKeys) + [10]) }
    }

    func asked(_ id: String, _ text: String, after parent: String? = nil) -> JSON {
        var row: JSON = ["type": "user", "uuid": id, "cwd": "/work", "message": ["role": "user", "content": text]]
        row["parentUuid"] = parent
        return row
    }
    func wrote(_ id: String, _ text: String) -> JSON { said(id, ["type": "text", "text": text]) }
    func uses(_ id: String, _ tool: String, _ input: JSON) -> JSON { said(id, ["type": "tool_use", "id": "call-\(id)", "name": tool, "input": input]) }
    func returned(_ id: String, _ text: String, _ more: JSON = [:]) -> JSON {
        ["type": "user", "uuid": "result-\(id)", "message": ["role": "user", "content": [
            ["type": "tool_result", "tool_use_id": "call-\(id)", "content": text]]]].merging(more) { $1 }
    }
    private func said(_ id: String, _ block: JSON) -> JSON {
        ["type": "assistant", "uuid": "row-\(id)", "message": ["id": id, "role": "assistant", "model": "claude-made-up", "content": [block]]]
    }

    /// Runs Graftty's real permission hook on a tool call, up to its registration.
    func hook(_ request: String, _ tool: String, _ input: JSON, subagent: String? = nil, pane: String = TerminalClaude.paneSession,
              isOld: Bool = false) async throws {
        var payload: JSON = ["session_id": Self.sessionID, "tool_name": tool, "tool_input": input]
        payload["agent_id"] = subagent
        var registered = try #require(ClaudeChatPermissionHook.request(
            payload: payload, paneSessionName: pane, hookPID: 9, requestID: request, secret: "s"))
        if isOld {
            registered.wholeInput = nil
            registered.toolCallKey = nil
        }
        _ = await registry.register(registered)
    }

    func connect(runInChat: @escaping @Sendable () async -> ConversationOutcome = { .accepted }) throws -> ClaudeTerminalConnection {
        try ClaudeTerminalConnection(
            binding: .init(agentID: "a", assignmentID: "b", conversationID: Self.sessionID),
            target: .init(sessionID: Self.sessionID, transcriptURL: transcript, sessionsDirectory: folder, paneSessionName: Self.paneSession, pid: 501),
            pane: .init(readScreen: { self.screen }, send: { await self.type(byGraftty: $0) }), registry: registry, stateDirectory: folder,
            runInChat: runInChat, tickInterval: nil, sleep: { _ in },
            readStatus: { self.readStatus() }, isAlive: { _ in self.lock.withLock { self.isAlive } })
    }
}

/// What a device shows of a connection's events.
final class TerminalViewer: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [ConversationEvent] = []
    private var end = false
    private let finished: Task<Void, Never>

    init(_ events: AsyncStream<ConversationEvent>) {
        let sink = MutableBox<@Sendable (ConversationEvent?) -> Void>({ _ in })
        let (ready, start) = AsyncStream<Void>.makeStream()
        finished = Task {
            for await _ in ready { break }
            for await event in events { sink.value(event) }
            sink.value(nil)
        }
        sink.value = { [weak self] event in
            guard let self else { return }
            self.lock.withLock { if let event { self.all.append(event) } else { self.end = true } }
        }
        start.yield()
        start.finish()
    }

    var events: [ConversationEvent] { lock.withLock { all } }
    var isFinished: Bool { lock.withLock { end } }
    func finish() async { await finished.value }

    var records: [ConversationRecord] { events.compactMap { if case .record(let record) = $0 { record } else { nil } } }
    var settings: ConversationSettings? { events.reversed().lazy.compactMap { if case .settings(let settings) = $0 { settings } else { nil } }.first }
    var endReasons: [String] { events.compactMap { if case .ended(let reason) = $0 { reason } else { nil } } }
    var view: ConversationView {
        var deriver = ConversationDeriver()
        _ = deriver.apply(events)
        return deriver.view
    }
    func latest(_ id: String) -> ConversationBody? { records.last { $0.id == id }?.body }
    func ask(_ id: String) -> ConversationAsk? { if case .ask(let ask)? = latest(id) { ask } else { nil } }
    /// What a device lets the user see and answer.
    var openAsks: [ConversationAsk] {
        view.requests.flatMap(\.rows).compactMap { row in
            if case .ask(let record) = row.content, case .ask(let ask) = record.body, ask.state == .open { ask } else { nil }
        }
    }
    func deliveries(_ id: String) -> [ConversationMessage.Delivery?] {
        records.filter { $0.id == id }.map { if case .message(let message) = $0.body { message.delivery } else { nil } }
    }
    func texts(from actor: ConversationActor) -> [String] {
        records.filter { $0.actor == actor }.compactMap { if case .message(let message) = $0.body { message.text } else { nil } }
    }
}

@Suite("Claude in its terminal", .timeLimit(.minutes(2)))
struct ClaudeTerminalConnectionTests {
    private let claude: TerminalClaude
    private let a = "11111111-1111-4111-8111-111111111111", b = "22222222-2222-4222-8222-222222222222"

    init() throws { claude = try TerminalClaude() }

    /// The connection handles everything before its stream is read, so `look` waits for the reader with an event of its own.
    private func look(_ connection: ClaudeTerminalConnection, _ viewer: TerminalViewer, times: Int = 1) async throws {
        for _ in 0..<times { await connection.tick() }
        try await settle(connection, viewer)
    }

    private func settle(_ connection: ClaudeTerminalConnection, _ viewer: TerminalViewer) async throws {
        let count = await connection.reported
        while viewer.events.count < count { try await Task.sleep(for: .milliseconds(1)) }
    }

    /// A connection that stays open would never end the viewer's stream, and that wait can't be cancelled.
    private func expectDisconnected(_ connection: ClaudeTerminalConnection, _ viewer: TerminalViewer) async {
        if await connection.isLive {
            Issue.record("The connection stayed open.")
            await connection.stop()
        }
        await viewer.finish()
    }

    private func open(_ connection: ClaudeTerminalConnection) async throws -> TerminalViewer {
        let viewer = TerminalViewer(try await connection.start())
        try await look(connection, viewer)
        return viewer
    }

    private func send(_ connection: ClaudeTerminalConnection, _ id: String, _ text: String, files: [AgentChatDocument] = [],
                      afterThisTurn: Bool = false) async -> ConversationOutcome {
        await connection.perform(.send(id: id, text: text, files: files, images: [], afterThisTurn: afterThisTurn))
    }

    private func answer(_ connection: ClaudeTerminalConnection, _ id: String, _ decision: AgentChatDecision, note: String? = nil) async -> ConversationOutcome {
        await connection.perform(.answer(askID: id, answerID: "x", decision: decision, mode: nil, note: note))
    }

    // MARK: Opening

    @Test("@spec CHAT-10.1: When a device opens a Claude that the user started in a shell, the application shall show what Claude saved and follow what it does next, without a permission hook.")
    func aClaudeFromAShellOpens() async throws {
        try claude.save([claude.asked("p1", "Hello"), claude.wrote("m1", "Hi.")])
        let connection = try claude.connect(), viewer = try await open(connection)
        #expect(viewer.events.filter { $0 == .historyLoaded }.count == 1)
        #expect(viewer.texts(from: .agent) == ["Hi."])
        #expect(viewer.latest("p1-ended") == .turn(.ended(.completed)))
        #expect(viewer.settings?.model == "claude-made-up")

        claude.set(.busy)
        try claude.save([claude.asked("p2", "Go on"), claude.uses("m2", "Bash", ["command": "touch a"])])
        try await look(connection, viewer)
        #expect(viewer.latest("p2-started") == .turn(.started))
        #expect(viewer.latest("p2-ended") == nil)
        try claude.save([claude.returned("m2", ""), claude.wrote("m3", "Done.")])
        try await look(connection, viewer)
        #expect(viewer.latest("p2-ended") == nil)
        claude.set(.idle)
        try await look(connection, viewer)
        #expect(viewer.latest("p2-ended") == .turn(.ended(.completed)))
        #expect(viewer.view.requests.map(\.id) == ["p1", "p2"])
        await connection.stop()
    }

    @Test("@spec CHAT-10.2: When a device opens a Claude whose permission hook is from an older Graftty, the application shall let the user answer a request only if Claude's saved call proves its whole input.")
    func aClaudeThatRanAtAnUpdateOpens() async throws {
        claude.set(.waiting)
        try claude.save([claude.asked("p1", "Hello"), claude.uses("m1", "Bash", ["command": "touch a", "timeout": 5])])
        try await claude.hook("r1", "Bash", ["command": "touch a", "timeout": 5], isOld: true)
        try await claude.hook("r2", "Write", ["file_path": "/work/b", "content": "b"], isOld: true)
        let connection = try claude.connect(), viewer = try await open(connection)
        #expect(viewer.ask("m1:0-approval")?.answerableInChat == true)
        let unproven = try #require(viewer.records.last { if case .ask = $0.body { $0.id != "m1:0-approval" } else { false } })
        #expect(viewer.ask(unproven.id)?.answerableInChat == false)
        #expect(await answer(connection, unproven.id, .accept) != .accepted)
        #expect(await answer(connection, "m1:0-approval", .accept) == .accepted)
        #expect(await claude.registry.poll(requestID: "r1", secret: "s") == .allow)
        await connection.stop()
    }

    @Test func aClaudeThatIsGoneDoesNotOpen() async throws {
        claude.exit()
        let connection = try claude.connect()
        await #expect(throws: ClaudeChatError.self) { _ = try await connection.start() }
        #expect(await send(connection, a, "Hello") == .refused("Chat is no longer connected to this agent."))
    }

    @Test func aMessageCanBeSentAsSoonAsTheConnectionStarted() async throws {
        try claude.save((1...500).flatMap { [claude.asked("p\($0)", "Hello"), claude.wrote("m\($0)", "Hi.")] })
        let connection = try claude.connect()
        _ = try await connection.start()
        #expect(await send(connection, a, "Hello") == .accepted)
        await connection.stop()
    }

    @Test func aTurnWithoutItsLastRowsEndsOnlyAtASecondLook() async throws {
        let connection = try claude.connect(), viewer = try await open(connection)
        try claude.save([claude.asked("p1", "Hello"), claude.uses("m1", "Bash", ["command": "ls"])])
        try await look(connection, viewer)
        #expect(viewer.latest("p1-ended") == nil)
        try await look(connection, viewer)
        #expect(viewer.latest("p1-ended") == .turn(.ended(.cutOff)))
        await connection.stop()
    }

    @Test func rowsThatComeJustBeforeClaudeIsIdleBelongToItsTurn() async throws {
        claude.set(.busy)
        try claude.save([claude.asked("p1", "Hello"), claude.wrote("m1", "Looking.")])
        let connection = try claude.connect(), viewer = try await open(connection)
        claude.beforeNextStatus { claude in
            try? claude.save([claude.uses("m2", "Bash", ["command": "ls"]), claude.returned("m2", "a"), claude.wrote("m3", "Done.")])
            claude.set(.idle)
        }
        try await look(connection, viewer, times: 2)
        #expect(viewer.view.requests.map(\.id) == ["p1"])
        #expect(viewer.records.last?.id == "p1-ended")
        await connection.stop()
    }

    // MARK: Capabilities

    @Test("@spec CHAT-10.3: While Claude runs in its terminal, the application shall report only Stop and Run in Chat as its capabilities, and refuse every command that needs Claude to run in Chat.")
    func onlyWhatWorksIsOffered() async throws {
        let moves = MutableBox(0)
        let connection = try claude.connect { moves.withValue { $0 += 1 }; return .accepted }
        let viewer = try await open(connection)
        #expect(viewer.settings?.capabilities == ["stop", "runInChat"])
        for command: ConversationCommand in [.setModel("x"), .setEffort("high"), .setMode("plan"), .stopTask(id: "t"), .forceStop,
                                             .continueAfterLimit(true), .openInTerminal(.whenIdle)] {
            #expect(await connection.perform(command) == .refused("This works only when Claude runs in Chat."))
        }
        #expect(claude.typed.isEmpty)
        #expect(await connection.perform(.runInChat) == .accepted)
        #expect(moves.value == 1)
        await connection.stop()
    }

    // MARK: Suggestions

    @Test("@spec CHAT-10.4: While Claude is idle in its terminal, the application shall offer the faint text in Claude's input box as the suggestion, and never text that the user typed there, Claude's own example, or a suggestion that Claude cut to fit its box.")
    func faintTextIsTheSuggestion() async throws {
        try claude.save([claude.asked("p1", "Hello"), claude.wrote("m1", "Hi.")])
        claude.suggest(#"Try "how does <filepath> work?""#)
        let connection = try claude.connect(), viewer = try await open(connection)
        #expect(viewer.settings?.suggestion == nil)
        claude.suggest("run the tests")
        try await look(connection, viewer)
        #expect(viewer.settings?.suggestion == .init(text: "run the tests", turnID: "p1"))
        claude.type("my own words")
        try await look(connection, viewer)
        #expect(viewer.settings?.suggestion == nil)
        claude.type("")
        try await look(connection, viewer)
        #expect(viewer.settings?.suggestion?.text == "run the tests")
        claude.suggest("commit src and test, then open …")
        try await look(connection, viewer)
        #expect(viewer.settings?.suggestion == nil)
        claude.suggest("run the tests")
        try await look(connection, viewer)
        #expect(viewer.settings?.suggestion?.text == "run the tests")
        claude.set(.busy)
        try claude.save([claude.asked("p2", "Go on")])
        try await look(connection, viewer)
        #expect(viewer.settings?.suggestion == nil)
        await connection.stop()
    }

    @Test(arguments: ["Press up to edit queued messages, Enter to send them now", "Message @reviewer…", "Taking your message back…",
                      "Type /ship to have Claude push your change, review it and watch it",
                      "Type /steward to have Claude watch your pull request and fix what comes up"])
    func claudesHintsAreNotSuggestions(hint: String) async throws {
        try claude.save([claude.asked("p1", "Hello"), claude.wrote("m1", "Hi.")])
        claude.suggest(hint)
        let connection = try claude.connect(), viewer = try await open(connection)
        #expect(viewer.settings?.suggestion == nil)
        await connection.stop()
    }

    // MARK: Messages

    @Test("@spec CHAT-10.5: When the user sends a message to an idle Claude in its terminal, the application shall type it into the empty input box and show it under its own ID once Claude has saved it, also after the conversation opens again.")
    func aMessageIsTyped() async throws {
        let connection = try claude.connect(), viewer = try await open(connection)
        #expect(await send(connection, a, "Hello") == .accepted)
        #expect(claude.typed == ["\u{1B}[200~Hello\u{1B}[201~", "\r"])
        try await look(connection, viewer)
        #expect(viewer.deliveries(a).last == .seen)
        #expect(viewer.view.requests.map(\.id) == [a])
        #expect(await send(connection, a, "Hello") == .accepted)
        #expect(claude.typed.count == 2)
        await connection.stop()

        let again = try claude.connect(), later = try await open(again)
        #expect(later.view.requests.map(\.id) == [a])
        #expect(await send(again, a, "Hello") == .accepted)
        #expect(claude.typed.count == 2)
        await again.stop()
    }

    @Test("@spec CHAT-10.6: If Claude's input box has text that the user has not sent, then the application shall refuse a message from Chat and leave that text alone.")
    func unsentTextStays() async throws {
        let connection = try claude.connect()
        _ = try await open(connection)
        claude.type("half a thought")
        #expect(await send(connection, a, "Hello") == .refused("Claude's input box in the terminal has text that wasn't sent. Send it or clear it first."))
        #expect(claude.draft == "half a thought")
        #expect(claude.typed.isEmpty)
        claude.type("")
        #expect(await send(connection, a, "Hello") == .accepted)
        await connection.stop()
    }

    @Test(arguments: ["/clear", "  /model", "!rm a"])
    func commandsAreNotTyped(text: String) async throws {
        let connection = try claude.connect()
        _ = try await open(connection)
        #expect(await send(connection, a, text) == .refused("Type a command that starts with / or ! in Claude's terminal."))
        #expect(claude.typed.isEmpty)
        await connection.stop()
    }

    @Test func filesAreGivenByPathAndShownByName() async throws {
        let connection = try claude.connect(), viewer = try await open(connection)
        #expect(await send(connection, a, "Read this", files: [.init(name: "notes.txt", data: Data("x".utf8))]) == .accepted)
        let typed = claude.typed.joined().replacingOccurrences(of: "\u{1B}[201~\u{1B}[200~", with: "")
        #expect(typed.contains("Read this\n\nAttached documents:\n/"))
        try await look(connection, viewer)
        guard case .message(let message)? = viewer.latest(a) else { return #expect(Bool(false)) }
        #expect(message.text == "Read this")
        #expect(message.attachments == ["notes.txt"])
        await connection.stop()
    }

    @Test("@spec CHAT-10.7: While Claude works in its terminal, the application shall keep a message for after this turn on this Mac, let the user edit it or take it back, and type it when Claude is idle.")
    func aMessageWaitsForTheTurn() async throws {
        claude.set(.busy)
        try claude.save([claude.asked("p1", "Work")])
        let connection = try claude.connect(), viewer = try await open(connection)
        #expect(await send(connection, a, "Later", afterThisTurn: true) == .accepted)
        #expect(await send(connection, b, "Never", afterThisTurn: true) == .accepted)
        #expect(await connection.perform(.edit(id: a, text: "Later, please")) == .accepted)
        #expect(await connection.perform(.takeBack(id: b)) == .accepted)
        try await settle(connection, viewer)
        #expect(viewer.deliveries(a) == [.queued, .queued])
        #expect(viewer.events.last == .removed(id: b))
        #expect(claude.typed.isEmpty)
        try claude.save([claude.wrote("m1", "Done.")])
        claude.set(.idle)
        try await look(connection, viewer, times: 2)
        #expect(claude.typed == ["\u{1B}[200~Later, please\u{1B}[201~", "\r"])
        #expect(viewer.deliveries(a).last == .seen)
        #expect(viewer.view.requests.map(\.id) == ["p1", a])
        await connection.stop()
    }

    @Test("@spec CHAT-10.8: If a message still waits for Claude in its terminal when Chat disconnects, the user stops Claude, or the input box has unsent text, then the application shall hold it until the user sends it again.",
          arguments: ["disconnect", "stop", "draft"])
    func aWaitingMessageIsHeld(why: String) async throws {
        claude.set(.busy)
        try claude.save([claude.asked("p1", "Work")])
        var connection = try claude.connect(), viewer = try await open(connection)
        #expect(await send(connection, a, "Later", afterThisTurn: true) == .accepted)
        switch why {
        case "disconnect":
            await connection.stop()
            claude.set(.idle)
            connection = try claude.connect()
            viewer = try await open(connection)
        case "stop":
            #expect(await connection.perform(.stop) == .accepted)
            #expect(claude.typed == ["\u{1B}"])
            claude.set(.idle)
        default:
            claude.type("half a thought")
            claude.set(.idle)
        }
        try await look(connection, viewer, times: 3)
        #expect(viewer.deliveries(a).last == .held(blocked: nil))
        #expect(!claude.typed.contains { $0.contains("Later") })
        claude.type("")
        #expect(await send(connection, a, "Later") == .accepted)
        #expect(claude.typed.filter { $0.contains("Later") }.count == 1)
        try await look(connection, viewer)
        #expect(viewer.deliveries(a).last == .seen)
        await connection.stop()
    }

    @Test(arguments: ["stop", "exit"])
    func heldMessagesKeepTheirOrder(why: String) async throws {
        claude.set(.busy)
        try claude.save([claude.asked("p1", "Work")])
        let connection = try claude.connect(), viewer = try await open(connection)
        let ids = (1...6).map { "\($0)0000000-0000-4000-8000-000000000000" }
        for id in ids { #expect(await send(connection, id, "Later", afterThisTurn: true) == .accepted) }
        if why == "stop" {
            #expect(await connection.perform(.stop) == .accepted)
            try await settle(connection, viewer)
        } else {
            claude.exit()
            await connection.tick()
            await expectDisconnected(connection, viewer)
        }
        let held = viewer.records.filter { if case .message(let message) = $0.body { message.delivery == .held(blocked: nil) } else { false } }
        #expect(held.map(\.id) == ids)
        await connection.stop()
    }

    @Test func aWaitingMessageOnItsWayWhenChatDisconnectsIsNotTypedAgain() async throws {
        claude.set(.busy)
        try claude.save([claude.asked("p1", "Work")])
        let connection = try claude.connect()
        _ = try await open(connection)
        #expect(await send(connection, a, "Later", afterThisTurn: true) == .accepted)
        claude.beforeReturn { await connection.stop() }
        claude.set(.idle)
        await connection.tick()
        #expect(claude.typed.last == "\r")

        let again = try claude.connect(), later = try await open(again)
        #expect(later.deliveries(a).isEmpty)
        #expect(await send(again, a, "Later") == .uncertain)
        #expect(claude.typed.filter { $0.contains("Later") }.count == 1)
        await again.stop()
    }

    @Test func theTurnOfAWaitingMessageGoesOnWhileClaudeWorks() async throws {
        claude.set(.busy)
        try claude.save([claude.asked("p1", "Work")])
        let connection = try claude.connect(), viewer = try await open(connection)
        #expect(await send(connection, a, "Later", afterThisTurn: true) == .accepted)
        claude.whenSubmitted { claude, text in
            claude.set(.busy)
            try? claude.save([claude.asked("p2", text), claude.wrote("m2", "Looking.")])
        }
        claude.set(.idle)
        try await look(connection, viewer)
        #expect(viewer.latest(a + "-started") == .turn(.started))
        #expect(viewer.latest(a + "-ended") == nil)
        await connection.stop()
    }

    @Test func aMessageThatCouldNotBeSavedCanBeSentAgain() async throws {
        let connection = try claude.connect()
        _ = try await open(connection)
        let obstacle = claude.folder.appendingPathComponent("chat")
        try Data().write(to: obstacle)
        #expect(await send(connection, a, "Hello") == .refused("Graftty couldn't save this message."))
        try FileManager.default.removeItem(at: obstacle)
        #expect(await send(connection, a, "Hello") == .accepted)
        #expect(claude.typed.filter { $0.contains("Hello") }.count == 1)
        await connection.stop()
    }

    @Test func aMessageThatNothingConfirmsIsUncertainAndNotTypedAgain() async throws {
        let connection = try claude.connect(), viewer = try await open(connection)
        claude.whenSubmitted { _, _ in }
        #expect(await send(connection, a, "Hello") == .uncertain)
        try await settle(connection, viewer)
        #expect(viewer.deliveries(a) == [.uncertain])
        let typed = claude.typed.count
        await connection.stop()
        let again = try claude.connect()
        _ = try await open(again)
        #expect(await send(again, a, "Hello") == .uncertain)
        #expect(claude.typed.count == typed)
        await again.stop()
    }

    // MARK: Asks

    private func asking(_ tool: String = "Bash", _ input: [String: Any] = ["command": "touch a"]) async throws -> (ClaudeTerminalConnection, TerminalViewer) {
        claude.set(.waiting)
        try claude.save([claude.asked("p1", "Work"), claude.uses("m1", tool, input)])
        try await claude.hook("r1", tool, input)
        let connection = try claude.connect()
        return (connection, try await open(connection))
    }

    @Test("@spec CHAT-10.9: When Claude's permission hook asks in the terminal, the application shall show the whole request and give the user's answer, with their note, to the hook.")
    func aHookIsAnswered() async throws {
        let (connection, viewer) = try await asking()
        #expect(viewer.ask("m1:0-approval")?.command == "touch a")
        #expect(viewer.ask("m1:0-approval")?.sessionRule == nil)
        #expect(await answer(connection, "m1:0-approval", .acceptForSession) == .refused("Claude takes this answer only in its terminal."))
        #expect(await answer(connection, "m1:0-approval", .decline, note: "Use b") == .accepted)
        #expect(await claude.registry.poll(requestID: "r1", secret: "s") == .deny(message: "The user said no. They said: Use b"))
        try await look(connection, viewer, times: 3)
        #expect(viewer.ask("m1:0-approval")?.state == .answered(summary: "Denied"))
        #expect(viewer.records.filter { if case .ask = $0.body { true } else { false } }.count == 2)
        #expect(await answer(connection, "m1:0-approval", .accept) == .refused("Claude no longer waits for this."))
        await connection.stop()
    }

    @Test func aQuestionIsAnswered() async throws {
        let question = "Which one?"
        let (connection, viewer) = try await asking("AskUserQuestion", ["questions": [
            ["question": question, "header": "Pick", "options": [["label": "A", "description": ""], ["label": "B", "description": ""]]]]])
        let ask = try #require(viewer.ask("m1:0"))
        #expect(ask.kind == .question)
        #expect(ask.questions.map(\.id) == [question])
        #expect(await answer(connection, "m1:0", .accept) == .refused("This question needs an answer."))
        #expect(await answer(connection, "m1:0", .answers([question: ["A"]]), note: "for now") == .accepted)
        #expect(await claude.registry.poll(requestID: "r1", secret: "s") == .answers([question: "A (for now)"]))
        try await settle(connection, viewer)
        #expect(viewer.ask("m1:0")?.state == .answered(summary: "A (for now)"))
        await connection.stop()
    }

    @Test func aRequestThatTheUserAnsweredInTheTerminalIsWithdrawn() async throws {
        let (connection, viewer) = try await asking()
        await claude.registry.withdraw(requestID: "r1", secret: "s")
        claude.set(.busy)
        try await look(connection, viewer)
        #expect(viewer.ask("m1:0-approval")?.state == .withdrawn)
        await connection.stop()
    }

    @Test func aRequestFromAnotherPaneOfTheSameConversationIsNotShown() async throws {
        claude.set(.waiting)
        try claude.save([claude.asked("p1", "Work")])
        try await claude.hook("r1", "Bash", ["command": "touch a"], pane: "graftty-other")
        let connection = try claude.connect(), viewer = try await open(connection)
        #expect(!viewer.records.contains { if case .ask(let ask) = $0.body { ask.answerableInChat } else { false } })
        await connection.stop()
    }

    @Test func aSubagentsRequestNamesIt() async throws {
        claude.set(.waiting)
        try claude.save([claude.asked("p1", "Work"), claude.uses("m1", "Agent", ["description": "Look around", "prompt": "Look"])])
        try await claude.hook("r1", "Bash", ["command": "touch a"], subagent: "s1")
        let connection = try claude.connect(), viewer = try await open(connection)
        let record = try #require(viewer.records.last { if case .ask = $0.body { true } else { false } })
        #expect(record.actor == .subagent(id: "s1", name: nil))
        #expect(await answer(connection, record.id, .accept) == .accepted)
        await connection.stop()
    }

    @Test("@spec CHAT-10.10: While Claude waits in its terminal for an answer that no hook asks for, the application shall show what it waits for and say that only the terminal can answer it.",
          arguments: ["Bash", "ExitPlanMode", "Agent"])
    func anAskWithoutAHookIsForTheTerminal(tool: String) async throws {
        claude.set(.waiting)
        try claude.save([claude.asked("p1", "Work"), claude.uses("m1", tool, ["command": "touch a", "plan": "1. Go"])])
        let connection = try claude.connect(), viewer = TerminalViewer(try await connection.start())
        try await settle(connection, viewer)
        func asks() -> [ConversationRecord] { viewer.records.filter { if case .ask = $0.body { true } else { false } } }
        try await look(connection, viewer)
        // A hook can still come.
        #expect(asks().isEmpty)
        try await look(connection, viewer)
        let record = try #require(asks().last)
        #expect(asks().count == 1)
        #expect(viewer.ask(record.id)?.answerableInChat == false)
        #expect(viewer.ask(record.id)?.kind == (tool == "ExitPlanMode" ? .plan : .approval))
        #expect(await answer(connection, record.id, .accept) == .refused("Claude takes this answer only in its terminal."))
        #expect(await connection.perform(.stop) != .accepted)
        claude.set(.busy)
        try claude.save([claude.returned("m1", "")])
        try await look(connection, viewer)
        #expect(viewer.ask(record.id)?.state == (tool == "ExitPlanMode" ? .answered(summary: "Approved") : .withdrawn))
        await connection.stop()
    }

    @Test func aHookThatComesLateTakesTheRequestOver() async throws {
        claude.set(.waiting)
        try claude.save([claude.asked("p1", "Work"), claude.uses("m1", "Bash", ["command": "touch a"])])
        let connection = try claude.connect(), viewer = try await open(connection)
        try await look(connection, viewer, times: 2)
        #expect(viewer.ask("m1:0-approval")?.answerableInChat == false)
        try await claude.hook("r1", "Bash", ["command": "touch a"])
        try await look(connection, viewer)
        #expect(viewer.ask("m1:0-approval")?.state == .open)
        #expect(viewer.ask("m1:0-approval")?.answerableInChat == true)
        #expect(await answer(connection, "m1:0-approval", .accept) == .accepted)
        claude.set(.busy)
        try claude.save([claude.returned("m1", ""), claude.wrote("m2", "Done.")])
        claude.set(.idle)
        try await look(connection, viewer)
        #expect(viewer.ask("m1:0-approval")?.state == .answered(summary: "Allowed"))
        await connection.stop()
    }

    @Test func aHookThatLeavesItsDialogBehindLeavesItToTheTerminal() async throws {
        let (connection, viewer) = try await asking()
        await claude.registry.withdraw(requestID: "r1", secret: "s")
        try await look(connection, viewer)
        #expect(viewer.ask("m1:0-approval")?.state == .open)
        #expect(viewer.ask("m1:0-approval")?.answerableInChat == false)
        await connection.stop()
    }

    @Test func eachRequestWaitsForItsOwnHook() async throws {
        claude.set(.waiting)
        try claude.save([claude.asked("p1", "Work"), claude.uses("m1", "Bash", ["command": "touch a"])])
        let connection = try claude.connect(), viewer = try await open(connection)
        claude.set(.busy)
        try claude.save([claude.returned("m1", ""), claude.uses("m2", "Bash", ["command": "touch b"])])
        try await look(connection, viewer)
        claude.set(.waiting)
        try await look(connection, viewer)
        #expect(viewer.openAsks.isEmpty)
        try await look(connection, viewer)
        #expect(viewer.openAsks.map(\.command) == ["touch b"])
        await connection.stop()
    }

    @Test func aRequestAnsweredInTheTerminalIsWithdrawnAlsoWhenAHookComesThen() async throws {
        claude.set(.waiting)
        try claude.save([claude.asked("p1", "Work"), claude.uses("m1", "Bash", ["command": "touch a"])])
        let connection = try claude.connect(), viewer = try await open(connection)
        try await look(connection, viewer)
        #expect(viewer.ask("m1:0-approval")?.state == .open)
        try await claude.hook("r1", "Bash", ["command": "touch a"])
        claude.set(.busy)
        try await look(connection, viewer)
        #expect(viewer.ask("m1:0-approval")?.state == .withdrawn)
        #expect(viewer.openAsks.isEmpty)
        await connection.stop()
    }

    @Test(arguments: [true, false])
    func aWithdrawnRequestThatClaudeAsksAgainShowsAgain(isFromHook: Bool) async throws {
        let (connection, viewer) = try await asking()
        await claude.registry.withdraw(requestID: "r1", secret: "s")
        claude.set(.busy)
        try await look(connection, viewer)
        #expect(viewer.openAsks.isEmpty)
        claude.set(.waiting)
        if isFromHook { try await claude.hook("r2", "Bash", ["command": "touch a"]) }
        try await look(connection, viewer, times: 2)
        #expect(viewer.openAsks.map(\.command) == ["touch a"])
        #expect(viewer.openAsks.map(\.answerableInChat) == [isFromHook])
        await connection.stop()
    }

    @Test func aQuestionThatClaudeHasNotSavedIsWithdrawn() async throws {
        claude.set(.waiting)
        try claude.save([claude.asked("p1", "Work")])
        try await claude.hook("r1", "AskUserQuestion", ["questions": [
            ["question": "Which one?", "header": "Pick", "options": [["label": "A", "description": ""], ["label": "B", "description": ""]]]]])
        let connection = try claude.connect(), viewer = try await open(connection)
        #expect(viewer.openAsks.map(\.kind) == [.question])
        await claude.registry.withdraw(requestID: "r1", secret: "s")
        claude.set(.busy)
        try await look(connection, viewer)
        #expect(viewer.openAsks.isEmpty)
        await connection.stop()
    }

    @Test func aRequestThatFitsTwoSavedCallsIsForTheTerminal() async throws {
        claude.set(.waiting)
        try claude.save([claude.asked("p1", "Work"), claude.uses("m1", "Bash", ["command": "touch a", "timeout": 5]),
                         claude.uses("m2", "Bash", ["command": "touch a", "timeout": 9])])
        try await claude.hook("r1", "Bash", ["command": "touch a", "timeout": 9], isOld: true)
        let connection = try claude.connect(), viewer = try await open(connection)
        #expect(viewer.openAsks.map(\.answerableInChat) == [false])
        await connection.stop()
    }

    @Test func aCallThatClaudeTookBackIsNotWhatWaits() async throws {
        claude.set(.waiting)
        try claude.save([claude.asked("p1", "Work"), claude.uses("m1", "Bash", ["command": "touch a"]),
                         claude.uses("m2", "Bash", ["command": "touch b"]).merging(["supersedesUuids": ["row-m1"]]) { $1 }])
        let connection = try claude.connect(), viewer = try await open(connection)
        try await look(connection, viewer)
        #expect(viewer.openAsks.map(\.command) == ["touch b"])
        await connection.stop()
    }

    // MARK: Background work

    @Test func aCommandInTheBackgroundRunsUntilClaudeHearsOfItsEnd() async throws {
        try claude.save([claude.asked("p1", "Serve"), claude.uses("m1", "Bash", ["command": "serve", "description": "Dev server"])])
        claude.set(.busy)
        let connection = try claude.connect(), viewer = try await open(connection)
        try claude.save([claude.returned("m1", "Started", ["toolUseResult": ["backgroundTaskId": "t1"]]), claude.wrote("m2", "It runs.")])
        claude.set(.idle)
        try await look(connection, viewer)
        #expect(viewer.latest("task-t1") == .task(.init(name: "Dev server", isRunning: true, canStop: false)))
        #expect(viewer.latest("p1-ended") == .turn(.ended(.completed)))
        await connection.stop()

        let again = try claude.connect(), later = try await open(again)
        #expect(later.latest("task-t1") == .task(.init(name: "Dev server", isRunning: true, canStop: false)))
        claude.set(.busy)
        var news = claude.asked("n1", "<task-notification><task-id>t1</task-id><tool-use-id>call-m1</tool-use-id><status>completed</status></task-notification>")
        news["origin"] = ["kind": "task-notification"]
        try claude.save([news])
        try await look(again, later)
        #expect(later.latest("task-t1") == .task(.init(name: "Dev server", isRunning: false, canStop: false)))
        await again.stop()
    }

    @Test(arguments: [true, false])
    func aTaskEndsWhenClaudeStopsIt(works: Bool) async throws {
        try claude.save([claude.asked("p1", "Serve"), claude.uses("m1", "Bash", ["command": "serve", "description": "Dev server"]),
                         claude.returned("m1", "Started", ["toolUseResult": ["backgroundTaskId": "t1"]])])
        claude.set(.busy)
        let connection = try claude.connect(), viewer = try await open(connection)
        #expect(viewer.latest("task-t1") == .task(.init(name: "Dev server", isRunning: true, canStop: false)))
        let result: [String: Any] = ["type": "tool_result", "tool_use_id": "call-m2", "content": "Done", "is_error": !works]
        try claude.save([claude.uses("m2", "TaskStop", ["task_id": "t1"]),
                         ["type": "user", "uuid": "result-m2", "message": ["role": "user", "content": [result]]]])
        try await look(connection, viewer)
        #expect(viewer.latest("task-t1") == .task(.init(name: "Dev server", isRunning: !works, canStop: false)))
        await connection.stop()
        let again = try claude.connect(), later = try await open(again)
        #expect(later.latest("task-t1") == .task(.init(name: "Dev server", isRunning: !works, canStop: false)))
        await again.stop()
    }

    // MARK: Another conversation

    @Test("@spec CHAT-10.11: When the Claude in a terminal goes on in another conversation, the application shall disconnect Chat without reporting that the agent ended, so that devices open the new conversation, and shall never type a waiting message into it.")
    func anotherConversationDisconnects() async throws {
        claude.set(.busy)
        try claude.save([claude.asked("p1", "Work")])
        let connection = try claude.connect(), viewer = try await open(connection)
        #expect(await send(connection, a, "Later", afterThisTurn: true) == .accepted)
        claude.set(.idle, session: "88888888-8888-4888-8888-888888888888")
        await connection.tick()
        await expectDisconnected(connection, viewer)
        #expect(viewer.endReasons.isEmpty)
        #expect(claude.typed.isEmpty)
        #expect(await send(connection, b, "Hello") == .refused("Chat is no longer connected to this agent."))

        // The user resumes the first conversation.
        claude.set(.idle)
        let again = try claude.connect(), later = try await open(again)
        #expect(later.deliveries(a) == [.held(blocked: nil)])
        #expect(claude.typed.isEmpty)
        await again.stop()
    }

    @Test("@spec CHAT-10.12: When the user goes back to an earlier message in Claude's terminal, the application shall disconnect Chat, so that devices open the conversation without what was taken back.",
          arguments: [true, false])
    func goingBackOpensAgain(isSameFile: Bool) async throws {
        try claude.save([claude.asked("p1", "One"), claude.wrote("m1", "1"), claude.asked("p2", "A long second message", after: "row-m1"), claude.wrote("m2", "2")])
        let connection = try claude.connect(), viewer = try await open(connection)
        if isSameFile { try claude.save([claude.asked("p3", "Three", after: "row-m1")]) } else {
            try Data().write(to: claude.transcript)
            try claude.save([claude.asked("p1", "One"), claude.wrote("m1", "1")])
        }
        await connection.tick()
        await expectDisconnected(connection, viewer)
        #expect(viewer.endReasons.isEmpty)
        let again = try claude.connect(), later = try await open(again)
        #expect(later.view.requests.map(\.id) == (isSameFile ? ["p1", "p3"] : ["p1"]))
        await again.stop()
    }

    @Test func goingBackToTheFirstMessageOpensAgain() async throws {
        try claude.save([["type": "attachment", "uuid": "s0", "attachment": ["type": "hook_success"]],
                         claude.asked("p1", "One", after: "s0"), claude.wrote("m1", "1")])
        let connection = try claude.connect(), viewer = try await open(connection)
        try claude.save([claude.asked("p2", "Two", after: "s0")])
        await connection.tick()
        await expectDisconnected(connection, viewer)
        let again = try claude.connect(), later = try await open(again)
        #expect(later.view.requests.map(\.id) == ["p2"])
        await again.stop()
    }

    /// Claude writes one about each picture that it reads, between the results of parallel calls.
    @Test func aRowThatClaudeWritesToItselfIsNotTheUserGoingBack() async throws {
        claude.set(.busy)
        try claude.save([claude.asked("p1", "Look")])
        let connection = try claude.connect(), viewer = try await open(connection)
        func after(_ parent: String, _ row: [String: Any]) -> [String: Any] { row.merging(["parentUuid": parent]) { $1 } }
        try claude.save([
            after("p1", claude.uses("m1", "Read", ["file_path": "/a.png"])), after("row-m1", claude.uses("m2", "Read", ["file_path": "/b.png"])),
            after("row-m1", claude.returned("m1", "")), claude.asked("n1", "[Image: 10x10]", after: "result-m1").merging(["isMeta": true]) { $1 },
            after("row-m2", claude.returned("m2", "")), after("result-m2", claude.wrote("m3", "Two pictures.")), claude.asked("p2", "Go on", after: "row-m3"),
        ])
        try await look(connection, viewer)
        #expect(await connection.isLive)
        #expect(viewer.view.requests.map(\.id) == ["p1", "p2"])
        await connection.stop()
    }

    @Test func aClaudeThatExitsEndsTheConversation() async throws {
        claude.set(.busy)
        let connection = try claude.connect(), viewer = try await open(connection)
        #expect(await send(connection, a, "Later", afterThisTurn: true) == .accepted)
        claude.exit()
        await connection.tick()
        await expectDisconnected(connection, viewer)
        #expect(viewer.endReasons == [AgentChatBackendReason.agentExited])
        #expect(viewer.deliveries(a).last == .held(blocked: nil))
    }

    // MARK: The same as through the helper

    /// The approval in the recorded stream has no counterpart in a transcript.
    @Test(arguments: ["approval", "midtask"])
    func aRecordedSessionGivesTheSameRequests(name: String) async throws {
        let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Samples/claude-2.1.358")
        func lines(_ file: String) throws -> [Data] {
            try Data(contentsOf: samples.appendingPathComponent(file + ".jsonl")).split(separator: 10).map { Data($0) }
        }
        var decoder = ClaudeStreamDecoder(), direct = ConversationDeriver()
        _ = direct.apply(try lines(name).flatMap { decoder.decode($0) })

        let connection = try claude.connect(), viewer = try await open(connection)
        claude.set(.busy)
        for line in try lines(name + ".transcript") {
            let row = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
            try claude.save([row])
            try await look(connection, viewer)
        }
        claude.set(.idle)
        try await look(connection, viewer)
        let terminal = viewer.view.requests
        #expect(terminal.map(\.id) == direct.view.requests.map(\.id))
        #expect(terminal.map(\.state) == direct.view.requests.map(\.state))
        if name == "midtask" { #expect(terminal == direct.view.requests) }
        await connection.stop()
    }
}
