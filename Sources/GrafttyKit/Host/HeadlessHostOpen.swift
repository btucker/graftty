import GrafttyProtocol

extension HeadlessHostRuntime {
    func offerResource(path: String, target: String, session: String?) async -> ResponseMessage {
        guard !isShuttingDown,
              let worktree = OpenResourceRouting.worktree(path: path, paneSessionName: session, state: state) else {
            return .error("Run graftty open from a tracked worktree.")
        }
        do {
            let resource = try await OffMainIO.run { try OpenResourceTarget.prepare(target) }
            guard let displayOwnershipStore,
                  case let .device(client, fileRecipient, controlEpoch) = OpenResourceRouting.destination(
                      paneSessionName: session,
                      belongsToWorktree: session.flatMap { worktree.paneSlot(forSessionName: $0) } != nil,
                      ownershipStore: displayOwnershipStore
                  ) else {
                return .error("No device controls this pane. Open it in Graftty on your Mac, iPhone or iPad, then try again.")
            }
            _ = try await previewStore.offer(resource, to: client, fileRecipient: fileRecipient, worktree: worktree.path,
                                             paneSessionName: session, controlEpoch: controlEpoch, listeners: worktreeListeners)
            return .ok
        } catch { return .error(error.localizedDescription) }
    }
}
