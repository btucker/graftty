import cmark_gfm
import cmark_gfm_extensions
import Foundation
import GrafttyProtocol
import SwiftUI

/// Parses GitHub-Flavored Markdown with bundled `cmark-gfm` into structured
/// blocks for rich native SwiftUI rendering (tables, task lists, callouts,
/// horizontal rules, strikethrough, autolinks, code fences, and inline resources).
enum AgentChatMarkdown {
    private static let registerExtensions: Void = cmark_gfm_core_extensions_ensure_registered()

    enum TableAlignment: Equatable, Sendable {
        case leading, center, trailing
    }

    enum CalloutKind: String, Equatable, Sendable {
        case note, tip, important, warning, caution

        var title: String {
            switch self {
            case .note: "Note"
            case .tip: "Tip"
            case .important: "Important"
            case .warning: "Warning"
            case .caution: "Caution"
            }
        }

        var symbol: String {
            switch self {
            case .note: "info.circle.fill"
            case .tip: "lightbulb.fill"
            case .important: "exclamationmark.bubble.fill"
            case .warning: "exclamationmark.triangle.fill"
            case .caution: "exclamationmark.octagon.fill"
            }
        }
    }

    struct Block: Equatable {
        enum Kind: Equatable {
            case image
            case document
            case paragraph
            case heading(Int)
            case bullet
            case numbered(Int)
            case taskItem(checked: Bool)
            case listContinuation
            case quote
            case callout(CalloutKind)
            case divider
            case code(String?)
            case table
        }

        var text: AttributedString
        let kind: Kind
        let depth: Int
        var tableRows: [[AttributedString]] = []
        var tableAlignments: [TableAlignment] = []
        var resource: URL?
    }

    private static let documentExtensions: Set<String> = [
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "csv", "txt", "md", "rtf",
    ]
    private static let safeLinkSchemes: Set<String> = ["https", "http", "mailto"]

    static func blocks(_ source: String) -> [Block] {
        guard !source.isEmpty else { return [] }
        _ = registerExtensions
        let options = CMARK_OPT_VALIDATE_UTF8 | CMARK_OPT_STRIKETHROUGH_DOUBLE_TILDE
        guard let parser = cmark_parser_new(options) else {
            return [Block(text: AttributedString(source), kind: .paragraph, depth: 0)]
        }
        defer { cmark_parser_free(parser) }
        for name in ["table", "strikethrough", "autolink", "tasklist"] {
            if let ext = cmark_find_syntax_extension(name) {
                cmark_parser_attach_syntax_extension(parser, ext)
            }
        }
        // Feed exact UTF-8 byte count so embedded NUL bytes never truncate the reply.
        let bytes = Data(source.utf8)
        bytes.withUnsafeBytes { buffer in
            guard let start = buffer.bindMemory(to: CChar.self).baseAddress else { return }
            cmark_parser_feed(parser, start, buffer.count)
        }
        guard let root = cmark_parser_finish(parser) else {
            return [Block(text: AttributedString(source), kind: .paragraph, depth: 0)]
        }
        defer { cmark_node_free(root) }

        var result: [Block] = []
        collectBlocks(from: root, depth: 0, into: &result)
        return result
    }

    private static func collectBlocks(from container: UnsafeMutablePointer<cmark_node>, depth: Int, into result: inout [Block]) {
        var child = cmark_node_first_child(container)
        while let node = child {
            defer { child = cmark_node_next(node) }
            collectBlock(node, depth: depth, into: &result)
        }
    }

