import Foundation
import Observation
import GrafttyKit
import GrafttyProtocol
import GrafttyCommandUI

/// State holder for `AddWorktreeSheet`. Owns the user's inputs across
/// both branch modes (`newBranchName` for "New branch", `existingSelection`
/// for "Existing branch") and the mirroring flags that drive auto-fill
/// between worktree name and branch name. Keeping each mode's input in
/// its own field is what makes `GIT-5.19` (mode-switch preservation)
/// true by construction — toggling `branchMode` doesn't touch either.
@Observable
public final class AddWorktreeFormController {
    public enum BranchMode: Hashable { case newBranch, existing }

    public var worktreeName: String
    public var branchMode: BranchMode = .newBranch
    public var newBranchName: String
    public var existingSelection: BranchPickerEntry?
    public var agent = WorktreeAgentConfiguration() {
        didSet {
            if oldValue.provider != agent.provider || oldValue.launchAgent != agent.launchAgent {
                copyRunnerConfiguration = false
            }
        }
    }
    var copyRunnerConfiguration = false {
        didSet {
            if !copyRunnerConfiguration { overwriteExistingSkills = false }
        }
    }
    var overwriteExistingSkills = false

    func providerToCopy(defaultProvider: TeamHookRuntime?, supportsPlugins: Bool) -> TeamHookRuntime? {
        guard copyRunnerConfiguration, agent.launchAgent,
              let provider = agent.provider.flatMap(TeamHookRuntime.init(rawValue:)) ?? defaultProvider,
              supportsPlugins || provider == .claude else { return nil }
        return provider
    }

    /// Tracks whether the branch field is still mirroring the worktree
    /// name. Once the user types something different in the branch field
    /// (in `.newBranch` mode), we stop auto-syncing.
    public var branchMirrorsWorktree: Bool = true

    /// True while the worktree name should track the picker selection.
    /// Cleared once the user edits the worktree name independently —
    /// see `GIT-5.15`'s test for the resulting auto-fill behavior.
    public var worktreeMirrorsBranch: Bool = true

    public init(initialWorktreeName: String) {
        self.worktreeName = initialWorktreeName
        self.newBranchName = initialWorktreeName
    }

    /// Keeps the branch picked on another host, if this host has it too.
    public func carry(existingBranch: String?, entries: [BranchPickerEntry]) {
        guard let entry = entries.first(where: { $0.name == existingBranch }) else { return }
        worktreeMirrorsBranch = false
        branchMode = .existing
        existingSelection = entry
    }

    public func pickExistingBranch(_ entry: BranchPickerEntry) {
        if existingSelection != entry { existingSelection = entry }
        if worktreeMirrorsBranch && worktreeName != entry.name {
            worktreeName = entry.name
        }
    }

    public var canSubmit: Bool {
        return selectedSelection != nil
    }

    public var selectedSelection: BranchSelection? {
        switch branchMode {
        case .newBranch:
            let trimmed = WorktreeNameSanitizer.trimForSubmit(newBranchName)
            return WorktreeNameSuggestion.canSubmit(worktreeName: worktreeName, branchName: trimmed, existing: false)
                ? .createNew(name: trimmed) : nil
        case .existing:
            guard let entry = existingSelection else { return nil }
            return .useExisting(name: entry.name, source: entry.source)
        }
    }

    @MainActor
    func submission(
        repositoryName: String,
        branchEntries: [BranchPickerEntry] = [],
        reservedWorktreeNames: [String] = [],
        generate: @escaping WorktreeNameSuggestion.Generator = WorktreeNameSuggestion.onDevice
    ) async throws -> (worktree: String, branch: BranchSelection, agent: WorktreeAgentConfiguration)? {
        guard let selection = selectedSelection else { return nil }
        var configuration = agent
        let existing: Bool
        switch selection {
        case .createNew: existing = false
        case .useExisting: existing = true
        }
        var reservedNames = Set(branchEntries.map(\.name)).union(reservedWorktreeNames)
        for entry in branchEntries {
            if let path = entry.mountedWorktreePath {
                reservedNames.insert(URL(fileURLWithPath: path).lastPathComponent)
            }
        }
        let names = try await WorktreeNameSuggestion.resolve(
            worktreeName: worktreeName, branchName: selection.branchName, existing: existing,
            repositoryName: repositoryName, taskDescription: configuration.taskDescription,
            reservedNames: reservedNames, generate: generate
        )
        configuration.automaticWorktreeName = names.automatic
        let branch: BranchSelection
        switch selection {
        case .createNew: branch = .createNew(name: names.branch)
        case .useExisting: branch = selection
        }
        return (names.worktree, branch, configuration)
    }
}
