import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

package struct FilePreviewSourceSignature: Equatable, Sendable {
    private let signature: TeamFileSignature

    package init?(url: URL) {
        guard url.isFileURL, let signature = TeamFileSignature(path: url.path) else { return nil }
        self.signature = signature
    }
}

/// Keeps each pane's latest preview following its source files.
///
/// Polling `stat` handles in-place writes, atomic replacement, and a file that
/// disappears and returns with one code path, where a vnode source would need
/// separate file and directory watches and re-arming after every atomic save.
/// Followed files are bounded by `maximumFollowed` and the 20-file collection limit.
@MainActor
package final class FilePreviewLiveReload {
    package static let maximumFollowed = 8

    private struct Pane: Hashable {
        let worktreePath: String
        let sessionName: String
    }
    private let store: RemoteOpenStore
    package typealias RevisionHandler = @MainActor (UUID, String, [FilePreviewLoader.Snapshot], [URL], Int) async throws -> Void
    private let onRevision: RevisionHandler?
    private let pollInterval: Duration
    private var followed: [Pane: Task<Void, Never>] = [:]
    private var order: [Pane] = []

    package var followedCount: Int { followed.count }

    package init(store: RemoteOpenStore, pollInterval: Duration = .seconds(1), onRevision: RevisionHandler? = nil) {
        self.store = store
        self.onRevision = onRevision
        self.pollInterval = pollInterval
    }

    /// `snapshots` is the published content, so a save that lands between that
    /// read and the first poll still counts as a change. Only its digest outlives
    /// this call, so a follow does not pin the published bytes in memory.
    @discardableResult
    package func follow(group: UUID, urls: [URL], snapshots: [FilePreviewLoader.Snapshot],
                sourceScope: FilePreviewLoader.Scope, worktreePath: String, paneSessionName: String) -> Task<Void, Never> {
        let pane = Pane(worktreePath: worktreePath, sessionName: paneSessionName)
        stop(pane)
        guard urls.contains(where: \.isFileURL) else { return Task {} }
        if order.count >= Self.maximumFollowed, let oldest = order.first { stop(oldest) }
        order.append(pane)
        let published = Task.detached(priority: .utility) { Self.digest(of: snapshots) }
        let task = Task { [weak self, pollInterval] in
            var content = await published.value
            var signature: [FilePreviewSourceSignature?]?
            while !Task.isCancelled {
                do { try await Task.sleep(for: pollInterval) } catch { return }
                guard let self else { return }
                let current = await Task.detached(priority: .utility) { urls.map(FilePreviewSourceSignature.init(url:)) }.value
                guard current != signature else { continue }
                let latest: [FilePreviewLoader.Snapshot]?
                do {
                    latest = try await Task.detached(priority: .utility) {
                        try Self.untornSnapshots(of: urls, observed: current, load: sourceScope.snapshots)
                    }.value
                } catch {
                    // An unreadable file keeps the last good content. Its next signature
                    // change, including reappearing or regaining permission, tries again.
                    signature = current
                    continue
                }
                // Recording the signature only after a settled outcome makes the next
                // poll read a torn file again and retry a revision that failed.
                guard let latest else { continue }
                let latestContent = await Task.detached(priority: .utility) { Self.digest(of: latest) }.value
                guard !Task.isCancelled else { return }
                if latestContent != content {
                    do { try await self.apply(latest, urls: urls, group: group, worktreePath: worktreePath) }
                    catch RemoteOpenStore.Failure.expired {
                        if !Task.isCancelled { self.stop(pane) }
                        return
                    } catch { continue }
                    content = latestContent
                }
                signature = current
            }
        }
        followed[pane] = task
        return task
    }

    /// Nil when a write landed during the read, which may have torn it.
    package nonisolated static func untornSnapshots(of urls: [URL], observed: [FilePreviewSourceSignature?],
                                            load: ([URL]) throws -> [FilePreviewLoader.Snapshot] = FilePreviewLoader.snapshots) throws -> [FilePreviewLoader.Snapshot]? {
        let snapshots = try load(urls)
        return urls.map(FilePreviewSourceSignature.init(url:)) == observed ? snapshots : nil
    }

    func stop(worktreePath: String) {
        for pane in order where pane.worktreePath == worktreePath { stop(pane) }
    }

    package func stopAll() {
        for pane in order { stop(pane) }
    }

    private func stop(_ pane: Pane) {
        followed.removeValue(forKey: pane)?.cancel()
        order.removeAll { $0 == pane }
    }

    private func apply(_ snapshots: [FilePreviewLoader.Snapshot], urls: [URL], group: UUID, worktreePath: String) async throws {
        let offers = try await store.revisePreview(group: group, snapshots: snapshots, worktree: worktreePath)
        try Task.checkCancellation()
        try await onRevision?(group, worktreePath, snapshots, urls, offers.first?.contentRevision ?? 0)
    }

    private nonisolated static func digest(of snapshots: [FilePreviewLoader.Snapshot]) -> SHA256Digest {
        var hash = SHA256()
        for snapshot in snapshots {
            withUnsafeBytes(of: snapshot.bytes.count) { hash.update(bufferPointer: $0) }
            hash.update(data: snapshot.bytes)
        }
        return hash.finalize()
    }
}
