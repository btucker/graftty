import Foundation

/// @spec GIT-5.52
/// Shared summary and auto-expand policy for the Mac and mobile Add Worktree sheets.
public enum WorktreeOptionsSummary {
    public enum BranchMode: Equatable, Sendable {
        case newBranch
        case existing
    }

    public static func text(
        project: String? = nil,
        host: String? = nil,
        worktreeName: String,
        branchMode: BranchMode,
        branchName: String
    ) -> String {
        var parts: [String] = []
        if let project = trimmed(project) {
            parts.append(project)
        }
        if let host = trimmed(host) {
            parts.append(host)
        }

        let name = trimmed(worktreeName)
        parts.append(name ?? "Auto name")

        let branch = trimmed(branchName)
        switch branchMode {
        case .newBranch:
            if let branch, branch != name {
                parts.append(branch)
            } else {
                parts.append("New branch")
            }
        case .existing:
            parts.append(branch ?? "Existing branch")
        }

        return parts.joined(separator: " · ")
    }

    public static func shouldAutoExpand(
        launchAgent: Bool = true,
        needsProjectOrHostSelection: Bool = false,
        hasHostError: Bool = false,
        hasBranchWarning: Bool = false,
        hasConfigurationIssue: Bool = false,
        hasInitialWorktreeName: Bool = false
    ) -> Bool {
        !launchAgent
            || needsProjectOrHostSelection
            || hasHostError
            || hasBranchWarning
            || hasConfigurationIssue
            || hasInitialWorktreeName
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
