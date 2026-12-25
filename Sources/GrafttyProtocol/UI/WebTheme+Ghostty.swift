import Foundation

extension WebTheme {
    /// The colours the Mac paints with, for a browser.
    public init(_ theme: GhosttyThemeColors) {
        typealias RGB = GhosttyThemeColors.RGB
        func hex(_ color: RGB) -> String { OKLCHColor.RGB(red: color.r, green: color.g, blue: color.b).hex }
        let palette = (0..<16).compactMap { theme.ansiPalette[$0] }
        self.init(isDark: theme.isDark, background: hex(theme.backgroundRGB), foreground: hex(theme.foregroundRGB),
                  sidebar: hex(theme.sidebarBackgroundRGB), selected: hex(theme.highlightedWorktreeBackgroundRGB),
                  raised: hex(theme.contextBackgroundRGB), code: hex(theme.chatCodeBackgroundRGB), accent: hex(theme.chatTintRGB),
                  userBubble: hex(theme.chatUserBubbleBackgroundRGB), userBubbleText: hex(theme.chatUserBubbleForegroundRGB),
                  palette: palette.count == 16 ? palette.map(hex) : [], fontFamilies: theme.font.families)
    }
}
