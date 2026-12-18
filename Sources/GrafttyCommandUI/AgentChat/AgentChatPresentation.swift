import Foundation
import GrafttyProtocol
import SwiftUI

/// Presentation groups keep provider items intact and use their first ID so
/// expanding a group survives later streamed items arriving in that group.
enum AgentChatPresentation {
    final class Transcript {
        let rows: [Row]
        let worktreePath: String?
        let sequence: Int

        init(_ snapshot: AgentChatSnapshot, worktreePath: String?) {
            rows = AgentChatPresentation.rows(snapshot.items, worktreePath: worktreePath)
            self.worktreePath = worktreePath
            sequence = snapshot.sequence
        }

        private init(rows: [Row], sequence: Int, worktreePath: String?) {
            self.rows = rows
            self.sequence = sequence
            self.worktreePath = worktreePath
        }

        func updating(_ update: AgentChatUpdate, snapshot: AgentChatSnapshot) -> Transcript? {
            let id: String
            switch update.event {
            case .textDelta(let itemID, _, _, _): id = itemID
            case .item(let item): id = item.id
            default: return Transcript(rows: rows, sequence: snapshot.sequence, worktreePath: worktreePath)
            }
            guard let last = snapshot.items.last, last.id == id else { return nil }
            var updated = rows
            if let previous = rows.last, previous.id == id, !previous.isActivity, last.kind == .agent {
                updated[updated.count - 1] = Row(items: [last], isActivity: false, turn: previous.turn, isWhy: previous.isWhy)
            } else {
                // Reconsider the preceding work and any short narration now bracketed by work.
                let suffix = rows.suffix(3)
                let appended = rows.last?.items.last?.id != id
                let count = suffix.reduce(appended ? 1 : 0) { $0 + $1.items.count }
                updated.removeLast(suffix.count)
                updated += AgentChatPresentation.rows(Array(snapshot.items.suffix(count)),
                    worktreePath: worktreePath, initialTurn: updated.last?.turn, initialWhy: updated.last?.isWhy == true)
            }
            return Transcript(rows: updated, sequence: snapshot.sequence, worktreePath: worktreePath)
        }
    }

    struct Row: Identifiable, Equatable {
        var id: String { items[0].id }
        let items: [AgentChatItem]
        let turn: String?
        // Retain internal rows for incremental indexing and terminal history.
        // They are shown by the depth stack, outside the normal conversation.
        let isWhy: Bool
        // Notices can arrive independently while the skill is running.
        var isHidden: Bool { isWhy && items.first?.kind != .notice }
        let isActivity: Bool
        /// Precomputed factual summary so historical collapsed rows skip string
        /// work while later replies stream.
        let summary: String
        let steps: [AgentChatItem]

        init(items: [AgentChatItem], isActivity: Bool, worktreePath: String? = nil, turn: String? = nil, isWhy: Bool = false) {
            self.items = items
            self.turn = turn
            self.isWhy = isWhy
            self.isActivity = isActivity
            steps = isActivity ? Self.displaySteps(items, worktreePath: worktreePath) : []
            summary = isActivity ? Self.makeSummary(for: steps) : ""
        }

        /// Keep the protocol items intact. Repeated reads retain all output in arrival order.
        private static func displaySteps(_ items: [AgentChatItem], worktreePath: String?) -> [AgentChatItem] {
            var result: [AgentChatItem] = []
            var reads: [String: (index: Int, count: Int)] = [:]
            for var item in items {
                if item.kind == .tool, item.text.hasPrefix("Read: ") {
                    let raw = String(item.text.dropFirst(6))
                    let source = raw.hasPrefix("file://") ? URL(string: raw)?.path ?? raw : raw
                    let key = worktreePath.flatMap { root in
                        source.hasPrefix("/") || source.contains("://") ? nil : (root as NSString).appendingPathComponent(source)
                    } ?? source
                    item.text = "Read " + AgentChatPresentation.displayPath(source, root: worktreePath)
                    if item.isComplete {
                        if var read = reads[key] {
                            read.count += 1
                            result[read.index].text = item.text + " ×" + String(read.count)
                            if let detail = item.detail, !detail.isEmpty {
                                if result[read.index].detail?.isEmpty == false {
                                    result[read.index].detail?.append("\n\n" + detail)
                                } else {
                                    result[read.index].detail = detail
                                }
                            }
                            reads[key] = read
                            continue
                        }
                        reads[key] = (result.count, 1)
                    }
                } else if item.kind == .fileChange {
                    item.text = item.text.components(separatedBy: "\n").map {
                        AgentChatPresentation.displayPath($0, root: worktreePath)
                    }.joined(separator: "\n")
                }
                if item.kind == .command || item.kind == .tool || item.kind == .fileChange {
                    item.text = AgentChatPresentation.displayFileReferences(item.text, root: worktreePath)
                }
                result.append(item)
            }
            return result
        }

