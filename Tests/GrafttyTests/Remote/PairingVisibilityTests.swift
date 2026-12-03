import Foundation
import Testing
@testable import Graftty

@Suite("@spec REMOTE-34.7: While the Settings window is on screen with the Devices pane selected, the screen is unlocked and the pane was used within the idle limit, the application shall accept pairing requests, and shall refuse them at every other time.")
@MainActor
struct PairingVisibilityTests {
    private final class Clock { var now = ContinuousClock.now }

    private static func make(idle: Duration = .seconds(600)) -> (PairingVisibility, Clock) {
        let clock = Clock()
        return (PairingVisibility(idleLimit: idle, now: { clock.now }), clock)
    }

    @Test func hiddenUntilEveryConditionHolds() {
        let (visibility, _) = Self.make()
        #expect(!visibility.isVisible)
        visibility.update(paneShown: true)
        #expect(!visibility.isVisible)
        visibility.update(windowOnScreen: true)
        #expect(visibility.isVisible)
    }

    @Test(arguments: [0, 1, 2])
    func losingAnyConditionHides(_ which: Int) {
        let (visibility, _) = Self.make()
        visibility.update(paneShown: true, windowOnScreen: true, screenLocked: false)
        #expect(visibility.isVisible)
        switch which {
        case 0: visibility.update(paneShown: false)
        case 1: visibility.update(windowOnScreen: false)
        default: visibility.update(screenLocked: true)
        }
        #expect(!visibility.isVisible)
        #expect(!visibility.isPausedForIdle)
    }

    @Test func idlePausesAndResumeRestores() {
        let (visibility, clock) = Self.make(idle: .seconds(600))
        visibility.update(paneShown: true, windowOnScreen: true)
        clock.now += .seconds(599)
        visibility.tick()
        #expect(visibility.isVisible)
        clock.now += .seconds(1)
        visibility.tick()
        #expect(!visibility.isVisible)
        #expect(visibility.isPausedForIdle)
        visibility.resume()
        #expect(visibility.isVisible)
        #expect(!visibility.isPausedForIdle)
    }

    @Test func interactionAndReopeningRestartTheIdleLimit() {
        let (visibility, clock) = Self.make(idle: .seconds(600))
        visibility.update(paneShown: true, windowOnScreen: true)
        clock.now += .seconds(500)
        visibility.noteInteraction()
        clock.now += .seconds(500)
        visibility.tick()
        #expect(visibility.isVisible)
        visibility.update(paneShown: false)
        clock.now += .seconds(5000)
        visibility.update(paneShown: true)
        #expect(visibility.isVisible)
    }

    @Test func reopeningAClosedWindowRestartsTheIdleLimit() {
        let (visibility, clock) = Self.make(idle: .seconds(600))
        visibility.update(paneShown: true, windowOnScreen: true)
        // Settings keeps its panes mounted while its window is closed, so the pane never reports as closed.
        visibility.windowClosed()
        #expect(!visibility.isVisible)
        clock.now += .seconds(5000)
        visibility.update(windowOnScreen: true)
        #expect(visibility.isVisible)
        #expect(!visibility.isPausedForIdle)
    }

    @Test func aCoveredWindowComingBackDoesNotRestartTheIdleLimit() {
        let (visibility, clock) = Self.make(idle: .seconds(600))
        visibility.update(paneShown: true, windowOnScreen: true)
        visibility.update(windowOnScreen: false)
        clock.now += .seconds(5000)
        // Nobody opened anything: the window was only uncovered.
        visibility.update(windowOnScreen: true)
        #expect(!visibility.isVisible)
        #expect(visibility.isPausedForIdle)
    }

    @Test func aSelectionChangeReachesTheModelAfterTheViewUpdate() async {
        var clockReads = 0
        let visibility = PairingVisibility(now: { clockReads += 1; return .now })
        let view = PairingVisibilityObserver.ObserverView(visibility: visibility)
        let before = clockReads
        // SwiftUI sets this from updateNSView; the model publishes, so it must not hear of it yet.
        view.isSelected = true
        #expect(clockReads == before)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        #expect(clockReads > before)
    }

    @Test func aShownRequestNeverIdlesOut() {
        let (visibility, clock) = Self.make(idle: .seconds(600))
        visibility.update(paneShown: true, windowOnScreen: true)
        visibility.setRequestShown(true)
        clock.now += .seconds(5000)
        visibility.tick()
        #expect(visibility.isVisible)
        // A request going away is not use of the pane, so a device cannot keep it open.
        visibility.setRequestShown(false)
        #expect(!visibility.isVisible)
        #expect(visibility.isPausedForIdle)
    }

    @Test func tellsItsObserverAfterEachChange() {
        let (visibility, _) = Self.make()
        var seen: [Bool] = []
        visibility.observe { seen.append($0); #expect(visibility.isVisible == $0) }
        // A second observer is told too, after the first.
        var also: [Bool] = []
        visibility.observe { also.append($0) }
        defer { #expect(also == seen) }
        visibility.update(paneShown: true, windowOnScreen: true)
        visibility.update(screenLocked: true)
        #expect(seen == [true, false])
    }
}
