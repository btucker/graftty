import Foundation
import GrafttyProtocol

/// Reads a session that Claude saved. Its rows hold the same messages as the
/// stream in a slightly different form, so the stream's decoder reads them too.
enum ClaudeTranscriptImport {
    /// Stands for the end of a turn that the transcript doesn't have.
    static let cutOff = "graftty_cut_off"

    static func events(at url: URL) throws -> [ConversationEvent] {
        var reader = Reader()
        for line in try Data(contentsOf: url, options: .mappedIfSafe).split(separator: UInt8(ascii: "\n")) {
            if let row = (try? JSONSerialization.jsonObject(with: Data(line))) as? ClaudeStreamDecoder.JSON { reader.read(row) }
        }
        reader.endTurn()
        return reader.events
    }

    private struct Reader {
        typealias JSON = ClaudeStreamDecoder.JSON

        private(set) var events: [ConversationEvent] = []
        private var decoder = ClaudeStreamDecoder()
        private var ending: JSON = ["terminal_reason": cutOff]
        private var folder: String?
        private var lastTimestamp: String?

        mutating func read(_ row: JSON) {
            let isForClaudeOnly = ["isSidechain", "isCompactSummary", "isVisibleInTranscriptOnly"].contains { row[$0] as? Bool == true }
            guard !isForClaudeOnly else { return }
            if let cwd = row["cwd"] as? String, cwd != folder {
                folder = cwd
                feed(["type": "system", "subtype": "init", "cwd": cwd])
            }
            switch row["type"] as? String {
            case "user": user(row)
            case "assistant": assistant(row)
            case "attachment": attachment(row)
            case "system" where row["subtype"] as? String == "compact_boundary": feed(row)
            default: return
            }
            lastTimestamp = row["timestamp"] as? String ?? lastTimestamp
        }

        mutating func endTurn() {
            var result = ending
            result["type"] = "result"
            result["timestamp"] = lastTimestamp
            feed(result)
            ending = ["terminal_reason": cutOff]
        }

        private mutating func feed(_ message: JSON) { events += decoder.decode(message) }

        private mutating func user(_ row: JSON) {
            let content = (row["message"] as? JSON)?["content"], blocks = content as? [JSON] ?? []
            if blocks.contains(where: { $0["type"] as? String == "tool_result" }) { return toolResult(row, blocks) }
            let text = content as? String ?? blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
            if row["interruptedByCancel"] as? Bool == true || text.hasPrefix("[Request interrupted by user") {
                ending = ["terminal_reason": "aborted_streaming"]
                return
            }
            let isPeer = text.hasPrefix(ClaudeTranscriptDecoder.crossSessionHeader)
            guard row["isMeta"] as? Bool != true || isPeer, row["rowSource"] as? String != "harness" else { return }
            if ClaudeTranscriptDecoder.terminalCommand(text) == nil { endTurn() }
            take(row, id: row["uuid"], text, origin: isPeer ? peer(row["origin"]) : row["origin"] as? JSON)
        }

        private func peer(_ origin: Any?) -> JSON {
            (origin as? JSON ?? [:]).merging(["kind": "peer"]) { _, kind in kind }
        }

        private mutating func toolResult(_ row: JSON, _ blocks: [JSON]) {
            var row = row
            row["tool_use_result"] = row["toolUseResult"]
            if row["toolDenialKind"] is String {
                row["message"] = ["content": blocks.map { $0.merging(["wasDenied": true]) { $1 } }]
            }
            feed(row)
        }

        /// A message that Claude took during a turn.
        private mutating func attachment(_ row: JSON) {
            guard let attachment = row["attachment"] as? JSON, attachment["type"] as? String == "queued_command" else { return }
            let prompt = attachment["prompt"]
            let text = prompt as? String ?? (prompt as? [JSON] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
            let isTask = attachment["commandMode"] as? String == "task-notification"
            guard isTask || attachment["commandMode"] as? String == "prompt", !text.isEmpty else { return }
            take(row, id: attachment["source_uuid"] ?? row["uuid"], text,
                 origin: isTask ? ["kind": "task-notification"] : attachment["origin"] as? JSON)
        }

        private mutating func take(_ row: JSON, id: Any?, _ text: String, origin: JSON?) {
            if origin?["kind"] as? String == "task-notification" { return taskEnded(row, text) }
            var message: JSON = ["type": "user", "isReplay": true, "message": ["content": text]]
            message["uuid"] = id
            message["timestamp"] = row["timestamp"]
            message["origin"] = origin
            feed(message)
        }

        private mutating func taskEnded(_ row: JSON, _ text: String) {
            func value(_ tag: String) -> String? {
                guard let open = text.range(of: "<\(tag)>"), let close = text.range(of: "</\(tag)>", range: open.upperBound..<text.endIndex) else { return nil }
                return String(text[open.upperBound..<close.lowerBound])
            }
            var message: JSON = ["type": "system", "subtype": "task_notification"]
            message["task_id"] = value("task-id")
            message["tool_use_id"] = value("tool-use-id")
            message["status"] = value("status")
            message["timestamp"] = row["timestamp"]
            feed(message)
        }

        private mutating func assistant(_ row: JSON) {
            feed(row)
            let message = row["message"] as? JSON
            let last = (message?["content"] as? [JSON])?.last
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
