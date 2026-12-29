import Foundation
import GrafttyKit

enum WorktreeResolver {
    /// Resolve the current working directory to a worktree path tracked by
    /// Graftty. Throws `.notInsideWorktree` if either (a) PWD isn't inside
    /// any git repo or worktree, or (b) the resolved worktree isn't tracked
    /// by the running Graftty app.
    ///
    /// "Tracked" is determined by reading the persisted `state.json` — if
    /// the resolved path matches any `WorktreeEntry.path` in any repo, it's
    /// tracked. Otherwise it isn't. This implements ATTN-3.2: the old
    /// behavior only checked "inside a git worktree" but the spec error
    /// message says "tracked", which is a stronger guarantee.
    static func resolve(at path: String = FileManager.default.currentDirectoryPath) throws -> String {
        let result = try GitRepoDetector.detect(path: path)
        let candidate: String
        switch result {
        case .repoRoot(let path): candidate = path
        case .worktree(let worktreePath, _): candidate = worktreePath
        case .notARepo: throw CLIError.notInsideWorktree
        }

        guard Self.isTracked(path: candidate) else {
            throw CLIError.notInsideWorktree
        }
        return candidate
    }

    /// Check whether `path` matches a worktree entry persisted in
    /// `state.json`. Separated out for testability.
    static func isTracked(
        path: String,
        stateDirectory: URL = AppState.defaultDirectory
    ) -> Bool {
        guard let state = try? AppState.loadForLookup(from: stateDirectory) else {
            return false
        }
        return state.worktree(forPath: path) != nil
    }

    /// Resolve a worktree's branch/member name, creation-time directory
    /// name, or canonical absolute path to its persisted path. Reports
    /// unknown and ambiguous short addresses distinctly. Reads the same
    /// `state.json` `isTracked` does and delegates matching to
    /// `WorktreeNameLookup`.
    static func resolveWorktreeName(
        _ name: String,
        stateDirectory: URL = AppState.defaultDirectory
    ) -> WorktreeNameLookup.Resolution {
        WorktreeNameLookup.resolvePathResult(name: name, stateDirectory: stateDirectory)
    }
}

enum CLIError: Error, CustomStringConvertible {
    case notInsideWorktree
    case appNotRunning
    case staleControlSocket(path: String)
    case socketPermissionDenied(path: String, errno: Int32)
    case socketTimeout
    case socketClosedWithoutResponse
    case socketBusy
    case socketError(String)
    case socketPathTooLong(bytes: Int, maxBytes: Int)
    case responseTooLarge(maxBytes: Int)

    var description: String {
        switch self {
        case .notInsideWorktree: return "Not inside a tracked worktree"
        case .appNotRunning: return "Graftty is not running"
        case .staleControlSocket(let path):
            return "Graftty is running but not listening on \(path). Quit and relaunch Graftty to reset the control socket."
        case .socketPermissionDenied(let path, let errno):
            return "Access denied to Graftty control socket at \(path) (errno \(errno)); sandbox policy or filesystem permissions may block this connection. If sandboxed, request narrowly scoped permission for this command outside the sandbox. Otherwise, check the socket and parent directory ownership and permissions."
        case .socketTimeout:
            return "Connection timed out after \(SocketClient.socketTimeoutSeconds) seconds"
        case .socketClosedWithoutResponse:
            return "Graftty closed the control connection without a response. "
                + "It may still finish the request, so check before repeating anything that makes a change."
        case .socketBusy:
            return ResponseMessage.serverBusyMessage
        case .socketError(let msg): return "Socket error: \(msg)"
        case .socketPathTooLong(let bytes, let maxBytes):
            return "Socket path is \(bytes) bytes, exceeds macOS sockaddr_un limit of \(maxBytes). Set GRAFTTY_SOCK to a shorter path."
        case .responseTooLarge(let maxBytes):
            return "Response exceeds control-socket limit of \(maxBytes) bytes; use a paginated or narrower command."
        }
    }
}
