import Foundation
import GrafttyProtocol
import SwiftUI

/// Fast O(N) native syntax highlighter painted from the viewer's Ghostty ANSI palette,
/// with bounded caching so streaming deltas do not re-tokenize historical code blocks.
enum AgentChatSyntaxHighlighter {
    private static let maxHighlightBytes = 32_768

    private final class CacheEntry {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    @MainActor
    private static let cache: NSCache<NSString, CacheEntry> = {
        let c = NSCache<NSString, CacheEntry>()
        c.countLimit = 256
        return c
    }()

    struct Palette {
        let keyword: Color
        let string: Color
        let number: Color
        let typeName: Color
        let comment: Color
        let addition: Color
        let deletion: Color
        let hunk: Color

        init(theme: GhosttyThemeColors) {
            let surface = theme.chatCodeBackgroundRGB
            keyword = theme.chatSyntaxColor(ansiIndex: 5, darkFallback: 0xd8a9ef, lightFallback: 0x753786, on: surface)
            string = theme.chatSyntaxColor(ansiIndex: 2, darkFallback: 0xb8ce82, lightFallback: 0x375908, on: surface)
            number = theme.chatSyntaxColor(ansiIndex: 3, darkFallback: 0xffd18b, lightFallback: 0x87530c, on: surface)
            typeName = theme.chatSyntaxColor(ansiIndex: 6, darkFallback: 0x8bddda, lightFallback: 0x145c62, on: surface)
            comment = theme.chatSyntaxColor(ansiIndex: 8, darkFallback: 0x9aa3b0, lightFallback: 0x57606a, on: surface)
            addition = theme.chatAdditionColor
            deletion = theme.chatDeletionColor
            hunk = theme.chatSyntaxColor(ansiIndex: 4, darkFallback: 0x7aa6da, lightFallback: 0x0969da, on: surface)
        }
    }

    private struct TokenSpan {
        let range: Range<String.Index>
        let color: Color
        let italic: Bool
    }

    private enum Language {
        case diff
        case json
        case shell
        case yaml
        case sql
        case code(keywords: Set<String>, hashComments: Bool, slashComments: Bool, singleQuotedStrings: Bool, tripleQuotes: Bool)

        init?(tag: String?) {
            guard let raw = tag?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else {
                return nil
            }
            switch raw {
            case "diff", "patch":
                self = .diff
            case "json", "jsonc", "jsonl":
                self = .json
            case "sh", "bash", "zsh", "shell", "console":
                self = .shell
            case "yaml", "yml":
                self = .yaml
            case "sql":
                self = .sql
            case "swift":
                self = .code(keywords: Self.swiftKeywords, hashComments: false, slashComments: true,
                             singleQuotedStrings: false, tripleQuotes: true)
            case "ts", "tsx", "typescript", "js", "jsx", "javascript", "mjs", "cjs":
                self = .code(keywords: Self.jsKeywords, hashComments: false, slashComments: true,
                             singleQuotedStrings: true, tripleQuotes: false)
            case "py", "python":
                self = .code(keywords: Self.pythonKeywords, hashComments: true, slashComments: false,
                             singleQuotedStrings: true, tripleQuotes: true)
            case "go", "golang":
                self = .code(keywords: Self.goKeywords, hashComments: false, slashComments: true,
                             singleQuotedStrings: false, tripleQuotes: false)
            case "rs", "rust":
                // Rust uses `'a` for lifetimes, never single-quoted multi-char strings.
                self = .code(keywords: Self.rustKeywords, hashComments: false, slashComments: true,
                             singleQuotedStrings: false, tripleQuotes: false)
            case "c", "h", "cpp", "cc", "cxx", "hpp", "objc", "obj-c", "m", "mm", "java", "kt", "kotlin", "cs", "csharp":
                self = .code(keywords: Self.cFamilyKeywords, hashComments: false, slashComments: true,
                             singleQuotedStrings: false, tripleQuotes: false)
            case "rb", "ruby":
                self = .code(keywords: Self.rubyKeywords, hashComments: true, slashComments: false,
                             singleQuotedStrings: true, tripleQuotes: false)
            default:
                return nil
            }
        }

