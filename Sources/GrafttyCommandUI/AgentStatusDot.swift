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
            AgentStatusPulse(reduceMotion: reduceMotion, dot: WorkingStatusDot(
                color: Self.working(isDark: colorScheme == .dark), size: size
            ))
        case nil:
            EmptyView()
        }
    }
}

struct WorkingStatusDot: View, Equatable {
    let color: Color
    let size: CGFloat
    var body: some View { Circle().fill(color).frame(width: size, height: size) }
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
    /// Default full pulse: opacity 1 → 0.35 and back.
    static var period: CFTimeInterval { 1.6 }
    static var defaultMinOpacity: Float { 0.35 }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let reduceMotion: Bool
    let minOpacity: Float
    let period: CFTimeInterval
    let content: Content

    private var dot: WorkingStatusDot?

    fileprivate init(reduceMotion: Bool, dot: WorkingStatusDot) where Content == WorkingStatusDot {
        self.init(reduceMotion: reduceMotion) { dot }
        self.dot = dot
    }

    public init(reduceMotion: Bool, minOpacity: Float = 0.35, period: CFTimeInterval = 1.6,
                @ViewBuilder content: () -> Content) {
        self.reduceMotion = reduceMotion
        self.minOpacity = minOpacity
        self.period = period
        self.content = content()
    }

