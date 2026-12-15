import Foundation
import Testing
@testable import GrafttyKit
import GrafttyKitTestSupport
import GrafttyTestSupport

@Suite("""
WorktreeStatsStore — default-branch caching and invalidation

@spec DIVERGE-2.4: The application shall cache each repository's resolved origin default branch result (including a confirmed absence) for the duration of the session, invalidate that cache when origin configuration or default-branch refs change, and treat transient Git errors as retryable rather than caching absence.
""", .serialized)
struct WorktreeStatsStoreDefaultBranchCacheTests {
    private static let fixedNow = Date(timeIntervalSince1970: 1_000_000)

    @Test func localOnlyRepoDoesNotRepeatDefaultBranchResolution() async throws {
        let dir = try makeTempDir(prefix: "graftty-no-origin")
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try shellInRepo("git init -b main && printf 'hello\\n' > a.txt && git add a.txt && git commit -m init", at: dir) == 0)

        let counter = CountingCLIExecutor()
        let clock = MutableBox(Self.fixedNow)
        let repo = RepoEntry(
            path: dir.path,
            displayName: "local-only",
            worktrees: [WorktreeEntry(path: dir.path, branch: "main", state: .running)]
        )
        let (store, queue) = await MainActor.run { () -> (WorktreeStatsStore, ManualWorkQueue) in
            let store = WorktreeStatsStore(
                fetch: { repoPath in
                    _ = try await GitRunner.run(args: ["fetch", "--no-tags", "--prune", "origin"], at: repoPath, using: counter)
                },
                now: { clock.value },
                executor: counter
            )
            let queue = ManualWorkQueue()
            store.dispatchWork = queue.enqueue
            store.start(ticker: ManualTicker(), getRepos: { [repo] })
            return (store, queue)
        }
        defer { Task { @MainActor in store.stop() } }

        #expect(await MainActor.run { store.cachedDefaultBranchForTesting(dir.path) } == nil, "before resolution the cache must be unknown")

        await MainActor.run { store.refresh(worktreePath: dir.path, repoPath: dir.path, branch: "main") }
        await queue.runBatch()
        let afterInitial = counter.count
        #expect(await MainActor.run { store.cachedDefaultBranchForTesting(dir.path) } == .absent, "confirmed absence must be cached distinctly from unknown")

        await MainActor.run { store.seedLastRepoFetchForTesting(clock.value, forRepo: dir.path) }
        for _ in 0..<6 {
            await store.pollTickForTesting(repos: [repo])
            await queue.runBatch()
        }
        let afterPolls = counter.count
        for _ in 0..<2 {
            clock.withValue { $0.addTimeInterval(35) }
            await store.pollTickForTesting(repos: [repo])
            await queue.runBatch()
            await queue.runBatch()
        }
        let total = counter.count