        private static let swiftKeywords: Set<String> = [
            "actor", "any", "as", "associatedtype", "async", "await", "break", "case", "catch", "class",
            "continue", "default", "defer", "deinit", "do", "else", "enum", "extension", "fallthrough",
            "false", "fileprivate", "for", "func", "guard", "if", "import", "in", "init", "inout", "internal",
            "is", "let", "mutating", "nil", "nonisolated", "open", "operator", "override", "package",
            "private", "protocol", "public", "repeat", "rethrows", "return", "self", "Self", "some",
            "static", "struct", "subscript", "super", "switch", "throw", "throws", "true", "try",
            "typealias", "var", "weak", "where", "while"
        ]

        private static let jsKeywords: Set<String> = [
            "as", "async", "await", "break", "case", "catch", "class", "const", "continue", "default",
            "delete", "do", "else", "enum", "export", "extends", "false", "finally", "for", "from",
            "function", "if", "implements", "import", "in", "instanceof", "interface", "let", "new",
            "null", "of", "private", "protected", "public", "readonly", "return", "static", "super",
            "switch", "this", "throw", "true", "try", "type", "typeof", "undefined", "var", "void",
            "while", "yield"
        ]

        private static let pythonKeywords: Set<String> = [
            "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif",
            "else", "except", "False", "finally", "for", "from", "global", "if", "import", "in", "is",
            "lambda", "None", "nonlocal", "not", "or", "pass", "raise", "return", "self", "True", "try",
            "while", "with", "yield"
        ]

        private static let goKeywords: Set<String> = [
            "break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough",
            "false", "for", "func", "go", "goto", "if", "import", "interface", "map", "nil", "package",
            "range", "return", "select", "struct", "switch", "true", "type", "var"
        ]

        private static let rustKeywords: Set<String> = [
            "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum",
            "extern", "false", "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod", "move",
            "mut", "pub", "ref", "return", "self", "Self", "static", "struct", "super", "trait", "true",
            "type", "unsafe", "use", "where", "while"
        ]

        private static let cFamilyKeywords: Set<String> = [
            "auto", "bool", "break", "case", "catch", "char", "class", "const", "continue", "default",
            "delete", "do", "double", "else", "enum", "explicit", "extern", "false", "final", "float",
            "for", "goto", "if", "import", "inline", "int", "interface", "long", "namespace", "new",
            "nil", "null", "nullptr", "override", "package", "private", "protected", "public", "return",
            "short", "signed", "sizeof", "static", "struct", "super", "switch", "template", "this",
            "throw", "true", "try", "typedef", "typename", "unsigned", "using", "virtual", "void",
            "volatile", "while"
        ]

        private static let rubyKeywords: Set<String> = [
            "and", "begin", "break", "case", "class", "def", "do", "else", "elsif", "end", "ensure",
            "false", "for", "if", "in", "module", "next", "nil", "not", "or", "redo", "rescue", "retry",
            "return", "self", "super", "then", "true", "undef", "unless", "until", "when", "while", "yield"
        ]

        static let shellKeywords: Set<String> = [
            "if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "until", "case",
            "esac", "function", "return", "exit", "export", "local", "set", "unset", "true", "false"
        ]

        static let sqlKeywords: Set<String> = [
            "select", "from", "where", "join", "left", "right", "inner", "outer", "on", "group", "by",
            "order", "having", "limit", "offset", "insert", "into", "values", "update", "set", "delete",
            "create", "table", "index", "drop", "alter", "add", "as", "and", "or", "not", "in", "is",
            "null", "true", "false", "distinct", "count", "sum", "avg", "min", "max", "union", "with",
            "case", "when", "then", "else", "end", "asc", "desc"
        ]
    }

