import GrafttyProtocol
import SwiftUI

/// One piece of an open step: why it failed, its command, or some of its output.
struct StepDetail: View {
    let piece: ConversationStepPiece
    let part: ConversationPart
    let context: ConversationRowContext

    private var joins: (above: Bool, below: Bool) {
        if case .code(let above, let below) = part.place.join { (above, below) } else { (false, false) }
    }

    var body: some View {
        content
            .conversationText(context.metrics.stepCode, design: .monospaced)
            .padding(.bottom, joins.below ? ConversationMetrics.spaceBeforeList : 0)
            .modifier(ConversationCodeBox(context: context, joinsAbove: joins.above, joinsBelow: joins.below))
            .padding(.leading, ConversationMetrics.stepIndent + ConversationMetrics.stepPadding.leading)
    }

    @ViewBuilder private var content: some View {
        switch piece {
        case .reason(let title, let lines):
            VStack(alignment: .leading, spacing: 0) {
                Text(title).fontWeight(ConversationMetrics.strong).foregroundStyle(context.palette.failed)
                ForEach(lines.indices, id: \.self) { Text(lines[$0]).textSelection(.enabled) }
            }
            .foregroundStyle(context.palette.text)
        case .command(let command): long(AttributedString(command)).foregroundStyle(context.palette.text)
        case .text(let lines): output(lines).foregroundStyle(context.palette.quiet)
        case .diff(let lines):
            VStack(alignment: .leading, spacing: 0) { ForEach(lines.indices, id: \.self) { DiffLine(line: lines[$0], context: context) } }
        case .image(let data): picture(data)
        case .words(let words): Text(words).foregroundStyle(context.palette.quiet)
        }
    }

    private func long(_ text: AttributedString) -> some View {
        ConversationLongText(text, id: part.id, partID: part.id, context: context)
    }

    private func output(_ lines: [ConversationTerminalText.Line]) -> some View {
        var text = AttributedString()
        for (index, line) in lines.enumerated() {
            if index > 0 { text += "\n" }
            for run in line.runs {
                var piece = AttributedString(run.text)
                piece.foregroundColor = run.style.color.map(color)
                if run.style.isBold { piece.inlinePresentationIntent = .stronglyEmphasized }
                if run.style.isDim { piece.foregroundColor = context.palette.dim }
                text += piece
            }
        }
        return long(text)
    }

    private func color(_ ink: ConversationTerminalText.Ink) -> Color {
        switch ink {
        case .palette(1): context.palette.failed
        case .palette(2): context.palette.added
        case .palette(3): context.palette.needsYou
        case .palette(4): context.palette.yours
        // Black and white are backgrounds in one theme or the other.
        case .palette(0), .palette(7), .palette(8), .palette(15): context.palette.text
        case .palette(let index): context.theme.chatSyntaxColor(ansiIndex: index, darkFallback: 0xc5c8c6, lightFallback: 0x3b3b3b)
        case .rgb(let red, let green, let blue): Color(.sRGB, red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255)
        }
    }

    @ViewBuilder private func picture(_ data: Data) -> some View {
        #if os(macOS)
        let image = NSImage(data: data).map(Image.init(nsImage:))
        #else
        let image = UIImage(data: data).map(Image.init(uiImage:))
        #endif
        if let image {
            image.resizable().scaledToFit().frame(maxHeight: ConversationMetrics.tallestPicture, alignment: .leading)
                .accessibilityLabel("Picture")
        } else {
            Text("The picture could not be shown.")
        }
    }
}

/// The sign has its own column, so a wrapped line stays beside it.
private struct DiffLine: View {
    let line: ConversationDiffLine
    let context: ConversationRowContext
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    private var look: (sign: String, color: Color, spoken: String) {
        switch line.kind {
        case .added: ("+", context.palette.added, "Added: ")
        case .removed: ("−", context.palette.removed, "Removed: ")
        case .same, .heading: ("", context.palette.quiet, "")
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            if line.kind != .heading { Text(look.sign).frame(width: ConversationMetrics.stepIndent * scale, alignment: .leading) }
            Text(line.text.utf16.count > ConversationMetrics.longestLine ? line.text.prefix(ConversationMetrics.shownOfLongLine) + "…" : line.text[...])
                .textSelection(.enabled)
        }
        .foregroundStyle(look.color)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(look.spoken + line.text)
    }
}
