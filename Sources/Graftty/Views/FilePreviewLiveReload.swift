import Foundation
import GrafttyKit

extension FilePreviewLiveReload {
    static let shared = FilePreviewLiveReload(store: .shared, history: .shared, windows: .shared)

    convenience init(store: RemoteOpenStore, history: FilePreviewHistory, windows: FilePreviewWindows,
                     pollInterval: Duration = .seconds(1)) {
        self.init(store: store, pollInterval: pollInterval) { group, worktreePath, snapshots, urls, revision in
            // A preview delivered only to mobile has no Mac snapshot to update.
            guard history.entries.contains(where: { $0.id == group && $0.worktreePath == worktreePath }) else { return }
            let files = try await Task.detached(priority: .utility) {
                try zip(snapshots, urls).map { try FilePreviewFile($0.0, sourceURL: $0.1) }
            }.value
            try Task.checkCancellation()
            windows.applyRevision(previewID: group, worktreePath: worktreePath, files: files,
                                  contentRevision: revision)
        }
    }
}
