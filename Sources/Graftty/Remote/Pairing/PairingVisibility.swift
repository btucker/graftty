import Combine
import Foundation

/// Whether this Mac may be asked to accept a new device right now.
///
/// @spec REMOTE-34.7
/// While the Settings window is on screen with the Devices pane selected, the screen is unlocked and the pane was used within the idle limit, the application shall accept pairing requests, and shall refuse them at every other time.
@MainActor
final class PairingVisibility: ObservableObject {
    /// True only while every condition holds. Anything unknown counts against it.
    @Published private(set) var isVisible = false
    /// The pane is open and in view, but nobody has touched it for the idle limit.
    @Published private(set) var isPausedForIdle = false

    private var observers: [(Bool) -> Void] = []

    /// Calls `observer` after each change to `isVisible`, never during the change.
    func observe(_ observer: @escaping (Bool) -> Void) { observers.append(observer) }

    private let idleLimit: Duration
    private let now: () -> ContinuousClock.Instant
    private var paneShown = false
    private var windowOnScreen = false
    private var windowWasClosed = false
    private var screenLocked = false
    private var requestShown = false
    private var lastInteraction: ContinuousClock.Instant

    init(idleLimit: Duration = .seconds(600), now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.idleLimit = idleLimit
        self.now = now
        lastInteraction = now()
    }

    func update(paneShown: Bool? = nil, windowOnScreen: Bool? = nil, screenLocked: Bool? = nil) {
        if let paneShown {
            // Opening the pane is itself an interaction.
            if paneShown, !self.paneShown { lastInteraction = now() }
            self.paneShown = paneShown
        }
        if let windowOnScreen {
            // Opening a closed window is an interaction too; a window that was only covered coming back is not.
            if windowOnScreen, windowWasClosed {
                windowWasClosed = false
                lastInteraction = now()
            }
            self.windowOnScreen = windowOnScreen
        }
        if let screenLocked { self.screenLocked = screenLocked }
        evaluate()
    }

    /// The person closed the window the pane is in. Settings keeps its panes
    /// mounted behind a closed window, so the pane itself never reports as
    /// closed; opening the window again restarts the idle limit instead.
    func windowClosed() {
        windowWasClosed = true
        update(windowOnScreen: false)
    }

    func noteInteraction() {
        lastInteraction = now()
        evaluate()
    }

    /// The Make Visible button.
    func resume() { noteInteraction() }

    /// A request on screen is being read, so it never idles out. A request
    /// ending does not count as use of the pane: only a person's own action
    /// restarts the idle limit, so a device cannot keep this Mac accepting.
    func setRequestShown(_ shown: Bool) {
        requestShown = shown
        evaluate()
    }

    /// Re-checks the idle limit; called on a timer.
    func tick() { evaluate() }

    private func evaluate() {
        let inView = paneShown && windowOnScreen && !screenLocked
        let idle = !requestShown && lastInteraction.duration(to: now()) >= idleLimit
        let visible = inView && !idle
        let paused = inView && idle
        if isPausedForIdle != paused { isPausedForIdle = paused }
        if isVisible != visible {
            isVisible = visible
            for observer in observers { observer(visible) }
        }
    }
}
