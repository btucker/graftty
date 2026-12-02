#if canImport(AppKit)
import AppKit
import Foundation
import GrafttyProtocol

/// @spec LAYOUT-2.201
/// Turns a validated drawing into the PNG every client shows. Clients never
/// parse agent SVG; they receive pixels rendered here with the worktree's
/// palette and a white outline that separates the drawing from dark headers.
public enum WorktreeDrawingRenderer {
    public static let pixels = 256
    public static let maxPNGBytes = 262_144
    private static let cache = NSCache<NSString, NSData>()
    /// Agents often single-quote attributes so the SVG fits in recap JSON.
    private static let paintToken = try? NSRegularExpression(pattern: #"(fill|stroke|stop-color)=(["'])([a-z-]+)\2"#)

    /// Palette tokens as sRGB hex. The accent is the primary hue rotated 40°.
    public static func palette(hue: Double) -> [String: String] {
        let accent = (hue + 40).truncatingRemainder(dividingBy: 360)
        return [
            "primary": OKLCHColor.hex(lightness: 0.60, chroma: 0.15, hue: hue),
            "primary-light": OKLCHColor.hex(lightness: 0.88, chroma: 0.06, hue: hue),
            "primary-dark": OKLCHColor.hex(lightness: 0.42, chroma: 0.12, hue: hue),
            "accent": OKLCHColor.hex(lightness: 0.74, chroma: 0.16, hue: accent),
            "accent-light": OKLCHColor.hex(lightness: 0.90, chroma: 0.08, hue: accent),
            "ink": "#24242c",
            "white": "#ffffff",
            "none": "none",
        ]
    }

    /// The palette's primary as sRGB components, for chrome that matches a drawing (LAYOUT-2.264).
    public static func primary(hue: Double) -> (red: Double, green: Double, blue: Double) {
        let value = UInt32(palette(hue: hue)["primary"]?.dropFirst() ?? "", radix: 16) ?? 0
        return (Double(value >> 16 & 0xff) / 255, Double(value >> 8 & 0xff) / 255, Double(value & 0xff) / 255)
    }

    public static func png(svg: String, hue: Double, pixels: Int = pixels) -> Data? {
        let colors = palette(hue: hue)
        let range = NSRange(svg.startIndex..., in: svg)
        var filled = svg
        for match in (paintToken?.matches(in: svg, range: range) ?? []).reversed() {
            guard let attribute = Range(match.range(at: 1), in: svg), let token = Range(match.range(at: 3), in: svg),
                  let color = colors[String(svg[token])], let whole = Range(match.range, in: filled) else { continue }
            filled.replaceSubrange(whole, with: "\(svg[attribute])=\"\(color)\"")
        }
        // A wide drawing keeps its shape: `pixels` is always the height.
        let width = Int((Double(pixels) * (WorktreeDrawingSVG.canvas(of: svg) ?? .square).aspect).rounded())
        guard let image = NSImage(data: Data(filled.utf8)), let shape = bitmap(width, pixels, { context in
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            image.draw(in: NSRect(x: 0, y: 0, width: width, height: pixels))
        }), let outlined = bitmap(width, pixels, { context in
            let full = CGRect(x: 0, y: 0, width: width, height: pixels)
            let radius = Double(pixels) / 36
            for step in 0..<16 {
                let angle = Double(step) * .pi / 8
                context.draw(shape, in: full.offsetBy(dx: cos(angle) * radius, dy: sin(angle) * radius))
            }
            context.setBlendMode(.sourceIn)
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(full)
            context.setBlendMode(.normal)
            context.draw(shape, in: full)
        }) else { return nil }
        let data = NSBitmapImageRep(cgImage: outlined).representation(using: .png, properties: [:])
        return data.flatMap { $0.count <= maxPNGBytes ? $0 : nil }
    }

    /// The PNG for a host's current drawing, or nil for a stale revision.
    public static func iconResponse(for repos: [RepoEntry], worktreeID: String, revision: String) -> Data? {
        for repo in repos where repo.path != worktreeID {
            guard let worktree = repo.worktrees.first(where: { $0.path == worktreeID }),
                  let drawing = worktree.drawing, drawing.revision == revision, let hue = worktree.drawingHue else { continue }
            return png(for: drawing, hue: hue)
        }
        return nil
    }

    /// Renders each revision once. A failed render is remembered as empty, so
    /// a drawing the renderer rejects is not re-rendered on every request.
    public static func png(for drawing: WorktreeDrawing, hue: Double) -> Data? {
        let key = drawing.revision as NSString
        if let cached = cache.object(forKey: key) { return cached.length > 0 ? cached as Data : nil }
        let data = png(svg: drawing.svg, hue: hue)
        cache.setObject((data ?? Data()) as NSData, forKey: key)
        return data
    }

    /// The chroma-weighted OKLCH hue of an image, or nil for a gray image.
    public static func dominantHue(ofImage data: Data) -> Double? {
        guard let image = NSBitmapImageRep(data: data)?.cgImage else { return nil }
        let side = 32
        var bytes = [UInt8](repeating: 0, count: side * side * 4)
        let drew = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drew else { return nil }
        return OKLCHColor.dominantHue(premultipliedRGBA: bytes)
    }

    private static func bitmap(_ width: Int, _ height: Int, _ draw: (CGContext) -> Void) -> CGImage? {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        draw(context)
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }
}
#endif
