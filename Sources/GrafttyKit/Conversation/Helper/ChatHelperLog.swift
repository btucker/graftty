import Foundation
import GrafttyProtocol

/// The newest events of one Claude, so that Graftty can read what it missed.
struct ChatHelperLog {
    struct Entry: Codable, Sendable, Equatable {
        let number: Int
        let event: ConversationEvent
    }

    private struct Line {
        let number: Int
        /// What the event is about. Nil for one that nothing later refers to.
        let key: String?
        let bytes: Data
    }

    private struct Heading: Codable { let droppedThrough: Int }

    private static let settingsKey = "settings"

    /// New for each helper. The last numbers can be missing after a power cut, and would mean two events.
    let id = UUID().uuidString
    /// What has not ended, oldest first, with the text that came so far.
    private(set) var open: [ConversationRecord] = []
    private let file: URL
    private let maximumBytes: Int
    private var lines: [Line] = []
    private var size = 0
    private var lastNumber = 0
    private var droppedThrough = 0
    private var handle: FileHandle?

    init(file: URL, maximumBytes: Int = 8 * 1024 * 1024) {
        self.file = file
        self.maximumBytes = maximumBytes
        read()
        rewrite()
    }

    mutating func append(_ event: ConversationEvent) -> Entry {
        lastNumber += 1
        let entry = Entry(number: lastNumber, event: event)
        guard let bytes = try? JSONEncoder().encode(entry) else { return entry }
        add(entry, bytes)
        if size > maximumBytes / 4 * 5 {
            dropOldest()
            rewrite()
        } else {
            try? handle?.write(contentsOf: bytes + [10])
        }
        return entry
    }

    /// A message that waits comes once, where it was last reported, and so do the settings.
    func history() -> [Entry] {
        let once = Set(open.filter(\.isWaitingMessage).map(\.id)).union([Self.settingsKey])
        let latest = latestLines()
        return lines.filter { line in line.key.map { !once.contains($0) || latest[$0] == line.number } ?? true }.compactMap(Self.entry)
    }

    /// Nil when the log no longer has all of them.
    func entries(after number: Int) -> [Entry]? {
        guard (droppedThrough...lastNumber).contains(number) else { return nil }
        return lines.filter { $0.number > number }.compactMap(Self.entry)
    }

    func latest(_ recordID: String) -> ConversationRecord? {
        guard let line = lines.last(where: { $0.key == recordID }), case .record(let record) = Self.entry(line)?.event else { return nil }
        return record
    }

    var settings: ConversationSettings? {
        guard let line = lines.last(where: { $0.key == Self.settingsKey }), case .settings(let settings) = Self.entry(line)?.event else { return nil }
        return settings
    }

    var lastEndedTurn: ConversationRecord? {
        lines.reversed().lazy.compactMap { line in
            guard case .record(let record) = Self.entry(line)?.event, case .turn(.ended) = record.body else { return nil }
            return record
        }.first
    }

    /// Ends what Claude was doing when it went away. Messages that wait stay.
    func endingOpenWork(_ reason: ConversationTurn.Reason, cause: ConversationFailureCause? = nil) -> [ConversationEvent] {
        var ended: [ConversationRecord] = [], turns: [ConversationRecord] = []
        for var record in open {
            switch record.body {
            case .message(var message) where !message.isComplete:
                message.isComplete = true
                record.body = .message(message)
            case .step(var step):
                step.state = .stopped
                record.body = .step(step)
            case .ask(var ask):
                ask.state = .interrupted
                record.body = .ask(ask)
            case .task(let task): record.body = .task(.init(name: task.name, isRunning: false))
            case .turn:
                guard let turn = record.turnID else { continue }
                turns.append(.init(id: turn + "-ended", turnID: turn, actor: .agent, failureCause: cause, body: .turn(.ended(reason))))
                continue
            case .message, .result, .notice, .unknown: continue
            }
            ended.append(record)
        }
        return (ended + turns).map { .record($0) }
    }

