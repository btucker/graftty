#if canImport(CoreGraphics) && canImport(ImageIO)
#if canImport(AppKit)
import AppKit
#endif
import CoreGraphics
import CoreText
import Foundation
import GrafttyProtocol
import ImageIO
import UniformTypeIdentifiers

/// Renders validated compact worktree drawing SVGs locally on Mac and iOS into
/// the exact 256px-tall white-outlined PNG format expected by `WorktreeDrawingCache`.
///
/// Clients validate the SVG against `WorktreeDrawingSVG.validate(_:)` and verify
/// its content-addressed revision (`<sha256>:<hue>`) before rendering. If local
/// rendering fails for any reason, callers transparently fall back to requesting
/// a host-rendered PNG (`preferSVG: false`).
public enum WorktreeDrawingLocalRenderer {
    public static let pixels = 256
    public static let maxPNGBytes = 262_144

    /// Validates `svg`, verifies `expectedRevision` (when supplied), and
    /// renders the outlined PNG locally.
    public static func renderPNG(
        svg: String,
        hue: Double,
        expectedRevision: String? = nil,
        pixels: Int = pixels
    ) -> Data? {
        guard (1...1024).contains(pixels), hue.isFinite, Int(exactly: hue.rounded()) != nil,
              let validated = try? WorktreeDrawingSVG.validate(svg) else { return nil }
        if let expectedRevision, WorktreeDrawingSVG.revision(svg: validated, hue: hue) != expectedRevision {
            return nil
        }
        #if canImport(AppKit)
        if let rendered = renderAppKit(svg: validated, hue: hue, pixels: pixels) {
            return rendered
        }
        #endif
        return renderCoreGraphics(svg: validated, hue: hue, pixels: pixels)
    }

    #if canImport(AppKit)
    private static func renderAppKit(svg: String, hue: Double, pixels: Int) -> Data? {
        let filled = WorktreeDrawingSVG.coloredSVG(svg, hue: hue)
        let canvas = WorktreeDrawingSVG.canvas(of: svg) ?? .square
        let width = Int((Double(pixels) * canvas.aspect).rounded())
        guard let image = NSImage(data: Data(filled.utf8)),
              let shape = bitmap(width, pixels, { context in
                  NSGraphicsContext.saveGraphicsState()
                  NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                  image.draw(in: NSRect(x: 0, y: 0, width: width, height: pixels))
                  NSGraphicsContext.restoreGraphicsState()
              }),
              let outlined = applyWhiteOutline(to: shape, width: width, height: pixels) else {
            return nil
        }
        return encodePNG(outlined)
    }
    #endif

    /// Pure-Swift CoreGraphics + CoreText renderer for Graftty's strict
    /// 16-element SVG subset. Used natively on iOS and tested directly on macOS.
    public static func renderCoreGraphics(svg: String, hue: Double, pixels: Int = pixels) -> Data? {
        guard (1...1024).contains(pixels), hue.isFinite, let validated = try? WorktreeDrawingSVG.validate(svg),
              let canvas = WorktreeDrawingSVG.canvas(of: validated) else {
            return nil
        }
        let width = Int((Double(pixels) * canvas.aspect).rounded())
        let palette = WorktreeDrawingSVG.palette(hue: hue)
        guard let tree = SVGParser.parse(validated),
              let shape = bitmap(width, pixels, { context in
                  // SVG origin is top-left; flip CoreGraphics bottom-left coordinate space.
                  context.translateBy(x: 0, y: CGFloat(pixels))
                  context.scaleBy(x: CGFloat(width) / CGFloat(canvas.width), y: -CGFloat(pixels) / CGFloat(canvas.height))
                  SVGRenderer(context: context, palette: palette, gradients: tree.gradients, canvasSize: CGSize(width: canvas.width, height: canvas.height)).draw(tree.root)
              }),
              let outlined = applyWhiteOutline(to: shape, width: width, height: pixels) else {
            return nil
        }
        return encodePNG(outlined)
    }

    private static func bitmap(_ width: Int, _ height: Int, _ draw: (CGContext) -> Void) -> CGImage? {
        guard width > 0, height > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        draw(context)
        return context.makeImage()
    }

    private static func applyWhiteOutline(to shape: CGImage, width: Int, height: Int) -> CGImage? {
        bitmap(width, height) { context in
            let full = CGRect(x: 0, y: 0, width: width, height: height)
            let radius = Double(height) / 36
            for step in 0..<16 {
                let angle = Double(step) * .pi / 8
                context.draw(shape, in: full.offsetBy(dx: cos(angle) * radius, dy: sin(angle) * radius))
            }
            context.setBlendMode(.sourceIn)
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(full)
            context.setBlendMode(.normal)
            context.draw(shape, in: full)
        }
    }

