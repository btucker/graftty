import Foundation
import GrafttyProtocol
import Testing

struct ConversationDeriverTests {
    // MARK: Building events

    private static func record(_ id: String, _ body: ConversationBody, turn: String? = nil, cause: String? = nil,
                               actor: ConversationActor = .agent) -> ConversationEvent {
        .record(.init(id: id, turnID: turn, causeID: cause, actor: actor, body: body))
    }

    private static func you(_ id: String, _ text: String = "Fix the test", turn: String? = nil) -> ConversationEvent {
        record(id, .message(.init(text: text)), turn: turn, actor: .user)
    }

    private static func held(_ id: String, _ text: String = "Then the docs", turn: String? = nil) -> ConversationEvent {
        record(id, .message(.init(text: text, startsNextTurn: true)), turn: turn, actor: .user)
    }

    private static func says(_ id: String, _ text: String, turn: String? = nil, finalAnswer: ConversationMessage.Evidence? = nil) -> ConversationEvent {
        record(id, .message(.init(text: text, finalAnswer: finalAnswer)), turn: turn)
    }

    private static func step(_ id: String, _ command: String = "make", turn: String? = nil,
                             state: ConversationStep.State = .finished) -> ConversationEvent {
        record(id, .step(.init(tool: "Bash", command: command, state: state)), turn: turn)
    }

    private static func start(_ turn: String, cause: String? = nil, actor: ConversationActor = .agent) -> ConversationEvent {
        record("\(turn)-start", .turn(.started), turn: turn, cause: cause, actor: actor)
    }

    private static func end(_ turn: String, _ reason: ConversationTurn.Reason = .completed, cause: ConversationFailureCause? = nil) -> ConversationEvent {
        .record(.init(id: "\(turn)-end", turnID: turn, actor: .agent, failureCause: cause, body: .turn(.ended(reason))))
    }

    private static func task(_ id: String, _ name: String = "dev server", running: Bool, turn: String? = nil) -> ConversationEvent {
        record(id, .task(.init(name: name, isRunning: running, canStop: true)), turn: turn)
    }

    private static func view(_ events: [ConversationEvent]) -> ConversationView {
        var deriver = ConversationDeriver()
        _ = deriver.apply(events)
        return deriver.view
    }

    private static func texts(_ request: ConversationRequest?) -> [String] {
        (request?.rows ?? []).compactMap {
            guard case .message(let record) = $0.content, case .message(let message) = record.body else { return nil }
            return message.text
        }
    }

    private static func groups(_ request: ConversationRequest?) -> [ConversationStepGroup] {
        (request?.rows ?? []).compactMap { if case .steps(let group) = $0.content { group } else { nil } }
    }

    private static func automatic(_ request: ConversationRequest?) -> [String] {
        (request?.rows ?? []).compactMap { if case .automatic(let text) = $0.content { text } else { nil } }
    }

    // MARK: Which request something belongs to

    @Test("@spec CHAT-1.2: When the user sends a message during the agent's turn, the application shall add it to the request of that turn.")
    func aMessageDuringTheTurnJoinsItsRequest() {
        let view = Self.view([Self.you("u1"), Self.start("t1"), Self.step("s1", turn: "t1"), Self.you("u2", "And the docs"),
                              Self.says("a1", "Both done.", turn: "t1"), Self.end("t1")])
        #expect(view.requests.map(\.id) == ["u1"])
        #expect(Self.texts(view.requests.first) == ["Fix the test", "And the docs", "Both done."])
    }

    @Test("@spec CHAT-1.3: When the user sends a message after the agent's turn ended, the application shall start a new request, also while a background task still runs.")
    func aMessageAfterTheTurnStartsARequest() {
        let view = Self.view([Self.you("u1"), Self.start("t1"), Self.task("bg", running: true, turn: "t1"),
                              Self.says("a1", "Started.", turn: "t1"), Self.end("t1"), Self.you("u2", "Next")])
        #expect(view.requests.map(\.id) == ["u1", "u2"])
        #expect(view.requests.map(\.state) == [.replied(running: ["dev server"]), .waitingToStart])
    }

    @Test func aMessageBeforeTheFirstTurnStartsJoinsTheWaitingRequest() {
        let view = Self.view([Self.you("u1"), Self.you("u2", "And the docs"), Self.start("t1"), Self.says("a1", "Done.", turn: "t1"), Self.end("t1")])
        #expect(view.requests.map(\.id) == ["u1"])
        #expect(view.requests.first?.state == .done)
    }

    @Test func aMessageThatArrivesAfterItsTurnBeganOwnsThatTurn() {
        let view = Self.view([Self.start("t1"), Self.you("u1", turn: "t1"), Self.says("a1", "Done.", turn: "t1"), Self.end("t1")])
        #expect(view.requests.map(\.id) == ["u1"])
        #expect(view.requests.first?.state == .done)
        #expect(Self.automatic(view.requests.first).isEmpty)
    }

    @Test("@spec CHAT-1.4: When an automatic turn names the task, tool or message that caused it, the application shall add it to the request of that cause.")
    func anAutomaticTurnWithAKnownCauseJoinsThatRequest() {
        let before: [ConversationEvent] = [Self.you("u1"), Self.start("t1"), Self.task("bg", "tests", running: true, turn: "t1"),
                                           Self.says("a1", "Running.", turn: "t1"), Self.end("t1"),
                                           Self.you("u2", "Meanwhile"), Self.start("t2"), Self.says("a2", "Yes.", turn: "t2"), Self.end("t2")]
        let view = Self.view(before + [Self.task("bg", "tests", running: false), Self.start("t3", cause: "bg", actor: .graftty),
                                       Self.says("a3", "All passed.", turn: "t3"), Self.end("t3")])
        #expect(view.requests.map(\.id) == ["u1", "u2"])
        #expect(Self.texts(view.requests.first).last == "All passed.")
        #expect(view.requests.map(\.state) == [.done, .done])
    }

    @Test("@spec CHAT-1.5: If an automatic turn has no known cause, then the application shall show it under a line of its own and leave the state of every request unchanged.")
    func anAutomaticTurnWithoutACauseLeavesRequestsAlone() {
        let before: [ConversationEvent] = [Self.you("u1"), Self.start("t1"), Self.says("a1", "Stuck.", turn: "t1"), Self.end("t1", .stopped)]
        let trigger = Self.record("g1", .message(.init(text: "A check finished\nwith details")), turn: "t2", actor: .graftty)
        let view = Self.view(before + [Self.start("t2", cause: "never seen", actor: .graftty), trigger,
                                       Self.says("a2", "The check passed.", turn: "t2"), Self.end("t2")])
        #expect(view.requests.first == Self.view(before).requests.first)
        #expect(view.requests.count == 2)
        #expect(view.requests.last?.origin == .graftty)
        #expect(Self.automatic(view.requests.last) == ["A check finished"])
        #expect(Self.texts(view.requests.last) == ["The check passed."])
    }

    @Test func anAutomaticTurnWithNothingForAReaderDoesNotShow() {
        let view = Self.view([Self.you("u1"), Self.start("t1"), Self.end("t1"), Self.start("t2", actor: .graftty),
                              Self.step("s", "graftty context update --stdin", turn: "t2"), Self.end("t2")])
        #expect(view.requests.map(\.id) == ["u1"])
    }

    @Test func anAssignmentFromAnotherAgentIsARequestThatNamesIt() {
        let view = Self.view([Self.record("p1", .message(.init(text: "Review this")), actor: .peer(name: "lead")), Self.start("t1"),
                              Self.says("a1", "Fine.", turn: "t1"), Self.end("t1")])
        #expect(view.requests.map(\.origin) == [.peer(name: "lead")])
        #expect(Self.texts(view.requests.first) == ["Review this", "Fine."])
    }

    @Test func aMessageThatWaitsBehindAnAutomaticTurnGetsItsOwnTurn() {
        let view = Self.view([Self.you("u1"), Self.start("t1", actor: .graftty), Self.says("a1", "The check passed.", turn: "t1"), Self.end("t1"),
                              Self.start("t2"), Self.says("a2", "Fixed.", turn: "t2"), Self.end("t2")])
        #expect(view.requests.map(\.id) == ["u1", "a1"])
        #expect(Self.texts(view.requests.first) == ["Fix the test", "Fixed."])
        #expect(view.requests.map(\.state) == [.done, .done])
    }

    @Test func theEndOfAnAutomaticTurnDoesNotAnswerAWaitingMessage() {
        let before: [ConversationEvent] = [Self.you("u1"), Self.start("t1", actor: .graftty), Self.end("t1")]
        #expect(Self.view(before).requests.map(\.state) == [.waitingToStart])
        let view = Self.view(before + [Self.start("t2"), Self.says("a2", "Fixed.", turn: "t2"), Self.end("t2")])
        #expect(view.requests.map(\.id) == ["u1"])
        #expect(Self.texts(view.requests.first) == ["Fix the test", "Fixed."])
    }

    @Test func everyAgentInOneInputIsHeard() {
        func peer(_ address: String, _ text: String) -> String { WorktreePromptContent.peerMessage(from: address, text: text) }
        let input = [peer("/w/api#lead", "Review this"), peer("/w/docs#claude-1a2b", "And this"), peer("/w/api#lead", "Soon")].joined(separator: "\n\n")
        func names(_ request: ConversationRequest?) -> [ConversationActor] {
            (request?.rows ?? []).compactMap { if case .message(let record) = $0.content { record.actor } else { nil } }
        }
        let peers = Self.view([Self.you("p", input), Self.start("t1"), Self.end("t1")])
        #expect(peers.requests.map(\.origin) == [.peer(name: "lead")])
        #expect(Self.texts(peers.requests.first) == ["Review this\n\nSoon", "And this"])
        #expect(names(peers.requests.first) == [.peer(name: "lead"), .peer(name: "docs")])
        #expect(peers.moments.map(\.title) == ["lead asked"])
        let mixed = Self.view([Self.you("u1", input + "\n\nFix the test"), Self.start("t1"), Self.end("t1")])
        #expect(mixed.requests.map(\.origin) == [.user])
        #expect(names(mixed.requests.first) == [.user, .peer(name: "lead"), .peer(name: "docs")])
        #expect(mixed.requests.map(\.state) == [.done])
    }

