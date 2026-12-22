import Foundation
import GrafttyTestSupport
import Testing
@testable import GrafttyKit

@Suite("Ignored files in a worktree that will be deleted")
struct GitWorktreeIgnoredFilesTests {
    @Test func listsExactlyTheFilesGitDeletesWithoutRefusing() async throws {
        let root = try makeTempDir(prefix: "graftty-ignored-files")
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = root.appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        #expect(try shellInRepo("""
        git init -b main && printf '.env\\nnode_modules/\\n' > .gitignore && mkdir config && touch config/app.json \
        && git add . && git commit -m initial && git worktree add ../task -b task && cd ../task \
        && mkdir node_modules && touch node_modules/a.js .env 'config/.env'
        """, at: repo) == 0)
        let worktree = root.appendingPathComponent("task").path

        #expect(await GitWorktreeIgnoredFiles.list(worktreePath: worktree) == [".env", "config/.env", "node_modules/"])
        #expect(await GitWorktreeIgnoredFiles.list(worktreePath: repo.path) == [])

        // Git needs no force here, so nothing else would warn the user.
        try await GitWorktreeRemove.remove(repoPath: repo.path, worktreePath: worktree)
        #expect(!FileManager.default.fileExists(atPath: worktree + "/.env"))
    }

    /// A plain `git status` holds `index.lock` while it runs, so an agent's commit in
    /// that worktree would fail. It then saves the index, which shows that it took the lock.
    @Test func listingDoesNotLockTheIndex() async throws {
        let repo = try makeTempDir(prefix: "graftty-ignored-files-lock")
        defer { try? FileManager.default.removeItem(at: repo) }
        #expect(try shellInRepo("git init -b main && touch file && git add . && git commit -m initial", at: repo) == 0)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)],
                                              ofItemAtPath: repo.path + "/file")
        let index = repo.appendingPathComponent(".git/index")
        let before = try Data(contentsOf: index)

        #expect(await GitWorktreeIgnoredFiles.list(worktreePath: repo.path) == [])
        #expect(try Data(contentsOf: index) == before)
    }

    @Test func missingWorktreeIsUnknownRatherThanEmpty() async {
        #expect(await GitWorktreeIgnoredFiles.list(worktreePath: "/nonexistent/worktree") == nil)
    }
}