    private static func encodePNG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        let bytes = data as Data
        return bytes.count <= maxPNGBytes ? bytes : nil
    }
}

// MARK: - Minimal SVG DOM & CoreGraphics Renderer

private final class SVGNode {
    enum Content {
        case text(String)
        case element(SVGNode)
    }
    let name: String
    let attributes: [String: String]
    var children: [SVGNode] = []
    var contents: [Content] = []
    var text: String = ""

    init(name: String, attributes: [String: String]) {
        self.name = name
        self.attributes = attributes
    }
}

private struct SVGGradient {
    struct Stop {
        let offset: CGFloat
        let colorToken: String
        let opacity: CGFloat
    }
    let isRadial: Bool
    let attributes: [String: String]
    var stops: [Stop]
}

private struct SVGDocument {
    let root: SVGNode
    let gradients: [String: SVGGradient]
}

private final class SVGParser: NSObject, XMLParserDelegate {
    private var stack: [SVGNode] = []
    private var root: SVGNode?
    private var gradients: [String: SVGGradient] = [:]
    private var failed = false

    static func parse(_ svg: String) -> SVGDocument? {
        let delegate = SVGParser()
        let parser = XMLParser(data: Data(svg.utf8))
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse(), !delegate.failed, let root = delegate.root else { return nil }
        delegate.collectGradients(root)
        return SVGDocument(root: root, gradients: delegate.gradients)
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        let node = SVGNode(name: name, attributes: attributes)
        if let parent = stack.last {
            parent.children.append(node)
            parent.contents.append(.element(node))
        } else {
            root = node
        }
        stack.append(node)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        stack.last?.text.append(string)
        stack.last?.contents.append(.text(string))
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        _ = stack.popLast()
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        failed = true
        parser.abortParsing()
    }

    private func collectGradients(_ node: SVGNode) {
        if (node.name == "linearGradient" || node.name == "radialGradient"), let id = node.attributes["id"] {
            let stops: [SVGGradient.Stop] = node.children.compactMap { child in
                guard child.name == "stop" else { return nil }
                let rawOffset = child.attributes["offset"] ?? "0"
                let offset: CGFloat
                if rawOffset.hasSuffix("%"), let pct = Double(rawOffset.dropLast()) {
                    offset = CGFloat(pct / 100)
                } else {
                    offset = CGFloat(Double(rawOffset) ?? 0)
                }
                let token = child.attributes["stop-color"] ?? "ink"
                let opacity = CGFloat(Double(child.attributes["stop-opacity"] ?? "1") ?? 1)
                return SVGGradient.Stop(offset: min(1, max(0, offset)), colorToken: token, opacity: min(1, max(0, opacity)))
            }
            gradients[id] = SVGGradient(isRadial: node.name == "radialGradient", attributes: node.attributes, stops: stops)
        }
        for child in node.children {
            collectGradients(child)
        }
    }
}

private func finiteDouble(_ raw: String?) -> Double? {
    guard let raw, let value = Double(raw), value.isFinite else { return nil }
    return value
}

private struct SVGStyle {
    var fill: String = "ink"
    var stroke: String = "none"
    var strokeWidth: CGFloat = 1
    var lineCap: CGLineCap = .butt
    var lineJoin: CGLineJoin = .miter
    var miterLimit: CGFloat = 4
    var dashArray: [CGFloat] = []
    var dashOffset: CGFloat = 0
    var opacity: CGFloat = 1
    var fillOpacity: CGFloat = 1
    var strokeOpacity: CGFloat = 1
    var fillRule: CGPathFillRule = .winding
    var fontSize: CGFloat = 12
    var fontWeight: String?
    var textAnchor: String = "start"
    var dominantBaseline: String = "auto"

