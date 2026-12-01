#if canImport(AppKit)
import AppKit
import QuartzCore
import SwiftUI
import Testing
@testable import GrafttyCommandUI

@MainActor
private final class CountingHostingView<Content: View>: NSHostingView<Content> {
    var layoutPasses = 0
    override func layout() {
        layoutPasses += 1
        super.layout()
    }
}

@MainActor
struct AgentStatusPulseTests {
    /// Hosts `view` on screen and counts the hosting view's layout passes
    /// over `duration`, after the first layout has settled.
    private func layoutPasses(_ view: some View, over duration: Duration) async throws -> (passes: Int, animated: Bool) {
        let host = CountingHostingView(rootView: AnyView(view.frame(width: 120, height: 40)))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 120, height: 40),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(300))
        host.layoutPasses = 0
        try await Task.sleep(for: duration)
        func animated(_ view: NSView) -> Bool {
            view.layer?.animation(forKey: "agentStatusPulse") is CABasicAnimation || view.subviews.contains(where: animated)
        }
        return (host.layoutPasses, animated(host))
    }

    @Test("@spec PERF-1.29: While a working agent's status pulses, the application shall animate the pulse without a SwiftUI update or layout pass per frame, so the main thread stays free for keyboard input.")
    func pulseDoesNotLayOutEveryFrame() async throws {
        let pulse = HStack {
            AgentStatusPulse(reduceMotion: false) { Circle().fill(Color.blue).frame(width: 7, height: 7) }
            Text("agent")
        }
        let (passes, animated) = try await layoutPasses(pulse, over: .milliseconds(600))
        // A frame-driven TimelineView pulse laid out over 26,000 times here.
        #expect(passes <= 2, "layout passes: \(passes)")
        #expect(animated, "the pulse still fades, on a Core Animation layer")
    }
}
#endif
