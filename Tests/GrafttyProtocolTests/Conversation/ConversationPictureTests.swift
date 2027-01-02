import Foundation
import Testing
@testable import GrafttyProtocol

struct ConversationPictureTests {
    private static let ask = ConversationAsk(
        kind: .question, questions: [.init(id: "q", text: "Which?", options: [.init(label: "A")])],
        picture: .init(start: .init(title: "Today", svg: "<svg/>"),
                       states: ["A": .init(title: "With A", status: "Not built", isPlanned: true, svg: "<svg/>", about: "A box")]))

    private static func json(_ ask: ConversationAsk) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(ask)) as? [String: Any])
    }

    private static func decode(_ json: [String: Any]) throws -> ConversationAsk {
        try JSONDecoder().decode(ConversationAsk.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test("""
    @spec CHAT-8.4: When a question comes from a version that sends no picture, or sends one that this version cannot read, \
    the application shall still show the question.
    """)
    func aQuestionNeedsNoPicture() throws {
        var old = try Self.json(Self.ask)
        old["picture"] = nil
        #expect(try Self.decode(old).picture == nil)
        #expect(try Self.decode(old).questions == Self.ask.questions)
        var later = try Self.json(Self.ask)
        later["picture"] = ["states": [1, 2]]
        #expect(try Self.decode(later).picture == nil)
        #expect(try Self.decode(later).questions == Self.ask.questions)
    }

    @Test func aPictureSurvivesTheWire() throws {
        #expect(try Self.decode(Self.json(Self.ask)) == Self.ask)
    }
}
