import Foundation
@testable import GrafttyKit
import GrafttyProtocol
import GrafttyTestSupport
import os
import Testing

/// The app's connection to a real helper, which runs a stand-in for Claude.
@Suite(.timeLimit(.minutes(2)))
struct ClaudeDirectConnectionTests {
    private let folder: URL
    private let claude: StandInClaude
    private let configuration: ChatHelperConfiguration
    private let a = "11111111-1111-4111-8111-111111111111", b = "22222222-2222-4222-8222-222222222222"

    init() throws {
        folder = try makeTempDir(prefix: "chat-direct").resolvingSymlinksInPath()
        let bin = folder.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        claude = try StandInClaude(in: bin)
        var configuration = ChatHelperConfiguration(
            sessionID: UUID().uuidString.lowercased(), claude: claude.executable, directory: folder.path,
            environment: ["PATH": "/usr/bin:/bin", "CLAUDE_CONFIG_DIR": folder.path], helperBundle: folder, build: "1.2.3", stateDirectory: folder)
        configuration.patience.toEnd = .milliseconds(500)
        self.configuration = configuration
    }

    private var transcript: URL { folder.appendingPathComponent("transcript.jsonl") }

    private func withHelper(_ body: (ChatHelper, Links) async throws -> Void) async throws {
        let helper = ChatHelper(configuration: configuration)
        try await helper.start()
        do { try await body(helper, Links(helper)) } catch {
            await helper.shutDown()
            throw error
        }
        await helper.shutDown()
    }

    private func connect(_ links: Links) -> ClaudeDirectConnection {
        ClaudeDirectConnection(open: { try links.open() }, transcript: { [transcript] in transcript })
    }

    private func follow(_ connection: ClaudeDirectConnection) async throws -> Followed {
        Followed(try await connection.start())
    }

    private func save(_ rows: [[String: Any]]) throws {
        let lines = try rows.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        try (lines.joined(separator: "\n") + "\n").write(to: transcript, atomically: true, encoding: .utf8)
    }

    private func asked(_ id: String, _ text: String, after parent: String? = nil) -> [String: Any] {
        ["type": "user", "uuid": id, "parentUuid": parent as Any? ?? NSNull(), "message": ["role": "user", "content": text]]
    }

    private func wrote(_ id: String, _ block: [String: Any], after parent: String) -> [String: Any] {
        ["type": "assistant", "uuid": "row-\(id)", "parentUuid": parent, "message": ["id": id, "role": "assistant", "content": [block]]]
    }

    private func startTurn(_ connection: ClaudeDirectConnection, _ seen: Followed) async throws {
        #expect(await connection.perform(.send(id: a, text: "Hello", files: [], images: [], afterThisTurn: false)) == .accepted)
        try await eventually { claude.messages() == [a] }
        try claude.take(a)
        try await eventually { seen.ids.contains(a + "-started") }
    }

    // MARK: History

    @Test("@spec CHAT-2.36: When Graftty connects to a Claude that runs in Chat, the application shall show what Claude saved before the helper's history once, and then the helper's history.")
    func whatClaudeSavedComesBeforeTheLog() async throws {
        let old = [asked("old", "Before"), wrote("m0", ["type": "text", "text": "Old answer"], after: "old")]
        try save(old)
        try await withHelper { _, links in
            let first = connect(links), early = try await follow(first)
            try await startTurn(first, early)
            try claude.write("m1", "One")
            try await eventually { early.ids.contains("m1:0") }
            try save(old + [asked(a, "Hello", after: "row-m0"), wrote("m1", ["type": "text", "text": "One"], after: a)])

            let later = try await follow(connect(links))
            try await eventually { later.isLoaded }
            let messages = later.ids.filter { ["old", "m0:0", a, "m1:0"].contains($0) }
            #expect(messages.reduce(into: [String]()) { if $0.last != $1 { $0.append($1) } } == ["old", "m0:0", a, "m1:0"])
            #expect(later.ids.filter { $0 == "old" || $0 == "m0:0" }.count == 2)
            #expect(later.events.filter { $0 == .historyLoaded }.count == 1)
        }
    }

