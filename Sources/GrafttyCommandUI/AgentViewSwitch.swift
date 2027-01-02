import GrafttyProtocol
import SwiftUI

/// The app-wide Chat or Terminal mode in a header: two icons with a lit knob
/// on the current mode. The whole control is one target.
public struct AgentViewSwitch: View {
    /// Its size on iPhone and iPad.
    public static let touchSize = CGSize(width: 72, height: 44)

    private let mode: AgentViewMode
    private let size: CGSize
    private let foreground: Color
    private let onFlip: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(mode: AgentViewMode, size: CGSize, foreground: Color, onFlip: @escaping () -> Void) {
        self.mode = mode
        self.size = size
        self.foreground = foreground
        self.onFlip = onFlip
    }

    static var terminalSymbol: String {
        #if os(iOS)
        "apple.terminal"
        #else
        "terminal"
        #endif
    }

    /// Sized for a finger rather than a pointer.
    private var isTouchSized: Bool { size.height >= 44 }
    private var inset: CGSize { isTouchSized ? CGSize(width: 4, height: 5) : CGSize(width: 2, height: 2) }
    private var half: CGFloat { size.width / 2 - inset.width }

    public var body: some View {
        Button(action: onFlip) {
            HStack(spacing: 0) {
                icon("bubble.left", isLit: mode == .chat)
                icon(Self.terminalSymbol, isLit: mode == .terminal)
            }
            .background(alignment: mode == .chat ? .leading : .trailing) {
                Capsule().fill(foreground.opacity(0.2)).frame(width: half)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: mode)
            .padding(.horizontal, inset.width)
            .padding(.vertical, inset.height)
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Agent view")
        .accessibilityValue(mode == .chat ? "Chat" : "Terminal")
        .accessibilityAddTraits(.isToggle)
        .accessibilityIdentifier("workspace.agentView.switch")
    }

    private func icon(_ symbol: String, isLit: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: isTouchSized ? 17 : 12, weight: .medium))
            .foregroundStyle(foreground.opacity(isLit ? 1 : 0.6))
            .frame(width: half)
            .frame(maxHeight: .infinity)
    }
}
