import Foundation
import GrafttyProtocol

/// Local-only offer. The caller cannot choose a destination, source files,
/// grant or repository. The host verifies the process against its live pane.
public enum ComputeOffer: Codable, Equatable, Sendable {
    case run(directory: String, arguments: [String], system: String?, architecture: String?, agentID: String?)
    case status(UUID)
}

public struct ComputeHints {
    private var notified: Set<String> = []
    public init() {}

    public mutating func update(_ request: TeamHookRequest, available: Bool, output: String) -> String {
        // Nothing delivers the reply to a subagent's hook, which shares the parent's session (AGENT-3.61).
        guard request.subagentID == nil, request.runtime == .claude || request.runtime == .codex,
              request.event == .userPromptSubmit || (request.runtime == .claude && request.event == .postToolUse),
              let session = request.sessionID ?? request.paneSessionName ?? request.callerAgentID else { return output }
        let key = request.callerWorktree + "\0" + session
        guard available != notified.contains(key) || (available && request.event == .userPromptSubmit),
              var root = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any] else { return output }
        var hook = root["hookSpecificOutput"] as? [String: Any] ?? [:]
        let hint = available
            ? "This Mac is under sustained load. Follow GRAFTTY.md. Offer upcoming heavy independent work that only needs a copy of the working files with graftty remote run -- <program> [args]. Use --system macos or --system linux before -- when required. Keep edits, local services, credentials and uncertain work here. Graftty handles destination and consent. If declined before launch, use your ordinary local tool. Never retry an unknown outcome."
            : "Compute Expansion is no longer available. Keep new work local. Already accepted work can finish."
        hook["hookEventName"] = request.event == .postToolUse ? "PostToolUse" : "UserPromptSubmit"
        hook["additionalContext"] = [hook["additionalContext"] as? String, hint].compactMap { $0 }.joined(separator: "\n\n")
        root["hookSpecificOutput"] = hook
        guard let bytes = try? JSONSerialization.data(withJSONObject: root) else { return output }
        if notified.count >= 1024 { notified.removeAll() }
        if available { notified.insert(key) } else { notified.remove(key) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