    @MainActor
    static func cachedHighlight(_ code: String, language: String?, theme: GhosttyThemeColors) -> AttributedString {
        guard code.utf8.count <= maxHighlightBytes, Language(tag: language) != nil else {
            return AttributedString(code)
        }
        let key = "\(language ?? ""):\(theme.isDark):\(theme.backgroundRGB.r):\(theme.backgroundRGB.g):\(theme.backgroundRGB.b):\(code.utf8.count):\(code)" as NSString
        if let hit = cache.object(forKey: key) { return hit.value }
        let highlighted = highlight(code, language: language, theme: theme)
        cache.setObject(CacheEntry(highlighted), forKey: key)
        return highlighted
    }

    static func highlight(_ code: String, language: String?, theme: GhosttyThemeColors) -> AttributedString {
        guard code.utf8.count <= maxHighlightBytes, let lang = Language(tag: language) else {
            return AttributedString(code)
        }
        let palette = Palette(theme: theme)
        var spans: [TokenSpan] = []
        switch lang {
        case .diff:
            collectDiffSpans(code, into: &spans, palette: palette)
        case .json:
            collectJSONSpans(code, into: &spans, palette: palette)
        case .shell:
            collectCodeSpans(code, into: &spans, keywords: Language.shellKeywords, hashComments: true,
                             slashComments: false, singleQuotedStrings: true, tripleQuotes: false,
                             caseInsensitive: false, palette: palette)
        case .yaml:
            collectYAMLSpans(code, into: &spans, palette: palette)
        case .sql:
            collectCodeSpans(code, into: &spans, keywords: Language.sqlKeywords, hashComments: false,
                             slashComments: false, dashComments: true, singleQuotedStrings: true,
                             tripleQuotes: false, caseInsensitive: true, palette: palette)
        case .code(let keywords, let hashComments, let slashComments, let singleQuotedStrings, let tripleQuotes):
            collectCodeSpans(code, into: &spans, keywords: keywords, hashComments: hashComments,
                             slashComments: slashComments, singleQuotedStrings: singleQuotedStrings,
                             tripleQuotes: tripleQuotes, caseInsensitive: false, palette: palette)
        }
        return buildAttributedString(code, spans: spans)
    }

    /// Single-pass O(N) assembly of styled token spans into an `AttributedString`.
    private static func buildAttributedString(_ code: String, spans: [TokenSpan]) -> AttributedString {
        guard !spans.isEmpty else { return AttributedString(code) }
        var out = AttributedString()
        var cursor = code.startIndex
        for span in spans {
            guard span.range.lowerBound >= cursor else { continue }
            if span.range.lowerBound > cursor {
                out.append(AttributedString(code[cursor..<span.range.lowerBound]))
            }
            var piece = AttributedString(code[span.range])
            piece.foregroundColor = span.color
            if span.italic { piece.inlinePresentationIntent = .emphasized }
            out.append(piece)
            cursor = span.range.upperBound
        }
        if cursor < code.endIndex {
            out.append(AttributedString(code[cursor..<code.endIndex]))
        }
        return out
    }

    private static func collectDiffSpans(_ code: String, into spans: inout [TokenSpan], palette: Palette) {
        var index = code.startIndex
        var seenChange = false
        while index < code.endIndex {
            let lineEnd = code[index...].firstIndex(of: "\n") ?? code.endIndex
            let line = code[index..<lineEnd]
            if line.hasPrefix("diff ") || line.hasPrefix("index ")
                || (!seenChange && (line.hasPrefix("+++ ") || line.hasPrefix("--- ")))
                || line.hasPrefix("--- a/") || line.hasPrefix("+++ b/") {
                spans.append(TokenSpan(range: index..<lineEnd, color: palette.comment, italic: false))
            } else if line.hasPrefix("@@") {
                seenChange = true
                spans.append(TokenSpan(range: index..<lineEnd, color: palette.hunk, italic: false))
            } else if line.hasPrefix("+") {
                seenChange = true
                spans.append(TokenSpan(range: index..<lineEnd, color: palette.addition, italic: false))
            } else if line.hasPrefix("-") {
                seenChange = true
                spans.append(TokenSpan(range: index..<lineEnd, color: palette.deletion, italic: false))
            }
            index = lineEnd < code.endIndex ? code.index(after: lineEnd) : code.endIndex
        }
    }

