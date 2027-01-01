import Foundation
import GrafttyProtocol
import SwiftUI

/// The question's words, and the command or the diff it is about.
struct AskDetail: View {
    let content: AskContent
    let answer: AskAnswer
    let style: AskStyle
    /// Opens the whole diff.
    let openDiff: () -> Void

    private static let shownLines = 40

    private var shared: ConversationMetrics { style.metrics.shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let why = content.why, !why.isEmpty {
                let isQuiet = style.metrics.isReasonQuiet
                Text(agentText: why).askText(isQuiet ? shared.small : shared.body)
                    .foregroundStyle(isQuiet ? style.palette.quiet : style.palette.text)
                    .fixedSize(horizontal: false, vertical: true).padding(.horizontal, style.metrics.textInset)
                    .padding(.top, isQuiet && content.command == nil && content.diff == nil ? style.metrics.textInset : 0)
            }
            if let command = content.command {
                code { Text(verbatim: AskDetail.visible(command)).foregroundStyle(style.palette.text) }
            }
            // The parser splits at single newlines, and Swift reads a Windows line ending as one other character.
            if let diff = content.diff { self.diff(AgentChatDiff.parse(diff.replacingOccurrences(of: "\r\n", with: "\n"))) }
            if let folder = content.folder {
                quiet(Text("In \(Text(verbatim: AskDetail.visible(folder)).font(.system(size: shared.stepCode.size, design: .monospaced)).foregroundStyle(style.palette.text))"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    private func quiet(_ text: Text) -> some View {
        text.askText(shared.small).foregroundStyle(style.palette.quiet)
            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, style.metrics.textInset)
    }

    private func code(@ViewBuilder _ text: () -> some View) -> some View {
        text().askText(shared.stepCode, design: .monospaced)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(style.metrics.codeInsets)
            .background(style.palette.sunk, in: RoundedRectangle(cornerRadius: style.metrics.codeRadius))
            .padding(.vertical, style.metrics.footGap)
    }

    private func diff(_ diff: AgentChatDiff) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            code {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(diff.lines.prefix(Self.shownLines)) { line in
                        HStack(alignment: .top, spacing: style.metrics.gap) {
                            Text(verbatim: line.sign)
                            Text(verbatim: AskDetail.visible(line.words)).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .foregroundStyle(color(line.kind))
                    }
                }
            }
            if diff.lines.count > Self.shownLines {
                AskButton(title: "Show all \(diff.lines.count) lines", look: .quiet, style: style, action: openDiff)
            }
        }
    }

    private func color(_ kind: AgentChatDiff.LineKind) -> Color {
        switch kind {
        case .addition: style.palette.added
        case .deletion: style.palette.removed
        case .header, .hunk, .context: style.palette.quiet
        }
    }

    /// Spells out characters that would draw the text in another order or hide a part of it.
    static func visible(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isHidden) else { return text }
        var previous: Unicode.Scalar?
        return text.unicodeScalars.map { scalar in
            defer { previous = scalar }
            let isEmojiStyle = scalar == "\u{FE0F}" && previous.map { $0.properties.isEmoji && !$0.isASCII } == true
            return isHidden(scalar) && !isEmojiStyle ? "<U+\(String(scalar.value, radix: 16, uppercase: true))>" : String(scalar)
        }.joined()
    }

    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.properties.isDefaultIgnorableCodePoint { return true }
        return switch scalar.properties.generalCategory {
        case .format, .control, .lineSeparator, .paragraphSeparator: scalar != "\n" && scalar != "\t"
        default: false
        }
    }
}

private extension AgentChatDiff.Line {
    var sign: String {
        switch kind {
        case .addition: "+"
        case .deletion: "−"
        case .header, .hunk, .context: " "
        }
    }

    var words: String {
        switch kind {
        case .addition, .deletion: String(text.dropFirst())
        case .context: text.hasPrefix(" ") ? String(text.dropFirst()) : text
        case .header, .hunk: text
        }
    }
}