        #expect(afterInitial == 4)
        #expect(afterPolls == afterInitial, "poll ticks must reuse cached absence without re-running git")
        #expect(total == afterInitial, "fetch ticks must reuse cached absence without re-running git")
    }

    @Test func localDefaultHintWorktreeReusesCachedOriginAbsence() async throws {
        let root = try makeTempDir(prefix: "graftty-local-hint")
        defer { try? FileManager.default.removeItem(at: root) }
        let repoDir = root.appendingPathComponent("repo")
        let roleDir = root.appendingPathComponent("role")
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        #expect(try shellInRepo("git init -b trunk && printf 'a\\n' > a.txt && git add a.txt && git commit -m init", at: repoDir) == 0)
        #expect(try shellInRepo("git branch role && git worktree add \(roleDir.path) role", at: repoDir) == 0)
        #expect(try shellInRepo("printf 'b\\n' >> a.txt && git add a.txt && git commit -m ahead", at: roleDir) == 0)

        let counter = CountingCLIExecutor()
        var roleWt = WorktreeEntry(path: roleDir.path, branch: "role", state: .running)
        roleWt.isPinned = true
        roleWt.autoTrackEnabled = true
        var mutableRepo = RepoEntry(
            path: repoDir.path,
            displayName: "local-hint",
            worktrees: [WorktreeEntry(path: repoDir.path, branch: "trunk", state: .closed), roleWt]
        )
        mutableRepo.defaultBranchHint = "trunk"
        let repo = mutableRepo
        let (store, queue) = await MainActor.run { () -> (WorktreeStatsStore, ManualWorkQueue) in
            let store = WorktreeStatsStore(fetch: { _ in }, now: { Self.fixedNow }, executor: counter)
            let queue = ManualWorkQueue()
            store.dispatchWork = queue.enqueue
            store.start(ticker: ManualTicker(), getRepos: { [repo] })
            store.seedLastRepoFetchForTesting(Self.fixedNow, forRepo: repoDir.path)
            return (store, queue)
        }
        defer { Task { @MainActor in store.stop() } }

        await MainActor.run { store.refresh(worktreePath: roleDir.path, repoPath: repoDir.path, branch: "role") }
        await queue.runBatch()
        let firstStats = await MainActor.run { store.stats[roleDir.path] }
        #expect(firstStats?.ahead == 1)
        #expect(firstStats?.upstreamRefs?.defaultRef == "refs/heads/trunk")
        #expect(await MainActor.run { store.cachedDefaultBranchForTesting(repoDir.path) } == .absent)

        let defaultProbesBefore = counter.defaultBranchProbeCount
        #expect(defaultProbesBefore == 4)

        await store.pollTickForTesting(repos: [repo])
        await queue.runBatch()
        #expect(counter.defaultBranchProbeCount == defaultProbesBefore, "subsequent local-default polls must not re-probe origin default")
        #expect(await MainActor.run { store.stats[roleDir.path]?.ahead } == 1)
    }

    @Test func addingOriginInvalidatesCachedAbsence() async throws {
        let root = try makeTempDir(prefix: "graftty-add-origin")
        defer { try? FileManager.default.removeItem(at: root) }
        let localDir = root.appendingPathComponent("local")
        let bareDir = root.appendingPathComponent("origin.git")
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bareDir, withIntermediateDirectories: true)
        #expect(try shellInRepo("git init -b main && printf 'a\\n' > a.txt && git add a.txt && git commit -m init", at: localDir) == 0)
        #expect(try shellInRepo("git init --bare -b main", at: bareDir) == 0)

        let counter = CountingCLIExecutor()
        let repo = RepoEntry(
            path: localDir.path,
            displayName: "local",
            worktrees: [WorktreeEntry(path: localDir.path, branch: "main", state: .running)]
        )
        let (store, queue) = await MainActor.run { () -> (WorktreeStatsStore, ManualWorkQueue) in
            let store = WorktreeStatsStore(fetch: { _ in }, now: { Self.fixedNow }, executor: counter)
            let queue = ManualWorkQueue()
            store.dispatchWork = queue.enqueue
            store.start(ticker: ManualTicker(), getRepos: { [repo] })
            store.seedLastRepoFetchForTesting(Self.fixedNow, forRepo: localDir.path)
            return (store, queue)
        }
        defer { Task { @MainActor in store.stop() } }

        await MainActor.run { store.refresh(worktreePath: localDir.path, repoPath: localDir.path, branch: "main") }
        await queue.runBatch()
        #expect(await MainActor.run { store.cachedDefaultBranchForTesting(localDir.path) } == .absent)
        #expect(await MainActor.run { store.stats[localDir.path] } == nil)

        let beforePoll = counter.count
        await store.pollTickForTesting(repos: [repo])
        await queue.runBatch()
        #expect(counter.count == beforePoll)

        #expect(try shellInRepo("git remote add origin \(bareDir.path) && git push -u origin main", at: localDir) == 0)
        #expect(try shellInRepo("printf 'b\\n' >> a.txt && git add a.txt && git commit -m ahead", at: localDir) == 0)

        await store.pollTickForTesting(repos: [repo])
        await queue.runBatch()
        #expect(await MainActor.run { store.cachedDefaultBranchForTesting(localDir.path) } == .resolved("main"))
        let stats = await MainActor.run { store.stats[localDir.path] }
        #expect(stats?.ahead == 1)
        #expect(stats?.upstreamRefs?.defaultRef == "origin/main")
    }

    @Test func refOnlyUpdateInvalidatesCachedAbsenceWithoutConfigChange() async throws {
        let root = try makeTempDir(prefix: "graftty-ref-only-origin")
        defer { try? FileManager.default.removeItem(at: root) }
        let localDir = root.appendingPathComponent("local")
        let bareDir = root.appendingPathComponent("origin.git")
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bareDir, withIntermediateDirectories: true)
        #expect(try shellInRepo("git init --bare -b main", at: bareDir) == 0)
        // Remote `origin` is already configured in `.git/config`, but no origin refs exist yet.
        #expect(try shellInRepo("git init -b main && printf 'a\\n' > a.txt && git add a.txt && git commit -m init && git remote add origin \(bareDir.path)", at: localDir) == 0)

        let counter = CountingCLIExecutor()
        let repo = RepoEntry(
            path: localDir.path,
            displayName: "preconfigured",
            worktrees: [WorktreeEntry(path: localDir.path, branch: "main", state: .running)]
        )
        let (store, queue) = await MainActor.run { () -> (WorktreeStatsStore, ManualWorkQueue) in
            let store = WorktreeStatsStore(fetch: { _ in }, now: { Self.fixedNow }, executor: counter)
            let queue = ManualWorkQueue()
            store.dispatchWork = queue.enqueue
            store.start(ticker: ManualTicker(), getRepos: { [repo] })
            store.seedLastRepoFetchForTesting(Self.fixedNow, forRepo: localDir.path)
            return (store, queue)
        }
        defer { Task { @MainActor in store.stop() } }

        await MainActor.run { store.refresh(worktreePath: localDir.path, repoPath: localDir.path, branch: "main") }
        await queue.runBatch()
        #expect(await MainActor.run { store.cachedDefaultBranchForTesting(localDir.path) } == .absent)

        // Populate `refs/remotes/origin/main` via push without touching `.git/config`.
        #expect(try shellInRepo("git push origin main", at: localDir) == 0)
        await store.pollTickForTesting(repos: [repo])
        await queue.runBatch()
        #expect(await MainActor.run { store.cachedDefaultBranchForTesting(localDir.path) } == .resolved("main"))
        #expect(await MainActor.run { store.stats[localDir.path]?.upstreamRefs?.defaultRef } == "origin/main")
    }

    @Test func changingOrRemovingOriginDefaultBranchInvalidatesPriorResult() async throws {
        let (root, clone, upstream) = try makeClonedRepo(defaultBranch: "main")
        defer { try? FileManager.default.removeItem(at: root) }

        let other = root.appendingPathComponent("other")
        #expect(try shellInRepo("git clone \(upstream.path) \(other.path)", at: root) == 0)
        #expect(try shellInRepo("git checkout -b trunk && printf 'trunk\\n' >> file.txt && git add file.txt && git commit -m trunk && git push -u origin trunk", at: other) == 0)
        #expect(try shellInRepo("git fetch origin", at: clone) == 0)

        let counter = CountingCLIExecutor()
        let repo = RepoEntry(
            path: clone.path,
            displayName: "clone",
            worktrees: [WorktreeEntry(path: clone.path, branch: "main", state: .running)]
        )
        let (store, queue) = await MainActor.run { () -> (WorktreeStatsStore, ManualWorkQueue) in
            let store = WorktreeStatsStore(fetch: { _ in }, now: { Self.fixedNow }, executor: counter)
            let queue = ManualWorkQueue()
            store.dispatchWork = queue.enqueue
            store.start(ticker: ManualTicker(), getRepos: { [repo] })
            store.seedLastRepoFetchForTesting(Self.fixedNow, forRepo: clone.path)
            return (store, queue)
        }
        defer { Task { @MainActor in store.stop() } }

        await MainActor.run { store.refresh(worktreePath: clone.path, repoPath: clone.path, branch: "main") }
        await queue.runBatch()
        #expect(await MainActor.run { store.cachedDefaultBranchForTesting(clone.path) } == .resolved("main"))
        #expect(await MainActor.run { store.stats[clone.path]?.behind } == 0)

        #expect(try shellInRepo("git remote set-head origin trunk", at: clone) == 0)
        await store.pollTickForTesting(repos: [repo])
        await queue.runBatch()
        #expect(await MainActor.run { store.cachedDefaultBranchForTesting(clone.path) } == .resolved("trunk"))
        #expect(await MainActor.run { store.stats[clone.path]?.behind } == 1)
        #expect(await MainActor.run { store.stats[clone.path]?.upstreamRefs?.defaultRef } == "origin/trunk")

        #expect(try shellInRepo("git remote remove origin", at: clone) == 0)
        await store.pollTickForTesting(repos: [repo])
        await queue.runBatch()
        #expect(await MainActor.run { store.cachedDefaultBranchForTesting(clone.path) } == .absent)
        #expect(await MainActor.run { store.stats[clone.path] } == nil)
    }

    @Test("Normal fetches advancing origin/main do not re-probe default branch", arguments: [true, false])
    func normalFetchDoesNotInvalidateCachedDefaultBranch(hasOriginHead: Bool) async throws {
        let (root, clone, upstream) = try makeClonedRepo(defaultBranch: "main")
        defer { try? FileManager.default.removeItem(at: root) }
        let other = root.appendingPathComponent("other")
        #expect(try shellInRepo("git clone \(upstream.path) \(other.path)", at: root) == 0)
        if !hasOriginHead {
            // Disable Git >= 2.48's automatic recreation of origin/HEAD during fetch
            // and materialize loose `refs/remotes/origin/main` before initial resolution
            // so we test steady-state fetches with fallback resolution.
            #expect(try shellInRepo("git config remote.origin.followRemoteHEAD never && git remote set-head origin --delete", at: clone) == 0)
            #expect(try shellInRepo("printf 'seed\\n' >> file.txt && git add file.txt && git commit -m seed && git push origin main", at: other) == 0)
            #expect(try shellInRepo("git fetch --no-tags --prune origin && git merge --ff-only origin/main", at: clone) == 0)
        }

        let counter = CountingCLIExecutor()
        let repo = RepoEntry(
            path: clone.path,
            displayName: "clone",
            worktrees: [WorktreeEntry(path: clone.path, branch: "main", state: .running)]
        )
        let (store, queue) = await MainActor.run { () -> (WorktreeStatsStore, ManualWorkQueue) in
            let store = WorktreeStatsStore(
                fetch: { repoPath in
                    _ = try await GitRunner.run(args: ["fetch", "--no-tags", "--prune", "origin"], at: repoPath, using: counter)
                },
                now: { Self.fixedNow },
                executor: counter
            )
            let queue = ManualWorkQueue()
            store.dispatchWork = queue.enqueue
            store.start(ticker: ManualTicker(), getRepos: { [repo] })
            return (store, queue)
        }
        defer { Task { @MainActor in store.stop() } }

        await MainActor.run { store.refresh(worktreePath: clone.path, repoPath: clone.path, branch: "main") }
        await queue.runBatch()
        let probesAfterInit = counter.defaultBranchProbeCount
        #expect(probesAfterInit == (hasOriginHead ? 1 : 2))

        for i in 1...2 {
            #expect(try shellInRepo("printf 'line-\(i)\\n' >> file.txt && git add file.txt && git commit -m 'c\(i)' && git push origin main", at: other) == 0)
            await store.performRepoFetchForTesting(repoPath: clone.path, worktrees: [(path: clone.path, branch: "main")])
            await queue.runBatch()
            #expect(await MainActor.run { store.stats[clone.path]?.behind } == i)
        }
        #expect(counter.defaultBranchProbeCount == probesAfterInit, "advancing origin/main must not invalidate default-branch cache")
    }

    @Test func danglingOriginHeadDoesNotLoopDefaultBranchProbes() async throws {
        let (root, clone, _) = try makeClonedRepo(defaultBranch: "main")
        defer { try? FileManager.default.removeItem(at: root) }
        // Point origin/HEAD at a non-existent ref so base lookup returns nil.
        #expect(try shellInRepo("git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/missing", at: clone) == 0)

        let counter = CountingCLIExecutor()
        let repo = RepoEntry(
            path: clone.path,
            displayName: "dangling",
            worktrees: [WorktreeEntry(path: clone.path, branch: "main", state: .running)]
        )
        let (store, queue) = await MainActor.run { () -> (WorktreeStatsStore, ManualWorkQueue) in
            let store = WorktreeStatsStore(fetch: { _ in }, now: { Self.fixedNow }, executor: counter)
            let queue = ManualWorkQueue()
            store.dispatchWork = queue.enqueue
            store.start(ticker: ManualTicker(), getRepos: { [repo] })
            store.seedLastRepoFetchForTesting(Self.fixedNow, forRepo: clone.path)
            return (store, queue)
        }
        defer { Task { @MainActor in store.stop() } }

        await MainActor.run { store.refresh(worktreePath: clone.path, repoPath: clone.path, branch: "main") }
        await queue.runBatch()
        let probesAfterFirst = counter.defaultBranchProbeCount
        #expect(probesAfterFirst == 1)

        for _ in 0..<3 {
            await store.pollTickForTesting(repos: [repo])
            await queue.runBatch()
        }
        #expect(counter.defaultBranchProbeCount == probesAfterFirst, "unchanged dangling origin/HEAD must not re-probe symbolic-ref on every poll")
    }

    @MainActor
    @Test func transientGitErrorsDuringDefaultBranchResolutionRemainRetryable() async throws {
        let executor = FakeCLIExecutor()
        executor.stub(
            command: "git",
            args: ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"],
            error: .timedOut(command: "git", seconds: 20)
        )

        let clock = MutableBox(Self.fixedNow)
        let store = WorktreeStatsStore(
            fetch: { _ in },
            now: { clock.value },
            executor: executor
        )
        let queue = ManualWorkQueue()
        store.dispatchWork = queue.enqueue

        store.refresh(worktreePath: "/wt", repoPath: "/repo", branch: "main")
        await queue.runBatch()
        #expect(store.cachedDefaultBranchForTesting("/repo") == nil, "transient timeout must leave cache unknown")

        await store.performRepoFetchForTesting(repoPath: "/repo", worktrees: [("/wt", "main")])
        #expect(store.cachedDefaultBranchForTesting("/repo") == nil)
        #expect(store.repoFailureStreakForTesting("/repo") == 1)

        let head = String(repeating: "a", count: 40)
        let base = String(repeating: "b", count: 40)
        executor.stub(
            command: "git",
            args: ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"],
            output: CLIOutput(stdout: "origin/main\n", stderr: "", exitCode: 0)
        )
        executor.stub(
            command: "git",
            args: ["rev-parse", "--is-shallow-repository", "--revs-only", "--end-of-options", "refs/remotes/origin/main"],
            output: CLIOutput(stdout: "false\n\(base)\n", stderr: "", exitCode: 0)
        )
        executor.stub(
            command: "git",
            args: ["-c", "core.quotePath=true", "--no-optional-locks", "status", "--porcelain=v2", "--branch", "--no-ahead-behind"],
            output: CLIOutput(stdout: "# branch.oid \(head)\n", stderr: "", exitCode: 0)
        )
        executor.stub(
            command: "git",
            args: ["rev-list", "--left-right", "--count", "\(head)...\(base)"],
            output: CLIOutput(stdout: "2\t1\n", stderr: "", exitCode: 0)
        )
        executor.stub(
            command: "git",
            args: ["diff", "--shortstat", "--no-ext-diff", "--no-textconv", "\(base)...\(head)", "--"],
            output: CLIOutput(stdout: "", stderr: "", exitCode: 0)
        )

        store.refresh(worktreePath: "/wt", repoPath: "/repo", branch: "main")
        await queue.runBatch()
        #expect(store.cachedDefaultBranchForTesting("/repo") == .resolved("main"))
        #expect(store.stats["/wt"]?.ahead == 2)
        #expect(store.stats["/wt"]?.behind == 1)

        store.invalidateDefaultBranch(forRepo: "/repo")
        executor.stub(
            command: "git",
            args: ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"],
            error: .launchFailed(command: "git", message: "EAGAIN")
        )
        store.refresh(worktreePath: "/wt", repoPath: "/repo", branch: "main")
        await queue.runBatch()
        #expect(store.cachedDefaultBranchForTesting("/repo") == nil)
        #expect(store.stats["/wt"]?.ahead == 2, "transient default-branch error must not wipe last-known stats")
    }

    @MainActor
    @Test func missingCachedOriginRefReprobesDefaultBranchOnFakePath() async throws {
        let executor = FakeCLIExecutor()
        let head = String(repeating: "a", count: 40)
        let trunkBase = String(repeating: "c", count: 40)
        executor.stub(
            command: "git",
            args: ["rev-parse", "--is-shallow-repository", "--revs-only", "--end-of-options", "refs/remotes/origin/main", "refs/remotes/origin/feature"],
            output: CLIOutput(stdout: "false\n", stderr: "", exitCode: 0)
        )
        executor.stub(
            command: "git",
            args: ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"],
            output: CLIOutput(stdout: "origin/trunk\n", stderr: "", exitCode: 0)
        )
        executor.stub(
            command: "git",
            args: ["rev-parse", "--is-shallow-repository", "--revs-only", "--end-of-options", "refs/remotes/origin/trunk", "refs/remotes/origin/feature"],
            output: CLIOutput(stdout: "false\n\(trunkBase)\n", stderr: "", exitCode: 0)
        )
        executor.stub(
            command: "git",
            args: ["-c", "core.quotePath=true", "--no-optional-locks", "status", "--porcelain=v2", "--branch", "--no-ahead-behind"],
            output: CLIOutput(stdout: "# branch.oid \(head)\n", stderr: "", exitCode: 0)
        )
        executor.stub(
            command: "git",
            args: ["rev-list", "--left-right", "--count", "\(head)...\(trunkBase)"],
            output: CLIOutput(stdout: "0\t3\n", stderr: "", exitCode: 0)
        )
        executor.stub(
            command: "git",
            args: ["diff", "--shortstat", "--no-ext-diff", "--no-textconv", "\(trunkBase)...\(head)", "--"],
            output: CLIOutput(stdout: "", stderr: "", exitCode: 0)
        )

        let store = WorktreeStatsStore(fetch: { _ in }, executor: executor)
        let queue = ManualWorkQueue()
        store.dispatchWork = queue.enqueue
        store.seedDefaultBranchForTesting("main", forRepo: "/repo")

        store.refresh(worktreePath: "/wt", repoPath: "/repo", branch: "feature")
        await queue.runBatch()

        #expect(store.cachedDefaultBranchForTesting("/repo") == .resolved("trunk"))
        #expect(store.stats["/wt"]?.behind == 3)
        #expect(store.stats["/wt"]?.upstreamRefs?.defaultRef == "origin/trunk")
    }

    @Test func concurrentColdStartCoalescesDefaultBranchProbeAndHonorsInvalidationAndAbandonment() async throws {
        // 1. Concurrent cold-start coalescing: 4 parallel worktrees share ONE probe sequence.
        let gate = BlockingProbeCLIExecutor(
            symbolicOutput: CLIOutput(stdout: "", stderr: "fatal: ref refs/remotes/origin/HEAD is not a symbolic ref\n", exitCode: 128)
        )
        defer { gate.releaseAll() }
        let clock = MutableBox(Self.fixedNow)
        let store = await MainActor.run {
            WorktreeStatsStore(fetch: { _ in }, now: { clock.value }, executor: gate)
        }
        let paths = (0..<4).map { "/cold/wt-\($0)" }
        await MainActor.run {
            for path in paths {
                store.refresh(worktreePath: path, repoPath: "/cold", branch: "main")
            }
        }
        try await gate.waitUntilBlocked(count: 1)
        gate.releaseAll()
        try await waitUntil {
            await MainActor.run {
                store.cachedDefaultBranchForTesting("/cold") == .absent
                    && paths.allSatisfy { !store.isInFlightForTesting($0) }
            }
        }
        #expect(gate.symbolicRefCallCount == 1, "concurrent cold-start worktrees must coalesce into a single default-branch probe")

        // 2. Mid-flight invalidation prevents the stale probe from overwriting the cache.
        let invalidationGate = BlockingProbeCLIExecutor(
            symbolicOutput: CLIOutput(stdout: "origin/old\n", stderr: "", exitCode: 0)
        )
        defer { invalidationGate.releaseAll() }
        let store2 = await MainActor.run {
            WorktreeStatsStore(fetch: { _ in }, now: { clock.value }, executor: invalidationGate)
        }
        await MainActor.run {
            store2.refresh(worktreePath: "/inv/wt", repoPath: "/inv", branch: "main")
        }
        try await invalidationGate.waitUntilBlocked(count: 1)
        await MainActor.run { store2.invalidateDefaultBranch(forRepo: "/inv") }
        invalidationGate.releaseAll()
        try await waitUntil { await MainActor.run { !store2.isInFlightForTesting("/inv/wt") } }
        #expect(await MainActor.run { store2.cachedDefaultBranchForTesting("/inv") } == nil, "invalidated in-flight probe must not poison cache")

        // 3. Abandoned (>30s) in-flight default-branch probe is superseded rather than latching callers.
        let hungGate = BlockingProbeCLIExecutor(
            symbolicOutput: CLIOutput(stdout: "origin/main\n", stderr: "", exitCode: 0),
            blockOnlyFirst: true
        )
        defer { hungGate.releaseAll() }
        let store3 = await MainActor.run {
            WorktreeStatsStore(fetch: { _ in }, now: { clock.value }, executor: hungGate)
        }
        await MainActor.run {
            store3.refresh(worktreePath: "/hung/wt-1", repoPath: "/hung", branch: "main")
        }
        try await hungGate.waitUntilBlocked(count: 1)
        // Advance past the 30s abandonment threshold; a second worktree must start a fresh probe.
        clock.withValue { $0.addTimeInterval(60) }
        await MainActor.run {
            store3.refresh(worktreePath: "/hung/wt-2", repoPath: "/hung", branch: "main")
        }
        try await waitUntil {
            await MainActor.run { store3.cachedDefaultBranchForTesting("/hung") == .resolved("main") }
        }
        #expect(hungGate.symbolicRefCallCount == 2)
    }
}

