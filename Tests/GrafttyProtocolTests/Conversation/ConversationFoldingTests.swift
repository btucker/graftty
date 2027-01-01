import GrafttyProtocol
import Testing

struct ConversationFoldingTests {
    @Test("@spec CHAT-1.6: When the agent follows a text of at most 200 characters in one plain paragraph with another step, the application shall treat the text as a note that folds with the steps.",
          arguments: [("I'll run the tests now.", true), (String(repeating: "a", count: 200), true), (String(repeating: "a", count: 201), false),
                      (String(repeating: "é", count: 200), true), ("One line\nwrapped onto another.", true),
                      ("Shall I go on?", false), ("続けますか？", false),
                      ("See https://example.com/a", false), ("See [the docs](docs/a.md)", false), ("See www.example.com", false),
                      ("Run:\n```\nmake\n```", false), ("~~~\nmake\n~~~", false), ("Run:\n\n    make", false),
                      ("| a | b |\n|---|---|\n| 1 | 2 |", false), ("a | b\n--- | ---\n1 | 2", false),
                      ("- one\n- two", false), ("Found:\n* one", false), ("1. one", false), ("2) two", false),
                      ("First.\n\nSecond.", false), ("First.\n  \nSecond.", false), ("# Done", false), ("> quoted", false),
                      ("Ends with a blank line.\n\n", true)])
    func plainShortTextFolds(text: String, folds: Bool) {
        #expect(ConversationFolding.isNote(text, followedByStep: true, finalAnswer: nil) == folds)
    }

    @Test func textThatIsNotFollowedByAStepStays() {
        #expect(!ConversationFolding.isNote("Done.", followedByStep: false, finalAnswer: nil))
    }

    @Test(arguments: [ConversationMessage.Evidence.reported, .position, .unknown("vote")])
    func textKnownToBeTheAnswerStays(evidence: ConversationMessage.Evidence) {
        #expect(!ConversationFolding.isNote("Done.", followedByStep: true, finalAnswer: evidence))
    }
}
