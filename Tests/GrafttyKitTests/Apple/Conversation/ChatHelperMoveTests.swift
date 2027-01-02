import Foundation
@testable import GrafttyKit
import GrafttyProtocol
import GrafttyTestSupport
import Testing

/// Claude moves between Chat and its terminal in the same pane.
@Suite(.timeLimit(.minutes(2)))
struct ChatHelperMoveTests {
    private let folder: URL
    private let claude: StandInClaude
    private var configuration: ChatHelperConfiguration
    private let a = "11111111-1111-4111-8111-111111111111", b = "22222222-2222-4222-8222-222222222222"

    init() throws {
        folder = try makeTempDir(prefix: "chat-move").resolvingSymlinksInPath()
        let bin = folder.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        claude = try StandInClaude(in: bin)
        configuration = ChatHelperConfiguration(
            sessionID: UUID().uuidString.lowercased(), claude: claude.executable, directory: folder.path,
            environment: ["PATH": "/usr/bin:/bin", "CLAUDE_CONFIG_DIR": folder.path, "GRAFTTY_CHAT_DIRECT": "1"],
            helperBundle: folder, build: "1.2.3", stateDirectory: folder)
        configuration.patience.toEnd = .milliseconds(500)
    }

    private func withPane(_ configuration: ChatHelperConfiguration? = nil, _ body: (ChatHelper, StandInApp, Pane) async throws -> Void) async throws {
        let pane = try Pane(), helper = ChatHelper(configuration: configuration ?? self.configuration)
        let page = ChatHelperPage(input: pane.inside, output: pane.inside)
        defer { page.close() }
        await helper.use(page)
        try await helper.start()
        let app = StandInApp(helper)
        do {
            try await app.follow()
            try await body(helper, app, pane)
        } catch {
            await helper.shutDown()
            throw error
        }
        await helper.shutDown()
    }

    private func startTurn(_ app: StandInApp) async throws {
        #expect(try await app.send("Hello", id: a) == .accepted)
        try await eventually { claude.messages() == [a] }
        try claude.take(a)
        try await eventually { app.latest(a + "-started") == .turn(.started) }
    }

    private func isRunning(_ pid: pid_t) -> Bool { ProcessIdentityReader.startTimeMicroseconds(ofPID: pid) != nil }

    private func save(_ rows: [[String: Any]]) throws {
        let project = folder.appendingPathComponent("projects/\(ClaudeTranscriptLocator.slug(folder.path))")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let lines = try rows.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        try (lines.joined(separator: "\n") + "\n").write(
            to: project.appendingPathComponent("\(configuration.sessionID).jsonl"), atomically: true, encoding: .utf8)
    }

    private func asked(_ id: String, _ text: String, after parent: String? = nil) -> [String: Any] {
        ["type": "user", "uuid": id, "parentUuid": parent as Any? ?? NSNull(), "message": ["role": "user", "content": text]]
    }

    private func wrote(_ id: String, _ text: String, after parent: String) -> [String: Any] {
        ["type": "assistant", "uuid": "row-\(id)", "parentUuid": parent,
         "message": ["id": id, "role": "assistant", "content": [["type": "text", "text": text]]]]
    }

    private func placement(_ app: StandInApp) async throws -> String? {
        let count = app.states.count
        app.send(HelperCoreRequest.state)
        try await eventually { app.states.count > count }
        return app.states.last?.placement
    }

    @Test("@spec CHAT-2.41: When the user opens Claude's terminal for when Claude is idle, the helper shall wait until Claude and its background commands finish, and then resume the same session in the pane.")
    func movingWaitsUntilClaudeIsIdle() async throws {
        try await withPane { _, app, _ in
            try await startTurn(app)
            try save([asked(a, "Hello")])
            let first = try await claude.processes().claude
            try claude.say(["type": "system", "subtype": "background_tasks_changed", "tasks": [["task_id": "t"]]],
                           ["type": "system", "subtype": "task_started", "task_id": "t", "description": "Run the server"])
            try await eventually { app.latest("task-t") != nil }
            #expect(try await app.perform(.openInTerminal(.whenIdle)) == .accepted)
            try claude.finish()
            try await eventually { app.latest(a + "-ended") != nil }
            #expect(try await placement(app) == "chat")
            #expect(app.states.last?.background == ["Run the server"])
            #expect(!claude.wasStarted(2) && isRunning(first))

            try claude.say(["type": "system", "subtype": "task_notification", "task_id": "t", "status": "completed", "summary": "Done"])
            try await eventually { claude.wasStarted(2) }
            #expect(!isRunning(first))
            #expect(claude.arguments(2).starts(with: ["--resume", configuration.sessionID]) && !claude.arguments(2).contains("-p"))
            #expect(!claude.environment(2).contains("GRAFTTY_CHAT_DIRECT"))
            #expect(try await placement(app) == "terminal")
        }
    }

