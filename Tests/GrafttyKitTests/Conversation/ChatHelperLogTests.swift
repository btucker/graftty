import Foundation
@testable import GrafttyKit
import GrafttyProtocol
import GrafttyTestSupport
import Testing

struct ChatHelperLogTests {
    private let file: URL

    init() throws { file = try makeTempDir(prefix: "chat-log").appendingPathComponent("log.jsonl") }

    private func said(_ id: String, _ text: String = "Hello", isComplete: Bool = true) -> ConversationEvent {
        .record(.init(id: id, turnID: "t", actor: .agent, body: .message(.init(text: text, isComplete: isComplete))))
    }

    private func mine(_ id: String, _ delivery: ConversationMessage.Delivery, turn: String? = nil) -> ConversationEvent {
        .record(.init(id: id, turnID: turn, actor: .user, body: .message(.init(text: "Do it", submissionID: id, delivery: delivery))))
    }

    private func turn(_ turn: ConversationTurn) -> ConversationEvent {
        .record(.init(id: turn == .started ? "t-started" : "t-ended", turnID: "t", actor: .agent, body: .turn(turn)))
    }

    private func log(_ events: [ConversationEvent], maximumBytes: Int = 1 << 20) -> ChatHelperLog {
        var log = ChatHelperLog(file: file, maximumBytes: maximumBytes)
        for event in events { _ = log.append(event) }
        return log
    }

    @Test func aFollowerGetsEachLaterEventOnceInOrder() {
        var log = log([said("a"), said("b")])
        let last = log.history().last?.number ?? 0
        let added = [said("c"), .textDelta(id: "c", delta: "!"), said("d")].map { log.append($0) }
        #expect(log.entries(after: last) == added)
        #expect(log.entries(after: added[0].number) == Array(added[1...]))
        #expect(log.entries(after: added[2].number) == [])
        #expect(log.entries(after: added[2].number + 1) == nil)
    }

    @Test func theNewestEventsStayWhenTheLogIsFull() throws {
        let events = (0..<400).map { said("m\($0)", String(repeating: "x", count: 100)) }
        let log = log(events, maximumBytes: 20_000)
        let kept = log.history()
        #expect(kept.last?.event == events.last)
        #expect(kept.map(\.event) == Array(events.suffix(kept.count)))
        #expect((10..<400).contains(kept.count))
        #expect(log.entries(after: 1) == nil)
        #expect(log.entries(after: kept[0].number)?.count == kept.count - 1)
        let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int
        #expect(try #require(size) <= 25_000)
    }

    @Test func whatIsStillOpenStaysWhenTheLogIsFull() {
        let settings = ConversationEvent.settings(.init(model: "haiku"))
        let question = ConversationEvent.record(.init(id: "q", turnID: "t", actor: .agent, body: .ask(.init(kind: .question))))
        let open = [settings, turn(.started), question, mine("held", .held(blocked: nil))]
        let log = log(open + (0..<400).map { said("m\($0)", String(repeating: "x", count: 100)) }, maximumBytes: 20_000)
        #expect(log.history().prefix(4).map(\.event) == open)
    }

    /// Each has every command that Claude knows, so they are far larger than what people say.
    @Test func oldSettingsGoBeforeAnythingElse() {
        func settings(_ used: Int) -> ConversationEvent {
            .settings(.init(contextUsed: Double(used) / 100, commands: [.init(name: "help", description: String(repeating: "x", count: 1_000))]))
        }
        let log = log((0..<100).flatMap { [said("m\($0)"), settings($0)] }, maximumBytes: 40_000)
        #expect(log.history().map(\.event) == (0..<100).map { said("m\($0)") } + [settings(99)])
        #expect(log.entries(after: 3)?.first?.event == said("m2"))
    }

    @Test func anEventLargerThanTheLogDoesNotBreakTheNextOne() {
        _ = log([said("a"), said("b"), said("c", String(repeating: "x", count: 2_000))], maximumBytes: 1_000)
        var new = ChatHelperLog(file: file, maximumBytes: 1_000)
        let next = new.append(said("d"))
        #expect(new.entries(after: next.number) == [])
    }

    @Test("A message that waits is in the history once, as it is now.")
    func theHistoryHasOnlyTheLatestStateOfAWaitingMessage() {
        var log = log([mine("a", .queued), mine("b", .queued), said("m"), mine("a", .held(blocked: nil))])
        #expect(log.history().map(\.event) == [mine("b", .queued), said("m"), mine("a", .held(blocked: nil))])
        _ = log.append(mine("a", .sending))
        _ = log.append(mine("a", .seen, turn: "a"))
        #expect(log.history().map(\.event).suffix(2) == [mine("a", .sending), mine("a", .seen, turn: "a")])
    }

    @Test func aNewHelperReadsTheLogAndGivesItANewIdentity() throws {
        let events = [said("a"), turn(.started), said("b"), mine("c", .queued)]
        let old = log(events)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"number":5,"event":{"rec"#.utf8))
        try handle.close()

        var new = ChatHelperLog(file: file, maximumBytes: 1 << 20)
        #expect(new.history().map(\.event) == events)
        #expect(!new.id.isEmpty && new.id != old.id)
        #expect(new.open.map(\.id) == ["t-started", "c"])
        _ = new.append(said("d"))
        #expect(ChatHelperLog(file: file).history().map(\.event) == events + [said("d")])
    }

    @Test("Whatever Claude was doing when it went away ends with its turn.")
    func openWorkEnds() {
        let step = ConversationRecord(id: "s", turnID: "t", actor: .agent, body: .step(.init(tool: "Bash", state: .running)))
        let ask = ConversationRecord(id: "q", turnID: "t", actor: .agent, body: .ask(.init(kind: .approval)))
        let task = ConversationRecord(id: "task-1", turnID: "t", actor: .agent, body: .task(.init(name: "Server", isRunning: true, canStop: true)))
        var log = log([turn(.started), .record(step), .record(ask), .record(task), said("m", "", isComplete: false),
                       .textDelta(id: "m", delta: "Half a "), .textDelta(id: "m", delta: "sentence"), mine("mine", .queued)])
        let ending = log.endingOpenWork(.cutOff)
        var stoppedStep = step, interrupted = ask, stoppedTask = task
        stoppedStep.body = .step(.init(tool: "Bash", state: .stopped))
        interrupted.body = .ask(.init(kind: .approval, state: .interrupted))
        stoppedTask.body = .task(.init(name: "Server", isRunning: false))
        #expect(ending == [.record(stoppedStep), .record(interrupted), .record(stoppedTask), said("m", "Half a sentence"), turn(.ended(.cutOff))])
        for event in ending { _ = log.append(event) }
        #expect(log.open.map(\.id) == ["mine"])
        #expect(log.endingOpenWork(.cutOff) == [])
    }

    @Test func onlyTheUserCanReadTheFile() throws {
        _ = log([said("a")])
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
    }
}