    @Test func aWhyExchangeDoesNotShow() {
        let why = AgentChatWhy.invocation(UUID())
        let before: [ConversationEvent] = [Self.you("u1"), Self.start("t1"), Self.says("a1", "Fixed.", turn: "t1"), Self.end("t1")]
        let exchange: [ConversationEvent] = [Self.you("w", why), Self.start("t2"), Self.step("s", "graftty why show", turn: "t2"), Self.says("a2", "Because.", turn: "t2"), Self.end("t2")]
        #expect(Self.view(before + exchange) == Self.view(before))
        #expect(Self.view(exchange + before).requests.map(\.id) == ["u1"])
        let joined = Self.view([Self.you("u1"), Self.start("t1"), Self.you("w", why), Self.says("a1", "Fixed.", turn: "t1"), Self.end("t1")])
        #expect(Self.automatic(joined.requests.first).isEmpty)
        for delivery in [ConversationMessage.Delivery.failed(retrySafe: true), .uncertain] {
            let unsent = Self.view([Self.you("u1"), Self.start("t1"), Self.unsent("w", delivery, text: why), Self.says("a1", "Fixed.", turn: "t1"), Self.end("t1")])
            #expect(Self.texts(unsent.requests.first) == ["Fix the test", "Fixed."])
        }
    }

    @Test("@spec CHAT-3.23: When the agent asks something while it answers a Why, the application shall show that work as a request that needs the user, without the Why's instructions, and shall keep it after the answer.")
    func aWhyThatAsksSomethingShows() {
        let ask = { (state: ConversationAsk.State) in Self.record("q", .ask(.init(kind: .question, state: state)), turn: "t2") }
        var deriver = ConversationDeriver()
        _ = deriver.apply([Self.you("u1"), Self.start("t1"), Self.end("t1"),
                           Self.you("w", AgentChatWhy.invocation(UUID())), Self.start("t2"), Self.says("a2", "Let me look.", turn: "t2")])
        #expect(deriver.view.requests.map(\.id) == ["u1"])
        _ = deriver.apply([ask(.open)])
        #expect(deriver.view.requests.map(\.state) == [.done, .needsYou])
        #expect(deriver.view.requests.last?.rows.map(\.id) == ["a2", "q"])
        _ = deriver.apply([ask(.answered(summary: "Yes")), Self.end("t2")])
        #expect(deriver.view.requests.map(\.state) == [.done, .done])
        #expect(deriver.view.requests.last?.rows.map(\.id) == ["a2", "q"])
    }

    // MARK: State

    private static func ask(_ id: String, _ state: ConversationAsk.State = .open, by actor: ConversationActor = .subagent(id: "s", name: "Helper")) -> ConversationEvent {
        record(id, .ask(.init(kind: .approval, state: state, command: "make")), turn: "t1", actor: actor)
    }

    private static func askStates(_ view: ConversationView) -> [ConversationAsk.State] {
        view.requests.flatMap(\.rows).compactMap {
            guard case .ask(let record) = $0.content, case .ask(let ask) = record.body else { return nil }
            return ask.state
        }
    }

    @Test("@spec CHAT-3.26: While a subagent that outlives a stopped turn waits for an answer, the application shall show that the request needs the user, until the subagent's question is closed or the agent ends.")
    func aSubagentsQuestionOutlivesTheStoppedTurn() {
        let stop = Self.end("t1", .stopped)
        for events in [[stop, Self.ask("q")], [Self.ask("q"), stop]] {
            var deriver = ConversationDeriver()
            _ = deriver.apply(Self.working + events)
            #expect(Self.askStates(deriver.view) == [.open])
            #expect(deriver.view.requests.map(\.state) == [.needsYou])
            #expect(!deriver.view.isTurnRunning)
            var ended = deriver
            _ = ended.apply([.ended(reason: "The agent exited.")])
            #expect(Self.askStates(ended.view) == [.interrupted])
            _ = deriver.apply([Self.ask("q", .withdrawn)])
            #expect(Self.askStates(deriver.view) == [.withdrawn])
            #expect(deriver.view.requests.map(\.state) == [.stopped])
        }
        #expect(Self.askStates(Self.view(Self.working + [Self.ask("q", by: .agent), stop])) == [.interrupted])
    }

    @Test func aSubagentsQuestionEndsWithTheAgentsProcess() {
        let view = Self.view(Self.working + [Self.ask("q"), Self.end("t1", .cutOff)])
        #expect(Self.askStates(view) == [.interrupted])
        #expect(view.requests.map(\.state) == [.stopped])
    }

    private static let whyAtWork = [you("u1"), start("t1"), end("t1"), you("w", AgentChatWhy.invocation(UUID())), start("t2")]
    private static let joinedMidTurn = [you("u1", turn: "t1"), step("s1", turn: "t1", state: .running)]
    private static let askedMidTurn = [you("u1", turn: "t1"), record("q", .ask(.init(kind: .question)), turn: "t1")]