    @Test("@spec CHAT-2.42: When the user opens Claude's terminal at once while Claude works, the helper shall stop Claude first and never run two of them.")
    func movingAtOnceStopsClaude() async throws {
        try await withPane { _, app, _ in
            try await startTurn(app)
            #expect(try await app.send("Later", id: b, afterThisTurn: true) == .accepted)
            let first = try await claude.processes().claude
            #expect(try await app.perform(.openInTerminal(.stopNow)) == .accepted)
            try await eventually { claude.wasStarted(2) }
            #expect(!isRunning(first) && !claude.wasStarted(3))
            #expect(app.latest(a + "-ended") == .turn(.ended(.stopped)))
            #expect(app.deliveries(b).last == .held(blocked: nil))
            let reason = ConversationOutcome.refused("Claude runs in its terminal. Run it in Chat to do this here.")
            #expect(try await app.send("Hello again", id: UUID().uuidString.lowercased()) == reason)
            #expect(try await app.perform(.setModel("haiku")) == reason)
            #expect(try await app.perform(.continueAfterLimit(true)) == reason)
            #expect(try await app.perform(.takeBack(id: b)) == .accepted)
            #expect(try await app.perform(.openInTerminal(.whenIdle)) == .accepted)
            #expect(!claude.wasStarted(3))
        }
    }

    @Test("@spec CHAT-2.43: When Claude moves back to Chat, the helper shall continue the same session and report once what happened in the terminal.")
    func whatHappenedInTheTerminalIsInChat() async throws {
        try await withPane { _, app, _ in
            try await startTurn(app)
            try claude.write("m1", "One")
            try claude.finish()
            try await eventually { app.latest(a + "-ended") != nil }
            try save([asked(a, "Hello"), wrote("m1", "One", after: a)])
            #expect(try await app.perform(.openInTerminal(.whenIdle)) == .accepted)
            try await eventually { claude.wasStarted(2) }
            let second = try await claude.processes(2).claude
            try save([asked(a, "Hello"), wrote("m1", "One", after: a), asked(b, "In the terminal", after: "row-m1"), wrote("m2", "Two", after: b)])

            #expect(try await app.perform(.runInChat) == .accepted)
            try await eventually { claude.wasStarted(3) }
            #expect(!isRunning(second))
            #expect(claude.arguments(3).contains("-p") && claude.arguments(3).contains("--resume") && claude.arguments(3).contains(configuration.sessionID))
            let messages = app.records.map(\.id).filter { [b, "m1:0", "m2:0"].contains($0) }
            #expect(messages == ["m1:0", b, "m2:0"])
            #expect(try await placement(app) == "chat")
            #expect(try await app.send("Back", id: UUID().uuidString.lowercased()) == .accepted)
            try await eventually { claude.messages(3).count == 1 }
        }
    }

