import Foundation
import GrafttyProtocol

public extension AppState {
    mutating func renameWorktree(target: String, name: String) throws {
        let name = try DisplayNameValidationError.normalized(name)
        guard !name.hasPrefix("/"), name != "." else { throw WorktreeRenameError.reservedName }
        let path: String
        switch WorktreeNameLookup.resolve(name: target, in: repos) {
        case .found(let match): path = match
        case .notFound: throw WorktreeRenameError.notFound(target)
        case .ambiguous(let paths): throw WorktreeRenameError.ambiguous(target, paths)
        }
        guard let worktree = worktree(forPath: path) else { throw WorktreeRenameError.notFound(path) }
        guard !worktree.state.isInFlight else { throw WorktreeRenameError.operationInProgress }

        if worktree.customName != name {
            mutateWorktrees(atPath: path) { $0.customName = name }
        }
    }
}

enum WorktreeRenameError: LocalizedError {
    case notFound(String)
    case ambiguous(String, [String])
    case operationInProgress
    case reservedName

    var errorDescription: String? {
        switch self {
        case .notFound(let target): "Unknown worktree '\(target)'. Use a tracked name or absolute path."
        case .ambiguous(let target, let paths):
            "Ambiguous worktree '\(target)'. Use an absolute path:\n" + paths.joined(separator: "\n")
        case .reservedName: "Choose a worktree name other than . or one beginning with /."
        case .operationInProgress: "Wait for the current worktree operation to finish before renaming."
        }
    }
}
