import Foundation
import GrafttyProtocol
import Testing

struct ConversationRecordTests {
    private static func record(_ id: String, _ body: ConversationBody, actor: ConversationActor = .agent) -> ConversationRecord {
        ConversationRecord(id: id, turnID: "t", causeID: "c", actor: actor, at: Date(timeIntervalSinceReferenceDate: 1), body: body)
    }

    private static func decode<T: Decodable>(_ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    private static func roundTrip<T: Codable>(_ value: T) throws -> T {
        try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
    }

    @Test("@spec CHAT-1.1: If a conversation record has a kind this version does not know, then the application shall decode it as unknown and keep the records around it.")
    func unknownRecordKeepsItsNeighbours() throws {
        let known = try String(decoding: JSONEncoder().encode(Self.record("a", .notice(.init(text: "Hi")))), as: UTF8.self)
        let records: [ConversationRecord] = try Self.decode(
            "[\(known),{\"id\":\"b\",\"actor\":\"agent\",\"body\":{\"hologram\":{}}},\(known)]")
        #expect(records.count == 3)
        #expect(records.map(\.body) == [.notice(.init(text: "Hi")), .unknown(kind: "hologram"), .notice(.init(text: "Hi"))])
    }

    /// A later version can add a payload to a kind, so a bare name and an object both have to decode.
    @Test(arguments: [#""hologram""#, #"{"hologram":{"depth":3}}"#, #"{"hologram":"deep"}"#])
    func everyNestedKindHasAnUnknownCase(json: String) throws {
        #expect(try Self.decode(json) as ConversationActor == .unknown("hologram"))
        #expect(try Self.decode(json) as ConversationBody == .unknown(kind: "hologram"))
        #expect(try Self.decode(json) as ConversationMessage.Evidence == .unknown("hologram"))
        #expect(try Self.decode(json) as ConversationMessage.Delivery == .unknown("hologram"))
        #expect(try Self.decode(json) as ConversationStep.State == .unknown("hologram"))
        #expect(try Self.decode(json) as ConversationAsk.Kind == .unknown("hologram"))
        #expect(try Self.decode(json) as ConversationAsk.State == .unknown("hologram"))
        #expect(try Self.decode(json) as ConversationResult.Kind == .unknown("hologram"))
        #expect(try Self.decode(json) as ConversationTurn.Reason == .unknown("hologram"))
        #expect(try Self.decode(json) as ConversationEvent == .unknown(kind: "hologram"))
        #expect(try Self.decode(json) as ConversationRequestState == .unknown("hologram"))
        #expect(try Self.decode(json) as ConversationRow.Content == .unknown(kind: "hologram"))
        #expect(try Self.decode(json) as ConversationRowChange == .unknown("hologram"))
        #expect(try Self.decode(json) as ConversationCommand == .unknown("hologram"))
        #expect(try Self.decode(json) as ConversationOutcome == .unknown("hologram"))
        #expect(try Self.decode(json) as ConversationClientMessage == .unknown("hologram"))
        #expect(try Self.decode(json) as ConversationServerMessage == .unknown("hologram"))
    }

    @Test func aKnownKindWithContentItCannotReadIsUnknown() throws {
        #expect(try Self.decode(#"{"turn":"rewound"}"#) as ConversationBody == .unknown(kind: "turn"))
        #expect(try Self.decode(#"{"message":{"words":1}}"#) as ConversationBody == .unknown(kind: "message"))
        #expect(try Self.decode(#"{"answer":{"askID":"q","answerID":"a","decision":"maybe"}}"#) as ConversationCommand == .unknown("answer"))
    }

    private static let bodies: [ConversationBody] = [
        .message(.init(text: "Hi", isComplete: false, submissionID: "s", delivery: .failed(retrySafe: true), finalAnswer: .reported)),
        .message(.init(text: "Hi", delivery: .sending, finalAnswer: .position)),
        .message(.init(text: "Hi", delivery: .queued, finalAnswer: .unknown("vote"))),
        .message(.init(text: "Hi", delivery: .sent)), .message(.init(text: "Hi", delivery: .seen)),
        .message(.init(text: "Hi", delivery: .held(blocked: nil))), .message(.init(text: "Hi", delivery: .held(blocked: "It had a screenshot."))), .message(.init(text: "Hi", delivery: .uncertain)), .message(.init(text: "Hi", delivery: .unknown("pigeon"))),
        .step(.init(tool: "Bash", summary: "Run tests", command: "make", folder: "/w", paths: ["a"], added: 1, removed: 2,
                    exitStatus: 1, outputBytes: 9, outputTail: "oops", state: .failed, approvedBy: "Reviewer")),
        .step(.init(tool: "Read", state: .running)), .step(.init(tool: "Read", state: .finished)),
        .step(.init(tool: "Read", state: .stopped)), .step(.init(tool: "Read", state: .unknown("paused"))),
        .ask(.init(kind: .question, why: "Because", questions: [.init(id: "q", text: "Which?", options: [.init(label: "A")])],
                   effects: ["A": .init(removes: ["x"], keeps: ["y"], unchecked: ["z"], limits: ["l"], isReversible: false)])),
        .ask(.init(kind: .plan, state: .answered(summary: "Approved"), plan: "# Plan", modes: ["default"])),
        .ask(.init(kind: .approval, state: .withdrawn, command: "rm a", folder: "/w", diff: "-a", sessionRule: "Bash(rm:*)")),
        .ask(.init(kind: .unknown("vote"), state: .interrupted, answerableInChat: false)),
        .ask(.init(kind: .question, state: .unknown("parked"))),
        .result(.init(kind: .files, title: "1 file", target: "a", added: 1, removed: 0)),
        .result(.init(kind: .pullRequest, title: "Fix", target: "https://example.com/1", state: "open")),
        .result(.init(kind: .preview, title: "Page", target: "p.html")), .result(.init(kind: .link, title: "Docs", target: "d")),
        .result(.init(kind: .unknown("song"), title: "Song", target: "s")),
        .task(.init(name: "dev server", isRunning: false, exitStatus: 0, canStop: true)),
        .turn(.started), .turn(.ended(.completed)), .turn(.ended(.stopped)), .turn(.ended(.failed("Limit"))),
        .turn(.ended(.cutOff)), .turn(.ended(.unknown("merged"))),
        .notice(.init(text: "Hi", technicalDetail: "x")), .unknown(kind: "hologram"),
    ]

    private static let actors: [ConversationActor] = [
        .user, .agent, .subagent(id: "s", name: "Ann"), .subagent(id: "s", name: nil), .peer(name: "p"), .graftty, .unknown("robot"),
    ]

    @Test func everyRecordSurvivesEncodingAndDecoding() throws {
        let records = Self.bodies.enumerated().map { Self.record("\($0.offset)", $0.element) }
            + Self.actors.enumerated().map { Self.record("a\($0.offset)", .turn(.started), actor: $0.element) }
        #expect(try Self.roundTrip(records) == records)
    }

    @Test func outputTailKeepsTheLastFourKilobytesOfWholeCharacters() {
        let step = ConversationStep(tool: "Bash", outputBytes: 9000, outputTail: String(repeating: "é", count: 4000) + "end", state: .finished)
        #expect(step.outputTail.utf8.count <= 4096)
        #expect(step.outputTail.utf8.count > 4090)
        #expect(step.outputTail.hasSuffix("éend"))
        #expect(!step.outputTail.contains("\u{FFFD}"))
    }
}