        /// A cancelled turn can leave incomplete items in history. Only the most
        /// recent activity group of an active conversation can report live work.
        func currentStep(in snapshot: AgentChatSnapshot) -> AgentChatItem? {
            guard isActivity, snapshot.turnState == .active, snapshot.endedReason == nil,
                  items.last?.id == snapshot.items.last?.id else { return nil }
            return items.last { !$0.isComplete }
        }

        func liveLabel(in snapshot: AgentChatSnapshot) -> String? {
            if isWhy { return nil }
            if let current = currentStep(in: snapshot) {
                if current.kind == .reasoning { return "Thinking…" }
                return steps.first { $0.id == current.id }?.text
            }
            if let last = items.last, last.kind == .agent, !last.isComplete { return "Writing…" }
            return nil
        }

        /// Factual one-line summary of the actual edits, commands, and tools in
        /// this group, without inventing status or counts that the provider did not report.
        static func makeSummary(for items: [AgentChatItem]) -> String {
            var seenFiles = Set<String>()
            var fileNames: [String] = []
            var sawGenericFileChange = false
            var commands: [String] = []
            var tools: [String] = []
            var reads: [String] = []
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
                    let command = firstNonEmptyLine(item.text)
                    let words = command.split(whereSeparator: \.isWhitespace)
                    if words.prefix(3) == ["graftty", "context", "show"] ||
                        words.prefix(3) == ["graftty", "context", "update"] { continue }
                    commands.append(command)
                case .tool:
                    if item.text.hasPrefix("Read ") {
                        let name = String(item.text.dropFirst(5))
                        if (name.components(separatedBy: " ×")[0] as NSString).lastPathComponent != "SKILL.md" {
                            reads.append(name)
                        }
                    } else {
                        tools.append(firstNonEmptyLine(item.text))
                    }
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
            if reads.count == 1 {
                parts.append("read \(reads[0])")
            } else if reads.count > 1 {
                parts.append("read \(reads.count) files")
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

    enum PromptPart: Equatable {
        case user(String)
        case notes(sender: String, messages: [String])
    }

    static func promptParts(_ text: String) -> [PromptPart] {
        let prompt = userText(text)
        guard prompt.contains("<graftty-peer-message") else { return [.user(prompt)] }
        var parts: [PromptPart] = []
        var lastAddress: String?
        for part in WorktreePromptContent.parts(in: prompt) {
            switch part.source {
            case .user: parts.append(.user(part.text))
            case .agent(let address):
                let components = address?.split(separator: "#", maxSplits: 1) ?? []
                let worktree = components.first?.split(separator: "/").last.map(String.init) ?? "Agent"
                let sender = components.count == 2 ? String(components[1]) : nil
                let name = sender.flatMap { id in
                    id.range(of: #"^(codex|claude|antigravity)-[0-9a-f]+$"#, options: .regularExpression) == nil ? id : nil
                } ?? worktree
                if lastAddress == address, case .notes(_, let messages) = parts.last {
                    parts[parts.count - 1] = .notes(sender: name, messages: messages + [part.text])
                } else {
                    parts.append(.notes(sender: name, messages: [part.text]))
                }
                lastAddress = address
            case .generated: continue
            }
        }
        return parts
    }

    static func userText(_ text: String) -> String {
        ManagedAgentPrompt.userText(text)
    }

    /// Provider descriptions can embed paths in shell commands or prose. Keep the original
    /// item for inspection and rewrite only absolute path tokens in the visible label.
    private static let pathTokens = try! NSRegularExpression(
        pattern: #"(?<![\w/:])(?:file://)?/(?:[^\s\"'\x60|;<>]+)"#
    )

    private static func displayFileReferences(_ text: String, root: String?) -> String {
        guard text.contains("/") else { return text }
        let original = text as NSString
        let matches = pathTokens.matches(in: text, range: NSRange(location: 0, length: original.length))
        let display = NSMutableString(string: text)
        for match in matches.reversed() {
            let token = original.substring(with: match.range)
            display.replaceCharacters(in: match.range, with: displayPath(token, root: root))
        }
        return display as String
    }

    static func displayPath(_ raw: String, root: String?) -> String {
        let path = raw.hasPrefix("file://") ? URL(string: raw)?.path ?? raw : raw
        if let root {
            let prefix = root.hasSuffix("/") ? root : root + "/"
            if path.hasPrefix(prefix) { return String(path.dropFirst(prefix.count)) }
        }
        // The transcript can come from another host with a different home directory.
        if let root {
            let parts = root.split(separator: "/")
            if (root.hasPrefix("/Users/") || root.hasPrefix("/home/")), parts.count >= 2 {
                let home = "/" + parts.prefix(2).joined(separator: "/") + "/"
                if path.hasPrefix(home) { return "~/" + path.dropFirst(home.count) }
            }
        }
        return path
    }

    static func rows(_ items: [AgentChatItem], worktreePath: String? = nil, initialTurn: String? = nil, initialWhy: Bool = false) -> [Row] {
        var rows: [Row] = []
        var group: [AgentChatItem] = []
        var turn = initialTurn
        var isWhy = initialWhy
        func flush() {
            if !group.isEmpty {
                rows.append(Row(items: group, isActivity: true, worktreePath: worktreePath, turn: turn, isWhy: isWhy))
                group.removeAll(keepingCapacity: true)
            }
        }
        for (index, item) in items.enumerated() {
            if group.last?.turnID != item.turnID { flush() }
            if item.kind == .user {
                flush()
                turn = item.turnID ?? item.id
                isWhy = AgentChatWhy.requestID(in: item.text) != nil
            } else if let explicit = item.turnID {
                if turn != explicit { isWhy = false }
                turn = explicit
            }
            // A user or notice always ends the group, including on providers with no turn IDs.
            // Fold a brief interjection only once further work establishes that it was narration.
            let next = items.index(after: index)
            let narration = item.kind == .agent && item.cloudPreviews == nil && item.isComplete && !group.isEmpty &&
                item.text.utf8.count <= 180 && !item.text.contains("\n") &&
                next < items.endIndex && items[next].turnID == item.turnID && isWork(items[next])
            if isWork(item) || narration {
                group.append(item)
            } else {
                flush()
                rows.append(Row(items: [item], isActivity: false, turn: turn, isWhy: isWhy))
            }
        }
        flush()
        return rows
    }

    private static func isWork(_ item: AgentChatItem) -> Bool {
        switch item.kind {
        case .command, .tool, .fileChange, .reasoning: true
        case .agent, .user, .notice: false
        }
    }

}

/// Foundation parses Markdown; the view gives its block presentation intents
/// the spacing and markers that SwiftUI Text does not draw on its own.
enum AgentChatMarkdown {
    struct Block {
        enum Kind: Equatable {
            case image, document, paragraph, heading(Int), bullet, numbered(Int), listContinuation, quote, code(String?), table
        }
        var text: AttributedString
        let kind: Kind
        let depth: Int
        var tableRows: [[AttributedString]] = []
        var resource: URL?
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
        for (intent, image, range) in parsed.runs[\.presentationIntent, \.imageURL] {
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
            // Use parsed intents so fenced examples never load as resources.
            if kind == .paragraph, let url = image ?? text.link,
               url.scheme?.lowercased() == "https", url.host != nil {
                let isDocument = ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "csv", "txt", "md", "rtf"]
                    .contains(url.pathExtension.lowercased())
                if image != nil || isDocument {
                    let label = String(text.characters)
                    let title = label.isEmpty || label == "\u{fffc}" ? url.lastPathComponent : label
                    result.append(Block(text: AttributedString(title), kind: image == nil ? .document : .image,
                                        depth: 0, resource: url))
                    continue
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
