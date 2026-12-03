#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
import GrafttyProtocol
import SwiftUI

/// @spec LAYOUT-2.192
/// While the selected worktree has an emoji or drawing, the application shall draw a wash tinted with the icon's predominant color across the header and top row of agent tabs, together with a tilted watermark toward the right, clear of the header's trailing controls, leaving identity-less worktrees unchanged.
/// @spec LAYOUT-2.194
/// The main checkout draws its wash from the project icon, or from the
/// project's initials in its accent color when the project has no icon.
public struct WorktreeHeaderWash: Equatable {
    public enum Glyph: Equatable {
        case emoji(String)
        case image(Data)
        /// An agent drawing: transparent, with its own outline, so never clipped.
        case drawing(Data)
        case initials(String, Color)
    }

    struct DominantPalette: Equatable {
        let primary: Color
        let accent: Color
    }

    public let glyph: Glyph
    public let background: Color
    public let isDark: Bool

    public init?(emoji: String?, background: Color, isDark: Bool) {
        self.init(identity: .resolve(isMainCheckout: false, emoji: emoji), project: nil, iconData: nil,
                  background: background, isDark: isDark)
    }

    /// Mirrors the breadcrumb's identity: the main checkout shows its project,
    /// linked worktrees their emoji, and identity-less worktrees nothing.
    public init?(identity: WorktreeIconIdentity, project: SidebarProject?, iconData: Data?, background: Color, isDark: Bool) {
        switch identity {
        case .emoji(let emoji) where !emoji.isEmpty:
            glyph = .emoji(emoji)
        case .drawing(_, let emoji):
            if let iconData, DrawingImage.decode(iconData) != nil {
                glyph = .drawing(iconData)
            } else if let emoji, !emoji.isEmpty {
                glyph = .emoji(emoji)
            } else {
                return nil
            }
        case .project:
            if let iconData, iconData.count <= 65536, PlatformImage.decode(iconData) != nil {
                glyph = .image(iconData)
            } else if let project {
                glyph = .initials(project.displayInitials, ProjectAccentColor.color(for: project))
            } else {
                return nil
            }
        default:
            return nil
        }
        self.background = background
        self.isDark = isDark
    }

    /// The icon's chroma-weighted predominant color and analogous warm accent,
    /// ignoring white sticker outlines, dark ink strokes, and neutral margins.
    @MainActor
    var dominantPalette: DominantPalette? {
        WorktreeWashColorExtractor.palette(for: glyph)
    }
}

public struct WorktreeHeaderWashView: View {
    let wash: WorktreeHeaderWash
    /// Phones let the wash dissolve into the screen below the header.
    let fadesToBackground: Bool
    /// IOS-10.12: Low Power Mode throttles the GPU, so the blurred smear is
    /// left out and only the crisp watermark and gradient are drawn.
    let drawsSmear: Bool
    private let drawsWatermark: Bool
    /// Header text frames in this view's coordinates; the watermark is shaded beneath them.
    private let textFrames: [CGRect]
    /// Leading edge of the open right-hand column in band coordinates, when one is open.
    private let columnLeadingX: CGFloat?

    public init(wash: WorktreeHeaderWash, fadesToBackground: Bool = false,
                isLowPower: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled, drawsWatermark: Bool = true,
                textFrames: [CGRect] = [], columnLeadingX: CGFloat? = nil) {
        self.wash = wash
        self.textFrames = textFrames
        self.columnLeadingX = columnLeadingX
        self.fadesToBackground = fadesToBackground
        self.drawsSmear = !isLowPower
        self.drawsWatermark = drawsWatermark
    }

