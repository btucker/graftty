import Foundation
import GrafttyProtocol
import SwiftUI

/// Presentation groups keep provider items intact and use their first ID so
/// expanding a group survives later streamed items arriving in that group.
enum AgentChatPresentation {
    final class Transcript {
        let rows: [Row]
        let railMessages: [AgentChatScrollRail.MessageItem]
        let worktreePath: String?
        let sequence: Int

        init(_ snapshot: AgentChatSnapshot, worktreePath: String?) {
            let built = AgentChatPresentation.rows(snapshot.items, worktreePath: worktreePath)
            rows = built
            railMessages = built.flatMap(\.railMessages)
            self.worktreePath = worktreePath
            sequence = snapshot.sequence
        }

        private init(rows: [Row], railMessages: [AgentChatScrollRail.MessageItem], sequence: Int, worktreePath: String?) {
            self.rows = rows
            self.railMessages = railMessages
            self.sequence = sequence
            self.worktreePath = worktreePath
        }

        func updating(_ update: AgentChatUpdate, snapshot: AgentChatSnapshot) -> Transcript? {
            let id: String
            switch update.event {
            case .textDelta(let itemID, _, _, _): id = itemID
            case .item(let item): id = item.id
            default:
                return Transcript(rows: rows, railMessages: railMessages, sequence: snapshot.sequence, worktreePath: worktreePath)
            }
            guard let last = snapshot.items.last, last.id == id else { return nil }
            var updated = rows
            var updatedRail = railMessages
            if let previous = rows.last, previous.id == id, !previous.isActivity, last.kind == .agent {
                let replacement = Row(items: [last], isActivity: false, turn: previous.turn, isWhy: previous.isWhy)
                updated[updated.count - 1] = replacement
                updatedRail.removeLast(previous.railMessages.count)
                updatedRail.append(contentsOf: replacement.railMessages)
            } else {
                // Reconsider the preceding work and any short narration now bracketed by work.
                let suffix = rows.suffix(3)
                let appended = rows.last?.items.last?.id != id
                let count = suffix.reduce(appended ? 1 : 0) { $0 + $1.items.count }
                let removedRailCount = suffix.reduce(0) { $0 + $1.railMessages.count }
                updated.removeLast(suffix.count)
                updatedRail.removeLast(removedRailCount)
                let rebuilt = AgentChatPresentation.rows(Array(snapshot.items.suffix(count)),
                    worktreePath: worktreePath, initialTurn: updated.last?.turn, initialWhy: updated.last?.isWhy == true)
                updated += rebuilt
                for row in rebuilt {
                    updatedRail.append(contentsOf: row.railMessages)
                }
            }
            return Transcript(rows: updated, railMessages: updatedRail, sequence: snapshot.sequence, worktreePath: worktreePath)
        }
    }

    struct Row: Identifiable, Equatable {
        var id: String { items[0].id }
        let items: [AgentChatItem]
        let turn: String?
        // Retain internal rows for incremental indexing and terminal history.
        // They are shown by the depth stack, outside the normal conversation.
        let isWhy: Bool
        // Notices and automated messages can arrive independently while the skill is running.
        let isHidden: Bool
        let isActivity: Bool
        /// Precomputed factual summary so historical collapsed rows skip string
        /// work while later replies stream.
        let summary: String
        let steps: [AgentChatItem]
        /// Precomputed expandable diffs for file edits in this activity group.
        let fileDiffs: [FileDiffSummary]
        /// Precomputed `graftty preview` / `graftty image` files invoked in this activity group.
        let previewAttachments: [PreviewAttachment]
        /// Precomputed scroll-rail marks for this row so incremental streaming stays O(1).
        let railMessages: [AgentChatScrollRail.MessageItem]

