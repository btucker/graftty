import Testing
@testable import GrafttyProtocol

struct WebThemeTests {
    private typealias RGB = GhosttyThemeColors.RGB
    private static func gray(_ value: Double) -> RGB { RGB(r: value, g: value, b: value) }

    @Test("@spec WEB-16.1: When the web client asks for the theme, the application shall send the colours and fonts resolved from the host's Ghostty configuration, with the contrast rules native Chat uses already applied.")
    func sendsTheMacsOwnColours() {
        let palette = Dictionary(uniqueKeysWithValues: (0..<16).map { ($0, RGB(r: 0.5, g: 0.6, b: Double($0) / 15)) })
        let colors = GhosttyThemeColors(backgroundRGB: Self.gray(0.2), foregroundRGB: Self.gray(1), ansiPalette: palette,
                                        font: GhosttyFontOptions(families: ["Fira Code", "Menlo"]))
        let theme = WebTheme(colors)
        #expect(theme.isDark)
        #expect(theme.background == "#333333")
        #expect(theme.foreground == "#ffffff")
        #expect(theme.sidebar == "#424242")
        #expect(theme.selected == "#606060")
        #expect(theme.palette.count == 16)
        #expect(theme.palette[15] == "#8099ff")
        #expect(theme.fontFamilies == ["Fira Code", "Menlo"])
        // ANSI blue is too close to this background, so accents use the text colour as they do natively.
        #expect(WebTheme(GhosttyThemeColors(backgroundRGB: Self.gray(0.2), foregroundRGB: Self.gray(1), paletteBlueRGB: Self.gray(0.25))).accent == "#ffffff")
    }

    @Test func leavesOutAnIncompletePalette() {
        #expect(WebTheme(.fallback).palette.isEmpty)
    }
}