    public var body: some View {
        let palette = wash.dominantPalette
        GeometryReader { proxy in
            ZStack(alignment: .topLeading) {
                if drawsSmear {
                    WorktreeHeaderWashGlyph(glyph: wash.glyph, size: 420)
                        .scaleEffect(x: 2.4, y: 1, anchor: .leading)
                        .saturation(1.7)
                        .blur(radius: 44, opaque: false)
                        .opacity(palette == nil ? (wash.isDark ? 0.55 : 0.42) : (wash.isDark ? 0.20 : 0.14))
                        .frame(height: proxy.size.height)
                        // Emoji glyphs carry side bearing; pull the smear left so
                        // its color reaches the header's leading edge.
                        .offset(x: wash.glyph.hasSideBearing ? -110 : -40)
                }
                if let palette {
                    let lead = wash.isDark ? 0.34 : 0.21
                    let mid = wash.isDark ? 0.22 : 0.12
                    let trail = wash.isDark ? 0.40 : 0.25
                    let glow = wash.isDark ? 0.42 : 0.26
                    let accent = wash.isDark ? 0.22 : 0.15

                    LinearGradient(
                        stops: [
                            .init(color: palette.primary.opacity(lead), location: 0),
                            .init(color: palette.primary.opacity(mid), location: 0.48),
                            .init(color: palette.primary.opacity(trail), location: 1),
                        ],
                        startPoint: .leading, endPoint: .trailing
                    )
                    RadialGradient(
                        colors: [palette.primary.opacity(glow * 0.55), .clear],
                        center: UnitPoint(x: 0.14, y: 0.25),
                        startRadius: 0, endRadius: max(proxy.size.width * 0.42, 180)
                    )
                    RadialGradient(
                        colors: [palette.primary.opacity(glow * 0.68), palette.accent.opacity(accent), .clear],
                        center: UnitPoint(x: 0.86, y: 0.45),
                        startRadius: 0, endRadius: max(proxy.size.width * 0.40, 180)
                    )
                }
                LinearGradient(
                    colors: [
                        wash.background.opacity(palette == nil ? 0.18 : 0.06),
                        wash.background.opacity(fadesToBackground ? 1 : (palette == nil ? 0.34 : 0.10)),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
                if drawsWatermark {
                    WorktreeHeaderWatermarkCanvas(wash: wash, bandSize: proxy.size, fadesToBackground: fadesToBackground,
                                                  columnLeadingX: columnLeadingX)
                    if !textFrames.isEmpty {
                        WorktreeHeaderTextShade(frames: textFrames, color: wash.background)
                            .mask(alignment: .topLeading) {
                                WorktreeHeaderWatermarkCanvas(wash: wash, bandSize: proxy.size,
                                                              fadesToBackground: fadesToBackground,
                                                              columnLeadingX: columnLeadingX,
                                                              drawsShadow: false)
                            }
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            .clipped()
            .drawingGroup()
        }
    }
}

/// @spec LAYOUT-2.265
/// While the selected worktree has a header wash and its right-hand column is open, the application shall continue the header's predominant-color wash down the top of that column from the colours at the header's bottom edge, fading into the column's background, anchor the header watermark near the column's top-left edge so it moves as the column resizes, and carry any overhanging lower portion of the header watermark behind the column's content.
public struct WorktreeColumnWash: View {
    /// The wash has faded out by this depth, whatever the column's height.
    public static let depth: CGFloat = 420
    /// Coordinate space shared by a right-hand column and its `WorktreeColumnWash`.
    public static let coordinateSpace = "worktreeColumnWash"
    /// Vertical reach of any overhanging header watermark inside the column.
    fileprivate static let watermarkOverhangDepth: CGFloat = 180

    let textFrames: [CGRect]
    @Environment(\.worktreeHeaderWashBand) private var band
    @State private var columnLeadingX: CGFloat?

    public init(textFrames: [CGRect] = []) {
        self.textFrames = textFrames
    }

    /// How far the header band is stretched to reach `depth`. Negative: the band
    /// is mirrored about its bottom edge, so the two meet in the same colours.
    public static func stretch(bandHeight: CGFloat) -> CGFloat { bandHeight > 0 ? -depth / bandHeight : 0 }

    public var body: some View {
        Color.clear
            .frame(maxWidth: .infinity, maxHeight: Self.depth)
            .overlay(alignment: .topLeading) {
                if let band, band.size.height > 0 {
                    GeometryReader { proxy in
                        let origin = proxy.frame(in: .named(WorktreeHeaderWash.coordinateSpace)).origin
                        // Mirror from the header edge directly above this column (which may sit above a sibling tab row).
                        let seamY = origin.y + band.topExtension
                        let mirrorHeight = seamY > 0 ? min(band.size.height, seamY) : band.size.height
                        let anchorX = band.columnLeadingX ?? origin.x
                        ZStack(alignment: .topLeading) {
                            WorktreeColumnWashBackdrop(
                                wash: band.wash,
                                bandSize: band.size,
                                mirrorHeight: mirrorHeight,
                                originX: origin.x,
                                width: proxy.size.width
                            )
                            WorktreeHeaderWatermarkCanvas(wash: band.wash, bandSize: band.size, columnLeadingX: anchorX)
                                .offset(x: -origin.x, y: -seamY)
                            if !textFrames.isEmpty {
                                WorktreeHeaderTextShade(frames: textFrames, color: band.wash.background)
                                    .frame(width: proxy.size.width, height: Self.depth, alignment: .topLeading)
                                    .mask(alignment: .topLeading) {
                                        WorktreeHeaderWatermarkCanvas(wash: band.wash, bandSize: band.size,
                                                                      columnLeadingX: anchorX,
                                                                      drawsShadow: false)
                                            .offset(x: -origin.x, y: -seamY)
                                            .frame(width: proxy.size.width, height: Self.depth, alignment: .topLeading)
                                    }
                            }
                        }
                        .frame(width: proxy.size.width, height: Self.depth, alignment: .topLeading)
                    }
                    .frame(height: Self.depth)
                    .clipped()
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(WorktreeHeaderWash.coordinateSpace)).minX } action: {
                if band != nil { columnLeadingX = $0 }
            }
            .preference(key: WorktreeColumnLeadingXKey.self, value: band != nil ? columnLeadingX : nil)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Mirrored predominant-color backdrop for `WorktreeColumnWash`, isolated from
/// scrolling `textFrames` updates so the blurred wash layer does not re-render
/// when column text moves across the watermark.
private struct WorktreeColumnWashBackdrop: View, Equatable {
    let wash: WorktreeHeaderWash
    let bandSize: CGSize
    let mirrorHeight: CGFloat
    let originX: CGFloat
    let width: CGFloat

    var body: some View {
        // Composite over the header's own background inside the mask so
        // y = 0 matches the header's bottom edge pixel-for-pixel even
        // when the column behind it carries a subtle surface tint.
        wash.background
            .overlay(alignment: .topLeading) {
                WorktreeHeaderWashView(wash: wash, drawsWatermark: false)
                    .frame(width: bandSize.width, height: bandSize.height)
                    .frame(width: bandSize.width, height: mirrorHeight, alignment: .topLeading)
                    .clipped()
                    .scaleEffect(x: 1, y: WorktreeColumnWash.stretch(bandHeight: mirrorHeight), anchor: .bottom)
                    .offset(x: -originX, y: -mirrorHeight)
            }
            .frame(width: width, height: WorktreeColumnWash.depth, alignment: .topLeading)
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black.opacity(0.52), location: 0.36),
                        .init(color: .black.opacity(0.14), location: 0.72),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            )
    }
}

/// @spec LAYOUT-2.229
/// While the application draws a header watermark, it shall show the tilted icon at uniform opacity without cropping it at the header's bottom edge, extending below the header band into the terminal and right sidebar.
public struct WorktreeHeaderWatermark: View {
    private let wash: WorktreeHeaderWash
    private let fadesToBackground: Bool
    fileprivate static let tilt = Angle.degrees(-10)

    public init(wash: WorktreeHeaderWash, fadesToBackground: Bool = false) {
        self.wash = wash
        self.fadesToBackground = fadesToBackground
    }

    public var body: some View {
        GeometryReader { proxy in
            WorktreeHeaderWatermarkCanvas(wash: wash, bandSize: proxy.size, fadesToBackground: fadesToBackground)
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    fileprivate struct Geometry {
        let size: CGFloat
        let rotatedWidth: CGFloat
        let centerX: CGFloat
        let centerY: CGFloat
        let totalHeight: CGFloat
    }

    fileprivate static func layout(bandSize: CGSize, fadesToBackground: Bool, columnLeadingX: CGFloat? = nil) -> Geometry? {
        guard bandSize.width > 0, bandSize.height > 0 else { return nil }
        let inset = min(WorktreeHeaderWash.watermarkTrailingInset, bandSize.width / 3)
        let rotationScale = abs(cos(Self.tilt.radians)) + abs(sin(Self.tilt.radians))
        let maxWidth = max(0, bandSize.width - inset - 4)
        let targetSize: CGFloat = if fadesToBackground {
            min(128, bandSize.height * 0.55)
        } else if bandSize.height <= 56 {
            104
        } else {
            min(136, max(104, bandSize.height * 1.45))
        }
        let size = max(0, min(targetSize, maxWidth / rotationScale))
        guard size > 0 else { return nil }
        let rotatedWidth = size * rotationScale
        let defaultCenterX = bandSize.width - inset - rotatedWidth / 2
        let centerX: CGFloat = if let columnLeadingX {
            min(max(rotatedWidth / 2 + 4, columnLeadingX + WorktreeHeaderWash.columnWatermarkLeadingInset + rotatedWidth / 2), defaultCenterX)
        } else {
            defaultCenterX
        }
        let centerY: CGFloat = fadesToBackground ? bandSize.height * 0.42 : bandSize.height * 0.72
        let totalHeight = max(bandSize.height, ceil(centerY + rotatedWidth / 2 + 12))
        return Geometry(size: size, rotatedWidth: rotatedWidth, centerX: centerX, centerY: centerY, totalHeight: totalHeight)
    }
}

/// Renders the unclipped tilted watermark positioned in the header band's
/// coordinate space so the header slice and lower overhang meet with zero seam.
private struct WorktreeHeaderWatermarkCanvas: View {
    let wash: WorktreeHeaderWash
    let bandSize: CGSize
    var fadesToBackground: Bool = false
    var columnLeadingX: CGFloat? = nil
    var drawsShadow: Bool = true

    var body: some View {
        if let layout = WorktreeHeaderWatermark.layout(bandSize: bandSize, fadesToBackground: fadesToBackground,
                                                       columnLeadingX: columnLeadingX) {
            WorktreeHeaderWashGlyph(glyph: wash.glyph, size: wash.glyph.hasSideBearing ? layout.size * 0.85 : layout.size)
                .frame(width: layout.size, height: layout.size)
                .rotationEffect(WorktreeHeaderWatermark.tilt)
                .shadow(color: drawsShadow ? .black.opacity(wash.isDark ? 0.24 : 0.12) : .clear, radius: drawsShadow ? 6 : 0, x: 0, y: drawsShadow ? 3 : 0)
                .frame(width: layout.rotatedWidth, height: layout.rotatedWidth)
                .position(x: layout.centerX, y: layout.centerY)
                .frame(width: bandSize.width, height: layout.totalHeight, alignment: .topLeading)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// Draws the lower portion of the header watermark that extends below the
/// header band into the terminal stage below it.
private struct WorktreeHeaderWatermarkOverflow: View {
    @Environment(\.worktreeHeaderWashBand) private var band

    var body: some View {
        if let band,
           let layout = WorktreeHeaderWatermark.layout(bandSize: band.size, fadesToBackground: false,
                                                       columnLeadingX: band.columnLeadingX) {
            let overflowHeight = max(0, layout.totalHeight - band.size.height)
            if overflowHeight > 0 {
                GeometryReader { proxy in
                    let origin = proxy.frame(in: .named(WorktreeHeaderWash.coordinateSpace)).origin
                    // Skip any top tab row inside this surface that already drew its own slice.
                    let cutY = max(0, band.size.height - band.topExtension - origin.y)
                    WorktreeHeaderWatermarkCanvas(wash: band.wash, bandSize: band.size,
                                                  columnLeadingX: band.columnLeadingX)
                        .offset(x: -origin.x, y: -band.size.height)
                        .frame(width: proxy.size.width, height: overflowHeight, alignment: .topLeading)
                        .clipped()
                        .offset(y: cutY)
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
    }
}

/// @spec LAYOUT-2.244
/// While header or right-column text overlaps the header watermark, the application shall shade the watermark beneath that text, leaving the rest of the watermark and the surface outside it unshaded.
/// Soft patches under overlapping text; the caller masks them to the watermark.
private struct WorktreeHeaderTextShade: View {
    let frames: [CGRect]
    let color: Color

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(frames.enumerated()), id: \.offset) { _, frame in
                let paddedWidth = frame.width + 16
                let paddedHeight = frame.height + 6
                RoundedRectangle(cornerRadius: min(10, paddedHeight / 2), style: .continuous)
                    .fill(color.opacity(0.88))
                    .frame(width: paddedWidth, height: paddedHeight)
                    .offset(x: frame.minX - 8, y: frame.minY - 3)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .blur(radius: 4)
    }
}

extension WorktreeHeaderWash.Glyph {
    var hasSideBearing: Bool {
        if case .emoji = self { return true }
        return false
    }
}

/// One copy of the identity glyph at a given visual size.
private struct WorktreeHeaderWashGlyph: View {
    let glyph: WorktreeHeaderWash.Glyph
    let size: CGFloat

    var body: some View {
        switch glyph {
        case .emoji(let emoji):
            Text(emoji).font(.system(size: size)).fixedSize()
        case .image(let data):
            if let image = PlatformImage.decode(data) {
                image.resizable().scaledToFit()
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.18))
            }
        case .drawing(let data):
            if let image = DrawingImage.decode(data) {
                image.resizable().scaledToFit().frame(width: size, height: size)
            }
        case .initials(let initials, let accent):
            Text(initials).font(.system(size: size * 0.62, weight: .bold)).foregroundStyle(accent)
                .frame(width: size, height: size)
                .background(accent.opacity(0.35), in: RoundedRectangle(cornerRadius: size * 0.18))
                .fixedSize()
        }
    }
}

enum PlatformImage {
    static func decode(_ data: Data) -> Image? { ProjectIconImage.image(data) }
}

extension WorktreeHeaderWash {
    /// How far the watermark sits in from the band's trailing edge.
    #if os(macOS)
    public static let watermarkTrailingInset: CGFloat = 150
    #else
    public static let watermarkTrailingInset: CGFloat = 12
    #endif

    /// Inset from the right-hand column's leading edge when anchored to an open column.
    public static let columnWatermarkLeadingInset: CGFloat = 18

    /// Header surfaces draw slices of one band in this coordinate space, so
    /// the header and every top-row tab header line up seamlessly.
    public static let coordinateSpace = "worktreeHeaderWash"
}

/// One wash shared by several header surfaces.
public struct WorktreeHeaderWashBand: Equatable {
    public let wash: WorktreeHeaderWash
    public let size: CGSize
    /// Space above the coordinate origin the band also covers, such as a
    /// navigation bar the header extends beneath.
    public let topExtension: CGFloat
    /// Frames of header and right-column text in the band's coordinate space.
    public var textFrames: [CGRect] = []
    /// Leading X of the open right-hand column in the band's coordinate space.
    public var columnLeadingX: CGFloat? = nil

    public init(wash: WorktreeHeaderWash, size: CGSize, topExtension: CGFloat = 0) {
        self.wash = wash
        self.size = size
        self.topExtension = topExtension
    }
}

private struct WorktreeHeaderWashBandKey: EnvironmentKey {
    static let defaultValue: WorktreeHeaderWashBand? = nil
}

extension EnvironmentValues {
    public var worktreeHeaderWashBand: WorktreeHeaderWashBand? {
        get { self[WorktreeHeaderWashBandKey.self] }
        set { self[WorktreeHeaderWashBandKey.self] = newValue }
    }
}

/// Header text frames reported to the band provider.
private struct WorktreeHeaderTextFramesKey: PreferenceKey {
    static let defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value += nextValue() }
}

/// Right-column text frames kept local to the column so scrolling never dirties
/// or ghost-shades the header band above it.
private struct WorktreeColumnTextFramesKey: PreferenceKey {
    static let defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value += nextValue() }
}

private enum WorktreeWashTextScope: Equatable {
    case none, header, column
}

private struct WorktreeWashTextScopeKey: EnvironmentKey {
    static let defaultValue: WorktreeWashTextScope = .none
}

private extension EnvironmentValues {
    var worktreeWashTextScope: WorktreeWashTextScope {
        get { self[WorktreeWashTextScopeKey.self] }
        set { self[WorktreeWashTextScopeKey.self] = newValue }
    }
}

/// Open right-hand column leading X reported to the band provider.
private struct WorktreeColumnLeadingXKey: PreferenceKey {
    static let defaultValue: CGFloat? = nil
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) {
        if let next = nextValue() { value = next }
    }
}

extension View {
    /// Provides one header wash band to the surfaces below, measured in the
    /// band's coordinate space, with the header text frames it shades.
    public func worktreeHeaderWashBand(_ band: WorktreeHeaderWashBand?) -> some View {
        modifier(WorktreeHeaderWashBandProvider(band: band))
    }

    /// Marks text so any overlapping header or column watermark shades beneath it.
    public func worktreeHeaderWashText() -> some View {
        modifier(WorktreeHeaderWashTextFrame())
    }

    /// Overlays this surface's slice of the header band. Surfaces outside the
    /// band, such as tab headers of lower split panes, draw nothing.
    public func worktreeHeaderWash() -> some View {
        overlay { WorktreeHeaderWashSlice() }
    }

    /// Continues the header wash and overhanging watermark behind a right-hand
    /// column, scoping `.worktreeHeaderWashText()` frames locally so scrolling
    /// column text shades only the column overhang and never touches the header.
    public func worktreeColumnWash() -> some View {
        modifier(WorktreeColumnWashModifier())
    }

    /// Overlays the unclipped lower portion of the header watermark that extends
    /// past the bottom of the header band into the content below.
    public func worktreeHeaderWatermarkOverflow() -> some View {
        overlay(alignment: .top) { WorktreeHeaderWatermarkOverflow() }
    }
}

/// Extracts and caches a worktree glyph's chroma-weighted predominant color
/// and analogous accent in OKLCH space so the header and sidebar wash carry
/// the icon's signature hue rather than a white-outline/ink gray blur.
@MainActor
private enum WorktreeWashColorExtractor {
    private final class CachedPalette: NSObject {
        let palette: WorktreeHeaderWash.DominantPalette?
        init(_ palette: WorktreeHeaderWash.DominantPalette?) { self.palette = palette }
    }

    /// Keyed weakly by `ProjectIconImage`'s already-deduplicated platform image,
    /// avoiding duplicate PNG buffer retention and O(N) byte comparisons.
    private static let imageCache = NSMapTable<ProjectIconImage.Platform, CachedPalette>.weakToStrongObjects()

    private static let emojiCache: NSCache<NSString, CachedPalette> = {
        let cache = NSCache<NSString, CachedPalette>()
        cache.countLimit = 128
        return cache
    }()

    static func palette(for glyph: WorktreeHeaderWash.Glyph) -> WorktreeHeaderWash.DominantPalette? {
        switch glyph {
        case .drawing(let data), .image(let data):
            guard let platform = ProjectIconImage.platformImage(data) else { return nil }
            if let hit = imageCache.object(forKey: platform) { return hit.palette }
            let computed = cgImage(from: platform).flatMap { image in
                dominantHue { context, side in
                    context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
                }
            }.map(palette(hue:))
            imageCache.setObject(CachedPalette(computed), forKey: platform)
            return computed
        case .emoji(let emoji):
            let key = emoji as NSString
            if let hit = emojiCache.object(forKey: key) { return hit.palette }
            let computed = dominantHue { context, side in
                drawEmoji(emoji, in: context, side: side)
            }.map(palette(hue:))
            emojiCache.setObject(CachedPalette(computed), forKey: key)
            return computed
        case .initials(_, let accent):
            return sRGB(of: accent)
                .flatMap { OKLCHColor.hue(red: $0.0, green: $0.1, blue: $0.2) }
                .map(palette(hue:))
        }
    }

    private static func cgImage(from platform: ProjectIconImage.Platform) -> CGImage? {
        #if canImport(AppKit)
        platform.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #elseif canImport(UIKit)
        platform.cgImage
        #endif
    }

    private static func drawEmoji(_ emoji: String, in context: CGContext, side: Int) {
        #if canImport(AppKit)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        let attr = NSAttributedString(string: emoji, attributes: [.font: NSFont.systemFont(ofSize: 24)])
        let size = attr.size()
        attr.draw(at: NSPoint(x: (CGFloat(side) - size.width) / 2, y: (CGFloat(side) - size.height) / 2))
        NSGraphicsContext.restoreGraphicsState()
        #elseif canImport(UIKit)
        UIGraphicsPushContext(context)
        context.translateBy(x: 0, y: CGFloat(side))
        context.scaleBy(x: 1, y: -1)
        let attr = NSAttributedString(string: emoji, attributes: [.font: UIFont.systemFont(ofSize: 24)])
        let size = attr.size()
        attr.draw(at: CGPoint(x: (CGFloat(side) - size.width) / 2, y: (CGFloat(side) - size.height) / 2))
        UIGraphicsPopContext()
        #endif
    }

    private static func sRGB(of color: Color) -> (Double, Double, Double)? {
        #if canImport(AppKit)
        guard let c = NSColor(color).usingColorSpace(.sRGB) else { return nil }
        return (Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent))
        #elseif canImport(UIKit)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        return (Double(r), Double(g), Double(b))
        #endif
    }

    private static func dominantHue(_ draw: (CGContext, Int) -> Void) -> Double? {
        let side = 32
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        let drew = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            draw(context, side)
            return true
        }
        guard drew else { return nil }
        return OKLCHColor.dominantHue(premultipliedRGBA: bytes, minAlpha: 65, weightByChroma: true, minResultantChroma: 0.02)
    }

    private static func palette(hue: Double) -> WorktreeHeaderWash.DominantPalette {
        let accentHue = (hue + 40).truncatingRemainder(dividingBy: 360)
        let primary = OKLCHColor.sRGB(lightness: 0.62, chroma: 0.16, hue: hue)
        let accent = OKLCHColor.sRGB(lightness: 0.72, chroma: 0.15, hue: accentHue)
        return .init(
            primary: Color(.sRGB, red: primary.red, green: primary.green, blue: primary.blue, opacity: 1),
            accent: Color(.sRGB, red: accent.red, green: accent.green, blue: accent.blue, opacity: 1)
        )
    }
}

private struct WorktreeHeaderWashBandProvider: ViewModifier {
    let band: WorktreeHeaderWashBand?
    @State private var textFrames: [CGRect] = []
    @State private var columnLeadingX: CGFloat?

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(WorktreeHeaderTextFramesKey.self) {
                guard band != nil else { return }
                textFrames = $0
            }
            .onPreferenceChange(WorktreeColumnLeadingXKey.self) {
                guard band != nil else { return }
                columnLeadingX = $0
            }
            .coordinateSpace(name: WorktreeHeaderWash.coordinateSpace)
            .environment(\.worktreeWashTextScope, band == nil ? .none : .header)
            .environment(\.worktreeHeaderWashBand, band.map {
                var band = $0
                band.textFrames = textFrames
                band.columnLeadingX = columnLeadingX
                return band
            })
    }
}

private struct WorktreeColumnWashModifier: ViewModifier {
    @Environment(\.worktreeHeaderWashBand) private var band
    @State private var textFrames: [CGRect] = []

    func body(content: Content) -> some View {
        content
            .environment(\.worktreeWashTextScope, band == nil ? .none : .column)
            .coordinateSpace(name: WorktreeColumnWash.coordinateSpace)
            .onPreferenceChange(WorktreeColumnTextFramesKey.self) {
                guard band != nil else { return }
                textFrames = $0
            }
            .background(alignment: .top) { WorktreeColumnWash(textFrames: textFrames) }
    }
}

private struct WorktreeHeaderWashTextFrame: ViewModifier {
    @Environment(\.worktreeWashTextScope) private var scope
    @State private var frame: CGRect?

    func body(content: Content) -> some View {
        switch scope {
        case .none:
            content
        case .header:
            content
                .onGeometryChange(for: CGRect.self) {
                    $0.frame(in: .named(WorktreeHeaderWash.coordinateSpace))
                } action: { frame = $0 }
                .preference(key: WorktreeHeaderTextFramesKey.self, value: frame.map { [$0] } ?? [])
        case .column:
            content
                .onGeometryChange(for: CGRect?.self) { proxy in
                    let raw = proxy.frame(in: .named(WorktreeColumnWash.coordinateSpace))
                    // Clip to the column's top overhang zone (y >= 0) so scrolled-off
                    // or far-below rows return nil and stop triggering preference updates.
                    let clipped = raw.intersection(
                        CGRect(x: -1000, y: 0, width: 10000, height: WorktreeColumnWash.watermarkOverhangDepth)
                    )
                    return clipped.isNull || clipped.isEmpty ? nil : clipped
                } action: { frame = $0 }
                .preference(key: WorktreeColumnTextFramesKey.self, value: frame.map { [$0] } ?? [])
        }
    }
}

private struct WorktreeHeaderWashSlice: View {
    @Environment(\.worktreeHeaderWashBand) private var band

    var body: some View {
        if let band {
            GeometryReader { proxy in
                let origin = proxy.frame(in: .named(WorktreeHeaderWash.coordinateSpace)).origin
                if origin.y < band.size.height - band.topExtension {
                    WorktreeHeaderWashView(
                        wash: band.wash,
                        textFrames: band.textFrames.map { $0.offsetBy(dx: 0, dy: band.topExtension) },
                        columnLeadingX: band.columnLeadingX
                    )
                        .frame(width: band.size.width, height: band.size.height)
                        .offset(x: -origin.x, y: -origin.y - band.topExtension)
                }
            }
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}
