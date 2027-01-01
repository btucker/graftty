import GrafttyProtocol
import SwiftUI

/// The conversation's colors, from the Ghostty theme. Each one has one job.
/// All text colors are readable on the theme's background and on `sunk`. On
/// `raised`, use `text`, `quiet`, `needsYou` or `link`. On `selected`, use `text`.
public struct ConversationPalette: Sendable, Equatable {
    public let text: Color
    /// Something needs the user. Nothing else is outlined in it.
    public let needsYou: Color
    /// The user's words, their pick and the main action.
    public let yours: Color
    /// Words that act when they are pressed.
    public let link: Color
    public let failed: Color
    public let quiet: Color
    public let dim: Color
    public let sunk: Color
    public let raised: Color
    public let selected: Color
    public let added: Color
    public let removed: Color

    public init(theme: GhosttyThemeColors) {
        let shades = Shades(theme: theme)
        func color(_ rgb: GhosttyThemeColors.RGB) -> Color { Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b) }
        text = color(shades.text)
        needsYou = color(shades.needsYou)
        yours = color(shades.yours)
        link = color(shades.link)
        failed = color(shades.failed)
        quiet = color(shades.quiet)
        dim = color(shades.dim)
        sunk = color(shades.sunk)
        raised = color(shades.raised)
        selected = color(shades.selected)
        added = color(shades.added)
        removed = color(shades.removed)
    }
}

extension ConversationPalette {
    struct Shades {
        typealias RGB = GhosttyThemeColors.RGB

        static let minimumContrast = 4.5
        private static let black = RGB(r: 0, g: 0, b: 0)
        private static let white = RGB(r: 1, g: 1, b: 1)

        let text, needsYou, yours, link, failed, quiet, dim, sunk, raised, selected, added, removed: RGB

        init(theme: GhosttyThemeColors) {
            let background = theme.backgroundRGB
            // Black or white always reaches 4.5 on any background. Every surface
            // has to stay readable with that same ink.
            let ink = GhosttyThemeColors.contrastRatio(Self.black, background) >= GhosttyThemeColors.contrastRatio(Self.white, background)
                ? Self.black : Self.white
            func surface(toward target: RGB, _ amount: Double) -> RGB {
                Self.first(stride(from: amount, through: 0, by: -amount / 20).lazy.map { Self.mix(background, target, $0) }) {
                    GhosttyThemeColors.contrastRatio(ink, $0) >= Self.minimumContrast
                } ?? background
            }
            let sunk = surface(toward: Self.black, theme.isDark ? 0.26 : 0.05)
            let raised = surface(toward: theme.foregroundRGB, 0.095)
            let selected = surface(toward: theme.foregroundRGB, 0.22)
            func readable(_ color: RGB, on surfaces: [RGB]) -> RGB {
                Self.first(stride(from: 0, through: 1, by: 0.02).lazy.map { Self.mix(color, ink, $0) }) { shade in
                    surfaces.allSatisfy { GhosttyThemeColors.contrastRatio(shade, $0) >= Self.minimumContrast }
                } ?? ink
            }
            let base = [background, sunk]
            func palette(_ index: Int, dark: UInt32, light: UInt32) -> RGB {
                let value = theme.isDark ? dark : light
                return theme.ansiPalette[index] ?? RGB(r: Double((value >> 16) & 0xff) / 255, g: Double((value >> 8) & 0xff) / 255,
                                                       b: Double(value & 0xff) / 255)
            }
            let red = readable(palette(1, dark: 0xe06c75, light: 0xcf222e), on: base)
            self.sunk = sunk
            self.raised = raised
            self.selected = selected
            text = readable(theme.foregroundRGB, on: base + [raised, selected])
            needsYou = readable(palette(3, dark: 0xf0c674, light: 0x9a6700), on: base + [raised])
            let blue = palette(4, dark: 0x81a2be, light: 0x0969da)
            yours = readable(blue, on: base)
            link = readable(blue, on: base + [raised])
            failed = red
            quiet = readable(Self.mix(background, theme.foregroundRGB, 0.68), on: base + [raised])
            dim = readable(Self.mix(background, theme.foregroundRGB, 0.37), on: base)
            added = readable(palette(2, dark: 0x98c379, light: 0x1a7f37), on: base)
            removed = red
        }

        private static func first(_ candidates: some Sequence<RGB>, where fits: (RGB) -> Bool) -> RGB? { candidates.first(where: fits) }

        private static func mix(_ from: RGB, _ to: RGB, _ amount: Double) -> RGB {
            RGB(r: from.r + (to.r - from.r) * amount, g: from.g + (to.g - from.g) * amount, b: from.b + (to.b - from.b) * amount)
        }
    }
}
