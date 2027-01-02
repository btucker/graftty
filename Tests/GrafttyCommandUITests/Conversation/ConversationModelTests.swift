import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyCommandUI

@MainActor
struct ConversationModelTests {
    private final class Host: @unchecked Sendable {
        private let lock = NSLock()
        private var feeds: [ConversationFeed]
        private var _cursors: [ConversationCursor?] = []
        var cursors: [ConversationCursor?] { lock.withLock { _cursors } }

        init(_ feeds: [ConversationFeed]) { self.feeds = feeds }

        var client: ConversationClient {
            .init(open: { cursor in
                self.lock.withLock {
                    self._cursors.append(cursor)
                    return self.feeds.isEmpty ? .unavailable("No more") : self.feeds.removeFirst()
                }
            }, perform: { _ in .accepted })
        }
    }

    private static let binding = AgentChatBinding(agentID: "a", assignmentID: "b", conversationID: "c")
    private static func page(_ text: String, sequence: Int) -> ConversationPage {
        .init(view: .init(requests: [.init(id: "u", state: .working, origin: .user, rows: [row(text)])]),
              cursor: .init(binding: binding, sequence: sequence, token: "k"), readRowID: "a")
    }
    private static func row(_ text: String) -> ConversationRow {
        .init(id: "a", content: .message(.init(id: "a", actor: .agent, body: .message(.init(text: text, isComplete: false)))))
    }
    private static func append(_ text: String, at offset: Int, sequence: Int) -> ConversationUpdate {
        .init(sequence: sequence, change: .init(requests: [.init(id: "u", state: .working, origin: .user, rows: [
            .appendText(rowID: "a", utf16Offset: offset, text: text)])]))
    }

    /// A time limit alone would count the time that other tests keep the main thread.
    private func until(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let start = ContinuousClock.now
        var turns = 0
        while !condition() {
            let hasTimeLeft = turns < 1000 || ContinuousClock.now - start < .seconds(10)
            try #require(hasTimeLeft && !Task.isCancelled, "The wait ended first", sourceLocation: sourceLocation)
            turns += 1
            await Task.yield()
        }
    }

    /// Calls that wait until the test answers them.
    @MainActor private final class Calls<Answer: Sendable> {
        private var waiting: [CheckedContinuation<Answer, Never>] = []
        func answer() async -> Answer { await withCheckedContinuation { waiting.append($0) } }
        var next: CheckedContinuation<Answer, Never>? { waiting.isEmpty ? nil : waiting.removeFirst() }
    }

    private func next<Answer>(_ calls: Calls<Answer>, sourceLocation: SourceLocation = #_sourceLocation) async throws -> CheckedContinuation<Answer, Never> {
        var call = calls.next
        try await until({ call = call ?? calls.next; return call != nil }, sourceLocation: sourceLocation)
        return try #require(call)
    }

    private func end(_ task: Task<Void, Never>, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        var hasEnded = false
        Task { await task.value; hasEnded = true }
        try await until({ hasEnded }, sourceLocation: sourceLocation)
    }

    private func open(_ model: ConversationModel, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await end(Task { await model.open() }, sourceLocation: sourceLocation)
    }

    private func text(_ model: ConversationModel) -> String? {
        guard case .message(let record)? = model.view.requests.first?.rows.first?.content, case .message(let message) = record.body else { return nil }
        return message.text
    }

    @Test func itFollowsUpdatesAndReportsALostConnection() async throws {
        let (updates, feed) = AsyncStream<ConversationUpdate>.makeStream()
        let model = ConversationModel(client: Host([.attached(Self.page("Hi", sequence: 3), updates)]).client)
        #expect(model.connection == .connecting)
        try await open(model)
        #expect(model.connection == .live)
        feed.yield(Self.append("old", at: 2, sequence: 3))
        feed.yield(Self.append("!", at: 2, sequence: 4))
        try await until { text(model) == "Hi!" }
        feed.finish()
        try await until { model.connection == .lost }
        #expect(text(model) == "Hi!")
    }

