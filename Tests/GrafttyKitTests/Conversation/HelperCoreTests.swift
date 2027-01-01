import Foundation
import GrafttyKit
import GrafttyProtocol
import Testing

/// A helper started by an old app keeps running under a newer one, so a change
/// to these strings strands the agents that are running at the update.
struct HelperCoreTests {
    private static let warning: Comment = "The helper core can't change, because running helpers outlive app updates. Use a separate message type."

    private func expectBytes<T: Codable & Equatable>(_ value: T, _ json: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        #expect(try String(decoding: encoder.encode(value), as: UTF8.self) == json, Self.warning)
        #expect(try JSONDecoder().decode(T.self, from: Data(json.utf8)) == value, Self.warning)
    }

    @Test func requestBytesNeverChange() throws {
        try expectBytes(HelperCoreRequest.state, #"{"state":{}}"#)
        try expectBytes(HelperCoreRequest.stop, #"{"stop":{}}"#)
        try expectBytes(HelperCoreRequest.move(.whenIdle), #"{"move":{"_0":"whenIdle"}}"#)
        try expectBytes(HelperCoreRequest.move(.stopNow), #"{"move":{"_0":"stopNow"}}"#)
        try expectBytes(HelperCoreRequest.answer(askID: "q", answerID: "n", decision: .acceptForSession),
                        #"{"answer":{"answerID":"n","askID":"q","decision":"acceptForSession"}}"#)
        try expectBytes(HelperCoreRequest.answer(askID: "q", answerID: "n", decision: .answers(["1": ["Merge"]])),
                        #"{"answer":{"answerID":"n","askID":"q","decision":{"1":["Merge"]}}}"#)
    }

    @Test("@spec CHAT-1.22: The application shall read and answer a running helper of any earlier version through a message format that never changes.")
    func stateBytesNeverChange() throws {
        let ask = ConversationRecord(id: "q", turnID: "t", actor: .agent, at: Date(timeIntervalSinceReferenceDate: 820_000_000), body: .ask(.init(
            kind: .approval, why: "To clean up", command: "rm a", folder: "/w", effects: ["Delete": .init(removes: ["a"], isReversible: false)])))
        try expectBytes(
            HelperCoreState(sessionID: "s", build: "1.2.3", claudeVersion: "2.1.358", isIdle: false, background: ["dev server"],
                            openAsks: [ask], placement: "chat"),
            #"{"background":["dev server"],"build":"1.2.3","claudeVersion":"2.1.358","core":1,"isIdle":false,"openAsks":[{"actor":"agent","at":820000000,"body":{"ask":{"answerableInChat":true,"command":"rm a","effects":{"Delete":{"isReversible":false,"keeps":[],"limits":[],"removes":["a"],"unchecked":[]}},"folder":"/w","kind":"approval","modes":[],"questions":[],"state":"open","why":"To clean up"}},"id":"q","turnID":"t"}],"placement":"chat","sessionID":"s"}"#)
    }
}
