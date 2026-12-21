import Foundation
import Testing
@testable import GrafttyKit
import GrafttyTestSupport

struct CodexProjectTrustTests {
    private func makeMirror(in root: URL) throws -> CodexHomeMirror {
        let mirror = CodexHomeMirror(sourceDirectory: root.appendingPathComponent("source"),
                                     mirrorDirectory: root.appendingPathComponent("managed"))
        try mirror.rebuild()
        return mirror
    }

    private func makeWorktree(in root: URL) throws -> (repo: String, worktree: String, metadata: String) {
        let repo = CanonicalPath.canonicalize(root.path)
        let worktree = repo + "/.worktrees/feature.1"
        let metadata = repo + "/.git/worktrees/feature"
        for path in [worktree, metadata] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        try "gitdir: ../../.git/worktrees/feature\n".write(toFile: worktree + "/.git", atomically: true, encoding: .utf8)
        try "../..\n".write(toFile: metadata + "/commondir", atomically: true, encoding: .utf8)
        try "../../../.worktrees/feature.1/.git\n".write(toFile: metadata + "/gitdir", atomically: true, encoding: .utf8)
        return (repo, worktree, metadata)
    }

    @Test("@spec TEAM-10.30: When managed Codex starts inside a linked worktree of a trusted main checkout, the application shall pass launch-only trust for the exact subdirectory while respecting explicit denials and repository boundaries.")
    func linkedSubdirectory() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (repo, worktree, _) = try makeWorktree(in: root)
        let parent = worktree + "/Packages"
        let cwd = parent + "/My App"
        try FileManager.default.createDirectory(atPath: cwd, withIntermediateDirectories: true)
        let mirror = try makeMirror(in: root)
        let source = mirror.sourceDirectory.appendingPathComponent("config.toml")
        let trusted = "[projects.'\(repo)']\ntrust_level = 'trusted'\n"
        for path in [worktree, parent, cwd] {
            try (trusted + "[projects.'\(path)']\ntrust_level = 'untrusted'\n")
                .write(to: source, atomically: true, encoding: .utf8)
            try mirror.rebuild()
            #expect(try mirror.worktreeTrustOverride(at: cwd) == nil)
        }
        try trusted.write(to: source, atomically: true, encoding: .utf8)
        try mirror.rebuild()
        #expect(try mirror.worktreeTrustOverride(at: cwd) == "projects={ \"\(cwd)\" = { trust_level = \"trusted\" } }")
        try (trusted + "[projects.'\(worktree)']\ntrust_level = 'trusted'\n")
            .write(to: source, atomically: true, encoding: .utf8)
        try mirror.rebuild()
        #expect(try mirror.worktreeTrustOverride(at: cwd) != nil)
        #expect(try mirror.worktreeTrustOverride(at: worktree) == nil)

