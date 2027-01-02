import Foundation

/// @spec AGENT-3.6: When a provider hook explicitly reports a surfaced permission request, user question, or plan-review prompt, the application shall create the corresponding needs-input attention for that agent.
public enum AgentHookAttentionReason: String, Codable, Sendable, Equatable {
    case permission
    case question
    case planReview = "plan_review"
}

public enum AgentHookAttentionClassifier {
    public static func isAntigravityQuestion(_ payload: [String: Any]) -> Bool {
        (payload["toolCall"] as? [String: Any])?["name"] as? String == "ask_question"
    }

    public static func reason(
        runtime: TeamHookRuntime,
        event: TeamHookEvent,
        stdinJSON: [String: Any]
    ) -> AgentHookAttentionReason? {
        if runtime == .antigravity, event == .preToolUse, isAntigravityQuestion(stdinJSON) {
            return .question
        }
        if event == .permissionRequest || event == .preToolUse,
           let toolName = stdinJSON["tool_name"] as? String {
            switch normalizedToolName(toolName) {
            case "askuserquestion", "requestuserinput", "functionsrequestuserinput":
                return .question
            case "exitplanmode":
                return .planReview
            default:
                break
            }
        }

        // Codex emits PermissionRequest before Guardian or another approval
        // policy has decided whether the user is actually needed. Treating it
        // as authoritative recreates the false-positive alert this classifier
        // is meant to prevent. Claude's event represents a surfaced prompt.
        if event == .permissionRequest, runtime == .claude {
            return .permission
        }
        return nil
    }

    public static func finishesQuestion(runtime: TeamHookRuntime, event: TeamHookEvent, stdinJSON: [String: Any]) -> Bool {
        (event == .postToolUse || event == .postToolUseFailure)
            && reason(runtime: runtime, event: .preToolUse, stdinJSON: stdinJSON) != nil
    }

    private static func normalizedToolName(_ value: String) -> String {
        value.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
            .lowercased()
    }
}

public enum AgentHookAttentionAction: Sendable, Equatable {
    case record(AgentHookAttentionReason)
    case recordStoppedTurn
    case clear
    case none
}

/// Which of an agent's own open prompts a hook proves are over.
public enum AgentPromptEnd: Sendable, Equatable {
    /// Nil matches only a prompt whose tool call is unknown.
    case toolCall(String?)
    /// Also ends what a Claude in Chat waits for, which no hook can tell.
    case processEnded
    case all
}

/// Converts provider hook semantics into one small, testable attention state
/// transition. Completed turns are tracked separately from blocking prompts.
public enum AgentHookAttentionTransition {
    public static func endedPrompts(event: TeamHookEvent?, toolCall: String?) -> AgentPromptEnd {
        switch event {
        case .sessionStart, .userPromptSubmit, .stop: .all
        case .preToolUse, .postToolUse, .postToolUseFailure, .permissionRequest, nil: .toolCall(toolCall)
        }
    }

    /// Antigravity also reports a Stop while the conversation's own steps can still wait.
    static func stopEndsOwnPrompts(runtime: TeamHookRuntime, subagentsRunning: Bool) -> Bool {
        !(runtime == .antigravity && subagentsRunning)
    }

    public static func action(
        event: TeamHookEvent,
        reason: AgentHookAttentionReason?
    ) -> AgentHookAttentionAction {
        if let reason {
            return .record(reason)
        }
        switch event {
        case .sessionStart, .userPromptSubmit, .postToolUse, .postToolUseFailure:
            return .clear
        case .stop:
            return .recordStoppedTurn
        case .preToolUse, .permissionRequest:
            return .none
        }
    }
}

/// Stable ownership key for attention created by one provider session. The
/// native session ID is preferred because wrapper agent IDs can change across
/// launches; the wrapper ID is still safer than cross-agent target matching.
public enum AgentHookAttentionIdentity {
    public static func key(
        runtime: TeamHookRuntime,
        sessionID: String?,
        callerAgentID: String?
    ) -> String? {
        if let sessionID = normalized(sessionID) {
            return "\(runtime.rawValue):session:\(sessionID)"
        }
        if let callerAgentID = normalized(callerAgentID) {
            return "\(runtime.rawValue):agent:\(callerAgentID)"
        }
        return nil
    }

    /// A subagent shares its parent's session ID and can run tools in parallel,
    /// so each of its prompts needs an owner that neither the parent's progress
    /// nor another of its own tool calls clears (AGENT-3.61).
    static func subagentKey(parent: String, subagentID: String, toolCall: String?) -> String {
        subagentPrefix(parent: parent, subagentID: subagentID) + (toolCall ?? "")
    }

    /// Starts the key of every prompt of one subagent, or of every subagent in the session.
    static func subagentPrefix(parent: String, subagentID: String? = nil) -> String {
        parent + subagentMarker + (subagentID.map { $0 + ":" } ?? "")
    }

    static func sessionKey(of key: String) -> String {
        key.range(of: subagentMarker).map { String(key[..<$0.lowerBound]) } ?? key
    }

    static func isSubagentKey(_ key: String) -> Bool { key.contains(subagentMarker) }

    static func isCodexKey(_ key: String) -> Bool { key.hasPrefix(TeamHookRuntime.codex.rawValue + ":") }

    /// The Codex conversation that shows a prompt, or nil when its key names only an agent.
    static func codexThreadID(of key: String) -> String? {
        if let marker = key.range(of: subagentMarker) {
            return String(key[marker.upperBound...].prefix { $0 != ":" })
        }
        let prefix = "\(TeamHookRuntime.codex.rawValue):session:"
        return key.hasPrefix(prefix) ? String(key.dropFirst(prefix.count)) : nil
    }

    /// Whether a prompt belongs to the session itself or to one of its subagents.
    static func isOwned(_ key: String, bySession sessionKey: String) -> Bool {
        key == sessionKey || key.hasPrefix(subagentPrefix(parent: sessionKey))
    }

    private static let subagentMarker = ":subagent:"

    private static func normalized(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
