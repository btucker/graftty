import Foundation
import GrafttyProtocol

extension HeadlessHostRuntime {
    func previewFiles(path: String, targets: [String], session: String?) async -> ResponseMessage {
        guard !isShuttingDown,
              let scope = ImagePreviewRouting.scope(path: path, paneSessionName: session, state: state) else {
            return .error("The originating pane is unavailable. Run graftty preview from a tracked pane.")
        }
        let request = UUID()
        pendingPreviews[scope.pane] = request
        defer { if pendingPreviews[scope.pane] == request { pendingPreviews[scope.pane] = nil } }
        func isCurrent() -> Bool {
            pendingPreviews[scope.pane] == request
                && ImagePreviewRouting.scope(path: scope.worktreePath, paneSessionName: scope.sessionName, state: state) == scope
        }

        do {
            let urls = targets.map { URL(fileURLWithPath: $0) }
            let excluded = [configuration.stateDirectory, configuration.runtimeDirectory]
            let (source, snapshots) = try await Task.detached(priority: .userInitiated) {
                let source = try FilePreviewLoader.Scope(worktree: scope.worktreePath, excluding: excluded)
                return (source, try source.snapshots(urls))
            }.value
            guard isCurrent() else { throw RemoteOpenStore.Failure.superseded }
            let ownership = displayOwnershipStore?.snapshot(sessionName: scope.sessionName)
            var recipient: RemoteDeviceID?
            if ownership?.ownerKind == .ios {
                guard let device = ownership?.ownerClientID.flatMap(BrowserTunnelApprovalStore.deviceID(for:)) else {
                    return .error("The mobile pane owner could not be identified. Take Control in Graftty Mobile and retry graftty preview.")
                }
                recipient = device
            }
            let offers = try await previewStore.publishPreviews(snapshots, worktree: scope.worktreePath,
                paneSessionName: scope.sessionName, ownerDeviceID: recipient)
            guard let first = offers.first, let group = first.previewGroupID else { throw FilePreviewLoader.Failure.invalidCollection }
            guard isCurrent() else {
                await previewStore.withdraw(id: first.id, worktree: scope.worktreePath)
                throw RemoteOpenStore.Failure.superseded
            }
            previewReload.follow(group: group, urls: urls, snapshots: snapshots, sourceScope: source,
                worktreePath: scope.worktreePath, paneSessionName: scope.sessionName)
            if recipient != nil, displayOwnershipStore?.snapshot(sessionName: scope.sessionName).epoch != ownership?.epoch {
                await previewStore.withdraw(id: first.id, worktree: scope.worktreePath)
                return .error("The display leader changed. Open the preview from the worktree preview menu.")
            }
            return .ok
        } catch { return .error(error.localizedDescription) }
    }
}
