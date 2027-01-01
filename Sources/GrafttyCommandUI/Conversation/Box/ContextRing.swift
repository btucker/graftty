import SwiftUI

/// The share of context used. The number joins the ring when it matters.
struct ContextRing: View {
    let used: Double
    let style: MessageBoxStyle
    var isHovered = false

    private static let alwaysFrom = 0.8

    static func percent(_ used: Double) -> Int { Int((min(max(used, 0), 1) * 100).rounded(.down)) }

    static func number(_ used: Double, isHovered: Bool) -> String? {
        isHovered || used >= alwaysFrom ? "\(percent(used))%" : nil
    }

    var body: some View {
        HStack(spacing: style.controlGap) {
            ZStack {
                Circle().stroke(style.palette.selected, lineWidth: style.ringLine)
                Circle().trim(from: 0, to: min(max(used, 0), 1)).stroke(style.palette.quiet, lineWidth: style.ringLine).rotationEffect(.degrees(-90))
            }
            .padding(1.5)
            .frame(width: style.ring, height: style.ring)
            if let number = Self.number(used, isHovered: isHovered) { Text(number).monospacedDigit() }
        }
    }
}
