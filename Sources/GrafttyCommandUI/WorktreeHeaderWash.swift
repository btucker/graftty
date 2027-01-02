#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
import GrafttyProtocol
import Observation
import os
import SwiftUI

/// Pixel-quantization helpers used to suppress sub-pixel floating-point layout
/// jitter in wash geometry observers.
public enum WorktreeWashGeometry {
    public static func quantize(_ value: CGFloat) -> CGFloat {
        value.isFinite ? (value * 2).rounded() / 2 : 0
    }

    fileprivate static func quantize(_ point: CGPoint) -> CGPoint {
        CGPoint(x: quantize(point.x), y: quantize(point.y))
    }

    fileprivate static func quantize(_ size: CGSize) -> CGSize {
        CGSize(width: quantize(size.width), height: quantize(size.height))
    }

    fileprivate static func quantize(_ rect: CGRect) -> CGRect {
        CGRect(origin: quantize(rect.origin), size: quantize(rect.size))
    }
}

/// Caches image decodability keyed by `(revision, byteCount)` so repeated
/// `WorktreeHeaderWash.init` calls during `MainWindow.body` validate in O(1)
/// without decoding or hashing bytes, while corrupt data still falls back cleanly.
private enum WorktreeWashIconValidationCache {
    private struct Key: Hashable {
        let revision: String
        let byteCount: Int
    }

    private static let lock = OSAllocatedUnfairLock<[Key: Bool]>(initialState: [:])
    private static let maxEntries = 256

    static func isValidImage(_ data: Data, revision: String?, maxBytes: Int) -> Bool {
        guard !data.isEmpty, data.count <= maxBytes else { return false }
        if let revision, !revision.isEmpty {
            let key = Key(revision: revision, byteCount: data.count)
            if let cached = lock.withLock({ $0[key] }) {
                return cached
            }
            let valid = PlatformImage.decode(data) != nil
            lock.withLock { cache in
                if cache.count >= maxEntries { cache.removeAll(keepingCapacity: true) }
                cache[key] = valid
            }
            return valid
        }
        return PlatformImage.decode(data) != nil
    }
}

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

    private enum GlyphKey: Equatable {
        case emoji(String)
        case drawingRevision(String, Int)
        case drawingData(Data)
        case imageRevision(String, Int)
        case imageData(Data)
        case initials(String, Color)
    }

    struct DominantPalette: Equatable {
        let primary: Color
        let accent: Color
    }

    public let glyph: Glyph
    public let background: Color
    public let isDark: Bool
    private let glyphKey: GlyphKey

    public static func == (lhs: WorktreeHeaderWash, rhs: WorktreeHeaderWash) -> Bool {
        lhs.glyphKey == rhs.glyphKey && lhs.background == rhs.background && lhs.isDark == rhs.isDark
    }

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
            glyphKey = .emoji(emoji)
        case .drawing(let revision, let emoji):
            if let iconData, WorktreeWashIconValidationCache.isValidImage(
                iconData, revision: revision, maxBytes: WorktreeDrawingCache.maxBytes
            ) {
                glyph = .drawing(iconData)
                glyphKey = revision.isEmpty
                    ? .drawingData(iconData)
                    : .drawingRevision(revision, iconData.count)
            } else if let emoji, !emoji.isEmpty {
                glyph = .emoji(emoji)
                glyphKey = .emoji(emoji)
            } else {
                return nil
            }
        case .project:
            let revision = project?.iconRevision
            if let iconData, WorktreeWashIconValidationCache.isValidImage(
                iconData, revision: revision, maxBytes: 65536
            ) {
                glyph = .image(iconData)
                if let revision, !revision.isEmpty {
                    glyphKey = .imageRevision(revision, iconData.count)
                } else {
                    glyphKey = .imageData(iconData)
                }
            } else if let project {
                let initials = project.displayInitials
                let accent = ProjectAccentColor.color(for: project)
                glyph = .initials(initials, accent)
                glyphKey = .initials(initials, accent)
            } else {
                return nil
            }
        default:
            return nil
        }
        self.background = background
        self.isDark = isDark
    }

    /// Reuse the cached header palette when tinting a smaller surface.
    @MainActor public var primaryColor: Color? { dominantPalette?.primary }

    /// The icon's chroma-weighted predominant color and analogous warm accent,
    /// ignoring white sticker outlines, dark ink strokes, and neutral margins.
    @MainActor
    var dominantPalette: DominantPalette? {
        WorktreeWashColorExtractor.palette(for: glyph)
    }
}

