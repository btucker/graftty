import Foundation

/// Shared with launch so the transcript recognizes only an exact lifecycle footer.
public enum ManagedAgentPrompt: CaseIterable {
    case primary, ongoing, bounded

    public func footer(id: String, assignmentID: String) -> String {
        let identity = "Managed agent \(id), assignment \(assignmentID)."
        if self == .primary {
            return """
            \(identity) You are the primary agent for this worktree. Keep this session open for ongoing work, including when another agent created this worktree. Completing a task or opening a PR does not finish this session. Do not finish this agent automatically; finish only if the user explicitly asks to end it. Report progress through Graftty Attention and send a result to your creating agent when needed.
            """
        }
        if self == .ongoing {
            return """
            \(identity) You are an ongoing agent in this worktree. Keep this session open for ongoing work. Completing a task, ending a turn, or posting an Attention recap does not finish this session. Close it only when the user explicitly asks. Report progress through Graftty Attention and send a result to your creating agent when needed.
            """
        }
        return """
        \(identity) You are an additional agent in this worktree. When this assignment is complete, first report Context with `graftty context update --stdin`, then report the result using:
        graftty agent finish \(id) --assignment \(assignmentID) --result-stdin
        Supply the result on stdin. This explicitly finishes the assignment and asks your parent to clean up this terminal. Do not run it merely because a turn ends or you need input. A failed Context update must not block completion. Harness-native subagents remain available for work inside this session.
        """
    }

    // Existing transcripts retain the pre-#1065 assignment instructions.
    private static func historicalBoundedFooter(id: String, assignmentID: String) -> String {
        """
        Managed agent \(id), assignment \(assignmentID). You are an additional agent in this worktree. When this assignment is complete, report the result using:
        graftty agent finish \(id) --assignment \(assignmentID) --result-stdin
        Supply the result on stdin. This explicitly finishes the assignment and asks your parent to clean up this terminal. Do not run it merely because a turn ends or you need input. Continue to use the graftty Attention skill for ordinary turn recaps. Harness-native subagents remain available for work inside this session.
        """
    }

    public static func userText(_ text: String) -> String {
        guard let marker = text.range(of: "\n\nManaged agent ", options: .backwards) else { return text }
        let identity = text[marker.upperBound...]
        guard let separator = identity.range(of: ", assignment "),
              let end = identity[separator.upperBound...].firstIndex(of: ".") else { return text }
        let assignment = String(identity[separator.upperBound..<end])
        guard UUID(uuidString: assignment) != nil else { return text }
        let id = String(identity[..<separator.lowerBound])
        let suffix = text[text.index(marker.lowerBound, offsetBy: 2)...]
        for role in allCases {
            var footer = role.footer(id: id, assignmentID: assignment)
            if role == .bounded, !suffix.hasPrefix(footer) {
                footer = historicalBoundedFooter(id: id, assignmentID: assignment)
            }
            guard suffix.hasPrefix(footer) else { continue }
            let remainder = suffix.dropFirst(footer.count)
            // Codex flattens trailing image parts to one marker per line.
            if remainder.isEmpty || (remainder.hasPrefix("\n") &&
                remainder.dropFirst().components(separatedBy: "\n").allSatisfy { $0 == "[image]" }) {
                return String(text[..<marker.lowerBound]) + remainder
            }
        }
        return text
    }
}
