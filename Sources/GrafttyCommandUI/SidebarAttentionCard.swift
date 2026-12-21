import SwiftUI

/// Shared artwork, text geometry and surface for Needs you. The platform
/// supplies the controls so their menus and click targets stay intact.
/// @spec LAYOUT-2.213
/// While a Needs you card is selected, the application shall highlight the whole card including the space beside its artwork and draw a contrasting outline that is absent from unselected cards.
public struct SidebarAttentionCard<Identity: View, Heading: View, Content: View, Actions: View>: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private let wash: WorktreeHeaderWash?
    private let isSidebar: Bool
    private let isActive: Bool
    private let foreground: Color
    private let background: Color
    private let identity: (CGSize) -> Identity
    private let actions: Actions?
    private let heading: Heading
    private let content: Content

    public init(wash: WorktreeHeaderWash?, isSidebar: Bool, isActive: Bool,
                foreground: Color, background: Color, actions: Actions?,
                @ViewBuilder identity: @escaping (CGSize) -> Identity,
                @ViewBuilder heading: () -> Heading,
                @ViewBuilder content: () -> Content) {
        self.wash = wash
        self.isSidebar = isSidebar
        self.isActive = isActive
        self.foreground = foreground
        self.background = background
        self.identity = identity
        self.actions = actions
        self.heading = heading()
        self.content = content()
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        let hasDrawing = if case .drawing = wash?.glyph { true } else { false }
        let fullWidthHeading = actions != nil
        return VStack(alignment: .leading, spacing: 0) {
            if let actions {
                HStack(alignment: .top, spacing: 0) {
                    VStack(alignment: .leading, spacing: 3) { heading }
                        .padding(.leading, 12)
                        .padding(.top, 5)
                        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                    actions
                        .foregroundStyle(foreground.opacity(0.92))
                        .frame(height: 34)
                        .background {
                            let corner = UnevenRoundedRectangle(bottomLeadingRadius: 16, style: .continuous)
                            corner.fill(background)
                                .overlay(corner.stroke(foreground.opacity(0.2), lineWidth: 1))
                                .allowsHitTesting(false)
                        }
                }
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
                        // Anchor the drawing below the recess even when the summary grows.
                        let center = fullWidthHeading
                            ? CGPoint(x: width / 2, y: size.height / 2)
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
                    // Keep the glass below the contrast of a selected worktree row.
                    shape.fill(background.opacity(0.65))
                } else {
                    shape.fill(background)
                        .overlay(shape.fill(foreground.opacity(0.035)))
                }
                if let tint = wash?.primaryColor {
                    shape.fill(RadialGradient(colors: [tint.opacity(0.20), .clear],
                                             center: UnitPoint(x: 0.88, y: 0.45),
                                             startRadius: 24, endRadius: 125))
                }
                if isActive {
                    shape.fill(foreground.opacity(0.16))
                }
            }
            .allowsHitTesting(false)
        }
        .overlay {
            if isActive {
                shape.strokeBorder(foreground.opacity(0.72), lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
    }

    private var drawingFade: LinearGradient {
        if actions != nil {
            LinearGradient(colors: [.clear, .white], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.30))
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
        // A 78 × 52 drawing and six points of trailing inset fit the compact body.
        let limit: CGFloat = fullWidthHeading ? 84 : (isSidebar ? 100 : 110)
        return min(limit, width * 0.32)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 320
        let text = subviews[0].sizeThatFits(.init(width: width - artWidth(in: width), height: nil))
        let minimum: CGFloat = fullWidthHeading ? 57 : (isSidebar ? 86 : 92)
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