    @Test("@spec CHAT-3.25: While the agent is in a turn, the application shall count it as working, also while it waits for an answer, answers a Why, or began the turn before Graftty connected.")
    func aTurnRunsUntilItEnds() {
        let question = Self.record("q", .ask(.init(kind: .question)), turn: "t1")
        for events in [Self.working, Self.working + [question], [Self.start("t1")], Self.whyAtWork, Self.joinedMidTurn, Self.askedMidTurn] {
            #expect(Self.view(events).isTurnRunning)
        }
        let over: [[ConversationEvent]] = [
            [], [Self.you("u1")],
            Self.working + [Self.end("t1")],
            Self.working + [.ended(reason: "The agent exited.")],
            Self.whyAtWork + [Self.end("t2")],
            Self.joinedMidTurn + [Self.step("s1", turn: "t1"), Self.end("t1")],
            Self.joinedMidTurn + [.ended(reason: "The agent exited.")],
            Self.askedMidTurn + [.ended(reason: "The agent exited.")],
            Self.working + [Self.task("bg", running: true, turn: "t1"), Self.end("t1")],
            [Self.you("u1"), Self.record("sub", .turn(.started), turn: "s", actor: .subagent(id: "s", name: "Helper"))],
        ]
        for events in over { #expect(!Self.view(events).isTurnRunning) }
    }

    @Test func aWorkingRequestMeansThatATurnRuns() {
        let streams = [
            Self.working + [Self.task("bg", running: true, turn: "t1"), Self.end("t1"), Self.you("u2"), Self.start("t2"), Self.says("a2", "Done.", turn: "t2"), Self.end("t2")],
            Self.whyAtWork + [Self.record("q", .ask(.init(kind: .question)), turn: "t2"), Self.end("t2"), Self.held("h"), Self.start("t3"), .ended(reason: "The agent exited.")],
            Self.joinedMidTurn + [Self.you("u2"), Self.start("t2"), Self.end("t2"), Self.step("s1", turn: "t1")],
            [.textDelta(id: "a1", delta: "Hi"), .textDelta(id: "a1", delta: " there"), Self.start("t1", actor: .graftty), Self.start("t2"), Self.end("t1"), Self.end("t2")],
            Self.askedMidTurn + [.ended(reason: "The agent exited."), Self.step("s2", turn: "t1", state: .running), Self.unsent("m", .failed(retrySafe: true)), Self.unsent("m", .sending)],
        ]
        for events in streams {
            var deriver = ConversationDeriver()
            var followed = ConversationView()
            for event in events {
                let change = deriver.apply([event])
                let works = deriver.view.requests.contains { $0.state == .working }
                #expect(!works || deriver.view.isTurnRunning, "after \(event)")
                let applied = followed.apply(change)
                #expect(applied)
                #expect(followed == deriver.view)
            }
        }
    }

    @Test("@spec CHAT-1.7: While a task that a finished request started still runs, the application shall call the request replied and name the task, and shall call it done when the task ends.")
    func aRunningTaskKeepsARequestFromBeingDone() {
        var deriver = ConversationDeriver()
        _ = deriver.apply([Self.you("u1"), Self.start("t1"), Self.task("bg", running: true, turn: "t1"), Self.says("a1", "Up.", turn: "t1"), Self.end("t1")])
        #expect(deriver.view.requests.first?.state == .replied(running: ["dev server"]))
        #expect(deriver.view.requests.first?.tasks.map(\.id) == ["bg"])
        _ = deriver.apply([Self.task("bg", running: false)])
        #expect(deriver.view.requests.first?.state == .done)
        #expect(deriver.view.requests.first?.tasks == [])
    }

    @Test("@spec CHAT-1.8: While the agent waits for an answer, the application shall call its request one that needs the user.")
    func anOpenAskNeedsTheUser() {
        let ask = { (state: ConversationAsk.State) in Self.record("q", .ask(.init(kind: .question, state: state)), turn: "t1") }
        var deriver = ConversationDeriver()
        _ = deriver.apply([Self.you("u1"), Self.start("t1"), ask(.open)])
        #expect(deriver.view.requests.first?.state == .needsYou)
        _ = deriver.apply([ask(.answered(summary: "Merge"))])
        #expect(deriver.view.requests.first?.state == .working)
    }

    @Test("@spec CHAT-1.9: If a turn is cut off, then the application shall call its request stopped and never working.",
          arguments: [ConversationTurn.Reason.cutOff, .stopped])
    func aCutOffTurnIsStopped(reason: ConversationTurn.Reason) {
        let view = Self.view([Self.you("u1"), Self.start("t1"), Self.step("s1", turn: "t1", state: .running),
                              Self.record("q", .ask(.init(kind: .question)), turn: "t1"), Self.end("t1", reason)])
        #expect(view.requests.first?.state == .stopped)
        #expect(Self.groups(view.requests.first).allSatisfy { !$0.isCurrent })
    }

    @Test(arguments: [(ConversationTurn.Reason.failed("Usage limit"), ConversationRequestState.failed("Usage limit")),
                      (.unknown("merged"), .unknown("merged")), (.completed, .done)])
    func theLastTurnDecidesTheState(reason: ConversationTurn.Reason, state: ConversationRequestState) {
        #expect(Self.view([Self.you("u1"), Self.start("t1"), Self.end("t1", reason)]).requests.first?.state == state)
    }

    @Test func aTurnThatNeverReportedItsEndIsNotWorkingOnceAnotherStarts() {
        let view = Self.view([Self.you("u1"), Self.start("t1"), Self.you("u2", "Now this", turn: "t2"), Self.start("t2")])
        #expect(view.requests.map(\.state).first == .stopped)
        #expect(view.requests.map(\.state).last == .working)
    }

    @Test func aQuestionLeftBehindByATurnTheUserJoinedStopsWaitingWithIt() {
        let ask = Self.record("q", .ask(.init(kind: .question)), turn: "t1")
        var deriver = ConversationDeriver()
        _ = deriver.apply([Self.start("t1", actor: .graftty), ask, Self.you("u1")])
        #expect(deriver.view.requests.map(\.state) == [.needsYou, .working])
        _ = deriver.apply([Self.end("t1", .stopped)])
        #expect(deriver.view.requests.map(\.state) == [.stopped, .stopped])
    }

    @Test func anEndedConversationHasNothingWorkingAndResumes() {
        var deriver = ConversationDeriver()
        _ = deriver.apply([Self.you("u1"), Self.start("t1"), Self.task("bg", running: true, turn: "t1"), .ended(reason: "The agent exited.")])
        #expect(deriver.view.requests.first?.state == .stopped)
        #expect(deriver.view.requests.first?.rows.last?.content == .notice(.init(text: "The agent exited.")))
        _ = deriver.apply([Self.start("t1")])
        #expect(deriver.view.requests.first?.state == .working)
    }

    @Test func anOldStartDoesNotCutOffTheTurnThatRuns() {
        let view = Self.view([Self.you("u1"), Self.start("t1"), Self.says("a1", "Fixed.", turn: "t1"), Self.end("t1"), Self.you("u2", "Next"), Self.start("t2"),
                              Self.start("t1")])
        #expect(view.requests.map(\.state) == [.done, .working])
    }

    @Test func aTaskThatEndedDoesNotRunAgainWhenAnOldStateArrivesLast() {
        var deriver = ConversationDeriver()
        _ = deriver.apply([Self.you("u1"), Self.start("t1"), Self.task("bg", running: true, turn: "t1"), Self.says("a1", "Up.", turn: "t1"), Self.end("t1"),
                           Self.task("bg", running: false), Self.task("bg", running: true)])
        #expect(deriver.view.requests.first?.state == .done)
    }

    @Test func aTaskRunsAgainWhenTheConnectionReturns() {
        let view = Self.view([Self.you("u1"), Self.start("t1"), Self.task("bg", running: true, turn: "t1"), Self.says("a1", "Up.", turn: "t1"), Self.end("t1"),
                              .ended(reason: "The connection dropped."), Self.task("bg", running: true)])
        #expect(view.requests.first?.state == .replied(running: ["dev server"]))
    }

    @Test(arguments: ["t1", nil])
    func workWhoseTurnWasNeverReportedStopsWithTheAgent(turn: String?) {
        var deriver = ConversationDeriver()
        _ = deriver.apply([Self.you("u1", turn: turn), Self.step("s1", turn: turn, state: .running)])
        #expect(deriver.view.requests.first?.state == .working)
        _ = deriver.apply([.ended(reason: "The agent exited.")])
        #expect(deriver.view.requests.first?.state == .stopped)
        #expect(Self.groups(deriver.view.requests.first).map(\.isCurrent) == [false])
        _ = deriver.apply([Self.step("s2", turn: turn, state: .running)])
        #expect(deriver.view.requests.first?.state == .working)
    }

    @Test func aWaitingMessageGetsTheWorkOfATurnWhoseStartWasNotReported() {
        for message in [Self.you("u1"), Self.held("u1")] {
            let view = Self.view([message, Self.step("s1", turn: "t1", state: .running)])
            #expect(view.requests.map(\.id) == ["u1"])
            #expect(view.requests.map(\.state) == [.working])
        }
        let automatic = Self.view([Self.you("u1"), Self.start("t1", actor: .graftty), Self.step("s1", turn: "t1")])
        #expect(automatic.requests.map(\.state) == [.waitingToStart, .working])
    }

    @Test func aQuestionWhoseTurnBrokeOffIsNotOpen() {
        func states(_ view: ConversationView) -> [ConversationAsk.State] {
            view.requests.flatMap(\.rows).compactMap { if case .ask(let record) = $0.content, case .ask(let ask) = record.body { ask.state } else { nil } }
        }
        var deriver = ConversationDeriver()
        _ = deriver.apply([Self.you("u1"), Self.start("t1"), Self.record("q", .ask(.init(kind: .question)), turn: "t1")])
        #expect(states(deriver.view) == [.open])
        _ = deriver.apply([Self.end("t1", .stopped)])
        #expect(states(deriver.view) == [.interrupted])
    }

    // MARK: Rows

    @Test func notesFoldWithTheStepsWhenTheTurnEnds() {
        let during: [ConversationEvent] = [Self.you("u1"), Self.start("t1"), Self.step("s1", turn: "t1"), Self.says("n1", "Now the tests.", turn: "t1"),
                                           Self.step("s2", turn: "t1")]
        #expect(Self.texts(Self.view(during).requests.first) == ["Fix the test", "Now the tests."])
        let request = Self.view(during + [Self.says("a1", "Fixed.", turn: "t1"), Self.end("t1")]).requests.first
        #expect(Self.texts(request) == ["Fix the test", "Fixed."])
        #expect(Self.groups(request).map { $0.steps.map(\.id) } == [["s1", "s2"]])
        #expect(Self.groups(request).map { $0.notes.map(\.id) } == [["n1"]])
    }

    @Test func theLastTextOfATurnStays() {
        let request = Self.view([Self.you("u1"), Self.start("t1"), Self.says("a1", "Fixed.", turn: "t1"), Self.step("s1", turn: "t1"), Self.end("t1")]).requests.first
        #expect(Self.texts(request) == ["Fix the test", "Fixed."])
    }

    @Test func textBeforeAnAskStays() {
        let request = Self.view([Self.you("u1"), Self.start("t1"), Self.says("a1", "Two ways.", turn: "t1"), Self.step("s1", turn: "t1"),
                                 Self.record("q", .ask(.init(kind: .question, state: .answered(summary: "A"))), turn: "t1"),
                                 Self.says("a2", "Done.", turn: "t1"), Self.end("t1")]).requests.first
        #expect(Self.texts(request) == ["Fix the test", "Two ways.", "Done."])
    }

    @Test func anAnswerFollowedOnlyByGrafttysOwnCommandStays() {
        let request = Self.view([Self.you("u1"), Self.start("t1"), Self.says("a1", "Fixed.", turn: "t1"),
                                 Self.step("s1", "graftty context update --stdin", turn: "t1"), Self.says("a2", "Anything else.", turn: "t1"),
                                 Self.end("t1")]).requests.first
        #expect(Self.texts(request) == ["Fix the test", "Fixed.", "Anything else."])
    }

    @Test("@spec CHAT-1.10: The application shall never show launch text as the user's words, or a command that only reports to Graftty as a step.")
    func launchTextAndGrafttysOwnCommandsNeverShow() throws {
        let launch = WorktreePromptContent.bootstrapPrompt
        let footer = ManagedAgentPrompt.primary.footer(id: "a", assignmentID: UUID().uuidString)
        let view = Self.view([Self.record("g", .message(.init(text: launch)), actor: .graftty), Self.you("u1", "Fix it\n\n" + footer)])
        #expect(view.requests.map { Self.texts($0) } == [[], ["Fix it"]])
        #expect(view.requests.first?.rows.map(\.content) == [.notice(.init(text: "Started by Graftty", technicalDetail: launch))])
        let older = Self.view([Self.you("g", launch + "\n\nManaged agent claude-1, assignment A. You are the primary agent for this worktree.")])
        #expect(older.requests.map(\.origin) == [.graftty])
        #expect(older.requests.map { Self.texts($0) } == [[]])
    }

    private static let decides = "graftty context update --stdin <<'E'\n{\"now\":{\"summary\":\"x\"},\"historyEntry\":{\"headline\":\"Keep the cache\",\"detail\":\"It is faster\"}}\nE"

    @Test("""
    @spec CHAT-4.40: When an agent reports an entry for the history to Graftty, the application shall add its headline to the conversation's key moments, at the row before it.
    """, arguments: [
        decides, "cd /w && \(decides)", "/bin/zsh -lc \"graftty context update --stdin <<'E'\n{\\\"historyEntry\\\":{\\\"headline\\\":\\\"Keep the cache\\\"}}\nE\"",
        "echo '{\"historyEntry\":{\"headline\":\"Keep the cache\"}}' | graftty context update --stdin",
    ])
    func decisionsAreMoments(command: String) {
        let view = Self.view([Self.you("m"), Self.start("t", cause: "m"), Self.step("s1", turn: "t"), Self.says("a", "I keep the cache because it is faster.", turn: "t"),
                              Self.step("d", command, turn: "t"), Self.step("s2", turn: "t"), Self.end("t")])
        #expect(view.moments.map(\.title) == ["You asked", "Keep the cache"])
        #expect(view.moments.last?.rowID == "a")
        #expect(!Self.groups(view.requests.first).flatMap(\.steps).contains { $0.id == "d" })
    }

    private static let reportTool = "mcp__plugin_graftty_graftty__context_update"

    private static func moments(afterTool tool: String, summary: String?, state: ConversationStep.State = .finished) -> [ConversationMoment] {
        view([you("m"), start("t", cause: "m"), says("a", "I keep the cache.", turn: "t"),
              record("d", .step(.init(tool: tool, summary: summary, state: state)), turn: "t"), step("s", turn: "t"), end("t")]).moments
    }

    @Test func aDecisionReportedWithTheToolIsAMoment() {
        let moments = Self.moments(afterTool: Self.reportTool, summary: " Keep the cache\n")
        #expect(moments.map(\.title) == ["You asked", "Keep the cache"])
        #expect(moments.last?.rowID == "a")
    }

    @Test(arguments: [(reportTool, nil, .finished), (reportTool, "", .finished), (reportTool, " \n", .finished),
                      (reportTool, "Keep the cache", .running), (reportTool, "Keep the cache", .failed), (reportTool, "Keep the cache", .stopped),
                      ("mcp__plugin_graftty_graftty__team_send", "Keep the cache", .finished), ("mcp__other__context_update", "Keep the cache", .finished)]
                     as [(String, String?, ConversationStep.State)])
    func otherToolsAndUnfinishedReportsAreNoMoments(tool: String, summary: String?, state: ConversationStep.State) {
        #expect(Self.moments(afterTool: tool, summary: summary, state: state).map(\.title) == ["You asked"])
    }

    @Test func aDecisionAmongStepsLeadsToTheirRow() {
        let view = Self.view([Self.you("m"), Self.start("t", cause: "m"), Self.step("s1", turn: "t"), Self.step("d", Self.decides, turn: "t"), Self.step("s2", turn: "t")])
        let steps = view.requests[0].rows.first { if case .steps = $0.content { true } else { false } }
        #expect(view.moments.last?.rowID == steps?.id)
    }

    @Test(arguments: [ConversationStep.State.running, .failed, .stopped])
    func aReportThatDidNotArriveIsNoMoment(state: ConversationStep.State) {
        let view = Self.view([Self.you("m"), Self.start("t", cause: "m"), Self.step("d", Self.decides, turn: "t", state: state)])
        #expect(view.moments.map(\.title) == ["You asked"])
    }

    @Test(arguments: ["graftty context update --stdin <<'E'\n{\"now\":{\"summary\":\"x\"}}\nE", "git commit -m '{\"historyEntry\":{\"headline\":\"No\"}}'",
                      "graftty context update --stdin <<'E'\n{\"historyEntry\":{\"headline\":\"  \"}}\nE", "graftty context update --stdin <<'E'\nnot JSON\nE"])
    func otherCommandsAreNoMoments(command: String) {
        let view = Self.view([Self.you("m"), Self.start("t", cause: "m"), Self.step("d", command, turn: "t")])
        #expect(view.moments.map(\.title) == ["You asked"])
    }

    @Test(arguments: [("graftty context update --stdin <<'E'\n{\"now\":1}\nE", false), ("graftty attention report --stdin", false),
                      ("/Applications/Graftty.app/Contents/Helpers/graftty context update --stdin", false),
                      ("cd /w && graftty context update --stdin <<'E'\ngit push\nE\n", false), ("echo '{}' | graftty context update --stdin", false),
                      ("/bin/zsh -lc \"graftty context update --stdin\"", false), ("GRAFTTY_LOG=1 graftty attention report --stdin", false),
                      ("grep -rn \"graftty context update\" Sources", true), ("git commit -m 'graftty attention report'", true),
                      ("git push && graftty context update --stdin", true), ("graftty context update --stdin <<'E'\n{}\nE\ngit push", true),
                      ("echo \"$(rm -rf a)\" | graftty context update --stdin", true), ("echo a > b; graftty context update --stdin", true),
                      ("cd /w && \\\n  graftty context update --stdin", false), ("# Report\r\ngraftty context update --stdin", false),
                      ("graftty context update --x $'\\''; git push # '", true), ("graftty context update --stdin <<E\nE\\\n\ngit push\nE", true),
                      ("graftty context update # x\r\ngit push", true), ("graftty context show --json", true), ("graftty team send a b", true), ("echo hi", true),
                      ("echo $'\\''; git push; echo $'\\''; graftty context update", true), ("echo $\"a\"; graftty context update", true),
                      ("echo \"${x-\"}\"; git push; \"${x-\"}\"; graftty context update", true), ("graftty context update < $'a'", true),
                      ("./graftty context update", true), ("/tmp/graftty context update", true), ("./bash -c 'graftty context update'", true),
                      ("PATH=./x graftty context update", true), ("PATH=./x; graftty context update", true), ("FOO=1 graftty context update", true)])
    func onlyReportsToGrafttyAreLeftOut(command: String, shows: Bool) {
        let request = Self.view([Self.you("u1"), Self.start("t1"), Self.step("s1", command, turn: "t1")]).requests.first
        #expect(Self.groups(request).isEmpty == !shows)
    }

    @Test func aReportThroughGrafttysToolIsLeftOutToo() {
        let tool = Self.record("s1", .step(.init(tool: "mcp__plugin_graftty_graftty__context_update", state: .finished)), turn: "t1")
        #expect(Self.groups(Self.view([Self.you("u1"), Self.start("t1"), tool]).requests.first).isEmpty)
    }

    @Test("@spec CHAT-1.11: The application shall say that steps changed nothing only when the worktree was compared and no file had changed.")
    func unchangedNeedsProof() {
        func group(_ target: String?) -> ConversationStepGroup? {
            let files = target.map { [Self.record("f", .result(.init(kind: .files, title: "Files", target: $0)), turn: "t1")] } ?? []
            return Self.groups(Self.view([Self.you("u1"), Self.start("t1"), Self.step("s1", turn: "t1")] + files
                + [Self.says("a", "Done.", turn: "t1"), Self.end("t1")]).requests.first).first
        }
        #expect(group(nil)?.provenUnchanged == false)
        #expect(group("a.swift")?.provenUnchanged == false)
        #expect(group("")?.provenUnchanged == true)
    }

    @Test func aGroupCountsChangedFilesAndFailures() {
        func edit(_ id: String, _ path: String, _ state: ConversationStep.State = .finished) -> ConversationEvent {
            Self.record(id, .step(.init(tool: "Edit", paths: [path], added: 1, removed: 0, state: state)), turn: "t1")
        }
        let read = Self.record("r", .step(.init(tool: "Read", paths: ["z"], state: .finished)), turn: "t1")
        let group = Self.groups(Self.view([Self.you("u1"), Self.start("t1"), edit("1", "a"), edit("2", "a"), edit("3", "b"), edit("4", "c", .failed), read]).requests.first).first
        #expect(group?.changedFiles == 2)
        #expect(group?.failed == 1)
        #expect(group?.isCurrent == true)
    }

    @Test func resultsSitUnderTheAnswerAndShowTheirLatestState() {
        func pull(_ id: String, _ state: String) -> ConversationEvent {
            Self.record(id, .result(.init(kind: .pullRequest, title: "Fix", target: "https://example.com/1", state: state)), turn: "t1")
        }
        let files = Self.record("f", .result(.init(kind: .files, title: "1 file", target: "a", added: 1, removed: 0)), turn: "t1")
        let view = Self.view([Self.you("u1"), Self.start("t1"), files, pull("p1", "open"), Self.says("a", "Merged.", turn: "t1"), pull("p2", "merged"), Self.end("t1")])
        guard case .results(let results)? = view.requests.first?.rows.last?.content else { Issue.record("no results row"); return }
        #expect(results.map(\.state) == [nil, "merged"])
        #expect(view.results.map(\.kind) == [.pullRequest, .files])
        #expect(view.moments.map(\.title) == ["You asked", "Pull request merged"])
    }

    @Test func theEndOfTheHistoryChangesNothing() {
        var deriver = ConversationDeriver()
        let changes = [[.historyLoaded], Self.working, [.historyLoaded]].map { deriver.apply($0) }
        #expect(changes[0] == ConversationChange())
        #expect(changes[2] == ConversationChange())
    }

    @Test func unknownContentShows() {
        let view = Self.view([Self.you("u1"), Self.record("x", .unknown(kind: "hologram")), .unknown(kind: "pulse")])
        #expect(view.requests.first?.rows.dropFirst().map(\.content) == [.unknown(kind: "hologram"), .unknown(kind: "pulse")])
    }

    // MARK: Text that streams

    @Test func streamedTextAndItsFinishedMessageAreOneRow() {
        var deriver = ConversationDeriver()
        _ = deriver.apply([Self.you("u1"), Self.start("t1"), .textDelta(id: "a1", delta: "Fix"), .textDelta(id: "a1", delta: "ed")])
        #expect(Self.texts(deriver.view.requests.first) == ["Fix the test", "Fixed"])
        _ = deriver.apply([Self.says("a1", "Fixed.", turn: "t1"), .textDelta(id: "a1", delta: " late")])
        #expect(Self.texts(deriver.view.requests.first) == ["Fix the test", "Fixed."])
    }

    @Test func aNewTurnClearsTheSuggestion() {
        var deriver = ConversationDeriver()
        _ = deriver.apply([.settings(.init(model: "opus", suggestion: .init(text: "Ship it", turnID: "t1")))])
        #expect(deriver.view.settings.suggestion?.text == "Ship it")
        let change = deriver.apply([Self.you("u1"), Self.start("t2")])
        #expect(change.settings?.suggestion == nil)
        #expect(deriver.view.settings == .init(model: "opus"))
    }

    // MARK: Changes

    private static let everything: [ConversationEvent] = [
        start("t0", actor: .graftty), you("u1"), start("t1"), says("n1", "Looking.", turn: "t1"), step("s1", turn: "t1", state: .running),
        step("s1", turn: "t1"), task("bg", running: true, turn: "t1"), .textDelta(id: "a1", delta: "Fix"), .textDelta(id: "a1", delta: "ed."),
        says("a1", "Fixed.", turn: "t1"), end("t1"), .settings(.init(suggestion: .init(text: "Ship it", turnID: "t1"))),
        step("late", turn: "t0"), you("u2", "Ship it"), start("t2"), record("q", .ask(.init(kind: .question)), turn: "t2"),
        you("u3", "Wait"), record("q", .ask(.init(kind: .question, state: .answered(summary: "Yes"))), turn: "t2"),
        record("p", .result(.init(kind: .pullRequest, title: "Fix", target: "1", state: "open")), turn: "t2"), .unknown(kind: "pulse"),
        end("t2", .failed("Limit")), task("bg", running: false), start("t3", cause: "bg"), says("a3", "It ended.", turn: "t3"), end("t3"),
        .ended(reason: "The agent exited."),
    ]

    @Test("@spec CHAT-1.12: The application shall derive the same conversation from the same events however they are grouped.")
    func groupingEventsDoesNotMatter() {
        let whole = Self.view(Self.everything)
        for size in [1, 2, 3, 7] {
            var deriver = ConversationDeriver()
            var client = ConversationView()
            for start in stride(from: 0, to: Self.everything.count, by: size) {
                let change = deriver.apply(Array(Self.everything[start..<min(start + size, Self.everything.count)]))
                let fitted = client.apply(change)
                #expect(fitted)
                #expect(client == deriver.view)
            }
            #expect(deriver.view == whole)
        }
    }

    @Test func applyingTheSameEventsAgainChangesNothing() {
        let events = Self.everything.filter { if case .record = $0 { true } else { false } } + [Self.unsent("waits"), Self.you("last"), Self.unsent("waits too")]
        var deriver = ConversationDeriver()
        _ = deriver.apply(events)
        let before = deriver.view
        _ = deriver.apply(events)
        #expect(deriver.view == before)
    }

    @Test("@spec CHAT-1.13: When something changes in a long conversation, the application shall send only the request it belongs to.")
    func aChangeTouchesOneRequest() {
        var deriver = ConversationDeriver()
        _ = deriver.apply((0..<300).flatMap { [Self.you("u\($0)"), Self.start("t\($0)"), Self.says("a\($0)", "Done.", turn: "t\($0)"), Self.end("t\($0)")] })
        #expect(deriver.view.requests.count == 300)
        _ = deriver.apply([Self.you("u"), Self.start("t")])
        let change = deriver.apply([.textDelta(id: "a", delta: "Hello")])
        #expect(change.requests.map(\.id) == ["u"])
        #expect(change.removed.isEmpty)
        #expect(change.moments == nil && change.results == nil && change.settings == nil)
    }
    private static func encodedBytes(_ change: ConversationChange) throws -> Int { try JSONEncoder().encode(change).count }

    @Test("@spec CHAT-1.14: While a request has thousands of steps, the application shall send only the text or the step that changed.")
    func aChangeInALongRequestIsSmall() throws {
        var deriver = ConversationDeriver()
        func long(_ id: String, _ state: ConversationStep.State) -> ConversationEvent {
            Self.record(id, .step(.init(tool: "Bash", command: "make", outputBytes: 4000, outputTail: String(repeating: "x", count: 4000), state: state)), turn: "t1")
        }
        _ = deriver.apply([Self.you("u1"), Self.start("t1")] + (0..<2000).map { long("s\($0)", .finished) })
        for state in [ConversationStep.State.running, .finished] {
            let change = deriver.apply([long("next", state)])
            #expect(change.requests.count == 1)
            #expect(try Self.encodedBytes(change) < 8192)
        }
        _ = deriver.apply([.textDelta(id: "a", delta: String(repeating: "word ", count: 4000))])
        let change = deriver.apply([.textDelta(id: "a", delta: "more")])
        #expect(change.requests.first?.rows == [.appendText(rowID: "a", utf16Offset: 20_000, text: "more")])
        #expect(try Self.encodedBytes(change) < 2048)
    }

    @Test func aStepBesideManyNotesSendsOnlyItself() throws {
        func note(_ index: Int) -> ConversationEvent {
            Self.record("n\(index)", .message(.init(text: String(repeating: "word ", count: 200))), turn: "t1", actor: .subagent(id: "s", name: nil))
        }
        var deriver = ConversationDeriver()
        _ = deriver.apply([Self.you("u1"), Self.start("t1"), Self.step("s1", turn: "t1")] + (0..<100).map(note))
        for event in [Self.step("s2", turn: "t1", state: .running), note(100)] {
            var client = deriver.view
            let change = deriver.apply([event])
            #expect(try Self.encodedBytes(change) < 8192)
            let fitted = client.apply(change)
            #expect(fitted)
            #expect(client == deriver.view)
        }
        #expect(Self.groups(deriver.view.requests.first).map(\.notes.count) == [101])
    }

    @Test func aStepThatEndedCarriesNoOutput() {
        func step(_ state: ConversationStep.State) -> ConversationEvent {
            Self.record("s", .step(.init(tool: "Bash", outputBytes: 2, outputTail: "ok", state: state)), turn: "t1")
        }
        func tail(_ events: [ConversationEvent]) -> String? {
            guard case .step(let step)? = Self.groups(Self.view([Self.you("u1"), Self.start("t1")] + events).requests.first).first?.steps.first?.body else { return nil }
            return step.outputTail
        }
        #expect(tail([step(.running)]) == "ok")
        #expect(tail([step(.running), step(.finished)]) == "")
    }

    // MARK: Messages that wait, and messages taken back

    private static let working = [you("u1"), start("t1"), step("s1", turn: "t1")]

    @Test("@spec CHAT-3.32: When a turn fails or is cut off for a reason that the agent reports, the application shall give its request that reason as well as its state.")
    func aRequestSaysWhyItsTurnBroke() {
        let limit = ConversationFailureCause.usageLimit(resetsAt: Date(timeIntervalSinceReferenceDate: 820_000_000))
        let failed = Self.view(Self.working + [Self.end("t1", .failed("No more."), cause: limit)]).requests.last
        #expect(failed?.state == .failed("No more."))
        #expect(failed?.failureCause == limit)
        let silent = Self.view(Self.working + [Self.end("t1", .cutOff, cause: .notResponding)]).requests.last
        #expect(silent?.state == .stopped)
        #expect(silent?.failureCause == .notResponding)
    }

    @Test func aRequestThatTheUserStoppedOrThatSucceededHasNoCause() {
        for reason in [ConversationTurn.Reason.stopped, .completed] {
            #expect(Self.view(Self.working + [Self.end("t1", reason, cause: .signedOut)]).requests.last?.failureCause == nil)
        }
        let again = Self.working + [Self.end("t1", .failed("No."), cause: .signedOut), Self.start("t2", cause: "u1")]
        #expect(Self.view(again).requests.last?.failureCause == nil)
        #expect(Self.view(again + [Self.end("t2")]).requests.last?.failureCause == nil)
        #expect(Self.view(again + [Self.end("t2", .failed("Other."))]).requests.last?.failureCause == nil)
    }

    @Test func aCauseReachesAViewThatFollows() {
        var deriver = ConversationDeriver()
        _ = deriver.apply(Self.working)
        var followed = deriver.view
        for event in [Self.end("t1", .cutOff), Self.end("t1", .cutOff, cause: .notResponding)] {
            let fitted = followed.apply(deriver.apply([event]))
            #expect(fitted)
            #expect(followed == deriver.view)
        }
        #expect(followed.requests.last?.failureCause == .notResponding)
        var new = ConversationView()
        let fitted = new.apply(.init(requests: [.init(id: "u", state: .stopped, failureCause: .notResponding, origin: .user)]))
        #expect(fitted)
        #expect(new.requests.first?.failureCause == .notResponding)
    }

    @Test("""
    @spec CHAT-1.16: When the user holds a message for the agent's next turn, the application shall show it as a request of its own \
    that waits to start, and give that request the turn that takes the message.
    """, arguments: [true, false])
    func aHeldMessageOwnsTheTurnThatTakesIt(isReported: Bool) {
        var deriver = ConversationDeriver()
        _ = deriver.apply(Self.working + [Self.held("h1"), Self.says("a1", "Fixed.", turn: "t1")])
        #expect(deriver.view.requests.map(\.id) == ["u1", "h1"])
        #expect(deriver.view.requests.map(\.state) == [.working, .waitingToStart])
        #expect(Self.texts(deriver.view.requests.first) == ["Fix the test", "Fixed."])
        _ = deriver.apply([Self.end("t1"), Self.start("t2")] + (isReported ? [Self.held("h1", turn: "t2")] : []) + [Self.says("a2", "Written.", turn: "t2")])
        #expect(deriver.view.requests.map(\.state) == [.done, .working])
        #expect(Self.texts(deriver.view.requests.last) == ["Then the docs", "Written."])
    }

    @Test func whatTheUserSendsNowDoesNotJoinAHeldMessage() {
        let view = Self.view(Self.working + [Self.held("h1"), Self.you("u2", "Also this")])
        #expect(view.requests.map(\.id) == ["u1", "h1"])
        #expect(Self.texts(view.requests.first) == ["Fix the test", "Also this"])
        #expect(Self.view(Self.working + [Self.held("h1"), Self.end("t1"), Self.you("u2")]).requests.map(\.id) == ["u1", "h1", "u2"])
        #expect(Self.view(Self.working + [Self.held("h1"), Self.held("h2")]).requests.map(\.state) == [.working, .waitingToStart, .waitingToStart])
    }

    @Test func aHeldMessageGetsItsTurnAfterOtherWork() {
        let other = [Self.end("t1"), Self.start("t2", actor: .graftty), Self.says("a2", "The check passed.", turn: "t2"), Self.end("t2"),
                     Self.you("u2", "And this", turn: "t3"), Self.start("t3"), Self.says("a3", "Sure.", turn: "t3"), Self.end("t3")]
        let view = Self.view(Self.working + [Self.held("h1")] + other + [Self.start("t4"), Self.says("a4", "Written.", turn: "t4")])
        #expect(Self.texts(view.requests.first { $0.id == "h1" }) == ["Then the docs", "Written."])
    }

    @Test func aTurnThatIsAlreadyOpenCanNameTheHeldMessageItTook() {
        let view = Self.view(Self.working + [Self.held("h1"), Self.held("h2"), Self.end("t1"), Self.start("t2"), Self.held("h2", turn: "t2"),
                                             Self.says("a2", "Both done.", turn: "t2")])
        #expect(view.requests.map(\.state) == [.done, .working, .working])
        #expect(Self.texts(view.requests.last) == ["Then the docs", "Both done."])
    }

    @Test func aHeldMessageInHistoryIsARequestOfItsOwn() {
        let view = Self.view(Self.working + [Self.end("t1"), Self.held("h1", turn: "t2"), Self.start("t2"), Self.says("a2", "Written.", turn: "t2"), Self.end("t2")])
        #expect(view.requests.map(\.id) == ["u1", "h1"])
        #expect(view.requests.map(\.state) == [.done, .done])
    }

    @Test func otherNewsDoesNotLandInAHeldMessage() {
        let waiting = Self.working + [Self.held("h1"), Self.end("t1")]
        let result = Self.record("r", .result(.init(kind: .link, title: "Site", target: "https://example.com")))
        for event in [result, .ended(reason: "The agent exited.")] {
            let view = Self.view(waiting + [event])
            #expect(view.requests.first?.rows.count == 3)
            #expect(view.requests.last?.rows.count == 1)
            #expect(view.requests.last?.state == .waitingToStart)
        }
    }

    @Test func aHeldMessageFromSeveralSendersStaysTogether() {
        let input = WorktreePromptContent.peerMessage(from: "/w/api#lead", text: "Review this") + "\n\nThen the docs"
        let view = Self.view(Self.working + [Self.held("h1", input)])
        #expect(view.requests.map { Self.texts($0) } == [["Fix the test"], ["Then the docs", "Review this"]])
        #expect(Self.view(Self.working + [Self.held("h1", input), .removed(id: "h1")]) == Self.view(Self.working))
    }

    @Test("@spec CHAT-1.17: When a message is taken back, the application shall remove it, and its request if that holds nothing else.")
    func aMessageTakenBackDisappears() {
        var deriver = ConversationDeriver()
        _ = deriver.apply(Self.working)
        let before = deriver.view
        _ = deriver.apply([Self.held("h1")])
        #expect(deriver.view.requests.count == 2)
        #expect(deriver.view.moments.count == 2)
        let change = deriver.apply([.removed(id: "h1")])
        #expect(change.removed == ["h1"])
        #expect(deriver.view == before)
        _ = deriver.apply([Self.you("u2", "And the docs")])
        #expect(Self.texts(deriver.view.requests.first) == ["Fix the test", "And the docs"])
        _ = deriver.apply([.removed(id: "u2"), .removed(id: "nothing")])
        #expect(deriver.view == before)
        _ = deriver.apply([Self.step("s1", "make docs", turn: "t1"), Self.end("t1"), Self.start("t2"), Self.says("a2", "Hm.", turn: "t2")])
        #expect(deriver.view.requests.map(\.origin) == [.user, .agent])
    }

    private static func unsent(_ id: String, _ delivery: ConversationMessage.Delivery = .held(blocked: nil), text: String = "Then the docs",
                               turn: String? = nil) -> ConversationEvent {
        record(id, .message(.init(text: text, submissionID: id, delivery: delivery)), turn: turn, actor: .user)
    }

    @Test("@spec CHAT-1.32: While a message waits for the user to send it again, the application shall show it as a request of its own that waits to start, and no turn shall take it.")
    func aMessageThatWaitsToBeSentAgainTakesNoTurn() {
        let waiting = Self.working + [Self.unsent("m"), Self.end("t1")]
        for turn in [Self.start("t2"), Self.start("t2", cause: "u1"), Self.start("t2", actor: .graftty)] {
            let view = Self.view(waiting + [turn, Self.says("a2", "Something else.", turn: "t2"), Self.end("t2")])
            let held = view.requests.first { Self.texts($0) == ["Then the docs"] }
            #expect(held?.state == .waitingToStart)
            #expect(held?.rows.count == 1)
        }
        #expect(Self.view(Self.working + [Self.unsent("m", turn: "t1")]).requests.map(\.state) == [.working, .waitingToStart])
    }

    private static let beforeSendingAgain = working + [end("t1"), unsent("m"), you("u2", "And the guide"), start("t2")]

    @Test func whatTheUserSendsNowGoesBeforeTheMessagesThatWait() {
        let view = Self.view(Self.beforeSendingAgain + [Self.says("a2", "Done.", turn: "t2"), Self.end("t2")])
        #expect(view.requests.map { Self.texts($0) }.suffix(2) == [["Then the docs"], ["And the guide", "Done."]])
        #expect(view.requests.suffix(2).map(\.state) == [.waitingToStart, .done])
    }

    @Test(arguments: [nil, "t3"])
    func aMessageSentAgainIsTheNewestRequest(turn: String?) {
        let view = Self.view(Self.beforeSendingAgain + [
            Self.end("t2"), Self.unsent("m", .queued), Self.start("t3"), Self.unsent("m", .seen, turn: turn),
            Self.says("a3", "Docs done.", turn: "t3"), Self.end("t3"),
        ])
        #expect(view.requests.map { Self.texts($0) } == [["Fix the test"], ["And the guide"], ["Then the docs", "Docs done."]])
        #expect(view.requests.map(\.state) == [.done, .done, .done])
    }

    @Test(arguments: [nil, "t2"])
    func aMessageSentAgainDuringATurnJoinsItsRequest(turn: String?) {
        let view = Self.view(Self.beforeSendingAgain + [
            Self.unsent("m", .queued), Self.unsent("m", .seen, turn: turn), Self.says("a2", "Both done.", turn: "t2"), Self.end("t2"),
            Self.you("u3", "Thanks"), Self.start("t3"), Self.says("a3", "Sure.", turn: "t3"),
        ])
        #expect(view.requests.map { Self.texts($0) } == [["Fix the test"], ["And the guide", "Then the docs", "Both done."], ["Thanks", "Sure."]])
    }

    @Test(arguments: [false, true])
    func aMessageThatFailedAndIsSentAgainIsTheNewestRequest(duringATurn: Bool) {
        let failed = Self.unsent("m", .failed(retrySafe: true))
        var deriver = ConversationDeriver()
        _ = deriver.apply(duringATurn ? Self.working + [failed, Self.end("t1")] : Self.working + [Self.end("t1"), failed])
        _ = deriver.apply([Self.you("u2"), Self.start("t2"), Self.says("a2", "Newer.", turn: "t2"), Self.end("t2")])
        _ = deriver.apply([Self.unsent("m", .sending), Self.start("t3", cause: "m"), Self.unsent("m", .seen, turn: "t3"),
                           Self.says("a3", "Docs done.", turn: "t3"), Self.end("t3")])
        #expect(Self.texts(deriver.view.requests.last) == ["Then the docs", "Docs done."])
        #expect(Self.texts(deriver.view.requests.dropLast().last) == ["Fix the test", "Newer."])
        #expect(deriver.view.requests.flatMap { Self.texts($0) }.filter { $0 == "Then the docs" }.count == 1)
    }

    @Test func aFailedMessageThatATurnTookKeepsItsPlace() {
        let view = Self.view([Self.unsent("m", .failed(retrySafe: false)), Self.start("t1", cause: "m"), Self.end("t1"),
                              Self.you("u2"), Self.start("t2"), Self.end("t2"), Self.unsent("m", .seen)])
        #expect(Self.texts(view.requests.first) == ["Then the docs"])
        #expect(view.requests.count == 2)
    }

    @Test func aMessageSentAgainForLaterWaitsBehindTheOnesQueuedBeforeIt() {
        let view = Self.view(Self.working + [
            Self.unsent("m"), Self.held("u2", "And the guide"),
            Self.record("m", .message(.init(text: "Then the docs", delivery: .queued, startsNextTurn: true)), actor: .user),
            Self.end("t1"), Self.start("t2"), Self.says("a2", "Guide done.", turn: "t2"), Self.end("t2"),
            Self.start("t3"), Self.says("a3", "Docs done.", turn: "t3"),
        ])
        #expect(view.requests.map { Self.texts($0) } == [["Fix the test"], ["And the guide", "Guide done."], ["Then the docs", "Docs done."]])
    }

    @Test func aMessageThatCouldNotBeSentAgainDoesNotTakeANewerMessagesTurn() {
        let view = Self.view(Self.beforeSendingAgain + [
            Self.end("t2"), Self.unsent("m", .failed(retrySafe: true)), Self.held("u3", "Thanks"), Self.unsent("m"), Self.unsent("m", .failed(retrySafe: true)),
            Self.start("t3"), Self.says("a3", "Sure.", turn: "t3"),
        ])
        #expect(view.requests.contains { Self.texts($0) == ["Thanks", "Sure."] })
    }

    @Test(arguments: [unsent("m", .queued), .removed(id: "m")])
    func aMessageThatNoLongerWaitsLeavesNothingInTheWay(news: ConversationEvent) {
        let view = Self.view(Self.working + [
            Self.end("t1"), Self.you("u2", "And the guide"), Self.unsent("m"), news, Self.start("t2"), Self.says("a2", "Done.", turn: "t2"), Self.end("t2"),
        ])
        #expect(view.requests.count == 2)
        #expect(view.requests.last?.state == .done)
        #expect(Self.texts(view.requests.last).first == "And the guide")
        #expect(Self.texts(view.requests.last).last == "Done.")
    }

    @Test func aWaitingMessageDoesNotSeparateTheMessagesAroundIt() {
        let view = Self.view(Self.working + [
            Self.end("t1"), Self.you("u2", "And the guide"), Self.unsent("m"), Self.you("u3", "And the site"), Self.start("t2"), Self.says("a2", "Both done.", turn: "t2"),
        ])
        #expect(view.requests.map { Self.texts($0) } == [["Fix the test"], ["And the guide", "And the site", "Both done."], ["Then the docs"]])
    }

    @Test func everyEndOfTheAgentHasItsOwnRow() {
        let gone = ConversationEvent.ended(reason: "Gone")
        for start in [[], [Self.start("t1")]] {
            let view = Self.view(start + [Self.unsent("m", .queued), gone, Self.unsent("m")] + start + [Self.unsent("m", .queued), gone])
            let rows = view.requests.flatMap(\.rows).map(\.id)
            #expect(Set(rows).count == rows.count)
            #expect(view.requests.flatMap(\.rows).filter { $0.content == .notice(.init(text: "Gone")) }.count == 2)
        }
    }

    @Test func messagesQueuedDuringATurnLeaveItsRequestWhenTheyWaitToBeSentAgain() {
        let queued = Self.working + [Self.unsent("m", .queued), Self.unsent("n", .queued, text: "And the guide")]
        #expect(Self.view(queued).requests.count == 1)
        let view = Self.view(queued + [Self.end("t1", .cutOff), Self.unsent("m"), Self.unsent("n", text: "And the guide")])
        #expect(view.requests.map { Self.texts($0) } == [["Fix the test"], ["Then the docs"], ["And the guide"]])
        #expect(view.requests.map(\.state) == [.stopped, .waitingToStart, .waitingToStart])
    }

    @Test func aMessageThatSharedARequestWithAWaitingOneIsNotStuck() {
        let view = Self.view([Self.unsent("m", .queued), Self.you("u2", "And the guide"), Self.unsent("m"), Self.start("t1"),
                              Self.says("a1", "Guide done.", turn: "t1")])
        #expect(view.requests.map { Self.texts($0) } == [["And the guide", "Guide done."], ["Then the docs"]])
    }

    @Test func aMessageWhoseTurnBrokeOffLeavesNoEmptyRequest() {
        let view = Self.view([Self.unsent("m", .queued), Self.start("t1"), Self.end("t1", .cutOff), Self.unsent("m")])
        #expect(view.requests.map { Self.texts($0) } == [["Then the docs"]])
        #expect(view.requests.map(\.state) == [.waitingToStart])
    }

    @Test func aWaitingMessageDoesNotJoinTheRequestOfItsCause() {
        let message = Self.record("m", .message(.init(text: "Then the docs", delivery: .held(blocked: nil))), cause: "u1", actor: .user)
        let view = Self.view(Self.working + [Self.end("t1"), message, Self.record("s2", .step(.init(tool: "Bash", state: .finished)), cause: "m")])
        #expect(view.requests.map { Self.texts($0) } == [["Fix the test"], ["Then the docs"]])
        #expect(view.requests.last?.rows.count == 1)
    }

    @Test func allSendersOfAMessageWaitTogether() {
        let input = WorktreePromptContent.peerMessage(from: "/w/api#lead", text: "Review this") + "\n\nThen the docs"
        let waiting = Self.working + [Self.unsent("m", .queued, text: input), Self.end("t1"), Self.unsent("m", text: input)]
        let other = [Self.start("t2"), Self.says("a2", "Hm.", turn: "t2"), Self.end("t2")]
        #expect(Self.view(waiting + other).requests.contains { Self.texts($0) == [input] && $0.state == .waitingToStart })
        let sent = Self.view(waiting + [Self.unsent("m", .queued, text: input), Self.start("t2"), Self.says("a2", "Done.", turn: "t2")])
        #expect(Self.texts(sent.requests.last) == ["Then the docs", "Review this", "Done."])
    }

    @Test func aMessageFromGrafttyShowsWhileItWaits() {
        func graftty(_ delivery: ConversationMessage.Delivery) -> ConversationEvent {
            Self.record("g", .message(.init(text: "Set up the worktree", delivery: delivery)), actor: .graftty)
        }
        #expect(Self.texts(Self.view([graftty(.queued), graftty(.held(blocked: nil))]).requests.first) == ["Set up the worktree"])
        let sent = Self.view([graftty(.queued), graftty(.held(blocked: nil)), graftty(.queued)])
        #expect(sent.requests.map(\.rows.count) == [1])
        #expect(sent.requests.first?.rows.first?.content == .notice(.init(text: "Started by Graftty", technicalDetail: "Set up the worktree")))
    }

    @Test func theEndOfTheAgentShowsBesideAWaitingMessage() {
        let view = Self.view([Self.unsent("m"), .ended(reason: "The agent exited."), .ended(reason: "The agent exited.")])
        #expect(view.requests.first?.state == .waitingToStart)
        #expect(view.requests.dropFirst().flatMap(\.rows).map(\.content) == [.notice(.init(text: "The agent exited."))])
    }

    @Test(arguments: [ConversationMessage.Delivery.sent, .seen, .uncertain, nil])
    func anOlderStateDoesNotHoldAMessageThatWasDelivered(delivery: ConversationMessage.Delivery?) {
        for text in ["Then the docs", WorktreePromptContent.peerMessage(from: "/w/api#lead", text: "Review this") + "\n\nThen the docs"] {
            let message = Self.record("m", .message(.init(text: text, delivery: delivery)), turn: "t1", actor: .user)
            #expect(Self.view(Self.working + [message, Self.unsent("m", text: text)]) == Self.view(Self.working + [message]))
        }
    }

    @Test(arguments: [
        (ConversationMessage.Delivery.failed(retrySafe: false), ConversationMessage.Delivery.held(blocked: nil)),
        (.failed(retrySafe: false), .queued), (.failed(retrySafe: false), .failed(retrySafe: true)), (.seen, .failed(retrySafe: true)),
    ])
    func anOlderStateDoesNotOfferToSendAMessageAgain(known: ConversationMessage.Delivery, late: ConversationMessage.Delivery) {
        let events = Self.working + [Self.unsent("m", known)]
        #expect(Self.view(events + [Self.unsent("m", late)]) == Self.view(events))
    }

    @Test func aMessageThatATurnWorksOnIsNotOfferedAgain() {
        let failed = Self.unsent("m", .failed(retrySafe: true)), start = Self.start("t1", cause: "m")
        for events in [[failed, start], [Self.unsent("m", .sending), start, failed]] {
            var deriver = ConversationDeriver()
            _ = deriver.apply(events)
            guard case .message(let message)? = deriver.record("m")?.body else { Issue.record("The message is gone"); return }
            #expect(message.delivery == .sent)
            #expect(deriver.view.requests.map(\.state) == [.working])
        }
    }

    @Test func aMessageSentAgainDoesNotRepeatTheRowsItPasses() {
        var deriver = ConversationDeriver()
        _ = deriver.apply(Self.working + [Self.unsent("m", .failed(retrySafe: true)), Self.says("a1", "One.", turn: "t1"), Self.says("a2", "Two.", turn: "t1")])
        var followed = deriver.view
        let change = deriver.apply([Self.unsent("m", .sending)])
        #expect(change.requests.flatMap(\.rows).count == 1)
        let fits = followed.apply(change)
        #expect(fits)
        #expect(followed == deriver.view)
        #expect(followed.requests.last?.rows.last?.id == "m")
    }

    @Test func aMessageThatFailedDuringAnAutomaticTurnDoesNotTakeItsAnswer() {
        let automatic = [Self.start("t1", actor: .graftty), Self.says("a1", "Checking.", turn: "t1")]
        for before in [[], [Self.unsent("m")]] {
            let view = Self.view(automatic + before + [Self.unsent("m", .failed(retrySafe: true)), Self.says("a2", "All good.", turn: "t1"), Self.end("t1")])
            #expect(view.requests.map { Self.texts($0) } == [["Checking.", "All good."], ["Then the docs"]])
            #expect(view.requests.map(\.state) == [.done, .failed("The message wasn't sent.")])
        }
    }

    @Test func aWaitingMessageShowsAllItsText() {
        let text = "Looks good\n\n<graftty-system-message>Push it</graftty-system-message>\n\n" + WorktreePromptContent.peerMessage(from: "/w/api#lead", text: "Review this")
        let view = Self.view(Self.working + [Self.unsent("m", .queued, text: text), Self.end("t1"), Self.unsent("m", text: text)])
        #expect(view.requests.map { Self.texts($0) } == [["Fix the test"], [text]])
    }

    @Test("@spec CHAT-3.28: While a message that failed can be sent again, the application shall show all the text that sending it again delivers.")
    func aFailedMessageThatCanBeSentAgainShowsAllItsText() {
        let text = "Looks good\n\n" + WorktreePromptContent.peerMessage(from: "/w/api#lead", text: "Review this")
        let parts = ["Looks good", "Review this"]
        func shown(_ deliveries: ConversationMessage.Delivery...) -> [String] {
            Self.view(deliveries.map { Self.unsent("m", $0, text: text) }).requests.flatMap { Self.texts($0) }
        }
        #expect(shown(.sending) == parts)
        #expect(shown(.sending, .failed(retrySafe: true)) == [text])
        #expect(shown(.sending, .failed(retrySafe: true), .sending) == parts)
        #expect(shown(.sending, .failed(retrySafe: false)) == parts)
    }

    @Test(arguments: [ConversationActor.user, .graftty])
    func aMessageThatWasNotSentTakesNoTurn(actor: ConversationActor) {
        func message(_ delivery: ConversationMessage.Delivery) -> ConversationEvent {
            Self.record("m", .message(.init(text: "CI failed", delivery: delivery)), actor: actor)
        }
        let view = Self.view([message(.held(blocked: nil)), message(.failed(retrySafe: true)), Self.you("u3", "And the guide"),
                              Self.start("t3"), Self.says("a3", "Done.", turn: "t3"), Self.end("t3"), Self.start("t4", actor: .graftty), Self.says("a4", "Pushed.", turn: "t4")])
        #expect(view.requests.map { Self.texts($0) } == [["CI failed"], ["And the guide", "Done."], ["Pushed."]])
        #expect(view.requests.first?.state == .failed("The message wasn't sent."))
    }

    @Test(arguments: [true, false])
    func aMessageOfSeveralSendersThatWasNotSentTakesNoTurn(retrySafe: Bool) {
        let input = WorktreePromptContent.peerMessage(from: "/w/api#lead", text: "Review this") + "\n\nThen the docs"
        let view = Self.view([Self.unsent("m", text: input), Self.unsent("m", .failed(retrySafe: retrySafe), text: input), Self.you("u3", "And the guide"),
                              Self.start("t3"), Self.says("a3", "Done.", turn: "t3"), Self.end("t3")])
        #expect(view.requests.map { Self.texts($0) } == [retrySafe ? [input] : ["Then the docs", "Review this"], ["And the guide", "Done."]])
        #expect(view.requests.map(\.state) == [.failed("The message wasn't sent."), .done])
    }

    @Test func aWaitingMessageNamesWhoWroteIt() {
        let launch = Self.view([Self.unsent("m", text: WorktreePromptContent.bootstrapPrompt)])
        #expect(launch.requests.map(\.origin) == [.graftty])
        #expect(Self.texts(launch.requests.first) == [WorktreePromptContent.bootstrapPrompt])
        #expect(Self.view([Self.unsent("m", text: AgentChatWhy.invocation(UUID()))]).requests.isEmpty)
        let peer = Self.view([Self.unsent("m", text: WorktreePromptContent.peerMessage(from: "/w/api#lead", text: "Review this"))])
        #expect(peer.requests.map(\.origin) == [.peer(name: "lead")])
    }

    @Test func waitingMessagesAreSeparateRequests() {
        let second = Self.record("n", .message(.init(text: "And the guide", delivery: .held(blocked: nil))), cause: "m", actor: .user)
        #expect(Self.view([Self.unsent("m"), second]).requests.map { Self.texts($0) } == [["Then the docs"], ["And the guide"]])
    }

    @Test func aRequestIsNamedAfterTheMessageThatStays() {
        let view = Self.view([Self.unsent("m", .queued), Self.start("t1"), Self.record("p", .message(.init(text: "Review this")), turn: "t1", actor: .peer(name: "lead")),
                              Self.end("t1", .cutOff), Self.unsent("m")])
        #expect(view.requests.map(\.origin) == [.peer(name: "lead"), .user])
        #expect(view.moments.map(\.title) == ["lead asked", "You asked"])
    }

    @Test(arguments: [ConversationMessage.Delivery.failed(retrySafe: true), .uncertain])
    func aMessageFromGrafttyStaysWhenSendingItFails(delivery: ConversationMessage.Delivery) {
        func graftty(_ delivery: ConversationMessage.Delivery) -> ConversationEvent {
            Self.record("g", .message(.init(text: "CI failed on main", delivery: delivery)), actor: .graftty)
        }
        let view = Self.view(Self.working + [Self.end("t1"), graftty(.held(blocked: nil)), graftty(delivery)])
        #expect(view.requests.map { Self.texts($0) } == [["Fix the test"], ["CI failed on main"]])
    }

    /// One request per message: its text and its answer.
    private static func conversation(_ dice: inout Dice) -> (events: [ConversationEvent], waiting: Int) {
        var chunks: [[ConversationEvent]] = []
        let count = 6
        let held = (0..<count).filter { _ in Bool.random(using: &dice) }
        for index in held {
            chunks.append([unsent("m\(index)", .queued, text: "Ask \(index)"), unsent("m\(index)", text: "Ask \(index)")])
        }
        let waiting = held.randomElement(using: &dice).map { [$0] } ?? []
        for index in (0..<count).shuffled(using: &dice) where !waiting.contains(index) {
            let id = "m\(index)", turn = "t\(index)", text = "Ask \(index)"
            var work = [start(turn, cause: Bool.random(using: &dice) ? id : nil), says("a\(index)", "Answer \(index)", turn: turn), end(turn)]
            let news = Int.random(in: 0...3, using: &dice)
            let delivery = [ConversationMessage.Delivery.sent, .seen, .uncertain, nil].randomElement(using: &dice)!
            work.insert(record(id, .message(.init(text: text, delivery: delivery)), turn: Bool.random(using: &dice) ? turn : nil, actor: .user), at: news)
            work.insert(unsent(id, text: text), at: Int.random(in: (news + 1)...4, using: &dice))
            work.insert(unsent(id, .queued, text: text), at: 0)
            chunks.append(work)
        }
        return (Array(chunks.joined()), waiting.count)
    }

    @Test(arguments: 0..<300)
    func everyAnswerStaysWithItsQuestion(seed: UInt64) {
        var dice = Dice(state: seed)
        let (events, waiting) = Self.conversation(&dice)
        var deriver = ConversationDeriver()
        for _ in 0..<2 {
            _ = deriver.apply(events)
            let finished = deriver.view.requests.filter { $0.state == .done }.map { Set(Self.texts($0)) }
            #expect(Set(finished) == Set(events.compactMap { event in
                guard case .record(let record) = event, record.id.hasPrefix("a") else { return nil }
                return ["Ask \(record.id.dropFirst())", "Answer \(record.id.dropFirst())"]
            }), "seed \(seed)")
            #expect(deriver.view.requests.count == finished.count + waiting, "seed \(seed)")
        }
    }

    /// A connection that breaks the rule of `Delivery.held`.
    @Test func newsInTheWrongOrderLosesRepeatsAndOffersNothing() {
        let turn = [Self.start("t2", cause: "m"), Self.says("a2", "Docs done.", turn: "t2"), Self.end("t2")]
        for position in 0...turn.count {
            for before in [[], [Self.unsent("m")], [Self.unsent("m", .queued)]] {
                for late in [[], [Self.unsent("m", .seen)]] where position > 0 || !before.isEmpty {
                    var events = turn
                    events.insert(Self.unsent("m"), at: position)
                    let view = Self.view(Self.working + [Self.end("t1")] + before + events + late)
                    let messages = view.requests.flatMap(\.rows).compactMap { row -> ConversationMessage? in
                        guard case .message(let record) = row.content, case .message(let message) = record.body else { return nil }
                        return message
                    }
                    #expect(messages.map(\.text).sorted() == ["Docs done.", "Fix the test", "Then the docs"])
                    #expect(!messages.contains { if case .held = $0.delivery { true } else { false } })
                }
            }
        }
    }

    @Test func aMessageFromHistoryIsNotHeldAgain() {
        let view = Self.view([Self.you("m", "Then the docs"), Self.start("t2"), Self.says("a2", "Docs done.", turn: "t2"), Self.end("t2"), Self.unsent("m")])
        #expect(view.requests.map { Self.texts($0) } == [["Then the docs", "Docs done."]])
    }

    @Test func workThatAWaitingMessageLeavesBehindIsAutomatic() {
        let view = Self.view([Self.unsent("m", .queued), Self.start("t1"), Self.step("s1", turn: "t1"), Self.end("t1", .cutOff), Self.unsent("m")])
        #expect(view.requests.map { Self.automatic($0) } == [["Continued on its own"], []])
        #expect(view.requests.map(\.origin) == [.agent, .user])
    }

    @Test func launchTextThatTheAgentAnsweredStaysShort() {
        let prompt = Self.record("g", .message(.init(text: WorktreePromptContent.bootstrapPrompt, delivery: .uncertain)), actor: .user)
        let view = Self.view([prompt, Self.start("t1"), Self.says("a1", "Ready.", turn: "t1"), Self.end("t1")])
        #expect(view.requests.map { Self.texts($0) } == [["Ready."]])
    }

    @Test func theEndOfTheAgentTakesNoHiddenMessagesTurn() {
        let graftty = Self.record("g", .message(.init(text: "CI failed", delivery: .queued)), actor: .graftty)
        let view = Self.view([Self.unsent("m"), graftty, .ended(reason: "Gone"), Self.start("t2", actor: .graftty), Self.says("a2", "Fixed.", turn: "t2"), Self.end("t2")])
        #expect(view.requests.contains { $0.rows.map(\.content) == [.notice(.init(text: "Gone"))] })
        #expect(view.requests.contains { Self.automatic($0) == ["CI failed"] && Self.texts($0) == ["Fixed."] })
    }

    @Test func aMessageTakenBackCanBeSentAgain() {
        let again = Self.view(Self.working + [Self.held("h1"), .removed(id: "h1"), Self.held("h1", "Then the guide")])
        #expect(again.requests.map { Self.texts($0) } == [["Fix the test"], ["Then the guide"]])
        #expect(Set(again.requests.map(\.id)).count == 2)
    }

    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state ^ (state >> 29)
        }
    }

    private static func anyEvent(_ dice: inout Dice) -> ConversationEvent {
        let id = "r\(Int.random(in: 0..<25, using: &dice))", turn = "t\(Int.random(in: 0..<6, using: &dice))"
        let turnID = Bool.random(using: &dice) ? turn : nil
        let cause = Int.random(in: 0..<4, using: &dice) == 0 ? "\(["b", "s", "m\(ConversationActor.user)"].randomElement(using: &dice)!)r\(Int.random(in: 0..<25, using: &dice))" : nil
        let actor: ConversationActor = [.agent, .agent, .agent, .user, .user, .graftty, .peer(name: "p"), .subagent(id: "s", name: nil)].randomElement(using: &dice)!
        let flag = Bool.random(using: &dice)
        switch Int.random(in: 0..<17, using: &dice) {
        case 0...2: return record("m\(actor)" + id, .message(.init(text: flag ? "Looking." : "A longer reply?", isComplete: Bool.random(using: &dice))), turn: turnID, cause: cause, actor: actor)
        case 3, 4: return step("s" + id, turn: turnID, state: flag ? .running : .failed)
        case 5: return step("own-" + id, "graftty context update --stdin", turn: turnID)
        case 6: return record("q" + id, .ask(.init(kind: .question, state: flag ? .open : .answered(summary: "A"))), turn: turnID)
        case 7: return task("b" + id, running: flag, turn: turnID)
        case 8: return record("f\(flag)" + id, .result(.init(kind: flag ? .files : .pullRequest, title: "R", target: flag ? "" : "1", state: "open")), turn: turnID)
        case 9, 10: return start(turn, cause: cause, actor: actor)
        case 11: return end(turn, [.completed, .stopped, .cutOff, .failed("x")].randomElement(using: &dice)!)
        case 12: return .textDelta(id: "m\(ConversationActor.agent)" + id, delta: "é more")
        case 13: return .removed(id: "m\(actor)" + id)
        case 14: return record("m\(ConversationActor.user)" + id, .message(.init(text: "Later", startsNextTurn: true)), turn: turnID, actor: .user)
        case 15: return unsent("m\(ConversationActor.user)" + id, flag ? .held(blocked: nil) : .queued, turn: turnID)
        default: return flag ? .ended(reason: "Gone") : .unknown(kind: "pulse")
        }
    }

    @Test(arguments: 0..<200)
    func anyOrderOfEventsGivesEveryDeviceTheSameView(seed: UInt64) {
        var dice = Dice(state: seed)
        let events = (0..<60).map { _ in Self.anyEvent(&dice) }
        let whole = Self.view(events)
        var deriver = ConversationDeriver()
        var client = ConversationView()
        for event in events {
            let change = deriver.apply([event])
            guard client.apply(change), client == deriver.view else {
                Issue.record("seed \(seed): a change did not fit")
                return
            }
        }
        #expect(deriver.view == whole)
        #expect(Set(whole.requests.map(\.id)).count == whole.requests.count)
        for request in whole.requests { #expect(Set(request.rows.map(\.id)).count == request.rows.count) }
    }

    @Test func aResultsRowNamesTheChangedFilesItShows() {
        func files(_ id: String, _ target: String, turn: String) -> ConversationEvent {
            Self.record(id, .result(.init(kind: .files, title: "Files", target: target)), turn: turn)
        }
        var deriver = ConversationDeriver()
        _ = deriver.apply([
            Self.you("u1"), Self.start("t1"), files("f1", "a", turn: "t1"), files("f2", "b", turn: "t1"), files("empty", "", turn: "t1"),
            Self.record("p1", .result(.init(kind: .pullRequest, title: "PR", target: "1")), turn: "t1"), Self.end("t1"),
            Self.you("u2"), Self.start("t2"), files("f3", "", turn: "t2"), Self.end("t2"),
        ])
        #expect(deriver.filesRecordIDs(ofResultsRow: "u1-results") == ["f1", "f2"])
        #expect(deriver.filesRecordIDs(ofResultsRow: "u2-results") == [])
        #expect(deriver.filesRecordIDs(ofResultsRow: "u9-results") == [])
        #expect(deriver.filesRecordIDs(ofResultsRow: "u1") == [])

        // The row shows the same files once, as they were last.
        _ = deriver.apply([files("f4", "a", turn: "t1")])
        #expect(deriver.filesRecordIDs(ofResultsRow: "u1-results") == ["f2", "f4"])
    }
}
