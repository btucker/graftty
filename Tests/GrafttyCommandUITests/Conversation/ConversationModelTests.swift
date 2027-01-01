import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyCommandUI

@MainActor @Suite(.timeLimit(.minutes(1)))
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
    private func until(_ condition: () -> Bool) async { while !Task.isCancelled, !condition() { await Task.yield() } }
    private func text(_ model: ConversationModel) -> String? {
        guard case .message(let record)? = model.view.requests.first?.rows.first?.content, case .message(let message) = record.body else { return nil }
        return message.text
    }

    @Test func itFollowsUpdatesAndReportsALostConnection() async {
        let (updates, feed) = AsyncStream<ConversationUpdate>.makeStream()
        let model = ConversationModel(client: Host([.attached(Self.page("Hi", sequence: 3), updates)]).client)
        #expect(model.connection == .connecting)
        await model.open()
        #expect(model.connection == .live)
        feed.yield(Self.append("old", at: 2, sequence: 3))
        feed.yield(Self.append("!", at: 2, sequence: 4))
        await until { text(model) == "Hi!" }
        feed.finish()
        await until { model.connection == .lost }
        #expect(text(model) == "Hi!")
    }

    @Test func itReopensFromTheLastUpdateItHolds() async {
        let (updates, feed) = AsyncStream<ConversationUpdate>.makeStream()
        let host = Host([.attached(Self.page("Hi", sequence: 3), updates), .attached(Self.page("Hi!?", sequence: 5), AsyncStream { _ in })])
        let model = ConversationModel(client: host.client)
        await model.open()
        feed.yield(Self.append("!", at: 2, sequence: 4))
        await until { text(model) == "Hi!" }
        await model.open()
        #expect(host.cursors.map { $0?.sequence } == [nil, 4])
        #expect(text(model) == "Hi!?")
        #expect(model.connection == .live)
    }

    @Test("""
    @spec CHAT-1.23: When a device opens a conversation again and the host still holds every update it missed, \
    the application shall keep what it shows and load only those updates.
    """)
    func itResumesWithWhatItMissed() async {
        let (updates, feed) = AsyncStream<ConversationUpdate>.makeStream()
        let (missed, more) = AsyncStream<ConversationUpdate>.makeStream()
        let model = ConversationModel(client: Host([.attached(Self.page("Hi", sequence: 3), updates), .resumed(missed)]).client)
        await model.open()
        feed.finish()
        await until { model.connection == .lost }
        await model.open()
        #expect(model.connection == .live)
        #expect(text(model) == "Hi")
        #expect(model.readRowID == "a")
        more.yield(Self.append("!", at: 2, sequence: 4))
        for _ in 0..<1000 where text(model) != "Hi!" { await Task.yield() }
        #expect(text(model) == "Hi!")
    }

    @Test func aChangeThatDoesNotFitLoadsTheConversationAgain() async {
        let (updates, feed) = AsyncStream<ConversationUpdate>.makeStream()
        let host = Host([.attached(Self.page("Hi", sequence: 3), updates), .attached(Self.page("Hi there", sequence: 9), AsyncStream { _ in })])
        let model = ConversationModel(client: host.client)
        await model.open()
        model.draft.text = "Mine"
        feed.yield(Self.append("?", at: 99, sequence: 4))
        await until { text(model) == "Hi there" }
        #expect(host.cursors.count == 2 && host.cursors.allSatisfy { $0 == nil })
        #expect(model.draft.text == "Mine")
    }

    @Test func onlyTheLastOfTwoOpensCounts() async {
        typealias Reply = CheckedContinuation<ConversationFeed, Never>
        let (asked, ask) = AsyncStream<Reply>.makeStream()
        let model = ConversationModel(client: .init(open: { _ in await withCheckedContinuation { _ = ask.yield($0) } }, perform: { _ in .accepted }))
        var replies = asked.makeAsyncIterator()
        let first = Task { await model.open() }
        let early = await replies.next()
        let second = Task { await model.open() }
        let late = await replies.next()
        late?.resume(returning: .attached(Self.page("Hi!", sequence: 4), AsyncStream { _ in }))
        await second.value
        early?.resume(returning: .attached(Self.page("Hi", sequence: 3), AsyncStream { $0.finish() }))
        await first.value
        for _ in 0..<100 { await Task.yield() }
        #expect(text(model) == "Hi!")
        #expect(model.connection == .live)
    }

    @Test func anOlderHostAndAnUnavailableOneAreTold() async {
        let model = ConversationModel(client: Host([.olderHost, .unavailable("Gone")]).client)
        await model.open()
        #expect(model.connection == .olderHost)
        await model.open()
        #expect(model.connection == .unavailable("Gone"))
    }

    @Test func itFindsTheOpenAsk() async {
        let model = ConversationModel(client: SampleConversation.question.client())
        #expect(model.openAsk == nil)
        await model.open()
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

    private typealias EarlierReply = CheckedContinuation<ConversationPage?, Never>

    /// A model that shows only the last row of request `u`, and a host whose earlier page comes when the test says so.
    private func splitRequest(reopens: [ConversationFeed] = []) async
        -> (ConversationModel, AsyncStream<ConversationUpdate>.Continuation, AsyncStream<EarlierReply>) {
        let (updates, feed) = AsyncStream<ConversationUpdate>.makeStream()
        let (asked, ask) = AsyncStream<EarlierReply>.makeStream()
        var page = Self.page("Hi", sequence: 3)
        page.earlier = "k"
        var client = Host([.attached(page, updates)] + reopens).client
        client.earlier = { _ in await withCheckedContinuation { _ = ask.yield($0) } }
        let model = ConversationModel(client: client)
        await model.open()
        return (model, feed, asked)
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
    func anEarlierPageJoinsTheRequestItSplit() async {
        let (model, feed, asked) = await splitRequest()
        var replies = asked.makeAsyncIterator()
        let load = Task { await model.loadEarlier() }
        let reply = await replies.next()
        let again = Task { await model.loadEarlier() }
        feed.yield(Self.append("!", at: 2, sequence: 4))
        for _ in 0..<200 { await Task.yield() }
        reply?.resume(returning: Self.earlierPage(sequence: 5))
        for _ in 0..<200 { await Task.yield() }
        #expect(model.view.requests.map(\.id) == ["u"])
        feed.yield(Self.append("?", at: 3, sequence: 5))
        await load.value
        await again.value
        #expect(model.view.requests.map(\.id) == ["t", "u"])
        #expect(model.view.requests.last?.rows.map(\.id) == ["asked", "a"])
        #expect(model.earlier == nil)
        feed.yield(.init(sequence: 6, change: .init(requests: [.init(id: "u", state: .working, origin: .user, rows: [
            .appendText(rowID: "asked", utf16Offset: 5, text: " more"), .appendText(rowID: "a", utf16Offset: 4, text: ".")])])))
        await until { if case .message(let record)? = model.view.requests.last?.rows.last?.content, case .message(let message) = record.body { message.text == "Hi!?." } else { false } }
        #expect(model.connection == .live)
    }

    @Test func aLostConnectionEndsTheLoad() async {
        let (model, feed, asked) = await splitRequest(reopens: [.attached(Self.page("Hi there", sequence: 9), AsyncStream { _ in })])
        var replies = asked.makeAsyncIterator()
        let load = Task { await model.loadEarlier() }
        let reply = await replies.next()
        feed.yield(Self.append("!", at: 2, sequence: 4))
        feed.finish()
        await until { model.connection == .lost }
        await model.open()
        reply?.resume(returning: Self.earlierPage(sequence: 4))
        await load.value
        #expect(model.view.requests.map(\.id) == ["u"])
        #expect(text(model) == "Hi there")
    }

    @Test func anEarlierPageIsNotMixedIntoAConversationThatOpensAgain() async {
        var page = Self.page("Hi", sequence: 3)
        page.earlier = "k"
        let shown = page
        let (opened, opening) = AsyncStream<CheckedContinuation<ConversationFeed, Never>>.makeStream()
        var client = Host([]).client
        client.open = { cursor in
            if cursor == nil { return .attached(shown, AsyncStream { _ in }) }
            return await withCheckedContinuation { _ = opening.yield($0) }
        }
        let (released, release) = AsyncStream<Void>.makeStream()
        client.earlier = { _ in
            for await _ in released {}
            return await Self.earlierPage(sequence: 3)
        }
        let model = ConversationModel(client: client)
        await model.open()
        let reopen = Task { await model.open() }
        var openings = opened.makeAsyncIterator()
        let reply = await openings.next()
        let load = Task { await model.loadEarlier() }
        for _ in 0..<200 { await Task.yield() }
        reply?.resume(returning: .attached(Self.page("Hi there", sequence: 9), AsyncStream { _ in }))
        await reopen.value
        release.finish()
        await load.value
        #expect(model.view.requests.map(\.id) == ["u"])
        #expect(text(model) == "Hi there")
    }

    @Test func anEarlierPageAskedForWhileTheConversationOpensLoadsAfterwards() async {
        var page = Self.page("Hi", sequence: 3)
        page.earlier = "k"
        let shown = page
        let (opened, opening) = AsyncStream<CheckedContinuation<ConversationFeed, Never>>.makeStream()
        var client = Host([]).client
        client.open = { cursor in
            if cursor == nil { return .attached(shown, AsyncStream { _ in }) }
            return await withCheckedContinuation { _ = opening.yield($0) }
        }
        client.earlier = { _ in await Self.earlierPage(sequence: 3) }
        let model = ConversationModel(client: client)
        await model.open()
        var openings = opened.makeAsyncIterator()
        let replaced = Task { await model.open() }
        let early = await openings.next()
        let load = Task { await model.loadEarlier() }
        for _ in 0..<200 { await Task.yield() }
        let latest = Task { await model.open() }
        let late = await openings.next()
        late?.resume(returning: .resumed(AsyncStream { _ in }))
        await latest.value
        early?.resume(returning: .unavailable("Replaced"))
        await replaced.value
        await load.value
        #expect(model.view.requests.map(\.id) == ["t", "u"])
    }

    @Test func thereIsNoEarlierPageToAdd() async {
        let (model, feed, asked) = await splitRequest()
        var replies = asked.makeAsyncIterator()
        let load = Task { await model.loadEarlier() }
        let reply = await replies.next()
        feed.yield(Self.append("!", at: 2, sequence: 4))
        for _ in 0..<200 { await Task.yield() }
        #expect(text(model) == "Hi")
        reply?.resume(returning: nil)
        await load.value
        #expect(text(model) == "Hi!")
    }

    @Test func resultsAreReadOnceTheRowBeforeThemIs() async {
        let (updates, feed) = AsyncStream<ConversationUpdate>.makeStream()
        var page = Self.page("Hi", sequence: 3)
        page.view.requests[0].rows += [.init(id: "u-results", content: .results([]))]
        let model = ConversationModel(client: Host([.attached(page, updates)]).client)
        await model.open()
        #expect(model.isRead("a"))
        #expect(model.isRead("u-results"))
        let row = ConversationRow(id: "b", content: .message(.init(id: "b", actor: .agent, body: .message(.init(text: "New")))))
        feed.yield(.init(sequence: 4, change: .init(requests: [.init(id: "u", state: .working, origin: .user, rows: [.upsert(row, after: "a")])])))
        await until { model.view.requests[0].rows.count == 3 }
        #expect(model.isRead("a"))
        #expect(!model.isRead("b"))
        #expect(!model.isRead("u-results"))
        #expect(!model.isRead("nothing"))
    }

    @Test func theReadPositionFollowsOtherDevicesAndOnlyForward() async {
        let (updates, feed) = AsyncStream<ConversationUpdate>.makeStream()
        let model = ConversationModel(client: Host([.attached(Self.page("Hi", sequence: 3), updates)]).client)
        await model.open()
        let row = ConversationRow(id: "b", content: .message(.init(id: "b", actor: .agent, body: .message(.init(text: "New")))))
        feed.yield(.init(sequence: 4, change: .init(requests: [.init(id: "u", state: .working, origin: .user, rows: [.upsert(row, after: "a")])], readRowID: "b")))
        await until { model.readRowID == "b" }
        feed.yield(.init(sequence: 5, change: .init(readRowID: "a")))
        feed.yield(Self.append("!", at: 2, sequence: 6))
        await until { text(model) == "Hi!" }
        #expect(model.readRowID == "b")
    }
}
