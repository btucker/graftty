import GrafttyProtocol
import SwiftUI

/// The sizes of the side panel that the shared metrics leave to its builder.
struct PanelMetrics {
    let shared: ConversationMetrics
    let insets: EdgeInsets
    let kickerHeight: CGFloat
    let spaceAfterKicker: CGFloat
    let status: ConversationMetrics.TextSize
    let spaceBeforeStatus: CGFloat
    let spaceBeforeBody: CGFloat
    let bodyBottom: CGFloat
    let fade: CGFloat

    /// How far away the panel starts when it comes in.
    static let entrance: CGFloat = 48
    /// A panel narrower than this has less room at its sides.
    static let roomyWidth: CGFloat = 628
    static let closeTarget: CGFloat = 32
    static let closeInsets = EdgeInsets(top: 14, leading: 0, bottom: 0, trailing: 12)
    static let textWidth: CGFloat = 680
    static let dash = CGSize(width: 48, height: 4)
    static let dashGap: CGFloat = 12
    static let numberWidth: CGFloat = 28
    static let signWidth: CGFloat = 20
    static let linePadding: CGFloat = 1
    static let spaceBetweenFiles: CGFloat = 26
    static let pictureRadius: CGFloat = 12
    static let picturePadding: CGFloat = 16
    static let shortestPage: CGFloat = 480
    /// Above a sheet, some of the conversation always shows.
    static let sheetTop: CGFloat = 10
    static let sheetPull: CGFloat = 7

    static func mac(width: CGFloat) -> Self {
        let side: CGFloat = width < roomyWidth ? 24 : 40
        return .init(shared: .mac, insets: .init(top: 18, leading: side, bottom: 0, trailing: side), kickerHeight: 32, spaceAfterKicker: 10,
                     status: .init(size: 16, line: 22), spaceBeforeStatus: 8, spaceBeforeBody: 22, bodyBottom: 32, fade: 24)
    }

    static let sheet = Self(shared: .phone, insets: .init(top: 16, leading: 16, bottom: 0, trailing: 16), kickerHeight: 0, spaceAfterKicker: 0,
                            status: ConversationMetrics.phone.small, spaceBeforeStatus: 0, spaceBeforeBody: 8, bodyBottom: 16, fade: 0)
}

struct PanelStyle {
    let theme: GhosttyThemeColors
    let palette: ConversationPalette
    let addedBand: Color
    /// Added and removed text is readable on the theme's background, so removed lines stand on that.
    var removedBand: Color { theme.background }

    init(theme: GhosttyThemeColors) {
        self.theme = theme
        palette = ConversationPalette(theme: theme)
        let band = Self.addedBand(.init(theme: theme))
        addedBand = Color(.sRGB, red: band.r, green: band.g, blue: band.b)
    }

    /// The raised surface, or as near to it as added text stays readable.
    static func addedBand(_ shades: ConversationPalette.Shades) -> GhosttyThemeColors.RGB {
        let from = shades.sunk, to = shades.raised
        for amount in stride(from: 1, to: 0, by: -0.1) {
            let band = GhosttyThemeColors.RGB(r: from.r + (to.r - from.r) * amount, g: from.g + (to.g - from.g) * amount, b: from.b + (to.b - from.b) * amount)
            if GhosttyThemeColors.contrastRatio(shades.added, band) >= ConversationPalette.Shades.minimumContrast { return band }
        }
        return from
    }
}
