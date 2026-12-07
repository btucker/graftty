import GrafttyCommandUI

extension WorktreeNavigationTarget {
    /// This Mac's id for its own worktrees in the departure store; the same id paired peers see.
    private static let localHost: String = (try? AppServices.localRemoteDeviceID())?.value ?? "local"

    /// The owning host and the worktree's path, for where the user left it (CONTEXT-113).
    var departureKey: String {
        switch self {
        case .local(let path): WorktreeDepartureStore.key(host: Self.localHost, worktreePath: path)
        case .remote(let identity, let path): WorktreeDepartureStore.key(host: identity.id.value, worktreePath: path)
        }
    }
}
