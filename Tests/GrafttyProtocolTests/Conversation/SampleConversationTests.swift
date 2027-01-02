import Foundation
@testable import GrafttyProtocol
import GrafttyTestSupport
import Testing

@Suite(.timeLimit(.minutes(1)))
struct SampleConversationTests {
    private static func view(_ sample: SampleConversation) -> ConversationView {
        var deriver = ConversationDeriver()
        _ = deriver.apply(sample.events)
        return deriver.view
    }

    private static func attach(_ client: ConversationClient) async throws -> (ConversationPage, AsyncStream<ConversationUpdate>) {
        guard case .attached(let page, let updates) = await client.open(nil) else { throw CancellationError() }
        return (page, updates)
    }

    @Test(arguments: SampleConversation.allCases)
    func onlyTheUnknownSampleHasUnknownRows(sample: SampleConversation) {
        let unknown = Self.view(sample).requests.flatMap(\.rows).filter { if case .unknown = $0.content { true } else { false } }
        #expect(unknown.isEmpty == (sample != .unknownContent))
    }

    @Test(arguments: SampleConversation.allCases)
    func changesBuildTheHostsView(sample: SampleConversation) {
        let events = sample.events
        let size = sample == .long ? 200 : 1
        var deriver = ConversationDeriver()
        var client = ConversationView()
        for start in stride(from: 0, to: events.count, by: size) {
            guard client.apply(deriver.apply(Array(events[start..<min(start + size, events.count)]))) else {
                Issue.record("a change did not fit")
                return
            }
        }
        #expect(client == deriver.view)
        #expect(client == Self.view(sample))
    }

    @Test(arguments: [(SampleConversation.ordinary, ConversationRequestState.done), (.working, .working), (.question, .needsYou), (.deletion, .needsYou),
                      (.plan, .needsYou), (.approval, .needsYou), (.failure, .failed("You've reached your usage limit. It resets at 3 PM.")), (.cutOff, .stopped)])
    func eachSampleEndsInItsState(sample: SampleConversation, state: ConversationRequestState) {
        #expect(Self.view(sample).requests.last?.state == state)
    }

    @Test func theLongSampleHasTheSizesTheDesignNames() {
        let records = SampleConversation.long.events.compactMap { if case .record(let record) = $0 { record } else { nil } }
        func count(_ matches: (ConversationBody) -> Bool) -> Int { records.filter { matches($0.body) }.count }
        let steps = count { if case .step = $0 { true } else { false } }
        let images = count { if case .result(let result) = $0 { result.kind == .preview } else { false } }
        let messages = records.compactMap { record -> String? in if case .message(let message) = record.body { message.text } else { nil } }
        #expect(messages.count == 600)
        #expect(images == 400)
        #expect(steps + images + messages.count == 10_000)
        #expect(messages.contains { $0.count >= 20_000 })
        #expect(records.contains { if case .step(let step) = $0.body { step.outputBytes == 150_000 } else { false } })
        let groups = Self.view(.long).requests.flatMap(\.rows).compactMap { if case .steps(let group) = $0.content { group } else { nil } }
        #expect(groups.contains { $0.steps.count == 2000 && $0.notes.count == 100 })
    }

    @Test func theHugeSampleHasALongLineATableAndALongAnswer() {
        let texts = SampleConversation.huge.events.compactMap { event -> String? in
            if case .record(let record) = event, case .message(let message) = record.body { message.text } else { nil }
        }
        #expect(texts.contains { $0.split(separator: "\n").contains { $0.count == 70_000 } })
        #expect(texts.contains { $0.split(separator: "\n").filter { $0.hasPrefix("|") }.count == 102 })
        #expect(texts.contains { $0.count == 20_000 })
    }

    @Test func theClientServesTheSampleAndItsDetails() async throws {
        let client = SampleConversation.long.client()
        let (page, _) = try await Self.attach(client)
        #expect(page.view == Self.view(.long))
        let steps = SampleConversation.long.events.compactMap { event -> ConversationRecord? in
            if case .record(let record) = event, case .step(let step) = record.body, step.outputBytes == 150_000 { record } else { nil }
        }
        let id = try #require(steps.first?.id)
        var output = Data()
        while let part = await client.detail(id, output.count), !part.isEmpty { output += part }
        #expect(output.count == 150_000)
        #expect(await client.detail("nothing", 0) == nil)
        let image = try #require(page.view.results.first { $0.kind == .preview })
        #expect(await client.detail(image.target, 0)?.starts(with: [0x89, 0x50, 0x4E, 0x47]) == true)
    }

