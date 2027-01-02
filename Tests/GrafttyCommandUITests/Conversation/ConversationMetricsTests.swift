import GrafttyProtocol
import SwiftUI
import Testing
@testable import GrafttyCommandUI

struct ConversationMetricsTests {
    typealias RGB = GhosttyThemeColors.RGB

    private static func theme(_ background: UInt32, _ foreground: UInt32, _ palette: [Int: UInt32]) -> GhosttyThemeColors {
        func rgb(_ value: UInt32) -> RGB {
            RGB(r: Double((value >> 16) & 0xff) / 255, g: Double((value >> 8) & 0xff) / 255, b: Double(value & 0xff) / 255)
        }
        return GhosttyThemeColors(backgroundRGB: rgb(background), foregroundRGB: rgb(foreground), ansiPalette: palette.mapValues(rgb))
    }

    private static let colors: [Int: UInt32] = [1: 0xe06c75, 2: 0x98c379, 3: 0xf0c674, 4: 0x81a2be]
    private static let themes = [
        theme(0x282c34, 0xffffff, colors), theme(0xffffff, 0x24292f, colors), theme(0xfdf6e3, 0x657b83, [:]),
        // Low contrast: gray on gray, where neither black nor white has much to spare.
        theme(0x777777, 0x888888, [1: 0x807070, 2: 0x708070, 3: 0x808070, 4: 0x707080]), theme(0x000000, 0x000000, [:]),
    ]

    @Test("@spec CHAT-1.30: While the theme's own colors have too little contrast, the application shall adjust conversation text to at least 4.5 to 1.",
          arguments: themes)
    func textIsReadable(theme: GhosttyThemeColors) {
        let shades = ConversationPalette.Shades(theme: theme)
        for surface in [theme.backgroundRGB, shades.sunk] {
            for text in [shades.text, shades.quiet, shades.dim, shades.needsYou, shades.yours, shades.link, shades.failed, shades.added, shades.removed] {
                #expect(GhosttyThemeColors.contrastRatio(text, surface) >= 4.5)
            }
        }
        for surface in [shades.raised, shades.selected] {
            #expect(GhosttyThemeColors.contrastRatio(shades.text, surface) >= 4.5)
        }
        for text in [shades.quiet, shades.needsYou, shades.link] {
            #expect(GhosttyThemeColors.contrastRatio(text, shades.raised) >= 4.5)
        }
    }

    @Test func aReadableThemeKeepsItsColors() {
        let theme = Self.themes[0]
        let shades = ConversationPalette.Shades(theme: theme)
        #expect(shades.text == theme.foregroundRGB)
        #expect(shades.needsYou == theme.ansiPalette[3])
        #expect(shades.yours == theme.ansiPalette[4])
        #expect(shades.added == theme.ansiPalette[2])
    }

    @Test("@spec CHAT-1.31: While the window has no room for a 380 point conversation beside a 480 point panel, the application shall use the iPhone arrangement.")
    func widthDecidesTheArrangement() {
        #expect(ConversationMetrics.arrangement(width: 859) == .stacked)
        #expect(ConversationMetrics.arrangement(width: 860) == .sideBySide)
    }

    @Test("""
    @spec CHAT-8.1: While a panel is open beside the conversation, the application shall give the conversation 30.3 percent of the whole window, \
    from 380 to 540 points, and shall keep 480 points of its own width for the panel.
    """, arguments: [
        (860, nil, 380), (1240, nil, 380), (1500, nil, 454.5), (1920, nil, 540),
        (1208, 1440, 436), (900, 1800, 420), (860, 3000, 380),
    ] as [(CGFloat, CGFloat?, CGFloat)])
    func theConversationTakesItsShareOfTheWindow(screen: CGFloat, window: CGFloat?, conversation: CGFloat) {
        let width = ConversationMetrics.conversationWidth(screen: screen, window: window)
        #expect(abs(width - conversation) < 0.5)
        #expect(screen - width >= 480)
    }

    @Test func reduceMotionRemovesMovement() {
        #expect(ConversationMotion.animation(ConversationMotion.move, reduceMotion: true) == nil)
        #expect(ConversationMotion.animation(ConversationMotion.move, reduceMotion: false) == .easeOut(duration: 0.2))
    }
}
