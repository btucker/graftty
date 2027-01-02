import Foundation
import GrafttyProtocol

/// Reads a session that Claude saved. Its rows hold the same messages as the
/// stream in a slightly different form, so the stream's decoder reads them too.
enum ClaudeTranscriptImport {
    /// Stands for the end of a turn that the transcript doesn't have.
    static let cutOff = "graftty_cut_off"

    static func events(at url: URL, names: [String: String] = [:]) throws -> [ConversationEvent] { try session(at: url, names: names).events }

    /// Also every permission mode that Claude saved, oldest first. `names` has the IDs of messages that Claude knows by another.
    static func session(at url: URL, names: [String: String] = [:]) throws -> (events: [ConversationEvent], modes: [String]) {
        let reader = try read(url, Reader(names: names))
        return (reader.events, reader.modes)
    }

    /// The whole output or diff of a step. Claude saves each subagent in a file of its own.
    static func detail(of recordID: String, at url: URL) throws -> String? {
        if let detail = try read(url, Reader(detailedRecordID: recordID)).detail { return detail }
        let messageID = Data(recordID.prefix { $0 != ":" }.utf8)
        let folder = url.deletingPathExtension().appendingPathComponent("subagents")
        let subagents = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return subagents.lazy.filter { file in
            file.pathExtension == "jsonl" && (try? Data(contentsOf: file, options: .mappedIfSafe))?.range(of: messageID) != nil
        }.compactMap { try? read($0, Reader(detailedRecordID: recordID, isSubagent: true)).detail }.first
    }

    private static func read(_ url: URL, _ empty: Reader) throws -> Reader {
        let lines = try Data(contentsOf: url, options: .mappedIfSafe).split(separator: UInt8(ascii: "\n"))
        var prompts = Prompts(), reader = empty
        for line in lines { if let row = row(line) { prompts.add(row) } else { prompts.skip() } }
        let takenBack = prompts.rowsTakenBack
        for (number, line) in lines.enumerated() where !takenBack.contains(number) {
            if let row = row(line) { reader.read(row) }
        }
        reader.endTurn()
        reader.endBackgroundTasks()
        return reader
    }

    static func row(_ line: Data) -> ClaudeStreamDecoder.JSON? {
        (try? JSONSerialization.jsonObject(with: Data(line))) as? ClaudeStreamDecoder.JSON
    }

    /// When the user goes back, Claude leaves the later rows in the file and goes on from an earlier one. So only
    /// the prompts on the way back from the last prompt count. Every other row belongs to the prompt that it follows.
    struct Prompts {
        /// Nil for a row before the first prompt.
        private var promptOfRow: [String: Int?] = [:]
        private var promptBefore: [Int: Int] = [:], followers: [Int: IndexSet] = [:]
        private var current: Int?, last: Int?, count = 0

        mutating func skip() { count += 1 }

        /// False when the user went back before they sent this row.
        @discardableResult
        mutating func add(_ row: ClaudeStreamDecoder.JSON) -> Bool {
            let number = count
            count += 1
            guard let id = row["uuid"] as? String, row["isSidechain"] as? Bool != true else { return true }
            var prompt: Int? = (row["parentUuid"] as? String).flatMap { promptOfRow[$0] } ?? current
            var goesOn = true
            if Self.isPrompt(row) {
                goesOn = prompt == last
                promptBefore[number] = prompt
                prompt = number
                last = number
            }
            promptOfRow.updateValue(prompt, forKey: id)
            if let prompt { followers[prompt, default: []].insert(number) }
            current = prompt
            return goesOn
        }

        /// Claude also writes to itself, for example about each picture that it reads.
        private static func isPrompt(_ row: ClaudeStreamDecoder.JSON) -> Bool {
            let content = (row["message"] as? ClaudeStreamDecoder.JSON)?["content"], blocks = content as? [ClaudeStreamDecoder.JSON] ?? []
            guard row["type"] as? String == "user", !blocks.contains(where: { $0["type"] as? String == "tool_result" }) else { return false }
            return row["isMeta"] as? Bool != true
                || ClaudeStreamDecoder.bringsNews(ClaudeStreamDecoder.origin(of: content as? String ?? "", row["origin"]))
        }

        var rowsTakenBack: IndexSet {
            var gone = followers, prompt = last
            while let kept = prompt {
                gone[kept] = nil
                prompt = promptBefore[kept]
            }
            return gone.values.reduce(into: []) { $0.formUnion($1) }
        }
    }

