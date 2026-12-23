import AppKit
import Testing
@testable import Graftty

@MainActor
struct WindowFrameScreenChangeTests {
    @Test("@spec LAYOUT-5.5: When restoring a saved main window frame at launch, the application shall require at least 40 points of overlap in both dimensions on one screen, keep a frame fully covered by the screens' visible areas, and otherwise move and if necessary shrink it to fit the visible area with the most overlap.")
    func restoredFrameFitsTheScreenItOverlapsMost() {
        let constrained = WindowFrameTracker.Coordinator.constrained
        let laptop = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let external = CGRect(x: 1440, y: 0, width: 2560, height: 1415)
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

    @Test("@spec LAYOUT-5.6: When displays change after launch, the application shall leave the main window where AppKit places it and track its resulting windowed frame.")
    func appKitPlacementSurvivesDisplayChanges() async throws {
        let window = makeWindow()
        var reported: [CGRect] = []
        let tracker = WindowFrameTracker.Coordinator(
            initialFrame: nil, onFrameChange: { reported.append($0) }, debounceInterval: 0
        )
        tracker.attach(to: window)
        defer { tracker.detach() }

        // The same monitor moves to a new desktop origin when it becomes primary.
        let before = CGRect(x: 1600, y: 200, width: 1800, height: 1000)
        window.setFrame(before, display: false)
        try await waitUntil { reported.last == before }
        try #require(reported.last == before)

        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        let after = before.offsetBy(dx: -1440, dy: 0)
        window.setFrame(after, display: false)
        try await waitUntil { reported.last == after }
        #expect(window.frame == after)
        #expect(reported.last == after)
    }

    @Test("@spec LAYOUT-5.7: If a display change interrupts a main window move or live resize, then the application shall save the final windowed frame.",
          arguments: [NSWindow.willMoveNotification, NSWindow.willStartLiveResizeNotification])
    func displayChangeDuringGestureKeepsFinalFrame(start: Notification.Name) {
        let window = makeWindow()
        var reported: [CGRect] = []
        let tracker = WindowFrameTracker.Coordinator(
            initialFrame: nil, onFrameChange: { reported.append($0) }, debounceInterval: 1
        )
        tracker.attach(to: window)
        defer { tracker.detach() }

        let nc = NotificationCenter.default
        nc.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        nc.post(name: start, object: window)
        let intermediate = CGRect(x: 200, y: 100, width: 800, height: 600)
        window.setFrame(intermediate, display: false)
        nc.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        let final = start == NSWindow.willMoveNotification
            ? intermediate.offsetBy(dx: 200, dy: 0)
            : intermediate.insetBy(dx: 100, dy: 0)
        window.setFrame(final, display: false)
        window.close() // Flush the debounced report.
        #expect(reported == [final])
    }

    @Test("@spec LAYOUT-5.8: While the main window is in native full screen, the application shall leave placement to AppKit and preserve its saved windowed frame.")
    func fullScreenResizeDoesNotReplaceWindowedFrame() {
        let window = FullScreenWindow(contentRect: .zero, styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        var reported: [CGRect] = []
        let tracker = WindowFrameTracker.Coordinator(
            initialFrame: nil, onFrameChange: { reported.append($0) }, debounceInterval: 1
        )
        tracker.attach(to: window)
        defer { tracker.detach() }

        let windowed = CGRect(x: 100, y: 100, width: 800, height: 600)
        window.setFrame(windowed, display: false)
        window.isFullScreen = true
        window.setFrame(CGRect(x: 0, y: 0, width: 1440, height: 900), display: false)
        NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: window)
        window.close()
        #expect(reported == [windowed])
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

private final class FullScreenWindow: NSWindow {
    var isFullScreen = false

    override var styleMask: NSWindow.StyleMask {
        get { isFullScreen ? super.styleMask.union(.fullScreen) : super.styleMask }
        set { super.styleMask = newValue }
    }
}
