import GrafttyProtocol

public enum OpenResourceRouting {
    public enum Destination: Equatable {
        /// Offered to the device that controls the pane, which fetches and opens it.
        /// `fileRecipient` is the only device that may see an offered file. It is nil
        /// for a phone, whose files stay available to the worktree's other devices.
        /// `controlEpoch` identifies the owner's current turn at the pane.
        case device(DisplayClientID, fileRecipient: RemoteDeviceID?, controlEpoch: UInt64)
        /// Opened by this host.
        case host
    }

    public static func worktree(path: String, paneSessionName: String?, state: AppState) -> WorktreeEntry? {
        guard let paneSessionName, !paneSessionName.isEmpty else { return state.worktree(forPath: path) }
        return state.repos.lazy.flatMap(\.worktrees).first {
            $0.paneSlot(forSessionName: paneSessionName) != nil
        }
    }

    /// A prompt belongs to the pane that shows it; other activity counts only in the worktree its hook names.
    static func hasPane(_ paneSessionName: String, path: String, isPrompt: Bool, state: AppState) -> Bool {
        let owner = isPrompt ? worktree(path: path, paneSessionName: paneSessionName, state: state) : state.worktree(forPath: path)
        return owner?.paneSlot(forSessionName: paneSessionName) != nil
    }

    public static func destination(
        paneSessionName: String?,
        belongsToWorktree: Bool,
        ownershipStore: SessionDisplayOwnershipStore
    ) -> Destination {
        guard let paneSessionName, belongsToWorktree else { return .host }
        let snapshot = ownershipStore.snapshot(sessionName: paneSessionName)
        guard let owner = snapshot.ownerClientID else { return .host }
        switch snapshot.ownerKind {
        case .ios:
            return .device(owner, fileRecipient: nil, controlEpoch: snapshot.epoch)
        case .mac:
            // A Mac on this host, an older one, or one behind a relay never fetches offers.
            guard snapshot.ownerOpensLinks, let device = BrowserTunnelApprovalStore.deviceID(for: owner) else { return .host }
            return .device(owner, fileRecipient: device, controlEpoch: snapshot.epoch)
        case .web, .preview, nil:
            return .host
        }
    }
}
