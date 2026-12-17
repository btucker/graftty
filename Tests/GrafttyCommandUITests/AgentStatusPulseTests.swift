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
    private func pulse(_ view: NSView) -> CABasicAnimation? {
        view.layer?.animation(forKey: "agentStatusPulse") as? CABasicAnimation ?? view.subviews.lazy.compactMap(pulse).first
    }

    /// Hosts `view` on screen and counts the hosting view's layout passes
    /// over `duration`, after the first layout has settled.
    private func layoutPasses(_ view: some View, over duration: Duration) async throws -> (passes: Int, animation: CABasicAnimation?) {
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
        return (host.layoutPasses, pulse(host))
    }

    @Test("@spec PERF-1.29: While a working agent's status pulses, the application shall animate the pulse without a SwiftUI update or layout pass per frame, so the main thread stays free for keyboard input.")
    func pulseDoesNotLayOutEveryFrame() async throws {
        let pulse = HStack {
            AgentStatusPulse(reduceMotion: false) { Circle().fill(Color.blue).frame(width: 7, height: 7) }
            Text("agent")
        }
        let (passes, animation) = try await layoutPasses(pulse, over: .milliseconds(600))
        // A frame-driven TimelineView pulse laid out over 26,000 times here.
        #expect(passes < 10, "layout passes: \(passes)")
        #expect(animation != nil, "the pulse still fades, on a Core Animation layer")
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

    @Test("@spec PERF-1.35: While a pull request's CI checks are pending and Reduce Motion is off, the application shall animate the pending indicator without a SwiftUI update or layout pass per frame, so the main thread stays free for keyboard input.", arguments: [false, true])
    func pendingPRBadgeDoesNotLayOutEveryFrame(reduceMotion: Bool) async throws {
        let badge = PRBadge(number: 921, state: .open, checks: .pending, url: URL(string: "https://example.com/pull/921")!)
        let view = HStack {
            SidebarPRBadge(badge: badge)
            Text("branch")
        }
        // SwiftUI exposes the writable form of this preference for environment overrides.
        .environment(\._accessibilityReduceMotion, reduceMotion)
        let (passes, animation) = try await layoutPasses(view, over: .milliseconds(600))
        #expect(passes < 10, "layout passes: \(passes)")
        if reduceMotion {
            #expect(animation == nil)
            return
        }
        let fade = try #require(animation)
        #expect(fade.autoreverses && abs(fade.duration - 0.6) < 0.01)
    }

    @Test("Pending PR badge renders at the same width when pulsing as when steady")
    func pendingPRBadgeSizeMatchesSteady() async throws {
        let pending = PRBadge(number: 921, state: .open, checks: .pending, url: URL(string: "https://example.com/pull/921")!)
        let steady = PRBadge(number: 921, state: .open, checks: .success, url: URL(string: "https://example.com/pull/921")!)
        let pendingHost = NSHostingView(rootView: SidebarPRBadge(badge: pending))
        let steadyHost = NSHostingView(rootView: SidebarPRBadge(badge: steady))
        #expect(abs(pendingHost.fittingSize.width - steadyHost.fittingSize.width) < 2)
        #expect(pendingHost.fittingSize.width > 20)

        // Unframed flexible shapes preserve SwiftUI's bounded ideal size.
        let shapeHost = NSHostingView(rootView: AgentStatusPulse(reduceMotion: false) { Circle() })
        #expect(shapeHost.fittingSize.width < 100 && shapeHost.fittingSize.height < 100)
    }

    @Test("@spec PERF-1.65: When SwiftUI updates a native status pulse with the same rendered content, the application shall retain the hosted root and apply the next content change.")
    func repeatedNativeUpdateKeepsHostedRoot() {
        func snapshot(_ color: Color, _ size: CGFloat) -> PulseContent<WorkingStatusDot> {
            let dot = WorkingStatusDot(color: color, size: size)
            return PulseContent(dot, dot: dot)
        }
        let view = AgentStatusPulseView(content: snapshot(.blue, 7))
        // A redundant root assignment would overwrite this sentinel.
        view.host.rootView = WorkingStatusDot(color: .red, size: 11)
        view.update(content: snapshot(.blue, 7), minOpacity: 0.5, period: 2)
        #expect(view.host.rootView.size == 11)
        view.update(content: snapshot(.green, 7), minOpacity: 0.5, period: 2)
        #expect(view.host.rootView.color == .green)
        view.update(content: snapshot(.green, 13), minOpacity: 0.5, period: 2)
        #expect(view.host.rootView.size == 13)
    }

    @Test("Updating pulse parameters restarts the layer animation with the new opacity and period")
    func pulseViewUpdatesAnimationParameters() throws {
        let view = AgentStatusPulseView(content: PulseContent(EmptyView()), minOpacity: 0.35, period: 1.6)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 40, height: 40),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderFront(nil)
        defer { window.close() }
        let initial = try #require(view.layer?.animation(forKey: "agentStatusPulse") as? CABasicAnimation)
        #expect(initial.toValue as? Float == 0.35)
        #expect(abs(initial.duration - 0.8) < 0.001)

        view.update(content: PulseContent(EmptyView()), minOpacity: 0.5, period: 2.4)
        let updated = try #require(view.layer?.animation(forKey: "agentStatusPulse") as? CABasicAnimation)
        #expect(updated.toValue as? Float == 0.5)
        #expect(abs(updated.duration - 1.2) < 0.001)
    }

    @Test("@spec PERF-1.84: While an AgentStatusPulse view's content and environment are unchanged, the application shall reuse its hosted root for Equatable content and cache measured sizes across repeated identical layout proposals.")
    func pulseViewCachesSizeMeasurementsAndReusesEquatableRoot() {
        struct LabelBox: View, Equatable {
            let text: String
            var body: some View { Text(text).fixedSize() }
        }
        func snapshot(_ text: String, scheme: ColorScheme = .dark) -> PulseContent<LabelBox> {
            let box = LabelBox(text: text)
            return PulseContent(box, equatableKey: PulseEquatableKey(content: box, colorScheme: scheme, dynamicTypeSize: .large))
        }
        let view = AgentStatusPulseView(content: snapshot("CI"))
        let first = view.measureSize(for: .unspecified)
        #expect(first.width > 0 && first.height > 0)
        #expect(view.sizeMeasurements == 1)

        // Repeated identical proposals (and alternating ideal/fixed proposals) hit the cache without re-measuring.
        for _ in 0..<20 {
            #expect(view.measureSize(for: .unspecified) == first)
        }
        #expect(view.sizeMeasurements == 1)

        let fixedProposal = ProposedViewSize(width: 40, height: 20)
        let fixed = view.measureSize(for: fixedProposal)
        #expect(view.sizeMeasurements == 2)
        for _ in 0..<10 {
            #expect(view.measureSize(for: .unspecified) == first)
            #expect(view.measureSize(for: fixedProposal) == fixed)
        }
        #expect(view.sizeMeasurements == 2)

        // Updating with equal content and environment preserves the hosted root and cached size.
        view.update(content: snapshot("CI"), minOpacity: 0.35, period: 1.6)
        #expect(view.measureSize(for: .unspecified) == first)
        #expect(view.sizeMeasurements == 2)

        // Changing content invalidates the size cache and re-measures the larger content.
        view.update(content: snapshot("CI checks pending long label"), minOpacity: 0.35, period: 1.6)
        let wider = view.measureSize(for: .unspecified)
        #expect(wider.width > first.width)
        #expect(view.sizeMeasurements == 3)
    }
}
#endif
