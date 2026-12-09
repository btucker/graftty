import Foundation
import Testing
@testable import GrafttyKit
import GrafttyKitTestSupport

/// Drives Auto-Track Remote through the stats store with real Git, the
/// default tracker, a real team inbox, and the same handoff delivery the app
/// wires, so a dirty main checkout is exercised from signal to agent message.
@Suite("Auto-track dirty pull end to end", .serialized)
@MainActor
struct AutoTrackDirtyPullEndToEndTests {
    @Test func cleanReapplyPullsWithoutHandoff() async throws {
        let fixture = try await Fixture.make(localEdit: "alpha\\nbeta\\nGAMMA\\n")
        defer { fixture.tearDown() }
        try await fixture.run()
        #expect(try fixture.localTip() == fixture.remoteTip)
        #expect(try String(contentsOf: fixture.file, encoding: .utf8) == "ALPHA\nbeta\nGAMMA\n")
        #expect(try fixture.messages().isEmpty)
        #expect(fixture.mainWorktree.attention == nil)
        #expect(try fixture.git("stash list").isEmpty)
    }

    @Test func conflictingReapplyMessagesAgentAndFlagsSidebar() async throws {
        let fixture = try await Fixture.make(localEdit: "Mine\\nbeta\\ngamma\\n")
        defer { fixture.tearDown() }
        try await fixture.run()
        #expect(try fixture.localTip() == fixture.remoteTip)
        #expect(try fixture.messages().count == 1)
        let stash = try fixture.git("stash list --format=%H")
        #expect(stash.count == 40)
        let message = try #require(try fixture.messages().first)
        #expect(message.kind == "auto_track_handoff")
        #expect(message.to.worktree == fixture.clone.path)
        #expect(message.body.contains("stash commit \(stash)"))
        // A failed apply may have restored only part of the entry.
        #expect(message.body.contains("git stash show --include-untracked -p \(stash)"))
        #expect(!message.body.contains("were reapplied with conflicts"))
        #expect(fixture.mainWorktree.attention?.text == "Auto-track pull stashed changes")
        #expect(try fixture.git("diff --name-only --diff-filter=U") == "file.txt")
    }

    @MainActor
    private final class Fixture {
        let root: URL
        let clone: URL
        let remoteTip: String
        var repos: [RepoEntry]
        let inbox: TeamInbox
        let dispatcher: TeamEventDispatcher
        var file: URL { clone.appendingPathComponent("file.txt") }
        var mainWorktree: WorktreeEntry { repos[0].worktrees[0] }

        static func make(localEdit: String) async throws -> Fixture {
            let (root, clone, _) = try await makeClonedRepoOffMain()
            try #require(try await shellInRepoOffMain(
                "printf 'ALPHA\\nbeta\\ngamma\\n' > file.txt && git commit -qam remote && git push -q",
                at: root.appendingPathComponent("seed")) == 0)
            try #require(try await shellInRepoOffMain("git fetch -q origin && printf '\(localEdit)' > file.txt", at: clone) == 0)
            return try Fixture(root: root, clone: clone)
        }

        private init(root: URL, clone: URL) throws {
            self.root = root
            self.clone = clone
            remoteTip = try Self.git("rev-parse origin/main", at: clone)
            var home = WorktreeEntry(path: clone.path, branch: "main")
            home.autoTrackEnabled = true
            repos = [RepoEntry(path: clone.path, displayName: "Repo", worktrees: [home], defaultBranchHint: "main")]
            inbox = TeamInbox(rootDirectory: root.appendingPathComponent("inbox"))
            dispatcher = TeamEventDispatcher(inbox: inbox, preferencesProvider: { TeamEventRoutingPreferences() },
                                             templateProvider: { "" })
        }

        /// Waits on in-memory state only: the tracker records its attempt after
        /// the pull, reapply, and any handoff finish, and polling Git here
        /// would block the main actor that other suites share.
        func run() async throws {
            let done = { self.mainWorktree.autoTrackLastAttempt != nil }
            let store = WorktreeStatsStore(fetch: { _ in })
            defer { store.stop() }
            store.start(ticker: ManualTicker(), getRepos: { self.repos }, recordAutoTrackingAttempt: { path, target in
                guard let indices = self.repos.indicesForTesting(path) else { return }
                self.repos[indices.repo].worktrees[indices.worktree].autoTrackLastAttempt = target
            }, handOffAutoTrackingPull: { handoff in
                GitAutoTracking.deliver(handoff, via: self.dispatcher, in: &self.repos, at: Date())
            })
            store.refreshAutoTracking(repoPath: clone.path)
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            while !done(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(done())
        }

        func localTip() throws -> String { try git("rev-parse HEAD") }

        func messages() throws -> [TeamInboxMessage] {
            try inbox.messages(teamID: TeamLookup.id(forRepoPath: clone.path))
        }

        func git(_ args: String) throws -> String { try Self.git(args, at: clone) }

        static func git(_ args: String, at clone: URL) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", "git \(args)"]
            process.currentDirectoryURL = clone
            let output = Pipe()
            process.standardOutput = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func tearDown() { try? FileManager.default.removeItem(at: root) }
    }
}

private extension Array where Element == RepoEntry {
    func indicesForTesting(_ path: String) -> (repo: Int, worktree: Int)? {
        for (repoIndex, repo) in enumerated() {
            if let index = repo.worktrees.firstIndex(where: { $0.path == path }) { return (repoIndex, index) }
        }
        return nil
    }
}
