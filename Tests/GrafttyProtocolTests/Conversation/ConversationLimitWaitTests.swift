import Foundation
import GrafttyProtocol
import Testing

struct ConversationLimitWaitTests {
    private let clock = TestClock()
    private var reset: Date { clock.start + 3600 }

    private func limited(continues: Bool = false) -> ConversationLimitWait {
        var wait = ConversationLimitWait(now: { [clock] in clock.now })
        wait.limitReached(resetsAt: reset)
        if continues { #expect(wait.plan(true) == .accepted) }
        return wait
    }

    @Test("@spec CHAT-3.29: When a usage limit resets and the user planned to continue, the application shall send the agent one message to go on, and only once.")
    func aPlannedContinuationGoesOutOnce() {
        var wait = limited(continues: true)
        #expect(wait.continuesAt == reset)
        #expect(wait.wakesAt == reset)
        clock.now = reset - 1
        #expect(wait.release() == nil)
        clock.now = reset
        #expect(wait.release() == .continuation)
        #expect(wait.release() == nil)
        #expect(wait.continuesAt == nil)
        #expect(wait.wakesAt == nil)
    }

    @Test func nothingGoesOutThatNobodyPlanned() {
        var wait = limited()
        #expect(wait.continuesAt == nil)
        #expect(wait.wakesAt == nil)
        clock.now = reset
        #expect(wait.release() == nil)
    }

    @Test func aContinuationCanBeCancelled() {
        var wait = limited(continues: true)
        #expect(wait.plan(false) == .accepted)
        #expect(wait.continuesAt == nil)
        clock.now = reset
        #expect(wait.release() == nil)
        #expect(wait.plan(false) == .accepted)
    }

    @Test("@spec CHAT-3.30: If it is not known when a usage limit resets, then the application shall refuse to plan a continuation and shall not hold a message for it.")
    func anUnknownResetTimeHoldsNothing() {
        let running = ConversationLimitWait(now: { [clock] in clock.now })
        var unknown = running, past = running
        unknown.limitReached(resetsAt: nil)
        past.limitReached(resetsAt: clock.now)
        for var wait in [running, unknown, past] {
            guard case .refused = wait.plan(true) else { Issue.record("a continuation without a time"); continue }
            #expect(wait.hold("m") == nil)
            #expect(wait.wakesAt == nil)
        }
    }

    @Test("@spec CHAT-3.31: While a usage limit with a known reset time lasts, the application shall hold what the user sends until the reset, and shall then send it once, in place of a planned continuation.")
    func aHeldMessageReplacesTheContinuation() {
        var wait = limited(continues: true)
        #expect(wait.hold("m") == reset)
        #expect(wait.hold("n") == reset)
        #expect(wait.hold("m") == reset)
        #expect(wait.continuesAt == nil)
        #expect(wait.wakesAt == reset)
        clock.now = reset
        #expect(wait.release() == .messages(["m", "n"]))
        #expect(wait.release() == nil)
        #expect(wait.hold("o") == nil)
    }

    @Test func aMessageTakenBackKeepsTheContinuation() {
        var wait = limited(continues: true)
        _ = wait.hold("m")
        wait.takeBack("m")
        #expect(wait.continuesAt == reset)
        clock.now = reset
        #expect(wait.release() == .continuation)
        clock.now = clock.start
        var alone = limited()
        _ = alone.hold("m")
        alone.takeBack("m")
        #expect(alone.wakesAt == nil)
    }

    @Test func aMessageSentAtOnceReplacesTheContinuationAndLeavesTheOthers() {
        var wait = limited(continues: true)
        _ = wait.hold("m")
        _ = wait.hold("n")
        wait.sendNow("m")
        #expect(wait.wakesAt == reset)
        wait.takeBack("n")
        #expect(wait.continuesAt == nil)
        clock.now = reset
        #expect(wait.release() == nil)
    }

    @Test func aMessageSentAtTheResetReplacesTheContinuation() {
        var wait = limited(continues: true)
        clock.now = reset
        #expect(wait.hold("m") == nil)
        #expect(wait.release() == nil)
    }

    @Test func aMessageSentAtTheResetStaysBehindThoseThatWait() {
        var wait = limited()
        _ = wait.hold("m")
        clock.now = reset
        #expect(wait.hold("n") == reset)
        #expect(wait.release() == .messages(["m", "n"]))
    }

    @Test func theWaitEndsWhenTheLimitEndsEarly() {
        var wait = limited(continues: true)
        #expect(wait.limitEnded() == .continuation)
        #expect(wait.limitEnded() == nil)
        clock.now = reset
        #expect(wait.release() == nil)
    }

    @Test func aLaterResetTimeMovesTheWait() {
        var wait = limited(continues: true)
        wait.limitReached(resetsAt: nil)
        #expect(wait.continuesAt == reset)
        wait.limitReached(resetsAt: reset + 60)
        #expect(wait.continuesAt == reset + 60)
        clock.now = reset
        #expect(wait.release() == nil)
    }

    @Test func nothingGoesOutAfterTheAgentEnded() {
        for isHeld in [false, true] {
            var wait = limited(continues: true)
            if isHeld { _ = wait.hold("m") }
            wait.end()
            wait.limitReached(resetsAt: reset)
            #expect(wait.wakesAt == nil)
            #expect(wait.plan(true) != .accepted)
            #expect(wait.limitEnded() == nil)
        }
    }
}

/// Time that passes when the test says so.
final class TestClock: @unchecked Sendable {
    let start = Date(timeIntervalSinceReferenceDate: 820_000_000)
    private let lock = NSLock()
    private var time = Date(timeIntervalSinceReferenceDate: 820_000_000)
    private var sleepers: [UUID: (until: Date, continuation: CheckedContinuation<Void, Never>)] = [:]

    var now: Date {
        get { lock.withLock { time } }
        set {
            let due = lock.withLock {
                time = newValue
                let due = sleepers.filter { $0.value.until <= newValue }
                due.keys.forEach { sleepers[$0] = nil }
                return due.values.map(\.continuation)
            }
            due.forEach { $0.resume() }
        }
    }

    @Sendable func sleep(until date: Date) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let isOver = lock.withLock {
                    if Task.isCancelled || time >= date { return true }
                    sleepers[id] = (date, continuation)
                    return false
                }
                if isOver { continuation.resume() }
            }
        } onCancel: {
            lock.withLock { sleepers.removeValue(forKey: id) }?.continuation.resume()
        }
    }
}
