import Foundation
import GrafttyCommandUI
import GrafttyProtocol
import Testing

@Suite("WorktreeDetailCache")
struct WorktreeDetailCacheTests {
    @MainActor
    @Test("@spec REMOTE-37.4: When a worktree detail or context view displays a hot panes-state-v3 row, WorktreeDetailCache shall fetch cold detail on demand by detailRevision, skip redundant RPCs when the revision is already cached, retain prior detail while a newer revision loads, and hydrate the row without regressions.")
    func revisionBasedCachingAndHydration() async {
        let cache = WorktreeDetailCache()
        let key = "host-1\u{0}/repo/wt"

        func makeFullRow(responseText: String) -> WorktreePanes {
            var history = WorktreeHistory(origin: .init(date: Date(timeIntervalSince1970: 1_750_000_000), source: .user))
            history.record(.init(id: "r1", text: responseText, at: Date(timeIntervalSince1970: 1_750_000_010), runtime: "codex", isFinal: true))
            let metadata = SidebarWorktreeMetadata(id: "dev:repo:/repo/wt", projectID: "dev:repo", history: history)
            return WorktreePanes(
                path: "/repo/wt", displayName: "wt", repoDisplayName: "repo", displayBranch: "main",
                state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
                sidebar: metadata
            )
        }

        let (hot1, detail1) = makeFullRow(responseText: "First agent turn").hotColdSplit()
        let (hot2, detail2) = makeFullRow(responseText: "Second agent turn").hotColdSplit()
        #expect(hot1.sidebar?.detailRevision != hot2.sidebar?.detailRevision)

        actor FetchCounter {
            var calls: [(String, String?)] = []
            func record(_ id: String, _ rev: String?) { calls.append((id, rev)) }
        }
        let counter = FetchCounter()

        // 1. Initial load fetches detail1.
        await cache.ensureLoaded(for: hot1, key: key) { worktreeID, knownRev in
            await counter.record(worktreeID, knownRev)
            return .detail(detail1)
        }
        #expect(await counter.calls.count == 1)
        #expect(await counter.calls.first?.1 == nil)
        let hydrated1 = cache.hydrated(hot1, key: key)
        #expect(hydrated1.sidebar?.history?.responses.first?.text == "First agent turn")

        // 2. Repeated load with unchanged detailRevision makes 0 RPCs.
        await cache.ensureLoaded(for: hot1, key: key) { worktreeID, knownRev in
            await counter.record(worktreeID, knownRev)
            return .detail(detail1)
        }
        #expect(await counter.calls.count == 1)

        // 3. Before hot2's detail arrives, hydrated(hot2) retains detail1 (no flicker).
        #expect(cache.hydrated(hot2, key: key).sidebar?.history?.responses.first?.text == "First agent turn")

        // 4. Fetching hot2 passes knownRevision == detail1.revision and updates cache to detail2.
        await cache.ensureLoaded(for: hot2, key: key) { worktreeID, knownRev in
            await counter.record(worktreeID, knownRev)
            return .detail(detail2)
        }
        #expect(await counter.calls.count == 2)
        #expect(await counter.calls.last?.1 == detail1.revision)
        #expect(cache.hydrated(hot2, key: key).sidebar?.history?.responses.first?.text == "Second agent turn")

        // 5. Clearing detailRevision evicts the cached entry; `.empty` also evicts.
        let noColdRow = WorktreePanes(
            path: "/repo/wt", displayName: "wt", repoDisplayName: "repo", displayBranch: "main",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            sidebar: SidebarWorktreeMetadata(id: "dev:repo:/repo/wt", projectID: "dev:repo")
        )
        await cache.ensureLoaded(for: noColdRow, key: key) { _, _ in .detail(detail2) }
        #expect(cache.cachedDetail(for: key) == nil)

        // 6. Bounded LRU capacity evicts oldest entry.
        let bounded = WorktreeDetailCache(maxEntries: 2)
        await bounded.ensureLoaded(for: hot1, key: "k1") { _, _ in .detail(detail1) }
        await bounded.ensureLoaded(for: hot2, key: "k2") { _, _ in .detail(detail2) }
        await bounded.ensureLoaded(for: hot1, key: "k3") { _, _ in .detail(detail1) }
        #expect(bounded.cachedDetail(for: "k1") == nil)
        #expect(bounded.cachedDetail(for: "k2") != nil)
        #expect(bounded.cachedDetail(for: "k3") != nil)
    }
}
