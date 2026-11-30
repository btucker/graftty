import Foundation
import GrafttyProtocol
import SwiftUI

/// Presentation groups keep provider items intact and use their first ID so
/// expanding a group survives later streamed items arriving in that group.
enum AgentChatPresentation {
    struct Row: Identifiable {
        var id: String { items[0].id }
        var items: [AgentChatItem]
        let isActivity: Bool

        /// A cancelled turn can leave incomplete items in history. Only the most
        /// recent activity group of an active conversation can report live work.
        func currentStep(in snapshot: AgentChatSnapshot) -> AgentChatItem? {
            guard isActivity, snapshot.turnState == .active, snapshot.endedReason == nil,
                  items.last?.id == snapshot.items.last?.id else { return nil }
            return items.last { !$0.isComplete }
        }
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