@Suite("""
WorktreeStatsStore — fetch vs origin-ref watcher deduplication

@spec DIVERGE-4.15: When an origin-ref notification arrives after a completed repository fetch without any subsequent on-disk origin-ref change, the application shall reuse the fetch's refresh instead of starting a duplicate stats pass; if origin refs change after the fetch (including while Git is running), the application shall preserve the trailing refresh.
""", .serialized)
struct WorktreeStatsStoreOriginRefreshCoalescingTests {
    private static let fixedNow = Date(timeIntervalSince1970: 1_000_000)

    @Test func fetchCompletionFollowedByOriginRefNotificationDoesNotDuplicateWork() async throws {
        let (root, clone, upstream) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }

        var mutableWorktrees = [WorktreeEntry(path: clone.path, branch: "main", state: .running)]
        for i in 1...3 {
            let branch = "feat-\(i)"
            let wtPath = root.appendingPathComponent(branch).path
            #expect(try shellInRepo("git branch \(branch) && git worktree add \(wtPath) \(branch)", at: clone) == 0)
            if i == 1 {
                #expect(try shellInRepo("git push -u origin \(branch)", at: URL(fileURLWithPath: wtPath)) == 0)
            }
            mutableWorktrees.append(WorktreeEntry(path: wtPath, branch: branch, state: .running))
        }
        let worktrees = mutableWorktrees