    mutating func apply(_ attrs: [String: String]) {
        if let v = attrs["fill"] { fill = v }
        if let v = attrs["stroke"] { stroke = v }
        if let v = finiteDouble(attrs["stroke-width"]), v >= 0 { strokeWidth = CGFloat(v) }
        if let v = attrs["stroke-linecap"] {
            switch v {
            case "round": lineCap = .round
            case "square": lineCap = .square
            default: lineCap = .butt
            }
        }
        if let v = attrs["stroke-linejoin"] {
            switch v {
            case "round": lineJoin = .round
            case "bevel": lineJoin = .bevel
            default: lineJoin = .miter
            }
        }
        if let v = finiteDouble(attrs["stroke-miterlimit"]), v >= 1 { miterLimit = CGFloat(v) }
        if let v = attrs["stroke-dasharray"] {
            if v == "none" {
                dashArray = []
            } else {
                dashArray = SVGNumbers.parse(v).map { CGFloat($0) }.filter { $0.isFinite && $0 >= 0 }
            }
        }
        if let v = finiteDouble(attrs["stroke-dashoffset"]) { dashOffset = CGFloat(v) }
        if let v = finiteDouble(attrs["opacity"]) { opacity *= CGFloat(min(1, max(0, v))) }
        if let v = finiteDouble(attrs["fill-opacity"]) { fillOpacity = CGFloat(min(1, max(0, v))) }
        if let v = finiteDouble(attrs["stroke-opacity"]) { strokeOpacity = CGFloat(min(1, max(0, v))) }
        if let v = attrs["fill-rule"] { fillRule = v == "evenodd" ? .evenOdd : .winding }
        if let raw = attrs["font-size"], let v = finiteDouble(raw.replacingOccurrences(of: "px", with: "")), v > 0 {
            fontSize = CGFloat(v)
        }
        if let v = attrs["font-weight"] { fontWeight = v }
        if let v = attrs["text-anchor"] { textAnchor = v }
        if let v = attrs["dominant-baseline"] { dominantBaseline = v }
    }
}

private struct SVGRenderer {
    let context: CGContext
    let palette: [String: String]
    let gradients: [String: SVGGradient]
    let canvasSize: CGSize