    @Test func aPacedClientPlaysTheLastTurnAsUpdates() async throws {
        let (page, updates) = try await Self.attach(SampleConversation.ordinary.client(pace: .milliseconds(1)))
        let final = Self.view(.ordinary)
        var view = page.view
        #expect(view != final)
        for await update in updates {
            guard view.apply(update.change) else { Issue.record("a change did not fit"); return }
            if view == final { return }
        }
        Issue.record("the updates stopped early")
    }

    @Test func twoAnswersToOneQuestionGiveOneResult() async throws {
        let client = SampleConversation.question.client()
        var (page, updates) = try await Self.attach(client)
        let ask = try #require(page.view.requests.last?.rows.compactMap { if case .ask(let record) = $0.content { record } else { nil } }.last)
        guard case .ask(let content) = ask.body, let question = content.questions.first, let option = question.options.first else { throw CancellationError() }
        let decision = AgentChatDecision.answers([question.id: [option.label]])
        #expect(await client.perform(.answer(askID: ask.id, answerID: "1", decision: decision, mode: nil, note: nil)) == .accepted)
        #expect(await client.perform(.answer(askID: ask.id, answerID: "2", decision: decision, mode: nil, note: nil)) == .alreadyAnswered(summary: option.label))
        var iterator = updates.makeAsyncIterator()
        let update = try #require(await iterator.next())
        #expect(update.sequence == page.cursor.sequence + 1)
        let fitted = page.view.apply(update.change)
        #expect(fitted)
        #expect(page.view.requests.last?.state == .working)
        _ = updates
        updates = AsyncStream { $0.finish() }
    }

    @Test func aClientThatReturnsGetsOnlyWhatItMissed() async throws {
        let client = SampleConversation.ordinary.client()
        var (page, _) = try await Self.attach(client)
        #expect(await client.perform(.setModel("sample-small")) == .accepted)
        guard case .resumed(let updates) = await client.open(page.cursor) else { Issue.record("not resumed"); return }
        var missed = updates.makeAsyncIterator()
        let update = try #require(await missed.next())
        let fitted = page.view.apply(update.change)
        #expect(fitted)
        #expect(page.view.settings.model == "sample-small")
    }

    @Test func aHeldMessageWaitsAndCanBeTakenBack() async throws {
        let client = SampleConversation.working.client()
        let before = try await Self.attach(client).0.view
        #expect(await client.perform(.send(id: "later", text: "Then this", files: [], images: [], afterThisTurn: true)) == .accepted)
        #expect(await client.perform(.edit(id: "later", text: "Then that")) == .accepted)
        let request = try await Self.attach(client).0.view.requests.last
        #expect(request?.id == "later")
        #expect(request?.state == .waitingToStart)
        #expect(await client.perform(.takeBack(id: "later")) == .accepted)
        #expect(try await Self.attach(client).0.view == before)
        #expect(await client.perform(.takeBack(id: "later")) != .accepted)
    }

    // MARK: A usage limit

    private let clock = TestClock()

    /// The sample that hit a limit, which resets in an hour.
    private func limited() -> ConversationClient {
        let events = SampleConversation.failure.events.map { event -> ConversationEvent in
            guard case .record(var record) = event, record.failureCause != nil else { return event }
            record.failureCause = .usageLimit(resetsAt: clock.start + 3600)
            return .record(record)
        }
        return SampleConversation.client(events: events, now: { [clock] in clock.now }, sleep: clock.sleep)
    }

    private static func sent(_ view: ConversationView) -> [ConversationMessage] {
        view.requests.flatMap(\.rows).compactMap {
            if case .message(let record) = $0.content, record.actor == .user, case .message(let message) = record.body { message } else { nil }
        }
    }

    @Test func theFailedAndTheCutOffSampleSayWhy() {
        guard case .usageLimit(let date?)? = Self.view(.failure).requests.last?.failureCause else { Issue.record("no limit"); return }
        #expect(date > Date())
        #expect(Self.view(.cutOff).requests.last?.failureCause == .notResponding)
        #expect(Self.view(.failure).settings.models.contains { $0.about != nil })
    }

    @Test func theLimitedSampleContinuesOnceWithoutADevice() async throws {
        let client = limited()
        #expect(await client.perform(.continueAfterLimit(true)) == .accepted)
        #expect(try await Self.attach(client).0.view.settings.continuesAt == clock.start + 3600)
        clock.now = clock.start + 3600
        var continued: [ConversationRow.Content] = []
        while !Task.isCancelled, continued.isEmpty {
            continued = try await Self.attach(client).0.view.requests.flatMap(\.rows).map(\.content).filter { if case .automatic = $0 { true } else { false } }
        }
        #expect(continued == [.automatic(ConversationLimitWait.continuation)])
        #expect(try await Self.attach(client).0.view.settings.continuesAt == nil)
        #expect(await client.perform(.continueAfterLimit(true)) != .accepted)
    }

