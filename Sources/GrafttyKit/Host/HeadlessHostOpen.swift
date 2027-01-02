import GrafttyProtocol

extension HeadlessHostRuntime {
    func offerResource(path: String, target: String, session: String?) async -> ResponseMessage {
        guard !isShuttingDown,
              let worktree = OpenResourceRouting.worktree(path: path, paneSessionName: session, state: state) else {
            return .error("Run graftty open from a tracked worktree.")
        }
        let noDevice = ResponseMessage.error("No device controls this pane. Open it in Graftty on your Mac, iPhone or iPad, then try again.")
        do {
            let resource = try await OffMainIO.run { try OpenResourceTarget.prepare(target) }
            guard let displayOwnershipStore, let session, worktree.paneSlot(forSessionName: session) != nil else { return noDevice }
            let currentDestination = { @Sendable in
                OpenResourceRouting.destination(paneSessionName: session, belongsToWorktree: true, ownershipStore: displayOwnershipStore)
            }
            let destination = currentDestination()
            guard case let .device(client, fileRecipient, controlEpoch) = destination else {
                guard displayOwnershipStore.snapshot(sessionName: session).ownerKind == .mac else { return noDevice }
                return .error("The Mac that controls this pane can’t open this. Update its Graftty, or connect your device directly to this runner, then try again.")
            }
            _ = try await previewStore.offer(resource, to: client, fileRecipient: fileRecipient, worktree: worktree.path,
                                             paneSessionName: session, controlEpoch: controlEpoch, listeners: worktreeListeners,
                                             stillControls: { currentDestination() == destination })
            return .ok
        } catch { return .error(error.localizedDescription) }
    }
}
