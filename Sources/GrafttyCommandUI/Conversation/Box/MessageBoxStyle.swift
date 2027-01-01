import GrafttyProtocol
import SwiftUI

/// What every part of the message box draws with, and the sizes that the shared metrics leave to it.
struct MessageBoxStyle {
    let isPhone: Bool
    let theme: GhosttyThemeColors
    let palette: ConversationPalette

    init(theme: GhosttyThemeColors, isPhone: Bool = Self.isPhoneByDefault) {
        self.isPhone = isPhone
        self.theme = theme
        palette = ConversationPalette(theme: theme)
    }

    #if os(macOS)
    static let isPhoneByDefault = false
    #else
    static let isPhoneByDefault = true
    #endif

    private func value<Value>(_ mac: Value, _ phone: Value) -> Value { isPhone ? phone : mac }

    var metrics: ConversationMetrics { value(.mac, .phone) }

    // MARK: Around the box

    var outerInsets: EdgeInsets {
        value(.init(top: 16, leading: metrics.leadingPadding, bottom: 16, trailing: metrics.trailingPadding), .init(top: 7, leading: 12, bottom: 0, trailing: 12))
    }
    /// Under the box on iPhone while the controls are away.
    var typingBottom: CGFloat { value(0, 8) }
    var controlsInsets: EdgeInsets { value(.init(top: 6, leading: 4, bottom: 0, trailing: 4), .init(top: 2, leading: 2, bottom: 0, trailing: 0)) }

    // MARK: The box

    let border: CGFloat = 1
    var radius: CGFloat { value(16, 23) }
    var fieldInset: CGFloat { value(6, 1) }
    var attachmentsTop: CGFloat { value(0, 10) }
    var fieldGap: CGFloat { value(4, 0) }
    var circle: CGFloat { value(32, metrics.mainButtonHeight) }
    var target: CGFloat { value(32, metrics.mainButtonTarget) }
    /// Brings the circles of Stop and Send together, whose targets are wider.
    var buttonOverlap: CGFloat { value(0, -6) }
    var arrow: CGFloat { value(15, 17) }
    var stopSquare: CGFloat { value(12, 13) }
    var stopRadius: CGFloat { value(2, 2.5) }
    var textInsets: EdgeInsets { value(.init(top: 6, leading: 6, bottom: 6, trailing: 6), .init(top: 11, leading: 0, bottom: 11, trailing: 6)) }
    var maximumTextHeight: CGFloat { value(196, 110) }
    let takeRadius: CGFloat = 5
    let takePadding: CGFloat = 6

    /// The Mac's editor and iPhone's keep this much beside each line.
    let lineFragmentPadding: CGFloat = 5
    #if os(macOS)
    /// The Mac's editor starts at its first letter, which a line of text does not.
    var editorTop: CGFloat { max(0, metrics.body.line - metrics.body.size * 1.2) / 2 }
    let editorInset: CGFloat = 0
    #else
    let editorTop: CGFloat = 0
    /// What iPhone's editor keeps above and below its text.
    let editorInset: CGFloat = 8
    #endif
    /// The hidden copy that sets the height needs no more than fills the box.
    let measuredCharacters = 4_000

    // MARK: The line above and the row beneath

    var noticeInsets: EdgeInsets { value(.init(top: 0, leading: 4, bottom: 12, trailing: 4), .init(top: 2, leading: 4, bottom: 10, trailing: 4)) }
    let noticeGap: CGFloat = 14
    let warning: CGFloat = 15
    let warningGap: CGFloat = 10
    let buttonPadding = EdgeInsets(top: 7, leading: 15, bottom: 7, trailing: 15)
    let pillPadding: CGFloat = 16
    let pillSpace: CGFloat = 8
    let pendingMaximumHeight: CGFloat = 180
    let pendingLines = 3
    var controlHeight: CGFloat { value(26, metrics.mainButtonTarget) }
    let controlPadding: CGFloat = 8
    let controlGap: CGFloat = 6
    var controlSpacing: CGFloat { value(2, 0) }
    let controlRadius: CGFloat = 7
    let chevron: CGFloat = 9
    var ring: CGFloat { value(16, 18) }
    let ringLine: CGFloat = 2

    // MARK: Menus

    let menuRadius: CGFloat = 12
    var menuInsets: EdgeInsets { value(.init(top: 11, leading: 13, bottom: 13, trailing: 13), .init(top: 0, leading: 16, bottom: 16, trailing: 16)) }
    let menuWidth: CGFloat = 320
    let commandsWidth: CGFloat = 460
    let menuSpace: CGFloat = 8
    let menuMaximumHeight: CGFloat = 420
    let menuMinimumHeight: CGFloat = 160
    /// Kept free above a tall menu, for the header and the first lines of the conversation.
    let menuHeadroom: CGFloat = 168
    let sheetStartHeight: CGFloat = 300
    let sectionSpace: CGFloat = 12
    var titleInset: CGFloat { value(4, 0) }
    let titleSpace: CGFloat = 6
    var choiceInsets: EdgeInsets { value(.init(top: 6, leading: 11, bottom: 6, trailing: 11), .init(top: 5, leading: 11, bottom: 5, trailing: 11)) }
    var choiceMinimumHeight: CGFloat { value(0, 48) }
    var plainInsets: EdgeInsets { value(choiceInsets, .init(top: 10, leading: 0, bottom: 10, trailing: 0)) }
    let choiceGap: CGFloat = 10
    var mark: CGFloat { value(16, 20) }
    let markLine: CGFloat = 1.5
    var pickedMarkLine: CGFloat { value(5, 6) }
    var meter: CGFloat { value(4, 6) }
}

struct MessageBoxPressStyle: ButtonStyle {
    let style: MessageBoxStyle

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? style.isPhone ? 0.7 : 0.85 : 1)
    }
}

/// An outlined button with words.
struct MessageBoxOutlinedButton: View {
    let title: String
    let style: MessageBoxStyle
    var isQuiet = false
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: style.isPhone ? style.target / 2 : style.metrics.mainButtonRadius, style: .circular)
        Button(action: action) {
            Group {
                if style.isPhone {
                    Text(title).conversationText(style.metrics.small).padding(.horizontal, style.pillPadding).frame(minHeight: style.target)
                } else {
                    Text(title).conversationText(style.metrics.body, weight: ConversationMetrics.strong).padding(style.buttonPadding)
                }
            }
            .foregroundStyle(isQuiet ? style.palette.text : style.palette.yours)
            .background(isHovered ? isQuiet ? style.palette.selected : style.palette.raised : .clear, in: shape)
            .overlay { shape.strokeBorder(style.palette.yours, lineWidth: style.border) }
            .contentShape(shape)
        }
        .buttonStyle(MessageBoxPressStyle(style: style))
        .onHover { isHovered = $0 && !style.isPhone }
        .fixedSize()
    }
}