    @Test func whatClaudeSavedNoLongerRuns() async throws {
        try save([asked("old", "Watch the log")] + watchedCommand(after: "old"))
        try await withHelper { _, links in
            let seen = try await follow(connect(links))
            try await eventually { seen.isLoaded }
            #expect(seen.records.last { $0.id == "task-log" }?.body == .task(.init(name: "Watch the log", isRunning: false)))
        }
    }

    private func message(_ id: String) -> ConversationEvent { .record(.init(id: id, turnID: id, actor: .user, body: .message(.init(text: "Hi", delivery: .seen)))) }

    private func reply(_ events: [ConversationEvent], names: [String: String]? = nil, _ links: Links) {
        links.reply(.init(following: .init(log: "one", isResumed: false, names: names)))
        for (index, event) in events.enumerated() { links.reply(.init(event: .init(number: index + 1, event: event))) }
        links.reply(.init(isCaughtUp: true))
    }

    @Test func whatRanBeforeTheLogNoLongerRuns() async throws {
        try save([asked("old", "Watch the log")] + watchedCommand(after: "old") + [asked(a, "Hello", after: "news-w")])
        let links = Links(nil), connection = connect(links), seen = try await follow(connection)
        reply([message(a)], links)
        try await eventually { seen.isLoaded }
        #expect(seen.records.last { $0.id == "task-log" }?.body == .task(.init(name: "Watch the log", isRunning: false)))
        #expect(seen.ids.last == a)
        await connection.stop()
    }

    @Test(arguments: [true, false])
    func whatTheLogDroppedWhileATaskRanIsShown(isRunning: Bool) async throws {
        try save([asked("old", "Watch the log")] + watchedCommand(after: "old")
            + [asked("dropped", "Something else", after: "news-w"), wrote("m1", ["type": "text", "text": "One"], after: "dropped"), asked(a, "Hello", after: "row-m1")])
        let links = Links(nil), connection = connect(links), seen = try await follow(connection)
        let task = ConversationBody.task(.init(name: "Watch the log", isRunning: isRunning, canStop: isRunning))
        reply([.record(.init(id: "task-log", turnID: "old", actor: .agent, body: task)), message(a)], links)
        try await eventually { seen.isLoaded }
        #expect(seen.ids.filter { ["dropped", "m1:0", a].contains($0) } == ["dropped", "m1:0", a])
        #expect(seen.records.last { $0.id == "task-log" }?.body == task)
        await connection.stop()
    }

