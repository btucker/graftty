import GrafttyProtocol
import Testing

struct ConversationChangeTests {
    private static func message(_ id: String, _ text: String) -> ConversationRow {
        .init(id: id, content: .message(.init(id: id, actor: .agent, body: .message(.init(text: text, isComplete: false)))))
    }
    private static func step(_ id: String, _ tool: String = "Bash") -> ConversationRecord {
        .init(id: id, actor: .agent, body: .step(.init(tool: tool, state: .finished)))
    }
    private static let view = ConversationView(requests: [.init(id: "u", state: .working, origin: .user, rows: [
        message("a", "Hé"), .init(id: "s1", content: .steps(.init(steps: [step("s1"), step("s2")]))), message("b", "End"),
    ])])
    private static func change(_ rows: [ConversationRowChange], id: String = "u") -> ConversationChange {
        .init(requests: [.init(id: id, state: .done, origin: .user, rows: rows)])
    }
    private static func applied(_ rows: [ConversationRowChange]) -> [ConversationRow]? {
        var view = view
        return view.apply(change(rows)) ? view.requests[0].rows : nil
    }

    @Test func rowsAreAddedReplacedMovedAndRemoved() {
        let new = Self.message("n", "New")
        #expect(Self.applied([.upsert(new, after: nil)])?.map(\.id) == ["n", "a", "s1", "b"])
        #expect(Self.applied([.upsert(new, after: "a")])?.map(\.id) == ["a", "n", "s1", "b"])
        #expect(Self.applied([.upsert(Self.message("a", "Moved"), after: "b")])?.map(\.id) == ["s1", "b", "a"])
        #expect(Self.applied([.upsert(Self.message("b", "Other"), after: "s1")])?.last == Self.message("b", "Other"))
        #expect(Self.applied([.remove(rowID: "s1"), .appendText(rowID: "a", utf16Offset: 2, text: "!")]) == [Self.message("a", "Hé!"), Self.message("b", "End")])
    }

    @Test func stepsReplaceAndExtendTheirGroup() {
        let rows = Self.applied([.steps(rowID: "s1", upserted: [Self.step("s2", "Edit"), Self.step("s3")], group: .init(steps: [], changedFiles: 1))])
        #expect(rows?[1].content == .steps(.init(steps: [Self.step("s1"), Self.step("s2", "Edit"), Self.step("s3")], changedFiles: 1)))
    }

    @Test func otherPartsReplaceTheirOldValueAndNewRequestsGoLast() {
        var view = Self.view
        var change = Self.change([.upsert(Self.message("c", "Hi"), after: nil)], id: "v")
        change.settings = .init(model: "opus")
        let fitted = view.apply(change)
        #expect(fitted)
        #expect(view.requests.map(\.id) == ["u", "v"])
        #expect(view.settings.model == "opus")
        _ = view.apply(.init(removed: ["u"]))
        #expect(view.requests.map(\.id) == ["v"])
    }

    @Test("@spec CHAT-1.15: If a change does not fit the conversation a device holds, then the application shall load the conversation again.",
          arguments: [ConversationRowChange.upsert(message("n", "New"), after: "gone"), .appendText(rowID: "a", utf16Offset: 1, text: "!"),
                      .appendText(rowID: "s1", utf16Offset: 0, text: "!"), .appendText(rowID: "gone", utf16Offset: 0, text: "!"),
                      .steps(rowID: "a", upserted: [], group: .init(steps: [])), .remove(rowID: "gone"), .unknown("fold")])
    func aChangeThatDoesNotFitIsRefused(change: ConversationRowChange) {
        #expect(Self.applied([change]) == nil)
    }
}
