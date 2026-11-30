import Foundation

/// @spec CONTEXT-30
/// Where timeline messages appear in an agent terminal's scrollback: one mark per located
/// human input or peer message, by absolute screen row (0 is the oldest row, as `scroll_to_row`
/// counts), plus the scrollback's total row count.
public struct ScrollbackMap: Sendable, Equatable, Codable {
    public enum Kind: String, Sendable, Equatable, Codable { case input, peer }

    /// A timeline message to look for, in chronological order.
    public struct Message: Sendable, Equatable, Codable {
        public let eventID: String
        public let kind: Kind
        public let text: String
        public init(eventID: String, kind: Kind, text: String) {
            self.eventID = eventID; self.kind = kind; self.text = text
        }

        /// The longest text a message keeps when it is sent to another device to be located.
        public static let locatingLength = 96
        /// The message cut to what `locate` reads: the start of the first line that
        /// still has text once prompt and border glyphs are stripped (CONTEXT-96).
        public var forLocating: Message {
            let line = text.split(whereSeparator: \.isNewline).first { !ScrollbackMap.canonicalize(String($0)).isEmpty } ?? ""
            return Message(eventID: eventID, kind: kind, text: String(line.prefix(Self.locatingLength)))
        }
    }

    public struct Mark: Sendable, Equatable, Identifiable, Codable {
        public var id: String { eventID }
        public let row: Int
        public let kind: Kind
        public let eventID: String
        public init(row: Int, kind: Kind, eventID: String) {
            self.row = row; self.kind = kind; self.eventID = eventID
        }
    }

    public let totalRows: Int
    /// Ascending by row, which is also chronological order.
    public let marks: [Mark]

    public init(totalRows: Int, marks: [Mark]) {
        self.totalRows = totalRows
        self.marks = marks.sorted { $0.row < $1.row }
    }

    public func row(for eventID: String) -> Int? {
        marks.first { $0.eventID == eventID }?.row
    }

    /// The mark closest to `row`, for a scrubber's live label.
    public func nearestMark(toRow row: Int) -> Mark? {
        marks.min { abs($0.row - row) < abs($1.row - row) }
    }

    /// The human input and peer messages of a timeline, oldest first.
    public static func messages(in timeline: WorktreeTimeline) -> [Message] {
        timeline.events.compactMap { event in
            switch event.kind {
            case .user: Message(eventID: event.id, kind: .input, text: event.completed)
            case .agentMessage, .agentResponse: Message(eventID: event.id, kind: .peer, text: event.completed)
            case .creation, .checkpoint, .system: nil
            }
        }
    }

    /// Needles longer than this are cut so one stays well inside a terminal row.
    static let needleLength = 32
    /// Shorter needles are not distinctive, so they must fill a whole row.
    static let distinctiveLength = 12