    @Test(arguments: [false, true])
    func aMessageThatWasSentAgainShowsOnce(helperStartsAgain: Bool) async throws {
        try claude.set("answer.cancel_async_message", #"{"cancelled":true}"#)
        func send(_ text: String) -> ConversationCommand { .send(id: b, text: text, files: [], images: [], afterThisTurn: false) }
        func check(_ links: Links) async throws {
            let later = try await follow(connect(links))
            try await eventually { later.isLoaded }
            let shown = later.records.filter { if case .message(let message) = $0.body { message.text == "Also that" } else { false } }
            #expect(Set(shown.map(\.id)) == [b])
            #expect(later.ids.contains("old") && later.ids.last { ["old", b, "m1:0"].contains($0) } == "m1:0")
        }
        try await withHelper { _, links in
            let first = connect(links), early = try await follow(first)
            #expect(await first.perform(send("Also this")) == .accepted)
            try await eventually { claude.messages() == [b] }
            #expect(await first.perform(.takeBack(id: b)) == .accepted)
            #expect(await first.perform(send("Also that")) == .accepted)
            try await eventually { claude.messages().count == 2 }
            let given = try #require(claude.messages().last)
            try claude.take(given, "Also that")
            try claude.write("m1", "One")
            try await eventually { early.ids.contains("m1:0") }
            try save([asked("old", "Before"), asked(given, "Also that", after: "old"), wrote("m1", ["type": "text", "text": "One"], after: given)])
            if !helperStartsAgain { try await check(links) }
        }
        if helperStartsAgain { try await withHelper { _, links in try await check(links) } }
    }

    @Test func aLogThatBeginsWithAMessageSentAgainHasItOnce() async throws {
        try save([asked("old", "Before"), asked("given", "Hi", after: "old"), wrote("m1", ["type": "text", "text": "One"], after: "given")])
        let links = Links(nil), connection = connect(links), seen = try await follow(connection)
        reply([message(b), .record(.init(id: "m1:0", turnID: b, actor: .agent, body: .message(.init(text: "One"))))], names: ["given": b], links)
        try await eventually { seen.isLoaded }
        #expect(seen.ids.filter { ["old", "given", b, "m1:0"].contains($0) } == ["old", b, "m1:0"])
        await connection.stop()
    }

    @Test func aNewConversationIsAlsoLoaded() async throws {
        try await withHelper { _, links in
            let seen = try await follow(connect(links))
            try await eventually { seen.isLoaded }
            #expect(seen.ids == [])
        }
    }

    // MARK: A connection that breaks

    @Test("@spec CHAT-2.37: When the connection to a Claude that runs in Chat breaks, the application shall connect again and show each later event once.")
    func aBrokenConnectionContinues() async throws {
        try await withHelper { _, links in
            let connection = connect(links), seen = try await follow(connection)
            try await startTurn(connection, seen)
            links.breakAll()
            try claude.write("m2", "Two")
            try await eventually { seen.ids.contains("m2:0") }
            try claude.finish()
            try await eventually { seen.ids.contains(a + "-ended") }
            #expect(seen.ids.filter { $0 == "m2:0" }.count == 1)
            #expect(seen.ids.filter { $0 == a + "-started" }.count == 1)
            #expect(seen.events.filter { $0 == .historyLoaded }.count == 1)
            #expect(links.count == 2)
        }
    }

    @Test func aCommandWithoutAnAnswerHasNoKnownResult() async throws {
        let links = Links(nil)
        let connection = connect(links)
        _ = try await follow(connection)
        async let outcome = connection.perform(.stop)
        try await eventually { links.sent.contains { $0.perform != nil } }
        links.breakAll()
        #expect(await outcome == .uncertain)
        await connection.stop()
    }

    @Test func anotherHelperNeedsANewConversation() async throws {
        let links = Links(nil)
        let seen = try await follow(connect(links))
        links.reply(.init(following: .init(log: "one", isResumed: false)))
        links.reply(.init(event: .init(number: 1, event: .record(.init(id: "n", actor: .agent, body: .notice(.init(text: "Hi")))))))
        links.reply(.init(isCaughtUp: true))
        try await eventually { seen.isLoaded }
        links.breakAll()
        try await eventually { links.count == 2 }
        links.reply(.init(following: .init(log: "two", isResumed: false)))
        try await eventually { seen.isFinished }
        #expect(seen.ids == ["n"])
    }

    @Test func aConnectionThatBreaksBeforeTheFirstEventContinues() async throws {
        let links = Links(nil), connection = connect(links), seen = try await follow(connection)
        reply([], links)
        try await eventually { seen.isLoaded }
        links.breakAll()
        try await eventually { links.count == 2 }
        reply([message(a)], links)
        try await eventually { seen.ids == [a] || seen.isFinished }
        #expect(seen.ids == [a] && !seen.isFinished)
        await connection.stop()
    }

    @Test func aHelperThatEndsIsNotAReplacedGraftty() async throws {
        let links = Links(nil)
        links.failure = POSIXError(.ENOENT)
        links.firstFailure = HelperSocketError.refusedByHelper
        await #expect(throws: POSIXError.self) { _ = try await connect(links).start() }
    }

    @Test func aHelperThatEndedEndsTheConversation() async throws {
        let links = Links(nil)
        let seen = try await follow(connect(links))
        links.failure = POSIXError(.ENOENT)
        links.breakAll()
        try await eventually { seen.isFinished }
        #expect(seen.events.contains { if case .ended = $0 { true } else { false } })
    }

    @Test("@spec CHAT-2.38: If a helper refuses Graftty because Graftty was replaced while it ran, then the application shall keep the conversation readable and ask the user to reopen Graftty.", arguments: [false, true])
    func aReplacedGrafttySaysSo(whileConnected: Bool) async throws {
        try save([asked("old", "Before")])
        let links = Links(nil)
        if !whileConnected { links.failure = HelperSocketError.refusedByHelper }
        let connection = connect(links), seen = try await follow(connection)
        if whileConnected {
            links.reply(.init(following: .init(log: "one", isResumed: false)))
            links.reply(.init(isCaughtUp: true))
            try await eventually { seen.isLoaded }
            links.failure = HelperSocketError.refusedByHelper
            links.breakAll()
        }
        let text = "Graftty was replaced while it ran. Reopen it to continue. Claude keeps working."
        try await eventually { seen.notices == [text] && seen.isLoaded }
        #expect(seen.ids.contains("old") && !seen.isFinished)
        #expect(await connection.perform(.stop) == .refused(text))
        await connection.stop()
        try await eventually { seen.isFinished }
    }

    @Test func aBusyHelperIsNotAReplacedGraftty() async throws {
        let links = Links(nil)
        links.failure = POSIXError(.ETIMEDOUT)
        await #expect(throws: POSIXError.self) { _ = try await connect(links).start() }
    }

    // MARK: Details

    @Test func theWholeOutputAndDiffComeFromWhatClaudeSaved() async throws {
        let output = String(repeating: "0123456789", count: 1_000)
        func result(_ call: String, _ text: String, after parent: String) -> [String: Any] {
            ["type": "user", "uuid": "result-\(call)", "parentUuid": parent,
             "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": call, "content": text]]]]
        }
        try save([asked(a, "Hello"),
                  wrote("m1", ["type": "tool_use", "id": "c1", "name": "Bash", "input": ["command": "ls"]], after: a),
                  result("c1", output, after: "row-m1"),
                  wrote("m2", ["type": "tool_use", "id": "c2", "name": "Edit",
                               "input": ["file_path": "/tmp/a", "old_string": "one", "new_string": "two"]], after: "result-c1"),
                  result("c2", "Done", after: "row-m2")])
        let connection = connect(Links(nil))
        #expect(await connection.detail("m1:0", offset: 0) == Data(output.utf8))
        #expect(await connection.detail("m1:0", offset: 9_990) == Data("0123456789".utf8))
        #expect(await connection.detail("m1:0", offset: 10_000) == Data())
        let diff = await connection.detail("m2:0", offset: 0).map { String(decoding: $0, as: UTF8.self) }
        #expect(diff?.contains("-one") == true && diff?.contains("+two") == true)
        #expect(await connection.detail("nothing", offset: 0) == nil)
    }

    @Test func theOutputOfASubagentComesFromItsOwnFile() async throws {
        try save([asked(a, "Hello")])
        let main = try String(contentsOf: transcript, encoding: .utf8)
        try save([["type": "user", "uuid": "s1", "parentUuid": NSNull(), "isSidechain": true, "agentId": "x", "message": ["role": "user", "content": "Look"]],
                  wrote("s2", ["type": "tool_use", "id": "c1", "name": "Bash", "input": ["command": "ls"]], after: "s1").merging(["isSidechain": true]) { $1 },
                  ["type": "user", "uuid": "s3", "parentUuid": "row-s2", "isSidechain": true,
                   "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "c1", "content": "a file"]]]]])
        let subagents = transcript.deletingPathExtension().appendingPathComponent("subagents")
        try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: transcript, to: subagents.appendingPathComponent("agent-x.jsonl"))
        try main.write(to: transcript, atomically: true, encoding: .utf8)
        let connection = connect(Links(nil))
        #expect(await connection.detail("s2:0", offset: 0) == Data("a file".utf8))
        #expect(await connection.detail("nothing", offset: 0) == nil)
    }

    // MARK: A helper that stays silent

    private func outcome(of work: @escaping @Sendable () async -> ConversationOutcome) async throws -> ConversationOutcome? {
        let outcome = OSAllocatedUnfairLock<ConversationOutcome?>(initialState: nil)
        Task {
            let result = await work()
            outcome.withLock { $0 = result }
        }
        try? await eventually(within: .seconds(10)) { outcome.withLock { $0 } != nil }
        return outcome.withLock { $0 }
    }

    @Test func textIsRefusedWhenTheHelperStaysSilent() async throws {
        let links = Links(nil)
        defer { links.breakAll() }
        let outcome = try await outcome { await PaneTextDelivery.deliver("Hello", id: "a", by: .user, patience: .milliseconds(100)) { try links.open() } }
        #expect(outcome == .refused("Claude doesn't respond right now. Try again."))
        #expect(!links.sent.contains { $0.perform != nil })
    }

    @Test func textThatTheHelperNeverConfirmsHasNoKnownResult() async throws {
        let links = Links(nil)
        defer { links.breakAll() }
        links.onOpen = HelperCoreState(sessionID: "s", build: "1", claudeVersion: nil, isIdle: true, background: [], openAsks: [], placement: "chat")
        let outcome = try await outcome { await PaneTextDelivery.deliver("Hello", id: "a", by: .user, patience: .milliseconds(100)) { try links.open() } }
        #expect(outcome == .uncertain)
        #expect(links.sent.filter { $0.perform != nil }.count == 1)
    }

    @Test func aCommandThatTheHelperNeverAnswersIsNotRepeated() async throws {
        let links = Links(nil)
        defer { links.breakAll() }
        let connection = ClaudeDirectConnection(patience: .milliseconds(100), open: { try links.open() }, transcript: { nil })
        let seen = try await follow(connection)
        try await eventually { links.sent.contains { $0.follow != nil } }
        #expect(try await outcome { await connection.perform(.stop) } == .uncertain)
        #expect(links.sent.filter { $0.perform != nil }.count == 1)
        #expect(!seen.isFinished && links.count == 1)
    }

    // MARK: The link

    @Test func aLinkCarriesWholeLinesBothWays() async throws {
        var ends: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0)
        let one = HelperLink(descriptor: ends[0]), other = HelperLink(descriptor: ends[1])
        let long = Data(repeating: UInt8(ascii: "x"), count: 1_000_000)
        one.send(Data("first".utf8))
        one.send(long)
        var received: [Data] = []
        for await line in other.lines {
            received.append(line)
            if received.count == 2 { break }
        }
        #expect(received == [Data("first".utf8), long])
        other.close()
        for await _ in one.lines {}
        one.close()
    }

    // MARK: Text for the pane

    private func deliver(_ text: String, _ links: Links, id: String = UUID().uuidString.lowercased(), by author: ChatHelperQueue.Author = .user) async -> ConversationOutcome {
        await PaneTextDelivery.deliver(text, id: id, by: author) { try links.open() }
    }

    @Test func textForThePaneBecomesAMessage() async throws {
        try await withHelper { _, links in
            let seen = try await follow(connect(links))
            #expect(await deliver("Yes, go on", links, id: a) == .accepted)
            try await eventually { claude.messages() == [a] }
            try await eventually { seen.records.contains { $0.id == a && $0.actor == .user } }
            #expect(await deliver("From main", links, id: b, by: .agent("main")) == .accepted)
            try await eventually { seen.records.contains { $0.id == b && $0.actor == .peer(name: "main") } }
        }
    }

    @Test("@spec CHAT-2.39: While a Claude that runs in Chat waits for an answer, the application shall refuse text for its pane and give none of it to Claude.")
    func textNeverAnswersAnApproval() async throws {
        try await withHelper { _, links in
            let connection = connect(links), seen = try await follow(connection)
            try await startTurn(connection, seen)
            try claude.ask("r", "Bash", ["command": "rm a"])
            try await eventually { seen.ids.contains("call-r-approval") }
            #expect(await deliver("yes", links, id: b) == .refused("The agent in this pane is waiting for an answer. Answer it in Graftty."))
            #expect(claude.messages() == [a])
            #expect(claude.answer(to: "r") == nil)
        }
    }

    @Test func textForAHelperThatIsGoneIsRefused() async {
        let links = Links(nil)
        links.failure = POSIXError(.ECONNREFUSED)
        #expect(await deliver("Hello", links) == .refused("Claude no longer runs in Chat."))
    }

    @Test func textWithoutAnAnswerHasNoKnownResult() async throws {
        let links = Links(nil)
        async let outcome = deliver("Hello", links)
        try await eventually { links.count == 1 }
        links.replyLine(HelperCoreState(sessionID: "s", build: "1", claudeVersion: nil, isIdle: true, background: [], openAsks: [], placement: "chat"))
        try await eventually { links.sent.contains { $0.perform != nil } }
        links.breakAll()
        #expect(await outcome == .uncertain)
    }
}

