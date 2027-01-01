import Foundation
import GrafttyProtocol
import Testing

struct ConversationWireTests {
    private static let binding = AgentChatBinding(agentID: "a", assignmentID: "b", conversationID: "c")
    private static let page = ConversationPage(
        view: .init(requests: [.init(id: "u", state: .replied(running: ["dev server"]), origin: .peer(name: "lead"), rows: [
            .init(id: "1", content: .message(.init(id: "1", actor: .user, body: .message(.init(text: "Hi"))))),
            .init(id: "2", content: .steps(.init(steps: [.init(id: "2", actor: .agent, body: .step(.init(tool: "Bash", state: .finished)))], failed: 1))),
            .init(id: "3", content: .ask(.init(id: "3", actor: .agent, body: .ask(.init(kind: .plan, plan: "Plan"))))),
            .init(id: "4", content: .results([.init(kind: .link, title: "a", target: "b")])),
            .init(id: "5", content: .automatic("A check finished")), .init(id: "6", content: .notice(.init(text: "Hm"))),
            .init(id: "7", content: .unknown(kind: "hologram")),
        ])], moments: [.init(id: "m", rowID: "1", at: nil, title: "You asked")], settings: .init(capabilities: ["stop"])),
        cursor: .init(binding: binding, sequence: 4, token: "k"), earlier: "e", readRowID: "1")
    private static let updates = AsyncStream<ConversationUpdate> { $0.finish() }

    private static func roundTrip<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    @Test("@spec CHAT-1.20: When a device asks for the new conversation and the host is older, the application shall show today's Chat.")
    func anOlderHostGivesTodaysChat() {
        let snapshot = AgentChatSnapshot(binding: Self.binding)
        for reply in [AgentChatServerMessage.snapshot(snapshot), .resumed(binding: Self.binding, sequence: 1, updates: [])] {
            guard case .olderHost = ConversationFeed(reply: reply, updates: Self.updates) else {
                Issue.record("An older host's \(reply) must lead to today's Chat")
                continue
            }
        }
    }

    @Test func aHostThatServesTheConversationAttaches() {
        guard case .attached(let page, _) = ConversationFeed(reply: .conversation(.attached(Self.page)), updates: Self.updates) else {
            Issue.record("not attached")
            return
        }
        #expect(page == Self.page)
        guard case .resumed = ConversationFeed(reply: .conversation(.resumed), updates: Self.updates) else {
            Issue.record("not resumed")
            return
        }
        guard case .unavailable("Gone") = ConversationFeed(reply: .unavailable(reason: "Gone"), updates: Self.updates) else {
            Issue.record("not unavailable")
            return
        }
    }

    @Test("@spec CHAT-1.21: While a viewer has not asked for the new conversation, the host shall never send it one.")
    func onlyAViewerThatAskedReceivesTheConversation() {
        let message = AgentChatServerMessage.conversation(.attached(Self.page))
        #expect(!AgentChatFeatures.fullChat.allows(message))
        #expect(!AgentChatFeatures(names: nil).allows(message))
        #expect(!AgentChatFeatures.fullChat.names.contains("conversation"))
        #expect(AgentChatFeatures(names: ["conversation"]).allows(message))
        #expect(AgentChatFeatures(names: nil).allows(.snapshot(.init(binding: Self.binding))))
    }

    @Test func everyMessageSurvivesEncodingAndDecoding() throws {
        let id = UUID()
        let document = AgentChatDocument(name: "a.txt", data: Data([1]))
        let commands: [ConversationCommand] = [
            .send(id: "m", text: "Hi", files: [document], images: [Data([2])], afterThisTurn: true), .edit(id: "m", text: "Ho"), .takeBack(id: "m"),
            .answer(askID: "q", answerID: "n", decision: .answers(["q": ["A"]]), note: "Soon"), .answer(askID: "q", answerID: "n", decision: .accept, note: nil),
            .stop, .forceStop, .stopTask(id: "t"), .setModel("opus"), .setEffort("high"), .setMode("plan"), .read(rowID: "1"), .runInChat,
            .openInTerminal(.whenIdle), .openInTerminal(.stopNow), .unknown("dance"),
        ]
        let client = commands.map { AgentChatClientMessage.conversation(.perform(id: id, command: $0)) }
            + [.conversation(.earlier(id: id, token: "e")), .conversation(.detail(id: id, recordID: "2", offset: 7))]
        #expect(try Self.roundTrip(client) == client)
        let outcomes: [ConversationOutcome] = [.accepted, .refused("No"), .uncertain, .alreadyAnswered(summary: "A"), .unknown("maybe")]
        let change = ConversationChange(requests: [.init(id: "u", state: .done, origin: .user, rows: [
            .upsert(Self.page.view.requests[0].rows[0], after: nil), .upsert(Self.page.view.requests[0].rows[1], after: "1"),
            .appendText(rowID: "1", utf16Offset: 2, text: "!"), .steps(rowID: "2", upserted: [], group: .init(steps: [])),
            .remove(rowID: "3"), .unknown("fold"),
        ])], removed: ["x"], moments: [], results: [], settings: .init())
        let server = outcomes.map { AgentChatServerMessage.conversation(.performed(id: id, outcome: $0)) } + [
            .conversation(.attached(Self.page)), .conversation(.resumed), .conversation(.update(.init(sequence: 5, change: change))),
            .conversation(.earlier(id: id, page: Self.page)), .conversation(.earlier(id: id, page: nil)),
            .conversation(.detail(id: id, data: Data([3]))), .conversation(.detail(id: id, data: nil)),
        ]
        #expect(try Self.roundTrip(server) == server)
    }

    @Test func aMessageWithFilesMayUseTheLargerFrame() {
        func limit(_ command: ConversationCommand) -> Int { AgentChatClientMessage.conversation(.perform(id: UUID(), command: command)).encodedByteLimit }
        #expect(limit(.send(id: "m", text: "", files: [], images: [Data([2])], afterThisTurn: false)) == AgentChatClientMessage.maximumEncodedBytes)
        #expect(limit(.send(id: "m", text: "", files: [.init(name: "a", data: Data([1]))], images: [], afterThisTurn: false)) == AgentChatClientMessage.maximumEncodedBytes)
        #expect(limit(.send(id: "m", text: "Hi", files: [], images: [], afterThisTurn: false)) == AgentChatClientMessage.maximumTextFrameBytes)
    }
}
