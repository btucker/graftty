import Foundation

/// Pure-Swift OKLab / OKLCH color conversions shared by worktree drawing
/// rendering (`GrafttyKit`) and header wash tinting (`GrafttyCommandUI`).
public enum OKLCHColor {
    public struct RGB: Equatable, Sendable {
        public let red: Double
        public let green: Double
        public let blue: Double

        public init(red: Double, green: Double, blue: Double) {
            self.red = red
            self.green = green
            self.blue = blue
        }

        public var hex: String {
            String(
                format: "#%02x%02x%02x",
                Int((min(max(red, 0), 1) * 255).rounded()),
                Int((min(max(green, 0), 1) * 255).rounded()),
                Int((min(max(blue, 0), 1) * 255).rounded())
            )
        }
    }

    public static func sRGB(lightness: Double, chroma: Double, hue: Double) -> RGB {
        let radians = hue * .pi / 180
        let a = chroma * cos(radians)
        let b = chroma * sin(radians)
        let l = pow(lightness + 0.3963377774 * a + 0.2158037573 * b, 3)
        let m = pow(lightness - 0.1055613458 * a - 0.0638541728 * b, 3)
        let s = pow(lightness - 0.0894841775 * a - 1.2914855480 * b, 3)
        func encode(_ value: Double) -> Double {
            let clamped = min(max(value, 0), 1)
            return clamped <= 0.0031308 ? 12.92 * clamped : 1.055 * pow(clamped, 1 / 2.4) - 0.055
        }
        return RGB(
            red: encode(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s),
            green: encode(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s),
            blue: encode(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s)
        )
    }

    public static func hex(lightness: Double, chroma: Double, hue: Double) -> String {
        sRGB(lightness: lightness, chroma: chroma, hue: hue).hex
    }

    public static func oklab(red: Double, green: Double, blue: Double) -> (a: Double, b: Double) {
        func linear(_ value: Double) -> Double {
            let v = min(max(value, 0), 1)
            return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        let (r, g, b) = (linear(red), linear(green), linear(blue))
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        return (
            1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
            0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        )
    }

    public static func hue(red: Double, green: Double, blue: Double, minChroma: Double = 0.04) -> Double? {
        let (a, b) = oklab(red: red, green: green, blue: blue)
        guard (a * a + b * b).squareRoot() > minChroma else { return nil }
        let angle = atan2(b, a) * 180 / .pi
        return angle < 0 ? angle + 360 : angle
    }

    /// Computes the chroma-weighted OKLCH hue of premultiplied-last sRGB RGBA8 pixels.
    /// Returns nil when pixels are neutral or opposing hues cancel below `minResultantChroma`.
    public static func dominantHue(
        premultipliedRGBA bytes: [UInt8],
        minAlpha: UInt8 = 1,
        weightByChroma: Bool = false,
        minResultantChroma: Double = 0
    ) -> Double? {
        var sumA = 0.0, sumB = 0.0, weight = 0.0
        for offset in stride(from: 0, to: bytes.count - (bytes.count % 4), by: 4) where bytes[offset + 3] >= minAlpha {
            let alpha = Double(bytes[offset + 3]) / 255
            let (a, b) = oklab(
                red: Double(bytes[offset]) / 255 / alpha,
                green: Double(bytes[offset + 1]) / 255 / alpha,
                blue: Double(bytes[offset + 2]) / 255 / alpha
            )
            let chroma = (a * a + b * b).squareRoot()
            guard chroma > 0.04 else { continue }
            let w = weightByChroma ? chroma * alpha : alpha
            sumA += a * w
            sumB += b * w
            weight += w
        }
        guard weight > 0 else { return nil }
        if minResultantChroma > 0, (sumA * sumA + sumB * sumB).squareRoot() / weight <= minResultantChroma {
            return nil
        }
        let hue = atan2(sumB, sumA) * 180 / .pi
        return hue < 0 ? hue + 360 : hue
    }
}
