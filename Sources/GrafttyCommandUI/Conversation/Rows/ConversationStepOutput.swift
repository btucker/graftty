import Foundation
import GrafttyProtocol

/// What an open step shows below its line.
enum ConversationStepOutput: Equatable, Sendable {
    case loading, missing
    case text([ConversationTerminalText.Line])
    case diff([ConversationDiffLine])
    case image(Data)

    init(_ data: Data, of step: ConversationStep) {
        if Self.isImage(data) { self = .image(data); return }
        let text = String(decoding: data, as: UTF8.self)
        let changes = ConversationDiffLine.isDiff(text, of: step) ? ConversationDiffLine.lines(text) : []
        // A file that was only renamed, or is not text, has no lines.
        self = changes.isEmpty ? .text(ConversationTerminalText.lines(text)) : .diff(changes)
    }

    private static func isImage(_ data: Data) -> Bool {
        [[0x89, 0x50, 0x4E, 0x47], [0xFF, 0xD8, 0xFF], [0x47, 0x49, 0x46, 0x38]].contains { data.starts(with: $0) }
            || data.starts(with: Data("RIFF".utf8)) && data.dropFirst(8).starts(with: Data("WEBP".utf8))
    }

    func names(_ paths: [String]) -> Bool {
        guard case .diff(let lines) = self else { return false }
        let headings = lines.filter { $0.kind == .heading }.map(\.text)
        // A step may give the whole path and its output only the end of it.
        return paths.allSatisfy { path in headings.contains { path == $0 || path.hasSuffix("/" + $0) } }
    }

    var copyText: String? {
        switch self {
        case .text(let lines): lines.map(\.text).joined(separator: "\n")
        case .diff(let lines): lines.map(\.source).joined(separator: "\n")
        case .loading, .missing, .image: nil
        }
    }
}

struct ConversationDiffLine: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case added, removed, same, heading }
    let kind: Kind
    let text: String

    var source: String {
        switch kind {
        case .added: "+" + text
        case .removed: "-" + text
        case .same: " " + text
        case .heading: text
        }
    }

    static func isDiff(_ text: String, of step: ConversationStep) -> Bool {
        if text.hasPrefix("diff --git ") || text.hasPrefix("--- ") && text.contains("\n+++ ") { return true }
        guard step.added != nil || step.removed != nil else { return false }
        return text.split(separator: "\n").contains { $0.hasPrefix("@@") || $0.hasPrefix("+") || $0.hasPrefix("-") }
    }

    private enum Place { case names, changes, wholeFile }

    static func lines(_ diff: String) -> [Self] {
        var lines = diff.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        if lines.last?.isEmpty == true { lines.removeLast() }
        // Before the first change, +++ and --- name files. After it, they are text.
        var place = diff.contains("@@") ? Place.names : .changes, before = "", rest = (old: 0, new: 0)
        return zip(lines, lines.dropFirst() + [""]).compactMap { line, next in
            // Codex puts the changes of several files together without a line of Git's between them.
            let beginsFile = rest == (0, 0) && line.hasPrefix("--- ") && next.hasPrefix("+++ ")
            if line.hasPrefix("diff --git ") || beginsFile { place = .names }
            if line.hasPrefix("@@") {
                place = .changes
                rest = lineCounts(ofChange: line)
                return .init(kind: .heading, text: String(line))
            }
            switch place {
            case .names:
                if line.hasPrefix("--- ") { before = path(line, side: "a/") }
                guard line.hasPrefix("+++ ") else { return nil }
                // Codex gives a new or deleted file as its text, without signs.
                if !next.hasPrefix("@@") { place = .wholeFile }
                let after = path(line, side: "b/")
                return .init(kind: .heading, text: after == "/dev/null" ? before : after)
            case .wholeFile: return .init(kind: .same, text: String(line))
            case .changes: break
            }
            if line.first != "+", line.first != "\\" { rest.old = max(0, rest.old - 1) }
            if line.first != "-", line.first != "\\" { rest.new = max(0, rest.new - 1) }
            switch line.first {
            case "+": return .init(kind: .added, text: String(line.dropFirst()))
            case "-": return .init(kind: .removed, text: String(line.dropFirst()))
            case "\\": return nil
            case " ": return .init(kind: .same, text: String(line.dropFirst()))
            default: return .init(kind: .same, text: String(line))
            }
        }
    }

    private static func lineCounts(ofChange heading: Substring) -> (old: Int, new: Int) {
        guard let counts = heading.prefixMatch(of: #/@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))?/#) else { return (0, 0) }
        return (counts.1.flatMap { Int($0) } ?? 1, counts.2.flatMap { Int($0) } ?? 1)
    }

    static func files(in diff: String) -> [String] {
        var sections: [[Substring]] = [[]]
        for line in diff.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            if line.hasPrefix("diff --git ") { sections.append([]) }
            sections[sections.endIndex - 1].append(line)
        }
        return sections.flatMap { section -> [String] in
            let named = lines(section.joined(separator: "\n")).filter { $0.kind == .heading && !$0.text.hasPrefix("@@") }.map(\.text)
            guard named.isEmpty, let first = section.first, first.hasPrefix("diff --git ") else { return named }
            // A file that was only renamed, or is not text.
            return first.components(separatedBy: " b/").suffix(1)
        }.reduce(into: []) { files, file in
            if !files.contains(file) { files.append(file) }
        }
    }

    private static func path(_ line: Substring, side: String) -> String {
        // Git ends a path with a tab when it has a space, and other programs put the time after one.
        let path = line.dropFirst(4).prefix { $0 != "\t" }
        return String(path.hasPrefix(side) ? path.dropFirst(side.count) : path)
    }
}

