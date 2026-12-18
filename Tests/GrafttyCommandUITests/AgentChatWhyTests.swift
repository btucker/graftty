import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

struct AgentChatWhyTests {
    let reply = AgentChatItem(id: "answer", turnID: "this", kind: .agent, text: "Two changes", isComplete: true)
    let file = AgentChatItem(id: "edit", turnID: "this", kind: .fileChange, text: "Sources/Widgets.swift", detail: "+updated", isComplete: true)

    @Test func onlyLiveCapableSessionsOfferWhy() {
        var snapshot = AgentChatSnapshot(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"))
        #expect(!snapshot.canAskWhy)
        snapshot.supportsWhy = true
        #expect(snapshot.canAskWhy)
        snapshot.endedReason = "ended"
        #expect(!snapshot.canAskWhy)
    }

    @Test("@spec AGENT-6.295: When the user holds or secondary-clicks a completed passage in a live conversation that supports explanations, the application shall offer Select and Why in a menu and show explanations in a navigable Time Machine stack without persistent transcript buttons.")
    func passage() throws {
        let why = try #require(FiveWhysContext(reply: reply, passage: "changes", items: [file, reply]))
        #expect(why.passage == "changes")
        let toolOnly = try #require(FiveWhysContext(reply: file, passage: nil, items: [file]))
        #expect(toolOnly.evidence == [file])
        var partial = reply
        partial.isComplete = false
        #expect(FiveWhysContext(reply: partial, passage: nil, items: []) == nil)
    }

    @Test("@spec AGENT-6.296: When the user asks for a new depth, the application shall show loading progress, request one explanation from the bound session through the Why skill and CLI, and reuse completed levels when navigating or reopening.")
    func evidence() throws {
        let other = AgentChatItem(id: "another", turnID: "old", kind: .command, text: "unrelated", isComplete: true)
        let why = try #require(FiveWhysContext(reply: reply, passage: nil, items: [other, file, reply]))
        #expect(why.evidence == [file])
        let question = why.question(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"), previous: ["First"])
        #expect(question.evidence == ["Sources/Widgets.swift\n+updated"])
        #expect(question.previous == ["First"])
    }

    @MainActor @Test("Opening evidence is free and reopening a passage reuses answers within its conversation")
    func explicitExplanations() async throws {
        let history = FiveWhysHistory { question in
            #expect(question.previous.isEmpty)
            return .answer("An answer")
        }
        let binding = AgentChatBinding(agentID: "a", assignmentID: "b", conversationID: "c")
        let context = try #require(FiveWhysContext(reply: reply, passage: nil, items: [file, reply]))
        let trail = history.open(context, binding: binding)
        #expect(trail.answers.isEmpty)
        #expect(!trail.querying)
        await trail.advance()
        let reopened = history.open(context, binding: binding)
        #expect(reopened.answers == ["An answer"])
        let other = AgentChatBinding(agentID: "a", assignmentID: "b", conversationID: "d")
        #expect(history.open(context, binding: other).answers.isEmpty)
        let changed = try #require(FiveWhysContext(reply: reply, passage: nil, items: [reply]))
        #expect(history.open(changed, binding: binding) === trail)
    }

    @MainActor @Test("Each requested depth uses the full path once, shows progress, and can be revisited")
    func navigateDepth() async throws {
        let context = try #require(FiveWhysContext(reply: reply, passage: nil, items: [file, reply]))
        weak var observing: FiveWhysHistory.Trail?
        var calls: [AgentChatWhy] = []
        let history = FiveWhysHistory { question in
            calls.append(question)
            #expect(observing?.querying == true)
            #expect(observing?.depth == question.previous.count + 1)
            if calls.count == 1 { await observing?.advance() }
            switch calls.count {
            case 1: return .answer("First cause")
            case 2: return .answer("Underlying constraint")
            default: return .timedOut
            }
        }
        let trail = history.open(context, binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"))
        observing = trail
        await trail.advance()
        await trail.advance()
        trail.select(1)
        #expect(trail.depth == 1)
        await trail.advance()
        #expect(trail.depth == 2)
        #expect(trail.answers == ["First cause", "Underlying constraint"])
        #expect(calls.map(\.previous) == [[], ["First cause"]])
        await trail.advance()
        #expect(trail.error != nil)
        #expect(trail.answers.count == 2)
        #expect(!trail.querying)
    }

    @Test("The skill turn stays in provider history and out of the visible transcript, including streamed updates")
    func whyTurn() throws {
        let initial = AgentChatSnapshot(binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"), items: [reply])
        var transcript = AgentChatTranscript(snapshot: initial)
        var presentation = AgentChatPresentation.Transcript(initial, worktreePath: nil)
        let events: [AgentChatEvent] = [
            .item(.init(id: "ask", turnID: "skill", kind: .user, text: AgentChatWhy.invocation(UUID()), isComplete: true)),
            .item(.init(id: "notice", turnID: nil, kind: .notice, text: "Connection interrupted", isComplete: true)),
            .item(.init(id: "cli", turnID: "skill", kind: .command, text: "graftty why show", isComplete: true)),
            .textDelta(itemID: "ack", turnID: "skill", kind: .agent, delta: "Explanation"),
            .textDelta(itemID: "ack", turnID: "skill", kind: .agent, delta: " ready."),
            .item(.init(id: "next", turnID: nil, kind: .user, text: "Continue", isComplete: true))
        ]
        for (index, event) in events.enumerated() {
            let update = AgentChatUpdate(sequence: index + 1, event: event)
            transcript.apply(update)
            presentation = try #require(presentation.updating(update, snapshot: transcript.snapshot))
            #expect(presentation.rows == AgentChatPresentation.rows(transcript.snapshot.items))
        }
        #expect(presentation.rows.filter { !$0.isHidden }.map(\.id) == ["answer", "notice", "next"])
        #expect(transcript.snapshot.items.count == 6)
    }

    @MainActor @Test("@spec AGENT-6.280: While the user edits the specific follow-up question returned with a CLI answer, the application shall wait for Go deeper before asking the session, retain the question on its card and include the previous answer.")
    func editableQuestionStaysLocalUntilRequested() async throws {
        var calls: [AgentChatWhy] = []
        let history = FiveWhysHistory { question in
            calls.append(question)
            return .answer("Cause \(question.depth)", nextQuestion: "What caused warning \(question.depth)?")
        }
        let context = try #require(FiveWhysContext(selection: "A warning"))
        let trail = history.open(context, binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"))
        await trail.askIfNew()
        #expect(trail.draftQuestion == "What caused warning 1?")
        trail.draftQuestion = "  Which setting was responsible?  "
        trail.select(0)
        trail.select(1)
        #expect(calls.count == 1)
        await trail.advance()
        #expect(calls.last?.question == "Which setting was responsible?")
        #expect(calls.last?.previous == ["Cause 1"])
        #expect(trail.questions.last == calls.last?.question)
        #expect(trail.draftQuestion == "What caused warning 2?")
    }

    @Test func longerLogsIncludeTheFailureAtTheEnd() throws {
        let log = String(repeating: "a", count: 12000)
        let one = try #require(FiveWhysContext(selection: log + "failure A"))
        let two = try #require(FiveWhysContext(selection: log + "failure B"))
        #expect(one != two)
        #expect(one.passage.hasSuffix("failure A"))
        #expect(one.passage.count <= 8192)
        #expect(one.passage.contains("omitted"))
    }

    @MainActor @Test func retryRetainsTheEditedQuestionAndReplacesItOnlyOnSuccess() async throws {
        var calls: [AgentChatWhy] = []
        let history = FiveWhysHistory { question in
            calls.append(question)
            if calls.count == 2 { return .busy }
            return .answer("Cause \(question.depth)", nextQuestion: "What caused warning \(question.depth)?")
        }
        let context = try #require(FiveWhysContext(selection: "A warning"))
        let trail = history.open(context, binding: .init(agentID: "a", assignmentID: "b", conversationID: "c"))
        await trail.askIfNew()
        trail.draftQuestion = String(repeating: "🚦", count: 257)
        await trail.advance()
        #expect(calls.count == 1)
        trail.draftQuestion = "Which input caused the warning?"
        await trail.advance()
        #expect(trail.error != nil)
        await trail.askIfNew()
        #expect(calls.count == 2)
        #expect(trail.draftQuestion == "Which input caused the warning?")
        await trail.advance()
        #expect(calls.last == calls[1])
        #expect(trail.questions.last == "Which input caused the warning?")
        #expect(trail.draftQuestion == "What caused warning 2?")
    }

    @MainActor @Test("@spec AGENT-6.279: When a user chooses Why? on a nonempty selection in an agent terminal, the application shall ask that session once, add one request per Go deeper action and make no requests for selection, menu presentation or history navigation.")
    func terminalSelectionIsExplicit() async throws {
        let binding = AgentChatBinding(agentID: "a", assignmentID: "one", conversationID: "chat")
        var calls: [AgentChatWhy] = []
        let history = FiveWhysHistory { question in
            calls.append(question)
            return .answer("Cause \(question.depth)", nextQuestion: "What caused warning \(question.depth)?")
        }
        #expect(FiveWhysContext(selection: " \n ") == nil)
        let context = try #require(FiveWhysContext(selection: "Line 1\n  line 2"))
        let trail = history.open(context, binding: binding)
        #expect(calls.isEmpty)
        await trail.askIfNew()
        await trail.askIfNew()
        #expect(calls.map(\.passage) == ["Line 1\n  line 2"])
        #expect(calls[0].evidence.isEmpty)
        for _ in 1...7 { await trail.advance() }
        #expect(calls.map(\.depth) == Array(1...8))
        #expect(calls.last?.previous.last == "Cause 7")
        trail.select(0)
        trail.select(4)
        await history.open(context, binding: binding).askIfNew()
        #expect(calls.count == 8)
        #expect(trail.answers.count == 8)
    }
}