        try "gitdir: missing\n".write(toFile: parent + "/.git", atomically: true, encoding: .utf8)
        #expect(try mirror.worktreeTrustOverride(at: cwd) == nil)
    }

    @Test("@spec TEAM-10.28: When managed Codex starts in a linked Git worktree of a trusted main checkout, the application shall pass trust for that launch only, respecting explicit worktree decisions.")
    func linkedWorktree() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (repo, worktree, metadata) = try makeWorktree(in: root)
        let mirror = try makeMirror(in: root)
        let source = mirror.sourceDirectory.appendingPathComponent("config.toml")
        let managed = mirror.mirrorDirectory.appendingPathComponent("config.toml")
        let trusted = "[projects.'\(repo)']\ntrust_level = 'trusted' # user choice\n"
        try trusted.write(to: source, atomically: true, encoding: .utf8)
        try mirror.rebuild()
        #expect(try mirror.worktreeTrustOverride(at: worktree) == "projects={ \"\(worktree)\" = { trust_level = \"trusted\" } }")
        #expect(try mirror.worktreeTrustOverride(at: repo) == nil)
        #expect(try String(contentsOf: managed, encoding: .utf8) == trusted)
        #expect(try String(contentsOf: source, encoding: .utf8) == trusted)

        for config in [
            trusted + "[projects.\"\(worktree)\"]\ntrust_level = \"untrusted\"\n",
            "projects.'\(worktree)'.trust_level = 'untrusted'\n" + trusted,
            "[projects.'\(repo)']\ntrust_level = 'untrusted'\n",
            "instructions = '''\n" + trusted + "'''\n",
            "[projects.'\(repo)/sibling']\ntrust_level = 'trusted'\n",
            "",
        ] {
            try config.write(to: source, atomically: true, encoding: .utf8)
            try mirror.rebuild()
            #expect(try mirror.worktreeTrustOverride(at: worktree) == nil)
        }
        // A .git file alone cannot confer trust from an unrelated checkout.
        try trusted.write(to: source, atomically: true, encoding: .utf8)
        try mirror.rebuild()
        try "/other/.git\n".write(toFile: metadata + "/gitdir", atomically: true, encoding: .utf8)
        #expect(try mirror.worktreeTrustOverride(at: worktree) == nil)
    }

    @Test("An upgrade with no project baseline keeps managed denials and discards ambiguous approvals.",
          arguments: [
              "[projects.'/repo/wt']\ntrust_level = 'untrusted'\n[projects.'/removed']\ntrust_level = 'trusted'",
              "projects.'/repo/wt' = { trust_level = 'untrusted' }",
              "projects = { '/repo/wt' = { label = 'one, two', trust_level = 'untrusted' }, '/removed' = { trust_level = 'trusted' } }",
          ])
    func missingBaseline(denial: String) throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let mirror = try makeMirror(in: root)
        try FileManager.default.removeItem(at: mirror.mirrorDirectory.appendingPathComponent(".graftty-durable-projects.json"))
        let managed = mirror.mirrorDirectory.appendingPathComponent("config.toml")
        try denial.write(to: managed, atomically: true, encoding: .utf8)
        try mirror.rebuild()
        let result = try String(contentsOf: managed, encoding: .utf8)
        #expect(result.contains("[projects.\"/repo/wt\"]\ntrust_level = \"untrusted\""))
        #expect(!result.contains("/removed"))
    }

    @Test("A managed denial takes precedence over an unchanged durable approval.")
    func localDenial() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let mirror = try makeMirror(in: root)
        let source = mirror.sourceDirectory.appendingPathComponent("config.toml")
        let managed = mirror.mirrorDirectory.appendingPathComponent("config.toml")
        let approved = "[projects.'/repo']\ntrust_level = 'trusted'\n"
        try approved.write(to: source, atomically: true, encoding: .utf8)
        try mirror.rebuild()
        try "[projects.'/repo']\ntrust_level = 'untrusted'\n".write(to: managed, atomically: true, encoding: .utf8)
        try mirror.rebuild()
        #expect(try String(contentsOf: managed, encoding: .utf8).contains("untrusted"))
        #expect(try String(contentsOf: source, encoding: .utf8) == approved)
    }

    @Test("@spec TEAM-10.29: When refreshing the managed Codex home, the application shall retain project trust decisions made there without restoring removed durable decisions or changing the durable config.")
    func managedTrustSurvivesRefresh() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let mirror = try makeMirror(in: root)
        let source = mirror.sourceDirectory.appendingPathComponent("config.toml")
        let managed = mirror.mirrorDirectory.appendingPathComponent("config.toml")
        let trusted = "[projects.\"/repo\"]\ntrust_level = \"trusted\"\n"
        let denied = "[projects.\"/repo/worktree\"]\ntrust_level = \"untrusted\"\n"
        try (trusted + denied + "other = true\n").write(to: managed, atomically: true, encoding: .utf8)
        for _ in 0..<2 {
            try mirror.rebuild()
            let config = try String(contentsOf: managed, encoding: .utf8)
            #expect(config.contains(trusted))
            #expect(config.contains(denied))
            #expect(!config.contains("other"))
            #expect(!FileManager.default.fileExists(atPath: source.path))
        }
        try trusted.write(to: source, atomically: true, encoding: .utf8)
        try mirror.rebuild()
        try "".write(to: source, atomically: true, encoding: .utf8)
        try mirror.rebuild()
        let refreshed = try String(contentsOf: managed, encoding: .utf8)
        #expect(!refreshed.contains(trusted))
        #expect(refreshed.contains(denied))
    }
}
