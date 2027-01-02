import GrafttyProtocol
import SwiftUI

/// An agent's Markdown. Tables, code and long words wrap, so nothing is wider than the row.
struct ConversationMarkdownView: View {
    let text: String
    let part: ConversationPart
    let context: ConversationRowContext
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1
    @Environment(\.openURL) private var openURL

    private typealias Block = AgentChatMarkdown.Block

    @MainActor private enum Parsed {
        final class Blocks { let blocks: [AgentChatMarkdown.Block]; init(_ blocks: [AgentChatMarkdown.Block]) { self.blocks = blocks } }
        static let cache: NSCache<NSString, Blocks> = { let cache = NSCache<NSString, Blocks>(); cache.countLimit = 200; return cache }()

        static func blocks(_ text: String) -> [AgentChatMarkdown.Block] {
            if let known = cache.object(forKey: text as NSString) { return known.blocks }
            let blocks = AgentChatMarkdown.blocks(text)
            cache.setObject(.init(blocks), forKey: text as NSString)
            return blocks
        }
    }

    var body: some View {
        let blocks = Parsed.blocks(text)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(blocks.indices, id: \.self) { index in
                view(blocks[index], index).padding(.top, index == 0 ? 0 : space(before: blocks[index], after: blocks[index - 1]))
            }
        }
        .foregroundStyle(context.palette.text)
        .environment(\.openURL, .conversationLinks(in: context.model, otherwise: openURL))
    }

    private func space(before block: Block, after previous: Block) -> CGFloat {
        switch (previous.isListItem, block.isListItem) {
        case (true, true): ConversationMetrics.itemSpacing
        case (false, true) where previous.kind == .paragraph: ConversationMetrics.spaceBeforeList
        default: ConversationMetrics.blockSpacing
        }
    }

    @ViewBuilder private func view(_ block: Block, _ index: Int) -> some View {
        switch block.kind {
        case .paragraph: words(block, index)
        case .heading:
            words(block, index, weight: ConversationMetrics.strong).accessibilityAddTraits(.isHeader)
        case .bullet: item(block, index) { Text("•").accessibilityHidden(true) }
        case .numbered(let number): item(block, index) { Text("\(number).").monospacedDigit() }
        case .taskItem(let isDone):
            item(block, index) {
                Image(systemName: isDone ? "checkmark.square" : "square").accessibilityLabel(isDone ? "Done" : "Not done")
            }
        case .listContinuation: item(block, index) { EmptyView() }
        case .quote: quoted(words(block, index).foregroundStyle(context.palette.quiet))
        case .callout(let kind):
            quoted(VStack(alignment: .leading, spacing: 0) {
                Text(kind.title).conversationText(context.metrics.body, weight: ConversationMetrics.strong)
                if !block.text.characters.isEmpty { words(block, index) }
            })
        case .divider: context.palette.hairline.frame(height: ConversationMetrics.hairline)
        case .code(let language): ConversationCodeBlock(code: String(block.text.characters), language: language, index: index, part: part, context: context)
        case .table: ConversationTable(rows: block.tableRows, alignments: block.tableAlignments, part: part, context: context) { styled(placed($0)) }
        case .image, .document:
            if let url = block.resource { ConversationResourceLink(title: String(block.text.characters), url: url, isImage: block.kind == .image, context: context) }
        }
    }

    private func words(_ block: Block, _ index: Int, weight: Font.Weight = .regular) -> some View {
        let text = placed(block.text)
        return ConversationLongText(styled(text), id: "\(part.id)-\(index)", partID: part.id, context: context)
            .conversationText(context.metrics.body, weight: weight)
            .leading()
            .modifier(ConversationFileTargets(text: text))
    }

    private func item(_ block: Block, _ index: Int, @ViewBuilder marker: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            marker()
                .conversationText(context.metrics.body)
                .frame(width: ConversationMetrics.listIndent * scale, alignment: .leading)
            words(block, index)
        }
        .padding(.leading, CGFloat(block.depth) * ConversationMetrics.listIndent)
        .accessibilityElement(children: .combine)
    }

    private func quoted(_ content: some View) -> some View {
        content.leading().padding(.leading, ConversationMetrics.stepIndent)
            .overlay(alignment: .leading) { context.palette.hairline.frame(width: 2) }
    }

    private func placed(_ text: AttributedString) -> AttributedString {
        guard let folder = context.folder else { return text }
        var placed = text
        for (file, range) in text.runs[ConversationFileLinkAttribute.self] {
            if let file { placed[range][ConversationFileLinkAttribute.self] = file.from(folder) }
        }
        return placed
    }

    /// The parser gives code and links the colors of today's Chat.
    private func styled(_ text: AttributedString) -> AttributedString {
        var text = text
        for run in text.runs {
            if let file = run[ConversationFileLinkAttribute.self] {
                text[run.range].link = file.url
                text[run.range].foregroundColor = context.palette.yours
            }
            if run.inlinePresentationIntent?.contains(.code) == true {
                text[run.range].font = .system(size: context.metrics.inlineCode.size * scale, design: .monospaced)
                text[run.range].backgroundColor = context.palette.sunk
            }
            if run.link != nil {
                text[run.range].foregroundColor = context.palette.yours
                text[run.range].underlineStyle = nil
            }
        }
        return text
    }
}