    func draw(_ node: SVGNode, inherited: SVGStyle = SVGStyle()) {
        guard node.name != "defs", node.name != "title",
              node.name != "linearGradient", node.name != "radialGradient", node.name != "stop" else {
            return
        }
        var style = inherited
        // Reset per-node opacity multiplier onto context alpha via saveGState.
        let nodeOpacity = finiteDouble(node.attributes["opacity"]).map { CGFloat(min(1, max(0, $0))) } ?? 1
        var attrsWithoutOpacity = node.attributes
        attrsWithoutOpacity.removeValue(forKey: "opacity")
        style.apply(attrsWithoutOpacity)

        context.saveGState()
        defer { context.restoreGState() }

        if nodeOpacity < 1 {
            context.setAlpha(nodeOpacity)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
        }
        defer {
            if nodeOpacity < 1 {
                context.endTransparencyLayer()
            }
        }

        if let transform = node.attributes["transform"] {
            context.concatenate(SVGTransform.parse(transform))
        }

        switch node.name {
        case "svg", "g":
            for child in node.children {
                draw(child, inherited: style)
            }
        case "path":
            if let d = node.attributes["d"], let path = SVGPathParser.parse(d) {
                paint(path: path, style: style)
            }
        case "rect":
            let x = CGFloat(finiteDouble(node.attributes["x"]) ?? 0)
            let y = CGFloat(finiteDouble(node.attributes["y"]) ?? 0)
            let w = CGFloat(finiteDouble(node.attributes["width"]) ?? 0)
            let h = CGFloat(finiteDouble(node.attributes["height"]) ?? 0)
            if w > 0, h > 0 {
                let rxRaw = finiteDouble(node.attributes["rx"]).map { max(0, $0) }
                let ryRaw = finiteDouble(node.attributes["ry"]).map { max(0, $0) }
                let rx = max(0, min(w / 2, CGFloat(rxRaw ?? ryRaw ?? 0)))
                let ry = max(0, min(h / 2, CGFloat(ryRaw ?? rxRaw ?? 0)))
                let rect = CGRect(x: x, y: y, width: w, height: h)
                let path = (rx > 0 || ry > 0)
                    ? CGPath(roundedRect: rect, cornerWidth: rx, cornerHeight: ry, transform: nil)
                    : CGPath(rect: rect, transform: nil)
                paint(path: path, style: style)
            }
        case "circle":
            let cx = CGFloat(finiteDouble(node.attributes["cx"]) ?? 0)
            let cy = CGFloat(finiteDouble(node.attributes["cy"]) ?? 0)
            let r = CGFloat(finiteDouble(node.attributes["r"]) ?? 0)
            if r > 0 {
                let path = CGPath(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2), transform: nil)
                paint(path: path, style: style)
            }
        case "ellipse":
            let cx = CGFloat(finiteDouble(node.attributes["cx"]) ?? 0)
            let cy = CGFloat(finiteDouble(node.attributes["cy"]) ?? 0)
            let rx = CGFloat(finiteDouble(node.attributes["rx"]) ?? 0)
            let ry = CGFloat(finiteDouble(node.attributes["ry"]) ?? 0)
            if rx > 0, ry > 0 {
                let path = CGPath(ellipseIn: CGRect(x: cx - rx, y: cy - ry, width: rx * 2, height: ry * 2), transform: nil)
                paint(path: path, style: style)
            }
        case "line":
            let x1 = CGFloat(finiteDouble(node.attributes["x1"]) ?? 0)
            let y1 = CGFloat(finiteDouble(node.attributes["y1"]) ?? 0)
            let x2 = CGFloat(finiteDouble(node.attributes["x2"]) ?? 0)
            let y2 = CGFloat(finiteDouble(node.attributes["y2"]) ?? 0)
            let path = CGMutablePath()
            path.move(to: CGPoint(x: x1, y: y1))
            path.addLine(to: CGPoint(x: x2, y: y2))
            var lineStyle = style
            lineStyle.fill = "none"
            paint(path: path, style: lineStyle)
        case "polyline", "polygon":
            if let raw = node.attributes["points"] {
                let nums = SVGNumbers.parse(raw)
                if nums.count >= 4 {
                    let path = CGMutablePath()
                    path.move(to: CGPoint(x: nums[0], y: nums[1]))
                    var i = 2
                    while i + 1 < nums.count {
                        path.addLine(to: CGPoint(x: nums[i], y: nums[i + 1]))
                        i += 2
                    }
                    if node.name == "polygon" { path.closeSubpath() }
                    paint(path: path, style: style)
                }
            }
        case "text":
            drawText(node, style: style)
        default:
            break
        }
    }

    private func paint(path: CGPath, style: SVGStyle) {
        if style.fill != "none" {
            if style.fill.hasPrefix("url(#"), style.fill.hasSuffix(")") {
                let id = String(style.fill.dropFirst(5).dropLast())
                if let gradient = gradients[id] {
                    fillWithGradient(gradient, path: path, opacity: style.fillOpacity, fillRule: style.fillRule)
                }
            } else if let color = resolveColor(token: style.fill, opacity: style.fillOpacity) {
                context.saveGState()
                context.addPath(path)
                context.setFillColor(color)
                context.fillPath(using: style.fillRule)
                context.restoreGState()
            }
        }
        if style.stroke != "none", style.strokeWidth > 0 {
            if style.stroke.hasPrefix("url(#"), style.stroke.hasSuffix(")") {
                let id = String(style.stroke.dropFirst(5).dropLast())
                if let gradient = gradients[id] {
                    let dashedPath: CGPath = style.dashArray.isEmpty
                        ? path
                        : path.copy(dashingWithPhase: style.dashOffset, lengths: style.dashArray)
                    let stroked = dashedPath.copy(
                        strokingWithWidth: style.strokeWidth,
                        lineCap: style.lineCap,
                        lineJoin: style.lineJoin,
                        miterLimit: style.miterLimit
                    )
                    fillWithGradient(gradient, path: stroked, opacity: style.strokeOpacity, fillRule: .winding)
                }
            } else if let color = resolveColor(token: style.stroke, opacity: style.strokeOpacity) {
                context.saveGState()
                context.addPath(path)
                context.setStrokeColor(color)
                context.setLineWidth(style.strokeWidth)
                context.setLineCap(style.lineCap)
                context.setLineJoin(style.lineJoin)
                context.setMiterLimit(style.miterLimit)
                if !style.dashArray.isEmpty {
                    context.setLineDash(phase: style.dashOffset, lengths: style.dashArray)
                }
                context.strokePath()
                context.restoreGState()
            }
        }
    }

    private func fillWithGradient(_ gradient: SVGGradient, path: CGPath, opacity: CGFloat, fillRule: CGPathFillRule) {
        guard !gradient.stops.isEmpty, let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return }
        var colors: [CGColor] = []
        var locations: [CGFloat] = []
        for stop in gradient.stops {
            guard let c = resolveColor(token: stop.colorToken, opacity: stop.opacity * opacity) else { continue }
            colors.append(c)
            locations.append(stop.offset)
        }
        guard !colors.isEmpty,
              let cgGradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: locations) else {
            return
        }
        let userSpace = gradient.attributes["gradientUnits"] == "userSpaceOnUse"
        let refRect = userSpace ? CGRect(origin: .zero, size: canvasSize) : path.boundingBoxOfPath
        func coord(_ key: String, defaultPct: CGFloat, axisMin: CGFloat, axisSpan: CGFloat) -> CGFloat {
            guard let raw = gradient.attributes[key] else {
                return axisMin + defaultPct * axisSpan
            }
            if raw.hasSuffix("%"), let pct = finiteDouble(String(raw.dropLast())) {
                return axisMin + CGFloat(pct / 100) * axisSpan
            }
            let v = CGFloat(finiteDouble(raw) ?? Double(defaultPct))
            return userSpace ? v : axisMin + v * axisSpan
        }
        context.saveGState()
        context.addPath(path)
        context.clip(using: fillRule)
        if let gradTransform = gradient.attributes["gradientTransform"] {
            context.concatenate(SVGTransform.parse(gradTransform))
        }
        if gradient.isRadial {
            let cx = coord("cx", defaultPct: 0.5, axisMin: refRect.minX, axisSpan: refRect.width)
            let cy = coord("cy", defaultPct: 0.5, axisMin: refRect.minY, axisSpan: refRect.height)
            let fx = gradient.attributes["fx"] != nil ? coord("fx", defaultPct: 0.5, axisMin: refRect.minX, axisSpan: refRect.width) : cx
            let fy = gradient.attributes["fy"] != nil ? coord("fy", defaultPct: 0.5, axisMin: refRect.minY, axisSpan: refRect.height) : cy
            let rSpan = max(refRect.width, refRect.height)
            let rRaw = gradient.attributes["r"] ?? "50%"
            let r: CGFloat
            if rRaw.hasSuffix("%"), let pct = finiteDouble(String(rRaw.dropLast())) {
                r = CGFloat(pct / 100) * rSpan
            } else {
                let v = CGFloat(finiteDouble(rRaw) ?? 0.5)
                r = userSpace ? v : v * rSpan
            }
            context.drawRadialGradient(
                cgGradient,
                startCenter: CGPoint(x: fx, y: fy),
                startRadius: 0,
                endCenter: CGPoint(x: cx, y: cy),
                endRadius: max(0.01, r),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        } else {
            let x1 = coord("x1", defaultPct: 0, axisMin: refRect.minX, axisSpan: refRect.width)
            let y1 = coord("y1", defaultPct: 0, axisMin: refRect.minY, axisSpan: refRect.height)
            let x2 = coord("x2", defaultPct: 1, axisMin: refRect.minX, axisSpan: refRect.width)
            let y2 = coord("y2", defaultPct: 0, axisMin: refRect.minY, axisSpan: refRect.height)
            context.drawLinearGradient(
                cgGradient,
                start: CGPoint(x: x1, y: y1),
                end: CGPoint(x: x2, y: y2),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        context.restoreGState()
    }

    private func collectTextContent(_ node: SVGNode) -> String {
        var out = ""
        for part in node.contents {
            switch part {
            case .text(let s):
                out.append(s)
            case .element(let child) where child.name == "tspan":
                out.append(collectTextContent(child))
            case .element:
                break
            }
        }
        return out
    }

    private func drawText(_ node: SVGNode, style: SVGStyle) {
        let content = collectTextContent(node).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !content.isEmpty, style.fill != "none",
              let color = resolveColor(token: style.fill, opacity: style.fillOpacity) else {
            return
        }
        let x = CGFloat(finiteDouble(node.attributes["x"]) ?? 0)
        let y = CGFloat(finiteDouble(node.attributes["y"]) ?? 0)
        let fontName: CFString = (style.fontWeight == "bold" || style.fontWeight == "700")
            ? "Helvetica-Bold" as CFString : "Helvetica" as CFString
        let font = CTFontCreateWithName(fontName, style.fontSize, nil)
        let attributed = NSAttributedString(
            string: content,
            attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            ]
        )
        let line = CTLineCreateWithAttributedString(attributed)
        let bounds = CTLineGetBoundsWithOptions(line, [])
        let offsetX: CGFloat = switch style.textAnchor {
        case "middle": -bounds.width / 2
        case "end": -bounds.width
        default: 0
        }
        let offsetY: CGFloat = switch style.dominantBaseline {
        case "central", "middle": (CTFontGetAscent(font) - CTFontGetDescent(font)) / 2
        case "hanging", "text-before-edge": CTFontGetAscent(font)
        default: 0
        }
        context.saveGState()
        context.translateBy(x: x + offsetX, y: y + offsetY)
        // Undo SVG Y-flip for CoreText glyphs.
        context.scaleBy(x: 1, y: -1)
        context.textPosition = .zero
        CTLineDraw(line, context)
        context.restoreGState()
    }

    private func resolveColor(token: String, opacity: CGFloat) -> CGColor? {
        guard let hex = palette[token], hex.hasPrefix("#"), hex.count == 7,
              let value = UInt32(hex.dropFirst(), radix: 16) else {
            return nil
        }
        let r = CGFloat((value >> 16) & 0xFF) / 255
        let g = CGFloat((value >> 8) & 0xFF) / 255
        let b = CGFloat(value & 0xFF) / 255
        return CGColor(srgbRed: r, green: g, blue: b, alpha: min(1, max(0, opacity)))
    }
}

