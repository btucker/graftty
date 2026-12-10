import Foundation
import GrafttyProtocol
import SwiftUI
import Testing
@testable import GrafttyKit
@testable import Graftty
import GrafttyKitTestSupport
import GrafttyTestSupport

@Suite("WorktreeMonitorBridge event-driven refresh", .serialized)
struct WorktreeMonitorBridgeTests {

    @MainActor
    @Test func refEventsTriggerTrackingWithoutPolling() async throws {
        var home = WorktreeEntry(path: "/repo", branch: "trunk")
        home.autoTrackEnabled = true
        var role = WorktreeEntry(path: "/repo/role", branch: "role", state: .running)
        role.isPinned = true
        role.autoTrackEnabled = true
        let stateBox = AppStateBox(.init(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [home, role])]))
        var snapshot = GitAutoTracking.Snapshot(branch: "trunk", localCommit: "local", remoteCommit: "remote")
        var operations: [GitAutoTracking.Operation] = []
        let tracker = GitAutoTracking(readSnapshot: { _ in snapshot }, perform: { operations.append($0); return true })
        let compute = RecordingStatsCompute()
        let store = WorktreeStatsStore(compute: compute.function, fetch: { _ in }, autoTracking: tracker,
                                      computeLocalDefault: { a, b, c, d, _ in await compute.function(a, b, c, d) })
        store.start(ticker: ManualTicker(), getRepos: { stateBox.state.repos }, recordAutoTrackingAttempt: { path, target in
            guard let indices = stateBox.state.indices(forWorktreePath: path) else { return }
            stateBox.state.repos[indices.repo].worktrees[indices.worktree].autoTrackLastAttempt = target
        })
        let bridge = makeBridge(stateBox: stateBox, compute: compute, statsStore: store, discoverWorktrees: { repo in
            repo.worktrees.map { .init(path: $0.path, branch: $0.branch) }
        })
        bridge.worktreeMonitorDidDetectOriginRefChange(WorktreeMonitor(), repoPath: "/repo")
        try await waitUntil(timeout: 2) { operations.count == 2 }
        #expect(operations == [.pull(path: "/repo", branch: "trunk"), .merge(path: "/repo/role", branch: "trunk")])
        snapshot = .init(branch: "trunk", localCommit: "local-next", remoteCommit: "remote")
        bridge.worktreeMonitorDidDetectBranchChange(WorktreeMonitor(), worktreePath: "/repo")
        try await waitUntil(timeout: 2) { operations.count == 3 }
        #expect(operations.last == .merge(path: "/repo/role", branch: "trunk"))
        store.stop()
    }

    @MainActor
    @Test("""
@spec DIVERGE-4.2: When a worktree's HEAD reference changes, the application shall recompute that worktree's divergence counts immediately, without waiting for the polling fallback.
""")
    func headRefChangeRefreshesStatsImmediately() async throws {
        let repoPath = "/repo"
        let compute = RecordingStatsCompute()
        let stateBox = AppStateBox(AppState(
            repos: [
                RepoEntry(
                    path: repoPath,
                    displayName: "repo",
                    worktrees: [
                        WorktreeEntry(path: repoPath, branch: "main", state: .running)
                    ]
                )
            ],
            selectedWorktreePath: nil
        ))
        let bridge = makeBridge(
            stateBox: stateBox,
            compute: compute,
            discoverWorktrees: { _ in
                [DiscoveredWorktree(path: repoPath, branch: "main")]
            }
        )

        bridge.worktreeMonitorDidDetectBranchChange(
            WorktreeMonitor(),
            worktreePath: repoPath
        )

        try await waitUntil(timeout: 2.0) {
            compute.callCount(for: repoPath) == 1
        }
    }

    @MainActor
    @Test("Non-git repositories ignore ref-driven divergence refreshes")
    func nonGitRefEventsDoNotRefreshStats() async throws {
        let compute = RecordingStatsCompute()
        let stateBox = AppStateBox(AppState(
            repos: [
                RepoEntry(
                    path: "/project",
                    displayName: "project",
                    worktrees: [
                        WorktreeEntry(path: "/project", branch: "main", state: .running)
                    ],
                    isGitTracked: false
                )
            ],
            selectedWorktreePath: nil
        ))
        let bridge = makeBridge(stateBox: stateBox, compute: compute)

        bridge.worktreeMonitorDidDetectBranchChange(
            WorktreeMonitor(),
            worktreePath: "/project"
        )
        bridge.worktreeMonitorDidDetectOriginRefChange(
            WorktreeMonitor(),
            repoPath: "/project"
        )

        try await Task.sleep(for: .milliseconds(100))
        #expect(compute.calledPaths.isEmpty)
    }

    @MainActor
    @Test("""
@spec DIVERGE-4.7: When a remote-tracking-ref change event fires (GIT-2.5), the application shall immediately refresh divergence stats for every running worktree in the affected repository, without waiting for the polling fallback.
""")
    func originRefChangeRefreshesRunningWorktreesImmediately() async throws {
        let compute = RecordingStatsCompute()
        let stateBox = AppStateBox(AppState(
            repos: [
                RepoEntry(
                    path: "/repo",
                    displayName: "repo",
                    worktrees: [
                        WorktreeEntry(path: "/repo/a", branch: "a", state: .running),
                        WorktreeEntry(path: "/repo/b", branch: "b", state: .running),
                        WorktreeEntry(path: "/repo/closed", branch: "closed", state: .closed)
                    ]
                )
            ],
            selectedWorktreePath: nil
        ))
        let bridge = makeBridge(stateBox: stateBox, compute: compute)

        bridge.worktreeMonitorDidDetectOriginRefChange(
            WorktreeMonitor(),
            repoPath: "/repo"
        )

        try await waitUntil(timeout: 2.0) {
            compute.calledPaths == ["/repo/a", "/repo/b"]
        }
        #expect(compute.callCount(for: "/repo/closed") == 0)
    }

    @Test func originRefChangeAfterRepoFetchSkipsDuplicateRefreshUntilRefsMoveAgain() async throws {
        let root = try makeTempDir(prefix: "graftty-bridge-fetch-dedup")
        defer { try? FileManager.default.removeItem(at: root) }
        let upstream = root.appendingPathComponent("upstream.git")
        let clone = root.appendingPathComponent("clone")
        let other = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: upstream, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        func runGit(_ args: [String], at dir: URL) async throws {
            _ = try await GitRunner.run(args: args, at: dir.path)
        }
        try await runGit(["init", "--bare", "-b", "main"], at: upstream)
        try await runGit(["init", "-b", "main"], at: other)
        try await runGit(["config", "user.name", "Test"], at: other)
        try await runGit(["config", "user.email", "test@test.com"], at: other)
        try "alpha\n".write(to: other.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        try await runGit(["add", "file.txt"], at: other)
        try await runGit(["commit", "-m", "init"], at: other)
        try await runGit(["remote", "add", "origin", upstream.path], at: other)
        try await runGit(["push", "-u", "origin", "main"], at: other)
        try await runGit(["clone", upstream.path, clone.path], at: root)
        try "beta\n".write(to: other.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        try await runGit(["commit", "-am", "second"], at: other)
        try await runGit(["push", "origin", "main"], at: other)

        let compute = RecordingStatsCompute()
        let remoteBranchLister = RecordingRemoteBranchLister(results: [clone.path: .success(["main"])])
        let (statsStore, bridge) = await MainActor.run { () -> (WorktreeStatsStore, WorktreeMonitorBridge) in
            let statsStore = WorktreeStatsStore(compute: compute.function)
            statsStore.seedDefaultBranchForTesting("main", forRepo: clone.path)
            let remoteBranchStore = RemoteBranchStore(list: { repoPath in
                try await remoteBranchLister.list(repoPath: repoPath)
            })
            let prStore = PRStatusStore(
                executor: NoopCLIExecutor(),
                fetcherFor: { _ in nil },
                detectHost: { _ in nil },
                remoteBranchStore: remoteBranchStore
            )
            let stateBox = AppStateBox(AppState(
                repos: [
                    RepoEntry(
                        path: clone.path,
                        displayName: "clone",
                        worktrees: [WorktreeEntry(path: clone.path, branch: "main", state: .running)]
                    )
                ],
                selectedWorktreePath: nil
            ))
            let bridge = WorktreeMonitorBridge(
                appState: Binding(get: { stateBox.state }, set: { stateBox.state = $0 }),
                statsStore: statsStore,
                prStatusStore: prStore,
                remoteBranchStore: remoteBranchStore
            )
            return (statsStore, bridge)
        }

        await statsStore.performRepoFetchForTesting(
            repoPath: clone.path,
            worktrees: [(path: clone.path, branch: "main")]
        )
        try await waitUntil(timeout: 5.0) { compute.callCount(for: clone.path) == 1 && !statsStore.isInFlightForTesting(clone.path) }

        // Delayed FSEvent for the exact fetch above must NOT trigger a second compute.
        // Awaiting remoteBranchLister.invocations == 1 deterministically proves
        // `await store.handleOriginRefChange(...)` already completed inside the bridge Task.
        bridge.worktreeMonitorDidDetectOriginRefChange(WorktreeMonitor(), repoPath: clone.path)
        try await waitUntil(timeout: 5.0) { await remoteBranchLister.invocations(for: clone.path) == 1 }
        let inFlightAfterDuplicate = await MainActor.run { statsStore.isInFlightForTesting(clone.path) }
        #expect(!inFlightAfterDuplicate)
        #expect(compute.callCount(for: clone.path) == 1)

        // A later external origin ref update MUST still trigger a refresh.
        try "gamma\n".write(to: other.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        try await runGit(["commit", "-am", "third"], at: other)
        try await runGit(["push", "origin", "main"], at: other)
        try await runGit(["fetch", "origin"], at: clone)
        bridge.worktreeMonitorDidDetectOriginRefChange(WorktreeMonitor(), repoPath: clone.path)
        try await waitUntil(timeout: 5.0) { compute.callCount(for: clone.path) == 2 }
    }

    @Test func wiredSharedBranchStoreSkipsDuplicateOriginRefScanAfterRepoFetch() async throws {
        let root = try makeTempDir(prefix: "graftty-bridge-shared-fetch-dedup")
        defer { try? FileManager.default.removeItem(at: root) }
        let upstream = root.appendingPathComponent("upstream.git")
        let clone = root.appendingPathComponent("clone")
        let other = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: upstream, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        func runGit(_ args: [String], at dir: URL) async throws {
            _ = try await GitRunner.run(args: args, at: dir.path)
        }
        try await runGit(["init", "--bare", "-b", "main"], at: upstream)
        try await runGit(["init", "-b", "main"], at: other)
        try await runGit(["config", "user.name", "Test"], at: other)
        try await runGit(["config", "user.email", "test@test.com"], at: other)
        try "alpha\n".write(to: other.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        try await runGit(["add", "file.txt"], at: other)
        try await runGit(["commit", "-m", "init"], at: other)
        try await runGit(["remote", "add", "origin", upstream.path], at: other)
        try await runGit(["push", "-u", "origin", "main"], at: other)
        try await runGit(["clone", upstream.path, clone.path], at: root)
        try "beta\n".write(to: other.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        try await runGit(["commit", "-am", "second"], at: other)
        try await runGit(["push", "origin", "main"], at: other)

        let counter = CountingBridgeCLIExecutor()
        let (statsStore, remoteBranchStore, bridge) = await MainActor.run { () -> (WorktreeStatsStore, RemoteBranchStore, WorktreeMonitorBridge) in
            let remoteBranchStore = RemoteBranchStore(list: RemoteBranchStore.makeDefaultList(executor: counter))
            let statsStore = WorktreeStatsStore(
                fetch: { repoPath in
                    _ = try await GitRunner.run(args: ["fetch", "--no-tags", "--prune", "origin"], at: repoPath, using: counter)
                },
                executor: counter,
                remoteBranchStore: remoteBranchStore
            )
            statsStore.seedDefaultBranchForTesting("main", forRepo: clone.path)
            let prStore = PRStatusStore(
                executor: NoopCLIExecutor(),
                fetcherFor: { _ in nil },
                detectHost: { _ in nil },
                remoteBranchStore: remoteBranchStore
            )
            let stateBox = AppStateBox(AppState(
                repos: [
                    RepoEntry(
                        path: clone.path,
                        displayName: "clone",
                        worktrees: [WorktreeEntry(path: clone.path, branch: "main", state: .running)]
                    )
                ],
                selectedWorktreePath: nil
            ))
            let bridge = WorktreeMonitorBridge(
                appState: Binding(get: { stateBox.state }, set: { stateBox.state = $0 }),
                statsStore: statsStore,
                prStatusStore: prStore,
                remoteBranchStore: remoteBranchStore
            )
            return (statsStore, remoteBranchStore, bridge)
        }

        await statsStore.performRepoFetchForTesting(
            repoPath: clone.path,
            worktrees: [(path: clone.path, branch: "main")]
        )
        try await waitUntil(timeout: 5.0) {
            await MainActor.run {
                statsStore.stats[clone.path]?.behind == 1
                    && !statsStore.isInFlightForTesting(clone.path)
                    && remoteBranchStore.branchesByRepo[clone.path] != nil
            }
        }
        let forEachRefAfterFetch = counter.forEachRefCount
        #expect(forEachRefAfterFetch == 1)

        // Delayed FSEvent for the exact fetch above must skip both stats and
        // duplicate RemoteBranchStore for-each-ref scans.
        bridge.worktreeMonitorDidDetectOriginRefChange(WorktreeMonitor(), repoPath: clone.path)
        try await Task.sleep(for: .milliseconds(150))
        #expect(counter.forEachRefCount == forEachRefAfterFetch)

        // A subsequent external fetch alters the fingerprint and runs one fresh scan.
        try "gamma\n".write(to: other.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)
        try await runGit(["commit", "-am", "third"], at: other)
        try await runGit(["push", "origin", "main"], at: other)
        try await runGit(["fetch", "origin"], at: clone)
        bridge.worktreeMonitorDidDetectOriginRefChange(WorktreeMonitor(), repoPath: clone.path)
        try await waitUntil(timeout: 5.0) {
            await MainActor.run { statsStore.stats[clone.path]?.behind == 2 }
        }
        #expect(counter.forEachRefCount == forEachRefAfterFetch + 1)
    }

    @MainActor
    @Test("@spec PERF-1.43: When an origin-ref follow-up discovers the newly created pull request, the application shall skip subsequent retries for that branch.")
    func originRefChangeRetriesAfterCreateRace() async throws {
        let remoteBranchLister = RecordingRemoteBranchLister(results: [
            "/repo": .success(["plain"])
        ])
        let remoteBranchStore = RemoteBranchStore(list: { repoPath in
            try await remoteBranchLister.list(repoPath: repoPath)
        })
        let fetcher = SequencedPRFetcher(results: [
            nil,
            PRInfo(
                number: 42,
                title: "Feature",
                url: URL(string: "https://github.com/acme/repo/pull/42")!,
                state: .open,
                checks: .none,
                fetchedAt: Date()
            )
        ])
        let origin = HostingOrigin(
            provider: .github,
            host: "github.com",
            owner: "acme",
            repo: "repo"
        )
        let prStore = PRStatusStore(
            executor: NoopCLIExecutor(),
            fetcherFor: { _ in fetcher },
            detectHost: { _ in origin },
            remoteBranchStore: remoteBranchStore
        )
        let stateBox = AppStateBox(AppState(
            repos: [
                RepoEntry(
                    path: "/repo",
                    displayName: "repo",
                    worktrees: [WorktreeEntry(path: "/repo/wt", branch: "feature"),
                                WorktreeEntry(path: "/repo/plain", branch: "plain")]
                )
            ],
            selectedWorktreePath: nil
        ))
        // Mirror app launch: prStore needs `getRepos` set before it
        // can apply fetched snapshots to worktrees. Keep the ticker
        // passive so its immediate startup tick cannot consume the
        // sequenced fetcher's create-race result before the origin-ref
        // event under test drives the first refresh.
        prStore.start(
            ticker: ManualTicker(),
            getRepos: { stateBox.state.repos }
        )
        defer { prStore.stop() }
        let followUps = RecordedFollowUps()
        let bridge = WorktreeMonitorBridge(
            appState: Binding(
                get: { stateBox.state },
                set: { stateBox.state = $0 }
            ),
            statsStore: WorktreeStatsStore(compute: { _, _, _, _ in
                WorktreeStatsStore.ComputeResult(defaultBranch: "main", stats: nil)
            }, fetch: { _ in }),
            prStatusStore: prStore,
            remoteBranchStore: remoteBranchStore,
            originRefPRFollowUpScheduler: { _, work in
                Task { await followUps.append(work) }
            }
        )

        remoteBranchStore.refresh(repoPath: "/repo")
        try await waitUntil(timeout: 5) { remoteBranchStore.hasRemote(repoPath: "/repo", branch: "plain") }
        await remoteBranchLister.setBranches(["feature", "plain"], repoPath: "/repo")
        #expect(!remoteBranchStore.hasRemote(repoPath: "/repo", branch: "feature"))

        bridge.worktreeMonitorDidDetectOriginRefChange(
            WorktreeMonitor(),
            repoPath: "/repo"
        )

        // Phase 1: immediate path. The event scan sees a new feature ref,
        // the immediate refresh fetches nil → worktree marked absent,
        // and both follow-ups get recorded by the injected scheduler.
        try await waitUntil(timeout: 30.0) {
            await remoteBranchLister.invocations(for: "/repo") == 2
        }
        try await waitUntil(timeout: 30.0) {
            remoteBranchStore.hasRemote(repoPath: "/repo", branch: "feature")
        }
        try await waitUntil(timeout: 30.0) {
            prStore.absent.contains("/repo/wt")
        }
        try await waitUntil(timeout: 30.0) {
            await followUps.count == 2
        }
        #expect(await fetcher.invocations == 1)

        // Phase 2: drive the follow-ups deterministically. With
        // wall-clock removed from the test, only per-step MainActor
        // latency bounds each `waitUntil` — never a cumulative
        // sleep+hop budget that CI parallelism can blow past.
        await followUps.fireNext()
        try await waitUntil(timeout: 30.0) {
            prStore.infos["/repo/wt"]?.number == 42
        }
        #expect(await fetcher.invocations == 2)
        #expect(!prStore.absent.contains("/repo/wt"))

        let generation = prStore.generationForTesting("/repo")
        await followUps.fireNext()
        #expect(prStore.generationForTesting("/repo") == generation, "an unrelated branch without a PR must not keep the retry alive")
        #expect(await fetcher.invocations == 2)
        #expect(prStore.infos["/repo/wt"]?.number == 42)
        #expect(!prStore.absent.contains("/repo/wt"))
        #expect(stateBox.state.selectedWorktreePath == nil)
    }

    @MainActor
    @Test func noOpReconcileAndBranchEventsPreservePersistenceRevision() async throws {
        let repoPath = "/repo"
        let compute = RecordingStatsCompute()
        let stateBox = AppStateBox(AppState(
            repos: [
                RepoEntry(
                    path: repoPath,
                    displayName: "repo",
                    worktrees: [WorktreeEntry(path: repoPath, branch: "main", state: .running)]
                )
            ]
        ))
        let revisionBefore = stateBox.state.persistenceRevision
        let bridge = makeBridge(
            stateBox: stateBox,
            compute: compute,
            discoverWorktrees: { _ in [DiscoveredWorktree(path: repoPath, branch: "main")] }
        )
        bridge.worktreeMonitorDidDetectChange(WorktreeMonitor(), repoPath: repoPath)
        bridge.worktreeMonitorDidDetectBranchChange(WorktreeMonitor(), worktreePath: repoPath)
        try await waitUntil(timeout: 2.0) { compute.callCount(for: repoPath) == 1 }
        #expect(stateBox.state.persistenceRevision == revisionBefore, "no-op reconcile/branch tick must not bump persistenceRevision")
    }

    private func waitUntil(
        timeout: TimeInterval,
        condition: @MainActor @escaping () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        let succeeded = await condition()
        #expect(succeeded, "waitUntil timed out")
    }

    @MainActor
    private func makeBridge(
        stateBox: AppStateBox,
        compute: RecordingStatsCompute,
        statsStore: WorktreeStatsStore? = nil,
        discoverWorktrees: @escaping WorktreeMonitorBridge.DiscoverWorktrees = WorktreeMonitorBridge.defaultDiscoverWorktrees
    ) -> WorktreeMonitorBridge {
        let remoteBranchStore = RemoteBranchStore(list: { _ in RemoteBranchSnapshot() })
        let prStore = PRStatusStore(
            executor: NoopCLIExecutor(),
            fetcherFor: { _ in nil },
            detectHost: { _ in nil },
            remoteBranchStore: remoteBranchStore
        )
        return WorktreeMonitorBridge(
            appState: Binding(
                get: { stateBox.state },
                set: { stateBox.state = $0 }
            ),
            statsStore: statsStore ?? WorktreeStatsStore(compute: compute.function, fetch: { _ in }),
            prStatusStore: prStore,
            remoteBranchStore: remoteBranchStore,
            discoverWorktrees: discoverWorktrees
        )
    }
}

@MainActor
private final class AppStateBox {
    var state: AppState

    init(_ state: AppState) {
        self.state = state
    }
}

private actor RecordedFollowUps {
    private var pending: [@Sendable () async -> Void] = []

    var count: Int { pending.count }

    func append(_ work: @escaping @Sendable () async -> Void) {
        pending.append(work)
    }

    func fireNext() async {
        guard !pending.isEmpty else { return }
        let work = pending.removeFirst()
        await work()
    }
}

private actor SequencedPRFetcher: PRFetcher {
    private var results: [PRInfo?]
    private(set) var invocations = 0

    init(results: [PRInfo?]) {
        self.results = results
    }

    func fetch(
        origin: HostingOrigin,
        branchesOfInterest: Set<String>
    ) async throws -> RepoPRSnapshot {
        invocations += 1
        let next: PRInfo?
        if results.count > 1 {
            next = results.removeFirst()
        } else {
            next = results.first ?? nil
        }
        guard let pr = next else {
            return RepoPRSnapshot(prsByBranch: [:])
        }
        let branch = branchesOfInterest.contains("feature") ? "feature" : (branchesOfInterest.first ?? "feature")
        return RepoPRSnapshot(prsByBranch: [branch: pr])
    }
}

private actor RecordingRemoteBranchLister {
    private var results: [String: Result<Set<String>, Error>]
    private var counts: [String: Int] = [:]

    init(results: [String: Result<Set<String>, Error>]) {
        self.results = results
    }

    func setBranches(_ branches: Set<String>, repoPath: String) {
        results[repoPath] = .success(branches)
    }

    func list(repoPath: String) async throws -> RemoteBranchSnapshot {
        counts[repoPath, default: 0] += 1
        let branches = try results[repoPath]?.get() ?? []
        let tips = Dictionary(uniqueKeysWithValues: branches.map { ($0, "tip-\($0)") })
        return RemoteBranchSnapshot(remoteBranches: branches.map { BranchRef(name: $0, lastCommitDate: .distantPast) },
                                    localTips: tips, remoteTips: tips)
    }

    func invocations(for repoPath: String) -> Int {
        counts[repoPath, default: 0]
    }
}

private final class RecordingStatsCompute: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [String: Int] = [:]

    var calledPaths: Set<String> {
        lock.lock(); defer { lock.unlock() }
        return Set(calls.keys)
    }

    func callCount(for path: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return calls[path, default: 0]
    }

    var function: WorktreeStatsStore.ComputeFunction {
        { [weak self] worktreePath, _, _, _ in
            self?.record(worktreePath)
            return WorktreeStatsStore.ComputeResult(
                defaultBranch: "main",
                stats: WorktreeStats(ahead: 0, behind: 0, insertions: 0, deletions: 0)
            )
        }
    }

    private func record(_ path: String) {
        lock.lock(); defer { lock.unlock() }
        calls[path, default: 0] += 1
    }
}

private struct NoopCLIExecutor: CLIExecutor {
    func run(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        CLIOutput(stdout: "", stderr: "", exitCode: 0)
    }

    func capture(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        CLIOutput(stdout: "", stderr: "", exitCode: 0)
    }
}

private final class CountingBridgeCLIExecutor: CLIExecutor, @unchecked Sendable {
    private let underlying = CLIRunner()
    private let lock = NSLock()
    private var invocations: [[String]] = []

    var forEachRefCount: Int {
        lock.withLock { invocations.filter { $0.first == "for-each-ref" }.count }
    }

    func run(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await run(command: command, args: args, at: directory, timeout: nil)
    }

    func run(command: String, args: [String], at directory: String, timeout: Duration?) async throws -> CLIOutput {
        lock.withLock { invocations.append(Self.normalizedArgs(command: command, args: args)) }
        return try await underlying.run(command: command, args: args, at: directory, timeout: timeout)
    }

    func capture(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await capture(command: command, args: args, at: directory, timeout: nil)
    }

    func capture(command: String, args: [String], at directory: String, timeout: Duration?) async throws -> CLIOutput {
        lock.withLock { invocations.append(Self.normalizedArgs(command: command, args: args)) }
        return try await underlying.capture(command: command, args: args, at: directory, timeout: timeout)
    }

    private static func normalizedArgs(command: String, args: [String]) -> [String] {
        guard command == "git" else { return args }
        for prefix in [GitRunner.arguments([]), GitRunner.arguments([], allowSSH: true)] {
            if args.starts(with: prefix) { return Array(args.dropFirst(prefix.count)) }
        }
        return args
    }
}
