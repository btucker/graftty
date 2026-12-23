import AppKit
import Testing
@testable import Graftty

@MainActor
struct WindowFrameScreenChangeTests {
    private let laptopDisplay = WindowFrameTracker.Display(
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875)
    )
    private let externalDisplay = WindowFrameTracker.Display(
        frame: CGRect(x: 1440, y: 0, width: 2560, height: 1440),
        visibleFrame: CGRect(x: 1440, y: 0, width: 2560, height: 1415)
    )

    @Test("@spec LAYOUT-5.5: When fitting a main window to the available screens, the application shall require at least 40 points of overlap in both dimensions on one screen, keep a frame fully covered by the screens' visible areas, and otherwise move and if necessary shrink it to fit the visible area with the most overlap.")
    func restoredFrameFitsTheScreenItOverlapsMost() {
        let constrained = WindowFrameTracker.Coordinator.constrained
        let laptop = laptopDisplay.visibleFrame
        let external = externalDisplay.visibleFrame
        // Saved on the large display, now mostly hanging off the laptop.
        #expect(constrained(CGRect(x: 1000, y: 100, width: 2000, height: 1200), [laptop])
            == CGRect(x: 0, y: 0, width: 1440, height: 875))
        // Partly off the left edge: moved in, size kept.
        #expect(constrained(CGRect(x: -200, y: 100, width: 800, height: 600), [laptop])
            == CGRect(x: 0, y: 100, width: 800, height: 600))
        // Fully visible: unchanged.
        let inside = CGRect(x: 100, y: 100, width: 800, height: 600)
        #expect(constrained(inside, [laptop, external]) == inside)
        // Straddling two displays that together show all of it: unchanged.
        let straddling = CGRect(x: 1340, y: 100, width: 800, height: 600)
        #expect(constrained(straddling, [laptop, external]) == straddling)
        // Even a small gap matters. Mirrored screens cannot make up for it.
        let separated = external.offsetBy(dx: 1, dy: 0)
        #expect(constrained(straddling, [laptop, laptop, separated])
            == CGRect(x: 1441, y: 100, width: 800, height: 600))
        // Straddling, but hanging below both: fitted to the one showing more.
        #expect(constrained(CGRect(x: 1340, y: -100, width: 800, height: 600), [laptop, external])
            == CGRect(x: 1440, y: 0, width: 800, height: 600))
        // On a display that is gone.
        #expect(constrained(CGRect(x: 5000, y: 100, width: 800, height: 600), [laptop]) == nil)
    }

    @Test("@spec LAYOUT-5.6: When displays change, the application shall discard temporary main window frames from AppKit and restore the user's last frame once the displays settle. If all displays it occupied return to their original positions and sizes, the application shall restore it exactly. Otherwise, the application shall fit the chosen frame where visible or fall back to fitting the current frame.",
          arguments: [1000, 1600] as [CGFloat])
    func displayChangeKeepsAndRestoresUserFrame(x: CGFloat) async throws {
        let window = makeWindow()
        var displays = [laptopDisplay, externalDisplay]
        var reported: [CGRect] = []
        // A private center keeps other suites' display notifications out.
        let displayChanges = NotificationCenter()
        let tracker = WindowFrameTracker.Coordinator(
            initialFrame: nil, onFrameChange: { reported.append($0) }, debounceInterval: 0,
            displays: { displays }, settleInterval: 0.05, displayChanges: displayChanges
        )
        tracker.attach(to: window)
        defer { tracker.detach() }

        // The user parks the window across both displays or entirely on the external one.
        let chosen = CGRect(x: x, y: 200, width: 1800, height: 1000)
        window.setFrame(chosen, display: false)
        try await waitUntil { reported.last == chosen }
        #expect(reported.last == chosen)
        let reportsBeforeUnplug = reported.count

        // Unplugged: AppKit moves and shrinks the window onto the laptop.
        displays = [laptopDisplay]
        displayChanges.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        window.setFrame(laptopDisplay.frame, display: false)
        try await waitUntil { window.frame == laptopDisplay.visibleFrame }
        #expect(reported.count == reportsBeforeUnplug)
        #expect(window.frame == laptopDisplay.visibleFrame)

        // Plugged back in: the user's frame returns, and is not re-saved.
        displays = [laptopDisplay, externalDisplay]
        displayChanges.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        try await waitUntil { window.frame == chosen }
        #expect(window.frame == chosen)
        #expect(reported.count == reportsBeforeUnplug)
    }

    /// Frames the fitting rule would change: a full-display window, and one
    /// parked partly past the edge of its display.
    @Test(arguments: [CGRect(x: 0, y: 0, width: 1440, height: 900), CGRect(x: -200, y: 100, width: 900, height: 600)])
    func settingsChangeLeavesTheUsersPlacementAlone(chosen: CGRect) async throws {
        let window = makeWindow()
        let displayChanges = NotificationCenter()
        var reported: CGRect?
        var displays = [laptopDisplay]
        let tracker = WindowFrameTracker.Coordinator(
            initialFrame: nil, onFrameChange: { reported = $0 }, debounceInterval: 0,
            displays: { displays }, settleInterval: 0.05, displayChanges: displayChanges
        )
        tracker.attach(to: window)
        defer { tracker.detach() }
        window.setFrame(chosen, display: false)
        try await waitUntil { reported == chosen }
        try #require(reported == chosen)

        // Only the Dock grew. Undo AppKit's adjustment even if the user's
        // chosen frame extends beyond the new visible area.
        displays = [.init(frame: laptopDisplay.frame, visibleFrame: CGRect(x: 0, y: 80, width: 1440, height: 795))]
        displayChanges.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        window.setFrame(displays[0].visibleFrame, display: false)
        try await waitUntil { window.frame == chosen }

        #expect(window.frame == chosen)
        #expect(reported == chosen)
    }

    @Test("@spec LAYOUT-5.7: If the user starts moving or resizing the main window before the displays settle, then the application shall keep and save the frame the user chooses.",
          arguments: [NSWindow.willMoveNotification, NSWindow.willStartLiveResizeNotification])
    func userDragDuringSettlingWins(dragStart: Notification.Name) async throws {
        let window = makeWindow()
        var reported: [CGRect] = []
        let displayChanges = NotificationCenter()
        let tracker = WindowFrameTracker.Coordinator(
            initialFrame: CGRect(x: 100, y: 100, width: 800, height: 600),
            onFrameChange: { reported.append($0) }, debounceInterval: 0,
            displays: { [laptopDisplay] }, settleInterval: 0.1, displayChanges: displayChanges
        )
        tracker.attach(to: window)
        defer { tracker.detach() }

        displayChanges.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.post(name: dragStart, object: window)
        let chosen = CGRect(x: 300, y: 150, width: 700, height: 500)
        window.setFrame(chosen, display: false)
        try await waitUntil { reported.last == chosen }

        #expect(window.frame == chosen)
        #expect(reported.last == chosen)
    }

    @Test func secondDisplayChangePreservesPendingDrag() async throws {
        let window = makeWindow()
        let displayChanges = NotificationCenter()
        var reported: [CGRect] = []
        var displays = [laptopDisplay, externalDisplay]
        let tracker = WindowFrameTracker.Coordinator(
            initialFrame: CGRect(x: 100, y: 100, width: 800, height: 600),
            onFrameChange: { reported.append($0) }, debounceInterval: 1,
            displays: { displays }, settleInterval: 0, displayChanges: displayChanges
        )
        tracker.attach(to: window)
        defer { tracker.detach() }

        displayChanges.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.post(name: NSWindow.willMoveNotification, object: window)
        let chosen = CGRect(x: 1340, y: 150, width: 800, height: 600)
        window.setFrame(chosen, display: false)
        displays = [laptopDisplay]
        displayChanges.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        window.setFrame(laptopDisplay.visibleFrame, display: false)
        let fitted = CGRect(x: 640, y: 150, width: 800, height: 600)
        try await waitUntil { window.frame == fitted }
        #expect(window.frame == fitted)
        #expect(reported == [chosen])
    }

    @Test func restoringAnAdjustedFrameDoesNotSaveIt() async throws {
        let window = AdjustingWindow(contentRect: .zero, styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        let displayChanges = NotificationCenter()
        let saved = CGRect(x: 100, y: 100, width: 800, height: 600)
        var reported: [CGRect] = []
        let tracker = WindowFrameTracker.Coordinator(
            initialFrame: saved, onFrameChange: { reported.append($0) }, debounceInterval: 1,
            displays: { [laptopDisplay] }, settleInterval: 0, displayChanges: displayChanges
        )
        window.isReleasedWhenClosed = false
        tracker.attach(to: window)
        defer { tracker.detach() }
        displayChanges.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        window.setFrame(laptopDisplay.visibleFrame, display: false)
        window.adjustFrame = true
        let adjusted = saved.offsetBy(dx: 1, dy: 0)
        try await waitUntil { window.frame == adjusted }
        #expect(window.frame == adjusted)
        NotificationCenter.default.post(name: NSWindow.didMoveNotification, object: window)
        window.close() // Flush any pending frame.
        #expect(reported.isEmpty)
    }

    @Test("@spec LAYOUT-5.8: While the main window is in native full screen, the application shall not change its frame when the displays are reconfigured.")
    func fullScreenWindowIsLeftToAppKit() async throws {
        let window = FullScreenWindow(contentRect: .zero, styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let displayChanges = NotificationCenter()
        let tracker = WindowFrameTracker.Coordinator(
            initialFrame: CGRect(x: 100, y: 100, width: 800, height: 600),
            onFrameChange: { _ in }, debounceInterval: 0,
            displays: { [laptopDisplay] }, settleInterval: 0.05, displayChanges: displayChanges
        )
        tracker.attach(to: window)
        defer { tracker.detach() }

        displayChanges.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        window.setFrame(laptopDisplay.frame, display: false)
        window.isFullScreen = true
        try await Task.sleep(for: .milliseconds(200))

        #expect(window.frame == laptopDisplay.frame)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    /// Waits for main-actor work that a busy parallel test run can delay.
    private func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private final class AdjustingWindow: NSWindow {
    var adjustFrame = false

    override func setFrame(_ frame: NSRect, display: Bool) {
        super.setFrame(adjustFrame ? frame.offsetBy(dx: 1, dy: 0) : frame, display: display)
    }
}

private final class FullScreenWindow: NSWindow {
    var isFullScreen = false

    override var styleMask: NSWindow.StyleMask {
        get { isFullScreen ? super.styleMask.union(.fullScreen) : super.styleMask }
        set { super.styleMask = newValue }
    }
}
