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

        let token = await previewStore.beginPreviewRequest(worktree: scope.worktreePath)
        defer { Task { await previewStore.endPreviewRequest(token) } }
        do {
            let urls = targets.map { WorktreePreviewItem.webURL($0) ?? URL(fileURLWithPath: $0) }
            let excluded = [configuration.stateDirectory, configuration.runtimeDirectory]
            let (source, snapshots) = try await Task.detached(priority: .userInitiated) {
                let source = try FilePreviewLoader.Scope(worktree: scope.worktreePath, excluding: excluded)
                return (source, try source.snapshots(urls))
            }.value

            // File reads can overlap. Keep the catalog commit and watcher installation
            // in the same order for this pane, even when the store suspends the caller.
            let previous = previewPublications[scope.pane]
            let publication = Task {
                _ = await previous?.value
                guard pendingPreviews[scope.pane] == request, previewScopeIsAvailable(scope) else {
                    return ResponseMessage.error(RemoteOpenStore.Failure.superseded.localizedDescription)
                }
                return await publishPreview(snapshots, urls: urls, source: source, scope: scope, token: token)
            }
            previewPublications[scope.pane] = publication
            let result = await publication.value
            if previewPublications[scope.pane] == publication { previewPublications[scope.pane] = nil }
            return result
        } catch { return .error(error.localizedDescription) }
    }

    private func previewScopeIsAvailable(_ scope: ImagePreviewRouting.Scope) -> Bool {
        !isShuttingDown
            && ImagePreviewRouting.scope(path: scope.worktreePath, paneSessionName: scope.sessionName, state: state) == scope
    }

    private func publishPreview(_ snapshots: [FilePreviewLoader.Snapshot], urls: [URL], source: FilePreviewLoader.Scope,
                                scope: ImagePreviewRouting.Scope, token: UUID) async -> ResponseMessage {
        let ownership = displayOwnershipStore?.snapshot(sessionName: scope.sessionName)
        var recipient: RemoteDeviceID?
        if ownership?.ownerKind == .ios {
            guard let device = ownership?.ownerClientID.flatMap(BrowserTunnelApprovalStore.deviceID(for:)) else {
                return .error("The mobile pane owner could not be identified. Take Control in Graftty Mobile and retry graftty preview.")
            }
            recipient = device
        }
        do {
            let offers = try await previewStore.publishPreviews(snapshots, worktree: scope.worktreePath,
                paneSessionName: scope.sessionName, ownerDeviceID: recipient, request: token)
            guard let first = offers.first, let group = first.previewGroupID else { throw FilePreviewLoader.Failure.invalidCollection }
            guard previewScopeIsAvailable(scope) else {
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
