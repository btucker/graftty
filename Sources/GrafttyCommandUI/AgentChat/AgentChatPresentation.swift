import Foundation
import GrafttyProtocol
import SwiftUI

/// Presentation groups keep provider items intact and use their first ID so
/// expanding a group survives later streamed items arriving in that group.
enum AgentChatPresentation {
    struct Row: Identifiable, Equatable {
        var id: String { items[0].id }
        var items: [AgentChatItem]
        let isActivity: Bool
        /// Precomputed factual summary so historical collapsed rows skip string
        /// work while later replies stream.
        var summary: String

        init(items: [AgentChatItem], isActivity: Bool) {
            self.items = items
            self.isActivity = isActivity
            self.summary = isActivity ? Self.makeSummary(for: items) : ""
        }

        /// A cancelled turn can leave incomplete items in history. Only the most
        /// recent activity group of an active conversation can report live work.
        func currentStep(in snapshot: AgentChatSnapshot) -> AgentChatItem? {
            guard isActivity, snapshot.turnState == .active, snapshot.endedReason == nil,
                  items.last?.id == snapshot.items.last?.id else { return nil }
            return items.last { !$0.isComplete }
        }

        /// Factual one-line summary of the actual edits, commands, and tools in
        /// this group, without inventing status or counts that the provider did not report.
        static func makeSummary(for items: [AgentChatItem]) -> String {
            var seenFiles = Set<String>()
            var fileNames: [String] = []
            var sawGenericFileChange = false
            var commands: [String] = []
            var tools: [String] = []
            for item in items {
                switch item.kind {
                case .fileChange:
                    var foundNamedFile = false
                    for raw in item.text.split(whereSeparator: \.isNewline) {
                        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty, trimmed != "Changed files" else { continue }
                        let normalized = normalizedPath(trimmed)
                        guard !normalized.isEmpty, normalized != "/", normalized != ".", normalized != ".." else { continue }
                        let name = (normalized as NSString).lastPathComponent
                        guard !name.isEmpty, name != "/", name != ".", name != ".." else { continue }
                        foundNamedFile = true
                        if seenFiles.insert(normalized).inserted {
                            fileNames.append(name)
                        }
                    }
                    if !foundNamedFile { sawGenericFileChange = true }
                case .command:
                    commands.append(firstNonEmptyLine(item.text))
                case .tool:
                    tools.append(firstNonEmptyLine(item.text))
                case .reasoning, .user, .agent, .notice:
                    break
                }
            }
            var parts: [String] = []
            if fileNames.count == 1 && !sawGenericFileChange {
                parts.append("edited \(fileNames[0])")
            } else if fileNames.count > 1 && !sawGenericFileChange {
                parts.append("edited \(fileNames.count) files")
            } else if !fileNames.isEmpty || sawGenericFileChange {
                parts.append("edited files")
            }
            if commands.count == 1 {
                if parts.isEmpty, tools.isEmpty, !commands[0].isEmpty {
                    parts.append("ran \(commands[0])")
                } else {
                    parts.append("ran 1 command")
                }
            } else if commands.count > 1 {
                parts.append("ran \(commands.count) commands")
            }
            if tools.count == 1 {
                if parts.isEmpty, !tools[0].isEmpty {
                    return tools[0]
                }
                parts.append("used 1 tool")
            } else if tools.count > 1 {
                parts.append("used \(tools.count) tools")
            }
            guard let first = parts.first else { return "Work details" }
            let joined = parts.joined(separator: ", ")
            guard let initial = first.first else { return joined }
            return initial.uppercased() + joined.dropFirst()
        }

        private static func normalizedPath(_ raw: String) -> String {
            var path = raw
            while path.hasPrefix("./") { path.removeFirst(2) }
            while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
            return path
        }

        private static func firstNonEmptyLine(_ text: String) -> String {
            for line in text.split(whereSeparator: \.isNewline) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
            return ""
        }
    }

    static func liveStep(in snapshot: AgentChatSnapshot) -> String? {
        guard let last = snapshot.items.last else { return nil }
        for item in snapshot.items.reversed() {
            guard item.turnID == last.turnID else { break }
            switch item.kind {
            case .reasoning, .command, .tool, .fileChange:
                if !item.isComplete {
                    if item.kind == .reasoning { return "Thinking…" }
                    return item.text.split(whereSeparator: \.isNewline).first.map(String.init)
                }
            case .agent: return last.kind == .agent && !last.isComplete ? "Writing…" : nil
            case .user, .notice: return nil
            }
            if item.turnID == nil { break }
        }
        return nil
    }

