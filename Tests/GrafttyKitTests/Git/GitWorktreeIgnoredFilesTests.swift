import Foundation
import GrafttyProtocol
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

        #expect(await GitWorktreeIgnoredFiles.list(worktreePath: worktree, mainCheckoutPath: repo.path)
            == WorktreeIgnoredFiles(files: [".env", "config/.env"], generated: ["node_modules"]))
        #expect(await GitWorktreeIgnoredFiles.list(worktreePath: repo.path, mainCheckoutPath: repo.path) == WorktreeIgnoredFiles())

        // Git needs no force here, so nothing else would warn the user.
        try await GitWorktreeRemove.remove(repoPath: repo.path, worktreePath: worktree)
        #expect(!FileManager.default.fileExists(atPath: worktree + "/.env"))
    }

    @Test("""
    @spec GIT-4.37: When the application lists the ignored files that deleting a worktree removes, it shall list each file or folder a tool can't make again, name build output and caches once each on a separate line, and leave out symbolic links and files identical to the main checkout's.
    """)
    func separatesWhatWouldBeLostFromWhatToolsMakeAgain() throws {
        let root = try makeTempDir(prefix: "graftty-ignored-sorting")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try shellInRepo("""
        mkdir -p main task/data task/a/__pycache__ task/.odd-cache task/notes && printf same | tee main/.env > task/.env \
        && printf old > main/.env.local && printf new > task/.env.local && ln -s ../main task/shared && ln -s ../main task/node_modules \
        && touch task/.odd-cache/CACHEDIR.TAG task/.DS_Store
        """, at: root) == 0)
        let paths = [".DS_Store", ".env", ".env.local", ".odd-cache/CACHEDIR.TAG", ".odd-cache/1/", "a/__pycache__/",
                     "b/__pycache__/", "data/", "app.tsbuildinfo", "shared", "node_modules", "notes/todo.md"]
        #expect(GitWorktreeIgnoredFiles.sorted(paths, worktreePath: root.path + "/task", mainCheckoutPath: root.path + "/main")
            == WorktreeIgnoredFiles(files: [".env.local", "notes/todo.md", "data/"],
                                    generated: [".odd-cache", "__pycache__", "app.tsbuildinfo"]))
    }

    /// The list has little time, and it needs no sign-in or signing program.
    @Test func listingDoesNotWaitForPersonalSettings() async throws {
        let root = try makeTempDir(prefix: "graftty-ignored-settings")
        defer { try? FileManager.default.removeItem(at: root) }
        let git = root.appendingPathComponent("git")
        try Data("""
        #!/bin/sh
        case "$*" in *--show-scope*) exec sleep 60 ;; esac
        printf '!! .env\\0'
        """.utf8).write(to: git)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: git.path)
        let runner = CLIRunner(resolver: ExecutablePathResolver(path: root.path))
        #expect(await GitWorktreeIgnoredFiles.list(worktreePath: root.path, mainCheckoutPath: root.path, timeout: .seconds(20), using: runner)
            == WorktreeIgnoredFiles(files: [".env"]))
    }

    /// The confirmation stops waiting for a host after a fixed time. A slow file list
    /// must not also cost it the processes, which the same answer carries.
    @Test func givesUpBeforeTheConfirmationStopsWaiting() {
        #expect(GitWorktreeIgnoredFiles.defaultTimeout < WorktreeDeletionPreview.answerTimeout)
        #expect(GitWorktreeIgnoredFiles.sorted([".env"], worktreePath: "/w", mainCheckoutPath: "/m", deadline: .now - .seconds(1)) == nil)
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

        #expect(await GitWorktreeIgnoredFiles.list(worktreePath: repo.path, mainCheckoutPath: repo.path) == WorktreeIgnoredFiles())
        #expect(try Data(contentsOf: index) == before)
    }

    @Test func missingWorktreeIsUnknownRatherThanEmpty() async {
        #expect(await GitWorktreeIgnoredFiles.list(worktreePath: "/nonexistent/worktree", mainCheckoutPath: "/nonexistent") == nil)
    }
}
