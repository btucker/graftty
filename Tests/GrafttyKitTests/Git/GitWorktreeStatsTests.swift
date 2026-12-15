import Testing
import Foundation
@testable import GrafttyKit
import GrafttyTestSupport
import GrafttyKitTestSupport

@Suite("GitWorktreeStats — parsers")
struct GitWorktreeStatsParserTests {

    // MARK: parseSingleCount
    // `git rev-list --count <refs>` prints a single non-negative integer.
    // A two-ref union needs separate ahead / behind invocations; a single
    // ref uses `--left-right --count` (see `parseLeftRightCount`).

    @Test func parsesSingleCountNonZero() throws {
        #expect(GitWorktreeStats.parseSingleCount("42\n") == 42)
    }

    @Test func parsesSingleCountZero() throws {
        #expect(GitWorktreeStats.parseSingleCount("0\n") == 0)
    }

    @Test func parsesSingleCountWithSurroundingWhitespace() throws {
        #expect(GitWorktreeStats.parseSingleCount("   7   \n") == 7)
    }

    @Test func rejectsMalformedSingleCount() throws {
        #expect(GitWorktreeStats.parseSingleCount("") == nil)
        #expect(GitWorktreeStats.parseSingleCount("not a number\n") == nil)
        #expect(GitWorktreeStats.parseSingleCount("1\t2\n") == nil)
    }

    // MARK: parseShortStat
    // git diff --shortstat output looks like:
    //   " 3 files changed, 42 insertions(+), 7 deletions(-)"
    // Insertions or deletions may be absent if zero. Empty output
    // (no diff) returns (0, 0) rather than failing.

    @Test func parsesShortStatBoth() throws {
        let output = " 3 files changed, 42 insertions(+), 7 deletions(-)\n"
        let result = GitWorktreeStats.parseShortStat(output)
        #expect(result.insertions == 42)
        #expect(result.deletions == 7)
    }

    @Test func parsesShortStatSingularInsertion() throws {
        let output = " 1 file changed, 1 insertion(+)\n"
        let result = GitWorktreeStats.parseShortStat(output)
        #expect(result.insertions == 1)
        #expect(result.deletions == 0)
    }

    @Test func parsesShortStatOnlyDeletions() throws {
        let output = " 2 files changed, 15 deletions(-)\n"
        let result = GitWorktreeStats.parseShortStat(output)
        #expect(result.insertions == 0)
        #expect(result.deletions == 15)
    }

    @Test func parsesShortStatEmpty() throws {
        let result = GitWorktreeStats.parseShortStat("")
        #expect(result.insertions == 0)
        #expect(result.deletions == 0)
    }

    @Test func parsesShortStatBlankLineOnly() throws {
        let result = GitWorktreeStats.parseShortStat("\n")
        #expect(result.insertions == 0)
        #expect(result.deletions == 0)
    }

    // MARK: WorktreeStats.isEmpty

    @Test func isEmptyWhenAllZero() throws {
        let s = WorktreeStats(ahead: 0, behind: 0, insertions: 0, deletions: 0)
        #expect(s.isEmpty)
    }

    @Test func isNotEmptyWhenAnyNonZero() throws {
        #expect(!WorktreeStats(ahead: 1, behind: 0, insertions: 0, deletions: 0).isEmpty)
        #expect(!WorktreeStats(ahead: 0, behind: 1, insertions: 0, deletions: 0).isEmpty)
        #expect(!WorktreeStats(ahead: 0, behind: 0, insertions: 1, deletions: 0).isEmpty)
        #expect(!WorktreeStats(ahead: 0, behind: 0, insertions: 0, deletions: 1).isEmpty)
    }
}

@Suite("GitWorktreeStats — compute (integration)", .serialized)
struct GitWorktreeStatsComputeTests {