    static func rows(_ items: [AgentChatItem]) -> [Row] {
        var rows: [Row] = []
        for item in items {
            let activity: Bool
            switch item.kind {
            case .reasoning, .command, .tool, .fileChange: activity = true
            case .user, .agent, .notice: activity = false
            }
            if activity, let index = rows.indices.last, rows[index].isActivity,
               let turn = item.turnID, rows[index].items.last?.turnID == turn {
                rows[index].items.append(item)
            } else {
                rows.append(Row(items: [item], isActivity: activity))
            }
        }
        for index in rows.indices where rows[index].isActivity {
            rows[index].summary = Row.makeSummary(for: rows[index].items)
        }
        return rows
    }
}

/// Foundation parses Markdown; the view gives its block presentation intents
/// the spacing and markers that SwiftUI Text does not draw on its own.
enum AgentChatMarkdown {
    struct Block {
        enum Kind: Equatable {
            case paragraph, heading(Int), bullet, numbered(Int), listContinuation, quote, code(String?), table
        }
        var text: AttributedString
        let kind: Kind
        let depth: Int
        var tableRows: [[AttributedString]] = []
    }

    static func blocks(_ source: String) -> [Block] {
        guard !source.isEmpty else { return [] }
        guard var parsed = try? AttributedString(markdown: source) else {
            return [Block(text: AttributedString(source), kind: .paragraph, depth: 0)]
        }
        // A low-contrast palette uses the foreground for links and body text.
        for (link, range) in parsed.runs[\.link] where link != nil {
            parsed[range].swiftUI.underlineStyle = .single
        }
        // Subtle tonal backing separates inline code from surrounding prose.
        for (inlineIntent, range) in parsed.runs[\.inlinePresentationIntent]
            where inlineIntent?.contains(.code) == true {
            parsed[range].swiftUI.backgroundColor = Color.primary.opacity(0.08)
        }
        var result: [Block] = []
        var markedItems: Set<Int> = []
        var tableID: Int?
        for (intent, range) in parsed.runs[\.presentationIntent] {
            let components = intent?.components ?? []
            var text = AttributedString(parsed[range])
            text.presentationIntent = nil
            if case .tableCell(let column) = components.first?.kind,
               let table = components.first(where: { if case .table = $0.kind { true } else { false } }) {
                if table.identity != tableID {
                    result.append(Block(text: "", kind: .table, depth: 0))
                    tableID = table.identity
                }
                let row = components.compactMap { component -> Int? in
                    if case .tableRow(let index) = component.kind { return index }
                    return nil
                }.first ?? 0
                result[result.count - 1].setCell(text, row: row, column: column)
                continue
            }
            var kind: Block.Kind = .paragraph
            let listDepth = components.filter {
                switch $0.kind { case .orderedList, .unorderedList: true; default: false }
            }.count
            for component in components {
                switch component.kind {
                case .header(let level): kind = .heading(level)
                case .codeBlock(let language): kind = .code(language)
                case .blockQuote: if kind == .paragraph { kind = .quote }
                default: break
                }
            }
            // Components run from the innermost block to its parents. The
            // nearest list owns the marker, even inside a different list type.
            if kind == .paragraph,
               let item = components.first(where: { if case .listItem = $0.kind { true } else { false } }),
               case .listItem(let ordinal) = item.kind {
                let list = components.first {
                    switch $0.kind { case .orderedList, .unorderedList: true; default: false }
                }
                if markedItems.insert(item.identity).inserted {
                    kind = list?.kind == .orderedList ? .numbered(ordinal) : .bullet
                } else {
                    kind = .listContinuation
                }
            }
            result.append(Block(text: text, kind: kind, depth: max(0, listDepth - 1)))
        }
        return result
    }
}

private extension AgentChatMarkdown.Block {
    mutating func setCell(_ text: AttributedString, row: Int, column: Int) {
        // Empty cells have no attributed run. Use Foundation's row and column
        // indices so subsequent values still sit under the correct header.
        while tableRows.count <= row { tableRows.append([]) }
        while tableRows[row].count <= column { tableRows[row].append("") }
        tableRows[row][column] = text
    }
}
