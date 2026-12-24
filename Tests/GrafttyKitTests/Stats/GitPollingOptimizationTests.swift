import Foundation
import Testing
@testable import GrafttyKit
import GrafttyKitTestSupport
import GrafttyTestSupport

@Suite("Git polling — shared ref reads, shallow stat, auto-tracking cadence, and Linux host", .serialized)
struct GitPollingOptimizationTests {
    private static let fixedNow = Date(timeIntervalSince1970: 1_000_000)

    @Test("""
    @spec DIVERGE-4.17: When determining whether a normal, linked, or bare repository is shallow, the application shall inspect its common Git directory's shallow file without spawning Git and shall immediately reflect shallow, deepen, and unshallow transitions.
    """)
    func shallowStatCoversLinkedBareAndTransitionsWithoutSubprocesses() async throws {
        let root = try makeTempDir(prefix: "graftty-shallow-transitions")
        defer { try? FileManager.default.removeItem(at: root) }

        // Build an upstream bare repository with 3 commits so depth=1 -> deepen=1 -> unshallow works.
        let upstream = root.appendingPathComponent("upstream.git")
        let seed = root.appendingPathComponent("seed")
        try FileManager.default.createDirectory(at: upstream, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: seed, withIntermediateDirectories: true)
        #expect(try shellInRepo("git init --bare -b main", at: upstream) == 0)
        #expect(try shellInRepo("git init -b main && printf '1\\n' > f.txt && git add f.txt && git commit -m c1 && printf '2\\n' >> f.txt && git commit -am c2 && printf '3\\n' >> f.txt && git commit -am c3 && git remote add origin \(upstream.path) && git push -u origin main", at: seed) == 0)

        // 1. Bare repository (non-shallow) + linked worktree off a bare repository.
        let bareClone = root.appendingPathComponent("bare-clone.git")
        #expect(try shellInRepo("git clone --bare file://\(upstream.path) \(bareClone.path)", at: root) == 0)
        #expect(GitdirResolver.resolveCommonGitDirectory(repoPath: bareClone.path) == CanonicalPath.canonicalize(bareClone.path))
        #expect(OriginMetadataInspector.isShallowRepository(repoPath: bareClone.path) == false)

        let bareWt = root.appendingPathComponent("bare-wt")
        #expect(try shellInRepo("git worktree add \(bareWt.path) main", at: bareClone) == 0)
        #expect(GitdirResolver.resolveCommonGitDirectory(repoPath: bareWt.path) == CanonicalPath.canonicalize(bareClone.path))
        #expect(OriginMetadataInspector.isShallowRepository(repoPath: bareWt.path) == false)

        // 2. Shallow bare repository + unshallow transition.
        let shallowBare = root.appendingPathComponent("shallow-bare.git")
        #expect(try shellInRepo("git clone --bare --depth=1 file://\(upstream.path) \(shallowBare.path)", at: root) == 0)
        #expect(OriginMetadataInspector.isShallowRepository(repoPath: shallowBare.path) == true)
        #expect(try shellInRepo("git fetch --unshallow", at: shallowBare) == 0)
        #expect(OriginMetadataInspector.isShallowRepository(repoPath: shallowBare.path) == false)

        // 3. Shallow normal repository + linked worktree: shallow -> deepen -> unshallow -> shallow.
        let shallowClone = root.appendingPathComponent("shallow-clone")
        #expect(try shellInRepo("git clone --depth=1 file://\(upstream.path) \(shallowClone.path)", at: root) == 0)
        let linkedWt = root.appendingPathComponent("linked-wt")
        #expect(try shellInRepo("git branch feature && git worktree add \(linkedWt.path) feature", at: shallowClone) == 0)
        #expect(OriginMetadataInspector.isShallowRepository(repoPath: shallowClone.path) == true)
        #expect(OriginMetadataInspector.isShallowRepository(repoPath: linkedWt.path) == true)

        // Deepen keeps shallow=true and bypasses GitCommitStatsCache so counts recalculate.
        let counter = OptCountingCLIExecutor()
        let monoClock = MutableBox(ContinuousClock.now)
        let repo = RepoEntry(
            path: shallowClone.path,
            displayName: "shallow",
            worktrees: [
                WorktreeEntry(path: shallowClone.path, branch: "main", state: .running),
                WorktreeEntry(path: linkedWt.path, branch: "feature", state: .running),
            ]
        )
        let (store, queue) = await MainActor.run { () -> (WorktreeStatsStore, ManualWorkQueue) in
            let store = WorktreeStatsStore(
                fetch: { _ in },
                backgroundProcessLimiter: BackgroundProcessLimiter(capacity: 4),
                now: { Self.fixedNow },
                executor: counter,
                monotonicNow: { monoClock.value }
            )
            let queue = ManualWorkQueue()
            store.dispatchWork = queue.enqueue
            store.start(ticker: ManualTicker(), getRepos: { [repo] })
            store.seedLastRepoFetchForTesting(Self.fixedNow, forRepo: shallowClone.path)
            return (store, queue)
        }
        defer { Task { @MainActor in store.stop() } }

        await store.pollTickForTesting(repos: [repo])
        await queue.runBatch()
        #expect(counter.shallowProbeCount == 0, "real repository must check shallow via stat without spawning git rev-parse --is-shallow-repository")

        let revListsBeforeDeepen = counter.commandCount("rev-list")
        #expect(try shellInRepo("git fetch --deepen=1 origin", at: shallowClone) == 0)
        #expect(OriginMetadataInspector.isShallowRepository(repoPath: shallowClone.path) == true)
        await store.pollTickForTesting(repos: [repo])
        await queue.runBatch()
        #expect(counter.commandCount("rev-list") > revListsBeforeDeepen, "shallow repo must bypass commit cache after deepen even when tips are unchanged")

        // Unshallow flips shallow -> false immediately and enables commit-cache reuse.
        #expect(try shellInRepo("git fetch --unshallow origin", at: shallowClone) == 0)
        #expect(OriginMetadataInspector.isShallowRepository(repoPath: shallowClone.path) == false)
        #expect(OriginMetadataInspector.isShallowRepository(repoPath: linkedWt.path) == false)
        await store.pollTickForTesting(repos: [repo])
        await queue.runBatch()
        let revListsAfterUnshallowPopulate = counter.commandCount("rev-list")

        await store.pollTickForTesting(repos: [repo])
        await queue.runBatch()
        #expect(counter.commandCount("rev-list") == revListsAfterUnshallowPopulate, "unshallowed repo must reuse commit stats cache")
        #expect(counter.shallowProbeCount == 0)

        // Transitioning back to shallow immediately disables commit-cache reuse.
        let headOid = try await GitRunner.run(args: ["rev-parse", "HEAD"], at: shallowClone.path)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try "\(headOid)\n".write(
            to: shallowClone.appendingPathComponent(".git/shallow"),
            atomically: true,
            encoding: .utf8
        )
        #expect(OriginMetadataInspector.isShallowRepository(repoPath: shallowClone.path) == true)
        monoClock.withValue { $0 = $0.advanced(by: .seconds(20)) } // expire repoRefs so new batch reads shallow state
        await store.pollTickForTesting(repos: [repo])
        await queue.runBatch()
        #expect(counter.commandCount("rev-list") > revListsAfterUnshallowPopulate, "normal->shallow transition must immediately bypass cached counts")

        // Missing/fake path or broken linked `.git` pointer returns nil so callers fall back to Git cleanly.
        #expect(OriginMetadataInspector.isShallowRepository(repoPath: "/nonexistent-graftty-repo-path") == nil)
        let brokenWt = root.appendingPathComponent("broken-wt")
        try FileManager.default.createDirectory(at: brokenWt, withIntermediateDirectories: true)
        try "gitdir: \(root.appendingPathComponent("missing-gitdir").path)\n".write(
            to: brokenWt.appendingPathComponent(".git"),
            atomically: true,
            encoding: .utf8
        )
        #expect(OriginMetadataInspector.isShallowRepository(repoPath: brokenWt.path) == nil)
    }