    /// Locates `messages` in `rows`, where `rows[0]` is absolute row `firstRow`.
    ///
    /// Searching backward from the newest message picks each message's latest
    /// occurrence below the next message's row. A resize redraw repeats the
    /// transcript, so this lands every message in the newest complete copy, and the
    /// rows stay in chronological order.
    public static func locate(_ messages: [Message], rows: [String], firstRow: Int = 0, totalRows: Int? = nil) -> ScrollbackMap {
        var text: [UInt8] = []
        var rowStarts: [Int] = []
        var canonicalRows: [[UInt8]] = []
        for row in rows {
            let canonical = Array(canonicalize(row).utf8)
            rowStarts.append(text.count)
            canonicalRows.append(canonical)
            text += canonical
        }
        func lastRow(_ needle: [UInt8], before limit: Int) -> Int? {
            if needle.count < distinctiveLength { return (0..<limit).last { canonicalRows[$0] == needle } }
            return lastMatch(of: needle, in: text, before: limit < rowStarts.count ? rowStarts[limit] : text.count)
                .map { row(containing: $0, rowStarts: rowStarts) }
        }
        let needles = messages.map { needle(for: $0.text) }
        // The latest occurrence of a repeated message belongs to its latest sending. An
        // earlier sending is found below, before the rows located after it.
        var claimed: Set<[UInt8]> = []
        var latestRows = [Int?](repeating: nil, count: needles.count)
        for index in needles.indices.reversed() {
            guard let needle = needles[index], claimed.insert(needle).inserted else { continue }
            latestRows[index] = lastRow(needle, before: rows.count)
        }
        // A message whose words occur only out of order, as another agent's can, must not
        // bound the search for older ones: the longest in-order run of latest rows anchors it.
        let anchors = anchorRows(latestRows)
        var marks: [Mark] = []
        var limit = rows.count  // Rows at or after this index belong to later messages.
        for index in messages.indices.reversed() {
            guard let needle = needles[index] else { continue }
            let found: Int
            if let anchor = anchors[index] {
                found = anchor
            } else {
                let floor = anchors[..<index].last { $0 != nil } ?? nil
                guard let row = lastRow(needle, before: limit), row > floor ?? -1 else { continue }
                found = row
            }
            marks.append(Mark(row: firstRow + found, kind: messages[index].kind, eventID: messages[index].eventID))
            limit = found
        }
        return ScrollbackMap(totalRows: totalRows ?? firstRow + rows.count, marks: marks)
    }

    /// Keeps each row on the longest strictly increasing run and clears the rest.
    static func anchorRows(_ rows: [Int?]) -> [Int?] {
        var length = [Int](repeating: 0, count: rows.count), previous = [Int](repeating: -1, count: rows.count)
        var best = -1
        for index in rows.indices {
            guard let row = rows[index] else { continue }
            length[index] = 1
            for earlier in 0..<index where (rows[earlier] ?? .max) < row && length[earlier] + 1 > length[index] {
                length[index] = length[earlier] + 1
                previous[index] = earlier
            }
            if best < 0 || length[index] >= length[best] { best = index }
        }
        var anchors = [Int?](repeating: nil, count: rows.count)
        while best >= 0 { anchors[best] = rows[best]; best = previous[best] }
        return anchors
    }

    /// Codex echoes submitted prompts after a chevron. Replies can quote the same words
    /// later, so match the beginning of a prompt independently of the reply timeline.
    public static func codexInputMarks(_ messages: [Message], in snapshot: ScrollbackRows) -> [Mark] {
        let inputs = messages.filter { $0.kind == .input }
        guard !inputs.isEmpty else { return [] }
        let rows = snapshot.rows
        let prompts = rows.indices.compactMap { index -> (Int, [UInt8], [UInt8])? in
            let line = rows[index].drop(while: \.isWhitespace)
            guard let glyph = line.first, ["›", "❯", ">"].contains(glyph),
                  line.dropFirst().first?.isWhitespace == true else { return nil }
            let first = canonicalize(String(line.dropFirst()))
            guard !first.isEmpty else { return nil }
            var prefix = String(first.prefix(needleLength))
            var next = index + 1
            while prefix.count < needleLength, next < rows.count {
                let continuation = canonicalize(rows[next])
                guard !continuation.isEmpty else { break }
                prefix += continuation.prefix(needleLength - prefix.count)
                next += 1
            }
            return (snapshot.firstRow + index, Array(first.utf8), Array(prefix.utf8))
        }
        var limit = prompts.endIndex
        var marks: [Mark] = []
        for message in inputs.reversed() {
            guard let needle = needle(for: message.text),
                  let index = prompts[..<limit].lastIndex(where: { _, first, prefix in
                      needle.count < distinctiveLength ? first == needle : prefix.starts(with: needle)
                  }) else { continue }
            marks.append(Mark(row: prompts[index].0, kind: .input, eventID: message.eventID))
            limit = index
        }
        return marks.reversed()
    }