    private static func collectJSONSpans(_ code: String, into spans: inout [TokenSpan], palette: Palette) {
        var i = code.startIndex
        while i < code.endIndex {
            let ch = code[i]
            if ch == "\"" {
                let start = i
                i = advanceQuoted(in: code, from: i, quote: "\"")
                var peek = i
                while peek < code.endIndex, code[peek].isWhitespace { peek = code.index(after: peek) }
                let isKey = peek < code.endIndex && code[peek] == ":"
                spans.append(TokenSpan(range: start..<i, color: isKey ? palette.typeName : palette.string, italic: false))
                continue
            }
            if ch.isNumber || (ch == "-" && code.index(after: i) < code.endIndex && code[code.index(after: i)].isNumber) {
                let start = i
                i = advanceNumber(in: code, from: i)
                spans.append(TokenSpan(range: start..<i, color: palette.number, italic: false))
                continue
            }
            if ch.isLetter {
                let start = i
                while i < code.endIndex, code[i].isLetter { i = code.index(after: i) }
                let word = code[start..<i]
                if word == "true" || word == "false" || word == "null" {
                    spans.append(TokenSpan(range: start..<i, color: palette.keyword, italic: false))
                }
                continue
            }
            i = code.index(after: i)
        }
    }

    private static func collectYAMLSpans(_ code: String, into spans: inout [TokenSpan], palette: Palette) {
        var index = code.startIndex
        while index < code.endIndex {
            let lineEnd = code[index...].firstIndex(of: "\n") ?? code.endIndex
            let line = code[index..<lineEnd]
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if trimmed.hasPrefix("#") {
                spans.append(TokenSpan(range: trimmed.startIndex..<lineEnd, color: palette.comment, italic: true))
            } else if let colon = line.firstIndex(of: ":") {
                let afterColon = line.index(after: colon)
                if afterColon == lineEnd || line[afterColon] == " " {
                    spans.append(TokenSpan(range: trimmed.startIndex..<colon, color: palette.typeName, italic: false))
                    let value = line[afterColon..<lineEnd].drop(while: { $0 == " " })
                    if value.hasPrefix("\"") || value.hasPrefix("'") {
                        spans.append(TokenSpan(range: value.startIndex..<lineEnd, color: palette.string, italic: false))
                    } else if value == "true" || value == "false" || value == "null" || value == "~" {
                        spans.append(TokenSpan(range: value.startIndex..<lineEnd, color: palette.keyword, italic: false))
                    } else if let first = value.first, first.isNumber || (first == "-" && value.dropFirst().first?.isNumber == true) {
                        spans.append(TokenSpan(range: value.startIndex..<lineEnd, color: palette.number, italic: false))
                    }
                }
            }
            index = lineEnd < code.endIndex ? code.index(after: lineEnd) : code.endIndex
        }
    }

