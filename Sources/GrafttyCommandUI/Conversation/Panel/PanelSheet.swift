import GrafttyProtocol
import SwiftUI

/// Holds the panel where there is no room beside the conversation. It is as high as its content, and a drag down closes it.
struct PanelSheet<Content: View>: View {
    let limit: CGFloat
    let theme: GhosttyThemeColors
    let close: () -> Void
    @ViewBuilder let content: Content
    @GestureState(resetTransaction: Transaction(animation: .easeOut(duration: ConversationMotion.move))) private var pulled: CGFloat = 0
    @State private var height: CGFloat = 0

    private static var farPull: CGFloat { 220 }
    private static var farShare: CGFloat { 0.4 }
    private static var fastPull: CGFloat { 350 }
    private static var resistance: CGFloat { 0.08 }

    var body: some View {
        let palette = ConversationPalette(theme: theme)
        let shape = UnevenRoundedRectangle(topLeadingRadius: ConversationMetrics.phone.questionRadius, topTrailingRadius: ConversationMetrics.phone.questionRadius)
        ZStack(alignment: .bottom) {
            Color.clear.contentShape(Rectangle()).onTapGesture(perform: close).accessibilityHidden(true)
            AskFit(limit: limit) { content }
                .clipShape(shape)
                .background { shape.fill(palette.raised).ignoresSafeArea(edges: .bottom) }
                .overlay(alignment: .top) {
                    Capsule().fill(palette.dim).frame(width: AskMetrics.grip.width, height: AskMetrics.grip.height).padding(.top, AskMetrics.gripTop)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
                .shadow(color: .black.opacity(0.5), radius: 12, y: -8)
                .background { GeometryReader { geometry in Color.clear.onChange(of: geometry.size.height, initial: true) { height = $1 } } }
                .offset(y: pulled < 0 ? pulled * Self.resistance : pulled)
                .gesture(drag)
                .accessibilityElement(children: .contain)
                .accessibilityAddTraits(.isModal)
                .accessibilityAction(.escape, close)
        }
    }

    /// The sheet returns to its place when the system cancels the drag.
    private var drag: some Gesture {
        DragGesture(minimumDistance: PanelMetrics.sheetPull, coordinateSpace: .global)
            .updating($pulled) { value, pulled, _ in pulled = value.translation.height }
            .onEnded { value in
                let speed = value.velocity.height
                if speed > Self.fastPull || speed > -Self.fastPull && value.translation.height > min(height * Self.farShare, Self.farPull) { close() }
            }
    }
}