private enum SVGNumbers {
    static func parse(_ string: String) -> [Double] {
        var result: [Double] = []
        let chars = Array(string)
        var i = 0
        while i < chars.count {
            while i < chars.count && (chars[i].isWhitespace || chars[i] == ",") { i += 1 }
            guard i < chars.count else { break }
            let start = i
            if chars[i] == "+" || chars[i] == "-" { i += 1 }
            var sawDot = false
            var sawExp = false
            var sawDigit = false
            while i < chars.count {
                let c = chars[i]
                if c.isNumber {
                    sawDigit = true
                    i += 1
                } else if c == "." && !sawDot && !sawExp {
                    sawDot = true
                    i += 1
                } else if (c == "e" || c == "E") && sawDigit && !sawExp {
                    sawExp = true
                    i += 1
                    if i < chars.count && (chars[i] == "+" || chars[i] == "-") { i += 1 }
                } else {
                    break
                }
            }
            if sawDigit, let num = Double(String(chars[start..<i])), num.isFinite {
                result.append(num)
            } else {
                i = max(i, start + 1)
            }
        }
        return result
    }
}

private enum SVGTransform {
    static func parse(_ raw: String) -> CGAffineTransform {
        var combined = CGAffineTransform.identity
        guard let regex = try? NSRegularExpression(pattern: #"([a-zA-Z]+)\s*\(([^)]*)\)"#) else {
            return combined
        }
        let range = NSRange(raw.startIndex..., in: raw)
        for match in regex.matches(in: raw, range: range) {
            guard let nameRange = Range(match.range(at: 1), in: raw),
                  let argsRange = Range(match.range(at: 2), in: raw) else { continue }
            let name = String(raw[nameRange])
            let nums = SVGNumbers.parse(String(raw[argsRange])).map { CGFloat($0) }
            let step: CGAffineTransform
            switch name {
            case "translate" where !nums.isEmpty:
                step = CGAffineTransform(translationX: nums[0], y: nums.count > 1 ? nums[1] : 0)
            case "scale" where !nums.isEmpty:
                step = CGAffineTransform(scaleX: nums[0], y: nums.count > 1 ? nums[1] : nums[0])
            case "rotate" where !nums.isEmpty:
                let rad = nums[0] * .pi / 180
                if nums.count >= 3 {
                    let cx = nums[1], cy = nums[2]
                    step = CGAffineTransform(translationX: cx, y: cy)
                        .rotated(by: rad)
                        .translatedBy(x: -cx, y: -cy)
                } else {
                    step = CGAffineTransform(rotationAngle: rad)
                }
            case "skewX" where !nums.isEmpty:
                step = CGAffineTransform(a: 1, b: 0, c: tan(nums[0] * .pi / 180), d: 1, tx: 0, ty: 0)
            case "skewY" where !nums.isEmpty:
                step = CGAffineTransform(a: 1, b: tan(nums[0] * .pi / 180), c: 0, d: 1, tx: 0, ty: 0)
            case "matrix" where nums.count == 6:
                step = CGAffineTransform(a: nums[0], b: nums[1], c: nums[2], d: nums[3], tx: nums[4], ty: nums[5])
            default:
                step = .identity
            }
            combined = step.concatenating(combined)
        }
        return combined
    }
}