public struct WorktreeHeaderWashView: View, Equatable {
    let wash: WorktreeHeaderWash
    /// Explicit size supplied by callers that already know the band size,
    /// avoiding an inner `GeometryReader`. When `nil`, the view measures itself.
    let size: CGSize?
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
    /// Leading edge of the header's trailing controls in band coordinates, when the header reports them.
    private let controlsLeadingX: CGFloat?

    public init(wash: WorktreeHeaderWash, size: CGSize? = nil, fadesToBackground: Bool = false,
                isLowPower: Bool = ProcessInfo.processInfo.isLowPowerModeEnabled, drawsWatermark: Bool = true,
                textFrames: [CGRect] = [], columnLeadingX: CGFloat? = nil, controlsLeadingX: CGFloat? = nil) {
        self.wash = wash
        self.size = size
        self.textFrames = textFrames
        self.columnLeadingX = columnLeadingX
        self.controlsLeadingX = controlsLeadingX
        self.fadesToBackground = fadesToBackground
        self.drawsSmear = !isLowPower
        self.drawsWatermark = drawsWatermark
    }

    public var body: some View {
        if let size {
            content(size: size)
        } else {
            QuantizedSizeReader { measuredSize in
                content(size: measuredSize)
            }
        }
    }

    private func content(size: CGSize) -> some View {
        WorktreeHeaderWashContent(
            wash: wash,
            size: size,
            fadesToBackground: fadesToBackground,
            drawsSmear: drawsSmear,
            drawsWatermark: drawsWatermark,
            textFrames: textFrames,
            columnLeadingX: columnLeadingX,
            controlsLeadingX: controlsLeadingX
        )
        .equatable()
    }
}

/// Measures a container's pixel-quantized size via `onGeometryChange` without
/// inserting a `GeometryReader`, rendering `content` once non-empty.
private struct QuantizedSizeReader<Content: View>: View {
    @ViewBuilder let content: (CGSize) -> Content
    @State private var measuredSize: CGSize = .zero

    var body: some View {
        Color.clear
            .onGeometryChange(for: CGSize.self) {
                WorktreeWashGeometry.quantize($0.size)
            } action: { measuredSize = $0 }
            .overlay(alignment: .topLeading) {
                if measuredSize.width > 0 && measuredSize.height > 0 {
                    content(measuredSize)
                }
            }
    }
}

/// Pixel-quantized origin and width of a view inside `WorktreeHeaderWash.coordinateSpace`.
private struct BandFramePlacement: Equatable {
    let origin: CGPoint
    let width: CGFloat

    init(in proxy: GeometryProxy) {
        let frame = proxy.frame(in: .named(WorktreeHeaderWash.coordinateSpace))
        origin = WorktreeWashGeometry.quantize(frame.origin)
        width = WorktreeWashGeometry.quantize(frame.width)
    }
}

private struct WorktreeHeaderWashContent: View, Equatable {
    let wash: WorktreeHeaderWash
    let size: CGSize
    let fadesToBackground: Bool
    let drawsSmear: Bool
    let drawsWatermark: Bool
    let textFrames: [CGRect]
    let columnLeadingX: CGFloat?
    let controlsLeadingX: CGFloat?

