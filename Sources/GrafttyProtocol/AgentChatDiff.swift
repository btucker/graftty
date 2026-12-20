import Foundation

/// Parsed unified diff representation shared between provider decoders and Chat UI.
public struct AgentChatDiff: Equatable, Sendable {
    public enum LineKind: Equatable, Sendable {
        case header
        case hunk
        case addition
        case deletion
        case context
    }

    public struct Line: Identifiable, Equatable, Sendable {
        public let id: Int
        public let kind: LineKind
        public let text: String

        public init(id: Int, kind: LineKind, text: String) {
            self.id = id
            self.kind = kind
            self.text = text
        }
    }

    public let lines: [Line]
    public let additions: Int
    public let deletions: Int

    public var isEmpty: Bool { lines.isEmpty }
    public var hasChanges: Bool { additions > 0 || deletions > 0 }

    /// True when the source looks like a real unified diff rather than arbitrary
    /// prose/error text that happens to contain a hyphenated bullet.
    public var looksLikeUnifiedDiff: Bool {
        guard hasChanges else { return false }
        var hasHeaderOrHunk = false
        var nonDiffLines = 0
        for line in lines {
            switch line.kind {
            case .header, .hunk:
                hasHeaderOrHunk = true
            case .addition, .deletion:
                break
            case .context:
                if !line.text.isEmpty && !line.text.hasPrefix(" ") && !line.text.hasPrefix("\\") && line.text != "…" {
                    nonDiffLines += 1
                }
            }
        }
        return hasHeaderOrHunk || nonDiffLines == 0
    }

    public init(lines: [Line], additions: Int, deletions: Int) {
        self.lines = lines
        self.additions = additions
        self.deletions = deletions
    }

    public static func parse(_ source: String) -> AgentChatDiff {
        let rawLines = source.split(separator: "\n", omittingEmptySubsequences: false)
        var parsed: [Line] = []
        parsed.reserveCapacity(rawLines.count)
        var additions = 0
        var deletions = 0
        var seenHunkOrChange = false
        for (index, raw) in rawLines.enumerated() {
            let line = String(raw)
            let kind: LineKind
            if line.hasPrefix("diff ") || line.hasPrefix("index ")
                || (!seenHunkOrChange && (line.hasPrefix("--- ") || line.hasPrefix("+++ ")))
                || line.hasPrefix("--- a/") || line.hasPrefix("+++ b/")
                || line.hasPrefix("--- /dev/null") || line.hasPrefix("+++ /dev/null") {
                kind = .header
            } else if line.hasPrefix("@@") {
                kind = .hunk
                seenHunkOrChange = true
            } else if line.hasPrefix("+") {
                kind = .addition
                additions += 1
                seenHunkOrChange = true
            } else if line.hasPrefix("-") {
                kind = .deletion
                deletions += 1
                seenHunkOrChange = true
            } else {
                kind = .context
            }
            parsed.append(Line(id: index, kind: kind, text: line))
        }
        return AgentChatDiff(lines: parsed, additions: additions, deletions: deletions)
    }

    /// Synthesizes a readable unified diff from before/after text (e.g. Claude's
    /// `Edit`/`MultiEdit`/`Write` or Antigravity's `replacementChunks`), budgeting
    /// old and new sections proportionally so large edits preserve both sides.
    public static func synthesize(old: String, new: String, limit: Int = 8_000) -> String? {
        guard old != new else { return nil }
        let oldLines = old.isEmpty ? [] : old.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let newLines = new.isEmpty ? [] : new.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        var prefix = 0
        while prefix < oldLines.count, prefix < newLines.count, oldLines[prefix] == newLines[prefix] {
            prefix += 1
        }
        var oldEnd = oldLines.count
        var newEnd = newLines.count
        while oldEnd > prefix, newEnd > prefix, oldLines[oldEnd - 1] == newLines[newEnd - 1] {
            oldEnd -= 1
            newEnd -= 1
        }
        let contextBefore = max(0, prefix - 2)
        let contextAfterCount = min(2, oldLines.count - oldEnd)

        let beforeSlice = contextBefore < prefix ? oldLines[contextBefore..<prefix].map { " " + $0 } : []
        let removedSlice = oldLines[prefix..<oldEnd].map { "-" + $0 }
        let addedSlice = newLines[prefix..<newEnd].map { "+" + $0 }
        let afterSlice = contextAfterCount > 0 ? oldLines[oldEnd..<(oldEnd + contextAfterCount)].map { " " + $0 } : []

        let full = (beforeSlice + removedSlice + addedSlice + afterSlice).joined(separator: "\n")
        guard !full.isEmpty else { return nil }
        if full.count <= limit { return full }

        // Split the budget across removed and added sections so neither side is
        // completely starved on large edits.
        let halfBudget = max(64, (limit - 32) / 2)
        var out: [String] = []
        out.append(contentsOf: beforeSlice.prefix(2))
        out.append(contentsOf: capped(removedSlice, budget: addedSlice.isEmpty ? limit - 32 : halfBudget))
        out.append(contentsOf: capped(addedSlice, budget: removedSlice.isEmpty ? limit - 32 : halfBudget))
        let joined = out.joined(separator: "\n")
        if joined.count <= limit { return joined }
        return String(joined.prefix(max(1, limit - 1))) + "…"
    }

    private static func capped(_ lines: [String], budget: Int) -> [String] {
        var result: [String] = []
        var used = 0
        for line in lines {
            let cost = line.count + 1
            if used + cost > budget {
                result.append("…")
                break
            }
            result.append(line)
            used += cost
        }
        return result
    }
}
