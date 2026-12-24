import Foundation
import Testing
#if canImport(Glibc)
import Glibc
#endif
@testable import GrafttyKit
import GrafttyKitTestSupport
import GrafttyTestSupport

@Suite("Git metadata fingerprints for polling hosts")
struct GitMetadataFingerprintTests {
    @Test("@spec GIT-2.15: When a linked worktree's index, reflog or lock files change and its repository does not use reftable storage, the Linux worktree monitor shall not report a change to the repository's worktree list; it shall report one when a worktree is added, removed, locked, moved, or switches branch.")
    func registrationsIgnoreIndexWrites() throws {
        let (root, repo) = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let feature = root.appendingPathComponent("feature")
        try #require(try shellInRepo("git worktree add -b feature \(feature.path)", at: repo) == 0)
        let directory = repo.path + "/.git/worktrees"
        let before = WorktreeRegistrationFingerprint(directory: directory)

        try "staged\n".write(to: feature.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        try #require(try shellInRepo("git add new.txt && git commit -m staged", at: feature) == 0)
        #expect(WorktreeRegistrationFingerprint(directory: directory) == before)

        try #require(try shellInRepo("git switch -c other", at: feature) == 0)
        let switched = WorktreeRegistrationFingerprint(directory: directory)
        #expect(switched != before)
        try #require(try shellInRepo("git worktree lock \(feature.path)", at: repo) == 0)
        let locked = WorktreeRegistrationFingerprint(directory: directory)
        #expect(locked != switched)
        try #require(try shellInRepo("git worktree add -b second \(root.path)/second", at: repo) == 0)
        let added = WorktreeRegistrationFingerprint(directory: directory)
        #expect(added != locked)
        try #require(try shellInRepo("git worktree remove \(root.path)/second", at: repo) == 0)
        #expect(WorktreeRegistrationFingerprint(directory: directory) != added)
    }

    @Test("@spec GIT-2.16: While remote-tracking refs are unchanged, the Linux worktree monitor shall inspect only their directories, and it shall detect any created, updated or deleted ref regardless of how many exist.")
    func refTreeDetectsEveryChangeFromDirectoriesAlone() throws {
        let (root, repo) = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let origin = repo.appendingPathComponent(".git/refs/remotes/origin")
        try #require(try shellInRepo("git update-ref refs/remotes/origin/main HEAD", at: repo) == 0)
        let head = try String(contentsOf: origin.appendingPathComponent("main"), encoding: .utf8)
        // More refs than the previous 4,096-entry limit.
        for index in 0..<4_200 {
            try Data(head.utf8).write(to: origin.appendingPathComponent("b\(index)"))
        }
        var tree = RefDirectoryFingerprint(root: repo.path + "/.git/refs/remotes")
        #expect(tree.directoryCount == 2)
        #expect(tree.refresh() == false)

        func git(_ command: String) throws { try #require(try shellInRepo(command, at: repo) == 0) }
        try git("git commit --allow-empty -m next && git update-ref refs/remotes/origin/b4199 HEAD")
        #expect(tree.refresh() == true)
        #expect(tree.refresh() == false)
        try git("git update-ref refs/remotes/origin/team/nested/topic HEAD")
        #expect(tree.refresh() == true)
        #expect(tree.directoryCount == 4)
        try git("git update-ref refs/remotes/origin/team/nested/topic HEAD~1")
        #expect(tree.refresh() == true)
        try git("git update-ref -d refs/remotes/origin/b7")
        #expect(tree.refresh() == true)
        #expect(tree.refresh() == false)
    }

    @Test func refTreeNoticesADirectoryCreatedLater() throws {
        let root = try makeTempDir(prefix: "graftty-ref-tree")
        defer { try? FileManager.default.removeItem(at: root) }
        var tree = RefDirectoryFingerprint(root: root.path + "/remotes")
        #expect(tree.refresh() == false)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("remotes/origin"), withIntermediateDirectories: true)
        #expect(tree.refresh() == true)
        #expect(tree.directoryCount == 2)
    }

    /// A reftable repository keeps `HEAD` in its ref table, not in the `HEAD` file.
    @Test func registrationsNoticeAReftableBranchSwitch() throws {
        let root = try makeTempDir(prefix: "graftty-reftable")
        defer { try? FileManager.default.removeItem(at: root) }
        let table = root.appendingPathComponent("feature/reftable/tables.list")
        try FileManager.default.createDirectory(at: table.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("one.ref\n".utf8).write(to: table, options: .atomic)
        let before = WorktreeRegistrationFingerprint(directory: root.path)
        try Data("two.ref\n".utf8).write(to: table, options: .atomic)
        #expect(WorktreeRegistrationFingerprint(directory: root.path) != before)
    }

    /// Linux can give two changes the same timestamp when they are a few milliseconds apart.
    @Test func refTreeDetectsAChangeRightAfterAScan() throws {
        let root = try makeTempDir(prefix: "graftty-ref-ticks")
        defer { try? FileManager.default.removeItem(at: root) }
        var tree = RefDirectoryFingerprint(root: root.path)
        for index in 0..<50 {
            try Data("one\n".utf8).write(to: root.appendingPathComponent("a\(index)"))
            #expect(tree.refresh() == true)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("team\(index)"), withIntermediateDirectories: false)
            #expect(tree.refresh() == true)
            try Data("two\n".utf8).write(to: root.appendingPathComponent("a\(index)"), options: .atomic)
            #expect(tree.refresh() == true)
            #expect(tree.refresh() == false)
        }
        #expect(tree.directoryCount == 51)
    }

    #if os(Linux)
    /// macOS treats these two spellings as one file.
    @Test func namesThatSwiftConsidersEqualStaySeparate() throws {
        let root = try makeTempDir(prefix: "graftty-git-names")
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["caf\u{00E9}", "cafe\u{0301}"] {
            try #require(mkdir(root.path + "/" + name, 0o755) == 0)
            try Data("ref: refs/heads/\(name)\n".utf8).write(to: root.appendingPathComponent(name + "/HEAD"))
        }
        let before = WorktreeRegistrationFingerprint(directory: root.path)
        #expect(WorktreeRegistrationFingerprint(directory: root.path) == before)
        var tree = RefDirectoryFingerprint(root: root.path)
        #expect(tree.directoryCount == 3)
        #expect(tree.refresh() == false)
        for name in ["caf\u{00E9}", "cafe\u{0301}"] {
            try Data("other\n".utf8).write(to: root.appendingPathComponent(name + "/topic"))
            #expect(tree.refresh() == true)
            #expect(tree.refresh() == false)
        }
    }

    @Test func worktreeThatReusesAMovedPathIsWatched() async throws {
        let (root, repo) = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("a"), moved = root.appendingPathComponent("b")
        try #require(try shellInRepo("git worktree add -b one \(original.path)", at: repo) == 0)
        let events = MonitorEvents()
        let monitor = WorktreeMonitor(watchContents: true)
        monitor.delegate = events
        defer { monitor.stopAll() }
        func install(_ worktrees: [URL]) {
            monitor.installRepoWatchers(repo: RepoEntry(path: repo.path, displayName: "repo",
                worktrees: worktrees.map { WorktreeEntry(path: $0.path, branch: "any") }))
        }
        install([original])
        try #require(try shellInRepo("git worktree move \(original.path) \(moved.path) && git worktree add -b two \(original.path)", at: repo) == 0)
        install([original, moved])
        try await Task.sleep(for: .milliseconds(1_500))
        for worktree in [original, moved] {
            events.reset()
            try "staged\n".write(to: worktree.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
            try #require(try shellInRepo("git add new.txt", at: worktree) == 0)
            try await Task.sleep(for: .milliseconds(1_500))
            #expect(Set(events.contents) == [worktree.path])
        }
    }
    #endif

    /// Runs on Linux too, unlike `WorktreeMonitorTests`.
    @Test func stagingInOneWorktreeReportsOnlyThatWorktree() async throws {
        let (root, repo) = try repository()
        defer { try? FileManager.default.removeItem(at: root) }
        let feature = root.appendingPathComponent("feature")
        try #require(try shellInRepo("git worktree add -b feature \(feature.path)", at: repo) == 0)
        let events = MonitorEvents()
        let monitor = WorktreeMonitor(watchContents: true)
        monitor.delegate = events
        monitor.installRepoWatchers(repo: RepoEntry(path: repo.path, displayName: "repo", worktrees: [
            WorktreeEntry(path: repo.path, branch: "main"), WorktreeEntry(path: feature.path, branch: "feature"),
        ]))
        defer { monitor.stopAll() }
        // Let creation events drain before the change under test.
        try await Task.sleep(for: .milliseconds(1_500))
        events.reset()

        try "staged\n".write(to: feature.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        try #require(try shellInRepo("git add new.txt", at: feature) == 0)
        let deadline = ContinuousClock.now + .seconds(5)
        while events.contents.isEmpty, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        // One more polling interval catches a late repository-wide event.
        try await Task.sleep(for: .milliseconds(1_200))
        #if os(Linux)
        #expect(Set(events.contents) == [feature.path])
        #else
        // The main checkout's recursive stream also sees `.git/worktrees`.
        #expect(events.contents.contains(feature.path))
        #endif
        #expect(events.repositories.isEmpty)

        #if os(Linux)
        // Polling has no event for a commit that leaves the index alone.
        events.reset()
        try #require(try shellInRepo("git commit --allow-empty -m empty && git commit --allow-empty -m again", at: feature) == 0)
        let commitDeadline = ContinuousClock.now + .seconds(5)
        while events.contents.isEmpty, ContinuousClock.now < commitDeadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(Set(events.contents) == [feature.path])
        #endif

        try #require(try shellInRepo("git update-ref refs/remotes/origin/main HEAD", at: repo) == 0)
        let refDeadline = ContinuousClock.now + .seconds(5)
        while events.origins.isEmpty, ContinuousClock.now < refDeadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(events.origins.first == repo.path)

        #if os(Linux)
        events.reset()
        let table = repo.appendingPathComponent(".git/reftable/tables.list")
        try FileManager.default.createDirectory(at: table.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("one.ref\n".utf8).write(to: table, options: .atomic)
        try await Task.sleep(for: .milliseconds(1_500))
        #expect(Set(events.origins) == [repo.path])
        #endif
    }

    private func repository() throws -> (root: URL, repo: URL) {
        let root = try makeTempDir(prefix: "graftty-git-metadata")
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try #require(try shellInRepo("git init -b main && git commit --allow-empty -m initial", at: repo) == 0)
        return (root, repo)
    }
}

private final class MonitorEvents: WorktreeMonitorDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: (repositories: [String], contents: [String], origins: [String]) = ([], [], [])
    var repositories: [String] { lock.withLock { recorded.repositories } }
    var contents: [String] { lock.withLock { recorded.contents } }
    var origins: [String] { lock.withLock { recorded.origins } }
    func reset() { lock.withLock { recorded = ([], [], []) } }
    func worktreeMonitorDidDetectChange(_ monitor: WorktreeMonitor, repoPath: String) {
        lock.withLock { recorded.repositories.append(repoPath) }
    }
    func worktreeMonitorDidDetectDeletion(_ monitor: WorktreeMonitor, worktreePath: String) {}
    func worktreeMonitorDidDetectBranchChange(_ monitor: WorktreeMonitor, worktreePath: String) {}
    func worktreeMonitorDidDetectOriginRefChange(_ monitor: WorktreeMonitor, repoPath: String) {
        lock.withLock { recorded.origins.append(repoPath) }
    }
    func worktreeMonitorDidDetectContentChange(_ monitor: WorktreeMonitor, worktreePath: String) {
        lock.withLock { recorded.contents.append(worktreePath) }
    }
}
