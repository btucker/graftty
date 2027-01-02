import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@Suite("RepoTeardown")
struct RepoTeardownTests {
    @MainActor
    @Test func clearsRemoteBranchSnapshotForRepo() async throws {
        let remoteBranchStore = RemoteBranchStore(list: { _ in RemoteBranchSnapshot(remoteBranchNames: ["feature"]) })
        remoteBranchStore.refresh(repoPath: "/repo")
        try await waitUntil(timeout: 1.0) {
            remoteBranchStore.hasRemote(repoPath: "/repo", branch: "feature")
        }

        RepoTeardown.stopWatchersAndClearCaches(
            repo: RepoEntry(
                path: "/repo",
                displayName: "repo",
                worktrees: [WorktreeEntry(path: "/repo/wt", branch: "feature")]
            ),
            worktreeMonitor: WorktreeMonitor(),
            statsStore: WorktreeStatsStore(),
            prStatusStore: PRStatusStore(),
            remoteBranchStore: remoteBranchStore
        )

        #expect(!remoteBranchStore.hasRemote(repoPath: "/repo", branch: "feature"))
    }

    @MainActor
    @Test func clearsStatsStoreRepoCachesAndInvalidatesInFlightFetch() async throws {
        let statsStore = WorktreeStatsStore(compute: { _, _, _, _ in
            WorktreeStatsStore.ComputeResult(defaultBranch: "main", stats: nil)
        }, fetch: { _ in })
        statsStore.seedDefaultBranchForTesting("main", forRepo: "/repo")
        _ = statsStore.seedInFlightRepoForTesting(Date(), forRepo: "/repo")
        #expect(statsStore.cachedDefaultBranchForTesting("/repo") == .resolved("main"))
        #expect(statsStore.isInFlightRepoForTesting("/repo"))

        RepoTeardown.stopWatchersAndClearCaches(
            repo: RepoEntry(
                path: "/repo",
                displayName: "repo",
                worktrees: [WorktreeEntry(path: "/repo/wt", branch: "feature")]
            ),
            worktreeMonitor: WorktreeMonitor(),
            statsStore: statsStore,
            prStatusStore: PRStatusStore(),
            remoteBranchStore: nil
        )

        #expect(statsStore.cachedDefaultBranchForTesting("/repo") == nil)
        #expect(!statsStore.isInFlightRepoForTesting("/repo"))
    }

    @MainActor
    @Test func endsThePagesOfTheReposWorktrees() async throws {
        let path = "/repo-\(UUID())/wt"
        let peer = TrustedPeer(id: .generate(), kind: .iphone, publicKey: try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 1, count: 32)),
                               displayName: "phone", capabilities: .defaultsAfterPairing, pairedAt: .now, lastSeenAt: nil)
        let running = WorktreeListeners.Running(worktreeID: UUID(), bindings: [
            PortBinding(port: 3000, scope: .loopback, processName: "test", pid: getpid(), host: "127.0.0.1"),
        ])
        let listeners = WorktreeListeners(find: { _ in running })
        let pages = WorktreePageAccessStore.shared
        let page = try await pages.open(worktree: path, port: 3000, host: "localhost", reusing: nil, by: peer, listeners: listeners).get()

        RepoTeardown.stopWatchersAndClearCaches(
            repo: RepoEntry(path: "/repo", displayName: "repo", worktrees: [WorktreeEntry(path: path, branch: "feature")]),
            worktreeMonitor: WorktreeMonitor(),
            statsStore: WorktreeStatsStore(),
            prStatusStore: PRStatusStore()
        )

        let result = await pages.connect(access: page.id, port: 3000, host: "localhost", by: peer, listeners: listeners)
        #expect(throws: PageRefusal.ended) { try result.get() }
    }

    private func waitUntil(
        timeout: TimeInterval,
        condition: @MainActor @escaping @Sendable () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        let succeeded = await condition()
        #expect(succeeded, "waitUntil timed out")
    }
}
