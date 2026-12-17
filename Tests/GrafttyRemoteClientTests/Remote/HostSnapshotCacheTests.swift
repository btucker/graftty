import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyRemoteClient

@Suite("@spec REMOTE-13.47: While a paired host has saved wake addresses, the client shall keep its last reported projects and worktrees across launches, and shall delete them when the host is forgotten.")
struct HostSnapshotCacheTests {
    private func cache() throws -> HostSnapshotCache {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return HostSnapshotCache(directory: directory)
    }
    private let host = RemoteDeviceID(value: "mini")
    private var row: WorktreePanes {
        WorktreePanes(path: "/mini/w", displayName: "w", repoDisplayName: "app", displayBranch: "w", state: .running,
                      isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil)
    }

    @Test func cacheRoundTrips() throws {
        let cache = try cache()
        defer { try? FileManager.default.removeItem(at: cache.directory) }
        let project = SidebarProject(id: "p", repositoryID: "/r", name: "app", originKey: "k/app")
        try cache.save(hostID: host, projects: [project], rows: [row])
        #expect(try FileManager.default.attributesOfItem(atPath: cache.directory.path)[.posixPermissions] as? Int == 0o700)
        #expect(try FileManager.default.attributesOfItem(atPath: cache.url(for: host).path)[.posixPermissions] as? Int == 0o600)
        let loaded = try #require(cache.load(hostID: host))
        #expect(loaded.projects == [project])
        #expect(loaded.rows == [row])
    }
    @Test func missingOrCorruptIsNil() throws {
        let cache = try cache()
        #expect(cache.load(hostID: host) == nil)
        try cache.save(hostID: host, projects: [], rows: [row])
        try Data("not json".utf8).write(to: cache.url(for: host))
        #expect(cache.load(hostID: host) == nil)
    }
    @Test func forgetRemovesCache() throws {
        let cache = try cache()
        try cache.save(hostID: host, projects: [], rows: [row])
        cache.remove(hostID: host)
        #expect(cache.load(hostID: host) == nil)
    }
    @Test func hostIDCannotEscapeDirectory() throws {
        let cache = try cache()
        let hostile = RemoteDeviceID(value: "../../evil")
        #expect(cache.url(for: hostile).deletingLastPathComponent().standardizedFileURL.path == cache.directory.standardizedFileURL.path)
    }

    @Test("""
    @spec PERF-1.85: When HostSnapshotCache persists host snapshots and resume seeds, the application shall encode JSON outside the file lock, reuse encoded WorktreePanes bytes across snapshot and resume writes when unchanged, coalesce rapid per-host background writes, and cancel pending writes when the host is removed.
    """)
    func reusesEncodedRowsCoalescesBurstsAndIsolatesHostLocks() async throws {
        let cache = try cache()
        defer { try? FileManager.default.removeItem(at: cache.directory) }
        let project = SidebarProject(id: "p", repositoryID: "/r", name: "app", originKey: "k/app")
        let sidebar = SidebarSnapshot(projects: [project])
        let seed = PanesStateResumeSeed(revision: "rev-1", rows: [row], sidebar: sidebar)

        // 1. Separate snapshot + resume writes with identical rows encode [WorktreePanes] once.
        try cache.save(hostID: host, projects: [project], rows: [row])
        let secondInstance = HostSnapshotCache(directory: cache.directory)
        try secondInstance.saveResumeState(seed, for: host)
        #expect(cache.rowsEncodeCountForTesting(for: host) == 1)
        let loaded = try #require(cache.load(hostID: host))
        #expect(loaded.projects == [project])
        #expect(loaded.rows == [row])
        #expect(loaded.resumeState == seed)
        #expect(cache.loadResumeState(for: host) == seed)

        // 2. Identical enqueued snapshot/resume writes skip both re-encoding and disk writes.
        let writesBefore = cache.diskWriteCountForTesting(for: host)
        cache.enqueueSave(hostID: host, projects: [project], rows: [row], resumeState: seed)
        await cache.waitForPendingWrites(for: host)
        #expect(cache.diskWriteCountForTesting(for: host) == writesBefore)
        #expect(cache.rowsEncodeCountForTesting(for: host) == 1)

        // 3. Holding one host's file lock does not block a different host's save,
        //    and rapid bursts for a blocked host coalesce to the newest revision.
        let otherHost = RemoteDeviceID(value: "studio")
        var newestSeed = seed
        cache.withFileLockForTesting(for: host) {
            try? cache.save(hostID: otherHost, projects: [project], rows: [row])
            for index in 2...10 {
                let updated = PanesStateResumeSeed(revision: "rev-\(index)", rows: [row], sidebar: sidebar)
                newestSeed = updated
                cache.enqueueSaveResumeState(updated, for: host)
            }
        }
        await cache.waitForPendingWrites(for: host)
        #expect(cache.load(hostID: otherHost)?.rows == [row])
        #expect(cache.loadResumeState(for: host) == newestSeed)
        #expect(cache.rowsEncodeCountForTesting(for: host) == 1)
        // Coalesced burst writes far fewer times than 9 separate saves.
        #expect(cache.diskWriteCountForTesting(for: host) <= writesBefore + 2)

        // 4. Reverting back to the previously persisted revision while a newer write is
        //    in flight must still write the reverted revision rather than leaving the
        //    in-flight value on disk.
        let revertedTarget = newestSeed
        let transient = PanesStateResumeSeed(revision: "rev-transient", rows: [row], sidebar: sidebar)
        Self.enqueueRevertWhileHoldingFileLock(cache: cache, host: host, transient: transient, reverted: revertedTarget)
        await cache.waitForPendingWrites(for: host)
        #expect(cache.loadResumeState(for: host) == revertedTarget)

        // 5. Removing the host while writes are queued leaves no resurrected files.
        cache.withFileLockForTesting(for: host) {
            let late = PanesStateResumeSeed(revision: "rev-late", rows: [row], sidebar: sidebar)
            cache.enqueueSaveResumeState(late, for: host)
        }
        cache.remove(hostID: host)
        await cache.waitForPendingWrites(for: host)
        #expect(cache.load(hostID: host) == nil)
        #expect(cache.loadResumeState(for: host) == nil)
    }

    private static func enqueueRevertWhileHoldingFileLock(
        cache: HostSnapshotCache,
        host: RemoteDeviceID,
        transient: PanesStateResumeSeed,
        reverted: PanesStateResumeSeed
    ) {
        cache.withFileLockForTesting(for: host) {
            cache.enqueueSaveResumeState(transient, for: host)
            Thread.sleep(forTimeInterval: 0.02)
            cache.enqueueSaveResumeState(reverted, for: host)
        }
    }
}
