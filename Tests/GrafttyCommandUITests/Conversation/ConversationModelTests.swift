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
    private func until(_ condition: () -> Bool) async { while !condition() { await Task.yield() } }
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
}
