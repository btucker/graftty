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
        /// How an incoming message reached the terminal's agent; nil for anything else.
        public let delivery: WorktreeTimeline.Event.Delivery?
        public init(eventID: String, kind: Kind, text: String, delivery: WorktreeTimeline.Event.Delivery? = nil) {
            self.eventID = eventID; self.kind = kind; self.text = text; self.delivery = delivery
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
            case .agentMessage, .agentResponse:
                Message(eventID: event.id, kind: .peer, text: event.completed,
                        delivery: event.delivery.flatMap { timeline.reachedTerminal($0) ? $0 : nil })
            case .creation, .checkpoint, .system: nil
            }
        }
    }

    /// Needles longer than this are cut so one stays well inside a terminal row.
    static let needleLength = 32
    /// Shorter needles are not distinctive, so they must fill a whole row.
    static let distinctiveLength = 12

    /// Live and saved timelines can search the same capture. Build each index on its first use.
    package struct Scan {
        private let snapshot: ScrollbackRows
        private lazy var index = RowIndex(snapshot.rows)
        private lazy var prompts = ScrollbackMap.codexPrompts(in: snapshot)

        package init(_ snapshot: ScrollbackRows) { self.snapshot = snapshot }

        package mutating func locate(_ messages: [Message]) -> ScrollbackMap {
            guard !messages.isEmpty else { return ScrollbackMap(totalRows: snapshot.totalRows, marks: []) }
            return ScrollbackMap.locate(messages, index: index, firstRow: snapshot.firstRow, totalRows: snapshot.totalRows)
        }

        package mutating func codexInputMarks(_ messages: [Message]) -> [Mark] {
            guard messages.contains(where: { $0.kind == .input }) else { return [] }
            return ScrollbackMap.codexInputMarks(messages, prompts: prompts)
        }
    }

    private struct RowIndex {
        var text: [UInt8] = []
        /// Includes the end offset so even an empty final row has a range.
        var starts: [Int] = [0]
        /// Rows at the left margin that start as an incoming message's label does. Tool output is
        /// indented and an agent's words follow a bullet, so rows that they quote are left out.
        private var labelRows: [Int] = []
        private static let label = Array("Messagefrom@".utf8)

        init(_ rows: [String]) {
            text.reserveCapacity(rows.reduce(0) { $0 + $1.utf8.count })
            starts.reserveCapacity(rows.count + 1)
            for (index, row) in rows.enumerated() {
                appendCanonical(row, to: &text)
                if text[starts[index]...].starts(with: Self.label), let first = row.first,
                   !first.isWhitespace, first != "⏺", first != "⎿" {
                    labelRows.append(index)
                }
                starts.append(text.count)
            }
        }

        func lastRow(_ needle: [UInt8], before limit: Int) -> Int? {
            if needle.count < distinctiveLength {
                return (0..<limit).last { row in
                    starts[row + 1] - starts[row] == needle.count &&
                    text[starts[row]..<starts[row + 1]].elementsEqual(needle)
                }
            }
            return lastMatch(of: needle, in: text, before: starts[limit])
                .map { row(containing: $0, rowStarts: starts) }
        }

        /// The rows where Claude Code shows an incoming message only as a one-line preview.
        func collapsedPeers() -> [CollapsedPeer] {
            labelRows.compactMap { row in
                // A narrow terminal wraps the preview, so read on past the row's end.
                let end = min(text.count, starts[row] + CollapsedPeer.previewLength)
                return CollapsedPeer(row: row, preview: String(decoding: text[starts[row]..<end], as: UTF8.self))
            }
        }
    }

    /// `Message from @label: <graftty-peer-message agent="/repo/a#cla… (ctrl+o to expand)`, or
    /// `Message from @name (ctrl+o to expand)` for a subagent. The label is shortened and the
    /// message's words are missing, so the sender's address is what identifies the row.
    private struct CollapsedPeer {
        static let previewLength = 512
        let row: Int
        /// The start of the address, or nil when the row has no envelope.
        private let address: Substring?
        private let isWholeAddress: Bool

        /// `preview` is canonical text, without whitespace.
        init?(row: Int, preview: String) {
            self.row = row
            // Prose can start with the same words, and an expanded message with the same envelope.
            // Only a collapsed row runs from the label to this hint without a break.
            guard let hint = preview.range(of: "toexpand)"),
                  let hintStart = preview[..<hint.lowerBound].lastIndex(of: "(") else { return nil }
            let shown = preview[..<hintStart]
            guard let opening = shown.range(of: #":<graftty-peer-messageagent=""#) else {
                // A plugin's subagent has a colon in its name.
                let name = shown.drop { $0 != "@" }.dropFirst()
                guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || "-_.:…".contains($0) }) else { return nil }
                address = nil; isWholeAddress = false
                return
            }
            let envelope = shown[opening.upperBound...]
            guard !envelope.contains(">"), let end = envelope.firstIndex(where: { $0 == "\"" || $0 == "…" }),
                  end > envelope.startIndex else { return nil }
            address = envelope[..<end]
            isWholeAddress = envelope[end] == "\""
        }

        func isFrom(_ sender: String) -> Bool {
            // Subagents have a bare identifier rather than an address, and no envelope.
            guard let address else { return !sender.contains("/") }
            let sender = canonicalize(WorktreePromptContent.escapeAttribute(sender))
            return isWholeAddress ? sender == address : sender.hasPrefix(address)
        }
    }

    /// Locates `messages` in `rows`, where `rows[0]` is absolute row `firstRow`.
    ///
    /// Searching backward from the newest message picks each message's latest
    /// occurrence below the next message's row. A resize redraw repeats the
    /// transcript, so this lands every message in the newest complete copy, and the
    /// rows stay in chronological order.
    public static func locate(_ messages: [Message], rows: [String], firstRow: Int = 0, totalRows: Int? = nil) -> ScrollbackMap {
        locate(messages, in: ScrollbackRows(rows: rows, firstRow: firstRow, totalRows: totalRows ?? firstRow + rows.count))
    }

    private static func locate(_ messages: [Message], index rowIndex: RowIndex, firstRow: Int, totalRows: Int) -> ScrollbackMap {
        let needles = messages.map { needle(for: $0.text) }
        // The latest occurrence of a repeated message belongs to its latest sending. An
        // earlier sending is found below, before the rows located after it.
        var present: [[UInt8]: Bool] = [:]
        var latestRows = [Int?](repeating: nil, count: needles.count)
        for index in needles.indices.reversed() {
            guard let needle = needles[index], present[needle] == nil else { continue }
            latestRows[index] = rowIndex.lastRow(needle, before: rowIndex.starts.count - 1)
            present[needle] = latestRows[index] != nil
        }
        // A message whose words occur only out of order, as another agent's can, must not
        // bound the search for older ones: the longest in-order run of latest rows anchors it.
        let anchors = anchorRows(latestRows)
        var located = [Int?](repeating: nil, count: messages.count)
        var limit = rowIndex.starts.count - 1  // Rows at or after this index belong to later messages.
        for index in messages.indices.reversed() {
            guard let needle = needles[index], present[needle] == true else { continue }
            let found: Int
            if let anchor = anchors[index] {
                found = anchor
            } else {
                let floor = anchors[..<index].last { $0 != nil } ?? nil
                guard let row = rowIndex.lastRow(needle, before: limit), row > floor ?? -1 else { continue }
                found = row
            }
            located[index] = found
            limit = found
        }
        locateCollapsedPeers(messages, in: rowIndex, located: &located)
        let marks = zip(messages, located).compactMap { message, row in
            row.map { Mark(row: firstRow + $0, kind: message.kind, eventID: message.eventID) }
        }
        return ScrollbackMap(totalRows: totalRows, marks: marks)
    }

    /// Gives each incoming message without a row the latest collapsed row from its sender that
    /// lies between the rows of the messages around it. Messages delivered together share one row.
    private static func locateCollapsedPeers(_ messages: [Message], in rowIndex: RowIndex, located: inout [Int?]) {
        guard messages.indices.contains(where: { located[$0] == nil && messages[$0].delivery != nil }) else { return }
        var peers = rowIndex.collapsedPeers()
        guard !peers.isEmpty else { return }
        var floors: [Int] = [], floor = -1
        for row in located {
            floors.append(floor)
            floor = row ?? floor
        }
        var latest: (inputID: UUID, row: Int)?
        for index in messages.indices.reversed() {
            if located[index] == nil, let delivery = messages[index].delivery {
                if let latest, latest.inputID == delivery.inputID {
                    located[index] = latest.row
                } else if let match = peers.last(where: { $0.row > floors[index] && $0.isFrom(delivery.sender) }) {
                    located[index] = match.row
                    latest = (delivery.inputID, match.row)
                }
            }
            if let limit = located[index] {
                while let last = peers.last, last.row >= limit { peers.removeLast() }
            }
        }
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
        var scan = Scan(snapshot)
        return scan.codexInputMarks(messages)
    }

    private typealias Prompt = (row: Int, first: [UInt8], prefix: [UInt8])

    private static func codexPrompts(in snapshot: ScrollbackRows) -> [Prompt] {
        let rows = snapshot.rows
        return rows.indices.compactMap { index -> Prompt? in
            guard let byte = rows[index].utf8.first(where: { !isASCIIWhitespace($0) }),
                  byte == 0x3E || byte >= 0x80 else { return nil }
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
    }

    private static func codexInputMarks(_ messages: [Message], prompts: [Prompt]) -> [Mark] {
        var limit = prompts.endIndex
        var marks: [Mark] = []
        for message in messages.reversed() where message.kind == .input {
            guard let needle = needle(for: message.text),
                  let index = prompts[..<limit].lastIndex(where: { _, first, prefix in
                      needle.count < distinctiveLength ? first == needle : prefix.starts(with: needle)
                  }) else { continue }
            marks.append(Mark(row: prompts[index].row, kind: .input, eventID: message.eventID))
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
        var bytes: [UInt8] = []
        appendCanonical(row, to: &bytes)
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (0x09...0x0D).contains(byte)
    }

    private static func appendCanonical(_ row: String, to bytes: inout [UInt8]) {
        var characters = Substring(row)
        while let first = characters.first, first.isWhitespace || leadingGlyphs.contains(first) { characters.removeFirst() }
        while let last = characters.last, last.isWhitespace || trailingGlyphs.contains(last) { characters.removeLast() }
        // Most rows, including rows with a Unicode prompt or border, now have an ASCII body.
        let copied = characters.withUTF8 { body in
            guard body.allSatisfy({ $0 < 0x80 }) else { return false }
            for byte in body where !isASCIIWhitespace(byte) { bytes.append(byte) }
            return true
        }
        if !copied {
            for character in characters where !character.isWhitespace { bytes.append(contentsOf: character.utf8) }
        }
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

    /// A chunk of plain-text UTF-8 rows captured from a paged terminal surface.
    public struct PlainChunk: Sendable, Equatable {
        public let bytes: Data
        public let rows: Int
        public init(bytes: Data, rows: Int) {
            self.bytes = bytes
            self.rows = rows
        }
    }

    /// Clamps a requested incremental start row to `[max(0, totalRows - max(0, limit)), totalRows]`.
    public static func clampedFirstRow(fromRow: Int, limit: Int, totalRows: Int) -> Int {
        let clampedTotal = max(0, totalRows)
        let windowFirst = max(0, clampedTotal - max(0, limit))
        return min(clampedTotal, max(windowFirst, fromRow))
    }

    /// Maximum physical rows to read per native lock hold (~32K cells).
    public static func plainRowChunkSize(columns: Int) -> Int {
        max(1, 32768 / max(1, columns))
    }

    /// Decodes newest-first plain-text chunks into an ascending `ScrollbackRows` snapshot.
    public static func decodePlainChunks(
        _ chunks: [PlainChunk],
        missing: Int,
        firstRow: Int,
        totalRows: Int,
        isCancelled: () -> Bool = { false }
    ) -> ScrollbackRows? {
        guard missing >= 0, firstRow <= totalRows else { return nil }
        var rows = Array(repeating: "", count: missing)
        rows.reserveCapacity(totalRows - firstRow)
        for chunk in chunks.reversed() {
            guard !isCancelled() else { return nil }
            rows.append(contentsOf: splitPlainRows(chunk.bytes, count: chunk.rows))
        }
        return ScrollbackRows(rows: rows, firstRow: firstRow, totalRows: totalRows)
    }

    /// Splits newline-delimited plain-text UTF-8 rows, restoring any trailing
    /// blank rows omitted at the end of a history chunk.
    public static func splitPlainRows(_ bytes: Data, count: Int) -> [String] {
        guard count > 0 else { return [] }
        var rows: [String] = []
        rows.reserveCapacity(count)
        bytes.withUnsafeBytes { raw in
            let buffer = raw.bindMemory(to: UInt8.self)
            var start = 0
            for index in buffer.indices where buffer[index] == 0x0A {
                rows.append(String(decoding: buffer[start..<index], as: UTF8.self))
                start = index + 1
                if rows.count == count { return }
            }
            if rows.count < count {
                rows.append(String(decoding: buffer[start..<buffer.count], as: UTF8.self))
            }
        }
        if rows.count < count {
            rows.append(contentsOf: repeatElement("", count: count - rows.count))
        }
        return rows
    }
}

extension ScrollbackMap {
    /// The most rows an adapter reads, newest first, so a long session stays cheap to scan.
    public static let readLimit = 20_000

    public static func locate(_ messages: [Message], in snapshot: ScrollbackRows) -> ScrollbackMap {
        var scan = Scan(snapshot)
        return scan.locate(messages)
    }
}