        init(items: [AgentChatItem], isActivity: Bool, worktreePath: String? = nil, turn: String? = nil, isWhy: Bool = false) {
            self.items = items
            self.turn = turn
            self.isWhy = isWhy
            isHidden = isWhy && items.first?.kind != .notice && items.first?.isAutomatedSteer != true
            self.isActivity = isActivity
            steps = isActivity ? Self.displaySteps(items, worktreePath: worktreePath) : []
            summary = isActivity ? Self.makeSummary(for: steps) : ""
            fileDiffs = isActivity ? Self.extractFileDiffs(from: steps) : []
            previewAttachments = isActivity ? Self.extractPreviews(from: items, worktreePath: worktreePath) : []
            railMessages = AgentChatScrollRail.messages(forItems: items, isHidden: isHidden, isActivity: isActivity)
        }

        private static func extractFileDiffs(from steps: [AgentChatItem]) -> [FileDiffSummary] {
            var diffs: [FileDiffSummary] = []
            for step in steps where step.kind == .fileChange {
                guard let raw = step.detail, !raw.isEmpty else { continue }
                let parsed = AgentChatDiff.parse(raw)
                guard parsed.looksLikeUnifiedDiff else { continue }
                let paths = step.text
                    .split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty && $0 != "Changed files" }
                let label: String
                if paths.count > 1 {
                    label = "\(paths[0]) +\(paths.count - 1) more"
                } else if let first = paths.first {
                    label = first
                } else {
                    label = "File changes"
                }
                diffs.append(FileDiffSummary(id: step.id, title: label, diff: parsed, rawDiff: raw))
            }
            return diffs
        }