    @Test("@spec DIVERGE-4.18: When polling worktree status and uncommitted line counts, the application shall leave the Git index unchanged so polling does not compete with a merge for its lock.")
    func pollingLeavesIndexUnchanged() async throws {
        let (root, clone, _) = try await makeClonedRepoOffMain()
        defer { try? FileManager.default.removeItem(at: root) }
        let index = clone.appendingPathComponent(".git/index")
        let original = try Data(contentsOf: index)
        // A stale timestamp with identical content invites both status and
        // diff HEAD to refresh the index. An untracked file forces the diff.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)],
                                             ofItemAtPath: clone.appendingPathComponent("file.txt").path)
        try Data().write(to: clone.appendingPathComponent("untracked"))
        let stats = try await GitWorktreeStats.compute(worktreePath: clone.path,
                                                      upstreamRefs: UpstreamRefs(defaultRef: "origin/main"))
        #expect(stats.hasUncommittedChanges)
        #expect(stats.uncommittedInsertions == 0)
        #expect(stats.uncommittedDeletions == 0)
        #expect(try Data(contentsOf: index) == original)
    }

    @MainActor
    @Test func cachedPollRefreshesDirtyLinesAndEachComparedTip() async throws {
        let (root, clone, _) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = clone.appendingPathComponent("file.txt")
        try #require(try shellInRepo("git checkout -b feature", at: clone) == 0)
        try #require(try shellInRepo("git update-ref refs/remotes/origin/feature HEAD", at: clone) == 0)
        let store = WorktreeStatsStore(fetch: { _ in })
        let queue = ManualWorkQueue()
        store.dispatchWork = queue.enqueue
        let repo = RepoEntry(path: clone.path, displayName: "repo",
                             worktrees: [.init(path: clone.path, branch: "feature", state: .running)])
        store.seedDefaultBranchForTesting("main", forRepo: clone.path)
        store.seedLastRepoFetchForTesting(Date(), forRepo: clone.path)
        func poll() async throws -> WorktreeStats {
            await store.pollTickForTesting(repos: [repo])
            await queue.runBatch()
            return try #require(store.stats[clone.path])
        }

        let clean = try await poll()
        #expect(clean.isEmpty)
        try "alpha\nbeta\ngamma\ndelta\n".write(to: file, atomically: true, encoding: .utf8)
        try #require(try shellInRepo("git add file.txt", at: clone) == 0)
        try "alpha\nbeta\ngamma\ndelta\nepsilon\n".write(to: file, atomically: true, encoding: .utf8)
        let dirty = try await poll()
        #expect(dirty.ahead == 0 && dirty.insertions == 0)
        #expect(dirty.hasUncommittedChanges && dirty.uncommittedInsertions == 2)

        try #require(try shellInRepo("git commit -am 'two more lines'", at: clone) == 0)
        let committed = try await poll()
        #expect(committed.ahead == 1 && committed.insertions == 2 && committed.branchInsertions == 2)
        #expect(!committed.hasUncommittedChanges && committed.uncommittedInsertions == 0)

        try #require(try shellInRepo("git update-ref refs/remotes/origin/feature HEAD", at: clone) == 0)
        store.refresh(worktreePath: clone.path, repoPath: clone.path, branch: "feature")
        await queue.runBatch()
        let pushed = try #require(store.stats[clone.path])
        #expect(pushed.ahead == 0 && pushed.insertions == 0 && pushed.branchInsertions == 2)

        try #require(try shellInRepo("git update-ref refs/remotes/origin/main HEAD", at: clone) == 0)
        await store.performRepoFetchForTesting(repoPath: clone.path, worktrees: [(path: clone.path, branch: "feature")])
        await queue.runBatch()
        let merged = try #require(store.stats[clone.path])
        #expect(merged.isEmpty && merged.branchInsertions == 0)
    }

    @Test func nonUTF8NamesPreserveHeadAndDivergence() async throws {
        let (root, clone, _) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        // The index and packed refs can contain names the host filesystem
        // cannot represent. Only the ASCII metadata is needed here.
        try #require(try shellInRepo(#"""
            git config core.quotePath false &&
            printf '%s refs/remotes/origin/topic/bad\377\n' "$(git rev-parse HEAD)" >> .git/packed-refs &&
            git update-index --add --cacheinfo 100644 "$(git rev-parse HEAD:file.txt)" "$(printf 'bad\377')"
            """#, at: clone) == 0)
        let compute = WorktreeStatsStore.makeDefaultCompute(refBatch: GitStatsRefBatch(branches: ["main", "topic"]))
        let result = await compute(clone.path, clone.path, "main", "main")
        #expect(result.stats?.ahead == 0)
        #expect(result.stats?.hasUncommittedChanges == true)
    }

    @Test func returnsZerosAtParity() async throws {
        let (root, clone, _) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }

        let stats = try await GitWorktreeStats.compute(
            worktreePath: clone.path,
            upstreamRefs: UpstreamRefs(defaultRef: "origin/main")
        )
        #expect(stats.ahead == 0)
        #expect(stats.behind == 0)
        #expect(stats.insertions == 0)
        #expect(stats.deletions == 0)
        #expect(stats.upstreamRefs == UpstreamRefs(defaultRef: "origin/main"))
    }

    @Test func countsAheadAndLineChanges() async throws {
        let (root, clone, _) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }

        // Add two commits on HEAD with alpha tweaked + new lines added.
        try shellInRepo("""
            printf 'alpha\\nbeta\\ngamma\\ndelta\\n' > file.txt && \
            git add file.txt && git commit -m 'add delta' && \
            printf 'ALPHA\\nbeta\\ngamma\\ndelta\\nepsilon\\nzeta\\n' > file.txt && \
            git add file.txt && git commit -m 'add epsilon/zeta, tweak alpha'
            """, at: clone)

        let stats = try await GitWorktreeStats.compute(
            worktreePath: clone.path,
            upstreamRefs: UpstreamRefs(defaultRef: "origin/main")
        )
        #expect(stats.ahead == 2)
        #expect(stats.behind == 0)
        // alpha: changed (1+/1-); delta: new (1+); epsilon + zeta: new (2+).
        // Totals vs. the merge-base (= origin/main): +4 / -1.
        #expect(stats.insertions == 4)
        #expect(stats.deletions == 1)
    }

    @Test func countsBehindWhenOriginAdvances() async throws {
        let (root, clone, _) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }

        // Push one new commit to origin from a second clone, then fetch.
        let other = root.appendingPathComponent("other-clone")
        try shellInRepo("git clone \(root.appendingPathComponent("upstream.git").path) \(other.path)", at: root)
        try shellInRepo("""
            printf 'alpha\\nbeta\\ngamma\\nomega\\n' > file.txt && \
            git add file.txt && git commit -m 'omega' && \
            git push origin main
            """, at: other)
        try shellInRepo("git fetch origin", at: clone)

        let stats = try await GitWorktreeStats.compute(
            worktreePath: clone.path,
            upstreamRefs: UpstreamRefs(defaultRef: "origin/main")
        )
        #expect(stats.ahead == 0)
        #expect(stats.behind == 1)
    }

    @Test func throwsWhenWorktreeMissing() async throws {
        let bogus = "/nonexistent-graftty-path-\(UUID().uuidString)"
        await #expect(throws: Error.self) {
            try await GitWorktreeStats.compute(
                worktreePath: bogus,
                upstreamRefs: UpstreamRefs(defaultRef: "origin/main")
            )
        }
    }

    @Test func cleanWorktreeReportsNoUncommittedChanges() async throws {
        let (root, clone, _) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }

        let stats = try await GitWorktreeStats.compute(
            worktreePath: clone.path,
            upstreamRefs: UpstreamRefs(defaultRef: "origin/main")
        )
        #expect(stats.hasUncommittedChanges == false)
    }

    @Test func modifiedTrackedFileMarksDirty() async throws {
        let (root, clone, _) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }

        // Modify file.txt without committing.
        try shellInRepo(
            "printf 'alpha\\nbeta\\ngamma\\ndelta\\n' > file.txt",
            at: clone
        )

        let stats = try await GitWorktreeStats.compute(
            worktreePath: clone.path,
            upstreamRefs: UpstreamRefs(defaultRef: "origin/main")
        )
        #expect(stats.ahead == 0)
        #expect(stats.behind == 0)
        #expect(stats.hasUncommittedChanges == true)
    }

    @Test func uncommittedEditsAreCountedApartFromCommittedOnes() async throws {
        let (root, clone, _) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try shellInRepo("""
            printf 'alpha\\nbeta\\ngamma\\ndelta\\n' > file.txt && git add file.txt && git commit -m 'add delta' && \
            printf 'alpha\\ngamma\\ndelta\\nepsilon\\nzeta\\n' > file.txt
            """, at: clone)

        let stats = try await GitWorktreeStats.compute(
            worktreePath: clone.path, upstreamRefs: UpstreamRefs(defaultRef: "origin/main"))
        #expect(stats.insertions == 1 && stats.deletions == 0)
        #expect(stats.uncommittedInsertions == 2 && stats.uncommittedDeletions == 1)
        let wire = stats.toWire()
        #expect(wire.uncommittedCodeChurn == .init(insertions: 2, deletions: 1))
        #expect(wire.totalCodeChurn == .init(insertions: 3, deletions: 1))
    }

    @Test func theBranchDiffSurvivesAPushToItsUpstream() async throws {
        let (root, clone, _) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        try shellInRepo("""
            git checkout -b feature && \
            printf 'alpha\\nbeta\\ngamma\\ndelta\\n' > file.txt && git add file.txt && git commit -m 'feature work' && \
            git push -u origin feature
            """, at: clone)

        let stats = try await GitWorktreeStats.compute(
            worktreePath: clone.path, upstreamRefs: UpstreamRefs(defaultRef: "origin/main", branchRef: "origin/feature"))
        // Everything is pushed, so nothing is ahead of the branch's upstream.
        #expect(stats.insertions == 0)
        #expect(stats.branchInsertions == 1 && stats.branchDeletions == 0)
        #expect(stats.uncommittedInsertions == 0)
        #expect(stats.toWire().totalCodeChurn == .init(insertions: 1, deletions: 0))
        #expect(stats.toWire().uncommittedCodeChurn == nil)
    }

    @Test func untrackedFileMarksDirty() async throws {
        let (root, clone, _) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }

        // Untracked files also count as uncommitted work per spec intent.
        try shellInRepo("printf 'scratch' > newfile.txt", at: clone)

        let stats = try await GitWorktreeStats.compute(
            worktreePath: clone.path,
            upstreamRefs: UpstreamRefs(defaultRef: "origin/main")
        )
        #expect(stats.hasUncommittedChanges == true)
    }
}

/// Regression target for the "↓N doesn't reflect origin commits on each
/// worktree" bug. Before the fix, DIVERGE-3.0 compared a linked worktree's
/// HEAD to the *local* default branch, so commits landing on
/// `origin/<defaultBranch>` (PR merges) or `origin/<worktree-branch>`
/// (collaborator pushes) were both invisible to the gutter even after a
/// successful `git fetch`.
///
/// The fix measures `↓N` against the **union** of upstream refs:
/// `origin/<defaultBranch>` is always included so a PR merge surfaces on
/// every worktree; `origin/<branch>` is additionally included when that
/// tracking ref exists so collaborator pushes also surface.
@Suite("GitWorktreeStats.resolveUpstreamRefs — union-of-upstreams", .serialized)
struct GitWorktreeStatsResolveUpstreamRefsTests {

    @Test func homeWorktreeOnDefaultResolvesToSingleRef() async throws {
        let (root, clone, _) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }

        let refs = await GitWorktreeStats.resolveUpstreamRefs(
            worktreePath: clone.path,
            branch: "main",
            defaultBranch: "main"
        )
        #expect(refs == UpstreamRefs(defaultRef: "origin/main"),
                "branch == default → no separate branch ref, avoids \"origin/main + origin/main\"")
    }

    @Test func linkedWorktreeWithTrackedUpstreamIncludesBothRefs() async throws {
        let (root, clone, _) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }

        try shellInRepo("""
            git checkout -b feature && \
            printf 'alpha\\nbeta\\ngamma\\ndelta\\n' > file.txt && \
            git add file.txt && git commit -m 'feature work' && \
            git push -u origin feature && \
            git checkout main
            """, at: clone)

        let wtPath = root.appendingPathComponent("feature-wt").path
        try shellInRepo("git worktree add \(wtPath) feature", at: clone)

        let refs = await GitWorktreeStats.resolveUpstreamRefs(
            worktreePath: wtPath,
            branch: "feature",
            defaultBranch: "main"
        )
        #expect(refs.defaultRef == "origin/main")
        #expect(refs.branchRef == "origin/feature")
        #expect(refs.all == ["origin/main", "origin/feature"])
        #expect(refs.displayLabel == "origin/main + origin/feature")
    }

    @Test func linkedWorktreeWithoutUpstreamKeepsOnlyDefaultRef() async throws {
        // Never-pushed branch: ↓N still tracks origin/<default>, so a
        // PR merge on main surfaces on this scratch worktree too — matches
        // the user's "every worktree that doesn't have the merged commits"
        // mental model.
        let (root, clone, _) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }

        // Create without checking out: git refuses a second worktree on a
        // branch the main checkout already has.
        #expect(try shellInRepo("git branch scratch", at: clone) == 0)
        let wtPath = root.appendingPathComponent("scratch-wt").path
        #expect(try shellInRepo("git worktree add \(wtPath) scratch", at: clone) == 0)

        let refs = await GitWorktreeStats.resolveUpstreamRefs(
            worktreePath: wtPath,
            branch: "scratch",
            defaultBranch: "main"
        )
        #expect(refs == UpstreamRefs(defaultRef: "origin/main"))
        #expect(refs.displayLabel == "origin/main",
                "never-pushed branch → just the default ref; union collapses to one")
    }

    @Test func resolverUsesRepoConfiguredDefaultNotHardcodedMain() async throws {
        // Repo's default branch is `trunk`, not `main`. resolveUpstreamRefs
        // must honor whatever name the caller passes in via `defaultBranch:`
        // — there must be no literal `"main"` fallback at the compute level.
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let upstream = root.appendingPathComponent("upstream.git")
        let clone = root.appendingPathComponent("clone")
        try FileManager.default.createDirectory(at: upstream, withIntermediateDirectories: true)
        try shellInRepo("git init --bare -b trunk", at: upstream)
        let seed = root.appendingPathComponent("seed")
        try FileManager.default.createDirectory(at: seed, withIntermediateDirectories: true)
        try shellInRepo("""
            git init -b trunk && \
            printf 'alpha\\n' > file.txt && \
            git add file.txt && git commit -m init && \
            git remote add origin \(upstream.path) && \
            git push -u origin trunk
            """, at: seed)
        try shellInRepo("git clone \(upstream.path) \(clone.path)", at: root)

        let refs = await GitWorktreeStats.resolveUpstreamRefs(
            worktreePath: clone.path,
            branch: "trunk",
            defaultBranch: "trunk"
        )
        #expect(refs.defaultRef == "origin/trunk",
                "compute must use the repo's actual default, not a hardcoded main")
    }

    /// The scenario from the user's clarifying question: "if another PR
    /// merges, then within 30s it should show up as ↓N on each worktree
    /// that doesn't have those commits". The feature branch's own
    /// upstream didn't move, but origin/main did — the union semantics
    /// mean the merge shows up anyway.
    @Test func prMergeOnDefaultSurfacesOnFeatureBranchWorktree() async throws {
        let (root, clone, upstream) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }

        // Push feature branch, leave the branch pointing at the initial
        // commit — same starting state as someone who branched earlier
        // and is now reviewing their work.
        try shellInRepo("""
            git checkout -b feature && \
            git push -u origin feature && \
            git checkout main
            """, at: clone)

        // Teammate's clone merges a PR by advancing origin/main.
        let other = root.appendingPathComponent("other-clone")
        try shellInRepo("git clone \(upstream.path) \(other.path)", at: root)
        try shellInRepo("""
            printf 'alpha\\nbeta\\ngamma\\ndelta\\n' > file.txt && \
            git add file.txt && git commit -m 'merged PR' && \
            git push origin main
            """, at: other)

        // Our side: fetch all branches.
        try shellInRepo("git fetch --no-tags --prune origin", at: clone)

        let wtPath = root.appendingPathComponent("feature-wt").path
        try shellInRepo("git worktree add \(wtPath) feature", at: clone)

        let refs = await GitWorktreeStats.resolveUpstreamRefs(
            worktreePath: wtPath,
            branch: "feature",
            defaultBranch: "main"
        )
        let stats = try await GitWorktreeStats.compute(
            worktreePath: wtPath,
            upstreamRefs: refs
        )
        #expect(stats.behind == 1,
                "PR merge on origin/main must surface as ↓1 on the feature worktree, even though origin/feature didn't move")
        #expect(stats.ahead == 0)
    }

    /// The other half of the union: a collaborator push to the feature
    /// branch's own upstream still surfaces as ↓N, even when main is
    /// unchanged. `origin/feature` moved; `origin/main` didn't.
    @Test func collaboratorPushToFeatureUpstreamStillSurfaces() async throws {
        let (root, clone, upstream) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }

        try shellInRepo("""
            git checkout -b feature && \
            printf 'alpha\\nbeta\\ngamma\\ndelta\\n' > file.txt && \
            git add file.txt && git commit -m 'feature work' && \
            git push -u origin feature && \
            git checkout main
            """, at: clone)

        // Teammate pushes one more commit onto origin/feature only.
        let other = root.appendingPathComponent("other-clone")
        try shellInRepo("git clone \(upstream.path) \(other.path)", at: root)
        try shellInRepo("""
            git checkout feature && \
            printf 'alpha\\nbeta\\ngamma\\ndelta\\nepsilon\\n' > file.txt && \
            git add file.txt && git commit -m 'add epsilon' && \
            git push origin feature
            """, at: other)

        try shellInRepo("git fetch --no-tags --prune origin", at: clone)

        let wtPath = root.appendingPathComponent("feature-wt").path
        try shellInRepo("git worktree add \(wtPath) feature", at: clone)

        let refs = await GitWorktreeStats.resolveUpstreamRefs(
            worktreePath: wtPath,
            branch: "feature",
            defaultBranch: "main"
        )
        let stats = try await GitWorktreeStats.compute(
            worktreePath: wtPath,
            upstreamRefs: refs
        )
        #expect(stats.behind == 1)
        #expect(stats.ahead == 0)
    }

    /// Both signals fire at once: origin/main advances AND someone pushes
    /// a commit to origin/feature. The union counts distinct commits
    /// once — the user sees a single ↓2, not a double-counted ↓3 or
    /// separate columns that have to be mentally summed.
    @Test func bothSignalsFireAtOnceDedupedByUnion() async throws {
        let (root, clone, upstream) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }

        try shellInRepo("""
            git checkout -b feature && \
            git push -u origin feature && \
            git checkout main
            """, at: clone)

        let other = root.appendingPathComponent("other-clone")
        try shellInRepo("git clone \(upstream.path) \(other.path)", at: root)
        // One commit to origin/main (PR merge).
        try shellInRepo("""
            printf 'beta\\n' > other.txt && \
            git add other.txt && git commit -m 'on main' && \
            git push origin main
            """, at: other)
        // One distinct commit to origin/feature (collaborator push) —
        // branched from the ORIGINAL main, so it doesn't contain main's
        // new commit.
        try shellInRepo("""
            git checkout feature && \
            printf 'gamma\\n' > feat.txt && \
            git add feat.txt && git commit -m 'on feature' && \
            git push origin feature
            """, at: other)

        try shellInRepo("git fetch --no-tags --prune origin", at: clone)

        let wtPath = root.appendingPathComponent("feature-wt").path
        try shellInRepo("git worktree add \(wtPath) feature", at: clone)

        let refs = await GitWorktreeStats.resolveUpstreamRefs(
            worktreePath: wtPath,
            branch: "feature",
            defaultBranch: "main"
        )
        let stats = try await GitWorktreeStats.compute(
            worktreePath: wtPath,
            upstreamRefs: refs
        )
        #expect(stats.behind == 2,
                "two distinct commits — one on origin/main, one on origin/feature — should count as ↓2 via union, not double-counted as ↓3")
        #expect(stats.ahead == 0)
    }
}

@Suite("""
@spec DIVERGE-3.1: The application shall compute the ahead and behind counts against the upstream refs from `DIVERGE-3.0`. When there is a single ref, the application shall run one `git rev-list --left-right --count HEAD...<ref>` and read the left count as ahead and the right count as behind. When there are two refs, the application shall run `git rev-list --count <refs> ^HEAD` for behind and `git rev-list --count HEAD ^<refs>` for ahead; `rev-list` natively dedupes, so a commit reachable from both upstream refs is counted once.
""")
struct GitWorktreeStatsRevListTests {
    private static func stubDiffAndStatus(_ executor: FakeCLIExecutor, diffBase: String) {
        executor.stub(command: "git", args: ["diff", "--shortstat", "--no-ext-diff", "--no-textconv", "\(diffBase)...HEAD", "--"],
                      output: .init(stdout: "", stderr: "", exitCode: 0))
        executor.stub(command: "git", args: ["-c", "core.quotePath=true", "--no-optional-locks", "status", "--porcelain=v2", "--branch", "--no-ahead-behind"],
                      output: .init(stdout: "", stderr: "", exitCode: 0))
    }

    @Test func singleRefCountsAheadAndBehindInOneChild() async throws {
        let executor = FakeCLIExecutor()
        executor.stub(command: "git", args: ["rev-list", "--left-right", "--count", "HEAD...origin/main"],
                      output: .init(stdout: "2\t3\n", stderr: "", exitCode: 0))
        Self.stubDiffAndStatus(executor, diffBase: "origin/main")

        let stats = try await GitWorktreeStats.compute(
            worktreePath: "/wt",
            upstreamRefs: UpstreamRefs(defaultRef: "origin/main"),
            deadline: nil,
            using: executor
        )

        #expect(stats.ahead == 2)
        #expect(stats.behind == 3)
        #expect(executor.invocations.filter { $0.args.first == "rev-list" }.count == 1)
        #expect(executor.invocations.count == 3)
    }

    @Test func unionOfTwoRefsKeepsSeparateAheadAndBehindChildren() async throws {
        let executor = FakeCLIExecutor()
        executor.stub(command: "git", args: ["rev-list", "--count", "origin/main", "origin/feature", "^HEAD"],
                      output: .init(stdout: "3\n", stderr: "", exitCode: 0))
        executor.stub(command: "git", args: ["rev-list", "--count", "HEAD", "^origin/main", "^origin/feature"],
                      output: .init(stdout: "2\n", stderr: "", exitCode: 0))
        Self.stubDiffAndStatus(executor, diffBase: "origin/feature")

        let stats = try await GitWorktreeStats.compute(
            worktreePath: "/wt",
            upstreamRefs: UpstreamRefs(defaultRef: "origin/main", branchRef: "origin/feature"),
            deadline: nil,
            using: executor
        )

        #expect(stats.ahead == 2)
        #expect(stats.behind == 3)
        #expect(executor.invocations.filter { $0.args.first == "rev-list" }.count == 2)
    }

    @Test func singleRefRejectsMalformedLeftRightOutput() async throws {
        let executor = FakeCLIExecutor()
        executor.stub(command: "git", args: ["rev-list", "--left-right", "--count", "HEAD...origin/main"],
                      output: .init(stdout: "2\n", stderr: "", exitCode: 0))
        Self.stubDiffAndStatus(executor, diffBase: "origin/main")

        await #expect(throws: GitWorktreeStatsError.unparseableRevList("2\n")) {
            try await GitWorktreeStats.compute(
                worktreePath: "/wt",
                upstreamRefs: UpstreamRefs(defaultRef: "origin/main"),
                deadline: nil,
                using: executor
            )
        }
    }

    @Test func singleRefMatchesSeparateCountsInARealRepo() async throws {
        let (root, clone, _) = try makeClonedRepo()
        defer { try? FileManager.default.removeItem(at: root) }
        let other = root.appendingPathComponent("other-clone")
        try shellInRepo("git clone \(root.appendingPathComponent("upstream.git").path) \(other.path)", at: root)
        try shellInRepo("""
            printf 'omega\\n' >> file.txt && git add file.txt && git commit -m 'omega' && \
            git push origin main
            """, at: other)
        try shellInRepo("""
            git fetch origin && \
            printf 'local\\n' > local.txt && git add local.txt && git commit -m 'local one' && \
            printf 'more\\n' >> local.txt && git add local.txt && git commit -m 'local two'
            """, at: clone)

        let stats = try await GitWorktreeStats.compute(
            worktreePath: clone.path,
            upstreamRefs: UpstreamRefs(defaultRef: "origin/main")
        )
        // A duplicated ref takes the separate-children path; rev-list
        // dedupes it, so both paths must agree.
        let separate = try await GitWorktreeStats.compute(
            worktreePath: clone.path,
            upstreamRefs: UpstreamRefs(defaultRef: "origin/main", branchRef: "origin/main")
        )

        #expect(stats.ahead == 2)
        #expect(stats.behind == 1)
        #expect(stats.ahead == separate.ahead)
        #expect(stats.behind == separate.behind)
    }
}
