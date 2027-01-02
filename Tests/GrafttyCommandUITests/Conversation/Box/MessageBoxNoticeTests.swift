import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyCommandUI

struct MessageBoxNoticeTests {
    private static let now = Date()

    private func notice(_ state: ConversationRequestState? = nil, _ cause: ConversationFailureCause? = nil, connection: ConversationModel.Connection = .live,
                        buttons: MessageBoxButtons = .send(enabled: false), refusal: String? = nil,
                        settings: ConversationSettings = .init(), terminal: Bool = true, restart: Bool = true) -> MessageBoxNotice? {
        .init(connection: connection, buttons: buttons, isForcing: false, refusal: refusal, planRefusal: nil,
              newest: state.map { .init(id: "q", state: $0, failureCause: cause, origin: .user, rows: []) }, isWorking: false, settings: settings, now: Self.now, agentName: "Claude", canOpenTerminal: terminal, canRestart: restart)
    }

    @Test("""
    @spec CHAT-7.5: When the newest request failed or was stopped, the application shall give the next step for that cause in one line above the message box, with the reset time of a usage limit.
    """, arguments: [
        (.usageLimit(resetsAt: nil), "Usage limit reached", "words. Nothing is lost.", nil),
        (.signedOut, "Claude is signed out", "Sign in in the terminal, then send your message again.", .openTerminal),
        (.notResponding, "Claude isn’t responding", "The conversation and your files are kept.", .restart),
    ] as [(ConversationFailureCause, String, String, MessageBoxNotice.Action?)])
    func aFailureSaysWhatToDoNext(cause: ConversationFailureCause, title: String, text: String, action: MessageBoxNotice.Action?) {
        let notice = notice(.failed("words"), cause)
        #expect(notice?.title == title)
        #expect(notice?.text == text)
        #expect(notice?.action == action)
    }

    @Test func aFailureWithoutAKnownCauseKeepsItsWords() {
        #expect(notice(.failed("You hit your usage limit"))?.text == "You hit your usage limit. Send a message to try again.")
        #expect(notice(.failed("The disk is full"), .unknown("diskFull"))?.text == "The disk is full. Send a message to try again.")
        #expect(notice(.failed(" "))?.text == "Send a message to try again.")
        #expect(notice(.stopped, .unknown("diskFull"))?.title == "Claude is stopped")
    }

    @Test func aLimitThatWaitingMayNotEndKeepsTheWordsOfTheAgent() {
        #expect(notice(.failed("Add credits to go on."), .usageLimit(resetsAt: nil))?.text == "Add credits to go on. Nothing is lost.")
        #expect(notice(.failed(" "), .usageLimit(resetsAt: nil))?.text == "Send your message again after it resets. Nothing is lost.")
    }

    @Test func continuingIsOfferedOnlyBeforeAKnownReset() {
        let later = Self.now.addingTimeInterval(3_600), able = ConversationSettings(capabilities: [ConversationSettings.continueAfterLimit])
        #expect(notice(.failed(""), .usageLimit(resetsAt: later), settings: able)?.action == .continueAfterLimit(resetsAt: later))
        #expect(notice(.stopped, .usageLimit(resetsAt: later), settings: able)?.action == .continueAfterLimit(resetsAt: later))
        #expect(notice(.failed(""), .usageLimit(resetsAt: later))?.action == nil)
        #expect(notice(.failed(""), .usageLimit(resetsAt: nil), settings: able)?.action == nil)
        let over = notice(.failed(""), .usageLimit(resetsAt: Self.now), settings: able)
        #expect(over?.title == "The usage limit has reset" && over?.text == "Send a message to go on." && over?.action == nil)
    }

    @Test func aResetOnAnotherDayNamesTheDay() {
        let today = Date(), later = today.addingTimeInterval(4 * 86_400)
        let time = today.formatted(date: .omitted, time: .shortened)
        #expect(ConversationTime.phrase(today) == "at \(time)")
        #expect(notice(.failed(""), .usageLimit(resetsAt: later))?.text == "It resets \(ConversationTime.phrase(later)). Nothing is lost.")
        #expect(ConversationTime.phrase(later).hasPrefix("on \(later.formatted(.dateTime.month().day())) at "))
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
