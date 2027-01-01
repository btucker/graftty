import cmark_gfm
import cmark_gfm_extensions
import Foundation

/// Cuts a long message into pieces of Markdown that are each complete.
enum ConversationMarkdownParts {
    struct Piece: Equatable {
        var text: String
        var join = ConversationPartPlace.Join.none
    }

    private static let largestPiece = 1_200
    private static let codeLinesPerPiece = 60
    private static let tableCellsPerPiece = 80
    private static let registerExtensions: Void = cmark_gfm_core_extensions_ensure_registered()

    static func split(_ source: String) -> [Piece] {
        let whole = [Piece(text: source)]
        let lines = source.split(omittingEmptySubsequences: false) { $0.isNewline }.map(String.init)
        guard lines.count > codeLinesPerPiece || lines.count > 1 && source.utf8.count > largestPiece else { return whole }
        // Lines are parsed as split here, so that the parser's line numbers match them.
        let blocks = parse(lines.joined(separator: "\n"), lineCount: lines.count)
        guard !blocks.isEmpty else { return whole }

        var pieces: [Piece] = []
        var waiting: [String] = []
        func finishWaiting() {
            if waiting.contains(where: { !$0.allSatisfy(\.isWhitespace) }) { pieces.append(.init(text: waiting.joined(separator: "\n"))) }
            waiting = []
        }
        for (index, block) in blocks.enumerated() {
            let end = index + 1 < blocks.count ? blocks[index + 1].start : lines.count
            let own = Array(lines[(index == 0 ? 0 : block.start) ..< max(block.start, end)])
            let large = large(block, lines: lines)
            if large.isEmpty {
                if !waiting.isEmpty, size(waiting) + size(own) > largestPiece { finishWaiting() }
                waiting += own
            } else {
                finishWaiting()
                pieces += large
            }
        }
        finishWaiting()
        guard pieces.count > 1 else { return whole }

        let definitions = linkDefinitions(in: lines, blocks: blocks)
        guard !definitions.isEmpty else { return pieces }
        return pieces.map { piece in
            if case .code = piece.join { return piece }
            return .init(text: piece.text + "\n\n" + definitions.joined(separator: "\n"), join: piece.join)
        }
    }

    /// All lines of the code block that the piece at `index` is a part of.
    static func wholeCode(at index: Int, in source: String) -> String? {
        let pieces = split(source)
        guard pieces.indices.contains(index), case .code = pieces[index].join,
              let first = pieces[...index].lastIndex(where: { if case .code(above: false, _) = $0.join { true } else { false } }),
              let last = pieces[index...].firstIndex(where: { if case .code(_, below: false) = $0.join { true } else { false } }) else { return nil }
        // Each piece has a fence above and below its lines.
        return pieces[first ... last].flatMap { $0.text.split(separator: "\n", omittingEmptySubsequences: false).dropFirst().dropLast() }.joined(separator: "\n")
    }

    private struct Block {
        enum Kind { case code(info: String, literal: String), table(cellSizes: [[Int]]), other }
        /// Counted from zero.
        let start: Int
        let end: Int
        let kind: Kind
    }

    private static func size(_ lines: [String]) -> Int { lines.reduce(0) { $0 + $1.utf8.count + 1 } }

    private static func large(_ block: Block, lines: [String]) -> [Piece] {
        switch block.kind {
        case .code(let info, let literal):
            var code = literal.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if code.last?.isEmpty == true { code.removeLast() }
            guard code.count > codeLinesPerPiece else { return [] }
            let fence = String(repeating: "`", count: max(3, longestFence(in: literal) + 1))
            return stride(from: 0, to: code.count, by: codeLinesPerPiece).map { start in
                let end = min(start + codeLinesPerPiece, code.count)
                return .init(text: ([fence + info] + code[start ..< end] + [fence]).joined(separator: "\n"),
                             join: .code(above: start > 0, below: end < code.count))
            }
        case .table(let cellSizes):
            let columns = max(1, cellSizes[0].count), perPiece = max(1, tableCellsPerPiece / columns)
            let rows = cellSizes.count - 1, first = block.start + 2
            guard rows > perPiece, first + rows <= lines.count else { return [] }
            let widths = (0 ..< columns).map { column in
                columnWeight(longestCell: cellSizes.map { column < $0.count ? $0[column] : 0 }.max() ?? 0)
            }
            return stride(from: 0, to: rows, by: perPiece).map { start in
                let body = lines[first + start ..< first + min(start + perPiece, rows)]
                return .init(text: (lines[block.start ..< first] + body).joined(separator: "\n"),
                             join: .table(widths: widths, above: start > 0, below: start + perPiece < rows))
            }
        default:
            return []
        }
    }