    @Test func itReopensFromTheLastUpdateItHolds() async throws {
        let (updates, feed) = AsyncStream<ConversationUpdate>.makeStream()
        let host = Host([.attached(Self.page("Hi", sequence: 3), updates), .attached(Self.page("Hi!?", sequence: 5), AsyncStream { _ in })])
        let model = ConversationModel(client: host.client)
        try await open(model)
        feed.yield(Self.append("!", at: 2, sequence: 4))
        try await until { text(model) == "Hi!" }
        try await open(model)
        #expect(host.cursors.map { $0?.sequence } == [nil, 4])
        #expect(text(model) == "Hi!?")
        #expect(model.connection == .live)
    }

    @Test("""
    @spec CHAT-1.23: When a device opens a conversation again and the host still holds every update it missed, \
    the application shall keep what it shows and load only those updates.
    """)
    func itResumesWithWhatItMissed() async throws {
        let (updates, feed) = AsyncStream<ConversationUpdate>.makeStream()
        let (missed, more) = AsyncStream<ConversationUpdate>.makeStream()
        let model = ConversationModel(client: Host([.attached(Self.page("Hi", sequence: 3), updates), .resumed(missed)]).client)
        try await open(model)
        feed.finish()
        try await until { model.connection == .lost }
        try await open(model)
        #expect(model.connection == .live)
        #expect(text(model) == "Hi")
        #expect(model.readRowID == "a")
        more.yield(Self.append("!", at: 2, sequence: 4))
        try await until { text(model) == "Hi!" }
    }

    @Test func aChangeThatDoesNotFitLoadsTheConversationAgain() async throws {
        let (updates, feed) = AsyncStream<ConversationUpdate>.makeStream()
        let host = Host([.attached(Self.page("Hi", sequence: 3), updates), .attached(Self.page("Hi there", sequence: 9), AsyncStream { _ in })])
        let model = ConversationModel(client: host.client)
        try await open(model)
        model.draft.text = "Mine"
        feed.yield(Self.append("?", at: 99, sequence: 4))
        try await until { text(model) == "Hi there" }
        #expect(host.cursors.count == 2 && host.cursors.allSatisfy { $0 == nil })
        #expect(model.draft.text == "Mine")
    }

    @Test func onlyTheLastOfTwoOpensCounts() async throws {
        let opens = Calls<ConversationFeed>()
        let model = ConversationModel(client: .init(open: { _ in await opens.answer() }, perform: { _ in .accepted }))
        let first = Task { await model.open() }
        let early = try await next(opens)
        let second = Task { await model.open() }
        let late = try await next(opens)
        late.resume(returning: .attached(Self.page("Hi!", sequence: 4), AsyncStream { _ in }))
        try await end(second)
        early.resume(returning: .attached(Self.page("Hi", sequence: 3), AsyncStream { $0.finish() }))
        try await end(first)
        for _ in 0..<100 { await Task.yield() }
        #expect(text(model) == "Hi!")
        #expect(model.connection == .live)
    }

    @Test func anOlderHostAndAnUnavailableOneAreTold() async throws {
        let model = ConversationModel(client: Host([.olderHost, .unavailable("Gone")]).client)
        try await open(model)
        #expect(model.connection == .olderHost)
        try await open(model)
        #expect(model.connection == .unavailable("Gone"))
    }

    @Test func itFindsTheOpenAsk() async throws {
        let model = ConversationModel(client: SampleConversation.question.client())
        #expect(model.openAsk == nil)
        try await open(model)
        #expect(model.openAsk != nil)
    }

    @Test func itLoadsTheDetailsOfARecord() async {
        var client = Host([]).client
        client.detail = { id, offset in id == "s1" ? Data("output".utf8.dropFirst(offset)) : nil }
        let model = ConversationModel(client: client)
        #expect(await model.detail("s1", offset: 3) == Data("put".utf8))
        #expect(await model.detail("other", offset: 0) == nil)
    }

    // MARK: Earlier pages

    /// Updates that tell when the model has dealt with them: it asks for the next one only after that.
    @MainActor private final class Updates {
        private let (source, feed) = AsyncStream<ConversationUpdate>.makeStream()
        private var sent = 0
        private var asked = 0
        var areTaken: Bool { asked > sent }
        var stream: AsyncStream<ConversationUpdate> { .init { await self.next() } }