private enum SVGPathParser {
    static func parse(_ d: String) -> CGPath? {
        let path = CGMutablePath()
        let chars = Array(d)
        var i = 0
        var current = CGPoint.zero
        var subpathStart = CGPoint.zero
        var lastControl: CGPoint?
        var lastCommand: Character = " "

        func skipSeparators() {
            while i < chars.count && (chars[i].isWhitespace || chars[i] == ",") { i += 1 }
        }
        func readNumber() -> CGFloat? {
            skipSeparators()
            guard i < chars.count else { return nil }
            let start = i
            if chars[i] == "+" || chars[i] == "-" { i += 1 }
            var sawDot = false
            var sawExp = false
            var sawDigit = false
            while i < chars.count {
                let c = chars[i]
                if c.isNumber {
                    sawDigit = true
                    i += 1
                } else if c == "." && !sawDot && !sawExp {
                    sawDot = true
                    i += 1
                } else if (c == "e" || c == "E") && sawDigit && !sawExp {
                    sawExp = true
                    i += 1
                    if i < chars.count && (chars[i] == "+" || chars[i] == "-") { i += 1 }
                } else {
                    break
                }
            }
            guard sawDigit, let value = Double(String(chars[start..<i])), value.isFinite else {
                i = start
                return nil
            }
            return CGFloat(value)
        }
        func readFlag() -> Bool? {
            skipSeparators()
            guard i < chars.count, chars[i] == "0" || chars[i] == "1" else { return nil }
            let flag = chars[i] == "1"
            i += 1
            return flag
        }

        var activeCommand: Character?
        while true {
            skipSeparators()
            guard i < chars.count else { break }
            if chars[i].isLetter {
                activeCommand = chars[i]
                i += 1
            } else if activeCommand == nil {
                break
            }
            guard let cmd = activeCommand else { break }
            switch cmd {
            case "M", "m":
                guard let x = readNumber(), let y = readNumber() else { return path }
                current = cmd == "m" ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.move(to: current)
                subpathStart = current
                lastControl = nil
                lastCommand = cmd
                activeCommand = cmd == "m" ? "l" : "L"
            case "L", "l":
                guard let x = readNumber(), let y = readNumber() else { return path }
                current = cmd == "l" ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                path.addLine(to: current)
                lastControl = nil
                lastCommand = cmd
            case "H", "h":
                guard let x = readNumber() else { return path }
                current = CGPoint(x: cmd == "h" ? current.x + x : x, y: current.y)
                path.addLine(to: current)
                lastControl = nil
                lastCommand = cmd
            case "V", "v":
                guard let y = readNumber() else { return path }
                current = CGPoint(x: current.x, y: cmd == "v" ? current.y + y : y)
                path.addLine(to: current)
                lastControl = nil
                lastCommand = cmd
            case "C", "c":
                guard let x1 = readNumber(), let y1 = readNumber(),
                      let x2 = readNumber(), let y2 = readNumber(),
                      let x = readNumber(), let y = readNumber() else { return path }
                let rel = cmd == "c"
                let cp1 = CGPoint(x: rel ? current.x + x1 : x1, y: rel ? current.y + y1 : y1)
                let cp2 = CGPoint(x: rel ? current.x + x2 : x2, y: rel ? current.y + y2 : y2)
                let end = CGPoint(x: rel ? current.x + x : x, y: rel ? current.y + y : y)
                path.addCurve(to: end, control1: cp1, control2: cp2)
                current = end
                lastControl = cp2
                lastCommand = cmd
            case "S", "s":
                guard let x2 = readNumber(), let y2 = readNumber(),
                      let x = readNumber(), let y = readNumber() else { return path }
                let rel = cmd == "s"
                let cp1: CGPoint
                if let prev = lastControl, ["C", "c", "S", "s"].contains(lastCommand) {
                    cp1 = CGPoint(x: 2 * current.x - prev.x, y: 2 * current.y - prev.y)
                } else {
                    cp1 = current
                }
                let cp2 = CGPoint(x: rel ? current.x + x2 : x2, y: rel ? current.y + y2 : y2)
                let end = CGPoint(x: rel ? current.x + x : x, y: rel ? current.y + y : y)
                path.addCurve(to: end, control1: cp1, control2: cp2)
                current = end
                lastControl = cp2
                lastCommand = cmd
            case "Q", "q":
                guard let x1 = readNumber(), let y1 = readNumber(),
                      let x = readNumber(), let y = readNumber() else { return path }
                let rel = cmd == "q"
                let cp = CGPoint(x: rel ? current.x + x1 : x1, y: rel ? current.y + y1 : y1)
                let end = CGPoint(x: rel ? current.x + x : x, y: rel ? current.y + y : y)
                path.addQuadCurve(to: end, control: cp)
                current = end
                lastControl = cp
                lastCommand = cmd
            case "T", "t":
                guard let x = readNumber(), let y = readNumber() else { return path }
                let rel = cmd == "t"
                let cp: CGPoint
                if let prev = lastControl, ["Q", "q", "T", "t"].contains(lastCommand) {
                    cp = CGPoint(x: 2 * current.x - prev.x, y: 2 * current.y - prev.y)
                } else {
                    cp = current
                }
                let end = CGPoint(x: rel ? current.x + x : x, y: rel ? current.y + y : y)
                path.addQuadCurve(to: end, control: cp)
                current = end
                lastControl = cp
                lastCommand = cmd
            case "A", "a":
                guard let rx = readNumber(), let ry = readNumber(),
                      let rot = readNumber(),
                      let largeArc = readFlag(), let sweep = readFlag(),
                      let x = readNumber(), let y = readNumber() else { return path }
                let end = cmd == "a" ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                addArc(to: path, from: current, to: end, rx: abs(rx), ry: abs(ry), rotationDeg: rot, largeArc: largeArc, sweep: sweep)
                current = end
                lastControl = nil
                lastCommand = cmd
            case "Z", "z":
                path.closeSubpath()
                current = subpathStart
                lastControl = nil
                lastCommand = cmd
                activeCommand = nil
            default:
                return path
            }
        }
        return path
    }

