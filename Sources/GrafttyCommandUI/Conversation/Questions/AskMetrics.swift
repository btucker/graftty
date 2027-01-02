import CoreText
import SwiftUI

/// The sizes inside a question that the shared metrics leave to its builder.
struct AskMetrics {
    let shared: ConversationMetrics
    let cardInsets: EdgeInsets
    let barInsets: EdgeInsets
    let outerInsets: EdgeInsets
    /// Text sits this far inside the edge of the choices.
    let textInset: CGFloat
    /// The reason is a detail on the Mac, and as large as the conversation on iPhone.
    let isReasonQuiet: Bool
    let gap: CGFloat
    /// Above the note.
    let fieldGap: CGFloat
    /// Between the note, the rule and the buttons, and around code.
    let footGap: CGFloat
    let choiceInsets: EdgeInsets
    let choiceMinHeight: CGFloat
    let mark: CGFloat
    let markLine: CGFloat = 1.5
    let pickedMarkLine: CGFloat
    let markGap: CGFloat = 10
    let codeInsets: EdgeInsets
    let codeRadius: CGFloat
    let noteInsets: EdgeInsets
    let noteRadius: CGFloat
    let noteMinHeight: CGFloat
    let noteMaxHeight: CGFloat
    let buttonInset: CGFloat = 14
    let buttonGap: CGFloat

    static let mac = Self(
        shared: .mac, cardInsets: .init(top: 12, leading: 13, bottom: 11, trailing: 13),
        barInsets: .init(top: 12, leading: 17, bottom: 13, trailing: 12),
        outerInsets: .init(top: 16, leading: ConversationMetrics.mac.leadingPadding, bottom: 16, trailing: ConversationMetrics.mac.trailingPadding),
        textInset: 4, isReasonQuiet: true, gap: 6, fieldGap: 12, footGap: 8, choiceInsets: .init(top: 6, leading: 11, bottom: 6, trailing: 11), choiceMinHeight: 0,
        mark: 16, pickedMarkLine: 5, codeInsets: .init(top: 8, leading: 10, bottom: 8, trailing: 10), codeRadius: 8,
        noteInsets: .init(top: 9, leading: 11, bottom: 9, trailing: 11), noteRadius: 8, noteMinHeight: 38, noteMaxHeight: 196, buttonGap: 10)

    static let phone = Self(
        shared: .phone, cardInsets: .init(top: 0, leading: 12, bottom: 12, trailing: 12),
        barInsets: .init(top: 12, leading: 17, bottom: 13, trailing: 12),
        outerInsets: .init(top: 7, leading: 12, bottom: 8, trailing: 12),
        textInset: 4, isReasonQuiet: false, gap: 8, fieldGap: 12, footGap: 8, choiceInsets: .init(top: 5, leading: 11, bottom: 5, trailing: 11), choiceMinHeight: 44,
        mark: 20, pickedMarkLine: 6, codeInsets: .init(top: 11, leading: 13, bottom: 11, trailing: 13), codeRadius: 12,
        noteInsets: .init(top: 12, leading: 15, bottom: 12, trailing: 7), noteRadius: 23, noteMinHeight: 46, noteMaxHeight: 110, buttonGap: 8)

    static let sheetHead: CGFloat = 34
    static let sheetHeadInset: CGFloat = 16
    static let grip = CGSize(width: 36, height: 5)
    static let gripTop: CGFloat = 7
    static let chipInsets = EdgeInsets(top: 5, leading: 12, bottom: 5, trailing: 12)
    static let chipRadius: CGFloat = 15
}

private struct AskText: ViewModifier {
    let size: ConversationMetrics.TextSize
    let weight: Font.Weight
    let design: Font.Design
    /// Follows Dynamic Type on iPhone. The Mac has none.
    @ScaledMetric private var scale: CGFloat = 1

    private static func naturalLine(_ size: CGFloat, design: Font.Design) -> CGFloat {
        guard let font = CTFontCreateUIFontForLanguage(design == .monospaced ? .userFixedPitch : .system, size, nil) else { return size }
        return (CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)).rounded(.up)
    }

    func body(content: Content) -> some View {
        let points = size.size * scale
        let space = max(0, size.line * scale - Self.naturalLine(points, design: design))
        content.font(.system(size: points, weight: weight, design: design)).lineSpacing(space).padding(.vertical, space / 2)
    }
}

extension View {
    /// Sets a shared text size with its exact line height.
    func askText(_ size: ConversationMetrics.TextSize, _ weight: Font.Weight = .regular, design: Font.Design = .default) -> some View {
        modifier(AskText(size: size, weight: weight, design: design))
    }
}

/// Gives its content the height it needs, up to a limit and to what is offered.
struct AskFit: Layout {
    var limit: CGFloat = .infinity
    /// Takes everything that is offered instead.
    var fills = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        if fills { return proposal.replacingUnspecifiedDimensions() }
        let natural = content.sizeThatFits(.init(width: proposal.width, height: nil))
        return CGSize(width: proposal.width ?? natural.width, height: min(natural.height, limit, proposal.height ?? .infinity))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: .init(bounds.size))
    }
}

/// Buttons in one line at the trailing edge. Those that don't fit go to the next line.
struct AskButtonRow: Layout {
    let gap: CGFloat

    private func lines(_ width: CGFloat, _ subviews: Subviews) -> [[(index: Int, size: CGSize)]] {
        var lines: [[(index: Int, size: CGSize)]] = [], used: CGFloat = 0
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.init(width: width, height: nil))
            if let last = lines.indices.last, used + gap + size.width <= width {
                lines[last].append((index, size))
                used += gap + size.width
            } else {
                lines.append([(index, size)])
                used = size.width
            }
        }
        return lines
    }

    private func height(_ line: [(index: Int, size: CGSize)]) -> CGFloat { line.map(\.size.height).max() ?? 0 }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity, lines = lines(width, subviews)
        let natural = lines.map { line -> CGFloat in
            let contentWidth = line.reduce(CGFloat.zero) { total, item in total + item.size.width }
            let spacing = gap * CGFloat(line.count - 1)
            return contentWidth + spacing
        }.max() ?? 0
        return CGSize(width: width.isFinite ? width : natural, height: lines.map(height).reduce(0, +) + gap * CGFloat(max(0, lines.count - 1)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for line in lines(bounds.width, subviews) {
            var x = bounds.maxX
            for item in line.reversed() {
                x -= item.size.width
                subviews[item.index].place(at: CGPoint(x: x, y: y + (height(line) - item.size.height) / 2), proposal: .init(item.size))
                x -= gap
            }
            y += height(line) + gap
        }
    }
}
