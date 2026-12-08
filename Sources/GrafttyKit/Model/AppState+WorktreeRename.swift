import Foundation
import GrafttyProtocol

public extension AppState {
    mutating func renameWorktree(target: String, name: String, expectedID: UUID? = nil) throws {
        let name = try DisplayNameValidationError.normalized(name)
        guard !NSString(string: name).isAbsolutePath, name != "." else {
            throw WorktreeRenameError.reservedName
        }
        let path: String
        switch WorktreeNameLookup.resolve(name: target, in: repos) {
        case .found(let match): path = match
        case .notFound: throw WorktreeRenameError.notFound(target)
        case .ambiguous(let paths): throw WorktreeRenameError.ambiguous(target, paths)
        }
        guard let worktree = worktree(forPath: path),
              expectedID == nil || worktree.id == expectedID else {
            throw WorktreeRenameError.notFound(path)
        }
        guard !worktree.state.isInFlight else { throw WorktreeRenameError.operationInProgress }

        guard worktree.customName != name else { return }
        let existingAddress = WorktreeNameLookup.resolve(name: name, in: repos, includeCustomNames: false)
        guard existingAddress == .notFound || existingAddress == .found(path) else {
            throw WorktreeRenameError.addressInUse(name)
        }
        mutateWorktrees(atPath: path) { $0.customName = name }
    }
}

enum WorktreeRenameError: LocalizedError {
    case notFound(String)
    case ambiguous(String, [String])
    case operationInProgress
    case reservedName
    case addressInUse(String)

    var errorDescription: String? {
        switch self {
        case .notFound(let target): "Unknown worktree '\(target)'. Use a tracked name or absolute path."
        case .ambiguous(let target, let paths):
            "Ambiguous worktree '\(target)'. Use an absolute path:\n" + paths.joined(separator: "\n")
        case .reservedName: "Choose a name that Graftty does not interpret as a path."
        case .addressInUse(let name): "'\(name)' already addresses another worktree."
        case .operationInProgress: "Wait for the current worktree operation to finish before renaming."
        }
    }
}
