import Foundation
import GrafttyProtocol

enum ConversationStepText {
    static func summary(_ group: ConversationStepGroup) -> String {
        var parts = [group.steps.count == 1 ? "1 step" : "\(group.steps.count) steps"]
        if group.changedFiles > 0 {
            parts.append("changed \(group.changedFiles) \(group.changedFiles == 1 ? "file" : "files")")
        } else if group.provenUnchanged {
            parts.append("nothing changed")
        }
        if group.failed > 0 { parts.append("\(group.failed) failed") }
        return parts.joined(separator: " · ")
    }

    static func name(_ step: ConversationStep) -> String {
        if let summary = step.summary, !summary.isEmpty { return summary }
        if let command = step.command { return firstLine(self.command(command)) }
        guard let path = step.paths.first else { return step.tool }
        return "\(step.tool): \(path)" + (step.paths.count > 1 ? " and \(step.paths.count - 1) more" : "")
    }

    static func approval(_ step: ConversationStep) -> String? { step.approvedBy.map { "Approved by \($0), not by you" } }

    private static func firstLine(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
    }

    /// Without the shell that only runs it. A command that is not exactly that stays as it is.
    static func command(_ command: String) -> String {
        guard let match = command.wholeMatch(of: #/(?:/\S*/)?(?:ba|z|da)?sh\s+-(?:c|lc|cl)\s+(['"])(.*)\1\s*/#.dotMatchesNewlines()) else { return command }
        let inner = String(match.2)
        return match.1 == "'" ? insideSingleQuotes(inner) ?? command : insideDoubleQuotes(inner) ?? command
    }

    private static func insideSingleQuotes(_ text: String) -> String? {
        let mark = "\u{0}"
        let text = text.replacingOccurrences(of: #"'\''"#, with: mark).replacingOccurrences(of: #"'"'"'"#, with: mark)
        return text.contains("'") ? nil : text.replacingOccurrences(of: mark, with: "'")
    }

    private static func insideDoubleQuotes(_ text: String) -> String? {
        var result = "", isEscaped = false
        for character in text {
            if isEscaped {
                if !"\"\\$`".contains(character) { result.append("\\") }
                result.append(character)
                isEscaped = false
            } else if character == "\\" {
                isEscaped = true
            } else if character == "\"" {
                return nil
            } else {
                result.append(character)
            }
        }
        return isEscaped ? nil : result
    }

    /// The lines of a failed command's output that say why.
    static func reasons(in output: String) -> [String] {
        let lines = output.split(whereSeparator: \.isNewline).lazy.filter { line in
            line.utf8.count < 400 && line.last.map { !"{}()".contains($0) } == true
                && line.contains(#/^(fatal|error|zsh|sh|bash|[\w.\-]+): |No such file|Permission denied|command not found/#)
        }
        return lines.prefix(5).map(String.init)
    }
}