    /// A column's share of the width. Long cells wrap, so they count only up to a point,
    /// and the space between columns counts as letters.
    static func columnWeight(longestCell: Int) -> Double { Double(min(24, max(4, longestCell)) + 3) }

    private static func longestFence(in text: String) -> Int {
        var longest = 0, run = 0
        for byte in text.utf8 {
            run = byte == UInt8(ascii: "`") ? run + 1 : 0
            longest = max(longest, run)
        }
        return longest
    }

    /// The parser resolves link definitions and leaves no node for them, so alone they have no block.
    private static func linkDefinitions(in lines: [String], blocks: [Block]) -> [String] {
        var code = IndexSet()
        for block in blocks { if case .code = block.kind { code.insert(integersIn: block.start ..< max(block.start + 1, block.end)) } }
        return lines.indices.filter { index in
            !code.contains(index) && lines[index].range(of: #"^ {0,3}\[[^\]^][^\]]*\]:\s*\S"#, options: .regularExpression) != nil
                && parse(lines[index], lineCount: 1).isEmpty
        }.map { lines[$0] }
    }

    private static func parse(_ source: String, lineCount: Int) -> [Block] {
        _ = registerExtensions
        guard let parser = cmark_parser_new(CMARK_OPT_VALIDATE_UTF8 | CMARK_OPT_STRIKETHROUGH_DOUBLE_TILDE) else { return [] }
        defer { cmark_parser_free(parser) }
        for name in ["table", "strikethrough", "autolink", "tasklist"] {
            if let found = cmark_find_syntax_extension(name) { cmark_parser_attach_syntax_extension(parser, found) }
        }
        Data(source.utf8).withUnsafeBytes { buffer in
            guard let start = buffer.bindMemory(to: CChar.self).baseAddress else { return }
            cmark_parser_feed(parser, start, buffer.count)
        }
        guard let root = cmark_parser_finish(parser) else { return [] }
        defer { cmark_node_free(root) }
        var blocks: [Block] = []
        for node in children(of: root) {
            let type = String(cString: cmark_node_get_type_string(node)), end = Int(cmark_node_get_end_line(node))
            var start = Int(cmark_node_get_start_line(node)) - 1
            // When text stands right above a table, the parser gives the table the line of the text, and the text none.
            if type == "table" {
                let body = children(of: node).dropFirst().first.map { Int(cmark_node_get_start_line($0)) } ?? end + 1
                start = body - 3
            } else if start < 0, let table = cmark_node_next(node) {
                start = Int(cmark_node_get_start_line(table)) - 1
            }
            guard start >= blocks.last?.start ?? 0, start < lineCount else { return [] }
            let kind: Block.Kind = switch type {
            case "code_block":
                .code(info: cmark_node_get_fence_info(node).map { String(cString: $0) } ?? "",
                      literal: cmark_node_get_literal(node).map { String(cString: $0) } ?? "")
            case "table":
                .table(cellSizes: children(of: node).map { children(of: $0).map(textLength) })
            default: .other
            }
            blocks.append(.init(start: start, end: end, kind: kind))
        }
        return blocks
    }

    private static func children(of node: UnsafeMutablePointer<cmark_node>) -> [UnsafeMutablePointer<cmark_node>] {
        Array(sequence(first: cmark_node_first_child(node), next: { $0.flatMap { cmark_node_next($0) } }).prefix { $0 != nil }.compactMap { $0 })
    }

    private static func textLength(_ node: UnsafeMutablePointer<cmark_node>) -> Int {
        (cmark_node_get_literal(node).map { strlen($0) } ?? 0) + children(of: node).map(textLength).reduce(0, +)
    }
}
