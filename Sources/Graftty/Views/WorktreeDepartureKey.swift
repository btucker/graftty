import GrafttyCommandUI

extension WorktreeNavigationTarget {
    /// This Mac's pairing id, once read; a failed read is retried next time rather than cached.
    @MainActor private static var cachedLocalHost: String?

    /// This Mac's id for its own worktrees in the departure store; the same id paired peers see.
    @MainActor private static var localHost: String {
        if let cachedLocalHost { return cachedLocalHost }
        guard let id = try? AppServices.localRemoteDeviceID().value else { return "local" }
        cachedLocalHost = id
        return id
    }

    /// The owning host and the worktree's path, for where the user left it (CONTEXT-113).
    @MainActor var departureKey: String {
        switch self {
        case .local(let path): WorktreeDepartureStore.key(host: Self.localHost, worktreePath: path)
        case .remote(let identity, let path): WorktreeDepartureStore.key(host: identity.id.value, worktreePath: path)
        }
    }
}