    @Test("""
    @spec DIVERGE-4.16: When RemoteBranchStore already holds a fresh ref snapshot captured at or after the repository's last invalidation, WorktreeStatsStore and GitAutoTracking shall reuse it without spawning a duplicate ref scan; when refs are invalidated or a shared scan fails transiently, WorktreeStatsStore shall run a fresh scan or preserve last-known stats without resurrecting a cleared repository.
    """)
    func sharedRefReadHonorsFreshnessGenerationErrorsAndConcurrentUpdates() async throws {
        let (root, clone, other) = try makeClonedRepoWithPeer()
        defer { try? FileManager.default.removeItem(at: root) }

        let wtDir = root.appendingPathComponent("agent-1")
        #expect(try shellInRepo("git branch agent-1 && git worktree add \(wtDir.path) agent-1", at: clone) == 0)

        let repo = RepoEntry(
            path: clone.path,
            displayName: "shared",
            worktrees: [
                WorktreeEntry(path: clone.path, branch: "main", state: .running),
                WorktreeEntry(path: wtDir.path, branch: "agent-1", state: .running),
            ]
        )

        let counter = OptCountingCLIExecutor()
        let wallClock = MutableBox(Self.fixedNow)
        let monoClock = MutableBox(ContinuousClock.now)

        let (branchStore, branchQueue, statsStore, statsQueue) = await MainActor.run { () -> (RemoteBranchStore, ManualWorkQueue, WorktreeStatsStore, ManualWorkQueue) in
            let limiter = BackgroundProcessLimiter(capacity: 4)
            let branchStore = RemoteBranchStore(
                list: RemoteBranchStore.makeDefaultList(executor: counter),
                backgroundProcessLimiter: limiter,
                now: { wallClock.value },
                monotonicNow: { monoClock.value }
            )
            let branchQueue = ManualWorkQueue()
            branchStore.dispatchWork = branchQueue.enqueue

            let statsStore = WorktreeStatsStore(
                fetch: { repoPath in
                    _ = try await GitRunner.run(args: ["fetch", "--no-tags", "--prune", "origin"], at: repoPath, using: counter)
                },
                backgroundProcessLimiter: limiter,
                now: { wallClock.value },
                executor: counter,
                remoteBranchStore: branchStore,
                monotonicNow: { monoClock.value }
            )
            let statsQueue = ManualWorkQueue()
            statsStore.dispatchWork = statsQueue.enqueue
            statsStore.start(ticker: ManualTicker(), getRepos: { [repo] })
            statsStore.seedLastRepoFetchForTesting(wallClock.value, forRepo: clone.path)
            return (branchStore, branchQueue, statsStore, statsQueue)
        }
        defer { Task { @MainActor in statsStore.stop() } }

        // 1. RemoteBranchStore scans at t=0; WorktreeStatsStore poll at t=5 reuses it with 0 extra for-each-ref.
        await MainActor.run { branchStore.refresh(repoPath: clone.path) }
        await branchQueue.runBatch()
        #expect(counter.commandCount("for-each-ref") == 1)

        monoClock.withValue { $0 = $0.advanced(by: .seconds(5)) }
        await statsStore.pollTickForTesting(repos: [repo])
        await statsQueue.runBatch()
        #expect(counter.commandCount("for-each-ref") == 1, "WorktreeStatsStore must reuse RemoteBranchStore's fresh snapshot")
        #expect(counter.shallowProbeCount == 0)
        #expect(await MainActor.run { statsStore.stats[clone.path]?.behind } == 0)

        // 2. Concurrent ref update + invalidation: an upstream commit + fetch advances origin/main.
        //    WorktreeStatsStore must NOT reuse the pre-fetch RemoteBranchStore snapshot;
        //    it runs ONE fresh scan that updates BOTH WorktreeStatsStore and RemoteBranchStore.
        #expect(try shellInRepo("printf 'next\\n' >> file.txt && git commit -am next && git push origin main", at: other) == 0)
        monoClock.withValue { $0 = $0.advanced(by: .seconds(5)) }
        await statsStore.performRepoFetchForTesting(
            repoPath: clone.path,
            worktrees: repo.worktrees.map { (path: $0.path, branch: $0.branch) }
        )
        await statsQueue.runBatch()
        #expect(counter.commandCount("for-each-ref") == 2, "post-fetch must run exactly one shared for-each-ref")
        #expect(await MainActor.run { statsStore.stats[clone.path]?.behind } == 1)
        let disposition = await statsStore.handleOriginRefChange(
            repoPath: clone.path,
            worktrees: repo.worktrees.map { (path: $0.path, branch: $0.branch) }
        )
        if case .reusedFetch(let completedAt) = disposition {
            #expect(await MainActor.run {
                branchStore.freshSnapshot(forRepo: clone.path, minStartedAt: completedAt, maxAge: .seconds(15)) != nil
            })
        } else {
            Issue.record("Expected .reusedFetch disposition after matching fetch, got \(disposition)")
        }

        // 3. Transient failure during shared for-each-ref preserves last-known stats (DIVERGE-4.9)
        //    and does not advance RemoteBranchStore freshness.
        counter.failForEachRefOnce = true
        monoClock.withValue { $0 = $0.advanced(by: .seconds(20)) }
        await MainActor.run { statsStore.refresh(worktreePath: clone.path, repoPath: clone.path, branch: "main") }
        await statsQueue.runBatch()
        #expect(await MainActor.run { statsStore.stats[clone.path]?.behind } == 1, "transient for-each-ref error must preserve last-known stats")

        // Next refresh retries cleanly and succeeds.
        monoClock.withValue { $0 = $0.advanced(by: .seconds(1)) }
        await MainActor.run { statsStore.refresh(worktreePath: clone.path, repoPath: clone.path, branch: "main") }
        await statsQueue.runBatch()
        #expect(await MainActor.run { statsStore.stats[clone.path]?.behind } == 1)

        // 4. Generation safety: clearing both stores while a shared for-each-ref is suspended
        //    must not resurrect RemoteBranchStore's snapshot when the suspended read finishes.
        let gate = BlockingForEachRefExecutor()
        let (gatedBranch, gatedStats, gatedQueue) = await MainActor.run { () -> (RemoteBranchStore, WorktreeStatsStore, ManualWorkQueue) in
            let gatedLimiter = BackgroundProcessLimiter(capacity: 4)
            let b = RemoteBranchStore(
                list: RemoteBranchStore.makeDefaultList(executor: gate),
                backgroundProcessLimiter: gatedLimiter
            )
            let s = WorktreeStatsStore(
                fetch: { _ in },
                backgroundProcessLimiter: gatedLimiter,
                executor: gate,
                remoteBranchStore: b
            )
            let q = ManualWorkQueue()
            s.dispatchWork = q.enqueue
            s.seedDefaultBranchForTesting("main", forRepo: clone.path)
            return (b, s, q)
        }
        await MainActor.run { gatedStats.refresh(worktreePath: clone.path, repoPath: clone.path, branch: "main") }
        let runTask = Task { await gatedQueue.runBatch() }
        try await waitUntilOpt { gate.isBlocked }
        await MainActor.run {
            gatedBranch.clear(repoPath: clone.path)
            gatedStats.clearRepo(repoPath: clone.path)
        }
        gate.release()
        await runTask.value
        #expect(await MainActor.run { gatedBranch.branchesByRepo[clone.path] } == nil, "cleared RemoteBranchStore must not be resurrected by an in-flight shared scan")
    }

    @Test("""
    @spec GIT-6.14: While auto-tracking is enabled, recurring polling ticks shall check each repository on a 30-second fallback cadence using the cached origin default branch while event-driven ref changes and fetches continue triggering immediate checks.
    """)
    func autoTrackingUses30sPollingCadenceAndSharesCachedDefaultBranch() async throws {
        let (root, clone, other) = try makeClonedRepoWithPeer()
        defer { try? FileManager.default.removeItem(at: root) }

        let roleDir = root.appendingPathComponent("role")
        #expect(try shellInRepo("git branch role && git worktree add \(roleDir.path) role", at: clone) == 0)

        var mainWt = WorktreeEntry(path: clone.path, branch: "main", state: .running)
        mainWt.autoTrackEnabled = true
        var roleWt = WorktreeEntry(path: roleDir.path, branch: "role", state: .running)
        roleWt.isPinned = true
        roleWt.autoTrackEnabled = true
        let repo = RepoEntry(path: clone.path, displayName: "auto", worktrees: [mainWt, roleWt])

        let counter = OptCountingCLIExecutor()
        let wallClock = MutableBox(Self.fixedNow)
        let monoClock = MutableBox(ContinuousClock.now)

        let (branchStore, branchQueue, statsStore, statsQueue) = await MainActor.run { () -> (RemoteBranchStore, ManualWorkQueue, WorktreeStatsStore, ManualWorkQueue) in
            let limiter = BackgroundProcessLimiter(capacity: 4)
            let b = RemoteBranchStore(
                list: RemoteBranchStore.makeDefaultList(executor: counter),
                backgroundProcessLimiter: limiter,
                now: { wallClock.value },
                monotonicNow: { monoClock.value }
            )
            let bq = ManualWorkQueue()
            b.dispatchWork = bq.enqueue
            let s = WorktreeStatsStore(
                fetch: { repoPath in
                    _ = try await GitRunner.run(args: ["fetch", "--no-tags", "--prune", "origin"], at: repoPath, using: counter)
                },
                backgroundProcessLimiter: limiter,
                now: { wallClock.value },
                executor: counter,
                remoteBranchStore: b,
                monotonicNow: { monoClock.value }
            )
            let sq = ManualWorkQueue()
            s.dispatchWork = sq.enqueue
            s.start(ticker: ManualTicker(), getRepos: { [repo] })
            s.seedLastRepoFetchForTesting(wallClock.value, forRepo: clone.path)
            return (b, bq, s, sq)
        }
        defer { Task { @MainActor in statsStore.stop() } }

        // Seed RemoteBranchStore and run initial poll tick (first auto-tracking tick fires immediately).
        await MainActor.run { branchStore.refresh(repoPath: clone.path) }
        await branchQueue.runBatch()
        await statsStore.pollTickForTesting(repos: [repo])
        await statsQueue.runBatch()
        await statsStore.waitForAutoTrackingForTesting(repoPath: clone.path)
        await statsQueue.runBatch()

        let symbolicAfterFirst = counter.commandCount("symbolic-ref")
        let revParseAfterFirst = counter.commandCount("rev-parse")
        #expect(symbolicAfterFirst == 1, "default branch resolves once and is shared with auto-tracking")

        // 5 ticks at 5s intervals (t=5..25s) must NOT re-trigger auto-tracking polling or symbolic-ref.
        for _ in 0..<5 {
            wallClock.withValue { $0.addTimeInterval(5) }
            monoClock.withValue { $0 = $0.advanced(by: .seconds(5)) }
            await statsStore.pollTickForTesting(repos: [repo])
            await statsQueue.runBatch()
        }
        await statsStore.waitForAutoTrackingForTesting(repoPath: clone.path)
        #expect(counter.commandCount("symbolic-ref") == symbolicAfterFirst, "auto-tracking must reuse cached default branch")
        #expect(counter.commandCount("rev-parse") == revParseAfterFirst, "auto-tracking must not poll every 5s")

        // Event-driven fetch at t=30s triggers auto-tracking immediately and pulls the new upstream commit,
        // then reads post-pull tips directly from Git to merge into the pinned role worktree.
        #expect(try shellInRepo("printf 'upstream-auto\\n' >> file.txt && git commit -am upstream-auto && git push origin main", at: other) == 0)
        wallClock.withValue { $0.addTimeInterval(5) }
        monoClock.withValue { $0 = $0.advanced(by: .seconds(5)) }
        await statsStore.performRepoFetchForTesting(
            repoPath: clone.path,
            worktrees: repo.worktrees.map { (path: $0.path, branch: $0.branch) }
        )
        await statsQueue.runBatch()
        try await waitUntilOpt {
            let roleHead = (try? await GitRunner.run(args: ["log", "-1", "--format=%s"], at: roleDir.path)) ?? ""
            return roleHead.contains("upstream-auto")
        }
        await statsStore.waitForAutoTrackingForTesting(repoPath: clone.path)
        #expect(counter.commandCount("symbolic-ref") == symbolicAfterFirst, "post-fetch auto-tracking must keep reusing cached default branch")
    }

    @Test("""
    @spec PERF-1.68: When the headless host refreshes a non-shallow repository, it shall reuse the combined remote-branch ref snapshot and commit-derived stats cache across unchanged tips instead of probing each worktree's upstream ref or recounting unchanged commits.
    """)
    func headlessHostReusesBranchSnapshotAndCommitCache() async throws {
        let (root, clone, other) = try makeClonedRepoWithPeer()
        defer { try? FileManager.default.removeItem(at: root) }

        let wtDir = root.appendingPathComponent("feature")
        #expect(try shellInRepo("git branch feature && git worktree add \(wtDir.path) feature && git push -u origin feature", at: clone) == 0)

        let counter = OptCountingCLIExecutor()
        let monoClock = MutableBox(ContinuousClock.now)
        let config = HostConfiguration(
            stateDirectory: root.appendingPathComponent(".state"),
            runtimeDirectory: root.appendingPathComponent(".run"),
            zmxExecutable: URL(fileURLWithPath: "/bin/true")
        )
        let runtime = try await MainActor.run {
            try HeadlessHostRuntime(
                configuration: config,
                terminals: OptNoopTerminals(),
                initialState: AppState(),
                gitExecutor: counter,
                monotonicNow: { monoClock.value }
            )
        }
        let repo = try await runtime.registerRepository(clone.path)
        counter.reset()

        // First refresh computes initial stats using the combined for-each-ref snapshot (0 show-ref).
        try await runtime.refreshRepository(repo.path)
        #expect(counter.commandCount("show-ref") == 0)
        #expect(counter.commandCount("for-each-ref") == 1)
        let revListsAfterFirst = counter.commandCount("rev-list")
        let diffsAfterFirst = counter.commandCount("diff")
        #expect(revListsAfterFirst == 3) // 1 for main + 2 for feature (has origin/feature)
        #expect(diffsAfterFirst == 3)

        // Second refresh 15s later with unchanged tips reuses commit stats cache (0 rev-list, 0 diff, 0 show-ref).
        monoClock.withValue { $0 = $0.advanced(by: .seconds(15)) }
        try await runtime.refreshRepository(repo.path)
        #expect(counter.commandCount("show-ref") == 0)
        #expect(counter.commandCount("rev-list") == revListsAfterFirst)
        #expect(counter.commandCount("diff") == diffsAfterFirst)

        // After an upstream commit + fetch, tips move so stats recount accurately.
        #expect(try shellInRepo("printf 'up\\n' >> file.txt && git commit -am up && git push origin main", at: other) == 0)
        #expect(try shellInRepo("git fetch origin", at: clone) == 0)
        monoClock.withValue { $0 = $0.advanced(by: .seconds(15)) }
        try await runtime.refreshRepository(repo.path)
        #expect(await MainActor.run { runtime.worktreeStats[repo.path]?.behind } == 1)
        #expect(counter.commandCount("rev-list") > revListsAfterFirst)

        // Shallow headless repository must bypass commit-stats caching so deepen recounts.
        let shallowRoot = try makeTempDir(prefix: "graftty-linux-shallow")
        defer { try? FileManager.default.removeItem(at: shallowRoot) }
        let shallowUpstream = shallowRoot.appendingPathComponent("up.git")
        let shallowSeed = shallowRoot.appendingPathComponent("seed")
        try FileManager.default.createDirectory(at: shallowUpstream, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: shallowSeed, withIntermediateDirectories: true)
        #expect(try shellInRepo("git init --bare -b main", at: shallowUpstream) == 0)
        #expect(try shellInRepo("git init -b main && printf '1\\n' > f.txt && git add f.txt && git commit -m c1 && printf '2\\n' >> f.txt && git commit -am c2 && git remote add origin \(shallowUpstream.path) && git push -u origin main", at: shallowSeed) == 0)
        let shallowClone = shallowRoot.appendingPathComponent("clone")
        #expect(try shellInRepo("git clone --depth=1 file://\(shallowUpstream.path) \(shallowClone.path)", at: shallowRoot) == 0)
        let shallowCounter = OptCountingCLIExecutor()
        let shallowRuntime = try await MainActor.run {
            try HeadlessHostRuntime(
                configuration: HostConfiguration(
                    stateDirectory: shallowRoot.appendingPathComponent(".state"),
                    runtimeDirectory: shallowRoot.appendingPathComponent(".run"),
                    zmxExecutable: URL(fileURLWithPath: "/bin/true")
                ),
                terminals: OptNoopTerminals(),
                initialState: AppState(),
                gitExecutor: shallowCounter
            )
        }
        let shallowRepo = try await shallowRuntime.registerRepository(shallowClone.path)
        shallowCounter.reset()
        try await shallowRuntime.refreshRepository(shallowRepo.path)
        let revListsFirstShallow = shallowCounter.commandCount("rev-list")
        try await shallowRuntime.refreshRepository(shallowRepo.path)
        #expect(shallowCounter.commandCount("rev-list") == revListsFirstShallow * 2, "shallow headless repo must bypass commit stats cache")
    }

    @Test("""
    @spec PERF-1.101: When one worktree's index changes, the headless host shall recompute only that worktree's status instead of rescanning every worktree and ref in its repository.
    """)
    func headlessHostRefreshesOnlyTheChangedWorktree() async throws {
        let host = try await maintainedHost(worktrees: ["a", "b", "c"], running: [])
        defer { try? FileManager.default.removeItem(at: host.root) }
        await host.maintenance.runPass(iteration: 0)
        #expect(host.counter.worktreeStatusCount == 4)
        host.counter.reset()

        let changed = host.root.appendingPathComponent("b")
        try "dirty\n".write(to: changed.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        await host.maintenance.worktreeContentChanged(changed.path)
        await host.maintenance.runPass(iteration: 1)

        #expect(host.counter.worktreeStatusCount == 1)
        #expect(host.counter.commandCount("worktree") == 0)
        #expect(host.counter.commandCount("for-each-ref") == 0)
        #expect(await host.runtime.worktreeStats[changed.path]?.hasUncommittedChanges == true)

        // Nothing is pending afterwards, and repository events still rescan everything.
        host.counter.reset()
        await host.maintenance.runPass(iteration: 2)
        #expect(host.counter.worktreeStatusCount == 0)
        await host.maintenance.repositoryChanged(host.repo)
        await host.maintenance.runPass(iteration: 3)
        #expect(host.counter.worktreeStatusCount == 4)
    }

    @Test("""
    @spec PERF-1.102: While no repository change is reported or found, the headless host shall sweep refs and running worktrees about every fifteen seconds and closed worktrees about every two minutes, and it shall refresh a worktree once when it closes.
    """)
    func headlessHostSweepsClosedWorktreesLessOften() async throws {
        let host = try await maintainedHost(worktrees: ["a", "b", "c"], running: ["a"])
        defer { try? FileManager.default.removeItem(at: host.root) }
        await host.maintenance.runPass(iteration: 0)
        host.counter.reset()
        await host.maintenance.runPass(iteration: 15)
        #expect(host.counter.worktreeStatusCount == 1)
        #expect(host.counter.commandCount("worktree") == 1)
        #expect(host.counter.commandCount("for-each-ref") == 1)
        host.counter.reset()
        await host.maintenance.runPass(iteration: 120)
        #expect(host.counter.worktreeStatusCount == 4)
    }

    /// The monitor cannot see refs in every kind of repository, such as a bare one.
    @Test func sweepRescansClosedWorktreesWhoseRefsMoved() async throws {
        let host = try await maintainedHost(worktrees: ["a", "b"], running: ["a"])
        defer { try? FileManager.default.removeItem(at: host.root) }
        await host.maintenance.runPass(iteration: 0)
        host.counter.reset()
        let closed = host.root.appendingPathComponent("b")
        try #require(try shellInRepo("git commit --allow-empty -m local", at: closed) == 0)
        await host.maintenance.runPass(iteration: 15)
        #expect(host.counter.worktreeStatusCount == 2)
        #expect(await host.runtime.worktreeStats[closed.path]?.ahead == 1)

        host.counter.reset()
        try #require(try shellInRepo("git update-ref refs/remotes/origin/main b", at: closed) == 0)
        await host.maintenance.runPass(iteration: 30)
        #expect(host.counter.worktreeStatusCount == 3)
        #expect(await host.runtime.worktreeStats[closed.path]?.ahead == 0)
        #expect(await host.runtime.worktreeStats[host.repo]?.behind == 1)
    }

    @Test func closingAWorktreeRefreshesItOnce() async throws {
        let host = try await maintainedHost(worktrees: ["a"], running: ["a"])
        defer { try? FileManager.default.removeItem(at: host.root) }
        await host.maintenance.runPass(iteration: 0)
        host.counter.reset()
        let path = host.root.appendingPathComponent("a").path
        try "dirty\n".write(toFile: path + "/new.txt", atomically: true, encoding: .utf8)
        try await MainActor.run {
            let index = try #require(host.runtime.state.indices(forWorktreePath: path))
            host.runtime.state.repos[index.repo].worktrees[index.worktree].state = .closed
        }
        await host.maintenance.runPass(iteration: 1)
        #expect(host.counter.worktreeStatusCount == 1)
        #expect(await host.runtime.worktreeStats[path]?.hasUncommittedChanges == true)
        host.counter.reset()
        await host.maintenance.runPass(iteration: 2)
        #expect(host.counter.worktreeStatusCount == 0)
    }

    @Test func busyWorktreeKeepsItsPendingRefresh() async throws {
        let host = try await maintainedHost(worktrees: ["a"], running: [])
        defer { try? FileManager.default.removeItem(at: host.root) }
        await host.maintenance.runPass(iteration: 0)
        host.counter.reset()
        let path = host.root.appendingPathComponent("a").path
        await MainActor.run { _ = host.runtime.busyPaths.insert(path) }
        await host.maintenance.worktreeContentChanged(path)
        await host.maintenance.runPass(iteration: 1)
        #expect(host.counter.worktreeStatusCount == 0)
        await MainActor.run { _ = host.runtime.busyPaths.remove(path) }
        await host.maintenance.runPass(iteration: 2)
        #expect(host.counter.worktreeStatusCount == 1)
    }

    private struct MaintainedHost {
        let root: URL
        let repo: String
        let runtime: HeadlessHostRuntime
        let maintenance: HostMaintenance
        let counter: OptCountingCLIExecutor
    }

    @MainActor
    private func maintainedHost(worktrees: [String], running: Set<String>) async throws -> MaintainedHost {
        let (cloneRoot, clone, _) = try makeClonedRepo(defaultBranch: "main")
        let root = URL(fileURLWithPath: CanonicalPath.canonicalize(cloneRoot.path))
        for name in worktrees {
            try #require(try shellInRepo("git worktree add -b \(name) \(root.path)/\(name)", at: clone) == 0)
        }
        let counter = OptCountingCLIExecutor()
        let runtime = try HeadlessHostRuntime(
            configuration: HostConfiguration(stateDirectory: root.appendingPathComponent(".state"),
                runtimeDirectory: root.appendingPathComponent(".run"), zmxExecutable: URL(fileURLWithPath: "/bin/true")),
            terminals: OptNoopTerminals(), initialState: AppState(), gitExecutor: counter)
        let repo = try await runtime.registerRepository(clone.path)
        for index in runtime.state.repos[0].worktrees.indices
        where running.contains(URL(fileURLWithPath: runtime.state.repos[0].worktrees[index].path).lastPathComponent) {
            runtime.state.repos[0].worktrees[index].state = .running
        }
        counter.reset()
        let maintenance = HostMaintenance(runtime: runtime,
            handoff: AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention")))
        // The tests report changes themselves. A late file event would add a scan.
        maintenance.monitor.delegate = nil
        return MaintainedHost(root: root, repo: repo.path, runtime: runtime, maintenance: maintenance, counter: counter)
    }

    private func makeClonedRepoWithPeer() throws -> (root: URL, clone: URL, other: URL) {
        let (root, clone, upstream) = try makeClonedRepo(defaultBranch: "main")
        let other = root.appendingPathComponent("other")
        #expect(try shellInRepo("git clone \(upstream.path) \(other.path)", at: root) == 0)
        return (root, clone, other)
    }
}

private func waitUntilOpt(
    timeout: TimeInterval = 5.0,
    condition: @escaping @Sendable () async -> Bool
) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await condition(), "waitUntilOpt timed out")
}

