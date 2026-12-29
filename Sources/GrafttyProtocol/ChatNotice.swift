import Foundation

/// Where an automated message in an agent's input came from. Its first line is
/// the text of the `WorktreePromptContent.Part` that carries it.
public struct ChatNotice: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case graftty, forge, task
    }

    public let kind: Kind
    public let source: String
    /// The rest of the message, shown on request.
    public let detail: String?
    /// The provider's word for how a background task ended.
    public let status: String?

    public init(kind: Kind, source: String, detail: String? = nil, status: String? = nil) {
        self.kind = kind
        self.source = source
        self.detail = detail
        self.status = status
    }

    /// Nil for any other envelope.
    static func part(name: String, header: String, body: String) -> WorktreePromptContent.Part? {
        switch name {
        case "graftty-system-message":
            return part(.graftty, source: "Graftty", text: body)
        case "graftty-forge-message":
            return part(.forge, source: forgeName(WorktreePromptContent.attribute("provider", in: header)), text: body)
        case "task-notification":
            // A result can quote any tag, so look for the other fields before it.
            let result = body.range(of: "<result>")
            let fields = String(body[..<(result?.lowerBound ?? body.endIndex)])
            guard var summary = HarnessEnvelope.value("summary", in: fields), !summary.isEmpty else {
                return part(.task, source: taskSource, text: "Update\n" + body)
            }
            let prefix = "Background command "
            if summary.hasPrefix(prefix) { summary.removeFirst(prefix.count) }
            let report = result.map { start in
                let end = body.range(of: "</result>", options: .backwards, range: start.upperBound..<body.endIndex)
                return body[start.upperBound..<(end?.lowerBound ?? body.endIndex)].trimmingCharacters(in: .whitespacesAndNewlines)
            }
            // A subagent's report can arrive as its own message. The result then only points the model to it.
            let isPointer = report?.hasPrefix("This agent's report was delivered to you as a message") == true
            let text = [summary, HarnessEnvelope.value("event", in: fields), isPointer ? nil : report].compactMap { $0 }
            return part(.task, source: taskSource, text: WorktreePromptContent.unescape(text.joined(separator: "\n")),
                        status: HarnessEnvelope.value("status", in: fields))
        default:
            return nil
        }
    }

    private static let taskSource = "Background task"

    private static func part(_ kind: Kind, source: String, text: String, status: String? = nil) -> WorktreePromptContent.Part {
        let lines = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n", maxSplits: 1)
        let detail = lines.dropFirst().first.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        return .init(source: .generated, text: lines.first.map(String.init) ?? "",
                     notice: .init(kind: kind, source: source, detail: detail?.isEmpty == false ? detail : nil, status: status))
    }

    private static func forgeName(_ provider: String?) -> String {
        switch provider {
        case "github": "GitHub"
        case "gitlab": "GitLab"
        case let name?: name.prefix(1).uppercased() + name.dropFirst()
        case nil: "Repository"
        }
    }
}

public extension AgentChatItem {
    /// A message from an agent or a task that joined the running turn. It does
    /// not start an exchange, or end a hidden one.
    var isAutomatedSteer: Bool {
        guard kind == .user, isSteer == true else { return false }
        // A Why request has no parts. It starts a hidden exchange, even when it joins a turn.
        let parts = WorktreePromptContent.chatParts(in: text)
        return !parts.isEmpty && !parts.contains { $0.source == .user }
    }
}