        func yield(_ update: ConversationUpdate) {
            sent += 1
            feed.yield(update)
        }
        func finish() { feed.finish() }
        private func next() async -> ConversationUpdate? {
            asked += 1
            var updates = source.makeAsyncIterator()
            return await updates.next()
        }
    }

    /// A model that shows only the last row of request `u`, and a host whose earlier page comes when the test says so.
    private func splitRequest(reopens: [ConversationFeed] = []) async throws -> (ConversationModel, Updates, Calls<ConversationPage?>) {
        let updates = Updates()
        let asked = Calls<ConversationPage?>()
        var page = Self.page("Hi", sequence: 3)
        page.earlier = "k"
        var client = Host([.attached(page, updates.stream)] + reopens).client
        client.earlier = { _ in await asked.answer() }
        let model = ConversationModel(client: client)
        try await open(model)
        return (model, updates, asked)
    }

    private static func earlierPage(sequence: Int) -> ConversationPage {
        func message(_ id: String) -> ConversationRow {
            .init(id: id, content: .message(.init(id: id, actor: .user, body: .message(.init(text: id)))))
        }
        return .init(view: .init(requests: [
            .init(id: "t", state: .done, origin: .user, rows: [message("first")]),
            .init(id: "u", state: .working, origin: .user, rows: [message("asked")]),
        ]), cursor: .init(binding: binding, sequence: sequence, token: "k2"))
    }

    @Test("@spec CHAT-3.16: When the user scrolls to the start of what a device holds, the application shall add the earlier part without losing or repeating a change that arrives while it loads.")
    func anEarlierPageJoinsTheRequestItSplit() async throws {
        let (model, updates, asked) = try await splitRequest()
        let load = Task { await model.loadEarlier() }
        let reply = try await next(asked)
        let again = Task { await model.loadEarlier() }
        updates.yield(Self.append("!", at: 2, sequence: 4))
        try await until { updates.areTaken }
        reply.resume(returning: Self.earlierPage(sequence: 5))
        for _ in 0..<200 { await Task.yield() }
        #expect(model.view.requests.map(\.id) == ["u"])
        updates.yield(Self.append("?", at: 3, sequence: 5))
        try await end(load)
        try await end(again)
        #expect(model.view.requests.map(\.id) == ["t", "u"])
        #expect(model.view.requests.last?.rows.map(\.id) == ["asked", "a"])
        #expect(model.earlier == nil)
        updates.yield(.init(sequence: 6, change: .init(requests: [.init(id: "u", state: .working, origin: .user, rows: [
            .appendText(rowID: "asked", utf16Offset: 5, text: " more"), .appendText(rowID: "a", utf16Offset: 4, text: ".")])])))
        try await until { if case .message(let record)? = model.view.requests.last?.rows.last?.content, case .message(let message) = record.body { message.text == "Hi!?." } else { false } }
        #expect(model.connection == .live)
    }

    @Test func aLostConnectionEndsTheLoad() async throws {
        let (model, updates, asked) = try await splitRequest(reopens: [.attached(Self.page("Hi there", sequence: 9), AsyncStream { _ in })])
        let load = Task { await model.loadEarlier() }
        let reply = try await next(asked)
        updates.yield(Self.append("!", at: 2, sequence: 4))
        updates.finish()
        try await until { model.connection == .lost }
        try await open(model)
        reply.resume(returning: Self.earlierPage(sequence: 4))
        try await end(load)
        #expect(model.view.requests.map(\.id) == ["u"])
        #expect(text(model) == "Hi there")
    }

