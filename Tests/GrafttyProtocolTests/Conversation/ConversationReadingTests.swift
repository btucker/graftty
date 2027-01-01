import Foundation
import GrafttyProtocol
import Testing

struct ConversationReadingTests {
    private static func row(_ id: String) -> ConversationRow {
        .init(id: id, content: .message(.init(id: id, actor: .agent, body: .message(.init(text: id)))))
    }
    private static func results(_ id: String) -> ConversationRow { .init(id: id, content: .results([])) }
    private static func request(_ id: String, _ rows: [ConversationRow]) -> ConversationRequest {
        .init(id: id, state: .done, origin: .user, rows: rows)
    }

    @Test func theRowBeforeTheResultsStandsForThem() {
        let view = ConversationView(requests: [
            Self.request("u1", [Self.row("u1"), Self.row("a1"), Self.results("u1-results")]),
            Self.request("u2", [Self.results("u2-results")]),
            Self.request("u3", [Self.row("u3")]),
        ])
        #expect(view.readingRowID(for: "a1") == "a1")
        #expect(view.readingRowID(for: "u1-results") == "a1")
        #expect(view.readingRowID(for: "u2-results") == "a1")
        #expect(view.readingRowID(for: "u3") == "u3")
        #expect(view.readingRowID(for: "nothing") == nil)
    }

    private static func asked(_ id: String, _ delivery: ConversationMessage.Delivery?, startsNextTurn: Bool = false, turn: String? = nil) -> ConversationRow {
        let message = ConversationMessage(text: id, delivery: delivery, startsNextTurn: startsNextTurn)
        return .init(id: id, content: .message(.init(id: id, turnID: turn, actor: .user, body: .message(message))))
    }

    @Test(arguments: [asked("m", .sending), asked("m", .queued), asked("m", .held(blocked: nil)), asked("m", .failed(retrySafe: true)),
                      asked("m", nil, startsNextTurn: true)])
    func theRowBeforeAMessageThatCanStillMoveStandsForIt(message: ConversationRow) {
        let view = ConversationView(requests: [
            Self.request("u1", [Self.row("u1"), Self.row("a1"), Self.results("u1-results")]), Self.request("m", [message]),
        ])
        #expect(view.readingRowID(for: "m") == "a1")
    }

    @Test(arguments: [asked("m", .sent), asked("m", .seen), asked("m", .uncertain), asked("m", nil), asked("m", nil, startsNextTurn: true, turn: "t1")])
    func aMessageThatTheAgentCanHaveStandsForItself(message: ConversationRow) {
        let view = ConversationView(requests: [Self.request("u1", [Self.row("u1"), Self.row("a1")]), Self.request("m", [message])])
        #expect(view.readingRowID(for: "m") == "m")
    }

    @Test func resultsWithNothingBeforeThemHaveNoReadingRow() {
        let view = ConversationView(requests: [Self.request("u1", [Self.results("u1-results")])])
        #expect(view.readingRowID(for: "u1-results") == nil)
    }
}
