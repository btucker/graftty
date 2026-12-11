import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// @spec AGENT-3.33
/// An agent's worktree drawing is untrusted input. Only a small, inert SVG
/// subset passes: shapes, groups, gradients and text, painted with palette
/// tokens that the host or client fills from the worktree's assigned color.
public enum WorktreeDrawingSVG {
    public static let maxBytes = AttentionRecap.maxIconBytes

    /// @spec AGENT-3.42
    /// A drawing is wide (96 by 64) so it fills a row's identity slot and a
    /// pinned tile; square drawings from before stay valid.
    public enum Canvas: Sendable, Equatable {
        case square, wide

        public var viewBox: [String] { self == .wide ? ["0", "0", "96", "64"] : ["0", "0", "64", "64"] }
        /// Width over height, for rendering and layout.
        public var aspect: Double { self == .wide ? 1.5 : 1 }
        public var width: Double { self == .wide ? 96 : 64 }
        public var height: Double { 64 }

        public init?(viewBox: String?) {
            let parts = viewBox?.split(separator: " ").map(String.init)
            guard let canvas = [Canvas.wide, .square].first(where: { $0.viewBox == parts }) else { return nil }
            self = canvas
        }
    }

    /// The canvas a validated drawing uses, read from its root element.
    public static func canvas(of svg: String) -> Canvas? {
        guard let open = svg.range(of: "<svg"), let close = svg[open.upperBound...].firstIndex(of: ">") else { return nil }
        let tag = svg[open.upperBound..<close]
        guard let attribute = tag.range(of: "viewBox="), let quote = tag[attribute.upperBound...].first,
              quote == "'" || quote == "\"" else { return nil }
        let valueStart = tag.index(after: attribute.upperBound)
        guard let valueEnd = tag[valueStart...].firstIndex(of: quote) else { return nil }
        return Canvas(viewBox: String(tag[valueStart..<valueEnd]))
    }

    /// Computes the content-addressed revision `<sha256(svg)>:<roundedHue>`
    /// shared between host advertisements and client SVG verification.
    /// Guards against non-finite or out-of-range hues so untrusted remote input
    /// can never trigger a Swift integer-conversion trap.
    public static func revision(svg: String, hue: Double) -> String {
        let rounded: Int
        if hue.isFinite, let exact = Int(exactly: hue.rounded()) {
            rounded = exact
        } else {
            rounded = 0
        }
        return SHA256.hash(data: Data(svg.utf8)).map { String(format: "%02x", $0) }.joined() + ":\(rounded)"
    }

    public static let tokens: Set<String> = [
        "primary", "primary-light", "primary-dark", "accent", "accent-light", "ink", "white", "none",
    ]