private final class OptCountingCLIExecutor: CLIExecutor, @unchecked Sendable {
    private let underlying = CLIRunner()
    private let lock = NSLock()
    private var invocations: [[String]] = []
    private var _failForEachRefOnce = false

    var failForEachRefOnce: Bool {
        get { lock.withLock { _failForEachRefOnce } }
        set { lock.withLock { _failForEachRefOnce = newValue } }
    }

    var shallowProbeCount: Int {
        lock.withLock {
            invocations.filter { $0.first == "rev-parse" && $0.contains("--is-shallow-repository") }.count
        }
    }

    /// Status runs start with options, so `commandCount` never matches them.
    var worktreeStatusCount: Int {
        lock.withLock { invocations.filter { $0 == expectedWorktreeStatusArguments }.count }
    }

    func commandCount(_ name: String) -> Int {
        lock.withLock { invocations.filter { $0.first == name }.count }
    }

    func reset() {
        lock.withLock { invocations.removeAll() }
    }

    func run(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await run(command: command, args: args, at: directory, timeout: nil)
    }

    func run(command: String, args: [String], at directory: String, timeout: Duration?) async throws -> CLIOutput {
        let subcommand = gitCommandArguments(args)
        let shouldFail: Bool = lock.withLock {
            invocations.append(subcommand)
            if subcommand.first == "for-each-ref", _failForEachRefOnce {
                _failForEachRefOnce = false
                return true
            }
            return false
        }
        if shouldFail {
            throw CLIError.timedOut(command: command, seconds: 20)
        }
        return try await underlying.run(command: command, args: args, at: directory, timeout: timeout)
    }

