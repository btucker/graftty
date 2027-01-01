import Foundation
import GrafttyProtocol
import SwiftUI
import Testing
@testable import GrafttyCommandUI

struct MessageBoxButtonsTests {
    private static let now = Date(timeIntervalSinceReferenceDate: 1_000)
    private static let hint = ConversationSettings.Suggestion(text: "Ship it", turnID: "t")

    struct Case: Sendable {
        let draft: ConversationDraft
        let working: Bool
        var stopAge: TimeInterval?
        var suggestion: ConversationSettings.Suggestion?
        let expected: MessageBoxButtons
    }

    private static let cases: [Case] = {
        let empty = ConversationDraft(), blank = ConversationDraft(text: " \n"), text = ConversationDraft(text: "Hi"), image = ConversationDraft(images: [Data([1])])
        return [
            .init(draft: empty, working: false, expected: .send(enabled: false)),
            .init(draft: blank, working: false, expected: .send(enabled: false)),
            .init(draft: text, working: false, expected: .send(enabled: true)),
            .init(draft: image, working: false, expected: .send(enabled: true)),
            .init(draft: empty, working: false, suggestion: hint, expected: .take),
            .init(draft: blank, working: false, suggestion: hint, expected: .send(enabled: false)),
            .init(draft: text, working: false, suggestion: hint, expected: .send(enabled: true)),
            .init(draft: empty, working: true, expected: .stop),
            .init(draft: blank, working: true, expected: .stop),
            .init(draft: empty, working: true, suggestion: hint, expected: .stop),
            .init(draft: text, working: true, expected: .sendAndStop),
            .init(draft: image, working: true, expected: .sendAndStop),
            .init(draft: empty, working: true, stopAge: 0, expected: .stopping),
            .init(draft: text, working: true, stopAge: 4.9, expected: .stopping),
            .init(draft: empty, working: true, stopAge: 5, expected: .forceStop),
            .init(draft: text, working: true, stopAge: 60, expected: .forceStop),
            .init(draft: empty, working: false, stopAge: 60, expected: .send(enabled: false)),
            .init(draft: text, working: false, stopAge: 1, expected: .send(enabled: true)),
        ]
    }()

    @Test("""
    @spec CHAT-7.1: While the agent works, the application shall show Stop in the message box whether or not it holds a draft, show Send beside it once there is something to send, and offer Force stop when nothing has stopped for 5 seconds.
    """, arguments: cases)
    func theButtonFollowsTheDraftTheWorkAndTheStop(_ test: Case) {
        #expect(MessageBoxButtons.buttons(draft: test.draft, working: test.working, stopRequestedAt: test.stopAge.map { Self.now - $0 },
                                          now: Self.now, suggestion: test.suggestion) == test.expected)
    }

    struct Press: Sendable {
        let key: KeyEquivalent
        var modifiers: EventModifiers = []
        var isPhone = false
        var hasMenu = false
        var hasSuggestion = false
        let expected: MessageBoxKey?
    }

    @Test("""
    @spec CHAT-7.2: When the user presses Return in the message box, the application on the Mac shall send the message, or add a line with Shift, and the application on iPhone shall add a line, or send with Command.
    """, arguments: [
        Press(key: .return, expected: .send), Press(key: .return, modifiers: .shift, expected: nil), Press(key: .return, modifiers: .option, expected: nil),
        Press(key: .return, isPhone: true, expected: nil), Press(key: .return, modifiers: .shift, isPhone: true, expected: nil),
        Press(key: .return, hasMenu: true, expected: .pick), Press(key: .return, isPhone: true, hasMenu: true, expected: .pick),
        Press(key: .return, modifiers: .shift, hasMenu: true, expected: nil),
        Press(key: .downArrow, expected: nil), Press(key: .downArrow, hasMenu: true, expected: .next), Press(key: .upArrow, hasMenu: true, expected: .previous),
        Press(key: .tab, expected: nil), Press(key: .tab, hasSuggestion: true, expected: .take), Press(key: .tab, modifiers: .shift, hasSuggestion: true, expected: nil),
        Press(key: .rightArrow, expected: nil), Press(key: .rightArrow, hasSuggestion: true, expected: .take), Press(key: .rightArrow, modifiers: .shift, hasSuggestion: true, expected: nil),
        Press(key: .return, hasSuggestion: true, expected: .send),
        Press(key: .escape, expected: .leave), Press(key: .escape, hasMenu: true, expected: .closeMenu),
    ])
    func eachKeyDoesOneThing(_ press: Press) {
        #expect(MessageBoxKey(press.key, press.modifiers, isPhone: press.isPhone, hasMenu: press.hasMenu, hasSuggestion: press.hasSuggestion) == press.expected)
    }
}
