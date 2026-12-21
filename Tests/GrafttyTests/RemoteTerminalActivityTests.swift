import Foundation
import Testing
@testable import Graftty

@Suite("@spec PERF-1.99: While remote terminal input is arriving, the Mac host shall hold one latency-critical user-initiated activity that allows idle system sleep and release it after five seconds without input.")
struct RemoteTerminalActivityTests {
    @Test func teardownEndsActivityWithoutWaitingForTheTimer() {
        var ended = 0
        var check: (() -> Void)?
        var activity: RemoteTerminalActivity? = RemoteTerminalActivity(
            begin: { _ in NSObject() },
            end: { _ in ended += 1 },
            schedule: { _, action in check = action }
        )
        activity?.recordInput()
        activity = nil
        #expect(ended == 1)
        check?()
        #expect(ended == 1)
    }

    @Test func renewedInputExtendsOneActivity() {
        var now = ContinuousClock.now
        var options: [ProcessInfo.ActivityOptions] = []
        var ended = 0
        var deadlines: [Duration] = []
        var check: (() -> Void)?
        let activity = RemoteTerminalActivity(
            now: { now },
            begin: { options.append($0); return NSObject() },
            end: { _ in ended += 1 },
            schedule: { delay, action in deadlines.append(delay); check = action }
        )

        activity.recordInput()
        now += .seconds(4)
        activity.recordInput()
        #expect(options == [[.userInitiatedAllowingIdleSystemSleep, .latencyCritical]])
        #expect(options.first?.contains(.idleSystemSleepDisabled) == false)
        #expect(options.first?.contains(.idleDisplaySleepDisabled) == false)
        #expect(deadlines == [.seconds(5)])
        now += .seconds(1)
        check?()
        #expect(ended == 0)
        #expect(deadlines == [.seconds(5), .seconds(4)])
        now += .seconds(4)
        check?()
        #expect(ended == 1)
        activity.recordInput()
        #expect(options.count == 2)
    }
}
