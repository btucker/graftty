import Foundation
import GrafttyProtocol
import Observation

/// Revision-keyed on-demand cache for cold `WorktreeDetail` payloads omitted
/// from hot `panes-state-v3` sidebar frames. Shared by Mac and GrafttyMobile.
@Observable
@MainActor
public final class WorktreeDetailCache {
    private struct InFlightEntry {
        let token: UUID
        let revision: String
        let task: Task<Void, Never>
    }

    private let maxEntries: Int
    private var entries: [String: WorktreeDetail] = [:]
    @ObservationIgnored private var lruOrder: [String] = []
    @ObservationIgnored private var inFlight: [String: InFlightEntry] = [:]

    public init(maxEntries: Int = 64) {
        self.maxEntries = max(1, maxEntries)
    }

    public func cachedDetail(for key: String) -> WorktreeDetail? {
        entries[key]
    }

    public func cachedRevision(for key: String) -> String? {
        entries[key]?.revision
    }

    /// Merges any cached cold detail into `row`. When `row.sidebar?.detailRevision`
    /// is nil (legacy v1/v2/v2z frames or a worktree with no cold detail), returns
    /// `row` unchanged. While a newer revision is still fetching, retains the
    /// prior cached detail so views never flicker blank.
    public func hydrated(_ row: WorktreePanes, key: String) -> WorktreePanes {
        guard row.sidebar?.detailRevision != nil else { return row }
        guard let detail = entries[key] else { return row }
        return row.applying(detail: detail)
    }

    /// Ensures cold detail matching `row.sidebar?.detailRevision` is cached,
    /// skipping the RPC when already current and deduplicating concurrent loads.
    public func ensureLoaded(
        for row: WorktreePanes,
        key: String,
        fetch: @escaping @Sendable (_ worktreeID: String, _ knownRevision: String?) async -> WorktreeDetailResult?
    ) async {
        guard let expectedRevision = row.sidebar?.detailRevision, !expectedRevision.isEmpty else {
            remove(key: key)
            return
        }
        if entries[key]?.revision == expectedRevision {
            touchLRU(key)
            return
        }
        if let active = inFlight[key], active.revision == expectedRevision {
            await active.task.value
            return
        }
        inFlight[key]?.task.cancel()
        let knownRevision = entries[key]?.revision
        let worktreeID = row.path
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            let result = await fetch(worktreeID, knownRevision)
            guard !Task.isCancelled, let self else { return }
            switch result {
            case .detail(let detail):
                self.store(detail, for: key)
            case .unchanged:
                self.touchLRU(key)
            case .empty:
                self.entries.removeValue(forKey: key)
                self.lruOrder.removeAll { $0 == key }
            case nil:
                break
            }
        }
        inFlight[key] = InFlightEntry(token: token, revision: expectedRevision, task: task)
        await task.value
        if inFlight[key]?.token == token {
            inFlight.removeValue(forKey: key)
        }
    }

    public func remove(key: String) {
        inFlight.removeValue(forKey: key)?.task.cancel()
        entries.removeValue(forKey: key)
        lruOrder.removeAll { $0 == key }
    }

    public func removeEntries(matchingPrefix prefix: String) {
        let matchingKeys = Set(entries.keys.filter { $0.hasPrefix(prefix) })
            .union(inFlight.keys.filter { $0.hasPrefix(prefix) })
        for key in matchingKeys {
            remove(key: key)
        }
    }

    public func retain(keys: Set<String>) {
        let staleKeys = Set(entries.keys).union(inFlight.keys).subtracting(keys)
        for key in staleKeys {
            remove(key: key)
        }
    }

    private func store(_ detail: WorktreeDetail, for key: String) {
        entries[key] = detail
        touchLRU(key)
        while lruOrder.count > maxEntries {
            let evicted = lruOrder.removeFirst()
            entries.removeValue(forKey: evicted)
        }
    }

    private func touchLRU(_ key: String) {
        if let index = lruOrder.firstIndex(of: key) {
            lruOrder.remove(at: index)
        }
        if entries[key] != nil {
            lruOrder.append(key)
        }
    }
}