    func capture(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await capture(command: command, args: args, at: directory, timeout: nil)
    }

    func capture(command: String, args: [String], at directory: String, timeout: Duration?) async throws -> CLIOutput {
        lock.withLock { invocations.append(gitCommandArguments(args)) }
        return try await underlying.capture(command: command, args: args, at: directory, timeout: timeout)
    }
}

private final class BlockingForEachRefExecutor: CLIExecutor, @unchecked Sendable {
    private let underlying = CLIRunner()
    private let lock = NSLock()
    private var blocked = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    var isBlocked: Bool { lock.withLock { blocked } }

    func release() {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
            released = true
            let c = continuation
            continuation = nil
            return c
        }
        cont?.resume()
    }

    func run(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await run(command: command, args: args, at: directory, timeout: nil)
    }

    func run(command: String, args: [String], at directory: String, timeout: Duration?) async throws -> CLIOutput {
        if gitCommandArguments(args).first == "for-each-ref" {
            await withCheckedContinuation { cont in
                let already: Bool = lock.withLock {
                    blocked = true
                    if released { return true }
                    continuation = cont
                    return false
                }
                if already { cont.resume() }
            }
        }
        return try await underlying.run(command: command, args: args, at: directory, timeout: timeout)
    }

    func capture(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await capture(command: command, args: args, at: directory, timeout: nil)
    }

    func capture(command: String, args: [String], at directory: String, timeout: Duration?) async throws -> CLIOutput {
        try await underlying.capture(command: command, args: args, at: directory, timeout: timeout)
    }
}

@MainActor
private final class OptNoopTerminals: HostTerminalDriver {
    func sessions() async throws -> Set<String> { [] }
    func start(_ configuration: ZmxSpawnConfiguration) async throws {}
    func kill(_ session: String) async throws {}
    func send(_ text: String, to session: String) async throws {}
    func show(_ session: String, lines: Int) async throws -> String { "" }
    func detachAll() {}
}
