import Foundation
import GrafttyProtocol

/// Maps Antigravity trajectory steps to Chat rows and requests. Field names
/// come from the protobuf descriptors embedded in `agy` and are pinned by
/// the recorded fixtures; unknown step types and fields are ignored.
enum AntigravityChatDecoder {
    typealias Step = [String: Any]

    /// What one `StreamAgentStateUpdates` message changed.
    struct StreamUpdate {
        var trajectoryID: String?
        var runStatus: String?
        var steps: [(index: Int, step: Step)] = []
    }

    static func streamUpdate(_ message: Data) -> StreamUpdate {
        guard let object = try? JSONSerialization.jsonObject(with: message) as? [String: Any],
              let update = object["update"] as? [String: Any] else { return StreamUpdate() }
        var result = StreamUpdate(
            trajectoryID: update["trajectoryId"] as? String, runStatus: update["status"] as? String
        )
        let stepsUpdate = (update["mainTrajectoryUpdate"] as? [String: Any])?["stepsUpdate"] as? [String: Any]
        if let indices = stepsUpdate?["indices"] as? [Int], let steps = stepsUpdate?["steps"] as? [Step] {
            result.steps = zip(indices, steps).map { ($0, $1) }
        }
        return result
    }

    /// A `GetCascadeTrajectorySteps` reply. Its steps are numbered from 0.
    static func history(_ reply: [String: Any]) -> (trajectoryID: String?, steps: [(index: Int, step: Step)]) {
        let steps = reply["steps"] as? [Step] ?? []
        let trajectoryID = steps.lazy.compactMap {
            (($0["metadata"] as? [String: Any])?["sourceTrajectoryStepInfo"] as? [String: Any])?["trajectoryId"]
                as? String
        }.first
        return (trajectoryID, steps.enumerated().map { ($0.offset, $0.element) })
    }

    static func itemID(trajectoryID: String, index: Int) -> String { "\(trajectoryID):\(index)" }