    public var body: some View {
        if reduceMotion {
            content
        } else {
            AgentStatusPulseLayer(
                content: PulseContent(content
                    .environment(\.colorScheme, colorScheme)
                    .environment(\.dynamicTypeSize, dynamicTypeSize),
                    dot: dot,
                    equatableKey: PulseEquatableKey(
                        content: content,
                        colorScheme: colorScheme,
                        dynamicTypeSize: dynamicTypeSize
                    )),
                minOpacity: minOpacity,
                period: period
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    /// Opacity 1 → `minOpacity` and back every `period`, eased like the cosine it
    /// replaced. A slow fade needs no more than 30 frames a second.
    static func makeAnimation(minOpacity: Float = defaultMinOpacity, period: CFTimeInterval = period) -> CABasicAnimation {
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = Float(1.0)
        animation.toValue = minOpacity
        animation.duration = period / 2
        animation.autoreverses = true
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        animation.isRemovedOnCompletion = false
        animation.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 30, preferred: 30)
        return animation
    }

    /// Starts the pulse on `layer` unless it already runs (or restarts it when
    /// `restart` is true). Each pulse begins on a whole period of the media
    /// clock, so dots that appear at different times still fade in step.
    static func startPulse(on layer: CALayer, minOpacity: Float = defaultMinOpacity,
                           period: CFTimeInterval = period, restart: Bool = false) {
        if restart { layer.removeAnimation(forKey: animationKey) }
        guard layer.animation(forKey: animationKey) == nil else { return }
        let animation = makeAnimation(minOpacity: minOpacity, period: period)
        let now = CACurrentMediaTime()
        animation.beginTime = layer.convertTime(now - now.truncatingRemainder(dividingBy: period), from: nil)
        layer.add(animation, forKey: animationKey)
    }
}

/// Captures `Equatable` pulse content plus forwarded environment so repeated
/// SwiftUI renders with unchanged inputs keep the hosted root and size cache.
struct PulseEquatableKey {
    private let value: any Equatable
    private let colorScheme: ColorScheme
    private let dynamicTypeSize: DynamicTypeSize

    init?<Content>(content: Content, colorScheme: ColorScheme, dynamicTypeSize: DynamicTypeSize) {
        guard let equatable = content as? any Equatable else { return nil }
        self.value = equatable
        self.colorScheme = colorScheme
        self.dynamicTypeSize = dynamicTypeSize
    }

    func matches(_ other: PulseEquatableKey) -> Bool {
        colorScheme == other.colorScheme
            && dynamicTypeSize == other.dynamicTypeSize
            && Self.areEqual(value, other.value)
    }

    private static func areEqual<T: Equatable>(_ lhs: T, _ rhs: any Equatable) -> Bool {
        (rhs as? T) == lhs
    }
}

/// Identifies one evaluation of the pulse body, including its forwarded
/// environment. Native updates can arrive several times for that same root.
final class PulseContent<Content: View> {
    let view: Content
    let dot: WorkingStatusDot?
    let equatableKey: PulseEquatableKey?

    init(_ view: Content, dot: WorkingStatusDot? = nil, equatableKey: PulseEquatableKey? = nil) {
        self.view = view
        self.dot = dot
        self.equatableKey = equatableKey
    }

    func matches(_ other: PulseContent) -> Bool {
        if self === other { return true }
        if let dot, let otherDot = other.dot { return dot == otherDot }
        if let equatableKey, let otherKey = other.equatableKey { return equatableKey.matches(otherKey) }
        return false
    }
}

#if os(macOS)
import AppKit

final class AgentStatusPulseView<Content: View>: NSView {
    let host: NSHostingController<Content>
    private var content: PulseContent<Content>
    private var minOpacity: Float
    private var period: CFTimeInterval
    private var cachedIdealSize: CGSize?
    private var cachedProposal: (width: CGFloat?, height: CGFloat?)?
    private var cachedSize: CGSize?
    private(set) var sizeMeasurements = 0

    init(content: PulseContent<Content>, minOpacity: Float = AgentStatusPulse<Content>.defaultMinOpacity,
         period: CFTimeInterval = AgentStatusPulse<Content>.period) {
        host = NSHostingController(rootView: content.view)
        self.content = content
        self.minOpacity = minOpacity
        self.period = period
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

    func update(content: PulseContent<Content>, minOpacity: Float, period: CFTimeInterval) {
        if !self.content.matches(content) {
            self.content = content
            host.rootView = content.view
            cachedIdealSize = nil
            cachedProposal = nil
            cachedSize = nil
        }
        guard self.minOpacity != minOpacity || self.period != period else { return }
        self.minOpacity = minOpacity
        self.period = period
        guard window != nil, let layer else { return }
        AgentStatusPulse<Content>.startPulse(on: layer, minOpacity: minOpacity, period: period, restart: true)
    }

    /// Caches measured sizes across repeated layout passes until the hosted
    /// content actually changes (PERF-1.84).
    func measureSize(for proposal: ProposedViewSize) -> CGSize {
        if let dot = content.dot { return CGSize(width: dot.size, height: dot.size) }
        if proposal.width == nil && proposal.height == nil, let cachedIdealSize {
            return cachedIdealSize
        }
        if let cachedProposal,
           cachedProposal.width == proposal.width,
           cachedProposal.height == proposal.height,
           let cachedSize {
            return cachedSize
        }
        sizeMeasurements += 1
        let measured: CGSize
        if let width = proposal.width, let height = proposal.height {
            measured = host.sizeThatFits(in: CGSize(width: width, height: height))
        } else {
            let ideal = cachedIdealSize ?? {
                let size = host.view.fittingSize
                cachedIdealSize = size
                return size
            }()
            if proposal.width == nil && proposal.height == nil {
                measured = ideal
            } else {
                let target = CGSize(width: proposal.width ?? ideal.width, height: proposal.height ?? ideal.height)
                measured = host.sizeThatFits(in: target)
            }
        }
        if proposal.width != nil || proposal.height != nil {
            cachedProposal = (proposal.width, proposal.height)
            cachedSize = measured
        }
        return measured
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, let layer else { return }
        AgentStatusPulse<Content>.startPulse(on: layer, minOpacity: minOpacity, period: period)
    }
}

private struct AgentStatusPulseLayer<Content: View>: NSViewRepresentable {
    let content: PulseContent<Content>
    let minOpacity: Float
    let period: CFTimeInterval

    func makeNSView(context: Context) -> AgentStatusPulseView<Content> {
        AgentStatusPulseView(content: content, minOpacity: minOpacity, period: period)
    }

    func updateNSView(_ view: AgentStatusPulseView<Content>, context: Context) {
        view.update(content: content, minOpacity: minOpacity, period: period)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AgentStatusPulseView<Content>, context: Context) -> CGSize? {
        nsView.measureSize(for: proposal)
    }
}
#else
import UIKit

final class AgentStatusPulseView<Content: View>: UIView {
    let host: UIHostingController<Content>
    private var content: PulseContent<Content>
    private var minOpacity: Float
    private var period: CFTimeInterval
    private var cachedIdealSize: CGSize?
    private var cachedProposal: (width: CGFloat?, height: CGFloat?)?
    private var cachedSize: CGSize?
    private(set) var sizeMeasurements = 0

    init(content: PulseContent<Content>, minOpacity: Float = AgentStatusPulse<Content>.defaultMinOpacity,
         period: CFTimeInterval = AgentStatusPulse<Content>.period) {
        host = UIHostingController(rootView: content.view)
        self.content = content
        self.minOpacity = minOpacity
        self.period = period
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

    func update(content: PulseContent<Content>, minOpacity: Float, period: CFTimeInterval) {
        if !self.content.matches(content) {
            self.content = content
            host.rootView = content.view
            cachedIdealSize = nil
            cachedProposal = nil
            cachedSize = nil
        }
        guard self.minOpacity != minOpacity || self.period != period else { return }
        self.minOpacity = minOpacity
        self.period = period
        guard window != nil else { return }
        AgentStatusPulse<Content>.startPulse(on: layer, minOpacity: minOpacity, period: period, restart: true)
    }

    func measureSize(for proposal: ProposedViewSize) -> CGSize {
        if let dot = content.dot { return CGSize(width: dot.size, height: dot.size) }
        if proposal.width == nil && proposal.height == nil, let cachedIdealSize {
            return cachedIdealSize
        }
        if let cachedProposal,
           cachedProposal.width == proposal.width,
           cachedProposal.height == proposal.height,
           let cachedSize {
            return cachedSize
        }
        sizeMeasurements += 1
        let measured: CGSize
        if proposal.width == nil && proposal.height == nil {
            let intrinsic = host.view.intrinsicContentSize
            if intrinsic.width >= 0, intrinsic.height >= 0 {
                measured = intrinsic
            } else {
                measured = host.sizeThatFits(in: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
            }
            cachedIdealSize = measured
            return measured
        }
        let target = CGSize(width: proposal.width ?? .greatestFiniteMagnitude,
                            height: proposal.height ?? .greatestFiniteMagnitude)
        measured = host.sizeThatFits(in: target)
        cachedProposal = (proposal.width, proposal.height)
        cachedSize = measured
        return measured
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil else { return }
        AgentStatusPulse<Content>.startPulse(on: layer, minOpacity: minOpacity, period: period)
    }
}

private struct AgentStatusPulseLayer<Content: View>: UIViewRepresentable {
    let content: PulseContent<Content>
    let minOpacity: Float
    let period: CFTimeInterval

    func makeUIView(context: Context) -> AgentStatusPulseView<Content> {
        AgentStatusPulseView(content: content, minOpacity: minOpacity, period: period)
    }

    func updateUIView(_ view: AgentStatusPulseView<Content>, context: Context) {
        view.update(content: content, minOpacity: minOpacity, period: period)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: AgentStatusPulseView<Content>, context: Context) -> CGSize? {
        uiView.measureSize(for: proposal)
    }
}
#endif