        let other = root.appendingPathComponent("other-clone")
        #expect(try shellInRepo("git clone \(upstream.path) \(other.path)", at: root) == 0)
        #expect(try shellInRepo("printf 'next\\n' >> file.txt && git add file.txt && git commit -m next && git push origin main", at: other) == 0)

        let counter = CountingCLIExecutor()
        let repo = RepoEntry(path: clone.path, displayName: "cloned", worktrees: worktrees)
        let (store, queue) = await MainActor.run { () -> (WorktreeStatsStore, ManualWorkQueue) in
            let store = WorktreeStatsStore(
                fetch: { repoPath in
                    _ = try await GitRunner.run(args: ["fetch", "--no-tags", "--prune", "origin"], at: repoPath, using: counter)
                },
                now: { Self.fixedNow },
                executor: counter
            )
            let queue = ManualWorkQueue()
            store.dispatchWork = queue.enqueue
            store.start(ticker: ManualTicker(), getRepos: { [repo] })
            store.seedDefaultBranchForTesting("main", forRepo: clone.path)
            return (store, queue)
        }
        defer { Task { @MainActor in store.stop() } }

        let targets = worktrees.map { (path: $0.path, branch: $0.branch) }
        await store.performRepoFetchForTesting(repoPath: clone.path, worktrees: targets)
        await queue.runBatch()
        let afterFetch = counter.count
        #expect(await MainActor.run { store.stats[clone.path]?.behind } == 1)

