import Foundation
import GrafttyProtocol
import GrafttyCommandUI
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
        let capturedAt = Date()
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
    @MainActor @Observable
    final class Panel {
        var selection: WorktreePanel?
        var collectionID: UUID?
    }

    private var panels: [Worktree: [Panel]] = [:]
    private var portItems: [Worktree: [RemoteOpenOffer]] = [:]

    func register(_ panel: Panel, host: UUID, path: String) {
        let key = Worktree(host: host, path: path)
        panels[key, default: []].removeAll { $0 === panel }
        panels[key, default: []].append(panel)
    }

    func unregister(_ panel: Panel, host: UUID, path: String) {
        let key = Worktree(host: host, path: path)
        panels[key]?.removeAll { $0 === panel }
        if panels[key]?.isEmpty == true { panels[key] = nil }
    }

    func panel(host: UUID, path: String) -> Panel? {
        panels[Worktree(host: host, path: path)]?.last
    }

    func ports(host: UUID, path: String) -> [RemoteOpenOffer] { portItems[Worktree(host: host, path: path)] ?? [] }

    /// Route port selections through the mounted worktree, independent of the focused pane.
    func selectPort(_ url: URL, host: UUID, path: String) -> Bool {
        let key = Worktree(host: host, path: path)
        var items = (portItems[key] ?? []).filter { $0.url != url }
        items.append(RemoteOpenOffer(id: UUID(), filename: url.absoluteString, byteCount: 0, url: url, previewKind: "web", createdAt: Date()))
        portItems[key] = Array(items.suffix(8))
        if portItems.count > 32, let oldest = portItems.min(by: {
            ($0.value.last?.createdAt ?? .distantPast) < ($1.value.last?.createdAt ?? .distantPast)
        })?.key { portItems[oldest] = nil }
        guard let panel = panels[key]?.last else { return false }
        panel.collectionID = items.last?.id
        panel.selection = .preview
        return true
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