    private static func collectCodeSpans(
        _ code: String,
        into spans: inout [TokenSpan],
        keywords: Set<String>,
        hashComments: Bool,
        slashComments: Bool,
        dashComments: Bool = false,
        singleQuotedStrings: Bool,
        tripleQuotes: Bool,
        caseInsensitive: Bool,
        palette: Palette
    ) {
        var i = code.startIndex
        while i < code.endIndex {
            let ch = code[i]
            let next = code.index(after: i)

            // Line comments
            if (slashComments && ch == "/" && next < code.endIndex && code[next] == "/")
                || (hashComments && ch == "#")
                || (dashComments && ch == "-" && next < code.endIndex && code[next] == "-") {
                let start = i
                i = code[i...].firstIndex(of: "\n") ?? code.endIndex
                spans.append(TokenSpan(range: start..<i, color: palette.comment, italic: true))
                continue
            }

            // Block comments /* ... */
            if slashComments && ch == "/" && next < code.endIndex && code[next] == "*" {
                let start = i
                var cursor = code.index(after: next)
                while cursor < code.endIndex {
                    let after = code.index(after: cursor)
                    if code[cursor] == "*", after < code.endIndex, code[after] == "/" {
                        cursor = code.index(after: after)
                        break
                    }
                    cursor = after
                }
                i = cursor
                spans.append(TokenSpan(range: start..<i, color: palette.comment, italic: true))
                continue
            }

            // Triple-quoted strings (Swift / Python)
            if tripleQuotes && ch == "\"" && code[i...].hasPrefix("\"\"\"") {
                let start = i
                let afterOpen = code.index(i, offsetBy: 3)
                if let close = code[afterOpen...].range(of: "\"\"\"") {
                    i = close.upperBound
                } else {
                    i = code.endIndex
                }
                spans.append(TokenSpan(range: start..<i, color: palette.string, italic: false))
                continue
            }

            // Strings
            if ch == "\"" || ch == "`" || (singleQuotedStrings && ch == "'") {
                let start = i
                i = advanceQuoted(in: code, from: i, quote: ch)
                spans.append(TokenSpan(range: start..<i, color: palette.string, italic: false))
                continue
            }

            // Attributes / decorators / directives (@MainActor, #if)
            if (ch == "@" || (ch == "#" && !hashComments)), next < code.endIndex, code[next].isLetter {
                let start = i
                i = next
                while i < code.endIndex, code[i].isLetter || code[i].isNumber || code[i] == "_" {
                    i = code.index(after: i)
                }
                spans.append(TokenSpan(range: start..<i, color: palette.keyword, italic: false))
                continue
            }

            // Numbers
            if ch.isNumber {
                let start = i
                i = advanceNumber(in: code, from: i)
                spans.append(TokenSpan(range: start..<i, color: palette.number, italic: false))
                continue
            }

            // Identifiers, keywords, and PascalCase types
            if ch.isLetter || ch == "_" {
                let start = i
                while i < code.endIndex, code[i].isLetter || code[i].isNumber || code[i] == "_" {
                    i = code.index(after: i)
                }
                let word = String(code[start..<i])
                let lookup = caseInsensitive ? word.lowercased() : word
                if keywords.contains(lookup) {
                    spans.append(TokenSpan(range: start..<i, color: palette.keyword, italic: false))
                } else if let first = word.first, first.isUppercase, word.count > 1,
                          word.dropFirst().contains(where: \.isLowercase) {
                    spans.append(TokenSpan(range: start..<i, color: palette.typeName, italic: false))
                }
                continue
            }

            i = next
        }
    }

    private static func advanceQuoted(in code: String, from start: String.Index, quote: Character) -> String.Index {
        var i = code.index(after: start)
        var escaped = false
        while i < code.endIndex {
            let ch = code[i]
            if escaped {
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == quote {
                return code.index(after: i)
            } else if ch == "\n", quote != "`" {
                return i
            }
            i = code.index(after: i)
        }
        return code.endIndex
    }

    private static func advanceNumber(in code: String, from start: String.Index) -> String.Index {
        var i = start
        if code[i] == "-" { i = code.index(after: i) }
        var isHex = false
        if i < code.endIndex, code[i] == "0" {
            let afterZero = code.index(after: i)
            if afterZero < code.endIndex, code[afterZero] == "x" || code[afterZero] == "X" {
                isHex = true
                i = code.index(after: afterZero)
            }
        }
        while i < code.endIndex {
            let ch = code[i]
            if ch.isNumber || ch == "_" || (!isHex && ch == ".")
                || (isHex && (("a"..."f").contains(ch) || ("A"..."F").contains(ch))) {
                i = code.index(after: i)
            } else {
                break
            }
        }
        return i
    }
}