        // Delayed FSEvents / Linux metadata-poll origin-ref notification with no new ref change.
        await store.handleOriginRefChange(repoPath: clone.path, worktrees: targets)
        await queue.runBatch()
        #expect(counter.count == afterFetch, "delayed origin-ref notification from our own fetch must not duplicate refreshes")

        // If a worktree was cleared or changed branch, unchanged origin-ref state still refreshes only that uncovered worktree.
        await MainActor.run { store.clear(worktreePath: worktrees[1].path) }
        await store.handleOriginRefChange(repoPath: clone.path, worktrees: targets)
        await queue.runBatch()
        #expect(await MainActor.run { store.stats[worktrees[1].path] } != nil)
        #expect(counter.commands.dropFirst(afterFetch).filter { $0.contains("status") }.count == 1,
                "only the cleared uncovered worktree should refresh when origin state is unchanged")

        // A real subsequent external push MUST still refresh all running worktrees immediately.
        #expect(try shellInRepo("printf 'pushed\\n' >> file.txt && git add file.txt && git commit -m pushed && git push origin main", at: other) == 0)
        #expect(try shellInRepo("git fetch origin", at: clone) == 0)
        await store.handleOriginRefChange(repoPath: clone.path, worktrees: targets)
        await queue.runBatch()
        #expect(await MainActor.run { store.stats[clone.path]?.behind } == 2)
    }

    @Test func originRefNotificationDuringActiveFetchCoalescesOnSuccessAndFlushesOnFailure() async throws {
        let (root, clone, upstream) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        let other = root.appendingPathComponent("other-clone")
        #expect(try shellInRepo("git clone \(upstream.path) \(other.path)", at: root) == 0)
        #expect(try shellInRepo("printf 'c1\\n' >> file.txt && git add file.txt && git commit -m c1 && git push origin main", at: other) == 0)

        // 1. Mid-fetch FSEvent (`NoDefer`) folded into the fetch's single post-fetch pass.
        let fetchStarted = AsyncStream<Void>.makeStream()
        let releaseFetch = AsyncStream<Void>.makeStream()
        let counter = CountingCLIExecutor()
        let repo = RepoEntry(
            path: clone.path,
            displayName: "mid-fetch",
            worktrees: [WorktreeEntry(path: clone.path, branch: "main", state: .running)]
        )
        let (store, queue) = await MainActor.run { () -> (WorktreeStatsStore, ManualWorkQueue) in
            let store = WorktreeStatsStore(
                fetch: { repoPath in
                    _ = try await GitRunner.run(args: ["fetch", "--no-tags", "--prune", "origin"], at: repoPath, using: counter)
                    fetchStarted.continuation.finish()
                    for await _ in releaseFetch.stream {}
                },
                now: { Self.fixedNow },
                executor: counter
            )
            let queue = ManualWorkQueue()
            store.dispatchWork = queue.enqueue
            store.start(ticker: ManualTicker(), getRepos: { [repo] })
            store.seedDefaultBranchForTesting("main", forRepo: clone.path)
            return (store, queue)
        }
        defer {
            releaseFetch.continuation.finish()
            Task { @MainActor in store.stop() }
        }

        let targets = [(path: clone.path, branch: "main")]
        let fetchTask = Task {
            await store.performRepoFetchForTesting(repoPath: clone.path, worktrees: targets)
        }
        for await _ in fetchStarted.stream {}
        // Watcher fires before fetch returns (simulating kFSEventStreamCreateFlagNoDefer).
        await store.handleOriginRefChange(repoPath: clone.path, worktrees: targets)
        #expect(await MainActor.run { queue.count } == 0, "mid-fetch watcher should fold into the active fetch instead of launching a parallel pass")

        releaseFetch.continuation.finish()
        await fetchTask.value
        await queue.runBatch()
        #expect(await MainActor.run { store.stats[clone.path]?.behind } == 1)
        #expect(counter.commands.filter { $0.contains("status") }.count == 1)

        // 2. If fetch fails after a mid-fetch watcher fired, the deferred refresh must flush.
        let failStarted = AsyncStream<Void>.makeStream()
        let releaseFail = AsyncStream<Void>.makeStream()
        let failStoreAndQueue = await MainActor.run { () -> (WorktreeStatsStore, ManualWorkQueue) in
            let s = WorktreeStatsStore(
                compute: { _, _, _, _ in
                    .init(defaultBranch: "main", stats: .init(ahead: 0, behind: 7, insertions: 0, deletions: 0))
                },
                fetch: { _ in
                    failStarted.continuation.finish()
                    for await _ in releaseFail.stream {}
                    throw StubError()
                },
                now: { Self.fixedNow }
            )
            let q = ManualWorkQueue()
            s.dispatchWork = q.enqueue
            s.seedDefaultBranchForTesting("main", forRepo: "/fail-repo")
            return (s, q)
        }
        defer { releaseFail.continuation.finish() }
        let failTask = Task {
            await failStoreAndQueue.0.performRepoFetchForTesting(repoPath: "/fail-repo", worktrees: [("/fail-repo", "main")])
        }
        for await _ in failStarted.stream {}
        await failStoreAndQueue.0.handleOriginRefChange(repoPath: "/fail-repo", worktrees: [("/fail-repo", "main")])
        releaseFail.continuation.finish()
        await failTask.value
        await failStoreAndQueue.1.runBatch()
        #expect(await MainActor.run { failStoreAndQueue.0.stats["/fail-repo"]?.behind } == 7,
                "deferred mid-fetch origin-ref notification must flush if fetch throws")
    }

    @Test func delayedWatcherDuringInFlightFetchComputeSkipsDuplicateWhenUnchanged() async throws {
        let (root, clone, upstream) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }

        let other = root.appendingPathComponent("other-clone")
        #expect(try shellInRepo("git clone \(upstream.path) \(other.path)", at: root) == 0)
        #expect(try shellInRepo("printf 'c1\\n' >> file.txt && git add file.txt && git commit -m c1 && git push origin main", at: other) == 0)

        let gate = BlockingFirstCommandExecutor(commandToBlock: "status")
        defer { gate.release() }
        let repo = RepoEntry(
            path: clone.path,
            displayName: "clone",
            worktrees: [WorktreeEntry(path: clone.path, branch: "main", state: .running)]
        )
        let store = await MainActor.run { () -> WorktreeStatsStore in
            let store = WorktreeStatsStore(
                fetch: { repoPath in
                    _ = try await GitRunner.run(args: ["fetch", "--no-tags", "--prune", "origin"], at: repoPath, using: gate)
                },
                now: { Self.fixedNow },
                executor: gate
            )
            store.start(ticker: ManualTicker(), getRepos: { [repo] })
            store.seedDefaultBranchForTesting("main", forRepo: clone.path)
            return store
        }
        defer { Task { @MainActor in store.stop() } }

        let targets = [(path: clone.path, branch: "main")]
        await store.performRepoFetchForTesting(repoPath: clone.path, worktrees: targets)
        try await gate.waitUntilBlocked()

        await store.handleOriginRefChange(repoPath: clone.path, worktrees: targets)
        gate.release()

        try await waitUntil {
            await MainActor.run { !store.isInFlightForTesting(clone.path) && store.stats[clone.path]?.behind == 1 }
        }
        #expect(gate.statusInvocationCount == 1, "unchanged delayed watcher during in-flight compute must not schedule a duplicate trailing pass")
    }

    @Test func refChangeWhileGitIsRunningPreservesTrailingRefresh() async throws {
        let (root, clone, upstream) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }

        let other = root.appendingPathComponent("other-clone")
        #expect(try shellInRepo("git clone \(upstream.path) \(other.path)", at: root) == 0)
        #expect(try shellInRepo("printf 'c1\\n' >> file.txt && git add file.txt && git commit -m c1 && git push origin main", at: other) == 0)

        let gate = BlockingFirstCommandExecutor(commandToBlock: "status")
        defer { gate.release() }
        let repo = RepoEntry(
            path: clone.path,
            displayName: "clone",
            worktrees: [WorktreeEntry(path: clone.path, branch: "main", state: .running)]
        )
        let store = await MainActor.run { () -> WorktreeStatsStore in
            let store = WorktreeStatsStore(
                fetch: { repoPath in
                    _ = try await GitRunner.run(args: ["fetch", "--no-tags", "--prune", "origin"], at: repoPath, using: gate)
                },
                now: { Self.fixedNow },
                executor: gate
            )
            store.start(ticker: ManualTicker(), getRepos: { [repo] })
            store.seedDefaultBranchForTesting("main", forRepo: clone.path)
            return store
        }
        defer { Task { @MainActor in store.stop() } }

        let targets = [(path: clone.path, branch: "main")]
        await store.performRepoFetchForTesting(repoPath: clone.path, worktrees: targets)
        try await gate.waitUntilBlocked()

        #expect(try shellInRepo("printf 'c2\\n' >> file.txt && git add file.txt && git commit -m c2 && git push origin main", at: other) == 0)
        #expect(try shellInRepo("git fetch origin", at: clone) == 0)
        await store.handleOriginRefChange(repoPath: clone.path, worktrees: targets)
        gate.release()

        try await waitUntil {
            await MainActor.run { store.stats[clone.path]?.behind == 2 && !store.isInFlightForTesting(clone.path) }
        }
        #expect(gate.statusInvocationCount == 2, "a ref change during in-flight Git must preserve the trailing refresh")
    }

    @Test func measuredRefreshSequencesMatchExpectedSubprocessCounts() async throws {
        // 1. Local-only fixture with 4 running worktrees: 1 initial batch + 6 polls + 2 fetches.
        do {
            let root = try makeTempDir(prefix: "graftty-measure-local4")
            defer { try? FileManager.default.removeItem(at: root) }
            let mainDir = root.appendingPathComponent("repo")
            try FileManager.default.createDirectory(at: mainDir, withIntermediateDirectories: true)
            #expect(try shellInRepo("git init -b main && printf 'a\\n' > a.txt && git add a.txt && git commit -m init", at: mainDir) == 0)
            var mutableWorktrees = [WorktreeEntry(path: mainDir.path, branch: "main", state: .running)]
            for i in 1...3 {
                let wt = root.appendingPathComponent("wt-\(i)")
                #expect(try shellInRepo("git branch b-\(i) && git worktree add \(wt.path) b-\(i)", at: mainDir) == 0)
                mutableWorktrees.append(WorktreeEntry(path: wt.path, branch: "b-\(i)", state: .running))
            }
            let worktrees = mutableWorktrees
            let counter = CountingCLIExecutor()
            let clock = MutableBox(Self.fixedNow)
            let repo = RepoEntry(path: mainDir.path, displayName: "local4", worktrees: worktrees)
            let (store, queue) = await MainActor.run { () -> (WorktreeStatsStore, ManualWorkQueue) in
                let store = WorktreeStatsStore(
                    fetch: { repoPath in
                        _ = try await GitRunner.run(args: ["fetch", "--no-tags", "--prune", "origin"], at: repoPath, using: counter)
                    },
                    now: { clock.value },
                    executor: counter
                )
                let queue = ManualWorkQueue()
                store.dispatchWork = queue.enqueue
                store.start(ticker: ManualTicker(), getRepos: { [repo] })
                store.seedLastRepoFetchForTesting(clock.value, forRepo: mainDir.path)
                return (store, queue)
            }
            defer { Task { @MainActor in store.stop() } }

            await MainActor.run {
                for wt in worktrees {
                    store.refresh(worktreePath: wt.path, repoPath: mainDir.path, branch: wt.branch)
                }
            }
            await queue.runBatch()
            for _ in 0..<6 {
                await store.pollTickForTesting(repos: [repo])
                await queue.runBatch()
            }
            for _ in 0..<2 {
                clock.withValue { $0.addTimeInterval(35) }
                await store.pollTickForTesting(repos: [repo])
                await queue.runBatch()
                await queue.runBatch()
            }
            #expect(counter.count == 4, "4 worktrees in a local-only repo should resolve absence once (4 probes total)")
        }

        // 2. Self-contained 5-worktree non-shallow repository (CI-safe on detached-HEAD checkouts):
        //    initial refresh + 2 fetch cycles (upstream commit + delayed origin-ref watcher) + 6 poll ticks.
        do {
            let (root, clone, upstream) = try makeClonedRepo(defaultBranch: "main")
            defer { try? FileManager.default.removeItem(at: root) }
            let other = root.appendingPathComponent("other")
            #expect(try shellInRepo("git clone \(upstream.path) \(other.path)", at: root) == 0)

            var mutableWorktrees = [WorktreeEntry(path: clone.path, branch: "main", state: .running)]
            for i in 1...4 {
                let branch = "agent-\(i)"
                let wt = root.appendingPathComponent(branch)
                #expect(try shellInRepo("git branch \(branch) && git worktree add \(wt.path) \(branch)", at: clone) == 0)
                if i <= 2 {
                    #expect(try shellInRepo("git push -u origin \(branch)", at: wt) == 0)
                }
                mutableWorktrees.append(WorktreeEntry(path: wt.path, branch: branch, state: .running))
            }
            let worktrees = mutableWorktrees

            let counter = CountingCLIExecutor()
            let clock = MutableBox(Self.fixedNow)
            let repo = RepoEntry(path: clone.path, displayName: "rep5", worktrees: worktrees)
            let (store, queue) = await MainActor.run { () -> (WorktreeStatsStore, ManualWorkQueue) in
                let store = WorktreeStatsStore(
                    fetch: { repoPath in
                        _ = try await GitRunner.run(args: ["fetch", "--no-tags", "--prune", "origin"], at: repoPath, using: counter)
                    },
                    now: { clock.value },
                    executor: counter
                )
                let queue = ManualWorkQueue()
                store.dispatchWork = queue.enqueue
                store.start(ticker: ManualTicker(), getRepos: { [repo] })
                return (store, queue)
            }
            defer { Task { @MainActor in store.stop() } }
            let targets = worktrees.map { (path: $0.path, branch: $0.branch) }

            await MainActor.run {
                for wt in worktrees {
                    store.refresh(worktreePath: wt.path, repoPath: clone.path, branch: wt.branch)
                }
            }
            await queue.runBatch()
            await MainActor.run { store.seedLastRepoFetchForTesting(clock.value, forRepo: clone.path) }

            var watcherDuplicates = 0
            for cycle in 1...2 {
                #expect(try shellInRepo("printf 'upstream-\(cycle)\\n' >> file.txt && git add file.txt && git commit -m 'upstream \(cycle)' && git push origin main", at: other) == 0)
                clock.withValue { $0.addTimeInterval(35) }
                await store.pollTickForTesting(repos: [repo])
                await queue.runBatch() // performRepoFetch
                await queue.runBatch() // post-fetch worktree refreshes
                let beforeWatcher = counter.count
                await store.handleOriginRefChange(repoPath: clone.path, worktrees: targets)
                await queue.runBatch()
                watcherDuplicates += counter.count - beforeWatcher
                for _ in 0..<3 {
                    await store.pollTickForTesting(repos: [repo])
                    await queue.runBatch()
                }
            }
            #expect(counter.defaultBranchProbeCount == 1, "default branch should resolve exactly once across the full sequence")
            #expect(watcherDuplicates == 0, "delayed fetch-induced origin-ref notifications must trigger zero duplicate subprocesses")
        }
    }
}

