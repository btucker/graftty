import Foundation
@testable import GrafttyKit
import GrafttyProtocol
import GrafttyTestSupport
import os
import Testing

/// Each test plays both Claude and the Graftty app.
@Suite(.timeLimit(.minutes(2)))
struct ChatHelperTests {
    private let folder: URL
    private let claude: StandInClaude
    private var configuration: ChatHelperConfiguration
    private let a = "11111111-1111-4111-8111-111111111111", b = "22222222-2222-4222-8222-222222222222"

    init() throws {
        folder = try makeTempDir(prefix: "chat-helper").resolvingSymlinksInPath()
        let bin = folder.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        claude = try StandInClaude(in: bin)
        configuration = ChatHelperConfiguration(
            sessionID: UUID().uuidString.lowercased(), claude: claude.executable, directory: folder.path,
            environment: ["PATH": "/usr/bin:/bin", "CLAUDE_CONFIG_DIR": folder.path], helperBundle: folder, build: "1.2.3", stateDirectory: folder)
        configuration.patience.toEnd = .milliseconds(500)
    }

    private var files: URL { folder.appendingPathComponent("chat/\(configuration.sessionID)") }

    /// Ends the helper whatever happens, so no process outlives the test.
    private func withHelper(
        _ configuration: ChatHelperConfiguration? = nil, _ body: (ChatHelper, StandInApp) async throws -> Void
    ) async throws {
        let helper = ChatHelper(configuration: configuration ?? self.configuration)
        try await helper.start()
        let app = StandInApp(helper)
        do {
            try await app.follow()
            try await body(helper, app)
        } catch {
            await helper.shutDown()
            throw error
        }
        await helper.shutDown()
    }

    /// Sends a message that Claude takes in, so that it works.
    private func startTurn(_ app: StandInApp, start: Int = 1) async throws {
        #expect(try await app.send("Hello", id: a) == .accepted)
        try await eventually { claude.messages(start) == [a] }
        try claude.take(a, start: start)
        try await eventually { app.latest(a + "-started") == .turn(.started) }
    }

    private func isRunning(_ pid: pid_t) -> Bool { ProcessIdentityReader.startTimeMicroseconds(ofPID: pid) != nil }

    // MARK: Connections

    @Test("@spec CHAT-2.23: When Graftty connects again to a Claude that runs in Chat, the helper shall send each event after the last one that Graftty has exactly once, while Claude keeps working.")
    func aNewConnectionContinuesWhereTheLastOneStopped() async throws {
        try await withHelper { helper, app in
            try await startTurn(app)
            try claude.write("m1", "One")
            try await eventually { app.latest("m1:0") != nil }
            let last = try #require(app.entries.last?.number), log = try #require(app.replies.lazy.compactMap(\.following).first?.log)
            await app.disconnect()
            try claude.write("m2", "Two")
            try claude.write("m3", "Three")

            let again = StandInApp(helper)
            try await again.follow(log: log, after: last)
            try await eventually { again.latest("m3:0") != nil }
            try claude.finish()
            try await eventually { again.latest(a + "-ended") == .turn(.ended(.completed)) }
            #expect(again.replies.first?.following?.isResumed == true)
            #expect(again.entries.map(\.number) == Array((last + 1)..<(last + 1 + again.entries.count)))
            #expect(again.records.map(\.id).filter { $0.hasPrefix("m") } == ["m2:0", "m3:0"])

            let stranger = StandInApp(helper)
            try await stranger.follow(log: "another", after: last)
            #expect(stranger.replies.first?.following?.isResumed == false)
            #expect(stranger.records.map(\.id).filter { $0.hasPrefix("m") } == ["m1:0", "m2:0", "m3:0"])
        }
    }