    static func row(step: Step, index: Int, trajectoryID: String) -> AgentChatItem? {
        let id = itemID(trajectoryID: trajectoryID, index: index)
        let complete = isSettled(step)
        func make(_ kind: AgentChatItem.Kind, _ text: String, detail: String? = nil, submissionID: String? = nil) -> AgentChatItem {
            AgentChatItem(id: id, turnID: nil, kind: kind, text: text, detail: detail,
                          submissionID: submissionID, isComplete: complete, outcome: outcome(step))
        }
        switch stepType(step) {
        case "USER_INPUT":
            guard let input = step["userInput"] as? [String: Any] else { return nil }
            let items = (input["items"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
            let text = input["userResponse"] as? String ?? items.joined(separator: "\n")
            guard !text.isEmpty else { return nil }
            return make(.user, text, submissionID: input["clientMessageId"] as? String)
        case "PLANNER_RESPONSE":
            guard let response = (step["plannerResponse"] as? [String: Any])?["response"] as? String,
                  !response.isEmpty else { return nil }
            return make(.agent, response)
        case "RUN_COMMAND":
            guard let command = step["runCommand"] as? [String: Any] else { return nil }
            let line = command["commandLine"] as? String ?? command["proposedCommandLine"] as? String ?? ""
            let output = ((command["combinedOutput"] as? [String: Any])?["full"] as? String)
                .map { String($0.suffix(CodexChatDecoder.outputLimit)) }
            return make(.command, line, detail: output)
        case "GENERIC":
            let args = (step["generic"] as? [String: Any])?["args"] as? [String: Any] ?? [:]
            if let line = args["CommandLine"] as? String { return make(.command, line) }
            return make(.tool, args["toolSummary"] as? String ?? "Tool")
        case "CODE_ACTION":
            let action = step["codeAction"] as? [String: Any] ?? [:]
            let target = action["targetFile"] as? String
                ?? (action["actionSpec"] as? [String: Any])?["targetFile"] as? String
            let text = target ?? action["description"] as? String ?? "Changed files"
            return make(.fileChange, text, detail: Self.codeActionDiff(action))
        case "MCP_TOOL":
            let tool = step["mcpTool"] as? [String: Any] ?? [:]
            let name = (tool["toolCall"] as? [String: Any])?["name"] as? String ?? "tool"
            let server = tool["serverName"] as? String
            return make(.tool, server.map { "\($0): \(name)" } ?? name)
        case "SEARCH_WEB":
            return make(.tool, labeled("Web search", (step["searchWeb"] as? [String: Any])?["query"]))
        case "GREP_SEARCH":
            return make(.tool, labeled("Search", (step["grepSearch"] as? [String: Any])?["query"]))
        case "FIND":
            return make(.tool, labeled("Find files", (step["find"] as? [String: Any])?["pattern"]))
        case "READ_URL_CONTENT":
            return make(.tool, labeled("Read", (step["readUrlContent"] as? [String: Any])?["url"]))
        case "VIEW_FILE":
            return make(.tool, labeled("Read", (step["viewFile"] as? [String: Any])?["absolutePathUri"]))
        case "ERROR_MESSAGE":
            let message = step["errorMessage"] as? [String: Any] ?? [:]
            guard message["shouldShowUser"] as? Bool != false else { return nil }
            let error = message["error"] as? [String: Any] ?? [:]
            return make(.notice, error["userErrorMessage"] as? String ?? error["shortError"] as? String
                ?? "The agent reported an error.")
        default:
            return nil
        }
    }

    /// Antigravity addresses questions by position and choices by opaque ID.
    /// Keep the original entries on the host so the reply can echo each one.
    struct QuestionBatch {
        let questions: [AgentChatQuestion]
        private let entries: [[String: Any]]
        private let optionIDs: [[String: String]]

        init?(_ step: Step) {
            guard let interaction = step["requestedInteraction"] as? Step,
                  let ask = interaction["askQuestion"] as? Step,
                  let entries = ask["questions"] as? [Step], !entries.isEmpty else { return nil }
            var questions: [AgentChatQuestion] = []
            var optionIDs: [[String: String]] = []
            for (index, entry) in entries.enumerated() {
                guard let text = entry["question"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      entry["isSecret"] as? Bool != true,
                      entry["isMultiSelect"] == nil || entry["isMultiSelect"] is Bool,
                      let options = (entry["options"] ?? [Step]()) as? [Step] else { return nil }
                var ids: [String: String] = [:]
                var choices: [AgentChatQuestion.Option] = []
                for option in options {
                    guard let id = option["id"] as? String, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          let label = option["text"] as? String, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          ids[label] == nil, !ids.values.contains(id) else { return nil }
                    ids[label] = id
                    choices.append(.init(label: label))
                }
                questions.append(.init(id: String(index), text: text, options: choices,
                                       multiSelect: entry["isMultiSelect"] as? Bool == true))
                optionIDs.append(ids)
            }
            self.entries = entries
            self.questions = questions
            self.optionIDs = optionIDs
        }

        func responses(_ answers: [String: [String]]) -> [Step] {
            questions.enumerated().map { index, question in
                let values = answers[question.id] ?? []
                let ids = optionIDs[index]
                var response = entries[index]
                response["selectedOptionIds"] = values.compactMap { ids[$0] }
                response["writeInResponse"] = values.first { ids[$0] == nil }
                response["skipped"] = nil
                return response
            }
        }
    }

    /// The decision a `WAITING` step asks for.
    static func request(step: Step, index: Int, trajectoryID: String) -> AgentChatPendingRequest? {
        guard isWaiting(step), let interaction = step["requestedInteraction"] as? [String: Any] else { return nil }
        let id = itemID(trajectoryID: trajectoryID, index: index)
        if let batch = QuestionBatch(step) {
            return AgentChatPendingRequest(id: id, questions: batch.questions)
        }
        if let permission = interaction["permission"] as? [String: Any] {
            let resource = permission["resource"] as? [String: Any] ?? [:]
            let target = resource["target"] as? String
            return AgentChatPendingRequest(
                id: id,
                kind: resource["action"] as? String == "command" ? .commandApproval : .fileChangeApproval,
                summary: permission["actionDescription"] as? String ?? target ?? "Approve an action",
                detail: target, canAnswerInChat: true, itemID: id
            )
        }
        if let command = interaction["runCommand"] as? [String: Any] {
            return AgentChatPendingRequest(
                id: id, kind: .commandApproval, summary: command["commandLine"] as? String ?? "Run a command",
                detail: nil, canAnswerInChat: false, itemID: id
            )
        }
        if let file = interaction["filePermission"] as? [String: Any] {
            return AgentChatPendingRequest(
                id: id, kind: .fileChangeApproval, summary: file["path"] as? String ?? "Change a file",
                detail: nil, canAnswerInChat: false, itemID: id
            )
        }
        return AgentChatPendingRequest(
            id: id, kind: .other, summary: "The agent is waiting for an answer.", detail: nil, canAnswerInChat: false
        )
    }

    static func isRunning(_ runStatus: String?) -> Bool {
        runStatus == "CASCADE_RUN_STATUS_RUNNING" || runStatus == "CASCADE_RUN_STATUS_BUSY"
    }

    static func turnState(runStatus: String?, steps: [Int: Step]) -> AgentChatTurnState {
        guard isRunning(runStatus) else { return .idle }
        let waiting = steps.values.contains { isWaiting($0) && $0["requestedInteraction"] != nil }
        return waiting ? .waitingOnRequest : .active
    }

    /// The `interaction` of a `HandleCascadeUserInteraction` request.
    static func interaction(stepIndex: Int, trajectoryID: String, decision: AgentChatDecision,
                            step: Step) -> [String: Any]? {
        var interaction: Step = ["trajectoryId": trajectoryID, "stepIndex": stepIndex]
        switch decision {
        case .accept, .acceptForSession, .decline, .cancel:
            interaction["permission"] = [
                "allow": decision == .accept || decision == .acceptForSession,
                "scope": decision == .acceptForSession ? "PERMISSION_SCOPE_CONVERSATION" : "PERMISSION_SCOPE_ONCE",
            ] as Step
        case .answers(let answers):
            guard let batch = QuestionBatch(step), AgentChatQuestion.accepts(answers, for: batch.questions) else { return nil }
            interaction["askQuestion"] = ["responses": batch.responses(answers)]
        }
        return interaction
    }

    static func isWaiting(_ step: Step) -> Bool {
        step["status"] as? String == "CORTEX_STEP_STATUS_WAITING"
    }

    static func waitingAttentionReason(step: Step) -> AgentHookAttentionReason? {
        guard isWaiting(step),
              let interaction = step["requestedInteraction"] as? [String: Any],
              !interaction.isEmpty else { return nil }
        if interaction["askQuestion"] != nil { return .question }
        if interaction["planReview"] != nil || interaction["reviewPlan"] != nil { return .planReview }
        return .permission
    }

    /// What a waiting step asks permission for (AGENT-3.65). A free-form
    /// description is not one: it need not complete "Antigravity wants to".
    static func permissionAction(step: Step) -> String? {
        guard let interaction = step["requestedInteraction"] as? Step else { return nil }
        if let command = (interaction["runCommand"] as? Step)?["commandLine"] as? String {
            return PermissionAction.line("run \(command)")
        }
        if let path = (interaction["filePermission"] as? Step)?["path"] as? String {
            return PermissionAction.line("access \(PermissionAction.fileName(path))")
        }
        if let resource = (interaction["permission"] as? Step)?["resource"] as? Step,
           resource["action"] as? String == "command", let command = resource["target"] as? String {
            return PermissionAction.line("run \(command)")
        }
        return nil
    }

    private static func stepType(_ step: Step) -> String? {
        (step["type"] as? String).map { $0.replacingOccurrences(of: "CORTEX_STEP_TYPE_", with: "") }
    }

    /// A step still in progress keeps its row open.
    private static func isSettled(_ step: Step) -> Bool {
        switch step["status"] as? String {
        case "CORTEX_STEP_STATUS_PENDING", "CORTEX_STEP_STATUS_RUNNING", "CORTEX_STEP_STATUS_WAITING",
             "CORTEX_STEP_STATUS_GENERATING", "CORTEX_STEP_STATUS_QUEUED":
            false
        default:
            true
        }
    }

    private static func outcome(_ step: Step) -> AgentChatItem.Outcome? {
        // The answer stays on the step whatever status it ends with. JSON from
        // protobuf leaves out a false `allow` or `confirm`.
        let isAllowed = (step["completedInteractions"] as? [Step] ?? []).compactMap { interaction -> Bool? in
            guard let response = interaction["response"] as? Step else { return nil }
            for (kinds, key) in [(["permission", "filePermission"], "allow"),
                                 (["runCommand", "mcp", "readUrlContent", "approvalInteraction"], "confirm")] {
                if let answer = kinds.lazy.compactMap({ response[$0] as? Step }).first { return answer[key] as? Bool == true }
            }
            return nil
        }.last
        // These steps can also record a refusal themselves, with no answer.
        let isRejected = ["runCommand", "mcpTool", "readUrlContent"].contains {
            (step[$0] as? Step)?["userRejected"] as? Bool == true
        }
        if isAllowed == false || isRejected, !isWaiting(step) { return .declined }
        switch step["status"] as? String {
        case "CORTEX_STEP_STATUS_ERROR", "CORTEX_STEP_STATUS_INVALID":
            return .failed
        case "CORTEX_STEP_STATUS_CANCELED", "CORTEX_STEP_STATUS_INTERRUPTED", "CORTEX_STEP_STATUS_HALTED",
             "CORTEX_STEP_STATUS_CLEARED":
            return .interrupted
        default:
            guard isSettled(step), let code = (step["runCommand"] as? Step)?["exitCode"] as? Int else { return nil }
            return code == 0 ? nil : .failed
        }
    }

    private static func codeActionDiff(_ action: [String: Any]) -> String? {
        for key in ["diff", "markdownDiff"] {
            if let raw = action[key] as? String {
                let cleaned = key == "markdownDiff" ? stripCodeFence(raw) : raw
                guard !cleaned.isEmpty else { continue }
                return cleaned.count <= CodexChatDecoder.outputLimit
                    ? cleaned : String(cleaned.prefix(CodexChatDecoder.outputLimit - 1)) + "…"
            }
        }
        let chunks = action["replacementChunks"] as? [[String: Any]]
            ?? (action["actionSpec"] as? [String: Any])?["replacementChunks"] as? [[String: Any]]
        if let chunks, !chunks.isEmpty {
            let hunks = chunks.compactMap { chunk -> String? in
                let old = chunk["targetContent"] as? String ?? ""
                let new = chunk["replacementContent"] as? String ?? ""
                return AgentChatDiff.synthesize(old: old, new: new, limit: CodexChatDecoder.outputLimit)
            }
            if !hunks.isEmpty {
                let combined = hunks.joined(separator: "\n@@\n")
                return combined.count <= CodexChatDecoder.outputLimit
                    ? combined : String(combined.prefix(CodexChatDecoder.outputLimit - 1)) + "…"
            }
        }
        return nil
    }

    private static func stripCodeFence(_ text: String) -> String {
        var lines = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.first?.hasPrefix("```") == true { lines.removeFirst() }
        if lines.last?.trimmingCharacters(in: .whitespaces) == "```" { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    private static func labeled(_ label: String, _ value: Any?) -> String {
        guard let value = value as? String, !value.isEmpty else { return label }
        return "\(label): \(value)"
    }
}
