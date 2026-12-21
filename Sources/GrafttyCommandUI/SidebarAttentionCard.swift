import SwiftUI

/// Shared artwork, text geometry and surface for Needs you. The platform
/// supplies the controls so their menus and click targets stay intact.
public struct SidebarAttentionCard<Identity: View, Heading: View, Content: View>: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private let wash: WorktreeHeaderWash?
    private let isSidebar: Bool
    private let isActive: Bool
    private let foreground: Color
    private let background: Color
    private let identity: (CGSize) -> Identity
    private let fullWidthHeading: Bool
    private let heading: Heading
    private let content: Content

    public init(wash: WorktreeHeaderWash?, isSidebar: Bool, isActive: Bool,
                foreground: Color, background: Color, fullWidthHeading: Bool,
                @ViewBuilder identity: @escaping (CGSize) -> Identity,
                @ViewBuilder heading: () -> Heading,
                @ViewBuilder content: () -> Content) {
        self.wash = wash
        self.isSidebar = isSidebar
        self.isActive = isActive
        self.foreground = foreground
        self.background = background
        self.identity = identity
        self.fullWidthHeading = fullWidthHeading
        self.heading = heading()
        self.content = content()
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let hasDrawing = if case .drawing = wash?.glyph { true } else { false }
        // Keep the heading controls in front of the drawing, including their hit targets.
        return VStack(alignment: .leading, spacing: 0) {
            if fullWidthHeading {
                VStack(alignment: .leading, spacing: 3) { heading }
                    .padding(.leading, 12)
                    .padding(.trailing, SidebarWorktreeListStyle.contentInset)
                    .padding(.top, 9)
                    .zIndex(1)
            }
            AttentionCardLayout(hasDrawing: hasDrawing, isSidebar: isSidebar, fullWidthHeading: fullWidthHeading) {
                VStack(alignment: .leading, spacing: 3) {
                    if !fullWidthHeading { heading }
                    content
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, fullWidthHeading ? 3 : 9)
                .padding(.bottom, 9)
                .padding(.leading, 12)
                .padding(.trailing, 5)
                .zIndex(1)

                GeometryReader { slot in
                    if hasDrawing {
                        let width = fullWidthHeading ? max(0, slot.size.width - 6) : slot.size.width + 14
                        let size = CGSize(width: width, height: width * 2 / 3)
                        // Tuck the top quarter behind the controls even when the summary grows.
                        let center = fullWidthHeading
                            ? CGPoint(x: width / 2, y: size.height / 4)
                            : CGPoint(x: slot.size.width - width / 2 + 6, y: slot.size.height / 2)
                        identity(size)
                            .environment(\.worktreeIdentitySize, size)
                            .frame(width: size.width, height: size.height)
                            .rotationEffect(.degrees(-2))
                            .mask(drawingFade)
                            .position(center)
                    } else {
                        let size = CGSize(width: WorktreeIdentityView.maxGlyphSize, height: WorktreeIdentityView.maxGlyphSize)
                        identity(size)
                            .environment(\.worktreeIdentitySize, size)
                            .frame(width: size.width, height: size.height)
                            .position(x: slot.size.width / 2, y: slot.size.height / 2)
                    }
                }
                .contentShape(Rectangle())
                .accessibilityHidden(true)
            }
        }
        .clipShape(shape)
        .background {
            ZStack {
                if #available(iOS 26, macOS 26, *), !reduceTransparency {
                    Color.clear.glassEffect(.regular, in: shape)
                } else {
                    shape.fill(background)
                        .overlay(shape.fill(Color.primary.opacity(0.055)))
                }
                if let tint = wash?.primaryColor {
                    shape.fill(RadialGradient(colors: [tint.opacity(0.20), .clear],
                                             center: UnitPoint(x: 0.88, y: 0.45),
                                             startRadius: 24, endRadius: 170))
                }
                if isActive {
                    shape.fill(foreground.opacity(0.16))
                    shape.strokeBorder(foreground.opacity(0.28), lineWidth: 1)
                }
            }
            .allowsHitTesting(false)
        }
    }

    private var drawingFade: LinearGradient {
        if fullWidthHeading {
            // Let the drawing show through softly beneath the badge and buttons.
            LinearGradient(colors: [.clear, .white], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.45))
        } else {
            LinearGradient(colors: [.clear, .white], startPoint: .leading, endPoint: UnitPoint(x: 0.14, y: 0.5))
        }
    }
}

/// Keep a readable text column even at the minimum split width.
private struct AttentionCardLayout: Layout {
    let hasDrawing: Bool
    let isSidebar: Bool
    let fullWidthHeading: Bool

    private func artWidth(in width: CGFloat) -> CGFloat {
        guard hasDrawing else { return min(48, width) }
        return min(isSidebar ? 100 : 110, width * 0.32)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 320
        let text = subviews[0].sizeThatFits(.init(width: width - artWidth(in: width), height: nil))
        let minimum: CGFloat = fullWidthHeading ? 54 : (isSidebar ? 86 : 92)
        return CGSize(width: width, height: max(text.height, minimum))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let art = artWidth(in: bounds.width)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: fullWidthHeading ? bounds.minY : bounds.midY),
                          anchor: fullWidthHeading ? .topLeading : .leading,
                          proposal: .init(width: bounds.width - art, height: nil))
        subviews[1].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing,
                          proposal: .init(width: art, height: bounds.height))
    }
}