/// A piece of an open step, small enough to draw at once.
enum ConversationStepPiece: Equatable {
    case reason(title: String, lines: [String])
    case command(String)
    case text([ConversationTerminalText.Line])
    case diff([ConversationDiffLine])
    case image(Data)
    case words(String)

    private static let mostLines = 60
    private static let mostCharacters = 4_000

    static func pieces(of step: ConversationStep, output: ConversationStepOutput) -> [Self] {
        let output = step.state == .running ? .text(ConversationTerminalText.lines(step.outputTail)) : output
        var pieces: [Self] = []
        if step.state == .failed {
            let reasons = if case .text(let lines) = output { ConversationStepText.reasons(in: lines.map(\.text).joined(separator: "\n")) } else { [String]() }
            pieces.append(.reason(title: step.exitStatus.map { "Exit code \($0)" } ?? "It failed", lines: reasons))
        }
        if let command = step.command {
            let lines = ConversationStepText.command(command).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            pieces += groups(lines, size: \.utf8.count).map { .command($0.joined(separator: "\n")) }
        } else if !step.paths.isEmpty, !output.names(step.paths) {
            pieces.append(.command(step.paths.joined(separator: "\n")))
        }
        switch output {
        case .loading: pieces.append(.words("Loading…"))
        case .missing: pieces.append(.words("The output could not be loaded."))
        case .text(let lines) where lines.isEmpty: pieces.append(.words(step.state == .running ? "No output yet" : "No output"))
        case .text(let lines): pieces += groups(lines) { $0.runs.reduce(0) { $0 + $1.text.utf8.count } }.map { .text($0) }
        case .diff(let lines): pieces += groups(lines, size: \.text.utf8.count).map { .diff($0) }
        case .image(let data): pieces.append(.image(data))
        }
        return pieces
    }

    private static func groups<Line>(_ lines: [Line], size: (Line) -> Int) -> [[Line]] {
        var groups: [[Line]] = [], current: [Line] = [], characters = 0
        for line in lines {
            let count = size(line)
            if !current.isEmpty, current.count == mostLines || characters + count > mostCharacters {
                groups.append(current)
                (current, characters) = ([], 0)
            }
            current.append(line)
            characters += count
        }
        return current.isEmpty ? groups : groups + [current]
    }
}