    private mutating func add(_ entry: Entry, _ bytes: Data) {
        var key: String?
        switch entry.event {
        case .record(let record):
            key = record.id
            note(record)
        case .textDelta(let id, let delta):
            guard let index = open.firstIndex(where: { $0.id == id }), case .message(var message) = open[index].body else { break }
            message.text += delta
            open[index].body = .message(message)
        case .removed(let id): open.removeAll { $0.id == id }
        case .settings: key = Self.settingsKey
        case .ended, .historyLoaded, .unknown: break
        }
        lines.append(.init(number: entry.number, key: key, bytes: bytes))
        size += bytes.count + 1
    }

    private mutating func note(_ record: ConversationRecord) {
        if case .turn(.ended) = record.body {
            open.removeAll { if case .turn = $0.body { $0.turnID == record.turnID } else { false } }
        } else if let index = open.firstIndex(where: { $0.id == record.id }) {
            if record.isOpen { open[index] = record } else { open.remove(at: index) }
        } else if record.isOpen {
            open.append(record)
        }
    }

    private mutating func dropOldest() {
        let kept = Set(open.map(\.id)).union([Self.settingsKey]), latest = latestLines()
        // Each names every command that Claude knows, and the latest replaces the others.
        lines.removeAll { line in
            guard line.key == Self.settingsKey, latest[Self.settingsKey] != line.number else { return false }
            size -= line.bytes.count + 1
            return true
        }
        var excess = size - maximumBytes
        lines.removeAll { line in
            guard excess > 0 else { return false }
            if let key = line.key, kept.contains(key), latest[key] == line.number { return false }
            excess -= line.bytes.count + 1
            size -= line.bytes.count + 1
            droppedThrough = line.number
            return true
        }
    }

    private func latestLines() -> [String: Int] {
        lines.reduce(into: [:]) { if let key = $1.key { $0[key] = $1.number } }
    }

    private static func entry(_ line: Line) -> Entry? { try? JSONDecoder().decode(Entry.self, from: line.bytes) }

    private mutating func read() {
        guard let data = try? PrivateFile.read(from: file) else { return }
        for bytes in data.split(separator: 10) {
            if let heading = try? JSONDecoder().decode(Heading.self, from: bytes) {
                droppedThrough = heading.droppedThrough
            } else if let entry = try? JSONDecoder().decode(Entry.self, from: bytes), entry.number > lastNumber {
                lastNumber = entry.number
                add(entry, Data(bytes))
            }
        }
        lastNumber = max(lastNumber, droppedThrough)
    }

    /// Without the file, the log works until the helper stops.
    private mutating func rewrite() {
        try? handle?.close()
        handle = nil
        guard var content = try? JSONEncoder().encode(Heading(droppedThrough: droppedThrough)) else { return }
        content.append(10)
        for line in lines { content += line.bytes + [10] }
        guard (try? PrivateFile.write(content, to: file)) != nil else { return }
        handle = try? FileHandle(forWritingTo: file)
        _ = try? handle?.seekToEnd()
    }
}

extension ConversationRecord {
    fileprivate var isWaitingMessage: Bool {
        guard case .message(let message) = body else { return false }
        return switch message.delivery {
        case .sending, .queued, .held: true
        case .sent, .seen, .failed, .uncertain, .unknown, nil: false
        }
    }

    var isOpen: Bool {
        switch body {
        case .message(let message): !message.isComplete || isWaitingMessage
        case .step(let step): step.state == .running
        case .ask(let ask): ask.state == .open
        case .task(let task): task.isRunning
        case .turn(let turn): turn == .started
        case .result, .notice, .unknown: false
        }
    }

    /// Whether the log and a transcript have it at the same place. The log keeps what is open while it drops what came
    /// after it, and a transcript can lack the end of a turn or task, which its import then makes up.
    var marksPlace: Bool {
        switch body {
        case .turn, .task: false
        case .step, .ask: !isOpen
        case .message, .result, .notice, .unknown: true
        }
    }
}