    /// A tool call without a result yet.
    struct OpenCall {
        let id: String
        let name: String
        let input: ClaudeStreamDecoder.JSON
        let rowID: String?
    }

    /// Takes the rows one by one, so it can also follow a transcript that grows.
    struct Reader {
        typealias JSON = ClaudeStreamDecoder.JSON

        private(set) var events: [ConversationEvent] = []
        private(set) var modes: [String] = []
        private(set) var openCalls: [OpenCall] = []
        var names: [String: String]
        /// Since when a background task can still run. Nil when nothing tells.
        var tasksCanRunSince: Date?
        private var runningTasks: Set<String> = []
        private let isSubagent: Bool
        private var decoder = ClaudeStreamDecoder()
        private var ending: JSON = ["terminal_reason": cutOff]
        private var folder: String?
        private var lastTimestamp: String?

        init(detailedRecordID: String? = nil, isSubagent: Bool = false, names: [String: String] = [:]) {
            self.isSubagent = isSubagent
            self.names = names
            decoder.detailedRecordID = detailedRecordID
        }

        var detail: String? { decoder.detail }
        var isInTurn: Bool { decoder.isInTurn }

        /// The ID that Claude gives the message in this row.
        static func messageID(of row: JSON) -> String? {
            ((row["attachment"] as? JSON)?["source_uuid"] ?? row["uuid"]) as? String
        }

        mutating func takeEvents() -> [ConversationEvent] {
            defer { events = [] }
            return events
        }

        mutating func read(_ row: JSON) {
            let isForClaudeOnly = ["isCompactSummary", "isVisibleInTranscriptOnly"].contains { row[$0] as? Bool == true }
            guard !isForClaudeOnly, isSubagent || row["isSidechain"] as? Bool != true else { return }
            if let mode = row["permissionMode"] as? String { modes.append(mode) }
            if let cwd = row["cwd"] as? String, cwd != folder {
                folder = cwd
                feed(["type": "system", "subtype": "init", "cwd": cwd])
            }
            switch row["type"] as? String {
            case "user": user(row)
            case "assistant": assistant(row)
            case "attachment": attachment(row)
            case "system" where row["subtype"] as? String == "compact_boundary":
                if isTurnOver { endTurn() }
                feed(row)
            default: return
            }
            lastTimestamp = row["timestamp"] as? String ?? lastTimestamp
        }

        mutating func endTurn() {
            openCalls = []
            var result = ending
            result["type"] = "result"
            result["timestamp"] = lastTimestamp
            feed(result)
            feed(["type": "system", "subtype": "init"])
            ending = ["terminal_reason": cutOff]
        }

        /// Claude doesn't save that it left a task behind.
        mutating func endBackgroundTasks() {
            feed(["type": "system", "subtype": "background_tasks_changed", "tasks": runningTasks.map { ["task_id": $0] }])
        }

        private func canRun(_ row: JSON) -> Bool {
            guard let tasksCanRunSince else { return false }
            return ClaudeStreamDecoder.date(row["timestamp"]).map { $0 >= tasksCanRunSince } ?? true
        }

        /// Whether the last row can be the end of a turn.
        var isTurnOver: Bool { ending["terminal_reason"] as? String != cutOff }

        mutating func feed(_ message: JSON) { events += decoder.decode(message) }

        private mutating func user(_ row: JSON) {
            let content = (row["message"] as? JSON)?["content"], blocks = content as? [JSON] ?? []
            if blocks.contains(where: { $0["type"] as? String == "tool_result" }) { return toolResult(row, blocks) }
            let text = content as? String ?? blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
            if row["interruptedByCancel"] as? Bool == true || text.hasPrefix("[Request interrupted by user") {
                ending = ["terminal_reason": "aborted_streaming"]
                return
            }
            let origin = ClaudeStreamDecoder.origin(of: text, row["origin"])
            guard row["isMeta"] as? Bool != true || ClaudeStreamDecoder.bringsNews(origin), row["rowSource"] as? String != "harness" else { return }
            if isTurnOver || ClaudeTranscriptDecoder.terminalCommand(text) == nil { endTurn() }
            take(row, id: row["uuid"], text, content: content, origin: origin)
        }