    @Test func aMessageToTheLimitedSampleWaitsForTheReset() async throws {
        let client = limited()
        let before = try await Self.attach(client).0.view
        #expect(await client.perform(.send(id: "m", text: "Go on", files: [], images: [], afterThisTurn: false)) == .accepted)
        let held = try await Self.attach(client).0.view
        #expect(Self.sent(held).last?.delivery == .held(blocked: nil))
        #expect(Self.sent(held).last?.waitsUntil == clock.start + 3600)
        #expect(await client.perform(.takeBack(id: "m")) == .accepted)
        #expect(try await Self.attach(client).0.view == before)
        #expect(await client.perform(.send(id: "n", text: "Go on", files: [], images: [], afterThisTurn: false)) == .accepted)
        clock.now = clock.start + 3600
        var last = Self.sent(held).last
        while !Task.isCancelled, last?.delivery != .seen { last = Self.sent(try await Self.attach(client).0.view).last }
        #expect(last?.text == "Go on")
        #expect(last?.waitsUntil == nil)
    }

    @Test func aWaitingMessageCanBeSentAtOnce() async throws {
        let client = limited()
        let send = ConversationCommand.send(id: "m", text: "Go on", files: [], images: [], afterThisTurn: false)
        #expect(await client.perform(send) == .accepted)
        #expect(await client.perform(send) == .accepted)
        let message = Self.sent(try await Self.attach(client).0.view).last
        #expect(message?.delivery == .seen)
        #expect(message?.waitsUntil == nil)
    }

    @Test func aMessageSentTwiceArrivesOnce() async throws {
        let client = SampleConversation.ordinary.client()
        for _ in 0..<2 {
            #expect(await client.perform(.send(id: "mine", text: "Thanks", files: [], images: [], afterThisTurn: false)) == .accepted)
        }
        let (page, _) = try await Self.attach(client)
        #expect(page.view.requests.last?.rows.count == 1)
        #expect(page.view.requests.last?.id == "mine")
    }

    @Test(arguments: [
        (.held(blocked: nil), .accepted, .seen),
        (.held(blocked: "It had a screenshot."), .refused("It had a screenshot."), .held(blocked: "It had a screenshot.")),
        (.failed(retrySafe: true), .accepted, .seen),
        (.failed(retrySafe: false), .accepted, .failed(retrySafe: false)),
        (.uncertain, .accepted, .uncertain),
    ] as [(ConversationMessage.Delivery, ConversationOutcome, ConversationMessage.Delivery)])
    func aKnownMessageIsSentAgainOnlyWhenItCertainlyDidNotArrive(
        before: ConversationMessage.Delivery, expected: ConversationOutcome, after: ConversationMessage.Delivery
    ) async throws {
        let waiting = ConversationMessage(text: "Thanks", submissionID: "mine", delivery: before, attachments: ["plan.md"])
        let client = SampleConversation.client(events: [.record(.init(id: "mine", actor: .user, body: .message(waiting)))])
        let outcome = await client.perform(.send(id: "mine", text: "Thanks", files: [], images: [], afterThisTurn: false))
        #expect(outcome == expected)
        let (page, _) = try await Self.attach(client)
        guard case .message(let record)? = page.view.requests.last?.rows.first?.content, case .message(let message) = record.body else {
            Issue.record("the message is gone")
            return
        }
        #expect(message.delivery == after)
        #expect(message.attachments == ["plan.md"])
    }

    @Test(arguments: [nil, "It had a screenshot."])
    func aMessageThatWaitsCanBeTakenBack(reason: String?) async throws {
        let waiting = ConversationMessage(text: "Thanks", submissionID: "mine", delivery: .held(blocked: reason))
        let client = SampleConversation.client(events: [.record(.init(id: "mine", actor: .user, body: .message(waiting)))])
        #expect(await client.perform(.takeBack(id: "mine")) == .accepted)
        #expect(try await Self.attach(client).0.view.requests.isEmpty)
    }

    @Test func aSentMessageNamesItsFiles() async throws {
        let client = SampleConversation.ordinary.client()
        let files = [AgentChatDocument(name: "plan.md", data: Data())]
        #expect(await client.perform(.send(id: "mine", text: "Read it", files: files, images: [Data()], afterThisTurn: false)) == .accepted)
        guard case .message(let record)? = try await Self.attach(client).0.view.requests.last?.rows.first?.content,
              case .message(let message) = record.body else { Issue.record("the message is gone"); return }
        #expect(message.attachments == ["plan.md", "Image"])
    }
}