    /// Standard W3C SVG 1.1 F.6.5 endpoint-to-center arc conversion approximated with cubic Beziers.
    private static func addArc(
        to path: CGMutablePath,
        from p1: CGPoint,
        to p2: CGPoint,
        rx rxIn: CGFloat,
        ry ryIn: CGFloat,
        rotationDeg: CGFloat,
        largeArc: Bool,
        sweep: Bool
    ) {
        guard p1 != p2 else { return }
        guard rxIn > 0, ryIn > 0 else {
            path.addLine(to: p2)
            return
        }
        let phi = rotationDeg * .pi / 180
        let cosPhi = cos(phi), sinPhi = sin(phi)
        let dx2 = (p1.x - p2.x) / 2
        let dy2 = (p1.y - p2.y) / 2
        let x1p = cosPhi * dx2 + sinPhi * dy2
        let y1p = -sinPhi * dx2 + cosPhi * dy2

        var rx = rxIn, ry = ryIn
        let lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
        if lambda > 1 {
            let root = sqrt(lambda)
            rx *= root
            ry *= root
        }
        let rx2 = rx * rx, ry2 = ry * ry
        let x1p2 = x1p * x1p, y1p2 = y1p * y1p
        let num = max(0, rx2 * ry2 - rx2 * y1p2 - ry2 * x1p2)
        let den = rx2 * y1p2 + ry2 * x1p2
        let factor = den == 0 ? 0 : sqrt(num / den) * (largeArc == sweep ? -1 : 1)
        let cxp = factor * (rx * y1p / ry)
        let cyp = factor * (-ry * x1p / rx)

        let cx = cosPhi * cxp - sinPhi * cyp + (p1.x + p2.x) / 2
        let cy = sinPhi * cxp + cosPhi * cyp + (p1.y + p2.y) / 2

        func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            let dot = ux * vx + uy * vy
            let len = sqrt((ux * ux + uy * uy) * (vx * vx + vy * vy))
            guard len > 0 else { return 0 }
            let val = acos(min(1, max(-1, dot / len)))
            return (ux * vy - uy * vx) < 0 ? -val : val
        }