        private mutating func toolResult(_ row: JSON, _ blocks: [JSON]) {
            var row = row
            row["tool_use_result"] = row["toolUseResult"]
            if row["toolDenialKind"] is String {
                row["message"] = ["content": blocks.map { $0.merging(["wasDenied": true]) { $1 } }]
            }
            feed(row)
            let ids = blocks.compactMap { $0["tool_use_id"] as? String }
            let failed = blocks.filter { $0["is_error"] as? Bool == true }.compactMap { $0["tool_use_id"] as? String }
            // Claude saves no news of a task that it stopped itself.
            let stopped = openCalls.filter { $0.name == "TaskStop" && ids.contains($0.id) && !failed.contains($0.id) }
                .compactMap { $0.input["task_id"] as? String }
            openCalls.removeAll { ids.contains($0.id) }
            if !runningTasks.isDisjoint(with: stopped) {
                runningTasks.subtract(stopped)
                endBackgroundTasks()
            }
            let result = row["toolUseResult"] as? JSON
            let task = result?["backgroundTaskId"] ?? (result?["isAsync"] as? Bool == true ? result?["agentId"] : nil)
            guard let task = task as? String, canRun(row) else { return }
            runningTasks.insert(task)
            feed(["type": "system", "subtype": "task_started", "task_id": task, "tool_use_id": ids.first as Any, "is_backgrounded": true])
        }

        /// A message that Claude took during a turn.
        private mutating func attachment(_ row: JSON) {
            guard let attachment = row["attachment"] as? JSON, attachment["type"] as? String == "queued_command" else { return }
            let prompt = attachment["prompt"]
            let text = prompt as? String ?? (prompt as? [JSON] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
            let isTask = attachment["commandMode"] as? String == "task-notification"
            guard isTask || attachment["commandMode"] as? String == "prompt", !text.isEmpty || prompt is [JSON] else { return }
            let origin = isTask ? (attachment["origin"] as? JSON ?? [:]).merging(["kind": "task-notification"]) { $1 } : ClaudeStreamDecoder.origin(of: text, attachment["origin"])
            let isMeta = [row, attachment].contains { $0["isMeta"] as? Bool == true }
            guard !isMeta || ClaudeStreamDecoder.bringsNews(origin) else { return }
            take(row, id: Self.messageID(of: row), text, content: prompt, origin: origin)
        }

        private mutating func take(_ row: JSON, id: Any?, _ text: String, content: Any?, origin: JSON?) {
            if origin?["kind"] as? String == "task-notification" { taskEnded(row, text, run: origin?["runId"]) }
            var message: JSON = ["type": "user", "isReplay": true, "message": ["content": content ?? text]]
            message["uuid"] = (id as? String).map { names[$0] ?? $0 }
            message["timestamp"] = row["timestamp"]
            message["origin"] = origin
            feed(message)
        }

        private mutating func taskEnded(_ row: JSON, _ text: String, run: Any?) {
            func value(_ tag: String) -> String? {
                guard let open = text.range(of: "<\(tag)>"), let close = text.range(of: "</\(tag)>", range: open.upperBound..<text.endIndex) else { return nil }
                return String(text[open.upperBound..<close.lowerBound])
            }
            var message: JSON = ["type": "system", "subtype": "task_notification"]
            message["run_id"] = run
            message["task_id"] = value("task-id")
            message["tool_use_id"] = value("tool-use-id")
            message["status"] = value("status")
            message["timestamp"] = row["timestamp"]
            if let task = message["task_id"] as? String {
                let goesOn = message["status"] == nil && canRun(row)
                if goesOn { runningTasks.insert(task) } else { runningTasks.remove(task) }
            }
            feed(message)
        }

        private mutating func assistant(_ row: JSON) {
            var row = row
            row["supersedes"] = row["supersedesUuids"]
            feed(row)
            let message = row["message"] as? JSON
            let blocks = message?["content"] as? [JSON] ?? [], last = blocks.last
            let takenBack = row["supersedesUuids"] as? [String] ?? []
            openCalls.removeAll { $0.rowID.map(takenBack.contains) ?? false }
            for block in blocks where block["type"] as? String == "tool_use" {
                guard let id = block["id"] as? String else { continue }
                openCalls.append(.init(id: id, name: block["name"] as? String ?? "tool", input: block["input"] as? JSON ?? [:], rowID: row["uuid"] as? String))
            }
            if row["isApiErrorMessage"] as? Bool == true {
                ending = ["terminal_reason": "api_error", "is_error": true]
                ending["result"] = last?["text"]
            } else if last?["type"] as? String == "text", message?["stop_reason"] as? String != "tool_use" {
                ending = ["terminal_reason": "completed", "subtype": "success"]
            } else {
                ending = ["terminal_reason": cutOff]
            }
        }
    }
}
