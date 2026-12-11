import Foundation
import GrafttyProtocol
import Observation

/// Downloaded snapshots outlive the host's temporary delivery offers.
@MainActor @Observable
final class RemotePreviewHistory {
    static let maximumCollections = 8
    static let maximumBytes = 50 * 1024 * 1024

    /// An open Quick Look presentation also owns its entry, so eviction cannot
    /// remove snapshots that the user is still viewing or sharing.
    final class Entry: Sendable {
        let offer: RemoteOpenOffer
        let scope: TerminalBrowserRequest.Scope
        let files: [URL]
        let byteCount: Int

        init(offer: RemoteOpenOffer, scope: TerminalBrowserRequest.Scope, files: [URL], byteCount: Int) {
            self.offer = offer
            self.scope = scope
            self.files = files
            self.byteCount = byteCount
        }

        deinit { files.forEach(FilePreviewDownload.remove) }
    }

    private struct Worktree: Hashable { let host: UUID; let path: String }
    private var chatViewers: [Worktree: Set<UUID>] = [:]
    private var portItems: [Worktree: [RemoteOpenOffer]] = [:]

    func setChat(_ viewer: UUID, open: Bool, host: UUID, path: String) {
        let key = Worktree(host: host, path: path)
        if open { chatViewers[key, default: []].insert(viewer) }
        else {
            chatViewers[key]?.remove(viewer)
            if chatViewers[key]?.isEmpty == true { chatViewers[key] = nil }
        }
    }

    func ports(host: UUID, path: String) -> [RemoteOpenOffer] { portItems[Worktree(host: host, path: path)] ?? [] }

    /// Returns whether an active Chat can reveal this selection.
    func selectPort(_ url: URL, host: UUID, path: String) -> Bool {
        let key = Worktree(host: host, path: path)
        var items = (portItems[key] ?? []).filter { $0.url != url }
        items.append(RemoteOpenOffer(id: UUID(), filename: url.absoluteString, byteCount: 0, url: url, previewKind: "web", createdAt: Date()))
        portItems[key] = Array(items.suffix(8))
        if portItems.count > 32, let oldest = portItems.min(by: {
            ($0.value.last?.createdAt ?? .distantPast) < ($1.value.last?.createdAt ?? .distantPast)
        })?.key { portItems[oldest] = nil }
        return chatViewers[key]?.isEmpty == false
    }

    private var entries: [Entry] = []

    func latest(in scope: TerminalBrowserRequest.Scope) -> Entry? {
        entries.first { $0.scope == scope }
    }

    func revisions(in scope: TerminalBrowserRequest.Scope, group: UUID) -> [Entry] {
        entries.filter { $0.scope == scope && ($0.offer.previewGroupID ?? $0.offer.id) == group }.reversed()
    }
    func revisions(of entry: Entry) -> [Entry] {
        let kept = revisions(in: entry.scope, group: entry.offer.previewGroupID ?? entry.offer.id)
        return kept.isEmpty ? [entry] : kept
    }

    @discardableResult
    func record(offer: RemoteOpenOffer, scope: TerminalBrowserRequest.Scope, files: [URL], byteCount: Int) -> Entry {
        let entry = Entry(offer: offer, scope: scope, files: files, byteCount: byteCount)
        let group = offer.previewGroupID ?? offer.id
        if let latest = revisions(in: scope, group: group).last,
           (latest.offer.contentRevision ?? 0) > (offer.contentRevision ?? 0) {
            return latest
        }
        let html = files.contains { $0.isFileURL && ["html", "htm"].contains($0.pathExtension.lowercased()) }
        entries.removeAll {
            $0.scope == scope && (!html || ($0.offer.previewGroupID ?? $0.offer.id) != group
                || ($0.offer.contentRevision ?? 0) >= (offer.contentRevision ?? 0))
        }
        entries.insert(entry, at: 0)
        while entries.count > Self.maximumCollections || entries.reduce(0, { $0 + $1.byteCount }) > Self.maximumBytes {
            entries.removeLast()
        }
        return entry
    }

    func remove(hostID: UUID) {
        entries.removeAll { $0.scope.hostID == hostID }
        portItems = portItems.filter { $0.key.host != hostID }
    }
}