    @Test func anEarlierPageIsNotMixedIntoAConversationThatOpensAgain() async throws {
        var page = Self.page("Hi", sequence: 3)
        page.earlier = "k"
        let shown = page
        let opens = Calls<ConversationFeed>()
        var client = Host([]).client
        client.open = { cursor in
            if cursor == nil { return .attached(shown, AsyncStream { _ in }) }
            return await opens.answer()
        }
        let (released, release) = AsyncStream<Void>.makeStream()
        client.earlier = { _ in
            for await _ in released {}
            return await Self.earlierPage(sequence: 3)
        }
        let model = ConversationModel(client: client)
        try await open(model)
        let reopen = Task { await model.open() }
        let reply = try await next(opens)
        let load = Task { await model.loadEarlier() }
        for _ in 0..<200 { await Task.yield() }
        reply.resume(returning: .attached(Self.page("Hi there", sequence: 9), AsyncStream { _ in }))
        try await end(reopen)
        release.finish()
        try await end(load)
        #expect(model.view.requests.map(\.id) == ["u"])
        #expect(text(model) == "Hi there")
    }

    @Test func anEarlierPageAskedForWhileTheConversationOpensLoadsAfterwards() async throws {
        var page = Self.page("Hi", sequence: 3)
        page.earlier = "k"
        let shown = page
        let opens = Calls<ConversationFeed>()
        var client = Host([]).client
        client.open = { cursor in
            if cursor == nil { return .attached(shown, AsyncStream { _ in }) }
            return await opens.answer()
        }
        client.earlier = { _ in await Self.earlierPage(sequence: 3) }
        let model = ConversationModel(client: client)
        try await open(model)
        let replaced = Task { await model.open() }
        let early = try await next(opens)
        let load = Task { await model.loadEarlier() }
        for _ in 0..<200 { await Task.yield() }
        let latest = Task { await model.open() }
        let late = try await next(opens)
        late.resume(returning: .resumed(AsyncStream { _ in }))
        try await end(latest)
        early.resume(returning: .unavailable("Replaced"))
        try await end(replaced)
        try await end(load)
        #expect(model.view.requests.map(\.id) == ["t", "u"])
    }

    @Test func thereIsNoEarlierPageToAdd() async throws {
        let (model, updates, asked) = try await splitRequest()
        let load = Task { await model.loadEarlier() }
        let reply = try await next(asked)
        updates.yield(Self.append("!", at: 2, sequence: 4))
        try await until { updates.areTaken }
        #expect(text(model) == "Hi")
        reply.resume(returning: nil)
        try await end(load)
        #expect(text(model) == "Hi!")
    }

    @Test func resultsAreReadOnceTheRowBeforeThemIs() async throws {
        let (updates, feed) = AsyncStream<ConversationUpdate>.makeStream()
        var page = Self.page("Hi", sequence: 3)
        page.view.requests[0].rows += [.init(id: "u-results", content: .results([]))]
        let model = ConversationModel(client: Host([.attached(page, updates)]).client)
        try await open(model)
        #expect(model.isRead("a"))
        #expect(model.isRead("u-results"))
        let row = ConversationRow(id: "b", content: .message(.init(id: "b", actor: .agent, body: .message(.init(text: "New")))))
        feed.yield(.init(sequence: 4, change: .init(requests: [.init(id: "u", state: .working, origin: .user, rows: [.upsert(row, after: "a")])])))
        try await until { model.view.requests[0].rows.count == 3 }
        #expect(model.isRead("a"))
        #expect(!model.isRead("b"))
        #expect(!model.isRead("u-results"))
        #expect(!model.isRead("nothing"))
    }

    @Test func theReadPositionFollowsOtherDevicesAndOnlyForward() async throws {
        let (updates, feed) = AsyncStream<ConversationUpdate>.makeStream()
        let model = ConversationModel(client: Host([.attached(Self.page("Hi", sequence: 3), updates)]).client)
        try await open(model)
        let row = ConversationRow(id: "b", content: .message(.init(id: "b", actor: .agent, body: .message(.init(text: "New")))))
        feed.yield(.init(sequence: 4, change: .init(requests: [.init(id: "u", state: .working, origin: .user, rows: [.upsert(row, after: "a")])], readRowID: "b")))
        try await until { model.readRowID == "b" }
        feed.yield(.init(sequence: 5, change: .init(readRowID: "a")))
        feed.yield(Self.append("!", at: 2, sequence: 6))
        try await until { text(model) == "Hi!" }
        #expect(model.readRowID == "b")
    }
}