private func waitUntil(
    timeout: TimeInterval = 5.0,
    condition: @escaping @Sendable () async -> Bool
) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await condition(), "waitUntil timed out")
}

private final class CountingCLIExecutor: CLIExecutor, @unchecked Sendable {
    private let underlying = CLIRunner()
    private let lock = NSLock()
    private var invocations: [[String]] = []

    var count: Int { lock.withLock { invocations.count } }
    var commands: [[String]] { lock.withLock { invocations } }
    var defaultBranchProbeCount: Int {
        lock.withLock {
            invocations.filter { $0.first == "symbolic-ref" || $0.first == "show-ref" }.count
        }
    }

    func run(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await run(command: command, args: args, at: directory, timeout: nil)
    }

    func run(command: String, args: [String], at directory: String, timeout: Duration?) async throws -> CLIOutput {
        lock.withLock { invocations.append(gitCommandArguments(args)) }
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

/// Real `CLIRunner` wrapper that blocks the first invocation containing
/// `commandToBlock` until `release()` is called, allowing deterministic testing
/// of watcher notifications arriving while a real Git compute is in flight.
private final class BlockingFirstCommandExecutor: CLIExecutor, @unchecked Sendable {
    private let underlying = CLIRunner()
    private let commandToBlock: String
    private let lock = NSLock()
    private var didBlock = false
    private var _statusCount = 0
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var isBlocked = false
    private var isReleased = false

    init(commandToBlock: String) {
        self.commandToBlock = commandToBlock
    }

    var statusInvocationCount: Int {
        lock.withLock { _statusCount }
    }

    func waitUntilBlocked(timeout: TimeInterval = 5.0) async throws {
        try await waitUntil(timeout: timeout) { [self] in
            lock.withLock { isBlocked }
        }
    }

    func release() {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
            isReleased = true
            let c = releaseContinuation
            releaseContinuation = nil
            return c
        }
        cont?.resume()
    }

    func run(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await run(command: command, args: args, at: directory, timeout: nil)
    }

    func run(command: String, args: [String], at directory: String, timeout: Duration?) async throws -> CLIOutput {
        if args.contains(commandToBlock) {
            let shouldBlock: Bool = lock.withLock {
                _statusCount += 1
                if !didBlock {
                    didBlock = true
                    return true
                }
                return false
            }
            if shouldBlock {
                await withCheckedContinuation { cont in
                    let alreadyReleased: Bool = lock.withLock {
                        isBlocked = true
                        if isReleased { return true }
                        releaseContinuation = cont
                        return false
                    }
                    if alreadyReleased { cont.resume() }
                }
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

/// Fake executor that blocks `symbolic-ref` probes so concurrent cold-start
/// coalescing, mid-flight invalidation, and abandonment supersession can be
/// tested deterministically.
private final class BlockingProbeCLIExecutor: CLIExecutor, @unchecked Sendable {
    private let symbolicOutput: CLIOutput
    private let blockOnlyFirst: Bool
    private let lock = NSLock()
    private var _symbolicRefCallCount = 0
    private var blockedCount = 0
    private var released = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    init(symbolicOutput: CLIOutput, blockOnlyFirst: Bool = false) {
        self.symbolicOutput = symbolicOutput
        self.blockOnlyFirst = blockOnlyFirst
    }

    var symbolicRefCallCount: Int { lock.withLock { _symbolicRefCallCount } }

    func waitUntilBlocked(count: Int, timeout: TimeInterval = 5.0) async throws {
        try await waitUntil(timeout: timeout) { [self] in
            lock.withLock { blockedCount >= count }
        }
    }

    func releaseAll() {
        let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
            released = true
            let list = continuations
            continuations.removeAll()
            return list
        }
        for cont in pending { cont.resume() }
    }

    func run(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await run(command: command, args: args, at: directory, timeout: nil)
    }

    func run(command: String, args: [String], at directory: String, timeout: Duration?) async throws -> CLIOutput {
        CLIOutput(stdout: "false\n", stderr: "", exitCode: 0)
    }

    func capture(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await capture(command: command, args: args, at: directory, timeout: nil)
    }

    func capture(command: String, args: [String], at directory: String, timeout: Duration?) async throws -> CLIOutput {
        if gitCommandArguments(args).first == "symbolic-ref" {
            let shouldBlock: Bool = lock.withLock {
                _symbolicRefCallCount += 1
                if released { return false }
                if blockOnlyFirst && _symbolicRefCallCount > 1 { return false }
                blockedCount += 1
                return true
            }
            if shouldBlock {
                await withCheckedContinuation { cont in
                    let alreadyReleased: Bool = lock.withLock {
                        if released { return true }
                        continuations.append(cont)
                        return false
                    }
                    if alreadyReleased { cont.resume() }
                }
            }
            return symbolicOutput
        }
        return CLIOutput(stdout: "", stderr: "", exitCode: 1)
    }
}