    var body: some View {
        if size.width > 0 && size.height > 0 {
            let palette = wash.dominantPalette
            ZStack(alignment: .topLeading) {
                if drawsSmear {
                    WorktreeHeaderWashGlyph(glyph: wash.glyph, size: 420)
                        .scaleEffect(x: 2.4, y: 1, anchor: .leading)
                        .saturation(1.7)
                        .blur(radius: 44, opaque: false)
                        .opacity(palette == nil ? (wash.isDark ? 0.55 : 0.42) : (wash.isDark ? 0.20 : 0.14))
                        .frame(height: size.height)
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
                        startRadius: 0, endRadius: max(size.width * 0.42, 180)
                    )
                    RadialGradient(
                        colors: [palette.primary.opacity(glow * 0.68), palette.accent.opacity(accent), .clear],
                        center: UnitPoint(x: 0.86, y: 0.45),
                        startRadius: 0, endRadius: max(size.width * 0.40, 180)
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
                    WorktreeHeaderWatermarkCanvas(wash: wash, bandSize: size, fadesToBackground: fadesToBackground,
                                                  columnLeadingX: columnLeadingX, controlsLeadingX: controlsLeadingX)
                        .equatable()
                    if !textFrames.isEmpty {
                        WorktreeHeaderTextShade(frames: textFrames, color: wash.background)
                            .equatable()
                            .mask(alignment: .topLeading) {
                                WorktreeHeaderWatermarkCanvas(wash: wash, bandSize: size,
                                                              fadesToBackground: fadesToBackground,
                                                              columnLeadingX: columnLeadingX,
                                                              controlsLeadingX: controlsLeadingX,
                                                              isMask: true)
                                    .equatable()
                            }
                    }
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .clipped()
            .drawingGroup()
        } else {
            Color.clear
                .frame(width: max(0, size.width), height: max(0, size.height))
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
                    WorktreeColumnWashBody(band: band, explicitTextFrames: textFrames)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Mounted inside `if let band` so each appearance gets a fresh registration ID
/// and placement state that cannot collide with deferred `.onDisappear` cleanup.
private struct WorktreeColumnWashBody: View {
    let band: WorktreeHeaderWashBand
    let explicitTextFrames: [CGRect]
    @Environment(\.worktreeWashBandTracker) private var bandTracker
    @State private var placement: BandFramePlacement?
    @State private var columnID = UUID()
    @State private var registeredTracker: WorktreeWashBandTracker?

    var body: some View {
        Color.clear
            .frame(height: WorktreeColumnWash.depth)
            .onGeometryChange(for: BandFramePlacement.self) {
                BandFramePlacement(in: $0)
            } action: { newPlacement in
                placement = newPlacement
                syncLeadingX(placement: newPlacement, tracker: bandTracker)
            }
            .onChange(of: bandTracker) { _, newTracker in
                syncLeadingX(placement: placement, tracker: newTracker)
            }
            .onDisappear {
                registeredTracker?.updateColumnLeadingX(id: columnID, x: nil)
                registeredTracker = nil
            }
            .overlay(alignment: .topLeading) {
                if let placement, placement.width > 0 {
                    let origin = placement.origin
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
                            width: placement.width
                        )
                        .equatable()
                        WorktreeHeaderWatermarkCanvas(wash: band.wash, bandSize: band.size, columnLeadingX: anchorX,
                                                      controlsLeadingX: band.controlsLeadingX)
                            .equatable()
                            .offset(x: -origin.x, y: -seamY)
                        WorktreeColumnWatermarkTextShade(
                            band: band,
                            origin: origin,
                            seamY: seamY,
                            anchorX: anchorX,
                            width: placement.width,
                            explicitTextFrames: explicitTextFrames
                        )
                    }
                    .frame(width: placement.width, height: WorktreeColumnWash.depth, alignment: .topLeading)
                }
            }
            .clipped()
    }

    private func syncLeadingX(placement: BandFramePlacement?, tracker: WorktreeWashBandTracker?) {
        if registeredTracker !== tracker {
            registeredTracker?.updateColumnLeadingX(id: columnID, x: nil)
            registeredTracker = tracker
        }
        let reportedX = placement.flatMap { $0.width > 0 ? $0.origin.x : nil }
        tracker?.updateColumnLeadingX(id: columnID, x: reportedX)
    }
}

/// Isolated leaf reader of `worktreeColumnTextTracker.textFrames` so right-column
/// scroll updates invalidate only the watermark shade mask, never the column
/// modifier or mirrored backdrop.
private struct WorktreeColumnWatermarkTextShade: View {
    let band: WorktreeHeaderWashBand
    let origin: CGPoint
    let seamY: CGFloat
    let anchorX: CGFloat
    let width: CGFloat
    let explicitTextFrames: [CGRect]
    @Environment(\.worktreeColumnTextTracker) private var columnTracker

    var body: some View {
        let frames = explicitTextFrames.isEmpty ? (columnTracker?.textFrames ?? []) : explicitTextFrames
        if !frames.isEmpty {
            WorktreeHeaderTextShade(frames: frames, color: band.wash.background)
                .equatable()
                .frame(width: width, height: WorktreeColumnWash.depth, alignment: .topLeading)
                .mask(alignment: .topLeading) {
                    WorktreeHeaderWatermarkCanvas(wash: band.wash, bandSize: band.size,
                                                  columnLeadingX: anchorX,
                                                  controlsLeadingX: band.controlsLeadingX,
                                                  isMask: true)
                        .equatable()
                        .offset(x: -origin.x, y: -seamY)
                        .frame(width: width, height: WorktreeColumnWash.depth, alignment: .topLeading)
                }
        }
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
                WorktreeHeaderWashView(wash: wash, size: bandSize, drawsWatermark: false)
                    .equatable()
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
        QuantizedSizeReader { bandSize in
            WorktreeHeaderWatermarkCanvas(wash: wash, bandSize: bandSize, fadesToBackground: fadesToBackground)
                .equatable()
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

    fileprivate static func layout(bandSize: CGSize, fadesToBackground: Bool, columnLeadingX: CGFloat? = nil,
                                   controlsLeadingX: CGFloat? = nil) -> Geometry? {
        guard bandSize.width > 0, bandSize.height > 0 else { return nil }
        var inset = min(WorktreeHeaderWash.watermarkTrailingInset, bandSize.width / 3)
        let rotationScale = abs(cos(Self.tilt.radians)) + abs(sin(Self.tilt.radians))
        let targetSize: CGFloat = if fadesToBackground {
            min(128, bandSize.height * 0.55)
        } else if bandSize.height <= 56 {
            104
        } else {
            min(136, max(104, bandSize.height * 1.45))
        }
        if let controlsLeadingX {
            // End before the controls while the whole watermark fits to their left.
            let besideControls = bandSize.width - controlsLeadingX + WorktreeHeaderWash.controlsWatermarkGap
            inset = min(besideControls, max(inset, bandSize.width - targetSize * rotationScale - 4))
        }
        let maxWidth = max(0, bandSize.width - inset - 4)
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
private struct WorktreeHeaderWatermarkCanvas: View, Equatable {
    let wash: WorktreeHeaderWash
    let bandSize: CGSize
    var fadesToBackground: Bool = false
    var columnLeadingX: CGFloat? = nil
    var controlsLeadingX: CGFloat? = nil
    /// Fills the initials' translucent tile, so what this masks hides all of it.
    var isMask: Bool = false

    var body: some View {
        if let layout = WorktreeHeaderWatermark.layout(bandSize: bandSize, fadesToBackground: fadesToBackground,
                                                       columnLeadingX: columnLeadingX, controlsLeadingX: controlsLeadingX) {
            WorktreeHeaderWashGlyph(glyph: wash.glyph, size: wash.glyph.hasSideBearing ? layout.size * 0.85 : layout.size, fillsTile: isMask)
                .frame(width: layout.size, height: layout.size)
                .rotationEffect(WorktreeHeaderWatermark.tilt)
                .shadow(color: isMask ? .clear : .black.opacity(wash.isDark ? 0.24 : 0.12), radius: isMask ? 0 : 6, x: 0, y: isMask ? 0 : 3)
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
                                                       columnLeadingX: band.columnLeadingX,
                                                       controlsLeadingX: band.controlsLeadingX) {
            let overflowHeight = max(0, layout.totalHeight - band.size.height)
            if overflowHeight > 0 {
                WorktreeHeaderWatermarkOverflowBody(band: band, overflowHeight: overflowHeight)
            }
        }
    }
}

private struct WorktreeHeaderWatermarkOverflowBody: View {
    let band: WorktreeHeaderWashBand
    let overflowHeight: CGFloat
    @State private var placement: BandFramePlacement?

    var body: some View {
        Color.clear
            .onGeometryChange(for: BandFramePlacement.self) {
                BandFramePlacement(in: $0)
            } action: { placement = $0 }
            .overlay(alignment: .topLeading) {
                if let placement, placement.width > 0 {
                    let origin = placement.origin
                    // Below any top tab row inside this surface that already drew its own slice, and
                    // above the top of a surface that starts under another row, such as the terminal bar.
                    let cutY = band.size.height - band.topExtension - origin.y
                    if cutY + overflowHeight > 0 {
                        WorktreeHeaderWatermarkCanvas(wash: band.wash, bandSize: band.size,
                                                      columnLeadingX: band.columnLeadingX,
                                                      controlsLeadingX: band.controlsLeadingX)
                            .equatable()
                            .offset(x: -origin.x, y: -band.size.height)
                            .frame(width: placement.width, height: overflowHeight, alignment: .topLeading)
                            .clipped()
                            .offset(y: cutY)
                    }
                }
            }
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// @spec LAYOUT-2.244
/// While header or right-column text overlaps the header watermark, the application shall shade the watermark beneath the whole of that text to nearly the background color, whatever the opacity of the watermark, leaving the rest of the watermark and the surface outside it unshaded.
/// Soft patches under overlapping text; the caller masks them to the watermark.
private struct WorktreeHeaderTextShade: View, Equatable {
    let frames: [CGRect]
    let color: Color

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(frames.enumerated()), id: \.offset) { _, frame in
                // The blur softens this edge, so the padding keeps it clear of the text.
                let paddedWidth = frame.width + 24
                let paddedHeight = frame.height + 18
                RoundedRectangle(cornerRadius: min(10, paddedHeight / 2), style: .continuous)
                    .fill(color.opacity(0.97))
                    .frame(width: paddedWidth, height: paddedHeight)
                    .offset(x: frame.minX - 12, y: frame.minY - 9)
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
    var fillsTile = false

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
                .background(accent.opacity(fillsTile ? 1 : 0.35), in: RoundedRectangle(cornerRadius: size * 0.18))
                .fixedSize()
        }
    }
}

enum PlatformImage {
    static func decode(_ data: Data) -> Image? { ProjectIconImage.image(data) }
}

extension WorktreeHeaderWash {
    /// How far the watermark sits in from the band's trailing edge, unless
    /// the header reports its trailing controls.
    #if os(macOS)
    public static let watermarkTrailingInset: CGFloat = 150
    #else
    public static let watermarkTrailingInset: CGFloat = 12
    #endif

    /// Space between the watermark and the header's trailing controls.
    static let controlsWatermarkGap: CGFloat = 12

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
    /// Leading X of the header's trailing controls in the band's coordinate space.
    public var controlsLeadingX: CGFloat? = nil

    public init(wash: WorktreeHeaderWash, size: CGSize, topExtension: CGFloat = 0) {
        self.wash = wash
        self.size = size
        self.topExtension = topExtension
    }
}

private struct WorktreeHeaderWashBandKey: EnvironmentKey {
    static let defaultValue: WorktreeHeaderWashBand? = nil
}

private struct WorktreeHeaderWashSliceOriginKey: EnvironmentKey {
    static let defaultValue: CGPoint? = nil
}

/// Tracks top-row wash slices inside a detail container without using a
/// `PreferenceKey` combiner across the detail subtree. Only `tabRowHeight` is
/// observed, so moving lower split-pane headers never invalidates observers.
@Observable
@MainActor
public final class WorktreeHeaderTopRowTracker: Equatable {
    private struct Entry: Equatable {
        let minY: CGFloat
        let height: CGFloat
    }

    public private(set) var tabRowHeight: CGFloat = 0
    @ObservationIgnored private var headerHeight: CGFloat = 0
    @ObservationIgnored private var entries: [UUID: Entry] = [:]

    public init() {}

    public nonisolated static func == (lhs: WorktreeHeaderTopRowTracker, rhs: WorktreeHeaderTopRowTracker) -> Bool {
        lhs === rhs
    }

    public func updateHeaderHeight(_ height: CGFloat) {
        guard headerHeight != height else { return }
        headerHeight = height
        recompute()
    }

    func update(id: UUID, minY: CGFloat, height: CGFloat) {
        let entry = Entry(minY: minY, height: height)
        guard entries[id] != entry else { return }
        entries[id] = entry
        recompute()
    }

    func remove(id: UUID) {
        guard entries.removeValue(forKey: id) != nil else { return }
        recompute()
    }

    private func recompute() {
        var next: CGFloat = 0
        if headerHeight > 0 {
            for entry in entries.values where abs(entry.minY - headerHeight) <= 1 {
                if entry.height > next { next = entry.height }
            }
        }
        if tabRowHeight != next { tabRowHeight = next }
    }
}

private struct WorktreeHeaderTopRowTrackerKey: EnvironmentKey {
    static let defaultValue: WorktreeHeaderTopRowTracker? = nil
}

extension EnvironmentValues {
    public var worktreeHeaderWashBand: WorktreeHeaderWashBand? {
        get { self[WorktreeHeaderWashBandKey.self] }
        set { self[WorktreeHeaderWashBandKey.self] = newValue }
    }

    /// When non-nil, `worktreeHeaderWash()` slices inside this subtree use this
    /// known origin directly instead of measuring `frame(in:)`.
    public var worktreeHeaderWashSliceOrigin: CGPoint? {
        get { self[WorktreeHeaderWashSliceOriginKey.self] }
        set { self[WorktreeHeaderWashSliceOriginKey.self] = newValue }
    }

    /// Optional tracker populated by top-row `worktreeHeaderWash()` slices so
    /// `MainWindowDetailLayout` can size the band without a `PreferenceKey`.
    public var worktreeHeaderTopRowTracker: WorktreeHeaderTopRowTracker? {
        get { self[WorktreeHeaderTopRowTrackerKey.self] }
        set { self[WorktreeHeaderTopRowTrackerKey.self] = newValue }
    }
}

/// Shared deterministic text-frame registry backing both band and column trackers.
private struct TextFrameRegistry {
    private var framesByID: [UUID: CGRect] = [:]

    mutating func update(id: UUID, rect: CGRect?) -> [CGRect]? {
        guard framesByID[id] != rect else { return nil }
        if let rect {
            framesByID[id] = rect
        } else {
            framesByID.removeValue(forKey: id)
        }
        switch framesByID.count {
        case 0:
            return []
        case 1:
            return Array(framesByID.values)
        default:
            return framesByID.values.sorted {
                if $0.minY != $1.minY { return $0.minY < $1.minY }
                if $0.minX != $1.minX { return $0.minX < $1.minX }
                if $0.width != $1.width { return $0.width < $1.width }
                return $0.height < $1.height
            }
        }
    }
}

@MainActor
private protocol WorktreeTextFrameSink: AnyObject {
    func updateTextFrame(id: UUID, rect: CGRect?)
}

/// Collects header text frames and right-column leading X without any
/// `PreferenceKey` combiner graph across the detail subtree.
@Observable
@MainActor
private final class WorktreeWashBandTracker: WorktreeTextFrameSink, Equatable {
    var textFrames: [CGRect] = []
    var columnLeadingX: CGFloat? = nil
    var controlsLeadingX: CGFloat? = nil
    @ObservationIgnored private var registry = TextFrameRegistry()
    @ObservationIgnored private var columnOriginsByID: [UUID: CGFloat] = [:]
    @ObservationIgnored private var controlOriginsByID: [UUID: CGFloat] = [:]

    nonisolated static func == (lhs: WorktreeWashBandTracker, rhs: WorktreeWashBandTracker) -> Bool {
        lhs === rhs
    }

    func updateTextFrame(id: UUID, rect: CGRect?) {
        guard let next = registry.update(id: id, rect: rect), textFrames != next else { return }
        textFrames = next
    }

    func updateColumnLeadingX(id: UUID, x: CGFloat?) {
        guard columnOriginsByID[id] != x else { return }
        if let x {
            columnOriginsByID[id] = x
        } else {
            columnOriginsByID.removeValue(forKey: id)
        }
        let next = columnOriginsByID.values.min()
        if columnLeadingX != next { columnLeadingX = next }
    }

    func updateControlsLeadingX(id: UUID, x: CGFloat?) {
        controlOriginsByID[id] = x
        let next = controlOriginsByID.values.min()
        if controlsLeadingX != next { controlsLeadingX = next }
    }
}

/// Collects right-column text frames locally without a `PreferenceKey` combiner.
@Observable
@MainActor
private final class WorktreeColumnTextTracker: WorktreeTextFrameSink, Equatable {
    var textFrames: [CGRect] = []
    @ObservationIgnored private var registry = TextFrameRegistry()

    nonisolated static func == (lhs: WorktreeColumnTextTracker, rhs: WorktreeColumnTextTracker) -> Bool {
        lhs === rhs
    }

    func updateTextFrame(id: UUID, rect: CGRect?) {
        guard let next = registry.update(id: id, rect: rect), textFrames != next else { return }
        textFrames = next
    }
}

private enum WorktreeWashTextScope: Equatable {
    case none, header, column
}

private struct WorktreeWashTextScopeKey: EnvironmentKey {
    static let defaultValue: WorktreeWashTextScope = .none
}

private struct WorktreeWashBandTrackerKey: EnvironmentKey {
    static let defaultValue: WorktreeWashBandTracker? = nil
}

private struct WorktreeColumnTextTrackerKey: EnvironmentKey {
    static let defaultValue: WorktreeColumnTextTracker? = nil
}

private extension EnvironmentValues {
    var worktreeWashTextScope: WorktreeWashTextScope {
        get { self[WorktreeWashTextScopeKey.self] }
        set { self[WorktreeWashTextScopeKey.self] = newValue }
    }

    var worktreeWashBandTracker: WorktreeWashBandTracker? {
        get { self[WorktreeWashBandTrackerKey.self] }
        set { self[WorktreeWashBandTrackerKey.self] = newValue }
    }

    var worktreeColumnTextTracker: WorktreeColumnTextTracker? {
        get { self[WorktreeColumnTextTrackerKey.self] }
        set { self[WorktreeColumnTextTrackerKey.self] = newValue }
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

    /// Marks one of the header's trailing controls, which the watermark stays clear of.
    public func worktreeHeaderWashControl() -> some View {
        modifier(WorktreeHeaderWashControlReporter())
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
    /// past the bottom of the header band into the content below. It draws over
    /// this surface, so apply it to content and never to a row of controls.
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
    @State private var tracker = WorktreeWashBandTracker()

    func body(content: Content) -> some View {
        content
            .coordinateSpace(name: WorktreeHeaderWash.coordinateSpace)
            .environment(\.worktreeWashTextScope, band == nil ? .none : .header)
            .environment(\.worktreeWashBandTracker, tracker)
            .environment(\.worktreeHeaderWashBand, band.map {
                var band = $0
                band.textFrames = tracker.textFrames
                band.columnLeadingX = tracker.columnLeadingX
                band.controlsLeadingX = tracker.controlsLeadingX
                return band
            })
    }
}

private struct WorktreeColumnWashModifier: ViewModifier {
    @Environment(\.worktreeHeaderWashBand) private var band
    @State private var tracker = WorktreeColumnTextTracker()

    func body(content: Content) -> some View {
        content
            .environment(\.worktreeWashTextScope, band == nil ? .none : .column)
            .coordinateSpace(name: WorktreeColumnWash.coordinateSpace)
            .background(alignment: .top) { WorktreeColumnWash() }
            .environment(\.worktreeColumnTextTracker, tracker)
    }
}

private struct WorktreeHeaderWashControlReporter: ViewModifier {
    @Environment(\.worktreeWashBandTracker) private var tracker
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) {
                WorktreeWashGeometry.quantize($0.frame(in: .named(WorktreeHeaderWash.coordinateSpace)).minX)
            } action: { tracker?.updateControlsLeadingX(id: id, x: $0) }
            .onDisappear { tracker?.updateControlsLeadingX(id: id, x: nil) }
    }
}

private struct WorktreeHeaderWashTextFrame: ViewModifier {
    @Environment(\.worktreeWashTextScope) private var scope
    @Environment(\.worktreeWashBandTracker) private var bandTracker
    @Environment(\.worktreeColumnTextTracker) private var columnTracker

    func body(content: Content) -> some View {
        switch scope {
        case .none:
            content
        case .header:
            content.modifier(WorktreeHeaderWashTextReporter(
                tracker: bandTracker,
                coordinateSpace: WorktreeHeaderWash.coordinateSpace,
                clipToOverhang: false
            ))
        case .column:
            content.modifier(WorktreeHeaderWashTextReporter(
                tracker: columnTracker,
                coordinateSpace: WorktreeColumnWash.coordinateSpace,
                clipToOverhang: true
            ))
        }
    }
}

/// Mounted inside each active scope branch so every branch transition receives
/// a fresh registration UUID and cleans up the exact tracker it registered with.
private struct WorktreeHeaderWashTextReporter<Tracker: WorktreeTextFrameSink & Equatable>: ViewModifier {
    let tracker: Tracker?
    let coordinateSpace: String
    let clipToOverhang: Bool
    @State private var id = UUID()
    @State private var lastRect: CGRect?
    @State private var registeredTracker: Tracker?

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect?.self) { proxy in
                let raw = proxy.frame(in: .named(coordinateSpace))
                if clipToOverhang {
                    // Clip to the column's top overhang zone (y >= 0) so scrolled-off
                    // or far-below rows return nil and stop triggering updates.
                    let clipped = raw.intersection(
                        CGRect(x: -1000, y: 0, width: 10000, height: WorktreeColumnWash.watermarkOverhangDepth)
                    )
                    return clipped.isNull || clipped.isEmpty ? nil : WorktreeWashGeometry.quantize(clipped)
                }
                return WorktreeWashGeometry.quantize(raw)
            } action: { rect in
                lastRect = rect
                sync(rect: rect, tracker: tracker)
            }
            .onChange(of: tracker) { _, newTracker in
                sync(rect: lastRect, tracker: newTracker)
            }
            .onDisappear {
                registeredTracker?.updateTextFrame(id: id, rect: nil)
                registeredTracker = nil
            }
    }

    private func sync(rect: CGRect?, tracker: Tracker?) {
        if registeredTracker !== tracker {
            registeredTracker?.updateTextFrame(id: id, rect: nil)
            registeredTracker = tracker
        }
        tracker?.updateTextFrame(id: id, rect: rect)
    }
}

private struct WorktreeHeaderWashSlice: View {
    @Environment(\.worktreeHeaderWashBand) private var band
    @Environment(\.worktreeHeaderWashSliceOrigin) private var fixedOrigin

    var body: some View {
        if let band {
            Group {
                if let fixedOrigin {
                    Color.clear
                        .overlay(alignment: .topLeading) {
                            WorktreeHeaderWashSliceContent(band: band, origin: fixedOrigin)
                        }
                } else {
                    WorktreeHeaderWashMeasuredSlice(band: band)
                }
            }
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// Mounted inside `if let band` for non-header slices so each mount has a fresh
/// registration ID and placement state that resets cleanly across band changes.
private struct WorktreeHeaderWashMeasuredSlice: View {
    private struct Placement: Equatable {
        let origin: CGPoint
        let height: CGFloat
    }

    let band: WorktreeHeaderWashBand
    @Environment(\.worktreeHeaderTopRowTracker) private var topRowTracker
    @State private var placement: Placement?
    @State private var sliceID = UUID()
    @State private var registeredTracker: WorktreeHeaderTopRowTracker?

    var body: some View {
        let tracksHeight = topRowTracker != nil
        Color.clear
            .onGeometryChange(for: Placement.self) { proxy in
                let frame = proxy.frame(in: .named(WorktreeHeaderWash.coordinateSpace))
                return Placement(
                    origin: WorktreeWashGeometry.quantize(frame.origin),
                    height: tracksHeight ? WorktreeWashGeometry.quantize(frame.height) : 0
                )
            } action: { newPlacement in
                placement = newPlacement
                syncTopRow(placement: newPlacement, tracker: topRowTracker)
            }
            .onChange(of: topRowTracker) { _, newTracker in
                syncTopRow(placement: placement, tracker: newTracker)
            }
            .onDisappear {
                registeredTracker?.remove(id: sliceID)
                registeredTracker = nil
            }
            .overlay(alignment: .topLeading) {
                if let placement {
                    WorktreeHeaderWashSliceContent(band: band, origin: placement.origin)
                }
            }
    }

    private func syncTopRow(placement: Placement?, tracker: WorktreeHeaderTopRowTracker?) {
        if registeredTracker !== tracker {
            registeredTracker?.remove(id: sliceID)
            registeredTracker = tracker
        }
        if let placement, let tracker {
            tracker.update(id: sliceID, minY: placement.origin.y, height: placement.height)
        }
    }
}

private struct WorktreeHeaderWashSliceContent: View {
    let band: WorktreeHeaderWashBand
    let origin: CGPoint

    var body: some View {
        if band.size.width > 0, band.size.height > 0, origin.y < band.size.height - band.topExtension {
            let textFrames = band.topExtension == 0 || band.textFrames.isEmpty
                ? band.textFrames
                : band.textFrames.map { $0.offsetBy(dx: 0, dy: band.topExtension) }
            WorktreeHeaderWashView(
                wash: band.wash,
                size: band.size,
                textFrames: textFrames,
                columnLeadingX: band.columnLeadingX,
                controlsLeadingX: band.controlsLeadingX
            )
            .equatable()
            .offset(x: -origin.x, y: -origin.y - band.topExtension)
        }
    }
}