/// Opens links to a helper, or to nobody when the test replies itself.
private final class Links: @unchecked Sendable {
    private let helper: ChatHelper?
    private let lock = NSLock()
    private var ends: [(requests: AsyncStream<Data>.Continuation, lines: AsyncStream<Data>.Continuation)] = []
    private var requests: [Data] = []
    private var error: (any Error)?
    /// What the helper says at once.
    var onOpen: HelperCoreState?

    init(_ helper: ChatHelper?) { self.helper = helper }

    var failure: (any Error)? {
        get { lock.withLock { error } }
        set { lock.withLock { error = newValue } }
    }
    /// Comes once, before `failure`.
    var firstFailure: (any Error)?
    var count: Int { lock.withLock { ends.count } }
    var sent: [ChatHelperRequest] { lock.withLock { requests }.compactMap { try? JSONDecoder().decode(ChatHelperRequest.self, from: $0) } }

    func open() throws -> HelperLink {
        if let firstFailure {
            self.firstFailure = nil
            throw firstFailure
        }
        if let failure { throw failure }
        let (requests, input) = AsyncStream<Data>.makeStream(), (lines, output) = AsyncStream<Data>.makeStream()
        lock.withLock { ends.append((input, output)) }
        if let onOpen { replyLine(onOpen) }
        if let helper {
            Task {
                await helper.serve(requests) { output.yield($0) }
                output.finish()
            }
        }
        return HelperLink(lines: lines, send: { [weak self] line in
            self?.lock.withLock { self?.requests.append(line) }
            input.yield(line)
        }, close: {
            input.finish()
            output.finish()
        })
    }

    func breakAll() {
        for end in lock.withLock({ ends }) {
            end.requests.finish()
            end.lines.finish()
        }
    }

    func reply(_ reply: ChatHelperReply) { replyLine(reply) }
    func replyLine(_ reply: some Encodable) {
        if let line = try? JSONEncoder().encode(reply) { _ = lock.withLock { ends.last }?.lines.yield(line) }
    }
}

/// Everything that a connection reported.
private final class Followed: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [ConversationEvent] = []
    private var ended = false

    init(_ events: AsyncStream<ConversationEvent>) {
        Task {
            for await event in events { lock.withLock { seen.append(event) } }
            lock.withLock { ended = true }
        }
    }

    var events: [ConversationEvent] { lock.withLock { seen } }
    var isFinished: Bool { lock.withLock { ended } }
    var isLoaded: Bool { events.contains(.historyLoaded) }
    var records: [ConversationRecord] { events.compactMap { if case .record(let record) = $0 { record } else { nil } } }
    var ids: [String] { records.map(\.id) }
    var notices: [String] { records.compactMap { if case .notice(let notice) = $0.body { notice.text } else { nil } } }
}
