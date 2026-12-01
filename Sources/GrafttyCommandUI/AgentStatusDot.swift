import QuartzCore
import SwiftUI

/// The small status dot shared by pinned tiles and gallery tiles (LAYOUT-2.225, LAYOUT-2.251).
public struct AgentStatusDot: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let dot: AgentTileDot?
    let size: CGFloat

    public init(dot: AgentTileDot?, size: CGFloat = 7) { self.dot = dot; self.size = size }

    /// The working colour: a quiet blue that reads as in progress, not as an alarm;
    /// deeper in light mode so it still reads on a pale background.
    public static func working(isDark: Bool) -> Color {
        isDark ? Color(.sRGB, red: 0.48, green: 0.66, blue: 1, opacity: 1) : Color(.sRGB, red: 0, green: 0.45, blue: 0.95, opacity: 1)
    }
    /// The asking colour: plain orange in both modes.
    public static let asking = Color(.sRGB, red: 1, green: 0.58, blue: 0.05, opacity: 1)

    public var body: some View {
        switch dot {
        case .asking?:
            Circle().fill(Self.asking).frame(width: size, height: size)
        case .working?:
            AgentStatusPulse(reduceMotion: reduceMotion) {
                Circle().fill(Self.working(isDark: colorScheme == .dark)).frame(width: size, height: size)
            }
        case nil:
            EmptyView()
        }
    }
}

/// @spec PERF-1.29
/// A slow pulse for working agents. Core Animation fades the hosted content's
/// layer in the render server, so a pulse costs no SwiftUI update or layout
/// per frame: agents work for hours, and the main thread handles typing.
/// The content renders in its own hosting controller and receives only the
/// surrounding color scheme, so give it explicit colors and sizes.
public struct AgentStatusPulse<Content: View>: View {
    /// The pulse's layer animation key.
    static var animationKey: String { "agentStatusPulse" }
    /// One full pulse: opacity 1 → 0.35 and back.
    static var period: CFTimeInterval { 1.6 }

    @Environment(\.colorScheme) private var colorScheme
    let reduceMotion: Bool
    let content: Content

    public init(reduceMotion: Bool, @ViewBuilder content: () -> Content) {
        self.reduceMotion = reduceMotion; self.content = content()
    }

    public var body: some View {
        if reduceMotion {
            content
        } else {
            AgentStatusPulseLayer(content: content.environment(\.colorScheme, colorScheme))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    /// Opacity 1 → 0.35 and back every `period`, eased like the cosine it
    /// replaced. A slow fade needs no more than 30 frames a second.
    static func makeAnimation() -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = 1.0
        animation.toValue = 0.35
        animation.duration = period / 2
        animation.autoreverses = true
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        animation.isRemovedOnCompletion = false
        animation.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 30, preferred: 30)
        return animation
    }

    /// Starts the pulse on `layer` unless it already runs. Each pulse begins
    /// on a whole period of the media clock, so dots that appear at
    /// different times still fade in step.
    static func startPulse(on layer: CALayer) {
        guard layer.animation(forKey: animationKey) == nil else { return }
        let animation = makeAnimation()
        let now = CACurrentMediaTime()
        animation.beginTime = layer.convertTime(now - now.truncatingRemainder(dividingBy: period), from: nil)
        layer.add(animation, forKey: animationKey)
    }
}

#if os(macOS)
import AppKit

final class AgentStatusPulseView<Content: View>: NSView {
    let host: NSHostingController<Content>

    init(content: Content) {
        host = NSHostingController(rootView: content)
        // The pulse sits inside a row; its own content has no safe area.
        host.safeAreaRegions = []
        super.init(frame: .zero)
        wantsLayer = true
        host.view.frame = bounds
        host.view.autoresizingMask = [.width, .height]
        addSubview(host.view)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, let layer else { return }
        AgentStatusPulse<Content>.startPulse(on: layer)
    }
}

private struct AgentStatusPulseLayer<Content: View>: NSViewRepresentable {
    let content: Content

    func makeNSView(context: Context) -> AgentStatusPulseView<Content> { AgentStatusPulseView(content: content) }

    func updateNSView(_ view: AgentStatusPulseView<Content>, context: Context) { view.host.rootView = content }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AgentStatusPulseView<Content>, context: Context) -> CGSize? {
        nsView.host.sizeThatFits(in: proposal.replacingUnspecifiedDimensions())
    }
}
#else
import UIKit

final class AgentStatusPulseView<Content: View>: UIView {
    let host: UIHostingController<Content>

    init(content: Content) {
        host = UIHostingController(rootView: content)
        // The pulse sits inside a row; its own content has no safe area.
        host.safeAreaRegions = []
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        host.view.backgroundColor = .clear
        host.view.frame = bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(host.view)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        AgentStatusPulse<Content>.startPulse(on: layer)
    }
}

private struct AgentStatusPulseLayer<Content: View>: UIViewRepresentable {
    let content: Content

    func makeUIView(context: Context) -> AgentStatusPulseView<Content> { AgentStatusPulseView(content: content) }

    func updateUIView(_ view: AgentStatusPulseView<Content>, context: Context) { view.host.rootView = content }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: AgentStatusPulseView<Content>, context: Context) -> CGSize? {
        uiView.host.sizeThatFits(in: proposal.replacingUnspecifiedDimensions())
    }
}
#endif
