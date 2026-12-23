import Foundation
import GrafttyTestSupport
import Testing
@testable import GrafttyKit

@Suite("""
@spec GIT-5.56: When the application creates a worktree under `<repoPath>/.worktrees/` and Git does not already ignore that directory, the application shall append `.worktrees/` to `info/exclude` in the repository's common Git directory without repeating an existing entry or changing a tracked file, and shall continue creation if the file cannot be updated.
""", .serialized)
struct GitWorktreeExcludeTests {
    private struct Fixture {
        let root: URL
        var repo: URL { root.appendingPathComponent("repo", isDirectory: true) }
        var exclude: URL { repo.appendingPathComponent(".git/info/exclude") }

        init(setup: String = "true") throws {
            root = try makeTempDir(prefix: "graftty-worktree-exclude")
            try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
            #expect(try shellInRepo("git init -b main && git commit --allow-empty -m initial && \(setup)", at: repo) == 0)
        }

        func add(_ name: String, in checkout: URL? = nil) async throws {
            let checkout = checkout ?? repo
            try await GitWorktreeAdd.add(repoPath: checkout.path, worktreePath: checkout.path + "/.worktrees/" + name,
                                         branch: .createNew(name: name), startPoint: nil)
        }

        func status(at checkout: URL? = nil) async throws -> String {
            try await GitRunner.run(args: ["status", "--porcelain"], at: (checkout ?? repo).path)
        }

        func entries() throws -> Int {
            try String(contentsOf: exclude, encoding: .utf8).components(separatedBy: "\n").filter { $0 == ".worktrees/" }.count
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func createdWorktreesStayOutOfStatusWithOneEntry() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        // A last line without a newline must not merge with the new entry.
        try "*.scratch".write(to: fixture.exclude, atomically: true, encoding: .utf8)
        try await fixture.add("one")
        try await fixture.add("two")
        #expect(try await fixture.status().isEmpty)
        #expect(try String(contentsOf: fixture.exclude, encoding: .utf8) == "*.scratch\n.worktrees/\n")
    }

    @Test func concurrentCreationsAddOneEntry() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { await GitWorktreeExclude.ensure(repoPath: fixture.repo.path) } }
        }
        #expect(try fixture.entries() == 1)
    }

    @Test func linkedCheckoutUsesTheCommonGitDirectory() async throws {
        let fixture = try Fixture(setup: "git worktree add ../linked -b linked && rm -rf .git/info")
        defer { fixture.remove() }
        let linked = fixture.root.appendingPathComponent("linked", isDirectory: true)
        try await fixture.add("nested", in: linked)
        #expect(try fixture.entries() == 1)
        #expect(try await fixture.status(at: linked).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: fixture.repo.path + "/.git/worktrees/linked/info/exclude"))
    }

    @Test(arguments: [".worktrees", "/.worktrees/", ".worktrees/"])
    func projectThatAlreadyIgnoresTheDirectoryIsUnchanged(pattern: String) async throws {
        let fixture = try Fixture(setup: "echo '\(pattern)' > .gitignore && git add . && git commit -m ignore")
        defer { fixture.remove() }
        let before = try? Data(contentsOf: fixture.exclude)
        try await fixture.add("one")
        #expect(try await fixture.status().isEmpty)
        #expect((try? Data(contentsOf: fixture.exclude)) == before)
    }

    @Test func projectThatReincludesTheDirectoryGetsOneEntry() async throws {
        let fixture = try Fixture(setup: "echo '!.worktrees/' > .gitignore && git add . && git commit -m reinclude")
        defer { fixture.remove() }
        try await fixture.add("one")
        try await fixture.add("two")
        #expect(try fixture.entries() == 1)
    }

    @Test func worktreeElsewhereLeavesTheFileAlone() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let before = try? Data(contentsOf: fixture.exclude)
        try await GitWorktreeAdd.add(repoPath: fixture.repo.path, worktreePath: fixture.root.path + "/outside",
                                     branch: .createNew(name: "outside"), startPoint: nil)
        #expect((try? Data(contentsOf: fixture.exclude)) == before)
    }

    /// A Dev Container can write the shared Git directory, so the host must
    /// not append through a link it finds there.
    @Test func linkedExcludeFileIsNotFollowedAndCreationContinues() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let target = fixture.root.appendingPathComponent("target")
        try "keep".write(to: target, atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(at: fixture.exclude)
        try FileManager.default.createSymbolicLink(at: fixture.exclude, withDestinationURL: target)
        try await fixture.add("one")
        #expect(FileManager.default.fileExists(atPath: fixture.repo.path + "/.worktrees/one/.git"))
        #expect(try String(contentsOf: target, encoding: .utf8) == "keep")
    }
}
