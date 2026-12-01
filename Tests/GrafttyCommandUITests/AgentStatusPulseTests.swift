#if canImport(AppKit)
import AppKit
import QuartzCore
import SwiftUI
import Testing
import GrafttyProtocol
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
        #expect(passes < 10, "layout passes: \(passes)")
        #expect(animated, "the pulse still fades, on a Core Animation layer")
    }

    @Test("A pulse asks Core Animation for no more than 30 frames a second, as the clock-driven pulse it replaced did")
    func pulseCapsItsFrameRate() {
        let range = AgentStatusPulse<EmptyView>.makeAnimation().preferredFrameRateRange
        #expect(range.maximum > 0 && range.maximum <= 30, "frame rate range: \(range)")
    }

    /// Hosts `view` on screen and returns its pulse animation's begin time.
    private func pulseBeginTime(_ view: some View) async throws -> (CFTimeInterval, NSWindow) {
        let host = NSHostingView(rootView: view.padding(4))
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: host.fittingSize),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        func pulse(_ view: NSView) -> CAAnimation? {
            view.layer?.animation(forKey: "agentStatusPulse") ?? view.subviews.lazy.compactMap(pulse).first
        }
        // Core Animation fills in the begin time when its transaction commits.
        var animation = pulse(host)
        for _ in 0..<40 where animation == nil || animation?.beginTime == 0 {
            try await Task.sleep(for: .milliseconds(50))
            animation = pulse(host)
        }
        let begun = try #require(animation)
        return (begun.beginTime, window)
    }

    @Test("Working dots that appear at different times pulse in step, as the clock-driven pulse they replaced did")
    func pulsesShareOnePhase() async throws {
        let dot = Circle().fill(Color.blue).frame(width: 7, height: 7)
        let (first, firstWindow) = try await pulseBeginTime(AgentStatusPulse(reduceMotion: false) { dot })
        defer { firstWindow.close() }
        try await Task.sleep(for: .milliseconds(400))
        let (second, secondWindow) = try await pulseBeginTime(AgentStatusPulse(reduceMotion: false) { dot })
        defer { secondWindow.close() }
        let offset = abs(second - first).truncatingRemainder(dividingBy: 1.6)
        #expect(min(offset, 1.6 - offset) < 0.02, "phase offset: \(offset) s")
    }

    /// Renders `view` on screen and counts pixels within a small distance of `color`.
    private func pixels(near color: NSColor, in view: some View) async throws -> Int {
        let host = NSHostingView(rootView: view.padding(4).background(Color.black).environment(\.colorScheme, .dark))
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: host.fittingSize),
            styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let target = try #require(color.usingColorSpace(.deviceRGB))
        var count = 0
        for x in 0..<bitmap.pixelsWide {
            for y in 0..<bitmap.pixelsHigh {
                guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                let distance = abs(pixel.redComponent - target.redComponent) + abs(pixel.greenComponent - target.greenComponent)
                    + abs(pixel.blueComponent - target.blueComponent)
                if distance < 0.2 { count += 1 }
            }
        }
        return count
    }

    @Test("A working agent's pulsing ring draws where and as large as an asking agent's steady ring")
    func pulsingRingMatchesSteadyRing() async throws {
        func logos(_ dot: AgentTileDot) -> some View {
            let status = AgentTileStatus(needsInput: dot == .asking, isBusy: dot == .working, isCompleted: false,
                isCached: false, question: nil, result: nil, statusLabel: "Running")
            return AgentLogoStack(logos: ["a", "b"].map { AgentLogo(id: $0, session: $0, provider: "claude", title: $0, status: status) },
                background: .black, onSelect: { _ in })
        }
        let working = try await pixels(near: NSColor(AgentStatusDot.working(isDark: true)), in: logos(.working))
        let asking = try await pixels(near: NSColor(AgentStatusDot.asking), in: logos(.asking))
        #expect(asking > 20)
        #expect(abs(working - asking) <= asking / 4, "working \(working), asking \(asking)")
    }

    @Test("A pulsing status dot draws at the same size as a steady one")
    func pulsingDotMatchesSteadyDot() async throws {
        let blue = NSColor(AgentStatusDot.working(isDark: true))
        let dot = Circle().fill(AgentStatusDot.working(isDark: true)).frame(width: 7, height: 7)
        let pulsing = try await pixels(near: blue, in: AgentStatusPulse(reduceMotion: false) { dot })
        let steady = try await pixels(near: blue, in: AgentStatusPulse(reduceMotion: true) { dot })
        #expect(steady > 10)
        #expect(abs(pulsing - steady) <= steady / 4, "pulsing \(pulsing), steady \(steady)")
    }

    @Test("@spec PERF-1.35: While a pull request's CI checks are pending, the application shall animate the pending indicator without a SwiftUI update or layout pass per frame, so the main thread stays free for keyboard input.")
    func pendingPRBadgeDoesNotLayOutEveryFrame() async throws {
        let badge = PRBadge(number: 921, state: .open, checks: .pending, url: URL(string: "https://example.com/pull/921")!)
        let view = HStack {
            SidebarPRBadge(badge: badge)
            Text("branch")
        }
        let (passes, animated) = try await layoutPasses(view, over: .milliseconds(600))
        #expect(passes < 10, "layout passes: \(passes)")
        #expect(animated, "pending PR badge still fades on a Core Animation layer")
    }

    @Test("Pending PR badge renders at the same width when pulsing as when steady")
    func pendingPRBadgeSizeMatchesSteady() async throws {
        let pending = PRBadge(number: 921, state: .open, checks: .pending, url: URL(string: "https://example.com/pull/921")!)
        let steady = PRBadge(number: 921, state: .open, checks: .success, url: URL(string: "https://example.com/pull/921")!)
        let pendingHost = NSHostingView(rootView: SidebarPRBadge(badge: pending))
        let steadyHost = NSHostingView(rootView: SidebarPRBadge(badge: steady))
        #expect(abs(pendingHost.fittingSize.width - steadyHost.fittingSize.width) < 2)
        #expect(pendingHost.fittingSize.width > 20)
    }
}
#endif
