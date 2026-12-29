import Foundation
import GrafttyProtocol

/// Turns Claude Code transcript rows (`~/.claude/projects/<slug>/<id>.jsonl`)
/// into Chat events. Claude writes one row per content block. The decoder
/// keeps the current turn and the unanswered tool calls, so feed it every
/// line in order.
struct ClaudeTranscriptDecoder {
    struct ToolUse: Equatable {
        let id: String
        let name: String
        let summary: String
        /// The Chat row that shows this call.
        let itemID: String
        /// Pairs the call with its permission request, which carries no tool ID.
        let callKey: String?
    }

    /// Tool calls with no result yet, oldest first. A new prompt clears them.
    private(set) var openToolUses: [ToolUse] = []
    private var turnID: String?
    /// The row each tool call produced, so its result can complete it.
    private var toolRows: [String: AgentChatItem] = [:]

    /// AGENT-6.237: a slash or shell-mode command typed in the terminal, as
    /// its notice text; "" for its output rows; nil for anything else.
    static func terminalCommand(_ text: String) -> String? {
        func tag(_ name: String) -> String? {
            guard let open = text.range(of: "<\(name)>"),
                  let close = text.range(of: "</\(name)>", range: open.upperBound..<text.endIndex) else { return nil }
            return String(text[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if text.hasPrefix("<command-name>"), let name = tag("command-name") {
            let args = tag("command-args") ?? ""
            return args.isEmpty ? name : name + " " + args
        }
        if text.hasPrefix("<bash-input>"), let command = tag("bash-input") { return "! " + command }
        let outputs = ["<local-command-stdout>", "<local-command-stderr>", "<bash-stdout>", "<bash-stderr>"]
        return outputs.contains(where: text.hasPrefix) ? "" : nil
    }

    static let crossSessionHeader = "Another Claude session sent a message:\n"
    static let crossSessionFooter = "\n\nThis came from another Claude session"

    /// AGENT-6.221: a message from Claude's cross-session channel without the
    /// framing Claude adds for the model. Graftty's own envelopes already say
    /// who sent it. Any other message becomes a note from its sender.
    static func crossSessionMessage(_ text: String, origin: Any?) -> String {
        let origin = origin as? [String: Any]
        var sender = origin?["name"] as? String
        // Claude puts a subagent's report inside instructions for the model, and records it here without them.
        if let report = origin?["handbackReportText"] as? String {
            return WorktreePromptContent.peerMessage(from: sender ?? "Subagent", text: report)
        }
        var body = text.hasPrefix(crossSessionHeader) ? String(text.dropFirst(crossSessionHeader.count)) : text
        if let name = ["cross-session-message", "agent-message"].first(where: { body.hasPrefix("<\($0) ") || body.hasPrefix("<\($0)>") }),
           let open = body.firstIndex(of: ">"),
           let close = body.range(of: "</\(name)>", options: .backwards), open < close.lowerBound {
            let header = String(body[...open])
            sender = sender ?? WorktreePromptContent.attribute("from-name", in: header)
                ?? WorktreePromptContent.attribute("from", in: header)
            body = String(body[body.index(after: open)..<close.lowerBound])
        } else if let footer = body.range(of: crossSessionFooter) {
            body = String(body[..<footer.lowerBound])
        }
        body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        // Text beside an envelope would read as the user's, so only a message made of envelopes stands as it is.
        if body.hasPrefix("<graftty-"), !WorktreePromptContent.chatParts(in: body).contains(where: { $0.source == .user }) { return body }
        return WorktreePromptContent.peerMessage(from: sender ?? "Another session", text: body)
    }

    /// Claude can add text after a notification's envelope, such as a cloud
    /// review's findings. It becomes the result, because the user did not write it.
    static func taskNotification(_ text: String) -> String {
        let closing = "</task-notification>"
        guard let close = text.range(of: closing) else { return text }
        let rest = text[close.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rest.isEmpty else { return text }
        return text[..<close.lowerBound] + "<result>\(AttentionAnswerDelivery.escapeXML(rest))</result>\n" + closing
    }

    mutating func decode(line: Data) -> [AgentChatEvent] {
        guard let row = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              row["isSidechain"] as? Bool != true,
              // Claude's compaction summary is written as a user row for the
              // model; it is not a prompt.
              row["isCompactSummary"] as? Bool != true, row["isVisibleInTranscriptOnly"] as? Bool != true,
              let uuid = row["uuid"] as? String else { return [] }
        let message = row["message"] as? [String: Any]
        switch row["type"] as? String {
        case "user":
            return decodeUser(row, uuid: uuid, content: message?["content"])
        case "attachment":
            return decodeMidTurnPrompt(row["attachment"] as? [String: Any] ?? [:], uuid: uuid)
        case "assistant":
            return decodeAssistant(uuid: uuid, content: message?["content"] as? [[String: Any]] ?? [])
        case "system" where row["subtype"] as? String == "compact_boundary":
            return [.item(item(uuid, .notice, "Conversation compacted"))]
        default:
            return []
        }
    }

    private mutating func decodeUser(_ line: [String: Any], uuid: String, content: Any?) -> [AgentChatEvent] {
        if let text = content as? String {
            if line["isMeta"] as? Bool == true {
                guard text.hasPrefix(Self.crossSessionHeader) else { return [] }
                turnID = uuid
                openToolUses = []
                return [.item(item(uuid, .user, Self.crossSessionMessage(text, origin: line["origin"])))]
            }
            if let command = Self.terminalCommand(text) {
                return command.isEmpty ? [] : [.item(item(uuid, .notice, command))]
            }
            // A real prompt starts a turn.
            turnID = uuid
            openToolUses = []
            let isTask = (line["origin"] as? [String: Any])?["kind"] as? String == "task-notification"
            return [.item(item(uuid, .user, isTask ? Self.taskNotification(text) : ClaudePaste.unwrapped(text)))]
        }
        let blocks = content as? [[String: Any]] ?? []
        var events: [AgentChatEvent] = []
        for block in blocks where block["type"] as? String == "tool_result" {
            guard let id = block["tool_use_id"] as? String, var row = toolRows.removeValue(forKey: id) else { continue }
            openToolUses.removeAll { $0.id == id }
            let text = Self.resultText(block["content"])
            let result = text.map { String($0.suffix(CodexChatDecoder.outputLimit)) }
            let isError = block["is_error"] as? Bool == true
            // Keep synthesized file-change diffs unless the edit failed or produced no diff.
            if row.kind != .fileChange || row.detail == nil || isError {
                row.detail = result
            }
            row.isComplete = true
            if (line["toolUseResult"] as? [String: Any])?["interrupted"] as? Bool == true {
                // Claude can report a stopped shell command as an error too.
                row.outcome = .interrupted
            } else if isError {
                row.outcome = Self.outcome(denial: line["toolDenialKind"] as? String,
                                           beforeRun: line["toolDenialBeforeRun"] as? Bool == true, result: text)
            }
            events.append(.item(row))
        }
        let texts = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }
        if events.isEmpty, !texts.isEmpty, line["isMeta"] as? Bool != true {
            let text = texts.joined(separator: "\n")
            // Claude writes some rows itself, such as an interruption.
            if line["rowSource"] as? String == "harness" { return [.item(item(uuid, .notice, text))] }
            turnID = uuid
            openToolUses = []
            return [.item(item(uuid, .user, ClaudePaste.unwrapped(text)))]
        }
        return events
    }

    /// Claude records a message it takes during a turn as an attachment, not as
    /// a user row. It joins the running turn. Peer messages and task
    /// notifications arrive the same way with another origin.
    private func decodeMidTurnPrompt(_ attachment: [String: Any], uuid: String) -> [AgentChatEvent] {
        guard attachment["type"] as? String == "queued_command" else { return [] }
        let origin = (attachment["origin"] as? [String: Any])?["kind"] as? String
        switch (attachment["commandMode"] as? String, origin) {
        case ("prompt", "human"), ("prompt", "peer"), ("task-notification", _): break
        default: return []
        }
        let blocks = attachment["prompt"] as? [[String: Any]] ?? []
        let text = attachment["prompt"] as? String
            ?? blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined(separator: "\n")
        guard !text.isEmpty, Self.terminalCommand(text) == nil else { return [] }
        let body = if origin == "peer" {
            Self.crossSessionMessage(text, origin: attachment["origin"])
        } else if attachment["commandMode"] as? String == "task-notification" {
            Self.taskNotification(text)
        } else {
            ClaudePaste.unwrapped(text)
        }
        var prompt = item(uuid, .user, body)
        prompt.isSteer = true
        return [.item(prompt)]
    }

    private mutating func decodeAssistant(uuid: String, content: [[String: Any]]) -> [AgentChatEvent] {
        var events: [AgentChatEvent] = []
        for (index, block) in content.enumerated() {
            let id = "\(uuid):\(index)"
            switch block["type"] as? String {
            case "text":
                guard let text = block["text"] as? String, !text.isEmpty else { continue }
                events.append(.item(item(id, .agent, text)))
            case "tool_use":
                guard let toolID = block["id"] as? String else { continue }
                let name = block["name"] as? String ?? "tool"
                let input = block["input"] as? [String: Any] ?? [:]
                let (kind, text) = Self.describe(name: name, input: input)
                let diff = kind == .fileChange ? Self.fileChangeDiff(name: name, input: input) : nil
                let row = item(id, kind, text, detail: diff, isComplete: false)
                toolRows[toolID] = row
                openToolUses.append(ToolUse(
                    id: toolID, name: name, summary: text, itemID: id,
                    callKey: AgentStopHookFilter.toolCallKey(stdinJSON: ["tool_name": name, "tool_input": input])))
                events.append(.item(row))
            default:
                continue
            }
        }
        return events
    }

    private func item(
        _ id: String, _ kind: AgentChatItem.Kind, _ text: String, detail: String? = nil, isComplete: Bool = true
    ) -> AgentChatItem {
        AgentChatItem(id: id, turnID: turnID, kind: kind, text: text, detail: detail, isComplete: isComplete)
    }

    /// The row kind and one-line text for a tool call.
    static func describe(name: String, input: [String: Any]) -> (AgentChatItem.Kind, String) {
        switch name {
        case "Bash":
            return (.command, input["command"] as? String ?? "")
        case "Edit", "Write", "NotebookEdit", "MultiEdit":
            return (.fileChange, input["file_path"] as? String ?? input["notebook_path"] as? String ?? name)
        case "AskUserQuestion":
            return (.tool, "Asked a question")
        default:
            let detail = ["file_path", "path", "pattern", "url", "query", "description", "command"]
                .lazy.compactMap { input[$0] as? String }.first { !$0.isEmpty }
            guard let detail else { return (.tool, name) }
            if name == "Read" { return (.tool, "Read: " + detail) }
            let short = detail.count > 120 ? detail.prefix(119) + "…" : Substring(detail)
            return (.tool, "\(name): \(short)")
        }
    }

    /// Extracts a unified diff from Claude's `Edit`, `MultiEdit`, or `Write` inputs.
    static func fileChangeDiff(name: String, input: [String: Any]) -> String? {
        switch name {
        case "Edit":
            guard let old = input["old_string"] as? String,
                  let new = input["new_string"] as? String else { return nil }
            return AgentChatDiff.synthesize(old: old, new: new, limit: CodexChatDecoder.outputLimit)
        case "MultiEdit":
            guard let edits = input["edits"] as? [[String: Any]], !edits.isEmpty else { return nil }
            let hunks = edits.compactMap { edit -> String? in
                guard let old = edit["old_string"] as? String,
                      let new = edit["new_string"] as? String else { return nil }
                return AgentChatDiff.synthesize(old: old, new: new, limit: CodexChatDecoder.outputLimit)
            }
            guard !hunks.isEmpty else { return nil }
            let combined = hunks.joined(separator: "\n@@\n")
            return combined.count <= CodexChatDecoder.outputLimit
                ? combined : String(combined.prefix(CodexChatDecoder.outputLimit - 1)) + "…"
        case "Write":
            guard let content = input["content"] as? String, !content.isEmpty else { return nil }
            return AgentChatDiff.synthesize(old: "", new: content, limit: CodexChatDecoder.outputLimit)
        default:
            return nil
        }
    }

    /// Claude 2.1.337 and later say why a call was denied. `beforeRun` is missing
    /// when Claude cannot rule out that the user stopped the call partway.
    private static func outcome(denial: String?, beforeRun: Bool, result: String?) -> AgentChatItem.Outcome {
        switch denial {
        case "user-rejected": return beforeRun ? .declined : .interrupted
        case "cancelled", "interrupted": return .interrupted
        case .some: return .declined
        case nil:
            let result = result ?? ""
            if result.hasPrefix("The user doesn't want to proceed with this tool use") { return .interrupted }
            let denied = result == ClaudeChatPermissionRegistry.declineMessage
                || result.hasPrefix("Permission for this ") || result.hasPrefix("Permission to use ")
            return denied ? .declined : .failed
        }
    }

    private static func resultText(_ content: Any?) -> String? {
        if let text = content as? String { return text }
        let texts = (content as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
        return texts.isEmpty ? nil : texts.joined(separator: "\n")
    }
}
