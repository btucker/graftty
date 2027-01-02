import Foundation
import SwiftUI

/// A diff by file, with the line numbers that it gives.
struct PanelDiff: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case added, removed, same, gap }

    struct Line: Equatable, Sendable {
        let kind: Kind
        /// Where the line is in the new file.
        var number: Int?
        let text: String

        var sign: String {
            switch kind {
            case .added: "+"
            case .removed: "−"
            case .same, .gap: ""
            }
        }
    }

    struct File: Equatable, Sendable {
        let name: String
        var lines: [Line] = []
        var added: Int { lines.count { $0.kind == .added } }
        var removed: Int { lines.count { $0.kind == .removed } }
    }

    private(set) var files: [File] = []

    init(_ diff: String) {
        var number: Int?, current = 0
        func add(_ kind: Kind, _ text: String) {
            if files.isEmpty { files.append(.init(name: "")) }
            files[current].lines.append(.init(kind: kind, number: kind == .removed || kind == .gap ? nil : number, text: text))
            if kind == .added || kind == .same { number? += 1 }
        }
        func addGap() {
            guard files.indices.contains(current), let last = files[current].lines.last, last.kind != .gap else { return }
            add(.gap, "")
        }
        for line in ConversationDiffLine.lines(diff) {
            switch line.kind {
            case .heading where line.text.hasPrefix("@@"):
                addGap()
                number = Self.firstLine(ofChange: line.text)
            case .heading:
                current = files.firstIndex { $0.name == line.text } ?? files.endIndex
                if current == files.endIndex { files.append(.init(name: line.text)) }
                addGap()
                number = nil
            case .added: add(.added, line.text)
            case .removed: add(.removed, line.text)
            case .same: add(.same, line.text)
            }
        }
        // A file that was only renamed, or is not text, has no lines.
        files += ConversationDiffLine.files(in: diff).filter { name in !files.contains { $0.name == name } }.map { .init(name: $0) }
    }

    var title: String { files.count == 1 ? "1 file changed" : "\(files.count) files changed" }
    var counts: String { Self.counts(files.reduce(0) { $0 + $1.added }, files.reduce(0) { $0 + $1.removed }) }

    static func counts(_ added: Int, _ removed: Int) -> String { "+\(added) −\(removed)" }

    private static func firstLine(ofChange heading: String) -> Int? {
        if heading == "@@ Whole file @@" { return 1 }
        return heading.prefixMatch(of: #/@@ -\d+(?:,\d+)? \+(\d+)/#).flatMap { Int($0.1) }
    }
}

struct PanelDiffView: View {
    let diff: PanelDiff
    let metrics: PanelMetrics
    let style: PanelStyle
    /// On a phone, a file's name stays in sight above its lines.
    let keepsNames: Bool

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: keepsNames ? .sectionHeaders : []) {
            ForEach(diff.files.indices, id: \.self) { index in
                let file = diff.files[index]
                Section {
                    if file.lines.isEmpty {
                        Text("No lines to show").conversationText(metrics.shared.small).foregroundStyle(style.palette.quiet)
                    }
                    ForEach(file.lines.indices, id: \.self) { PanelDiffLine(line: file.lines[$0], metrics: metrics, style: style) }
                } header: {
                    heading(file).padding(.top, index == 0 ? 0 : PanelMetrics.spaceBetweenFiles).leading().background(keepsNames ? style.palette.sunk : .clear)
                }
            }
        }
    }

    private func heading(_ file: PanelDiff.File) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: ConversationMetrics.linkSpacing) {
            Text(verbatim: file.name.isEmpty ? "Change" : AskDetail.visible(file.name)).fontWeight(ConversationMetrics.strong).foregroundStyle(style.palette.text)
                .textSelection(.enabled)
            Text(PanelDiff.counts(file.added, file.removed)).foregroundStyle(style.palette.quiet).fixedSize()
        }
        .conversationText(metrics.shared.body)
        .padding(.bottom, ConversationMetrics.blockSpacing)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// The number and the sign have their own columns, so a wrapped line stays beside them.
private struct PanelDiffLine: View {
    let line: PanelDiff.Line
    let metrics: PanelMetrics
    let style: PanelStyle
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    private var look: (ink: Color, band: Color, spoken: String) {
        switch line.kind {
        case .added: (style.palette.added, style.addedBand, "Added: ")
        case .removed: (style.palette.removed, style.removedBand, "Removed: ")
        case .same, .gap: (style.palette.quiet, .clear, "")
        }
    }

    private var words: String {
        let isLong = line.text.utf16.count > ConversationMetrics.longestLine
        return AskDetail.visible(isLong ? line.text.prefix(ConversationMetrics.shownOfLongLine) + "…" : line.text)
    }

    var body: some View {
        let words = words
        if line.kind == .gap {
            style.palette.hairline.frame(height: ConversationMetrics.hairline).padding(.vertical, ConversationMetrics.blockSpacing)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(line.number.map(String.init) ?? "").foregroundStyle(style.palette.dim).lineLimit(1).minimumScaleFactor(0.6)
                    .frame(width: PanelMetrics.numberWidth * scale, alignment: .trailing)
                Text(line.sign).frame(width: PanelMetrics.signWidth * scale)
                Text(verbatim: words.isEmpty ? " " : words).textSelection(.enabled).leading()
            }
            .conversationText(metrics.shared.stepCode, design: .monospaced)
            .foregroundStyle(look.ink)
            .padding(.vertical, PanelMetrics.linePadding)
            .background(look.band)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(look.spoken + words)
        }
    }
}
