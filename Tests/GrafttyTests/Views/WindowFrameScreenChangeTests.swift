import AppKit
import Testing
@testable import Graftty

@MainActor
struct WindowFrameScreenChangeTests {
    private let laptop = CGRect(x: 0, y: 0, width: 1440, height: 875)
    private let external = CGRect(x: 1440, y: 0, width: 2560, height: 1415)

    @Test("@spec LAYOUT-5.5: When the application restores or puts back a main window frame, it shall move and if necessary shrink the frame to lie inside the visible frame of the screen it overlaps most, and shall not apply a frame that no screen shows by at least 40 points in each dimension.")
    func restoredFrameFitsTheScreenItOverlapsMost() {
        let constrained = WindowFrameTracker.Coordinator.constrained
        // Saved on the large display, now mostly hanging off the laptop.
        #expect(constrained(CGRect(x: 1000, y: 100, width: 2000, height: 1200), [laptop])
            == CGRect(x: 0, y: 0, width: 1440, height: 875))
        // Partly off the left edge: moved in, size kept.
        #expect(constrained(CGRect(x: -200, y: 100, width: 800, height: 600), [laptop])
            == CGRect(x: 0, y: 100, width: 800, height: 600))
        // Fully visible: unchanged.
        let inside = CGRect(x: 100, y: 100, width: 800, height: 600)
        #expect(constrained(inside, [laptop, external]) == inside)
        // Straddling two displays: fitted to the one showing more of it.
        #expect(constrained(CGRect(x: 1340, y: 100, width: 800, height: 600), [laptop, external])
            == CGRect(x: 1440, y: 100, width: 800, height: 600))
        // On a display that is gone.
        #expect(constrained(CGRect(x: 5000, y: 100, width: 800, height: 600), [laptop]) == nil)
    }

    @Test("@spec LAYOUT-5.6: When the displays are reconfigured, the application shall not save the frames AppKit gives the main window meanwhile, and once the displays settle shall put back the user's last frame if a screen shows it, or otherwise fit the window's current frame to its screen.")
    func displayChangeKeepsAndRestoresUserFrame() async throws {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        var screens = [laptop, external]
        var reported: [CGRect] = []
        // A private center keeps other suites' display notifications out.
        let displayChanges = NotificationCenter()
        let tracker = WindowFrameTracker.Coordinator(
            initialFrame: nil, onFrameChange: { reported.append($0) }, debounceInterval: 0,
            screens: { screens }, settleInterval: 0.05, displayChanges: displayChanges
        )
        tracker.attach(to: window)
        defer { tracker.detach() }

        // The user parks the window on the external display.
        let chosen = CGRect(x: 1600, y: 200, width: 1800, height: 1000)
        window.setFrame(chosen, display: false)
        try await waitUntil { reported.last == chosen }
        #expect(reported.last == chosen)
        let reportsBeforeUnplug = reported.count

        // Unplugged: AppKit moves and shrinks the window onto the laptop.
        screens = [laptop]
        displayChanges.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let displaced = CGRect(x: 0, y: 0, width: 1440, height: 875)
        window.setFrame(displaced, display: false)
        try await Task.sleep(for: .milliseconds(150))
        #expect(reported.count == reportsBeforeUnplug)
        #expect(window.frame == displaced)

        // Plugged back in: the user's frame returns, and is not re-saved.
        screens = [laptop, external]
        displayChanges.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        try await waitUntil { window.frame == chosen }
        #expect(window.frame == chosen)
        #expect(reported.count == reportsBeforeUnplug)
    }

    /// Waits for main-actor work that a busy parallel test run can delay.
    private func waitUntil(timeout: Duration = .seconds(5), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
