import GrafttyProtocol

extension AgentChatPresentation {
    /// What is known about one step of an agent's work. `web-client/src/chat/activity.ts`
    /// uses the same words, and the shared fixture pins both. In the order a summary lists them.
    enum StepStatus: Hashable, CaseIterable {
        case waiting, running
        /// Only this says that the step happened: its provider reported a result.
        case done
        case failed, declined, interrupted
        /// No result was recorded, and nothing says why.
        case unfinished

        enum Work { case edit, read, command, tool }

        /// The status that the item alone proves, without the live conversation.
        init(_ item: AgentChatItem) {
            switch item.outcome {
            case .declined: self = .declined
            case .failed: self = .failed
            case .interrupted: self = .interrupted
            case nil: self = item.isComplete ? .done : .unfinished
            }
        }

        /// Part of a sentence about `name`, or about `count` pieces of work.
        /// Edits to files that the provider did not name have no count.
        func phrase(_ work: Work, _ name: String?, count: Int? = nil) -> String {
            let object = name ?? Self.quantity(work, count)
            switch self {
            case .waiting: return "wants to \(Self.verbs(work).base) \(object)"
            case .running: return "\(Self.verbs(work).current) \(object)"
            case .done: return "\(Self.verbs(work).past) \(object)"
            case .failed: return Self.result("failed", work, name, count)
            case .declined: return Self.result("declined", work, name, count)
            case .interrupted: return Self.result("interrupted", work, name, count)
            case .unfinished: return Self.result("unfinished", work, name, count)
            }
        }

        /// One step on its own, for assistive technologies.
        func label(for item: AgentChatItem) -> String {
            let text = item.text.split(whereSeparator: \.isNewline).joined(separator: ", ")
            let part: String
            switch item.kind {
            case .reasoning, .user, .agent, .notice: return item.text
            case _ where self == .done: return item.text
            case .command: part = phrase(.command, text)
            case .fileChange: part = phrase(.edit, text == "Changed files" ? nil : text)
            case .tool where text.hasPrefix("Read "): part = phrase(.read, String(text.dropFirst(5)))
            // Such as a question, which waits for an answer and not for permission.
            case .tool where self == .unfinished: return item.text
            case .tool: part = phrase(.tool, text)
            }
            return part.prefix(1).uppercased() + part.dropFirst()
        }

        /// Marks a step in the expanded list. Nil keeps the icon for its kind.
        var symbol: String? {
            switch self {
            case .running, .done: nil
            case .waiting: "questionmark.circle"
            case .failed: "exclamationmark.triangle"
            case .declined: "hand.raised"
            case .interrupted, .unfinished: "stop.circle"
            }
        }

        private static func verbs(_ work: Work) -> (base: String, current: String, past: String) {
            switch work {
            case .edit: ("edit", "editing", "edited")
            case .read: ("read", "reading", "read")
            case .command: ("run", "running", "ran")
            case .tool: ("use", "using", "used")
            }
        }

        private static func quantity(_ work: Work, _ count: Int?) -> String {
            let noun = switch work {
            case .edit, .read: "file"
            case .command: "command"
            case .tool: "tool"
            }
            guard let count else { return noun + "s" }
            return "\(count) \(noun)\(count == 1 ? "" : "s")"
        }

        private static func result(_ outcome: String, _ work: Work, _ name: String?, _ count: Int?) -> String {
            let noun = switch work {
            case .edit: "edit"
            case .read: "read"
            case .command: "command"
            case .tool: "tool"
            }
            if let name { return "\(noun) \(outcome): \(name)" }
            guard let count else { return "\(noun)s \(outcome)" }
            return "\(count) \(noun)\(count == 1 ? "" : "s") \(outcome)"
        }
    }

    /// What an activity row says at one moment of the conversation.
    struct Progress: Equatable {
        let headline: String
        /// Every step that is not simply done, by item ID.
        let statuses: [String: StepStatus]
    }
}
