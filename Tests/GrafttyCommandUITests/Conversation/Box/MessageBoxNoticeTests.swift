import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyCommandUI

struct MessageBoxNoticeTests {
    private func notice(_ state: ConversationRequestState? = nil, _ failure: MessageBoxFailure? = nil, connection: ConversationModel.Connection = .live,
                        buttons: MessageBoxButtons = .send(enabled: false), refusal: String? = nil, terminal: Bool = true, restart: Bool = true) -> MessageBoxNotice? {
        .init(connection: connection, buttons: buttons, isForcing: false, refusal: refusal,
              newest: state.map { .init(id: "q", state: $0, origin: .user, rows: []) }, failure: failure, agentName: "Claude", canOpenTerminal: terminal, canRestart: restart)
    }

    @Test("""
    @spec CHAT-7.5: When the newest request failed or was stopped, the application shall give the next step for that cause in one line above the message box, with the reset time of a usage limit.
    """, arguments: [
        (.usageLimit(resetsAt: nil), "Usage limit reached", "Send your message again after it resets. Nothing is lost.", nil),
        (.signedOut, "Claude is signed out", "Sign in in the terminal, then send your message again.", .openTerminal),
        (.notResponding, "Claude isn’t responding", "The conversation and your files are kept.", .restart),
        (.unknown("The disk is full"), "Claude couldn’t finish", "The disk is full. Send a message to try again.", nil),
        (.unknown(" "), "Claude couldn’t finish", "Send a message to try again.", nil),
    ] as [(MessageBoxFailure, String, String, MessageBoxNotice.Action?)])
    func aFailureSaysWhatToDoNext(failure: MessageBoxFailure, title: String, text: String, action: MessageBoxNotice.Action?) {
        let notice = notice(.failed("words"), failure)
        #expect(notice?.title == title)
        #expect(notice?.text == text)
        #expect(notice?.action == action)
    }

    @Test func aFailureWithoutAKnownCauseKeepsItsWords() {
        #expect(notice(.failed("You hit your usage limit"))?.text == "You hit your usage limit. Send a message to try again.")
    }

    @Test func aResetOnAnotherDayNamesTheDay() {
        let today = Date(), later = today.addingTimeInterval(4 * 86_400)
        let time = today.formatted(date: .omitted, time: .shortened)
        #expect(notice(.failed(""), .usageLimit(resetsAt: today))?.text == "It resets at \(time). Nothing is lost.")
        #expect(MessageBoxNotice.moment(later).hasPrefix("on \(later.formatted(.dateTime.month().day())) at "))
    }

    @Test func aStoppedRequestSaysHowToGoOnAndOthersSayNothing() {
        #expect(notice(.stopped)?.text == "Send a message to start it again.")
        #expect(notice(.stopped, .notResponding)?.action == .restart)
        for state in [ConversationRequestState.done, .working, .waitingToStart, .needsYou, .replied(running: ["server"]), .unknown("x")] { #expect(notice(state) == nil) }
        #expect(notice() == nil)
    }

    @Test func aStepThatTheAppDoesNotOfferIsLeftOut() {
        #expect(notice(.failed(""), .signedOut, terminal: false)?.action == nil)
        #expect(notice(.failed(""), .notResponding, restart: false)?.action == nil)
    }

    @Test("""
    @spec CHAT-7.6: While the connection is lost, the application shall say so above the message box, keep the draft, and offer to try again, except that on iPhone it shall leave this out while the user types.
    """)
    func aLostConnectionComesFirst() {
        let lost = notice(.failed(""), .signedOut, connection: .lost)
        #expect(lost?.title == "Connection lost" && lost?.action == .connect && lost?.isBad == true && lost?.staysWhileTyping == false)
        #expect(lost?.text == "You’re reading what was saved. Messages wait here until it’s back.")
        #expect(notice(connection: .unavailable("The host is asleep."))?.text == "The host is asleep.")
        #expect(notice(connection: .connecting) == nil)
    }

    @Test func theUrgentLineWins() {
        #expect(notice(.stopped, buttons: .forceStop, refusal: "No.")?.action == .forceStop)
        #expect(notice(.stopped, refusal: "No.")?.text == "No.")
    }
}