/// Says where the links lead whose words name something else.
private struct ConversationFileTargets: ViewModifier {
    let text: AttributedString

    func body(content: Content) -> some View {
        let targets = text.runs[ConversationFileLinkAttribute.self].compactMap { file, range in
            file.flatMap { file in
                let words = String(text[range].characters)
                return file.isNamed(by: words) ? nil : "“\(words)” leads to \(file.path)"
            }
        }.joined(separator: "\n")
        if targets.isEmpty { content } else { content.help(targets).accessibilityHint(targets) }
    }
}

private extension AgentChatMarkdown.Block {
    var isListItem: Bool {
        switch kind {
        case .bullet, .numbered, .taskItem, .listContinuation: true
        default: false
        }
    }
}

private struct ConversationCodeBlock: View {
    let code: String
    let language: String?
    let index: Int
    let part: ConversationPart
    let context: ConversationRowContext

    private var joins: (above: Bool, below: Bool) {
        if case .code(let above, let below) = part.place.join { (above, below) } else { (false, false) }
    }

    /// All of the block, also when this is only a part of it.
    private var whole: String {
        guard part.place.join != .none, let message = context.open.wholeText(of: part.place.rowID) else { return code }
        return ConversationMarkdownParts.wholeCode(at: part.place.index, in: message) ?? code
    }

    var body: some View {
        let isLong = code.utf16.count > ConversationMetrics.longestLine
        let text = isLong ? AttributedString(code) : AgentChatSyntaxHighlighter.cachedHighlight(code, language: language, theme: context.theme)
        ConversationLongText(text, id: "\(part.id)-\(index)", partID: part.id, context: context)
            .conversationText(context.metrics.stepCode, design: .monospaced)
            .modifier(ConversationCodeBox(context: context, joinsAbove: joins.above, joinsBelow: joins.below))
            .contextMenu { Button("Copy Code") { ConversationClipboard.copy(whole) } }
            .accessibilityAction(named: "Copy Code") { ConversationClipboard.copy(whole) }
    }
}

/// A picture or document on the network. It loads only when someone opens it.
private struct ConversationResourceLink: View {
    let title: String
    let url: URL
    let isImage: Bool
    let context: ConversationRowContext
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button(title) {
            if isImage { context.model.panel = .image(url.absoluteString) } else { openURL(url) }
        }
        .buttonStyle(ConversationLinkStyle(context: context))
        .help(url.absoluteString)
    }
}

private struct ConversationTable: View {
    let rows: [[AttributedString]]
    let alignments: [AgentChatMarkdown.TableAlignment]
    let part: ConversationPart
    let context: ConversationRowContext
    let styled: (AttributedString) -> AttributedString

    private var weights: [Double] {
        if case .table(let widths, _, _) = part.place.join { return widths }
        let columns = rows.map(\.count).max() ?? 0
        return (0 ..< columns).map { column in
            ConversationMarkdownParts.columnWeight(longestCell: rows.map { column < $0.count ? $0[column].characters.count : 0 }.max() ?? 0)
        }
    }

    private var showsHeader: Bool { if case .table(_, let above, _) = part.place.join { !above } else { true } }

    var body: some View {
        let weights = weights
        VStack(spacing: 0) {
            ForEach(showsHeader ? 0 ..< rows.count : 1 ..< max(1, rows.count), id: \.self) { row in
                ConversationColumns(weights: weights) {
                    ForEach(weights.indices, id: \.self) { column in cell(row, column, isLast: column == weights.count - 1) }
                }
                .overlay(alignment: .bottom) { context.palette.hairline.frame(height: ConversationMetrics.hairline) }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func cell(_ row: Int, _ column: Int, isLast: Bool) -> some View {
        let alignment = column < alignments.count ? alignments[column] : .leading
        var padding = ConversationMetrics.cellPadding
        if isLast { padding.trailing = 0 }
        return ConversationLongText(column < rows[row].count ? styled(rows[row][column]) : "", id: "\(part.id)-\(row)-\(column)", partID: part.id, context: context)
            .multilineTextAlignment(alignment.text)
            .foregroundStyle(row == 0 ? context.palette.quiet : context.palette.text)
            .conversationText(row == 0 ? context.metrics.small : context.metrics.body)
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: alignment.frame)
            .modifier(ConversationFileTargets(text: column < rows[row].count ? rows[row][column] : ""))
    }
}

private extension AgentChatMarkdown.TableAlignment {
    var text: TextAlignment { switch self { case .leading: .leading; case .center: .center; case .trailing: .trailing } }
    var frame: Alignment { switch self { case .leading: .topLeading; case .center: .top; case .trailing: .topTrailing } }
}

/// Columns that share the width by weight, so that every part of one table lines up.
private struct ConversationColumns: Layout {
    let weights: [Double]

    private func widths(in width: CGFloat) -> [CGFloat] {
        let total = weights.reduce(0, +)
        return weights.map { total > 0 ? width * $0 / total : 0 }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions().width
        let heights = zip(subviews, widths(in: width)).map { $0.sizeThatFits(.init(width: $1, height: nil)).height }
        return .init(width: width, height: heights.max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (cell, width) in zip(subviews, widths(in: bounds.width)) {
            cell.place(at: .init(x: x, y: bounds.minY), proposal: .init(width: width, height: nil))
            x += width
        }
    }
}