    /// The last turn hit a limit that resets in an hour.
    private func withPaneAtLimit(patienceToEnd: Duration = .milliseconds(500), _ body: (StandInApp, TestClock, _ reset: Date) async throws -> Void) async throws {
        let clock = TestClock(), reset = clock.start + 3600
        var configuration = configuration
        configuration.clock = .init(now: { clock.now }, sleep: clock.sleep)
        configuration.patience.toEnd = patienceToEnd
        try claude.set("answer.get_settings", #"{"applied":{"model":"haiku","effort":"low"}}"#)
        try await withPane(configuration) { _, app, _ in
            try await eventually { app.settings?.model == "haiku" }
            try await startTurn(app)
            try claude.reachLimit(resetsAt: reset)
            try await eventually { app.latest(a + "-ended") != nil }
            try await body(app, clock, reset)
        }
    }

    private func sendWithFile(_ app: StandInApp) async throws {
        let files = [AgentChatDocument(name: "notes.txt", data: Data("Some notes".utf8))]
        #expect(try await app.perform(.send(id: b, text: "Go on", files: files, images: [], afterThisTurn: false)) == .accepted)
    }

    @Test("@spec CHAT-2.61: When Claude moves to its terminal at a usage limit, the helper shall stop waiting for the reset, show each waiting message as held, and send nothing by itself, also after Claude moves back to Chat.", arguments: [AgentMove.whenIdle, .stopNow], [true, false])
    func movingEndsTheWaitForALimit(move: AgentMove, hasMessage: Bool) async throws {
        try await withPaneAtLimit { app, clock, reset in
            #expect(try await app.perform(.continueAfterLimit(true)) == .accepted)
            if hasMessage {
                try await sendWithFile(app)
                #expect(app.waitsUntil(b) == reset)
            } else {
                #expect(app.settings?.continuesAt == reset)
            }

            #expect(try await app.perform(.openInTerminal(move)) == .accepted)
            try await eventually { claude.wasStarted(2) }
            #expect(app.settings?.continuesAt == nil && app.waitsUntil(b) == nil)
            if hasMessage { #expect(app.deliveries(b).last == .held(blocked: "It had a file that Graftty no longer has. Send it again with the file.")) }
            clock.now = reset
            #expect(try await app.perform(.runInChat) == .accepted)
            try await eventually { claude.wasStarted(3) }
            _ = try await app.perform(.setModel("haiku"))
            #expect(claude.messages(3) == [])
        }
    }

    @Test func aLimitThatResetsWhileClaudeMovesSendsNothing() async throws {
        try claude.set("lingers")
        try await withPaneAtLimit(patienceToEnd: .seconds(1)) { app, clock, reset in
            try await sendWithFile(app)
            async let moved = app.perform(.openInTerminal(.stopNow))
            let deadline = ContinuousClock.now + .seconds(20)
            while try await placement(app) == "chat" { try #require(ContinuousClock.now < deadline, "Claude did not begin to move.") }
            clock.now = reset
            #expect(try await moved == .accepted)
            #expect(app.deliveries(b).last != .sending && app.waitsUntil(b) == nil)
            #expect(claude.messages() == [a])
        }
    }

    @Test(arguments: [true, false])
    func aTerminalThatCannotOpenKeepsTheWaitForALimit(hasMessage: Bool) async throws {
        try await withPaneAtLimit { app, clock, reset in
            #expect(try await app.perform(.continueAfterLimit(true)) == .accepted)
            if hasMessage { try await sendWithFile(app) }
            try claude.unset("claude")
            let outcome = try await app.perform(.openInTerminal(.whenIdle))
            guard case .refused = outcome else { Issue.record("The terminal opened: \(outcome)"); return }
            #expect(hasMessage ? app.waitsUntil(b) == reset : app.settings?.continuesAt == reset)
            _ = try StandInClaude(in: claude.folder)
            clock.now = reset
            try await eventually { claude.messages(2).count == 1 }
            let content = (claude.heard(2).last { $0["type"] as? String == "user" }?["message"] as? [String: Any])?["content"] as? [[String: Any]]
            #expect(content?.compactMap { $0["type"] as? String } == (hasMessage ? ["text", "document"] : ["text"]))
        }
    }

    @Test func aMessageThatWasSentAgainKeepsItsIDAfterClaudeSavedIt() async throws {
        try claude.set("answer.cancel_async_message", #"{"cancelled":true}"#)
        var given = ""
        try await withPane { _, app, _ in
            try await startTurn(app)
            _ = try await app.send("Also this", id: b)
            try await eventually { claude.messages() == [a, b] }
            _ = try await app.perform(.takeBack(id: b))
            _ = try await app.send("Also that", id: b)
            try await eventually { claude.messages().count == 3 }
            given = try #require(claude.messages().last)
        }
        #expect(given != b)
        try save([asked(a, "Hello"), wrote("m1", "One", after: a), asked(given, "Also that", after: "row-m1"), wrote("m2", "Two", after: given)])
        try await withPane { _, app, _ in
            #expect(app.deliveries(b).last == .seen)
            #expect(!app.records.contains { $0.id.hasPrefix(given) })
        }
    }

    @Test func aMessageThatClaudeSavedWasRead() async throws {
        try await withPane { _, app, _ in
            try await startTurn(app)
            #expect(try await app.send("Also this", id: b) == .accepted)
            try await eventually { claude.messages() == [a, b] }
        }
        try save([asked(a, "Hello"), wrote("m1", "One", after: a), asked(b, "Also this", after: "row-m1"), wrote("m2", "Two", after: b)])
        try await withPane { _, app, _ in
            #expect(app.deliveries(b).last == .seen)
            #expect(app.latest("m1:0") != nil && app.latest("m2:0") != nil)
            let again = try await app.send("Also this", id: b)
            #expect(again == .accepted && claude.messages(2) == [])
        }
    }

    @Test func claudeAnswersItsLastBackgroundTaskBeforeItMoves() async throws {
        func state(_ state: String) -> [String: Any] { ["type": "system", "subtype": "session_state_changed", "state": state] }
        try await withPane { _, app, _ in
            try await startTurn(app)
            try claude.say(state("running"), ["type": "system", "subtype": "background_tasks_changed", "tasks": [["task_id": "t"]]],
                           ["type": "system", "subtype": "task_started", "task_id": "t", "description": "Run the tests"])
            try await eventually { app.latest("task-t") != nil }
            #expect(try await app.perform(.openInTerminal(.whenIdle)) == .accepted)
            try claude.finish()
            try claude.say(["type": "system", "subtype": "task_notification", "task_id": "t", "status": "completed", "summary": "Done"])
            try await eventually { app.latest("task-t") == .task(.init(name: "Run the tests", isRunning: false)) }
            #expect(try await placement(app) == "chat")
            try claude.write("m9", "The tests pass")
            try claude.finish()
            try claude.say(state("idle"))
            try await eventually { claude.wasStarted(2) }
            #expect(app.latest("m9-ended") == .turn(.ended(.completed)))
        }
    }

    @Test(arguments: [true, false])
    func aClaudeThatFailsStillMoves(isWorking: Bool) async throws {
        if !isWorking { try claude.set("mute") }
        try await withPane { _, app, _ in
            let first = try await claude.processes().claude
            if isWorking { try await startTurn(app) } else { #expect(try await app.send("Hello", id: a) == .accepted) }
            #expect(try await app.perform(.openInTerminal(.whenIdle)) == .accepted)
            kill(first, SIGKILL)
            try await eventually { claude.wasStarted(2) }
            #expect(!claude.arguments(2).contains("-p"))
        }
    }

    @Test func whatHappenedInTheTerminalIsInChatWhenChatWasEmpty() async throws {
        try save([asked("old", "Before"), wrote("m0", "Old answer", after: "old")])
        try await withPane { _, app, _ in
            _ = try await claude.processes()
            #expect(try await app.perform(.openInTerminal(.whenIdle)) == .accepted)
            _ = try await claude.processes(2)
            try save([asked("old", "Before"), wrote("m0", "Old answer", after: "old"),
                      asked(b, "In the terminal", after: "row-m0"), wrote("m2", "Two", after: b)])
            #expect(try await app.perform(.runInChat) == .accepted)
            #expect(app.records.map(\.id).filter { ["old", "m0:0", b, "m2:0"].contains($0) } == [b, "m2:0"])
        }
    }

    @Test func whatClaudeTookBackInTheTerminalIsNotInChat() async throws {
        try await withPane { _, app, _ in
            _ = try await claude.processes()
            #expect(try await app.perform(.openInTerminal(.whenIdle)) == .accepted)
            _ = try await claude.processes(2)
            try save([asked(a, "Hello"), wrote("m1", "Broken", after: a),
                      wrote("m2", "Whole", after: "row-m1").merging(["supersedesUuids": ["row-m1"]]) { $1 }])
            #expect(try await app.perform(.runInChat) == .accepted)
            #expect(app.events.contains(.removed(id: "m1:0")) && app.latest("m2:0") != nil)
        }
    }

    @Test func claudeKeepsTheModeThatTheUserChoseInTheTerminal() async throws {
        try await withPane { _, app, _ in
            _ = try await claude.processes()
            #expect(try await app.perform(.setMode("acceptEdits")) == .accepted)
            #expect(try await app.perform(.openInTerminal(.whenIdle)) == .accepted)
            _ = try await claude.processes(2)
            #expect(claude.arguments(2).contains("acceptEdits"))
            try save([asked(a, "Hello").merging(["permissionMode": "acceptEdits"]) { $1 }, wrote("m1", "One", after: a),
                      ["type": "permission-mode", "permissionMode": "default"]])
            #expect(try await app.perform(.runInChat) == .accepted)
            try await eventually { claude.wasStarted(3) }
            #expect(claude.arguments(3).contains("default") && !claude.arguments(3).contains("acceptEdits"))
        }
    }

    @Test func whatClaudeFinishedWhileTheHelperWasGoneIsWhole() async throws {
        let files = folder.appendingPathComponent("chat/\(configuration.sessionID)")
        try PrivateFile.ensureDirectory(at: files)
        var log = ChatHelperLog(file: files.appendingPathComponent("log.jsonl"))
        let step = ConversationStep(tool: "Bash", command: "ls", state: .running)
        for event: ConversationEvent in [
            .record(.init(id: a, turnID: a, actor: .user, body: .message(.init(text: "Hello", submissionID: a, delivery: .seen)))),
            .record(.init(id: a + "-started", turnID: a, causeID: a, actor: .user, body: .turn(.started))),
            .record(.init(id: "m1:0", turnID: a, actor: .agent, body: .step(step))),
            .record(.init(id: "m2:0", turnID: a, actor: .agent, body: .message(.init(text: "", isComplete: false)))),
            .textDelta(id: "m2:0", delta: "The fold"),
        ] { _ = log.append(event) }
        try save([asked(a, "Hello"),
                  ["type": "assistant", "uuid": "row-m1", "parentUuid": a, "message": ["id": "m1", "role": "assistant", "content": [
                      ["type": "tool_use", "id": "c1", "name": "Bash", "input": ["command": "ls"]]]]],
                  ["type": "user", "uuid": "result-c1", "parentUuid": "row-m1", "message": ["role": "user", "content": [
                      ["type": "tool_result", "tool_use_id": "c1", "content": "a"]]]],
                  wrote("m2", "The folder holds a.", after: "result-c1")])
        try await withPane { _, app, _ in
            guard case .step(let step) = app.latest("m1:0"), case .message(let message) = app.latest("m2:0") else { return #expect(Bool(false)) }
            #expect(step.state == .finished)
            #expect(message.text == "The folder holds a." && message.isComplete)
            #expect(app.records.filter { $0.id == a + "-started" }.count == 1)
        }
    }

    @Test func whatRanInTheTerminalEndsWithIt() async throws {
        try await withPane { _, app, _ in
            try await startTurn(app)
            try claude.finish()
            try await eventually { app.latest(a + "-ended") != nil }
            #expect(try await app.perform(.openInTerminal(.whenIdle)) == .accepted)
            _ = try await claude.processes(2)
            try save([asked(a, "Hello"), asked(b, "Watch the log", after: a)] + watchedCommand(after: b))
            #expect(try await app.perform(.runInChat) == .accepted)
            #expect(app.latest("task-log") == .task(.init(name: "Watch the log", isRunning: false)))
            _ = try await claude.processes(3)
            #expect(try await app.perform(.openInTerminal(.whenIdle)) == .accepted)
            _ = try await claude.processes(4)
            try save([asked(a, "Hello"), asked(b, "Watch the log", after: a)] + watchedCommand(after: b)
                + [asked("again", "In the terminal again", after: "news-w"), wrote("m3", "Three", after: "again")])
            #expect(try await app.perform(.runInChat) == .accepted)
            #expect(app.records.map(\.id).filter { ["again", "m3:0"].contains($0) } == ["again", "m3:0"])
            #expect(app.records.filter { $0.id == "task-log" && $0.body == .task(.init(name: "Watch the log", isRunning: false)) }.count == 1)
        }
    }

    @Test func aHelperThatEndsWaitsForTheMove() async throws {
        try await withPane { helper, app, _ in
            _ = try await claude.processes()
            try claude.set("lingers")
            #expect(try await app.perform(.openInTerminal(.stopNow)) == .accepted)
            let second = try await claude.processes(2).claude
            app.send(ChatHelperRequest(perform: .init(id: UUID(), command: .runInChat)))
            let isMoving = try await app.perform(.runInChat)
            #expect(isMoving == .refused("Claude is moving. Try again in a moment."))
            await helper.shutDown()
            #expect(!isRunning(second) && !claude.wasStarted(3))
        }
    }

    @Test func everyVersionOfTheAppCanMoveClaude() async throws {
        try await withPane { _, app, _ in
            _ = try await claude.processes()
            app.send(HelperCoreRequest.move(.stopNow))
            try await eventually { app.states.last?.placement == "terminal" }
            _ = try await claude.processes(2)
            app.send(HelperCoreRequest.move(.stopNow))
            try await eventually { app.states.last?.placement == "chat" }
            try await eventually { claude.wasStarted(3) }
        }
    }

    @Test func theEndOfClaudeInItsTerminalEndsTheHelper() async throws {
        try await withPane { helper, app, pane in
            try await startTurn(app)
            try claude.set("exits", "7")
            #expect(try await app.perform(.openInTerminal(.stopNow)) == .accepted)
            for _ in 0..<500 where await helper.exitStatus == nil { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await helper.exitStatus == 7)
            #expect(!claude.wasStarted(3))
            _ = pane.shown()
            await helper.shutDown()
            // Claude's last words stay.
            #expect(pane.shown() == "")
        }
    }

    @Test func whatClaudeLeftRunningInItsTerminalEndsWithTheHelper() async throws {
        try await withPane { helper, app, _ in
            _ = try await claude.processes()
            try claude.set("leaves")
            #expect(try await app.perform(.openInTerminal(.stopNow)) == .accepted)
            let left = try await claude.processes(2).child
            for _ in 0..<500 where await helper.exitStatus == nil { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await helper.exitStatus == 0)
            await helper.shutDown()
            defer { if isRunning(left) { kill(left, SIGKILL) } }
            try await eventually(within: .seconds(5)) { !isRunning(left) }
        }
    }

    @Test func aHelperThatEndedDoesNotMoveClaude() async throws {
        try await withPane { helper, app, pane in
            _ = try await claude.processes()
            #expect(try await app.perform(.openInTerminal(.stopNow)) == .accepted)
            _ = try await claude.processes(2)
            await helper.shutDown()
            _ = pane.shown()
            #expect(try await app.perform(.runInChat) == .refused("Claude is closing."))
            #expect(pane.shown() == "")
        }
    }

    @Test func aHelperThatEndsAlsoEndsClaudeInItsTerminal() async throws {
        var second: pid_t = 0
        try await withPane { _, app, _ in
            _ = try await claude.processes()
            #expect(try await app.perform(.openInTerminal(.stopNow)) == .accepted)
            second = try await claude.processes(2).claude
        }
        #expect(second > 0 && !isRunning(second))
    }

    @Test func claudeStaysInChatWhenItsTerminalCannotOpen() async throws {
        let helper = ChatHelper(configuration: configuration)
        try await helper.start()
        let app = StandInApp(helper)
        try await app.follow()
        #expect(try await app.perform(.openInTerminal(.stopNow)) == .refused("Claude's terminal can't open here."))
        #expect(!claude.wasStarted(2))
        await helper.shutDown()
    }

    @Test func thePaneHasItsOwnSettingsInTheTerminalAndAfterTheHelper() async throws {
        let pane = try Pane(), before = pane.settings
        let page = ChatHelperPage(input: pane.inside, output: pane.inside)
        page.open()
        page.close()
        #expect(pane.settings == before)
        var changed = termios()
        tcgetattr(pane.inside, &changed)
        cfmakeraw(&changed)
        tcsetattr(pane.inside, TCSANOW, &changed)
        page.open()
        page.close()
        #expect(pane.settings == before)
    }
}

private final class Pane: @unchecked Sendable {
    let outside: Int32, inside: Int32

    init() throws {
        var outside: Int32 = -1, inside: Int32 = -1
        try #require(openpty(&outside, &inside, nil, nil, nil) == 0)
        (self.outside, self.inside) = (outside, inside)
        _ = fcntl(outside, F_SETFL, O_NONBLOCK)
    }

    /// What was written since the last time.
    func shown() -> String {
        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        let count = read(outside, &bytes, bytes.count)
        return String(decoding: bytes.prefix(max(0, count)), as: UTF8.self)
    }

    deinit {
        close(outside)
        close(inside)
    }

    var settings: [tcflag_t] {
        var settings = termios()
        tcgetattr(inside, &settings)
        // The system sets PENDIN itself.
        return [settings.c_iflag, settings.c_oflag, settings.c_lflag & ~tcflag_t(PENDIN)]
    }
}