        let theta1 = angle(1, 0, (x1p - cxp) / rx, (y1p - cyp) / ry)
        var dTheta = angle((x1p - cxp) / rx, (y1p - cyp) / ry, (-x1p - cxp) / rx, (-y1p - cyp) / ry)
        if !sweep && dTheta > 0 { dTheta -= 2 * .pi }
        else if sweep && dTheta < 0 { dTheta += 2 * .pi }

        guard dTheta.isFinite, theta1.isFinite, rx <= 32_768, ry <= 32_768 else { path.addLine(to: p2); return }
        let segments = max(1, Int(ceil(abs(dTheta) / (.pi / 2))))
        let delta = dTheta / CGFloat(segments)
        let alpha = (4.0 / 3.0) * tan(delta / 4.0)

        var t = theta1
        for _ in 0..<segments {
            let t2 = t + delta
            let cos1 = cos(t), sin1 = sin(t)
            let cos2 = cos(t2), sin2 = sin(t2)
            func map(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(
                    x: cosPhi * (rx * x) - sinPhi * (ry * y) + cx,
                    y: sinPhi * (rx * x) + cosPhi * (ry * y) + cy
                )
            }
            let cp1 = map(cos1 - alpha * sin1, sin1 + alpha * cos1)
            let cp2 = map(cos2 + alpha * sin2, sin2 - alpha * cos2)
            let ep = map(cos2, sin2)
            path.addCurve(to: ep, control1: cp1, control2: cp2)
            t = t2
        }
    }
}
#endif
