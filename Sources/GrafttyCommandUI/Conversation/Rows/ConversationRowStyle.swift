import GrafttyProtocol
import SwiftUI

/// What the rows of one conversation share.
@MainActor struct ConversationRowContext {
    let model: ConversationModel
    let open: ConversationOpenRows
    let agentName: String
    let theme: GhosttyThemeColors
    let palette: ConversationPalette
    let openTerminal: @MainActor () -> Void
    var place: ConversationPlace?
    /// Where the text's relative links start, when it is a file's.
    var folder: String?
    #if os(macOS)
    let metrics = ConversationMetrics.mac
    #else
    let metrics = ConversationMetrics.phone
    #endif
}

extension ConversationRowContext {
    func isMarked(_ part: ConversationPart) -> Bool { place?.markedRowID == part.place.rowID }
}

/// The mockup's spaces inside the rows.
extension ConversationMetrics {
    #if os(macOS)
    private static func value(mac: CGFloat, phone: CGFloat) -> CGFloat { mac }
    #else
    private static func value(mac: CGFloat, phone: CGFloat) -> CGFloat { phone }
    #endif

    static let blockSpacing = value(mac: 10, phone: 11)
    static let listIndent = value(mac: 20, phone: 22)
    static let itemSpacing = value(mac: 5, phone: 6)
    static let spaceBeforeList = value(mac: 4, phone: 5)
    static let spaceAfterName: CGFloat = 3
    static let spaceBeforeSteps = value(mac: 12, phone: 8)
    static let spaceAfterSteps = value(mac: 14, phone: 8)
    static let spaceBeforeAdded: CGFloat = 10
    static let spaceAfterResults: CGFloat = 12
    static let bubblePadding = EdgeInsets(top: 10, leading: 14, bottom: 10, trailing: 14)
    static let stepIndent: CGFloat = 14
    static let stepPadding = EdgeInsets(top: 3, leading: 6, bottom: 3, trailing: 6)
    static let codeRadius = value(mac: 8, phone: 12)
    static let codePadding = EdgeInsets(top: value(mac: 8, phone: 11), leading: value(mac: 10, phone: 13),
                                        bottom: value(mac: 8, phone: 11), trailing: value(mac: 10, phone: 13))
    static let smallRadius: CGFloat = 4
    static let linkSpacing: CGFloat = 12
    static let cellPadding = EdgeInsets(top: value(mac: 7, phone: 9), leading: 0, bottom: value(mac: 7, phone: 9),
                                        trailing: value(mac: 14, phone: 10))
    static let hairline: CGFloat = 1
    static let tallestPicture: CGFloat = 320
    /// How far a tap may miss a small button.
    static let touchMargin = value(mac: 0, phone: 12)

    /// A longer line shows its beginning first. 70,000 characters take 90 ms to lay out as text that can
    /// be selected and 30 ms otherwise, so the whole line can only be copied.
    static let longestLine = 8_000
    static let shownOfLongLine = 2_000
}

extension ConversationPalette {
    var hairline: Color { text.opacity(0.15) }
}

private struct ConversationTextStyle: ViewModifier {
    let size: ConversationMetrics.TextSize
    let weight: Font.Weight
    let design: Font.Design
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    func body(content: Content) -> some View {
        // The system's own lines are this much taller than the letters.
        let space = max(0, size.line - size.size * 1.2) * scale
        content
            .font(.system(size: size.size * scale, weight: weight, design: design))
            .lineSpacing(space)
            .padding(.vertical, space / 2)
    }
}

extension View {
    func conversationText(_ size: ConversationMetrics.TextSize, weight: Font.Weight = .regular, design: Font.Design = .default) -> some View {
        modifier(ConversationTextStyle(size: size, weight: weight, design: design))
    }

    /// Fills the width of its row from the left.
    func leading() -> some View { frame(maxWidth: .infinity, alignment: .leading) }
}

/// A word that acts.
struct ConversationLinkStyle: ButtonStyle {
    let context: ConversationRowContext
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .conversationText(context.metrics.small)
            .foregroundStyle(context.palette.yours)
            .underline(isHovered)
            .opacity(configuration.isPressed ? 0.6 : 1)
            .contentShape(Rectangle().inset(by: -ConversationMetrics.touchMargin))
            .onHover { isHovered = $0 }
    }
}

/// A quiet line that lights up under the pointer.
struct ConversationQuietStyle: ButtonStyle {
    let context: ConversationRowContext
    var fills = false
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        let isLit = isHovered || configuration.isPressed
        configuration.label
            .foregroundStyle(isLit ? context.palette.text : context.palette.quiet)
            .background(fills && isLit ? context.palette.raised : .clear, in: RoundedRectangle(cornerRadius: ConversationMetrics.smallRadius))
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
    }
}

/// Text that says its beginning first when one of its lines is very long.
struct ConversationLongText: View {
    let text: AttributedString
    let id: String
    let partID: String
    let context: ConversationRowContext

    init(_ text: AttributedString, id: String, partID: String, context: ConversationRowContext) {
        self.text = text
        self.id = id + "-all"
        self.partID = partID
        self.context = context
    }

    var body: some View {
        if text.characters.count <= ConversationMetrics.longestLine {
            Text(text).textSelection(.enabled)
        } else {
            let isOpen = context.open.ids.contains(id)
            VStack(alignment: .leading, spacing: ConversationMetrics.itemSpacing) {
                if isOpen {
                    Text(text)
                } else {
                    Text(AttributedString(text.characters.prefix(ConversationMetrics.shownOfLongLine)) + "…").textSelection(.enabled)
                }
                HStack(spacing: ConversationMetrics.linkSpacing) {
                    Button(isOpen ? "Show less" : "Show all \(text.characters.count.formatted()) characters") { context.open.toggle(id, in: partID) }
                    Button("Copy") { ConversationClipboard.copy(String(text.characters)) }
                }
                .buttonStyle(ConversationLinkStyle(context: context))
            }
        }
    }
}

enum ConversationClipboard {
    @MainActor static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }
}

/// The sunk box of code, which parts of one block share.
struct ConversationCodeBox: ViewModifier {
    let context: ConversationRowContext
    var joinsAbove = false
    var joinsBelow = false

    func body(content: Content) -> some View {
        let top = joinsAbove ? 0 : ConversationMetrics.codeRadius, bottom = joinsBelow ? 0 : ConversationMetrics.codeRadius
        var padding = ConversationMetrics.codePadding
        if joinsAbove { padding.top = 0 }
        if joinsBelow { padding.bottom = 0 }
        return content
            .leading()
            .padding(padding)
            .background(context.palette.sunk, in: UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: bottom,
                                                                         bottomTrailingRadius: bottom, topTrailingRadius: top))
    }
}