        private static func extractPreviews(from items: [AgentChatItem], worktreePath: String?) -> [PreviewAttachment] {
            var result: [PreviewAttachment] = []
            var seen = Set<String>()
            for item in items where item.kind == .command {
                for rawPath in AgentChatPresentation.previewCommandTargets(in: item.text) {
                    let display = AgentChatPresentation.displayPath(rawPath, root: worktreePath)
                    guard seen.insert(display).inserted else { continue }
                    let filename = (display as NSString).lastPathComponent
                    result.append(PreviewAttachment(
                        id: "\(item.id):\(display)",
                        filename: filename.isEmpty ? display : filename,
                        displayPath: display,
                        rawPath: rawPath
                    ))
                }
            }
            return result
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
                    if item.isComplete, item.outcome == nil {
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
            return items.last { item in
                !item.isComplete && item.outcome == nil && !snapshot.requests.contains { $0.itemID == item.id }
            }
        }

        /// What the row says now. `isCurrentTurn` tells work that can still
        /// be running from work that an earlier turn left without a result.
        func progress(in snapshot: AgentChatSnapshot, isCurrentTurn: Bool) -> Progress {
            var statuses: [String: StepStatus] = [:]
            let isRunning = isCurrentTurn && snapshot.turnState == .active && snapshot.endedReason == nil
            for step in steps {
                let status: StepStatus
                if snapshot.requests.contains(where: { $0.itemID == step.id }) {
                    status = .waiting
                } else if isRunning, StepStatus(step) == .unfinished {
                    status = .running
                } else {
                    status = StepStatus(step)
                }
                if status != .done { statuses[step.id] = status }
            }
            // The decision the user has to make comes before the work around it.
            let waiting = steps.filter { statuses[$0.id] == .waiting }
            if !waiting.isEmpty {
                return Progress(headline: Self.makeSummary(for: waiting) { _ in .waiting }, statuses: statuses)
            }
            guard statuses.values.contains(.running) else { return Progress(headline: summary, statuses: statuses) }
            if let current = currentStep(in: snapshot) {
                return Progress(headline: steps.first { $0.id == current.id }?.text ?? "Working…", statuses: statuses)
            }
            return Progress(headline: Self.makeSummary(for: steps) { statuses[$0.id] ?? .done }, statuses: statuses)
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
        static func makeSummary(
            for items: [AgentChatItem], status: (AgentChatItem) -> StepStatus = { StepStatus($0) }
        ) -> String {
            var work: [StepStatus: Work] = [:]
            for item in items {
                let status = status(item)
                work[status, default: Work()].add(item, status: status)
            }
            work = work.filter { !$0.value.isEmpty }
            let parts = StepStatus.allCases.flatMap { status in
                work[status]?.parts(status, isOnlyStatus: work.count == 1) ?? []
            }
            guard let first = parts.first, let initial = first.first else { return "Work details" }
            // A tool names itself, so its text is not a sentence to capitalize.
            if work.count == 1, let title = work.first?.value.loneToolTitle(work.first!.key) { return title }
            return initial.uppercased() + parts.joined(separator: ", ").dropFirst()
        }

        /// The steps of a group that share one status.
        private struct Work {
            private var seenFiles = Set<String>()
            private var files: [String] = []
            private var hasUnnamedFiles = false
            private var commands: [String] = []
            private var tools: [String] = []
            private var reads: [String] = []

            var isEmpty: Bool { files.isEmpty && !hasUnnamedFiles && commands.isEmpty && tools.isEmpty && reads.isEmpty }

            mutating func add(_ item: AgentChatItem, status: StepStatus) {
                // Routine work is left out unless something about it needs to be said.
                let skipsRoutine = status == .done
                switch item.kind {
                case .fileChange:
                    var foundNamedFile = false
                    for raw in item.text.split(whereSeparator: \.isNewline) {
                        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty, trimmed != "Changed files" else { continue }
                        let normalized = Row.normalizedPath(trimmed)
                        guard !normalized.isEmpty, normalized != "/", normalized != ".", normalized != ".." else { continue }
                        let name = (normalized as NSString).lastPathComponent
                        guard !name.isEmpty, name != "/", name != ".", name != ".." else { continue }
                        foundNamedFile = true
                        if seenFiles.insert(normalized).inserted { files.append(name) }
                    }
                    if !foundNamedFile { hasUnnamedFiles = true }
                case .command:
                    let command = Row.firstNonEmptyLine(item.text)
                    let words = command.split(whereSeparator: \.isWhitespace)
                    if skipsRoutine, words.prefix(3) == ["graftty", "context", "show"] ||
                        words.prefix(3) == ["graftty", "context", "update"] { return }
                    commands.append(command)
                case .tool:
                    if item.text.hasPrefix("Read ") {
                        let name = String(item.text.dropFirst(5))
                        if !skipsRoutine || (name.components(separatedBy: " ×")[0] as NSString).lastPathComponent != "SKILL.md" {
                            reads.append(name)
                        }
                    } else {
                        tools.append(Row.firstNonEmptyLine(item.text))
                    }
                case .reasoning, .user, .agent, .notice:
                    break
                }
            }

            /// A single tool with nothing else to report is shown as it is. That
            /// makes no claim, so it also suits a tool with no result.
            func loneToolTitle(_ status: StepStatus) -> String? {
                guard status == .done || status == .unfinished, tools.count == 1, !tools[0].isEmpty,
                      files.isEmpty, !hasUnnamedFiles, commands.isEmpty, reads.isEmpty else { return nil }
                return tools[0]
            }

            func parts(_ status: StepStatus, isOnlyStatus: Bool) -> [String] {
                var parts: [String] = []
                if hasUnnamedFiles {
                    parts.append(status.phrase(.edit, nil))
                } else if !files.isEmpty {
                    parts.append(status.phrase(.edit, files.count == 1 ? files[0] : nil, count: files.count))
                }
                if !reads.isEmpty {
                    parts.append(status.phrase(.read, reads.count == 1 ? reads[0] : nil, count: reads.count))
                }
                // Name a command that did not simply run even when other work surrounds it.
                let isNamed = parts.isEmpty && tools.isEmpty && (isOnlyStatus || status != .done)
                if !commands.isEmpty {
                    let name = commands.count == 1 && isNamed && !commands[0].isEmpty ? commands[0] : nil
                    parts.append(status.phrase(.command, name, count: commands.count))
                }
                if !tools.isEmpty {
                    let name = tools.count == 1 && parts.isEmpty && status != .done && !tools[0].isEmpty ? tools[0] : nil
                    parts.append(status.phrase(.tool, name, count: tools.count))
                }
                return parts
            }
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
        /// A Graftty, forge or background task message, with its first line.
        case notice(ChatNotice, String)
    }

    static func promptParts(_ text: String) -> [PromptPart] {
        var parts: [PromptPart] = []
        var lastAddress: String?
        for part in WorktreePromptContent.chatParts(in: userText(text)) {
            switch part.source {
            case .user: parts.append(.user(part.text))
            case .agent(let address):
                let name = senderName(address)
                if lastAddress == address, case .notes(_, let messages) = parts.last {
                    parts[parts.count - 1] = .notes(sender: name, messages: messages + [part.text])
                } else {
                    parts.append(.notes(sender: name, messages: [part.text]))
                }
                lastAddress = address
            case .generated:
                guard let notice = part.notice else { continue }
                parts.append(.notice(notice, part.text))
            }
        }
        return parts
    }

    /// An agent's own name, or its worktree's when the name is a generated one.
    private static func senderName(_ address: String?) -> String {
        guard let address, !address.isEmpty else { return "Agent" }
        // Only a path is an address. A session outside Graftty has a title, which can hold any character.
        guard address.hasPrefix("/") else { return address }
        let components = address.split(separator: "#", maxSplits: 1)
        if components.count == 2, components[1].range(of: #"^(codex|claude|antigravity)-[0-9a-f]+$"#, options: .regularExpression) == nil {
            return String(components[1])
        }
        return components[0].split(separator: "/").last.map(String.init) ?? "Agent"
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
                // A steer joins the running turn, also on providers with no turn IDs.
                turn = item.turnID ?? (item.isSteer == true ? turn : nil) ?? item.id
                if !isWhy || !item.isAutomatedSteer { isWhy = AgentChatWhy.requestID(in: item.text) != nil }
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

    struct FileDiffSummary: Identifiable, Equatable {
        let id: String
        let title: String
        let diff: AgentChatDiff
        let rawDiff: String
    }

    struct PreviewAttachment: Identifiable, Equatable {
        let id: String
        let filename: String
        let displayPath: String
        let rawPath: String
    }

    struct UserAttachment: Identifiable, Equatable {
        let id: String
        let label: String
        let path: String?
        let isImage: Bool
    }

    struct UserMessageContent: Equatable {
        let text: String
        let attachments: [UserAttachment]
    }

    /// Separates inline `[image]` markers and grafted `Read the attached images:`
    /// blocks from the human message so the UI renders attachment chips instead of
    /// raw markers.
    static func userMessageContent(_ prompt: String) -> UserMessageContent {
        var attachments: [UserAttachment] = []
        var keptLines: [String] = []
        let lines = prompt.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var index = 0
        var imageCount = 0

        func addAttachment(path: String?) {
            imageCount += 1
            if let path {
                let name = (path as NSString).lastPathComponent
                let ext = (name as NSString).pathExtension.lowercased()
                let isImage = ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tiff", "bmp"].contains(ext) || ext.isEmpty
                attachments.append(UserAttachment(
                    id: "att-\(imageCount)-\(path)",
                    label: name.isEmpty ? "Attached image" : name,
                    path: path,
                    isImage: isImage
                ))
            } else {
                attachments.append(UserAttachment(
                    id: "att-\(imageCount)",
                    label: "Image",
                    path: nil,
                    isImage: true
                ))
            }
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "[image]" {
                addAttachment(path: nil)
                index += 1
                continue
            }
            if trimmed == "Read the attached images:"
                || trimmed == "Read the following attached images before working on this task:" {
                index += 1
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    if candidate.isEmpty { break }
                    let cleaned = candidate.hasPrefix("- ") ? String(candidate.dropFirst(2)) : candidate
                    if cleaned.hasPrefix("/") || cleaned.hasPrefix("~/") || cleaned.hasPrefix("file://") {
                        let path = cleaned.hasPrefix("file://") ? URL(string: cleaned)?.path ?? cleaned : cleaned
                        addAttachment(path: path)
                        index += 1
                    } else {
                        break
                    }
                }
                continue
            }
            keptLines.append(line)
            index += 1
        }
        let text = keptLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return UserMessageContent(text: text, attachments: attachments)
    }

    /// Extracts file paths passed to `graftty preview` / `graftty image` commands,
    /// unwrapping `sh`/`zsh`/`bash -c`/`-lc` wrappers and skipping shell operators/redirections.
    static func previewCommandTargets(in command: String) -> [String] {
        let tokens = unwrappedShellTokens(in: command)
        var results: [String] = []
        var i = 0
        while i + 1 < tokens.count {
            let bin = (tokens[i] as NSString).lastPathComponent
            if bin == "graftty", (tokens[i + 1] == "preview" || tokens[i + 1] == "image") {
                var j = i + 2
                while j < tokens.count {
                    let token = tokens[j]
                    if token == "&&" || token == ";" || token == "||" || token == "|" { break }
                    if isRedirection(token) {
                        j += (token == ">" || token == ">>" || token == "<" || token == "2>" || token == "1>") ? 2 : 1
                        continue
                    }
                    if token.hasPrefix("-") {
                        if token == "--width" || token == "--pad" || token == "--pane" || token == "--worktree" {
                            j += 2
                        } else {
                            j += 1
                        }
                        continue
                    }
                    results.append(token)
                    j += 1
                }
                i = j
            } else {
                i += 1
            }
        }
        return results
    }

    private static func unwrappedShellTokens(in command: String) -> [String] {
        let tokens = shellTokens(in: command)
        guard tokens.count >= 3 else { return tokens }
        let shell = (tokens[0] as NSString).lastPathComponent
        if ["sh", "zsh", "bash"].contains(shell),
           tokens[1] == "-c" || tokens[1] == "-lc" || tokens[1] == "-cl" {
            return shellTokens(in: tokens[2])
        }
        return tokens
    }

    private static func isRedirection(_ token: String) -> Bool {
        if token.hasPrefix(">") || token.hasPrefix("<") || token.hasPrefix("&>") { return true }
        if let first = token.first, first.isNumber {
            let rest = token.drop(while: \.isNumber)
            if rest.hasPrefix(">") || rest.hasPrefix("<") { return true }
        }
        return false
    }

    private static func shellTokens(in text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if escaped {
                current.append(ch)
                escaped = false
            } else if ch == "\\", quote != "'" {
                escaped = true
            } else if let active = quote {
                if ch == active { quote = nil } else { current.append(ch) }
            } else if ch == "'" || ch == "\"" {
                quote = ch
            } else if ch.isWhitespace {
                if !current.isEmpty { tokens.append(current); current = "" }
            } else if ch == ";" {
                if !current.isEmpty { tokens.append(current); current = "" }
                tokens.append(";")
            } else if ch == "&" && i + 1 < chars.count && chars[i + 1] == "&" {
                if !current.isEmpty { tokens.append(current); current = "" }
                tokens.append("&&")
                i += 1
            } else if ch == "|" {
                if !current.isEmpty { tokens.append(current); current = "" }
                if i + 1 < chars.count && chars[i + 1] == "|" {
                    tokens.append("||")
                    i += 1
                } else {
                    tokens.append("|")
                }
            } else {
                current.append(ch)
            }
            i += 1
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func isWork(_ item: AgentChatItem) -> Bool {
        switch item.kind {
        case .command, .tool, .fileChange, .reasoning: true
        case .agent, .user, .notice: false
        }
    }

}
