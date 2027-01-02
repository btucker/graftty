import SwiftUI

/// Every size in the conversation. No view has its own.
public struct ConversationMetrics: Sendable, Equatable {
    public struct TextSize: Sendable, Equatable {
        public let size: CGFloat
        public let line: CGFloat
    }

    public enum Arrangement: Sendable, Equatable {
        case sideBySide
        /// The panel and the question open over the conversation, as on iPhone.
        case stacked
    }

    public let body: TextSize
    public let small: TextSize
    public let detail: TextSize
    public let questionTitle: TextSize
    public let panelTitle: TextSize
    public let inlineCode: TextSize
    public let stepCode: TextSize
    public let leadingPadding: CGFloat
    public let trailingPadding: CGFloat
    public let messageSpacing: CGFloat
    public let bubbleRadius: CGFloat
    /// The radius of the bubble's corner at its sender.
    public let bubbleTailRadius: CGFloat
    public let questionRadius: CGFloat
    public let questionOutline: CGFloat
    public let choiceRadius: CGFloat
    public let mainButtonHeight: CGFloat
    public let mainButtonRadius: CGFloat
    public let mainButtonTarget: CGFloat
    public let headerHeight: CGFloat

    public static let mac = Self(
        body: .init(size: 14, line: 20), small: .init(size: 13, line: 18), detail: .init(size: 13, line: 18),
        questionTitle: .init(size: 16, line: 22), panelTitle: .init(size: 24, line: 30),
        inlineCode: .init(size: 13, line: 18), stepCode: .init(size: 13, line: 18),
        leadingPadding: 24, trailingPadding: 20, messageSpacing: 18, bubbleRadius: 14, bubbleTailRadius: 14,
        questionRadius: 12, questionOutline: 1, choiceRadius: 8,
        mainButtonHeight: 36, mainButtonRadius: 8, mainButtonTarget: 36, headerHeight: 52)

    public static let phone = Self(
        body: .init(size: 17, line: 22), small: .init(size: 15, line: 20), detail: .init(size: 13, line: 18),
        questionTitle: .init(size: 20, line: 25), panelTitle: .init(size: 17, line: 22),
        inlineCode: .init(size: 15, line: 20), stepCode: .init(size: 13, line: 18),
        leadingPadding: 18, trailingPadding: 18, messageSpacing: 18, bubbleRadius: 17, bubbleTailRadius: 5,
        questionRadius: 16, questionOutline: 1, choiceRadius: 12,
        mainButtonHeight: 34, mainButtonRadius: 17, mainButtonTarget: 44, headerHeight: 54)

    public static let strong = Font.Weight.semibold
    public static let bubbleWidthFraction: CGFloat = 0.86
    public static let maximumTextWidth: CGFloat = 720
    public static let maximumBoxWidth: CGFloat = 764
    public static let minimumConversationWidth: CGFloat = 380
    public static let maximumConversationWidth: CGFloat = 540
    public static let conversationFraction: CGFloat = 0.303
    public static let minimumPanelWidth: CGFloat = 480
    /// How much of the column stays conversation on the Mac while a question is open.
    public static let minimumConversationHeightFraction: CGFloat = 1 / 3

    public static func arrangement(width: CGFloat) -> Arrangement {
        width >= minimumConversationWidth + minimumPanelWidth ? .sideBySide : .stacked
    }

    /// The conversation's width beside an open panel. Its share counts from the whole window with its sidebar,
    /// and the panel keeps its minimum of the screen's own width.
    public static func conversationWidth(screen: CGFloat, window: CGFloat? = nil) -> CGFloat {
        let share = min(max((window ?? screen) * conversationFraction, minimumConversationWidth), maximumConversationWidth)
        return min(share, screen - minimumPanelWidth)
    }
}