    private static func collectBlock(_ node: UnsafeMutablePointer<cmark_node>, depth: Int, into result: inout [Block]) {
        let typeName = String(cString: cmark_node_get_type_string(node))
        switch typeName {
        case "paragraph":
            appendParagraph(node, depth: depth, into: &result)
        case "heading":
            let level = Int(cmark_node_get_heading_level(node))
            let text = renderInlines(of: node)
            result.append(Block(text: text, kind: .heading(max(1, level)), depth: depth))
        case "code_block":
            let info = cmark_node_get_fence_info(node).map { String(cString: $0) } ?? ""
            let lang = info.split(whereSeparator: \.isWhitespace).first.map(String.init)
            let literal = cmark_node_get_literal(node).map { String(cString: $0) } ?? ""
            let trimmed = literal.hasSuffix("\n") ? String(literal.dropLast()) : literal
            result.append(Block(text: AttributedString(trimmed), kind: .code(lang?.isEmpty == true ? nil : lang), depth: depth))
        case "thematic_break":
            result.append(Block(text: "", kind: .divider, depth: depth))
        case "block_quote":
            appendBlockQuote(node, depth: depth, into: &result)
        case "list":
            appendList(node, depth: depth, into: &result)
        case "table":
            appendTable(node, depth: depth, into: &result)
        case "html_block":
            if let literal = cmark_node_get_literal(node).map({ String(cString: $0) }) {
                let trimmed = literal.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    result.append(Block(text: AttributedString(trimmed), kind: .paragraph, depth: depth))
                }
            }
        default:
            collectBlocks(from: node, depth: depth, into: &result)
        }
    }

    private static func appendParagraph(_ node: UnsafeMutablePointer<cmark_node>, depth: Int, into result: inout [Block]) {
        // Check for standalone remote image or linked document (preserving AGENT-6.277).
        if let first = cmark_node_first_child(node), cmark_node_next(first) == nil {
            let firstType = String(cString: cmark_node_get_type_string(first))
            if firstType == "image" || firstType == "link",
               let rawURL = cmark_node_get_url(first).map({ String(cString: $0) }),
               let url = URL(string: rawURL),
               url.scheme?.lowercased() == "https", url.host != nil, !AgentLink.handles(url) {
                let isImage = firstType == "image"
                let isDoc = !isImage && documentExtensions.contains(url.pathExtension.lowercased())
                if isImage || isDoc {
                    let label = plainText(of: first).trimmingCharacters(in: .whitespacesAndNewlines)
                    let title = label.isEmpty ? url.lastPathComponent : label
                    result.append(Block(text: AttributedString(title), kind: isImage ? .image : .document,
                                        depth: 0, resource: url))
                    return
                }
            }
        }
        let text = renderInlines(of: node)
        if !text.characters.isEmpty {
            result.append(Block(text: text, kind: .paragraph, depth: depth))
        }
    }

    private static func appendBlockQuote(_ node: UnsafeMutablePointer<cmark_node>, depth: Int, into result: inout [Block]) {
        var segments: [AttributedString] = []
        var child = cmark_node_first_child(node)
        while let sub = child {
            defer { child = cmark_node_next(sub) }
            let subType = String(cString: cmark_node_get_type_string(sub))
            if subType == "paragraph" {
                segments.append(renderInlines(of: sub))
            } else {
                let text = plainText(of: sub).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { segments.append(AttributedString(text)) }
            }
        }
        guard !segments.isEmpty else { return }
        if let (calloutKind, cleanedFirst) = extractCallout(from: segments[0]) {
            var remaining = segments
            if cleanedFirst.characters.isEmpty {
                remaining.removeFirst()
            } else {
                remaining[0] = cleanedFirst
            }
            let body = joinAttributed(remaining, separator: "\n\n")
            result.append(Block(text: body, kind: .callout(calloutKind), depth: depth))
            return
        }
        for seg in segments {
            result.append(Block(text: seg, kind: .quote, depth: depth))
        }
    }

    private static func extractCallout(from first: AttributedString) -> (CalloutKind, AttributedString)? {
        let plain = String(first.characters)
        let markers: [(String, CalloutKind)] = [
            ("[!NOTE]", .note),
            ("[!TIP]", .tip),
            ("[!IMPORTANT]", .important),
            ("[!WARNING]", .warning),
            ("[!CAUTION]", .caution),
        ]
        for (marker, kind) in markers {
            if plain.uppercased().hasPrefix(marker) {
                var trimmed = first
                let endIdx = trimmed.characters.index(trimmed.startIndex, offsetBy: marker.count)
                trimmed.removeSubrange(trimmed.startIndex..<endIdx)
                while let firstChar = trimmed.characters.first, firstChar == " " || firstChar == "\n" || firstChar == "\t" {
                    let next = trimmed.characters.index(after: trimmed.startIndex)
                    trimmed.removeSubrange(trimmed.startIndex..<next)
                }
                return (kind, trimmed)
            }
        }
        return nil
    }

    private static func appendList(_ listNode: UnsafeMutablePointer<cmark_node>, depth: Int, into result: inout [Block]) {
        let listType = cmark_node_get_list_type(listNode)
        let isOrdered = listType == CMARK_ORDERED_LIST
        var ordinal = Int(cmark_node_get_list_start(listNode))
        if ordinal <= 0 { ordinal = 1 }

        var itemChild = cmark_node_first_child(listNode)
        while let item = itemChild {
            defer {
                itemChild = cmark_node_next(item)
                if isOrdered { ordinal += 1 }
            }
            let itemType = String(cString: cmark_node_get_type_string(item))
            let isTask = itemType == "tasklist"
            let checked = isTask ? cmark_gfm_extensions_get_tasklist_item_checked(item) : false
            var marked = false

            var subChild = cmark_node_first_child(item)
            while let sub = subChild {
                defer { subChild = cmark_node_next(sub) }
                let subType = String(cString: cmark_node_get_type_string(sub))
                if subType == "paragraph" {
                    let text = renderInlines(of: sub)
                    if !marked {
                        let kind: Block.Kind = isTask ? .taskItem(checked: checked) : (isOrdered ? .numbered(ordinal) : .bullet)
                        result.append(Block(text: text, kind: kind, depth: depth))
                        marked = true
                    } else {
                        result.append(Block(text: text, kind: .listContinuation, depth: depth))
                    }
                } else if subType == "list" {
                    appendList(sub, depth: depth + 1, into: &result)
                } else {
                    // Dispatch the node itself so code blocks, tables, quotes,
                    // headings, and dividers nested in a list item are preserved.
                    collectBlock(sub, depth: depth + 1, into: &result)
                }
            }
        }
    }

    private static func appendTable(_ tableNode: UnsafeMutablePointer<cmark_node>, depth: Int, into result: inout [Block]) {
        let columnCount = Int(cmark_gfm_extensions_get_table_columns(tableNode))
        var alignments: [TableAlignment] = []
        if let rawAlignments = cmark_gfm_extensions_get_table_alignments(tableNode) {
            for col in 0..<columnCount {
                switch rawAlignments[col] {
                case UInt8(ascii: "c"): alignments.append(.center)
                case UInt8(ascii: "r"): alignments.append(.trailing)
                default: alignments.append(.leading)
                }
            }
        }

        var rows: [[AttributedString]] = []
        var rowNode = cmark_node_first_child(tableNode)
        while let row = rowNode {
            defer { rowNode = cmark_node_next(row) }
            var cells: [AttributedString] = []
            var cellNode = cmark_node_first_child(row)
            while let cell = cellNode {
                defer { cellNode = cmark_node_next(cell) }
                cells.append(renderInlines(of: cell))
            }
            while cells.count > 1, cells.last?.characters.isEmpty == true, !rows.isEmpty {
                cells.removeLast()
            }
            rows.append(cells)
        }
        guard !rows.isEmpty else { return }
        result.append(Block(text: "", kind: .table, depth: depth, tableRows: rows, tableAlignments: alignments))
    }

    private struct InlineStyle {
        var bold = false
        var italic = false
        var strikethrough = false
        var link: URL?
        var file: ConversationFileLink?
    }

    private static func renderInlines(of node: UnsafeMutablePointer<cmark_node>, style: InlineStyle = InlineStyle()) -> AttributedString {
        var out = AttributedString()
        var child = cmark_node_first_child(node)
        while let sub = child {
            defer { child = cmark_node_next(sub) }
            let typeName = String(cString: cmark_node_get_type_string(sub))
            switch typeName {
            case "text":
                if let literal = cmark_node_get_literal(sub).map({ String(cString: $0) }) {
                    var segment = styled(literal, with: style)
                    if style.link == nil { AgentLinkText.detect(in: &segment) }
                    out += segment
                }
            case "softbreak":
                out += styled(" ", with: style)
            case "linebreak":
                out += styled("\n", with: style)
            case "code":
                if let literal = cmark_node_get_literal(sub).map({ String(cString: $0) }) {
                    var segment = styled(literal, with: style)
                    segment.inlinePresentationIntent = (segment.inlinePresentationIntent ?? []).union(.code)
                    segment.swiftUI.font = .system(.callout, design: .monospaced)
                    segment.swiftUI.backgroundColor = Color.primary.opacity(0.09)
                    out += segment
                }
            case "strong":
                var next = style; next.bold = true
                out += renderInlines(of: sub, style: next)
            case "emph":
                var next = style; next.italic = true
                out += renderInlines(of: sub, style: next)
            case "strikethrough":
                var next = style; next.strikethrough = true
                out += renderInlines(of: sub, style: next)
            case "link":
                var next = style
                if let raw = cmark_node_get_url(sub).map({ String(cString: $0) }),
                   let url = URL(string: raw),
                   let scheme = url.scheme?.lowercased(),
                   safeLinkSchemes.contains(scheme) {
                    next.link = url
                } else if let raw = cmark_node_get_url(sub).map({ String(cString: $0) }) {
                    next.file = ConversationFileLink(target: raw)
                }
                out += renderInlines(of: sub, style: next)
            case "image":
                let alt = plainText(of: sub)
                var next = style
                if next.link == nil, let raw = cmark_node_get_url(sub).map({ String(cString: $0) }),
                   let url = URL(string: raw), AgentLink.handles(url) {
                    next.link = url
                    out += styled(alt.isEmpty ? raw : alt, with: next)
                } else if !alt.isEmpty { out += styled(alt, with: style) }
            case "html_inline":
                if let literal = cmark_node_get_literal(sub).map({ String(cString: $0) }) {
                    out += styled(literal, with: style)
                }
            default:
                out += renderInlines(of: sub, style: style)
            }
        }
        return out
    }

    private static func styled(_ text: String, with style: InlineStyle) -> AttributedString {
        var segment = AttributedString(text)
        var intents: InlinePresentationIntent = []
        if style.bold { intents.insert(.stronglyEmphasized) }
        if style.italic { intents.insert(.emphasized) }
        if style.strikethrough {
            intents.insert(.strikethrough)
            segment.swiftUI.strikethroughStyle = .single
        }
        if !intents.isEmpty { segment.inlinePresentationIntent = intents }
        if let link = style.link {
            segment.link = link
            segment.swiftUI.underlineStyle = .single
        }
        if let file = style.file { segment[ConversationFileLinkAttribute.self] = file }
        return segment
    }

    private static func plainText(of node: UnsafeMutablePointer<cmark_node>) -> String {
        let typeName = String(cString: cmark_node_get_type_string(node))
        if let literal = cmark_node_get_literal(node).map({ String(cString: $0) }) {
            return literal
        }
        var parts: [String] = []
        var child = cmark_node_first_child(node)
        while let sub = child {
            defer { child = cmark_node_next(sub) }
            let subType = String(cString: cmark_node_get_type_string(sub))
            if subType == "softbreak" { parts.append(" ") }
            else if subType == "linebreak" { parts.append("\n") }
            else {
                let text = plainText(of: sub)
                if subType == "item" || subType == "tasklist" {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { parts.append("• " + trimmed) }
                } else {
                    parts.append(text)
                }
            }
        }
        if typeName == "list" || typeName == "block_quote" || typeName == "document" {
            return parts.filter { !$0.isEmpty }.joined(separator: "\n")
        }
        return parts.joined()
    }

    private static func joinAttributed(_ parts: [AttributedString], separator: String) -> AttributedString {
        var combined = AttributedString()
        for (index, part) in parts.enumerated() {
            if index > 0 { combined += AttributedString(separator) }
            combined += part
        }
        return combined
    }
}
