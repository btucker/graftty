import Foundation

/// Finds the steps that only report to Graftty. They say nothing about the
/// user's work, so the conversation leaves them out.
enum GrafttyReportCommand {
    static func matches(_ step: ConversationStep) -> Bool {
        if step.tool.contains("graftty"), step.tool.hasSuffix("context_update") { return true }
        return step.command.map(onlyReports) ?? false
    }

    private static let reports = [["context", "update"], ["attention", "report"]]
    private static let harmless: Set<String> = ["cd", "echo", "printf", "cat", "true"]
    /// Another program can have the same name, so only the tool that Graftty puts first in PATH and its own path count.
    private static let tools: Set<String> = ["graftty", "/Applications/Graftty.app/Contents/Helpers/graftty"]
    private static let shells = Set(["sh", "bash", "zsh"].flatMap { [$0, "/bin/\($0)", "/usr/bin/\($0)"] })

    private static func onlyReports(_ script: String) -> Bool {
        guard script.contains("graftty"), let commands = ShellScanner.commands(in: script) else { return false }
        if commands.count == 1, commands[0].count == 3, shells.contains(commands[0][0]),
           ["-c", "-lc", "-cl"].contains(commands[0][1]) {
            return onlyReports(commands[0][2])
        }
        var reported = false
        for command in commands {
            let words = command.drop { $0.range(of: #"^GRAFTTY_\w*="#, options: .regularExpression) != nil }
            guard let first = words.first else { continue }
            if tools.contains(first) {
                guard reports.contains(Array(words.dropFirst().prefix(2))) else { return false }
                reported = true
            } else if !harmless.contains(first) {
                return false
            }
        }
        return reported
    }
}

/// Splits a shell script into its simple commands. Nil for anything that could
/// do more than its words say: substitutions, subshells and writing to files.
private struct ShellScanner {
    private struct Heredoc { let delimiter: String; let isQuoted: Bool; let stripsTabs: Bool }

    private let text: [Character]
    private var index = 0
    private var commands: [[String]] = []
    private var words: [String] = []
    private var word: String?
    private var heredocs: [Heredoc] = []

    static func commands(in script: String) -> [[String]]? {
        var scanner = ShellScanner(text: Array(script))
        return scanner.scan() ? scanner.commands : nil
    }

    private init(text: [Character]) { self.text = text }

    private var current: Character? { index < text.count ? text[index] : nil }

    private mutating func scan() -> Bool {
        while let character = current {
            switch character {
            case "\\" where index + 1 < text.count && text[index + 1] == "\n": index += 2
            case "'", "\"", "\\":
                guard let part = quoted() else { return false }
                word = (word ?? "") + part
            case "`", "(", ")": return false
            case "$" where startsExpansion: return false
            case " ", "\t":
                endWord()
                index += 1
            case "\n", "\r\n":
                endCommand()
                index += 1
                guard skipHeredocs() else { return false }
            case ";", "|", "&":
                endCommand()
                index += 1
            case "#" where word == nil:
                while let next = current, next != "\n", next != "\r\n" { index += 1 }
            case ">": guard redirectsNowhere() else { return false }
            case "<": guard input() else { return false }
            default:
                word = (word ?? "") + String(character)
                index += 1
            }
        }
        endCommand()
        return true
    }

    /// Shells end the quotations inside these in other places than this scanner would.
    private var startsExpansion: Bool {
        current == "$" && index + 1 < text.count && "({'\"".contains(text[index + 1])
    }

    private mutating func endWord() {
        if let word { words.append(word) }
        word = nil
    }

    private mutating func endCommand() {
        endWord()
        if !words.isEmpty { commands.append(words) }
        words = []
    }

    /// The text of the quotation or escape at `index`. Nil when it is open or substitutes a command.
    private mutating func quoted() -> String? {
        let mark = text[index]
        index += 1
        if mark == "\\" {
            guard let next = current else { return "" }
            guard next != "\r\n" else { return nil }
            index += 1
            return next == "\n" ? "" : String(next)
        }
        var result = ""
        while let character = current, character != mark {
            if mark == "\"" {
                if character == "`" || (character == "$" && index + 1 < text.count && "({".contains(text[index + 1])) { return nil }
                if character == "\\", index + 1 < text.count, "\"\\$`".contains(text[index + 1]) { index += 1 }
            }
            result.append(text[index])
            index += 1
        }
        guard current == mark else { return nil }
        index += 1
        return result
    }

    private mutating func plainWord() -> (text: String, isQuoted: Bool)? {
        while current == " " || current == "\t" { index += 1 }
        var result = "", isQuoted = false
        while let character = current, !character.isWhitespace, !";|&<>()".contains(character) {
            if startsExpansion { return nil }
            if "'\"\\".contains(character) {
                guard let part = quoted() else { return nil }
                result += part
                isQuoted = true
            } else {
                result.append(character)
                index += 1
            }
        }
        return result.isEmpty ? nil : (result, isQuoted)
    }

    private mutating func redirectsNowhere() -> Bool {
        index += 1
        if current == ">" { index += 1 }
        if current == "&" {
            index += 1
            return plainWord()?.text.allSatisfy(\.isNumber) ?? false
        }
        return plainWord()?.text == "/dev/null"
    }

    private mutating func input() -> Bool {
        var marks = 0
        while current == "<" { marks += 1; index += 1 }
        let stripsTabs = marks == 2 && current == "-"
        if stripsTabs { index += 1 }
        endWord()
        if current == "(" { return false }
        guard let (target, isQuoted) = plainWord() else { return false }
        if marks == 2 { heredocs.append(.init(delimiter: target, isQuoted: isQuoted, stripsTabs: stripsTabs)) }
        return marks <= 3
    }

    private mutating func skipHeredocs() -> Bool {
        defer { heredocs = [] }
        for heredoc in heredocs {
            while index < text.count {
                let end = text[index...].firstIndex { $0 == "\n" || $0 == "\r\n" } ?? text.count
                let line = String(text[index..<end])
                index = min(end + 1, text.count)
                if (heredoc.stripsTabs ? String(line.drop { $0 == "\t" }) : line) == heredoc.delimiter { break }
                if !heredoc.isQuoted, line.contains("`") || line.contains("$(") || line.hasSuffix("\\") { return false }
            }
        }
        return true
    }
}