    /// On a paired viewer the provider's saved conversation lives on another device.
    /// Read only left-margin Codex submissions followed by a turn or another prompt.
    /// The editable composer ends at its footer and does not meet that condition.
    public static func renderedCodexInputs(in snapshot: ScrollbackRows) -> [(row: Int, text: String)] {
        let rows = snapshot.rows
        func startsTurn(_ row: String) -> Bool {
            ["• ", "◦ ", "─ ", "› "].contains(where: row.hasPrefix)
        }
        var inputs: [(row: Int, text: String)] = []
        for index in rows.indices where rows[index].hasPrefix("› ") {
            var text = String(rows[index].dropFirst(2))
            var next = index + 1
            while next < rows.count, !startsTurn(rows[next]), !rows[next].allSatisfy(\.isWhitespace) {
                // Codex indents its own wraps. Reflowing the host grid on a narrower
                // phone can also split a word at column zero on the next physical row.
                let row = rows[next]
                if text.count < 2000 {
                    text += row.hasPrefix("  ") ? " " + row.drop(while: \.isWhitespace) : row
                }
                next += 1
            }
            while next < rows.count, rows[next].allSatisfy(\.isWhitespace) { next += 1 }
            guard next < rows.count, startsTurn(rows[next]) else { continue }
            let parts = WorktreePromptContent.parts(in: text, runtime: "codex")
            guard parts.count == 1, let part = parts.first, part.source == .user else { continue }
            inputs.append((snapshot.firstRow + index, String(part.text.prefix(2000))))
        }
        return inputs
    }

    static func needle(for text: String) -> [UInt8]? {
        let line = text.split(whereSeparator: \.isNewline).lazy.map { canonicalize(String($0)) }.first { !$0.isEmpty }
        guard let line else { return nil }
        return Array(String(line.prefix(needleLength)).utf8)
    }

    private static let leadingGlyphs: Set<Character> = [">", "›", "❯", "»", "│", "┃", "▌", "⏺", "●", "⎿"]
    private static let trailingGlyphs: Set<Character> = ["│", "┃"]

    /// Strips prompt and border glyphs at either end, then removes all whitespace so
    /// soft wraps, word wraps, and indentation compare equal.
    static func canonicalize(_ row: String) -> String {
        var characters = Substring(row)
        while let first = characters.first, first.isWhitespace || leadingGlyphs.contains(first) { characters.removeFirst() }
        while let last = characters.last, last.isWhitespace || trailingGlyphs.contains(last) { characters.removeLast() }
        return String(characters.filter { !$0.isWhitespace })
    }

    /// The last row starting at or before `offset`. Empty rows share the next row's
    /// start, so this is the non-empty row that holds the offset.
    private static func row(containing offset: Int, rowStarts: [Int]) -> Int {
        var low = 0, high = rowStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if rowStarts[mid] <= offset { low = mid } else { high = mid - 1 }
        }
        return low
    }

    /// The start offset of the last occurrence of `needle` that starts before `end`.
    private static func lastMatch(of needle: [UInt8], in text: [UInt8], before end: Int) -> Int? {
        guard !needle.isEmpty, text.count >= needle.count else { return nil }
        var start = min(end - 1, text.count - needle.count)
        while start >= 0 {
            if text[start] == needle[0], text[start..<(start + needle.count)].elementsEqual(needle) { return start }
            start -= 1
        }
        return nil
    }
}

/// Text rows read from the tail of a terminal's scrollback, by absolute screen row.
public struct ScrollbackRows: Sendable, Equatable {
    /// One string per physical row; soft-wrapped continuations stay separate.
    public let rows: [String]
    /// The absolute row of `rows[0]`; nonzero when older rows were not read.
    public let firstRow: Int
    public let totalRows: Int
    public init(rows: [String], firstRow: Int, totalRows: Int) {
        self.rows = rows; self.firstRow = firstRow; self.totalRows = totalRows
    }
}

extension ScrollbackMap {
    /// The most rows an adapter reads, newest first, so a long session stays cheap to scan.
    public static let readLimit = 20_000

    public static func locate(_ messages: [Message], in snapshot: ScrollbackRows) -> ScrollbackMap {
        locate(messages, rows: snapshot.rows, firstRow: snapshot.firstRow, totalRows: snapshot.totalRows)
    }
}