    /// Palette tokens as sRGB hex. The accent is the primary hue rotated 40°.
    public static func palette(hue: Double) -> [String: String] {
        let hue = hue.isFinite ? hue.truncatingRemainder(dividingBy: 360) : 0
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

    /// Agents often single-quote attributes so the SVG fits in recap JSON.
    private static let paintToken = try? NSRegularExpression(pattern: #"(fill|stroke|stop-color)=(["'])([a-z-]+)\2"#)

    /// Replaces palette token attributes with concrete sRGB hex colors for `hue`.
    public static func coloredSVG(_ svg: String, hue: Double) -> String {
        let colors = palette(hue: hue)
        let range = NSRange(svg.startIndex..., in: svg)
        var filled = svg
        for match in (paintToken?.matches(in: svg, range: range) ?? []).reversed() {
            guard let token = Range(match.range(at: 3), in: svg),
                  let color = colors[String(svg[token])], let range = Range(match.range(at: 3), in: filled) else { continue }
            filled.replaceSubrange(range, with: color)
        }
        return filled
    }

    public enum Rejection: Error, Equatable, CustomStringConvertible {
        case tooLarge, malformed, complexity
        case element(String), attribute(String), paint(String), reference(String)

        public var description: String {
            switch self {
            case .complexity: "the drawing exceeds the element, layer or transform limits"
            case .tooLarge: "the drawing exceeds \(WorktreeDrawingSVG.maxBytes) bytes"
            case .malformed: "the drawing must be one well-formed <svg viewBox=\"0 0 96 64\"> element without comments, CDATA, DOCTYPE or processing instructions"
            case .element(let name): "<\(name)> is not allowed in a drawing; use path, rect, circle, ellipse, line, polyline, polygon, g, text and gradients"
            case .attribute(let name): "the \(name) attribute is not allowed in a drawing"
            case .paint(let value): "paint \(value) is not a palette token; use \(WorktreeDrawingSVG.tokens.sorted().joined(separator: ", ")) or url(#gradient)"
            case .reference(let id): "url(#\(id)) does not name a gradient defined in the drawing"
            }
        }
    }

    public static let elements: Set<String> = [
        "svg", "g", "defs", "path", "rect", "circle", "ellipse", "line", "polyline", "polygon",
        "text", "tspan", "linearGradient", "radialGradient", "stop", "title",
    ]
    public static let paintAttributes: Set<String> = ["fill", "stroke", "stop-color"]
    public static let attributes: Set<String> = paintAttributes.union([
        "xmlns", "viewBox", "width", "height", "id", "d", "x", "y", "x1", "y1", "x2", "y2", "cx", "cy", "r", "rx", "ry", "fx", "fy",
        "points", "transform", "opacity", "fill-opacity", "fill-rule", "stroke-width", "stroke-linecap", "stroke-linejoin",
        "stroke-dasharray", "stroke-dashoffset", "stroke-opacity", "stroke-miterlimit", "offset", "stop-opacity",
        "gradientUnits", "gradientTransform", "spreadMethod", "font-family", "font-size", "font-weight", "font-style",
        "text-anchor", "dominant-baseline", "letter-spacing", "dx", "dy",
    ])

    /// Returns the trimmed drawing, or throws the first reason it is unsafe.
    public static func validate(_ svg: String) throws -> String {
        guard svg.utf8.count <= maxBytes else { throw Rejection.tooLarge }
        let trimmed = svg.trimmingCharacters(in: .whitespacesAndNewlines)
        // Entity declarations can expand far past the size limit.
        guard !trimmed.contains("<!") else { throw Rejection.malformed }
        let checker = Checker()
        let parser = XMLParser(data: Data(trimmed.utf8))
        parser.shouldResolveExternalEntities = false
        parser.delegate = checker
        let parsed = parser.parse()
        if let rejection = checker.rejection { throw rejection }
        guard parsed, checker.sawRoot else { throw Rejection.malformed }
        if let missing = checker.references.first(where: { !checker.ids.contains($0) }) { throw Rejection.reference(missing) }
        return trimmed
    }

    private final class Checker: NSObject, XMLParserDelegate {
        var rejection: Rejection?
        var sawRoot = false
        var ids = Set<String>()
        var references = [String]()
        // Each frame carries the layer count and an upper bound on cumulative scale.
        private var stack: [(layers: Int, scale: Double)] = []
        private var elementCount = 0
        private static let transform = try! NSRegularExpression(pattern: #"(translate|rotate|scale|matrix|skewX|skewY)\s*\(([^()]*)\)"#)
        private static let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ","))

        private static func bounded(_ text: String, limit: Double = 1024) -> Double? {
            guard let value = Double(text), value.isFinite, abs(value) <= limit,
                  text.utf8.allSatisfy({ "0123456789eE+-.".utf8.contains($0) }) else { return nil }
            return value
        }

        private static func numbers(_ text: String) -> [Double]? {
            let pieces = text.components(separatedBy: separators).filter { !$0.isEmpty }
            let values = pieces.compactMap { bounded($0) }
            return !pieces.isEmpty && values.count == pieces.count ? values : nil
        }

        // Preserve compact SVG path syntax (M2-3, for example) and bound total
        // travel as well as individual operands, including relative coordinates.
        private static func validPath(_ text: String) -> Bool {
            let scanner = Scanner(string: text)
            scanner.locale = Locale(identifier: "en_US_POSIX")
            scanner.charactersToBeSkipped = nil
            func skip() { _ = scanner.scanCharacters(from: separators) }
            func number() -> Double? {
                skip()
                let start = scanner.currentIndex
                guard let value = scanner.scanDouble(), value.isFinite, abs(value) <= 1024,
                      text[start..<scanner.currentIndex].utf8.allSatisfy({ "0123456789eE+-.".utf8.contains($0) }) else { return nil }
                return value
            }
            func flag() -> Bool {
                skip()
                return scanner.scanString("0") != nil || scanner.scanString("1") != nil
            }

            var command: Character?
            var x = 0.0, y = 0.0, startX = 0.0, startY = 0.0
            var previousControl: (Double, Double)?
            var previousCurve = ""
            var cost = 0.0, segments = 0
            while true {
                skip()
                if scanner.isAtEnd { return true }
                let next = text[scanner.currentIndex]
                if next.isLetter {
                    command = next
                    scanner.currentIndex = text.index(after: scanner.currentIndex)
                }
                guard let op = command, segments < 512 else { return false }
                segments += 1
                let kind = op.uppercased()
                if kind == "Z" {
                    cost += hypot(x - startX, y - startY)
                    guard cost <= 32_768 else { return false }
                    previousCurve = ""
                    x = startX
                    y = startY
                    command = nil
                    continue
                }
                let count: Int
                switch kind {
                case "M", "L", "T", "A": count = 2
                case "H", "V": count = 1
                case "S", "Q": count = 4
                case "C": count = 6
                default: return false
                }
                var radii: (Double, Double)?
                if kind == "A" {
                    guard let rx = number(), let ry = number(), number() != nil, flag(), flag() else { return false }
                    radii = (abs(rx), abs(ry))
                }
                var operands: [Double] = []
                for _ in 0..<count {
                    guard let n = number() else { return false }
                    operands.append(n)
                }
                let dx = op.isLowercase ? x : 0
                let dy = op.isLowercase ? y : 0
                let endX = kind == "V" ? x : operands[max(0, count - 2)] + dx
                let endY = kind == "H" ? y : operands[count - 1] + dy
                let distance = hypot(endX - x, endY - y)
                var controls: [(Double, Double)] = []
                let curve = ["C", "S"].contains(kind) ? "C" : (["Q", "T"].contains(kind) ? "Q" : "")
                if kind == "S" || kind == "T" {
                    let last = curve == previousCurve ? previousControl : nil
                    controls.append((2 * x - (last?.0 ?? x), 2 * y - (last?.1 ?? y)))
                }
                for i in stride(from: 0, to: count - 2, by: 2) {
                    controls.append((operands[i] + dx, operands[i + 1] + dy))
                }
                previousCurve = curve
                previousControl = controls.last
                var last = (x, y)
                for point in controls + [(endX, endY)] {
                    cost += hypot(point.0 - last.0, point.1 - last.1)
                    last = point
                }
                if let (rx, ry) = radii, rx > 0, ry > 0, distance > 0 {
                    // SVG stretches undersized radii to reach the endpoints. Bound the
                    // corrected ellipse before handing the path to any native renderer.
                    let radius = max(rx, ry, distance * 0.5 * max(rx / ry, ry / rx))
                    guard radius <= 1024 else { return false }
                    cost += 2 * .pi * radius
                }
                guard cost <= 32_768, abs(endX) <= 2048, abs(endY) <= 2048 else { return false }
                x = endX
                y = endY
                if kind == "M" {
                    startX = x
                    startY = y
                    command = op.isLowercase ? "l" : "L"
                }
            }
        }

        private static func transformScale(_ text: String) -> Double? {
            let string = text as NSString
            var scale = 1.0, end = 0
            let operations = transform.matches(in: text, range: NSRange(location: 0, length: string.length))
            guard (1...8).contains(operations.count) else { return nil }
            for op in operations {
                let gap = string.substring(with: NSRange(location: end, length: op.range.location - end))
                guard gap.trimmingCharacters(in: separators).isEmpty,
                      let args = numbers(string.substring(with: op.range(at: 2))) else { return nil }
                switch string.substring(with: op.range(at: 1)) {
                case "translate" where (1...2).contains(args.count), "rotate" where [1, 3].contains(args.count): break
                case "scale" where (1...2).contains(args.count): scale *= max(1, args.map(abs).max() ?? 1)
                case "matrix" where args.count == 6:
                    let rows = max(abs(args[0]) + abs(args[2]), abs(args[1]) + abs(args[3]))
                    let columns = max(abs(args[0]) + abs(args[1]), abs(args[2]) + abs(args[3]))
                    scale *= max(1, sqrt(rows * columns))
                case "skewX" where args.count == 1, "skewY" where args.count == 1:
                    scale *= 1 + abs(tan(args[0] * .pi / 180))
                default: return nil
                }
                end = NSMaxRange(op.range)
            }
            return string.substring(from: end).trimmingCharacters(in: separators).isEmpty ? scale : nil
        }

        private static func validAttribute(_ key: String, _ value: String) -> Bool {
            switch key {
            case "d": return validPath(value)
            case "points": return validPath("M" + value) && value.utf8.allSatisfy { "0123456789eE+-., \t\r\n".utf8.contains($0) }
            case "stroke-dasharray":
                return value == "none" || numbers(value).map { $0.count <= 32 && $0.allSatisfy { $0 >= 0.25 } } == true
            case "opacity", "fill-opacity", "stroke-opacity", "stop-opacity":
                return bounded(value, limit: 1).map { $0 >= 0 } ?? false
            case "font-size", "stroke-width", "stroke-miterlimit":
                let raw = key != "stroke-miterlimit" && value.hasSuffix("px") ? String(value.dropLast(2)) : value
                return bounded(raw, limit: 128).map { $0 >= 0 } ?? false
            case "width", "height", "x", "y", "x1", "y1", "x2", "y2", "cx", "cy", "r", "rx", "ry", "fx", "fy",
                 "dx", "dy", "stroke-dashoffset", "offset", "letter-spacing":
                return bounded(value.hasSuffix("%") ? String(value.dropLast()) : value) != nil
            case "font-weight": return ["normal", "bold", "bolder", "lighter"].contains(value) || bounded(value, limit: 1000) != nil
            default: return true
            }
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            guard rejection == nil else { return }
            elementCount += 1
            guard elementCount <= 256, stack.count < 16 else { return fail(.complexity, parser) }
            if stack.isEmpty {
                guard name == "svg", Canvas(viewBox: attributes["viewBox"]) != nil else {
                    return fail(.malformed, parser)
                }
                guard !sawRoot else { return fail(.malformed, parser) }
                for key in ["width", "height"] {
                    // The native wide icon is 384 × 256 pixels.
                    if let raw = attributes[key], Self.bounded(raw, limit: 384).map({ $0 >= 1 }) != true {
                        return fail(.attribute(key), parser)
                    }
                }
                sawRoot = true
            } else if name == "svg" { return fail(.element(name), parser) }
            let opacity = Double(attributes["opacity"] ?? "1") ?? 1
            let layers = (stack.last?.layers ?? 0) + (opacity < 1 ? 1 : 0)
            var scale = stack.last?.scale ?? 1
            for key in ["transform", "gradientTransform"] {
                if let value = attributes[key] {
                    guard let multiplier = Self.transformScale(value) else { return fail(.attribute(key), parser) }
                    scale *= multiplier
                }
            }
            guard layers <= 8, scale <= 16 else { return fail(.complexity, parser) }
            stack.append((layers, scale))
            guard WorktreeDrawingSVG.elements.contains(name) else { return fail(.element(name), parser) }
            for (key, value) in attributes.sorted(by: { $0.key < $1.key }) {
                guard WorktreeDrawingSVG.attributes.contains(key), Self.validAttribute(key, value) else { return fail(.attribute(key), parser) }
                if key == "id" { ids.insert(value) }
                guard WorktreeDrawingSVG.paintAttributes.contains(key) else { continue }
                if WorktreeDrawingSVG.tokens.contains(value) { continue }
                if value.hasPrefix("url(#"), value.hasSuffix(")") {
                    let id = String(value.dropFirst(5).dropLast())
                    if !id.isEmpty, id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) {
                        references.append(id)
                        continue
                    }
                }
                return fail(.paint(value), parser)
            }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) { _ = stack.popLast() }

        /// Linux's parser recovers from errors and still returns true from
        /// parse(), so a reported error must reject the drawing by itself.
        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            fail(.malformed, parser)
        }

        func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
            fail(.malformed, parser)
        }

        private func fail(_ reason: Rejection, _ parser: XMLParser) {
            if rejection == nil { rejection = reason }
            parser.abortParsing()
        }
    }
}
