import Foundation
import Testing
@testable import GrafttyKit

/// Auto-Track Default Branch merges into linked worktrees with real Git. An
/// automatic merge must never decide a conflict, and must say so when a
/// branch would revert work on the default branch.
@Suite("Git auto-track merge safety")
@MainActor
struct GitAutoTrackMergeSafetyTests {
    @Test("@spec GIT-6.15: If an automatic merge into a linked worktree stops on a conflict, then the application shall abort the merge so the branch, index, and working tree return to their state before the merge, and hand off Git's conflict report for that worktree's agent and the user to resolve.")
    func conflictIsAbortedAndHandedOff() async throws {
        let lane = try await makeLane()
        defer { try? FileManager.default.removeItem(at: lane.root) }
        try #require(try await shellInRepoOffMain("printf 'ROLE\\nbeta\\ngamma\\n' > file.txt && git commit -qam role", at: lane.role) == 0)
        try #require(try await shellInRepoOffMain("printf 'MAIN\\nbeta\\ngamma\\n' > file.txt && git commit -qam main", at: lane.clone) == 0)
        let before = try await head(lane.role)

        let handoffs = await runTracker(lane)

        let handoff = try #require(handoffs.first)
        #expect(handoffs.count == 1)
        #expect(handoff.kind == .mergeConflict)
        #expect(handoff.path == lane.role.path)
        #expect(handoff.branch == "main")
        #expect(handoff.detail.contains("CONFLICT (content): Merge conflict in file.txt"))
        #expect(try await head(lane.role) == before)
        #expect(try await git(["rev-parse", "-q", "--verify", "MERGE_HEAD"], at: lane.role) == nil)
        #expect(try await git(["status", "--porcelain", "--untracked-files=no"], at: lane.role) == "")
        #expect(try String(contentsOf: lane.role.appendingPathComponent("file.txt"), encoding: .utf8) == "ROLE\nbeta\ngamma\n")
    }

    @Test("@spec GIT-6.16: When an automatic merge into a linked worktree completes, the application shall compare the branch with the merged default branch and, if it differs in files that no non-merge commit of its own changed, hand off a warning naming those files.")
    func driftInUntouchedFilesIsReported() async throws {
        let lane = try await makeLane()
        defer { try? FileManager.default.removeItem(at: lane.root) }
        try #require(try await shellInRepoOffMain("echo mine > notes.txt && git add notes.txt && git commit -qm notes", at: lane.role) == 0)
        try #require(try await shellInRepoOffMain("printf 'MAIN\\nbeta\\ngamma\\n' > file.txt && git commit -qam main", at: lane.clone) == 0)
        // A merge that kept the branch's old side of file.txt, as a careless
        // conflict resolution would.
        try #require(try await shellInRepoOffMain("git merge -q -s ours --no-edit main", at: lane.role) == 0)
        try #require(try await shellInRepoOffMain("echo other > other.txt && git add other.txt && git commit -qm other", at: lane.clone) == 0)

        let handoffs = await runTracker(lane)

        let handoff = try #require(handoffs.first)
        #expect(handoffs.count == 1)
        #expect(handoff.kind == .mergeDrift(files: ["file.txt"]))
        #expect(handoff.path == lane.role.path)
        #expect(handoff.detail.contains("file.txt"))
        #expect(!handoff.detail.contains("notes.txt"))
        #expect(FileManager.default.fileExists(atPath: lane.role.appendingPathComponent("other.txt").path))
    }

    @Test func cleanMergeOfOwnWorkHandsOffNothing() async throws {
        let lane = try await makeLane()
        defer { try? FileManager.default.removeItem(at: lane.root) }
        try #require(try await shellInRepoOffMain("echo mine > notes.txt && git add notes.txt && git commit -qm notes", at: lane.role) == 0)
        try #require(try await shellInRepoOffMain("printf 'MAIN\\nbeta\\ngamma\\n' > file.txt && git commit -qam main", at: lane.clone) == 0)

        let handoffs = await runTracker(lane)

        #expect(handoffs.isEmpty)
        #expect(try String(contentsOf: lane.role.appendingPathComponent("file.txt"), encoding: .utf8) == "MAIN\nbeta\ngamma\n")
    }

    private struct Lane {
        let root: URL
        let clone: URL
        let role: URL
    }

    private func makeLane() async throws -> Lane {
        let (root, clone, _) = try await makeClonedRepoOffMain()
        let role = root.appendingPathComponent("role")
        try #require(try await shellInRepoOffMain("git worktree add -q -b role \(role.path)", at: clone) == 0)
        return Lane(root: root, clone: clone, role: role)
    }

    private func runTracker(_ lane: Lane) async -> [GitAutoTracking.PullHandoff] {
        let executor = CLIRunner()
        var role = WorktreeEntry(path: lane.role.path, branch: "role")
        role.isPinned = true
        role.autoTrackEnabled = true
        let repo = RepoEntry(path: lane.clone.path, displayName: "Repo",
                             worktrees: [WorktreeEntry(path: lane.clone.path, branch: "main"), role],
                             defaultBranchHint: "main")
        var handoffs: [GitAutoTracking.PullHandoff] = []
        let tracker = GitAutoTracking(readSnapshot: { await GitAutoTracking.readSnapshot($0, using: executor) },
                                      perform: { try await GitAutoTracking.perform($0, using: executor) })
        await tracker.refresh(repoPath: repo.path, getRepo: { repo }, onAttempt: { _ in },
                              onHandoff: { handoffs.append($0) })
        return handoffs
    }

    private func head(_ dir: URL) async throws -> String? {
        try await git(["rev-parse", "HEAD"], at: dir)
    }

    /// Trimmed stdout, or nil when Git exits non-zero.
    private func git(_ args: [String], at dir: URL) async throws -> String? {
        let out = try await GitRunner.captureAll(args: args, at: dir.path, using: CLIRunner())
        return out.exitCode == 0 ? out.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }
}
