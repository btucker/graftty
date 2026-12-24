import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

struct UnfinishedMergeStatsTests {
    @Test("@spec DIVERGE-3.7: While MERGE_HEAD exists in a worktree's own Git directory, including a linked worktree's, the application shall report an unfinished merge, ignore the file for one minute after HEAD moves to the commit that completes the merge, spawn Git for this only within a minute of HEAD moving, and carry it to paired clients.")
    func reportsAnUnfinishedMergeUntilItIsCommittedOrAborted() async throws {
        let (root, clone, _) = try await makeClonedRepoOffMain()
        defer { try? FileManager.default.removeItem(at: root) }
        let linked = root.appendingPathComponent("linked")
        try #require(try await shellInRepoOffMain("""
            git worktree add -q -b linked \(linked.path) && \
            printf 'main\\n' > file.txt && git commit -qam main
            """, at: clone) == 0)
        try #require(try await shellInRepoOffMain("printf 'linked\\n' > file.txt && git commit -qam linked", at: linked) == 0)

        func stats(_ worktree: URL) async throws -> WorktreeStats {
            try await GitWorktreeStats.compute(worktreePath: worktree.path, upstreamRefs: UpstreamRefs(defaultRef: "origin/main"))
        }
        #expect(try await !stats(linked).mergeInProgress)
        #expect(try await stats(linked).toWire().mergeInProgress == nil)

        // Git keeps a linked worktree's MERGE_HEAD beside its own HEAD, not in the shared directory.
        #expect(try await shellInRepoOffMain("git merge -q main", at: linked) != 0)
        #expect(try await stats(linked).mergeInProgress)
        #expect(try await stats(linked).toWire().mergeInProgress == true)
        #expect(try await !stats(clone).mergeInProgress)

        try #require(try await shellInRepoOffMain("git merge --abort", at: linked) == 0)
        #expect(try await !stats(linked).mergeInProgress)

        // Resolving the conflict is not enough: the merge still has to be committed.
        #expect(try await shellInRepoOffMain("git merge -q main", at: linked) != 0)
        try #require(try await shellInRepoOffMain("printf 'both\\n' > file.txt && git add file.txt", at: linked) == 0)
        #expect(try await stats(linked).mergeInProgress)
        try #require(try await shellInRepoOffMain("git commit -q --no-edit", at: linked) == 0)
        #expect(try await !stats(linked).mergeInProgress)

        // The main checkout keeps MERGE_HEAD directly in .git.
        try #require(try await shellInRepoOffMain("git merge -q --no-commit --no-ff linked", at: clone) == 0)
        #expect(try await stats(clone).mergeInProgress)
        #expect(try await !stats(linked).mergeInProgress)
    }

    /// Git logs a clean merge's new HEAD, which triggers a refresh, before its diffstat and
    /// post-merge hook, and removes MERGE_HEAD only after both (DIVERGE-3.7). If the hook is
    /// interrupted, the file stays and Git refuses other merges until this one is concluded.
    /// Git dates the commit before its editor and hooks run, so an old date does not mean HEAD moved long ago.
    @Test(arguments: [
        (datedAgo: 0, headMovedAgo: 0, unfinished: false),
        (datedAgo: 3600, headMovedAgo: 0, unfinished: false),
        (datedAgo: 3600, headMovedAgo: 3600, unfinished: true),
    ])
    func aMergeAlreadyInHEADIsUnfinishedOnlyIfMergeHeadStays(datedAgo: Int, headMovedAgo: Int, unfinished: Bool) async throws {
        let (root, clone, _) = try await makeClonedRepoOffMain()
        defer { try? FileManager.default.removeItem(at: root) }
        let datedAt = Int(Date().timeIntervalSince1970) - datedAgo
        // The hook keeps the MERGE_HEAD it can still see, to restore the state a refresh finds while it runs.
        try #require(try await shellInRepoOffMain("""
            git switch -qc feature && git commit -q --allow-empty -m feature && git switch -q main && mkdir -p .git/hooks && \
            printf '#!/bin/sh\\ncp .git/MERGE_HEAD .git/seen\\n' > .git/hooks/post-merge && chmod +x .git/hooks/post-merge && \
            GIT_COMMITTER_DATE='@\(datedAt) +0000' git -c core.hooksPath=.git/hooks merge -q --no-ff --no-edit feature && mv .git/seen .git/MERGE_HEAD
            """, at: clone) == 0)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -Double(headMovedAgo))],
                                              ofItemAtPath: clone.appendingPathComponent(".git/logs/HEAD").path)
        #expect(GitWorktreeStats.hasMergeInProgress(worktreePath: clone.path))
        let stats = try await GitWorktreeStats.compute(worktreePath: clone.path, upstreamRefs: UpstreamRefs(defaultRef: "origin/main"))
        #expect(stats.mergeInProgress == unfinished)
    }

    @Test func anUnfinishedMergeAloneIsWorthShowing() {
        #expect(!WorktreeStats(ahead: 0, behind: 0, insertions: 0, deletions: 0, mergeInProgress: true).isEmpty)
    }
}