    @Test func everyVersionOfTheAppCanAskForTheState() async throws {
        try await withHelper { _, app in
            try await startTurn(app)
            try claude.ask("r", "Bash", ["command": "rm a"])
            try await eventually { app.latest("call-r-approval") != nil }
            app.sendLine(#"{"state":{}}"#)
            try await eventually { app.states.count == 1 }
            let state = app.states[0]
            #expect(state.sessionID == configuration.sessionID && state.build == "1.2.3" && state.claudeVersion == "2.1.358")
            #expect(!state.isIdle && state.openAsks.map(\.id) == ["call-r-approval"] && state.placement == "chat")
            app.sendLine(#"{"answer":{"answerID":"n","askID":"call-r-approval","decision":"decline"}}"#)
            try await eventually { app.states.count == 2 }
            #expect(app.states[1].openAsks == [])
            try await eventually { claude.answer(to: "r")?["subtype"] as? String == "success" }
            app.sendLine(#"{"fromTheFuture":{"x":1}}"#)
            app.sendLine("not even JSON")
            try await eventually { app.replies.filter { $0.isUnsupported == true }.count == 2 }
        }
    }

    // MARK: Messages

    @Test("@spec CHAT-2.24: When Graftty sends a message that the helper already knows and does not hold, the helper shall not give it to Claude again, also after the helper starts again.")
    func aMessageIsDeliveredOnce() async throws {
        try await withHelper { _, app in
            try await startTurn(app)
            #expect(try await app.send("Hello", id: a) == .accepted)
            try claude.finish()
            #expect(try await app.send("Hello", id: a) == .accepted)
            #expect(try await app.send("Next", id: b) == .accepted)
            try await eventually { claude.messages().contains(b) }
            #expect(claude.messages() == [a, b])
            #expect(app.deliveries(a) == [.sending, .seen])
        }
        try await withHelper { _, app in
            #expect(app.deliveries(b).last == .uncertain)
            #expect(try await app.send("Hello", id: a) == .accepted)
            #expect(try await app.send("Next", id: b) == .uncertain)
            _ = try await app.perform(.setModel("haiku"))
            #expect(claude.messages(2) == [])
        }
    }

    @Test("@spec CHAT-2.25: When the user sends a held message, the helper shall give Claude the text of that command, and report that it was sent before its turn starts.")
    func aHeldMessageIsReleasedByItsOwnID() async throws {
        try await withHelper { _, app in
            try await startTurn(app)
            #expect(try await app.send("Later", id: b, afterThisTurn: true) == .accepted)
            #expect(app.deliveries(b) == [.queued])
        }
        var seen: [ConversationRecord] = []
        try await withHelper { helper, app in
            #expect(app.deliveries(b) == [.held(blocked: nil)])
            #expect(app.records.first { $0.id == b }?.turnID == nil)
            let c = UUID().uuidString.lowercased()
            #expect(try await app.send("New", id: c) == .accepted)
            try await eventually { claude.messages(2) == [c] }
            #expect(app.deliveries(b) == [.held(blocked: nil)])
            #expect(try await app.send("Later, as the user sees it", id: b) == .accepted)
            try await eventually { claude.messages(2) == [c, b] }
            let content = (claude.heard(2).last?["message"] as? [String: Any])?["content"] as? [[String: Any]]
            #expect(content?.compactMap { $0["text"] as? String } == ["Later, as the user sees it"])
            try claude.take(b, "Later, as the user sees it", start: 2)
            try await eventually { app.latest(b + "-started") != nil }
            seen = app.records.filter { $0.id.hasPrefix(b) }
            #expect(app.deliveries(b) == [.held(blocked: nil), .sending, .seen])
            #expect(seen.map(\.id) == [b, b, b, b + "-started"])

            let later = StandInApp(helper)
            try await later.follow()
            #expect(later.records.filter { $0.id.hasPrefix(b) }.suffix(3) == seen.suffix(3))
        }
    }

    @Test func whatTheUserDidNotTypeCannotBeReleased() async throws {
        try await withHelper { _, app in
            try await startTurn(app)
            _ = try await app.send("From main", id: b, afterThisTurn: true, by: .agent("main"))
        }
        try await withHelper { _, app in
            let reason = "This came from another agent, so it can't be sent as yours."
            #expect(app.deliveries(b) == [.held(blocked: reason)])
            #expect(try await app.send("From main", id: b) == .refused(reason))
            #expect(try await app.perform(.edit(id: b, text: "Mine now")) == .refused(reason))
            _ = try await app.perform(.setModel("haiku"))
            #expect(claude.messages(2) == [])
            #expect(try await app.perform(.takeBack(id: b)) == .accepted)
            #expect(app.events.last == .removed(id: b))
        }
    }

    @Test func aMessageForLaterWaitsForTheEndOfTheTurn() async throws {
        try await withHelper { _, app in
            try await startTurn(app)
            _ = try await app.send("Later", id: b, afterThisTurn: true)
            _ = try await app.perform(.setModel("haiku"))
            #expect(claude.messages() == [a])
            #expect(try await app.perform(.edit(id: b, text: "Later, changed")) == .accepted)
            #expect(try await app.perform(.edit(id: b, text: " ")) == .refused("There is nothing to send."))
            try claude.finish()
            try await eventually { claude.messages() == [a, b] }
            let content = (claude.heard().last { $0["type"] as? String == "user" }?["message"] as? [String: Any])?["content"] as? [[String: Any]]
            #expect(content?.first?["text"] as? String == "Later, changed")
        }
    }

    @Test("@spec CHAT-2.26: When the user takes back a message that Claude has not read, the helper shall report it as removed only after Claude confirms that it dropped the message.")
    func aMessageIsTakenBackOnlyWhenClaudeDropsIt() async throws {
        try await withHelper { _, app in
            try await startTurn(app)
            _ = try await app.send("Also this", id: b)
            try claude.set("answer.cancel_async_message", #"{"cancelled":false}"#)
            #expect(try await app.perform(.takeBack(id: b)) == .refused("Claude is already reading this message."))
            #expect(!app.events.contains(.removed(id: b)))
            try claude.set("answer.cancel_async_message", #"{"cancelled":true}"#)
            #expect(try await app.perform(.edit(id: b, text: "Also that")) == .accepted)
            try await eventually { claude.messages().count == 3 }
            let changed = try #require(claude.messages().last)
            #expect(Set(claude.messages()).count == 3)
            #expect(try await app.perform(.takeBack(id: b)) == .accepted)
            #expect(app.events.last == .removed(id: b))
            #expect(claude.requests("cancel_async_message").compactMap { $0["message_uuid"] as? String } == [b, b, changed])
            #expect(try await app.perform(.takeBack(id: a)) == .refused("Claude is already reading this message."))
        }
    }

    @Test func takingBackHasNoKnownResultWhenClaudeEndsFirst() async throws {
        try await withHelper { _, app in
            try await startTurn(app)
            _ = try await app.send("Also this", id: b)
            try await eventually { claude.messages() == [a, b] }
            try claude.set("mute")
            async let outcome = app.perform(.takeBack(id: b))
            try await eventually { !claude.requests("cancel_async_message").isEmpty }
            kill(try await claude.processes().claude, SIGKILL)
            #expect(try await outcome == .uncertain)
            #expect(app.deliveries(b).last == .uncertain)
        }
    }

    @Test("@spec CHAT-2.35: When Graftty reads the history of a Claude in Chat again, also after the helper starts again, the helper shall name the files and images of each message.")
    func theHistoryNamesTheFilesOfAMessage() async throws {
        let names = ["Image", "notes.txt"]
        func shown(_ app: StandInApp) -> [String]? { if case .message(let message) = app.latest(a) { message.attachments } else { nil } }
        try await withHelper { helper, app in
            _ = try await app.perform(.send(id: a, text: "Look", files: [.init(name: names[1], data: Data("Some notes".utf8))],
                                            images: [Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])], afterThisTurn: false))
            try await eventually { claude.messages() == [a] }
            // It can return the text alone.
            try claude.take(a, "Look")
            try await eventually { app.deliveries(a).last == .seen }
            #expect(shown(app) == names)
            let again = StandInApp(helper)
            try await again.follow()
            #expect(shown(again) == names)
            await again.disconnect()
        }
        try await withHelper { _, app in #expect(shown(app) == names && app.deliveries(a).last == .seen) }
    }

    @Test(arguments: [(ChatHelperQueue.Author.agent("main"), ConversationActor.peer(name: "main")), (.graftty, .graftty)])
    func whatTheUserDidNotWriteNeverShowsAsTheirs(author: ChatHelperQueue.Author, actor: ConversationActor) async throws {
        try await withHelper { _, app in
            _ = try await app.send("Look at the build", id: a, by: author)
            try await eventually { claude.messages() == [a] }
            try claude.take(a, "Look at the build")
            try await eventually { app.deliveries(a).last == .seen }
            #expect(app.records.filter { $0.id == a }.map(\.actor) == [actor, actor])
        }
    }

    @Test func aMessageForLaterFollowsATypedCommand() async throws {
        try await withHelper { _, app in
            _ = try await app.send("/context", id: a)
            try await eventually { claude.messages() == [a] }
            _ = try await app.send("Later", id: b, afterThisTurn: true)
            try claude.take(a, "<command-name>/context</command-name>\n<command-args></command-args>")
            try claude.finish()
            try await eventually { claude.messages() == [a, b] }
            #expect(app.latest(a) == .notice(.init(text: "/context")))
        }
    }

    @Test func aMessageForLaterFollowsOneThatWasTakenBack() async throws {
        try claude.set("answer.cancel_async_message", #"{"cancelled":true}"#)
        try await withHelper { _, app in
            _ = try await app.send("Hello", id: a)
            try await eventually { claude.messages() == [a] }
            _ = try await app.send("Later", id: b, afterThisTurn: true)
            #expect(try await app.perform(.takeBack(id: a)) == .accepted)
            try await eventually { claude.messages() == [a, b] }
        }
    }

    @Test("@spec CHAT-2.59: When the user takes a message back and then sends it again, the helper shall give Claude the text and files of that send, once.", arguments: [true, false])
    func aMessageTakenBackCanBeSentAgain(claudeHadIt: Bool) async throws {
        try claude.set("answer.cancel_async_message", #"{"cancelled":true}"#)
        try await withHelper { _, app in
            try await startTurn(app)
            #expect(try await app.send("Also this", id: b, afterThisTurn: !claudeHadIt) == .accepted)
            try await eventually { claude.messages() == (claudeHadIt ? [a, b] : [a]) }
            #expect(try await app.perform(.takeBack(id: b)) == .accepted)
            let again = ConversationCommand.send(id: b, text: "Also that", files: [.init(name: "notes.txt", data: Data("Some notes".utf8))], images: [], afterThisTurn: false)
            for _ in 1...2 { #expect(try await app.perform(again) == .accepted) }
            _ = try await app.perform(.setModel("haiku"))
            let given = claude.messages(), last = try #require(given.last)
            #expect(given.count == (claudeHadIt ? 3 : 2) && Set(given).count == given.count)
            #expect(sentContent(last).compactMap { $0["type"] as? String } == ["text", "document"])
            #expect(sentContent(last).first?["text"] as? String == "Also that")
            guard case .message(let message) = app.latest(b) else { Issue.record("The message is gone."); return }
            #expect(message.text == "Also that" && message.attachments == ["notes.txt"] && !message.startsNextTurn)
            try claude.finish()
            try claude.take(last, "Also that")
            try await eventually { app.latest(b + "-started") == .turn(.started) }
            #expect(app.deliveries(b).last == .seen)
            #expect(last == b || !app.records.contains { $0.id == last })
        }
    }

    @Test func whatAnotherAgentSendsAgainStaysTakenBack() async throws {
        try await withHelper { _, app in
            try await startTurn(app)
            _ = try await app.send("From main", id: b, afterThisTurn: true, by: .agent("main"))
            #expect(try await app.perform(.takeBack(id: b)) == .accepted)
            #expect(try await app.send("From main", id: b, by: .agent("main")) == .accepted)
            _ = try await app.perform(.setModel("haiku"))
            #expect(claude.messages() == [a])
            #expect(app.records.last { $0.id == b }.map(\.actor) == .peer(name: "main") && app.deliveries(b) == [.queued])
        }
    }

    // MARK: A usage limit

    private func sentContent(_ id: String) -> [[String: Any]] {
        let message = claude.heard().last { $0["uuid"] as? String == id && $0["type"] as? String == "user" }?["message"] as? [String: Any]
        return message?["content"] as? [[String: Any]] ?? []
    }

    private func configuration(with clock: TestClock) -> ChatHelperConfiguration {
        var configuration = configuration
        configuration.clock = .init(now: { clock.now }, sleep: clock.sleep)
        return configuration
    }

    /// The last turn hit a limit that resets in an hour.
    private func withLimit(
        start: Int = 1, before: (StandInApp) async throws -> Void = { _ in }, _ body: (StandInApp, TestClock) async throws -> Void
    ) async throws {
        let clock = TestClock()
        try claude.set("answer.get_settings", #"{"applied":{"model":"haiku","effort":"low"}}"#)
        try await withHelper(configuration(with: clock)) { _, app in
            try await eventually { app.settings?.model == "haiku" }
            try await startTurn(app, start: start)
            try await before(app)
            try claude.reachLimit(resetsAt: clock.start + 3600, start: start)
            try await eventually { app.latest(a + "-ended") == .turn(.ended(.failed("No more for now."))) }
            try await body(app, clock)
        }
    }

    /// Proves that Claude gets nothing more, because it answers in order.
    private func settledMessages(_ app: StandInApp) async throws -> [String] {
        _ = try await app.perform(.setModel("haiku"))
        return claude.messages()
    }

    @Test("@spec CHAT-2.57: While Claude is at a usage limit with a known reset time, the helper shall hold each new message with its files, say until when it waits, and give it to Claude once when the limit resets.")
    func aMessageWaitsForTheReset() async throws {
        try await withLimit { app, clock in
            let reset = clock.start + 3600
            let files = [AgentChatDocument(name: "notes.txt", data: Data("Some notes".utf8))]
            #expect(try await app.perform(.send(id: b, text: "Go on", files: files, images: [], afterThisTurn: false)) == .accepted)
            #expect(app.deliveries(b) == [.held(blocked: nil)])
            #expect(app.waitsUntil(b) == reset)
            app.send(HelperCoreRequest.state)
            try await eventually { app.states.last?.isIdle == false }
            clock.now = reset - 1
            #expect(try await settledMessages(app) == [a])
            clock.now = reset
            try await eventually { claude.messages() == [a, b] }
            #expect(sentContent(b).compactMap { $0["type"] as? String } == ["text", "document"])
            #expect(app.deliveries(b).last == .sending)
            #expect(app.waitsUntil(b) == nil)
            #expect(try await settledMessages(app) == [a, b])
        }
    }

    @Test func aMessageForLaterWaitsForTheResetToo() async throws {
        try await withLimit(before: { app in _ = try await app.send("Later", id: b, afterThisTurn: true) }) { app, clock in
            try await eventually { app.deliveries(b).last == .held(blocked: nil) }
            #expect(app.waitsUntil(b) == clock.start + 3600)
            #expect(try await settledMessages(app) == [a])
            clock.now = clock.start + 3600
            try await eventually { claude.messages() == [a, b] }
        }
    }

    @Test func aWaitingMessageCanBeChangedTakenBackOrSentAtOnce() async throws {
        try await withLimit { app, clock in
            let image = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]), c = UUID().uuidString.lowercased()
            _ = try await app.perform(.send(id: b, text: "", files: [], images: [image], afterThisTurn: false))
            _ = try await app.send("Another", id: c)
            #expect(try await app.perform(.edit(id: c, text: "Another one")) == .accepted)
            #expect(app.waitsUntil(c) == clock.start + 3600)
            #expect(try await app.perform(.takeBack(id: c)) == .accepted)
            #expect(try await app.send("", id: b) == .accepted)
            try await eventually { claude.messages() == [a, b] }
            #expect(sentContent(b).compactMap { $0["type"] as? String } == ["image"])
            clock.now = clock.start + 3600
            #expect(try await settledMessages(app) == [a, b])
        }
    }

    /// Until `body` ends, nothing can be saved.
    private func withoutSaving(_ body: () async throws -> Void) async throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: files.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: files.path) }
        try await body()
    }

    @Test func aWaitingMessageKeepsItsFilesWhenSendingItAtOnceFails() async throws {
        try await withLimit { app, clock in
            let files = [AgentChatDocument(name: "notes.txt", data: Data("Some notes".utf8))]
            _ = try await app.perform(.send(id: b, text: "Go on", files: files, images: [], afterThisTurn: false))
            try await withoutSaving {
                let outcome = try await app.send("Go on", id: b)
                #expect(outcome == .refused("Graftty couldn't save this message."))
            }
            clock.now = clock.start + 3600
            try await eventually { claude.messages() == [a, b] }
            #expect(sentContent(b).compactMap { $0["type"] as? String } == ["text", "document"])
        }
    }

    @Test func aMessageSentAtOnceGoesOutOnceWhenTheLimitComesBack() async throws {
        try await withLimit { app, clock in
            let c = UUID().uuidString.lowercased(), later = clock.start + 7200
            _ = try await app.send("Go on", id: b)
            _ = try await app.send("And this", id: c)
            _ = try await app.send("Go on", id: b)
            try await eventually { claude.messages() == [a, b] }
            try claude.take(b, "Go on")
            try claude.reachLimit(resetsAt: later)
            try await eventually { app.latest(b + "-ended") != nil }
            #expect(try await settledMessages(app) == [a, b])
            #expect(app.waitsUntil(b) == nil && app.waitsUntil(c) == later)
            clock.now = later
            try await eventually { claude.messages().contains(c) }
            #expect(claude.messages() == [a, b, c])
        }
    }

    @Test func aContinuationThatCannotBeSavedIsReported() async throws {
        try await withLimit { app, clock in
            _ = try await app.perform(.continueAfterLimit(true))
            try await withoutSaving {
                clock.now = clock.start + 3600
                try await eventually { app.records.last?.body == .notice(.init(text: "Claude didn't continue. Graftty couldn't save this message.")) }
            }
            #expect(claude.messages() == [a])
        }
    }

    @Test func whatAnotherAgentSentWaitsAndIsNeverTheUsers() async throws {
        try await withLimit { app, clock in
            _ = try await app.send("From main", id: b, by: .agent("main"))
            let reason = "This came from another agent, so it can't be sent as yours."
            #expect(app.deliveries(b) == [.held(blocked: reason)])
            #expect(app.waitsUntil(b) == clock.start + 3600)
            #expect(try await app.send("From main", id: b) == .refused(reason))
            clock.now = clock.start + 3600
            try await eventually { claude.messages() == [a, b] }
        }
    }

    @Test func whatAnotherAgentSendsTwiceWaitsOnce() async throws {
        try await withLimit { app, clock in
            for _ in 1...2 { #expect(try await app.send("From main", id: b, by: .agent("main")) == .accepted) }
            #expect(app.waitsUntil(b) == clock.start + 3600)
            #expect(try await settledMessages(app) == [a])
            clock.now = clock.start + 3600
            try await eventually { claude.messages() == [a, b] }
        }
    }

    @Test func messagesThatWaitGoOutInTheOrderTheUserSentThem() async throws {
        try claude.set("mute")
        try await withHelper { _, app in
            _ = try await app.send("Written first", id: b)
            _ = try await claude.processes()
        }
        try claude.unset("mute")
        try await withLimit(start: 2) { app, clock in
            #expect(app.deliveries(b).last == .held(blocked: nil))
            let c = UUID().uuidString.lowercased()
            _ = try await app.send("Sent first", id: c)
            _ = try await app.send("Written first", id: b)
            #expect(app.waitsUntil(b) == clock.start + 3600)
            clock.now = clock.start + 3600
            try await eventually { claude.messages(2).count == 3 }
            #expect(claude.messages(2) == [a, c, b])
        }
    }

    @Test("@spec CHAT-2.58: When the user plans to continue after a usage limit, the helper shall show when, and shall give Claude one message from Graftty at the reset, also while Graftty is not connected.")
    func theHelperContinuesAtTheReset() async throws {
        try await withLimit { app, clock in
            let reset = clock.start + 3600
            #expect(app.settings?.capabilities.contains(ConversationSettings.continueAfterLimit) == true)
            #expect(try await app.perform(.continueAfterLimit(true)) == .accepted)
            #expect(app.settings?.continuesAt == reset)
            #expect(app.settings?.modes.isEmpty == false)
            #expect(try await app.perform(.continueAfterLimit(false)) == .accepted)
            #expect(app.settings?.continuesAt == nil)
            #expect(try await app.perform(.continueAfterLimit(true)) == .accepted)
            // A message that is taken back keeps the plan.
            _ = try await app.send("Go on", id: b)
            #expect(app.settings?.continuesAt == nil)
            _ = try await app.perform(.takeBack(id: b))
            #expect(app.settings?.continuesAt == reset)
            await app.disconnect()
            clock.now = reset
            try await eventually { claude.messages().count == 2 }
            let id = try #require(claude.messages().last)
            #expect(sentContent(id).first?["text"] as? String == ConversationLimitWait.continuation)
        }
    }

    @Test func aContinuationShowsAsGrafttys() async throws {
        try await withLimit { app, clock in
            _ = try await app.perform(.continueAfterLimit(true))
            clock.now = clock.start + 3600
            try await eventually { claude.messages().count == 2 }
            try await eventually { app.settings?.continuesAt == nil }
            let id = try #require(claude.messages().last)
            #expect(app.records.last { $0.id == id }?.actor == .graftty)
            #expect(try await app.perform(.continueAfterLimit(true)) != .accepted)
        }
    }

    @Test(arguments: [true, false])
    func theWaitEndsWhenClaudeCanWorkAgain(isReported: Bool) async throws {
        try await withLimit { app, _ in
            let c = UUID().uuidString.lowercased()
            _ = try await app.send("Go on", id: b)
            #expect(try await settledMessages(app) == [a])
            if isReported {
                try claude.say(["type": "rate_limit_event", "uuid": "l2", "rate_limit_info": ["status": "allowed", "rateLimitType": "five_hour"]])
                try await eventually { claude.messages() == [a, b] }
            } else {
                _ = try await app.send("And this", id: c)
                _ = try await app.send("Go on", id: b)
                try await eventually { claude.messages() == [a, b] }
                try claude.take(b, "Go on")
                try claude.finish()
                try await eventually { claude.messages() == [a, b, c] }
            }
        }
    }

    @Test func theWaitStaysWhenAnotherLimitIsNotReached() async throws {
        try await withLimit { app, clock in
            _ = try await app.send("Go on", id: b)
            try claude.say(["type": "rate_limit_event", "uuid": "l2", "rate_limit_info": ["status": "allowed", "rateLimitType": "seven_day_sonnet"]])
            #expect(try await settledMessages(app) == [a])
            #expect(app.waitsUntil(b) == clock.start + 3600)
        }
    }

    @Test func aHelperThatStartsAgainSendsNothingByItself() async throws {
        try await withLimit { app, _ in
            _ = try await app.perform(.continueAfterLimit(true))
            _ = try await app.send("Go on", id: b)
            _ = try await app.perform(.takeBack(id: b))
            #expect(app.settings?.continuesAt != nil)
            _ = try await app.send("Go on", id: UUID().uuidString.lowercased())
            _ = try await app.send("Go on", id: b)
        }
        try await withHelper { _, app in
            #expect(app.deliveries(b) == [.held(blocked: nil)])
            #expect(app.waitsUntil(b) == nil)
            try await eventually { claude.wasStarted(2) }
            _ = try await app.perform(.setModel("haiku"))
            #expect(claude.messages(2) == [])
            #expect(try await app.send("Go on", id: b) == .accepted)
            try await eventually { claude.messages(2) == [b] }
        }
    }

    @Test func aHelperThatStartsAgainKnowsWhenTheLimitResets() async throws {
        try await withLimit { _, _ in }
        let clock = TestClock(), reset = clock.start + 3600
        try await withHelper(configuration(with: clock)) { _, app in
            #expect(try await app.perform(.continueAfterLimit(true)) == .accepted)
            #expect(try await app.send("Go on", id: b) == .accepted)
            #expect(app.waitsUntil(b) == reset)
            clock.now = reset
            try await eventually { claude.messages(2) == [b] }
        }
    }

    @Test func aPlannedContinuationEndsWithTheHelper() async throws {
        try await withLimit { app, _ in
            _ = try await app.perform(.continueAfterLimit(true))
            #expect(app.settings?.continuesAt != nil)
        }
        try claude.set("fails")
        try await withHelper { _, app in #expect(app.settings?.continuesAt == nil) }
    }

    @Test func aChangeThatCannotBeSavedIsRefused() async throws {
        try await withHelper { _, app in
            try await startTurn(app)
            _ = try await app.send("Later", id: b, afterThisTurn: true)
            try await withoutSaving {
                let refusal = ConversationOutcome.refused("Graftty couldn't save this message.")
                let takenBack = try await app.perform(.takeBack(id: b)), edited = try await app.perform(.edit(id: b, text: "Later, changed"))
                #expect(takenBack == refusal && edited == refusal)
                #expect(!app.events.contains(.removed(id: b)))
            }
        }
    }

    @Test func filesAndImagesKeepTheirNames() async throws {
        try await withHelper { _, app in
            let files = [AgentChatDocument(name: "notes.txt", data: Data("Some notes".utf8)), .init(name: "plan.pdf", data: Data("%PDF-1.7".utf8)),
                         .init(name: "data.bin", data: Data([0xFF, 0xFE, 0x00]))]
            let image = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
            #expect(try await app.perform(.send(id: a, text: "Look", files: files, images: [image], afterThisTurn: false)) == .accepted)
            try await eventually { claude.messages() == [a] }
            let content = try #require((claude.heard().last { $0["type"] as? String == "user" }?["message"] as? [String: Any])?["content"] as? [[String: Any]])
            #expect(content.map { $0["type"] as? String } == ["text", "image", "document", "document", "document"])
            #expect(content.compactMap { $0["title"] as? String } == ["notes.txt", "plan.pdf", "data.bin"])
            #expect((content[1]["source"] as? [String: String])?["media_type"] == "image/png")
            #expect((content[2]["source"] as? [String: String])?["data"] == "Some notes")
            #expect((content[3]["source"] as? [String: String])?["media_type"] == "application/pdf")
            let path = try #require((content[4]["source"] as? [String: String])?["data"]?.split(separator: "\n").last)
            #expect(try Data(contentsOf: URL(fileURLWithPath: String(path))) == files[2].data)
            guard case .message(let message) = app.latest(a) else { Issue.record("The message is missing."); return }
            #expect(message.attachments == ["Image", "notes.txt", "plan.pdf", "data.bin"])
        }
    }

    @Test func thePromptIsGivenOnce() async throws {
        var configuration = configuration
        configuration.prompt = "Fix the sidebar"
        try await withHelper(configuration) { _, app in
            try await eventually { claude.messages().count == 1 }
            try claude.take(claude.messages()[0], "Fix the sidebar")
            try await eventually { app.deliveries(claude.messages()[0]).last == .seen }
        }
        try await withHelper(configuration) { _, app in
            _ = try await app.perform(.setModel("haiku"))
            #expect(claude.messages(2) == [])
        }
    }

    @Test func aHeldPromptWaitsForTheUser() async throws {
        var configuration = configuration
        configuration.prompt = "Fix the sidebar"
        try claude.set("fails")
        var prompt = ""
        try await withHelper(configuration) { _, app in
            try await eventually { app.records.contains { app.deliveries($0.id).last == .held(blocked: nil) } }
            prompt = try #require(app.records.first { app.deliveries($0.id).last == .held(blocked: nil) }?.id)
            #expect(try await app.perform(.edit(id: prompt, text: "Fix the footer")) == .accepted)
        }
        try claude.unset("fails")
        try await withHelper(configuration) { _, app in
            _ = try await app.perform(.setModel("haiku"))
            #expect(claude.messages(2) == [])
            guard case .message(let message) = app.latest(prompt) else { Issue.record("The prompt is missing."); return }
            #expect(message.text == "Fix the footer" && message.delivery == .held(blocked: nil))
        }
    }

    // MARK: Endings

    @Test("@spec CHAT-2.27: If Claude's process ends during a turn, then the helper shall report within 5 seconds that the turn was cut off.")
    func aTurnIsCutOffWhenClaudeEnds() async throws {
        try await withHelper { _, app in
            try await startTurn(app)
            try claude.run("m1", "sleep 60")
            try claude.ask("r", "Bash", ["command": "rm a"])
            _ = try await app.send("Also this", id: b)
            try await eventually { app.latest("call-r-approval") != nil }
            kill(try await claude.processes().claude, SIGKILL)
            try await eventually(within: .seconds(5)) { app.latest(a + "-ended") == .turn(.ended(.cutOff)) }
            guard case .step(let step) = app.latest("m1:0"), case .ask(let ask) = app.latest("call-r-approval") else { Issue.record("Work is missing."); return }
            #expect(step.state == .stopped && ask.state == .interrupted)
            try await eventually { app.deliveries(b).last == .uncertain }
            #expect(try await app.send("Again", id: UUID().uuidString) == .accepted)
            try await eventually { claude.messages(2).count == 1 }
        }
    }

    @Test func aClaudeThatEndsSoonWaitsForTheUser() async throws {
        var configuration = configuration
        configuration.patience.forResuming = .seconds(600)
        try await withHelper(configuration) { _, app in
            try await startTurn(app)
            _ = try await app.send("Later", id: b, afterThisTurn: true)
            kill(try await claude.processes().claude, SIGKILL)
            try await eventually { app.deliveries(b).last == .held(blocked: nil) }
            #expect(!claude.wasStarted(2))
            _ = try await app.send("Later", id: b)
            try await eventually { claude.messages(2) == [b] }
        }
    }

    @Test func aClaudeThatAnswersAfterSleepIsLeftAlone() async throws {
        var configuration = configuration
        configuration.patience.forAnswer = .seconds(10)
        try await withHelper(configuration) { helper, app in
            try await startTurn(app)
            await helper.machineWoke()
            try await Task.sleep(for: .milliseconds(10_500))
            #expect(app.latest(a + "-ended") == nil && !claude.wasStarted(2))
        }
    }

    @Test(arguments: [true, false])
    func aTurnIsCutOffWhenClaudeStaysSilentAfterSleep(answersRequests: Bool) async throws {
        var configuration = configuration
        configuration.patience.forAnswer = .milliseconds(answersRequests ? 10_000 : 300)
        configuration.patience.forWork = .milliseconds(300)
        try await withHelper(configuration) { helper, app in
            try await startTurn(app)
            if !answersRequests { try claude.set("mute") }
            await helper.machineWoke()
            try await eventually { app.latest(a + "-ended") == .turn(.ended(.cutOff)) }
            try await eventually { claude.wasStarted(2) }
        }
    }

    @Test("@spec CHAT-2.60: If Claude stays silent and its turn is cut off for that, then the helper shall report that Claude did not respond. For any other end of Claude it shall report no cause.", arguments: [true, false])
    func onlySilenceIsReportedAsNotResponding(isSilent: Bool) async throws {
        var configuration = configuration
        configuration.patience.forWork = .milliseconds(300)
        try await withHelper(configuration) { helper, app in
            try await startTurn(app)
            if isSilent { await helper.machineWoke() } else { kill(try await claude.processes().claude, SIGKILL) }
            try await eventually { app.latest(a + "-ended") == .turn(.ended(.cutOff)) }
            #expect(app.records.last { $0.id == a + "-ended" }?.failureCause == (isSilent ? .notResponding : nil))
        }
    }

    @Test func aSignOfLifeAfterSleepIsNoWork() async throws {
        var configuration = configuration
        configuration.patience.forWork = .milliseconds(1_000)
        try await withHelper(configuration) { helper, app in
            try await startTurn(app)
            await helper.machineWoke()
            try claude.say(["type": "keep_alive"])
            try await eventually(within: .seconds(5)) { app.latest(a + "-ended") == .turn(.ended(.cutOff)) }
        }
    }

    @Test func aCommandThatRunsAfterSleepIsLeftAlone() async throws {
        var configuration = configuration
        configuration.patience.forWork = .milliseconds(200)
        try await withHelper(configuration) { helper, app in
            try await startTurn(app)
            try claude.run("m1", "make")
            try await eventually { app.latest("m1:0") != nil }
            await helper.machineWoke()
            try await Task.sleep(for: .milliseconds(700))
            #expect(app.latest(a + "-ended") == nil && !claude.wasStarted(2))
        }
    }

    @Test func stopKeepsTheMessagesThatWait() async throws {
        try await withHelper { _, app in
            try await startTurn(app)
            _ = try await app.send("Later", id: b, afterThisTurn: true)
            #expect(try await app.perform(.stop) == .accepted)
            #expect(claude.requests("interrupt").count == 1)
            try claude.say(["type": "result", "subtype": "error_during_execution", "terminal_reason": "aborted_streaming"])
            try await eventually { app.latest(a + "-ended") == .turn(.ended(.stopped)) }
            try await eventually { claude.messages() == [a, b] }
        }
    }

    @Test("@spec CHAT-2.28: When the user forces Claude to stop, the helper shall end Claude and everything it started, and then resume the session.")
    func forceStopEndsClaudeAndResumes() async throws {
        let transcript = folder.appendingPathComponent("projects/-work/\(configuration.sessionID).jsonl")
        try await withHelper { _, app in
            try await startTurn(app)
            #expect(claude.arguments().contains("--session-id"))
            try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("{}".utf8).write(to: transcript)
            let old = try await claude.processes()
            #expect(try await app.perform(.forceStop) == .accepted)
            #expect(!isRunning(old.claude))
            try await eventually(within: .seconds(5)) { !isRunning(old.child) }
            #expect(app.latest(a + "-ended") == .turn(.ended(.stopped)))
            try await eventually { claude.wasStarted(2) }
            #expect(claude.arguments(2).contains("--resume"))
        }
    }

    @Test func claudeResumesInTheModeItWasIn() async throws {
        try await withHelper { _, app in
            #expect(try await app.perform(.setMode("plan")) == .accepted)
            try claude.say(["type": "system", "subtype": "status", "permissionMode": "acceptEdits"])
            try await eventually { app.events.contains { if case .settings(let it) = $0 { it.mode == "acceptEdits" } else { false } } }
            #expect(try await app.perform(.forceStop) == .accepted)
            try await eventually { claude.wasStarted(2) }
            let arguments = claude.arguments(2), option = try #require(arguments.firstIndex(of: "--permission-mode"))
            #expect(arguments[option + 1] == "acceptEdits")
        }
    }

    @Test func aHelperThatEndsGivesClaudeNothingMore() async throws {
        try claude.set("lingers")
        var configuration = configuration
        configuration.patience.toEnd = .seconds(3)
        try await withHelper(configuration) { helper, app in
            try await startTurn(app)
            _ = try await app.send("Later", id: b, afterThisTurn: true)
            async let ended: Void = helper.shutDown()
            try await Task.sleep(for: .milliseconds(500))
            try claude.finish()
            await ended
            #expect(app.latest(a + "-ended") == .turn(.ended(.completed)))
        }
        try claude.unset("lingers")
        try await withHelper { _, app in #expect(app.deliveries(b).last == .held(blocked: nil)) }
    }

    @Test("@spec CHAT-2.29: When the helper ends, no process of Claude's group shall keep running.")
    func nothingRunsAfterTheHelperEnds() async throws {
        var processes: (claude: pid_t, child: pid_t)?
        try await withHelper { _, _ in processes = try await claude.processes() }
        let ended = try #require(processes)
        #expect(!isRunning(ended.claude))
        try await eventually(within: .seconds(5)) { !isRunning(ended.child) }
    }

    @Test("@spec CHAT-2.30: When the helper starts and a Claude of its session still runs, the helper shall end that Claude first, and leave any other process with the same number alone.")
    func aLeftoverClaudeIsEndedFirst() async throws {
        let record = files.appendingPathComponent("claude.json")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        func leftover() throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sleep")
            process.arguments = ["120"]
            try process.run()
            return process
        }
        let claudes = [try leftover(), try leftover()]
        defer { for process in claudes where process.isRunning { process.terminate() } }
        let real = try #require(ChatHelperClaude.Identity(pid: claudes[0].processIdentifier))
        try JSONEncoder().encode(real).write(to: record)
        try await withHelper { _, _ in #expect(!isRunning(claudes[0].processIdentifier)) }

        let other = ChatHelperClaude.Identity(pid: claudes[1].processIdentifier, start: 12345)
        try JSONEncoder().encode(other).write(to: record)
        try await withHelper { _, _ in #expect(isRunning(claudes[1].processIdentifier)) }
    }

    @Test func theAppFindsAHelperWhoseRecordCouldNotBeWrittenAtFirst() async throws {
        var configuration = configuration
        configuration.environment["ZMX_SESSION"] = "graftty-pane"
        let blocked = files.appendingPathComponent("helper.json")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        try await withHelper(configuration) { _, _ in
            #expect(ChatHelperRecord.running(in: folder) == [:])
            try FileManager.default.removeItem(at: blocked)
            try await eventually { ChatHelperRecord.running(in: folder)?[configuration.sessionID]?.paneSessionName == "graftty-pane" }
        }
        #expect(ChatHelperRecord.running(in: folder) == [:])
    }

    @Test func onlyOneHelperRunsForASession() async throws {
        try await withHelper { _, _ in
            let second = ChatHelper(configuration: configuration)
            var isListening = false
            await #expect(throws: ChatHelperError.alreadyRunning) { try await second.start { isListening = true } }
            #expect(!isListening, "It would take the first helper's socket.")
            #expect(!claude.wasStarted(2))
        }
    }

    @Test func aSecondHelperLeavesTheHistoryOfTheFirstAlone() async throws {
        try await withHelper { _, app in
            await #expect(throws: ChatHelperError.alreadyRunning) { try await ChatHelper(configuration: configuration).start() }
            try await startTurn(app)
            try claude.write("m1", "One")
            try await eventually { app.latest("m1:0") != nil }
        }
        try await withHelper { _, app in #expect(app.latest("m1:0") != nil) }
    }

    @Test("@spec CHAT-2.31: If Claude cannot start, then the helper shall hold the messages for it and show what Claude said.")
    func aFailedStartHoldsTheMessages() async throws {
        try claude.set("fails")
        try await withHelper { _, app in
            _ = try await app.send("Hello", id: a)
            try await eventually { app.deliveries(a).last == .held(blocked: nil) }
            let notices = app.records.compactMap { if case .notice(let notice) = $0.body { notice } else { nil } }
            #expect(notices.last?.text == "Claude couldn't start." && notices.last?.technicalDetail?.contains("No such conversation") == true)
            try claude.unset("fails")
            #expect(try await app.send("Hello", id: a) == .accepted)
            try await eventually { app.deliveries(a).last == .sending }
        }
    }

    @Test func aClaudeThatRefusesToBeginIsAFailedStart() async throws {
        try claude.set("mute")
        try await withHelper { _, app in
            _ = try await app.send("Hello", id: a)
            try await eventually { !claude.requests("initialize").isEmpty }
            let request = try #require(claude.heard().first { ($0["request"] as? [String: Any])?["subtype"] as? String == "initialize" }?["request_id"] as? String)
            try claude.say(["type": "control_response", "response": ["subtype": "error", "request_id": request, "error": "Not now"]])
            try await eventually { app.deliveries(a).last == .held(blocked: nil) }
            let notices = app.records.compactMap { if case .notice(let notice) = $0.body { notice } else { nil } }
            #expect(notices == [.init(text: "Claude couldn't start.", technicalDetail: "Not now")])
        }
    }

    @Test func aHelperThatCannotListenStartsNoClaude() async throws {
        let helper = ChatHelper(configuration: configuration)
        await #expect(throws: NeverHappened.self) { try await helper.start { throw NeverHappened() } }
        #expect(!claude.wasStarted(1))
        await helper.shutDown()
    }

    @Test func stoppingAClaudeThatDoesNotAnswerYetIsNoFailure() async throws {
        try claude.set("mute.1")
        try await withHelper { _, app in
            try await eventually { claude.wasStarted(1) }
            _ = try await app.send("Hello", id: a)
            #expect(try await app.perform(.forceStop) == .accepted)
            try await eventually { claude.messages(2) == [a] }
            #expect(!app.records.contains { if case .notice = $0.body { true } else { false } })
        }
    }

    // MARK: Answers

    private func answer(
        _ tool: String, _ input: [String: Any], offering more: [String: Any] = [:], _ decision: AgentChatDecision, mode: String? = nil, note: String? = nil
    ) async throws -> (outcome: ConversationOutcome, answer: [String: Any]?) {
        var result: (ConversationOutcome, [String: Any]?)?
        try await withHelper { _, app in
            try await startTurn(app)
            try claude.ask("r", tool, input, more)
            let id = ["AskUserQuestion", "ExitPlanMode"].contains(tool) ? "call-r" : "call-r-approval"
            try await eventually { app.latest(id) != nil }
            let outcome = try await app.perform(.answer(askID: id, answerID: "1", decision: decision, mode: mode, note: note))
            if outcome == .accepted { try await eventually { claude.answer(to: "r") != nil } }
            result = (outcome, claude.answer(to: "r")?["response"] as? [String: Any])
        }
        return try #require(result)
    }

    @Test func allowingRunsTheSameInput() async throws {
        let (_, answer) = try await answer("Bash", ["command": "rm a"], .accept)
        #expect(answer?["behavior"] as? String == "allow")
        #expect(answer?["updatedInput"] as? [String: String] == ["command": "rm a"])
        #expect(answer?["updatedPermissions"] == nil)
    }

    @Test("@spec CHAT-2.32: When the user allows a command for the session, the helper shall give Claude the offered rule for that session only, and never one that stays.")
    func aRuleLastsOnlyForTheSession() async throws {
        let offer: [String: Any] = ["type": "addRules", "behavior": "allow", "destination": "localSettings",
                                    "rules": [["toolName": "Bash", "ruleContent": "rm:*"]]]
        let mode: [String: Any] = ["type": "setMode", "mode": "bypassPermissions", "destination": "userSettings"]
        let (_, answer) = try await answer("Bash", ["command": "rm a"], offering: ["permission_suggestions": [offer, mode]], .acceptForSession)
        let given = try #require(answer?["updatedPermissions"] as? [[String: Any]])
        #expect(given.count == 1 && given[0]["type"] as? String == "addRules" && given[0]["destination"] as? String == "session")
    }

    @Test func aRuleThatClaudeDidNotOfferIsRefused() async throws {
        let (outcome, answer) = try await answer("Bash", ["command": "rm a"], .acceptForSession)
        #expect(outcome == .refused("Claude didn't offer to allow this for the session.") && answer == nil)
    }

    @Test func refusingPassesOnWhatTheUserSaid() async throws {
        let (_, answer) = try await answer("Bash", ["command": "rm a"], .decline, note: "Keep the file")
        #expect(answer?["behavior"] as? String == "deny" && answer?["interrupt"] == nil)
        #expect((answer?["message"] as? String)?.hasSuffix("Keep the file") == true)
    }

    @Test func cancellingAlsoStopsTheTurn() async throws {
        let (_, answer) = try await answer("Bash", ["command": "rm a"], .cancel)
        #expect(answer?["behavior"] as? String == "deny" && answer?["interrupt"] as? Bool == true)
    }

    @Test func aPlanStartsInTheModeTheUserChose() async throws {
        let (_, answer) = try await answer("ExitPlanMode", ["plan": "Do it"], .accept, mode: "acceptEdits")
        let given = answer?["updatedPermissions"] as? [[String: String]]
        #expect(given == [["type": "setMode", "mode": "acceptEdits", "destination": "session"]])
    }

    @Test("@spec CHAT-2.33: If an answer names a permission mode that Claude did not offer, then the helper shall refuse the answer.", arguments: ["bypassPermissions", "auto"])
    func aModeThatWasNotOfferedIsRefused(mode: String) async throws {
        let (outcome, answer) = try await answer("ExitPlanMode", ["plan": "Do it"], .accept, mode: mode)
        #expect(outcome == .refused("Claude didn't offer this mode.") && answer == nil)
    }

    @Test func aQuestionGetsItsAnswersAndNote() async throws {
        let questions: [[String: Any]] = [["question": "Which fruit?", "header": "Fruit", "options": [["label": "Apples"], ["label": "Pears"]], "multiSelect": true]]
        let (_, answer) = try await answer("AskUserQuestion", ["questions": questions], .answers(["Which fruit?": ["Apples", "Pears"]]), note: "Ripe ones")
        let input = answer?["updatedInput"] as? [String: Any]
        #expect(input?["answers"] as? [String: String] == ["Which fruit?": "Apples, Pears"])
        #expect(input?["annotations"] as? [String: [String: String]] == ["Which fruit?": ["notes": "Ripe ones"]])
        #expect((input?["questions"] as? [[String: Any]])?.count == 1)
    }

    @Test func theFirstAnswerCounts() async throws {
        try await withHelper { _, app in
            try await startTurn(app)
            try claude.ask("r", "Bash", ["command": "rm a"])
            try await eventually { app.latest("call-r-approval") != nil }
            func answer(_ id: String, _ decision: AgentChatDecision) async throws -> ConversationOutcome {
                try await app.perform(.answer(askID: "call-r-approval", answerID: id, decision: decision, mode: nil, note: nil))
            }
            #expect(try await answer("1", .decline) == .accepted)
            #expect(try await answer("2", .accept) == .alreadyAnswered(summary: "Denied"))
            #expect(try await answer("1", .decline) == .accepted)
            try await eventually { claude.answer(to: "r") != nil }
            #expect(claude.heard().filter { ($0["response"] as? [String: Any])?["request_id"] as? String == "r" }.count == 1)
        }
    }

    @Test func claudeNeverWaitsForAnAnswerThatCannotCome() async throws {
        try await withHelper { _, app in
            try await eventually { claude.wasStarted(1) }
            try claude.say(["type": "control_request", "request_id": "r1", "request": ["subtype": "elicitation"]],
                           ["type": "control_request", "request_id": "r2", "request": ["subtype": "from_the_future"]])
            try await eventually { claude.answer(to: "r1") != nil && claude.answer(to: "r2") != nil }
            #expect(claude.answer(to: "r1")?["subtype"] as? String == "error" && claude.answer(to: "r2")?["subtype"] as? String == "error")
        }
    }

    // MARK: Settings

    @Test func theSettingsAreAskedForAndChanged() async throws {
        try claude.set("answer.get_settings", #"{"applied":{"model":"haiku","effort":"low"}}"#)
        try claude.set("answer.get_context_usage", #"{"totalTokens":50,"rawMaxTokens":200}"#)
        try await withHelper { _, app in
            func settings() -> ConversationSettings? { app.events.reversed().lazy.compactMap { if case .settings(let it) = $0 { it } else { nil } }.first }
            try await eventually { settings()?.effort == "low" && settings()?.contextUsed == 0.25 }
            try claude.set("answer.get_settings", #"{"applied":{"model":"opus","effort":"high"}}"#)
            #expect(try await app.perform(.setModel("opus")) == .accepted)
            try await eventually { settings()?.model == "opus" && settings()?.effort == "high" }
            #expect(try await app.perform(.setEffort("high")) == .accepted)
            #expect(try await app.perform(.setMode("plan")) == .accepted)
            #expect(try await app.perform(.setMode("bypassPermissions")) == .refused("Graftty doesn't use this mode."))
            #expect(claude.requests("set_model").last?["model"] as? String == "opus")
            #expect(claude.requests("apply_flag_settings").last?["settings"] as? [String: String] == ["effortLevel": "high"])
            #expect(claude.requests("set_permission_mode").compactMap { $0["mode"] as? String } == ["plan"])
            #expect(claude.environment().contains("GRAFTTY_CHAT_DIRECT=1"))
        }
    }

    @Test func stoppingATaskUsesClaudesOwnName() async throws {
        try await withHelper { _, app in
            try await startTurn(app)
            func run(_ status: String) -> [String: Any] {
                ["type": "system", "subtype": "task_\(status == "running" ? "started" : "notification")", "task_id": "x-2", "description": "Server", "status": status]
            }
            try claude.say(["type": "system", "subtype": "background_tasks_changed", "tasks": [["task_id": "x-2"]]], run("running"))
            try await eventually { app.latest("task-x-2") != nil }
            _ = try await app.perform(.stopTask(id: "task-x-2"))
            try claude.say(run("completed"), run("running"))
            try await eventually { app.latest("task-x-2-2") != nil }
            _ = try await app.perform(.stopTask(id: "task-x-2-2"))
            #expect(claude.requests("stop_task").compactMap { $0["task_id"] as? String } == ["x-2", "x-2"])
            #expect(try await app.perform(.stopTask(id: "task-y")) == .refused("This no longer runs."))
        }
    }

    // MARK: The pane

    @Test func aPaneThatNobodyReadsDoesNotHoldTheHelper() async throws {
        var terminal: Int32 = -1, pane: Int32 = -1
        try #require(openpty(&terminal, &pane, nil, nil, nil) == 0)
        defer { close(terminal); close(pane) }
        let filler = open(ttyname(pane), O_WRONLY | O_NONBLOCK | O_NOCTTY)
        try #require(filler >= 0)
        defer { close(filler) }
        let output = [UInt8](repeating: 65, count: 1024)
        while write(filler, output, output.count) > 0 {}
        let isDone = OSAllocatedUnfairLock(initialState: false)
        Thread.detachNewThread { [pane] in
            let page = ChatHelperPage(input: pane, output: pane)
            page.open()
            page.close()
            isDone.withLock { $0 = true }
        }
        try await eventually(within: .seconds(10)) { isDone.withLock { $0 } }
    }

    @Test("@spec CHAT-2.34: While Claude runs in Chat, what is typed in its pane shall reach neither Claude nor the shell.")
    func typingInThePaneGoesNowhere() async throws {
        var terminal: Int32 = -1, pane: Int32 = -1
        try #require(openpty(&terminal, &pane, nil, nil, nil) == 0)
        defer { close(terminal); close(pane) }
        _ = fcntl(pane, F_SETFL, O_NONBLOCK)
        let page = ChatHelperPage(input: pane, output: pane)
        page.open()
        let typed = Array("rm -rf everything\n\u{3}".utf8)
        write(terminal, typed, typed.count)
        try await Task.sleep(for: .milliseconds(300))
        write(terminal, typed, typed.count)
        page.close()
        var left = [UInt8](repeating: 0, count: 100)
        #expect(read(pane, &left, left.count) == -1)
        var shown = [UInt8](repeating: 0, count: 4096)
        let count = read(terminal, &shown, shown.count)
        let text = String(decoding: shown.prefix(max(0, count)), as: UTF8.self)
        #expect(text.contains("Claude is running in Chat") && !text.contains("rm -rf"))
        var settings = termios()
        tcgetattr(pane, &settings)
        #expect(settings.c_lflag & tcflag_t(ICANON | ECHO) == tcflag_t(ICANON | ECHO))
    }
}
