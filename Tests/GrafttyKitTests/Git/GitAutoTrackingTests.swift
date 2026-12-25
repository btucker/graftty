import Foundation
import Testing
@testable import GrafttyKit

@Suite("Git auto-tracking", GitFixtureScope())
@MainActor
struct GitAutoTrackingTests {
    @Test("@spec GIT-6.1: When the user enables auto-tracking on a pinned agent or main checkout, the application shall persist the opt-in across relaunches and default older worktrees to disabled.")
    func preferencePersists() throws {
        var worktree = WorktreeEntry(path: "/repo", branch: "trunk")
        worktree.autoTrackEnabled = true
        #expect(try JSONDecoder().decode(WorktreeEntry.self, from: JSONEncoder().encode(worktree)).autoTrackEnabled)
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(worktree)) as? [String: Any])
        json.removeValue(forKey: "autoTrackEnabled")
        #expect(try !JSONDecoder().decode(WorktreeEntry.self, from: JSONSerialization.data(withJSONObject: json)).autoTrackEnabled)
    }

    @Test("@spec GIT-6.2: When the origin default branch changes and the main checkout has auto-tracking enabled, the application shall attempt a git pull in that checkout before merging the resulting local default branch into opted-in pinned agents.")
    func pullThenMerge() async {
        let fixture = Fixture()
        fixture.repo.worktrees[0].autoTrackEnabled = true
        fixture.afterPull = .init(branch: "trunk", localCommit: "pulled", remoteCommit: "remote")
        let tracker = fixture.tracker()
        await fixture.refresh(tracker)
        #expect(fixture.operations == [.pull(path: "/repo", branch: "trunk"), .merge(path: "/repo/role", branch: "trunk")])
        #expect(fixture.refreshed == ["/repo", "/repo/role"])
        await fixture.refresh(tracker)
        #expect(fixture.operations.count == 2)
    }

    @Test("@spec GIT-6.3: When the local default branch changes, the application shall attempt git merge in every opted-in pinned agent, including closed worktrees, without requiring main-checkout tracking or a remote change.")
    func localChangesMergeWithoutPull() async {
        let fixture = Fixture()
        fixture.snapshot = .init(branch: "trunk", localCommit: "local", remoteCommit: nil)
        var disabled = WorktreeEntry(path: "/repo/disabled", branch: "disabled")
        disabled.isPinned = true
        var temporary = WorktreeEntry(path: "/repo/task", branch: "task")
        temporary.autoTrackEnabled = true
        var stale = WorktreeEntry(path: "/repo/stale", branch: "stale", state: .stale)
        stale.isPinned = true
        stale.autoTrackEnabled = true
        fixture.repo.worktrees += [disabled, temporary, stale]
        let tracker = fixture.tracker()
        await fixture.refresh(tracker)
        #expect(fixture.operations == [.merge(path: "/repo/role", branch: "trunk")])
        fixture.snapshot = .init(branch: "trunk", localCommit: "next", remoteCommit: nil)
        await fixture.refresh(tracker)
        #expect(fixture.operations.count == 2)
    }

    @Test("@spec GIT-6.4: If an automatic pull or merge fails, then the application shall leave Git's resulting state for the user, refresh divergence stats, and retry only when its upstream commit changes or tracking is re-enabled.")
    func failureWaitsForChangedTarget() async {
        let fixture = Fixture()
        fixture.repo.worktrees[0].autoTrackEnabled = true
        fixture.fails = true
        let tracker = fixture.tracker()
        await fixture.refresh(tracker)
        await fixture.refresh(tracker)
        #expect(fixture.operations.count == 2)
        #expect(fixture.refreshed == ["/repo", "/repo/role"])
        fixture.repo.worktrees[1].branch = "other-role-branch"
        await fixture.refresh(tracker)
        #expect(fixture.operations.count == 2)
        fixture.snapshot = .init(branch: "trunk", localCommit: "local", remoteCommit: "new-remote")
        await fixture.refresh(tracker)
        #expect(fixture.operations.count == 3)
        fixture.snapshot = .init(branch: "trunk", localCommit: "new-local", remoteCommit: "new-remote")
        await fixture.refresh(tracker)
        #expect(fixture.operations.count == 4)
        tracker.reset(worktreePath: "/repo/role")
        fixture.repo.worktrees[1].autoTrackLastAttempt = nil
        await fixture.refresh(tracker)
        #expect(fixture.operations.count == 5)
    }

    @Test func failureDoesNotRetryAfterRelaunch() async throws {
        let fixture = Fixture()
        fixture.fails = true
        await fixture.refresh(fixture.tracker())
        fixture.repo = try JSONDecoder().decode(RepoEntry.self, from: JSONEncoder().encode(fixture.repo))
        await fixture.refresh(fixture.tracker())
        #expect(fixture.operations.count == 1)
        fixture.snapshot = .init(branch: "trunk", localCommit: "next", remoteCommit: "remote")
        await fixture.refresh(fixture.tracker())
        #expect(fixture.operations.count == 2)
    }

    @Test func skippedCheckoutDoesNotConsumeUpstreamTarget() async {
        let fixture = Fixture()
        var eligible = false
        var calls = 0
        let tracker = GitAutoTracking(readSnapshot: { _ in fixture.snapshot }, perform: { _ in
            calls += 1
            return eligible
        })
        await fixture.refresh(tracker)
        #expect(fixture.repo.worktrees[1].autoTrackLastAttempt == nil)
        eligible = true
        await fixture.refresh(tracker)
        #expect(calls == 2)
        #expect(fixture.repo.worktrees[1].autoTrackLastAttempt?.commit == "local")
        await fixture.refresh(tracker)
        #expect(calls == 2)
    }

    @Test func reenableDuringOperationKeepsNewOptInRetryable() async {
        let fixture = Fixture()
        var release: CheckedContinuation<Void, Never>?
        var calls = 0
        let tracker = GitAutoTracking(readSnapshot: { _ in fixture.snapshot }, perform: { _ in
            calls += 1
            if calls == 1 { await withCheckedContinuation { release = $0 } }
            return true
        })
        let first = Task { await fixture.refresh(tracker) }
        while release == nil { await Task.yield() }
        fixture.repo.worktrees[1].autoTrackEnabled = false
        fixture.repo.worktrees[1].autoTrackLastAttempt = nil
        tracker.reset(worktreePath: "/repo/role")
        fixture.repo.worktrees[1].autoTrackEnabled = true
        await fixture.refresh(tracker)
        release?.resume()
        await first.value
        #expect(calls == 2)
        #expect(fixture.repo.worktrees[1].autoTrackLastAttempt?.commit == "local")
    }

    @Test("@spec DIVERGE-3.2: When computing insertion and deletion line counts, the application shall run `git diff --shortstat <ref>...HEAD` where `<ref>` is `origin/<worktree-branch>` when that tracking ref exists, otherwise the local default branch for pinned agents with auto-tracking enabled or `origin/<defaultBranch>` for other worktrees. The diff shall use a single ref rather than the full union, and when the tracking ref exists the application shall separately diff the default ref the same way for the whole branch's line counts.")
    func lineCountsUseOwnRemoteOrSelectedDefault() async throws {
        for (local, hasOwnRemote, branch) in [(true, false, "role"), (true, true, "role"), (false, false, "role"), (false, true, "role"), (true, true, "main")] {
            let executor = FakeCLIExecutor()
            executor.stub(command: "git", args: ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"],
                          output: .init(stdout: "origin/main\n", stderr: "", exitCode: 0))
            let head = String(repeating: "a", count: 40)
            let base = String(repeating: "b", count: 40)
            let pushed = String(repeating: "c", count: 40)
            let defaultRef = local ? "refs/heads/main" : "refs/remotes/origin/main"
            let args = ["rev-parse", "--is-shallow-repository", "--revs-only", "--end-of-options", defaultRef, "refs/remotes/origin/\(branch)"]
            let ids = [base] + (hasOwnRemote ? [pushed] : [])
            executor.stub(command: "git", args: args, output: .init(stdout: "false\n" + ids.joined(separator: "\n"), stderr: "", exitCode: 0))
            let refs = ids
            if hasOwnRemote {
                for args in [["rev-list", "--count"] + refs + ["^\(head)"], ["rev-list", "--count", head] + refs.map { "^\($0)" }] {
                    executor.stub(command: "git", args: args, output: .init(stdout: "1\n", stderr: "", exitCode: 0))
                }
            } else {
                executor.stub(command: "git", args: ["rev-list", "--left-right", "--count", "\(head)...\(base)"],
                              output: .init(stdout: "1\t1\n", stderr: "", exitCode: 0))
            }
            let diffRef = hasOwnRemote ? pushed : base
            executor.stub(command: "git", args: ["diff", "--shortstat", "--no-ext-diff", "--no-textconv", "\(diffRef)...\(head)", "--"],
                          output: .init(stdout: "1 file changed, 7 insertions(+), 3 deletions(-)\n", stderr: "", exitCode: 0))
            if hasOwnRemote {
                executor.stub(command: "git", args: ["diff", "--shortstat", "--no-ext-diff", "--no-textconv", "\(base)...\(head)", "--"],
                              output: .init(stdout: "2 files changed, 20 insertions(+), 5 deletions(-)\n", stderr: "", exitCode: 0))
            }
            executor.stub(command: "git", args: expectedWorktreeStatusArguments, output: .init(stdout: "# branch.oid \(head)\n", stderr: "", exitCode: 0))
            let compute = WorktreeStatsStore.makeDefaultCompute(executor: executor, useLocalDefault: local,
                                                               fallbackDefaultBranch: "feature-at-add-time")
            let result = await compute("/repo/role", "/repo", branch, nil)
            #expect(result.defaultBranch == "main")
            #expect(result.stats?.insertions == 7)
            #expect(result.stats?.deletions == 3)
            #expect(result.stats?.upstreamRefs?.branchRef == (hasOwnRemote ? "origin/\(branch)" : nil))
            // A branch with its own upstream is also measured against the default, so pushed work still counts (CONTEXT-102).
            let branchTotal = hasOwnRemote ? [["diff", "--shortstat", "--no-ext-diff", "--no-textconv", "\(base)...\(head)", "--"]] : []
            #expect(result.stats?.branchInsertions == (hasOwnRemote ? 20 : 7))
            #expect(executor.invocations.filter { $0.args.first == "diff" }.map(\.args) == [["diff", "--shortstat", "--no-ext-diff", "--no-textconv", "\(diffRef)...\(head)", "--"]] + branchTotal)
        }
    }

    @Test func fallbackHintIsNotCachedAsAuthoritativeDefault() async {
        let executor = FakeCLIExecutor()
        executor.stub(command: "git", args: ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"],
                      output: .init(stdout: "", stderr: "", exitCode: 1))
        for candidate in ["main", "master", "develop", "role"] {
            executor.stub(command: "git", args: ["show-ref", "--verify", "--quiet", "refs/remotes/origin/\(candidate)"],
                          output: .init(stdout: "", stderr: "", exitCode: 1))
        }
        let head = String(repeating: "a", count: 40)
        let base = String(repeating: "b", count: 40)
        for name in ["feature", "main"] {
            executor.stub(command: "git", args: ["rev-parse", "--is-shallow-repository", "--revs-only", "--end-of-options", "refs/heads/\(name)", "refs/remotes/origin/role"],
                          output: .init(stdout: "false\n\(base)\n", stderr: "", exitCode: 0))
        }
        executor.stub(command: "git", args: ["rev-list", "--left-right", "--count", "\(head)...\(base)"],
                      output: .init(stdout: "1\t1\n", stderr: "", exitCode: 0))
        executor.stub(command: "git", args: ["diff", "--shortstat", "--no-ext-diff", "--no-textconv", "\(base)...\(head)", "--"],
                      output: .init(stdout: "", stderr: "", exitCode: 0))
        executor.stub(command: "git", args: expectedWorktreeStatusArguments, output: .init(stdout: "# branch.oid \(head)\n", stderr: "", exitCode: 0))
        let compute = WorktreeStatsStore.makeDefaultCompute(executor: executor, useLocalDefault: true,
                                                           fallbackDefaultBranch: "feature")
        let beforeOrigin = await compute("/repo/role", "/repo", "role", nil)
        #expect(beforeOrigin.stats?.upstreamRefs?.defaultRef == "refs/heads/feature")
        #expect(beforeOrigin.defaultBranch == nil)
        executor.stub(command: "git", args: ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"],
                      output: .init(stdout: "origin/main\n", stderr: "", exitCode: 0))
        let afterOrigin = await compute("/repo/role", "/repo", "role", beforeOrigin.defaultBranch)
        #expect(afterOrigin.defaultBranch == "main")
        #expect(afterOrigin.stats?.upstreamRefs?.defaultRef == "refs/heads/main")
    }

    @Test("@spec GIT-6.5: While an automatic tracking operation is in flight, the application shall serialize tracking within that repository, coalesce new signals, and recheck current opt-in and worktree eligibility before subsequent operations.")
    func coalescesAndUsesCurrentPreferences() async {
        let fixture = Fixture()
        fixture.repo.worktrees[0].autoTrackEnabled = true
        var release: CheckedContinuation<Void, Never>?
        let tracker = fixture.tracker { operation in
            if case .pull = operation {
                await withCheckedContinuation { release = $0 }
            }
        }
        let first = Task { await fixture.refresh(tracker) }
        while release == nil { await Task.yield() }
        fixture.repo.worktrees[1].autoTrackEnabled = false
        await fixture.refresh(tracker)
        release?.resume()
        await first.value
        #expect(fixture.operations == [.pull(path: "/repo", branch: "trunk")])
    }

    @Test func optedOutRepositoriesDoNoGitWork() async {
        let fixture = Fixture()
        fixture.repo.isGitTracked = false
        let tracker = fixture.tracker()
        await fixture.refresh(tracker)
        #expect(fixture.reads == 0)
        fixture.repo.isGitTracked = true
        fixture.repo.worktrees[1].autoTrackEnabled = false
        await fixture.refresh(tracker)
        #expect(fixture.reads == 0)
    }

    @Test("@spec GIT-6.8: When auto-tracking resolves an existing local default branch and its origin tracking ref, the application shall read both commit IDs with one Git command.",
          arguments: [false, true])
    func readsBothTipsTogether(remoteIsCorrupt: Bool) async throws {
        let executor = FakeCLIExecutor()
        let local = String(repeating: "a", count: 40)
        let remote = String(repeating: "b", count: 40)
        executor.stub(command: "git", args: ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"],
                      output: .init(stdout: "origin/trunk\n", stderr: "", exitCode: 0))
        executor.stub(command: "git", args: ["rev-parse", "--revs-only", "--end-of-options",
                                             "refs/heads/trunk^{commit}", "refs/remotes/origin/trunk^{commit}"],
                      output: remoteIsCorrupt ? .init(stdout: "\(local)\n", stderr: "corrupt object", exitCode: 128)
                                              : .init(stdout: "\(local)\n\(remote)\n", stderr: "", exitCode: 0))
        let snapshot = try #require(await GitAutoTracking.readSnapshot(Fixture().repo, using: executor))
        #expect(snapshot.localCommit == local)
        #expect(snapshot.remoteCommit == (remoteIsCorrupt ? nil : remote))
        #expect(executor.invocations.count == 2)
    }

    @Test(arguments: [false, true])
    func homePullSkipsSecondSnapshotWithNoLinkedTargets(emptyBranch: Bool) async {
        let fixture = Fixture()
        fixture.repo.worktrees[0].autoTrackEnabled = true
        if emptyBranch {
            fixture.repo.worktrees[1].branch = ""
        } else {
            fixture.repo.worktrees[1].autoTrackEnabled = false
        }
        await fixture.refresh(fixture.tracker())
        #expect(fixture.operations == [.pull(path: "/repo", branch: "trunk")])
        #expect(fixture.reads == 1)
    }

    @Test func snapshotPreservesEachTipWhenTheOtherIsMissing() async throws {
        let (root, clone) = try await #require(GitFixtureScope.template).checkout()
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = RepoEntry(path: clone.path, displayName: "Repo", defaultBranchHint: "main")
        let executor = CLIRunner()
        let initial = try #require(await GitAutoTracking.readSnapshot(repo, using: executor))
        let commit = try #require(initial.localCommit)
        try #require(try shellInRepo("git branch -m role", at: clone) == 0)
        let remoteOnly = try #require(await GitAutoTracking.readSnapshot(repo, using: executor))
        #expect(remoteOnly.localCommit == nil)
        #expect(remoteOnly.remoteCommit == commit)
        try #require(try shellInRepo("git branch -m main && git update-ref -d refs/remotes/origin/main", at: clone) == 0)
        let localOnly = try #require(await GitAutoTracking.readSnapshot(repo, using: executor))
        #expect(localOnly.localCommit == commit)
        #expect(localOnly.remoteCommit == nil)
    }

    @Test func signalsQueuedBeforeFirstReadShareOneSnapshot() async throws {
        let fixture = Fixture()
        let limiter = BackgroundProcessLimiter(capacity: 1)
        let tracker = GitAutoTracking(readSnapshot: { _ in
            fixture.reads += 1
            return fixture.snapshot
        }, perform: { _ in true }, backgroundProcessLimiter: limiter)
        let poll = try await limiter.run { @MainActor in
            let poll = Task { await fixture.refresh(tracker) }
            let deadline = ContinuousClock.now.advanced(by: .seconds(5))
            while await limiter.waiterCountForTesting == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(await limiter.waiterCountForTesting == 1)
            fixture.snapshot = .init(branch: "trunk", localCommit: "new-local", remoteCommit: "fetched")
            await fixture.refresh(tracker)
            return poll
        }
        await poll.value
        #expect(fixture.reads == 1)
        #expect(fixture.repo.worktrees[1].autoTrackLastAttempt?.commit == "new-local")
    }

    @Test func pullUsesOriginDefaultAndRefusesOtherCheckoutBranches() async throws {
        let executor = FakeCLIExecutor()
        executor.stub(command: "git", args: ["branch", "--show-current"],
                      output: .init(stdout: "trunk\n", stderr: "", exitCode: 0))
        let pending = ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD"].map { ["rev-parse", "-q", "--verify", $0] }
        for args in pending {
            executor.stub(command: "git", args: args, output: .init(stdout: "", stderr: "", exitCode: 1))
        }
        let status = ["status", "--porcelain", "--untracked-files=no"]
        executor.stub(command: "git", args: status, output: .init(stdout: "", stderr: "", exitCode: 0))
        executor.stub(command: "git", args: GitRunner.arguments(["pull", "--no-edit", "--no-rebase", "--", "origin", "refs/heads/trunk"], allowSSH: true),
                      output: .init(stdout: "", stderr: "", exitCode: 0))
        try await GitAutoTracking.perform(.pull(path: "/repo", branch: "trunk"), using: executor, stashTag: "graftty-auto-track-test")
        #expect(executor.invocations.map(\.args) == [["branch", "--show-current"]] + pending + [status, ["branch", "--show-current"],
                                                     ["pull", "--no-edit", "--no-rebase", "--", "origin", "refs/heads/trunk"]])

        let switched = FakeCLIExecutor()
        switched.stub(command: "git", args: ["branch", "--show-current"],
                      output: .init(stdout: "feature\n", stderr: "", exitCode: 0))
        try await GitAutoTracking.perform(.pull(path: "/repo", branch: "trunk"), using: switched)
        #expect(switched.invocations.count == 1)
    }

    @Test("@spec GIT-6.15: If Auto-Track Default Branch fails to merge into a linked worktree, then the application shall leave Git’s resulting state intact, send one auto_track_handoff inbox message with the default branch and Git’s output to that worktree’s agent, and raise a sidebar notice on that worktree unless it would replace an unanswered agent prompt.",
          arguments: [
            CLIOutput(stdout: "CONFLICT (content): Merge conflict in file.txt\n", stderr: "warning: test\n", exitCode: 1),
            CLIOutput(stdout: "", stderr: "error: Your local changes would be overwritten by merge\n", exitCode: 2),
            CLIOutput(stdout: "", stderr: "", exitCode: 128),
            CLIOutput(stdout: "", stderr: "error: Unable to create '/repo/.git/worktrees/role/index.lock': File exists.\nfatal: Unable to write index.", exitCode: 128)
          ])
    func failedMergeHandsOffToLinkedWorktree(output: CLIOutput) async throws {
        let fixture = Fixture()
        let executor = FakeCLIExecutor()
        let merge = ["merge", "--no-edit", "--", "refs/heads/trunk"]
        executor.stub(command: "git", args: ["branch", "--show-current"],
                      output: .init(stdout: "role\n", stderr: "", exitCode: 0))
        executor.stub(command: "git", args: merge, output: output)
        let tracker = GitAutoTracking(readSnapshot: { _ in fixture.snapshot },
                                      perform: { try await GitAutoTracking.perform($0, using: executor) })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = TeamInbox(rootDirectory: root)
        let dispatcher = TeamEventDispatcher(inbox: inbox, preferencesProvider: { TeamEventRoutingPreferences() },
                                             templateProvider: { "" })
        for _ in 0..<2 {
            await tracker.refresh(repoPath: fixture.repo.path, getRepo: { fixture.repo }, onAttempt: { _ in },
                                  onHandoff: { handoff in
                var repos = [fixture.repo]
                GitAutoTracking.deliver(handoff, via: dispatcher, in: &repos, at: Date())
                fixture.repo = repos[0]
            })
        }
        #expect(executor.invocations.map(\.args) == [["branch", "--show-current"], merge])
        #expect(fixture.repo.worktrees[0].attention == nil)
        #expect(fixture.repo.worktrees[1].attention?.text == "Auto-track merge failed")
        let messages = try inbox.messages(teamID: TeamLookup.id(forRepoPath: fixture.repo.path))
        #expect(messages.count == 1)
        let message = try #require(messages.first)
        #expect(message.kind == "auto_track_handoff")
        #expect(message.to.worktree == "/repo/role")
        #expect(message.to.member == "role")
        #expect(message.body.contains("trunk"))
        #expect(message.body.contains("git status"))
        #expect(!message.body.contains("git pull"))
        #expect(!message.body.contains("stash"))
        for stream in [output.stdout, output.stderr] where !stream.isEmpty {
            #expect(message.body.contains(stream.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        if output.stdout.isEmpty && output.stderr.isEmpty {
            #expect(message.body.contains("status 128"))
        }
    }

    @Test func failedMergeDoesNotNotifyReplacementAtSamePath() async {
        let fixture = Fixture()
        fixture.fails = true
        let tracker = fixture.tracker { _ in
            fixture.repo.worktrees[1] = WorktreeEntry(path: "/repo/role", branch: "replacement")
        }
        var handoffs: [GitAutoTracking.Handoff] = []
        await tracker.refresh(repoPath: fixture.repo.path, getRepo: { fixture.repo }, onAttempt: { _ in },
                              onHandoff: { handoffs.append($0) })
        #expect(fixture.operations.count == 1)
        #expect(handoffs.isEmpty)
    }

    @Test func mergeNoticePreservesPendingAgentPrompt() {
        var repos = [Fixture().repo]
        let prompt = Attention(text: "Permission needed", timestamp: Date(), source: .agentStop)
        repos[0].worktrees[1].setAttention(prompt, pane: nil)
        let handoff = GitAutoTracking.Handoff(path: "/repo/role", branch: "trunk", stash: nil,
                                               detail: "conflict", repoPath: "/repo")
        GitAutoTracking.raiseNotice(for: handoff, in: &repos, at: Date())
        #expect(repos[0].worktrees[1].attention == prompt)
    }

    @Test func mergeUsesLocalBranchAndLeavesDetachedHeadAlone() async throws {
        let executor = FakeCLIExecutor()
        executor.stub(command: "git", args: ["branch", "--show-current"],
                      output: .init(stdout: "role\n", stderr: "", exitCode: 0))
        executor.stub(command: "git", args: ["merge", "--no-edit", "--", "refs/heads/trunk"],
                      output: .init(stdout: "", stderr: "conflict", exitCode: 1))
        await #expect(throws: GitAutoTracking.GitFailure.self) {
            try await GitAutoTracking.perform(.merge(path: "/repo/role", branch: "trunk"), using: executor)
        }
        #expect(executor.invocations.allSatisfy { $0.directory == "/repo/role" })
        let detached = FakeCLIExecutor()
        detached.stub(command: "git", args: ["branch", "--show-current"],
                      output: .init(stdout: "\n", stderr: "", exitCode: 0))
        try await GitAutoTracking.perform(.merge(path: "/repo/role", branch: "trunk"), using: detached)
        #expect(detached.invocations.count == 1)
    }

    @Test func realPullAdvancesMainAfterFetch() async throws {
        let (root, clone) = try await #require(GitFixtureScope.template).checkout()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try shellInRepo("printf 'remote\\n' > remote.txt && git add remote.txt && git commit -m remote && git push", at: root.appendingPathComponent("seed")) == 0)
        let executor = CLIRunner()
        _ = try await GitRunner.run(args: ["fetch", "origin"], at: clone.path, using: executor)
        let before = try #require(await GitAutoTracking.readSnapshot(.init(path: clone.path, displayName: "Repo"), using: executor))
        #expect(before.localCommit != before.remoteCommit)
        var home = WorktreeEntry(path: clone.path, branch: "main")
        home.autoTrackEnabled = true
        let repo = RepoEntry(path: clone.path, displayName: "Repo", worktrees: [home])
        let tracker = GitAutoTracking(readSnapshot: { await GitAutoTracking.readSnapshot($0, using: executor) },
                                      perform: { try await GitAutoTracking.perform($0, using: executor) })
        await tracker.refresh(repoPath: repo.path, getRepo: { repo }, onAttempt: { _ in })
        let after = try #require(await GitAutoTracking.readSnapshot(repo, using: executor))
        #expect(after.localCommit == before.remoteCommit)
    }

    @Test("@spec GIT-6.9: When Auto-Track Remote pulls a main checkout that has uncommitted changes to tracked files, the application shall stash them and any untracked files under a unique message, pull with merge reconciliation, reapply that stash by commit ID, and drop it once it reapplies cleanly, leaving nested linked worktrees untouched.")
    func dirtyMainCheckoutStashesPullsAndReapplies() async throws {
        let (root, clone) = try await #require(GitFixtureScope.template).checkout()
        defer { try? FileManager.default.removeItem(at: root) }
        try #require(try await shellInRepoOffMain("printf 'ALPHA\\nbeta\\ngamma\\n' > file.txt && git commit -am remote && git push", at: root.appendingPathComponent("seed")) == 0)
        try #require(try await shellInRepoOffMain("""
            git fetch origin && git worktree add -q .worktrees/agent -b agent && echo agent-work > .worktrees/agent/work.txt && \
            printf 'alpha\\nbeta\\nGAMMA\\n' > file.txt && git add file.txt && echo mine > notes.txt
            """, at: clone) == 0)
        let run = try await runRealTracker(at: clone)
        // The staged edit no longer applies to the pulled index, so the
        // changes come back unstaged rather than not at all.
        #expect(run.handoffs.isEmpty)
        #expect(run.after.localCommit == run.before.remoteCommit)
        #expect(try String(contentsOf: clone.appendingPathComponent("file.txt"), encoding: .utf8) == "ALPHA\nbeta\nGAMMA\n")
        #expect(try String(contentsOf: clone.appendingPathComponent("notes.txt"), encoding: .utf8) == "mine\n")
        #expect(FileManager.default.fileExists(atPath: clone.appendingPathComponent(".worktrees/agent/work.txt").path))
        #expect(try await stashCommits(at: clone).isEmpty)
    }

    @Test func divergedMainCheckoutMergesRemote() async throws {
        let (root, clone) = try await #require(GitFixtureScope.template).checkout()
        defer { try? FileManager.default.removeItem(at: root) }
        try #require(try await shellInRepoOffMain("printf 'ALPHA\\nbeta\\ngamma\\n' > file.txt && git commit -am remote && git push", at: root.appendingPathComponent("seed")) == 0)
        // The pull creates a merge commit through the app's own Git runner,
        // which does not inherit the helper's identity variables; CI runners
        // have no global identity, so set the repository's own, as users do.
        try #require(try await shellInRepoOffMain("""
            git config user.name Test && git config user.email test@test.com && \
            git fetch origin && echo local > local.txt && git add local.txt && git commit -m local
            """, at: clone) == 0)
        let run = try await runRealTracker(at: clone)
        #expect(run.handoffs.isEmpty)
        let remote = try #require(run.before.remoteCommit)
        #expect(try await shellInRepoOffMain("git merge-base --is-ancestor \(remote) HEAD", at: clone) == 0)
    }

    @Test("@spec GIT-6.12: When Auto-Track Remote reapplies stashed main-checkout changes whose staged part still applies to the pulled commit, the application shall restore those changes as staged.")
    func dirtyPullKeepsStagedChangesStaged() async throws {
        let (root, clone) = try await #require(GitFixtureScope.template).checkout()
        defer { try? FileManager.default.removeItem(at: root) }
        try #require(try await shellInRepoOffMain("echo remote > remote.txt && git add remote.txt && git commit -qm remote && git push -q", at: root.appendingPathComponent("seed")) == 0)
        try #require(try await shellInRepoOffMain("git fetch -q origin && echo staged >> file.txt && git add file.txt && echo unstaged >> file.txt", at: clone) == 0)
        let run = try await runRealTracker(at: clone)
        #expect(run.handoffs.isEmpty)
        #expect(run.after.localCommit == run.before.remoteCommit)
        #expect(try await GitRunner.run(args: ["status", "--porcelain"], at: clone.path, using: CLIRunner()) == "MM file.txt\n")
        #expect(try await stashCommits(at: clone).isEmpty)
    }

    @Test("@spec GIT-6.13: While the main checkout has a merge, cherry-pick, or revert waiting to be committed, Auto-Track Remote shall neither stash nor pull it.")
    func pendingMergeIsLeftAlone() async throws {
        let (root, clone) = try await #require(GitFixtureScope.template).checkout()
        defer { try? FileManager.default.removeItem(at: root) }
        try #require(try await shellInRepoOffMain("printf 'ALPHA\\nbeta\\ngamma\\n' > file.txt && git commit -qam remote && git push -q", at: root.appendingPathComponent("seed")) == 0)
        try #require(try await shellInRepoOffMain("""
            git fetch -q origin && git checkout -qb side && printf 'alpha\\nbeta\\nSIDE\\n' > file.txt && git commit -qam side && \
            git checkout -q main && printf 'alpha\\nbeta\\nMAIN\\n' > file.txt && git commit -qam main && \
            { git merge -q side >/dev/null 2>&1; printf 'alpha\\nbeta\\nBOTH\\n' > file.txt && git add file.txt; }
            """, at: clone) == 0)
        let run = try await runRealTracker(at: clone)
        #expect(run.handoffs.isEmpty)
        #expect(run.after.localCommit == run.before.localCommit)
        #expect(try await shellInRepoOffMain("git rev-parse -q --verify MERGE_HEAD", at: clone) == 0)
        #expect(try await stashCommits(at: clone).isEmpty)
    }

    private func stubNoPendingOperation(_ fake: FakeCLIExecutor) {
        for head in ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD"] {
            fake.stub(command: "git", args: ["rev-parse", "-q", "--verify", head], output: .init(stdout: "", stderr: "", exitCode: 1))
        }
    }

    @Test func failedPullAndUnknownApplyFailureKeepBothErrorsWithoutRetry() async throws {
        let fake = FakeCLIExecutor()
        let commit = String(repeating: "a", count: 40)
        let tag = "test-tag"
        stubNoPendingOperation(fake)
        fake.stub(command: "git", args: ["branch", "--show-current"], output: .init(stdout: "main", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "push", "--include-untracked", "-m", tag], output: .init(stdout: "", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "list", "--format=%H %gs"], output: .init(stdout: "\(commit) On main: \(tag)", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["pull", "--no-edit", "--no-rebase", "--", "origin", "refs/heads/main"],
                  error: .timedOut(command: "git pull private-argument", seconds: 2))
        fake.stub(command: "git", args: ["status", "--porcelain"], output: .init(stdout: "", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "apply", "--index", commit], output: .init(stdout: "", stderr: "", exitCode: 1))
        let failure = await #expect(throws: GitAutoTracking.PullHandoffError.self) {
            try await GitAutoTracking.perform(.pull(path: "/repo", branch: "main"), using: fake, stashTag: tag)
        }
        let detail = try #require(failure?.detail)
        #expect(detail.contains("git pull"))
        #expect(!detail.contains("private-argument"))
        #expect(detail.contains("git stash apply exited with status 1"))
        #expect(failure?.stash == .conflicted(commit: commit))
        #expect(fake.invocations.filter { $0.args.starts(with: ["stash", "apply"]) }.count == 1)
        #expect(!fake.invocations.contains { $0.args.starts(with: ["stash", "drop"]) })
    }

    @Test func failedPendingOperationCheckStopsBeforeStashing() async throws {
        let fake = FakeCLIExecutor()
        fake.stub(command: "git", args: ["branch", "--show-current"], output: .init(stdout: "main", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["rev-parse", "-q", "--verify", "MERGE_HEAD"], output: .init(stdout: "", stderr: "", exitCode: 128))
        let failure = await #expect(throws: GitAutoTracking.GitFailure.self) {
            try await GitAutoTracking.perform(.pull(path: "/repo", branch: "main"), using: fake)
        }
        #expect(failure?.output.contains("git rev-parse exited with status 128") == true)
        #expect(!fake.invocations.contains { $0.args.first == "stash" })
    }

    @Test func restoringChangesGetsItsOwnTimeBudget() async throws {
        let commit = String(repeating: "a", count: 40)
        let fake = FakeCLIExecutor()
        let tag = "graftty-auto-track-test"
        fake.stub(command: "git", args: ["branch", "--show-current"], output: .init(stdout: "main\n", stderr: "", exitCode: 0))
        stubNoPendingOperation(fake)
        fake.stub(command: "git", args: ["stash", "push", "--include-untracked", "-m", tag], output: .init(stdout: "Saved\n", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "list", "--format=%H %gs"], output: .init(stdout: "\(commit) On main: \(tag)\n", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "apply", "--index", commit], output: .init(stdout: "", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "drop", "stash@{0}"], output: .init(stdout: "Dropped stash@{0} (\(commit))\n", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["pull", "--no-edit", "--no-rebase", "--", "origin", "refs/heads/main"],
                  error: .timedOut(command: "git", seconds: 60))
        // Give each new budget a distinct range so we can tell which
        // deadline reached each command without relying on scheduler timing.
        var budget = 0
        do {
            try await GitAutoTracking.perform(.pull(path: "/repo", branch: "main"), using: fake, stashTag: tag, makeDeadline: {
                budget += 60
                return GitCommandDeadline(timeout: .seconds(budget))
            })
            Issue.record("A timed-out pull must hand off its error")
        } catch let error as GitAutoTracking.PullHandoffError {
            #expect(error.stash == nil)
            #expect(error.detail.contains("git pull"))
        }
        let pull = try #require(fake.invocations.first { $0.args.first == "pull" }?.timeout)
        let lookup = try #require(fake.invocations.first { $0.args.starts(with: ["stash", "list"]) }?.timeout)
        let apply = try #require(fake.invocations.first { $0.args.starts(with: ["stash", "apply"]) }?.timeout)
        #expect(pull <= .seconds(60))
        #expect(lookup > .seconds(60))
        #expect(apply > .seconds(120))
        #expect(fake.invocations.map(\.args).contains(["stash", "drop", "stash@{0}"]))
    }

    @Test("@spec GIT-6.16: When a Git step fails during Auto-Track Remote, the application shall identify the step in the handoff and include its exit status and both output streams when available, without echoing the argument list.", arguments: [
        CLIOutput(stdout: "", stderr: "", exitCode: 1),
        CLIOutput(stdout: "saved work\n", stderr: "cleanup failed\n", exitCode: 128)
    ])
    func stashFailureIdentifiesCommand(output: CLIOutput) async throws {
        let executor = FakeCLIExecutor()
        let tag = "private-stash-tag"
        let push = ["stash", "push", "--include-untracked", "-m", tag]
        executor.stub(command: "git", args: ["branch", "--show-current"], output: .init(stdout: "main", stderr: "", exitCode: 0))
        stubNoPendingOperation(executor)
        executor.stub(command: "git", args: push, output: output)
        executor.stub(command: "git", args: ["stash", "list", "--format=%H %gs"], output: .init(stdout: "", stderr: "", exitCode: 0))
        let failure = await #expect(throws: GitAutoTracking.PullHandoffError.self) {
            try await GitAutoTracking.perform(.pull(path: "/repo", branch: "main"), using: executor, stashTag: tag)
        }
        let detail = try #require(failure?.detail)
        #expect(detail.contains("git stash push"))
        #expect(detail.contains("status \(output.exitCode)"))
        #expect(!detail.contains(tag))
        for stream in [output.stdout, output.stderr] where !stream.isEmpty {
            #expect(detail.contains(stream.trimmingCharacters(in: .newlines)))
        }
        #expect(executor.invocations.filter { $0.args == push }.count == 1)
        #expect(!executor.invocations.contains { $0.args.first == "pull" })
    }

    private func lockedLinkedCheckout(in root: URL) throws -> (checkout: URL, lock: URL) {
        let checkout = root.appendingPathComponent("checkout")
        let metadata = root.appendingPathComponent("common/worktrees/checkout")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        try Data("gitdir: ../common/worktrees/checkout\n".utf8).write(to: checkout.appendingPathComponent(".git"))
        try Data("../..\n".utf8).write(to: metadata.appendingPathComponent("commondir"))
        let lock = metadata.appendingPathComponent("index.lock")
        try Data("owner".utf8).write(to: lock)
        return (checkout, lock)
    }

    @Test func linkedCheckoutUsesItsOwnIndexLock() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (checkout, lock) = try lockedLinkedCheckout(in: root)
        let fake = FakeCLIExecutor()
        stubNoPendingOperation(fake)
        fake.stub(command: "git", args: ["branch", "--show-current"], output: .init(stdout: "main", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "list", "--format=%H %gs"], output: .init(stdout: "", stderr: "", exitCode: 0))
        let failure = await #expect(throws: GitAutoTracking.PullHandoffError.self) {
            try await GitAutoTracking.perform(.pull(path: checkout.path, branch: "main"), using: fake)
        }
        #expect(failure?.detail.contains("index.lock") == true)
        #expect(!fake.invocations.contains { $0.args.starts(with: ["stash", "push"]) || $0.args.first == "pull" })
        #expect(try Data(contentsOf: lock) == Data("owner".utf8))
    }

    enum MergeLockOutcome: CaseIterable, Sendable { case released, locked, branchSwitch, pendingMerge }

    @Test("@spec GIT-6.20: If a linked worktree’s index is locked before an Auto-Track Default Branch merge, then the application shall wait briefly within the command deadline, report a persistent lock without removing it or starting a merge, skip the attempt if the branch changed during the wait, and defer merging while a merge, cherry-pick, or revert remains pending.",
          arguments: MergeLockOutcome.allCases)
    func linkedMergeWaitsForIndex(outcome: MergeLockOutcome) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (checkout, lock) = try lockedLinkedCheckout(in: root)
        let pending = lock.deletingLastPathComponent().appendingPathComponent("MERGE_HEAD")
        let fake = FakeCLIExecutor()
        let branch = ["branch", "--show-current"]
        let merge = ["merge", "--no-edit", "--", "refs/heads/main"]
        fake.stub(command: "git", args: branch, output: .init(stdout: "role", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: merge, output: .init(stdout: "", stderr: "", exitCode: 0))
        var role = WorktreeEntry(path: checkout.path, branch: "role")
        role.isPinned = true
        role.autoTrackEnabled = true
        let repo = RepoEntry(path: root.path, displayName: "Repo", worktrees: [role])
        let tracker = GitAutoTracking(readSnapshot: { _ in
            .init(branch: "main", localCommit: "local", remoteCommit: nil)
        }, perform: { operation in
            try await GitAutoTracking.perform(operation, using: fake, sleepForIndex: { duration in
                switch outcome {
                case .locked: return try await Task.sleep(for: duration)
                case .branchSwitch:
                    fake.stub(command: "git", args: branch, output: .init(stdout: "other", stderr: "", exitCode: 0))
                case .pendingMerge:
                    try Data("pending".utf8).write(to: pending)
                case .released: break
                }
                try FileManager.default.removeItem(at: lock)
            })
        })
        var recorded: [String] = []
        var handoffs: [GitAutoTracking.Handoff] = []
        func refresh() async {
            await tracker.refresh(repoPath: root.path, getRepo: { repo },
                                  recordAttempt: { _, target in recorded.append(target.commit) },
                                  onAttempt: { _ in }, onHandoff: { handoffs.append($0) })
        }
        await refresh()
        #expect(fake.invocations.filter { $0.args == merge }.count == (outcome == .released ? 1 : 0))
        if outcome == .locked {
            await refresh()
            #expect(try Data(contentsOf: lock) == Data("owner".utf8))
            #expect(handoffs.count == 1)
            #expect(handoffs.first?.detail.contains("git merge did not start because index.lock") == true)
        } else {
            #expect(!FileManager.default.fileExists(atPath: lock.path))
            if outcome != .released {
                if outcome == .pendingMerge {
                    await refresh()
                    #expect(!fake.invocations.contains { $0.args == merge })
                    try FileManager.default.removeItem(at: pending)
                }
                #expect(recorded.isEmpty)
                fake.stub(command: "git", args: branch, output: .init(stdout: "role", stderr: "", exitCode: 0))
                await refresh()
                #expect(fake.invocations.filter { $0.args == merge }.count == 1)
            }
            #expect(handoffs.isEmpty)
        }
        #expect(recorded == ["local"])
    }

    @Test(arguments: ["CHERRY_PICK_HEAD", "REVERT_HEAD"])
    func linkedMergeDefersForReftableOperation(head: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (checkout, lock) = try lockedLinkedCheckout(in: root)
        try FileManager.default.removeItem(at: lock)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("common/reftable"),
                                                withIntermediateDirectories: true)
        let fake = FakeCLIExecutor()
        stubNoPendingOperation(fake)
        fake.stub(command: "git", args: ["branch", "--show-current"], output: .init(stdout: "role", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["rev-parse", "-q", "--verify", head],
                  output: .init(stdout: "pending", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["merge", "--no-edit", "--", "refs/heads/main"],
                  output: .init(stdout: "", stderr: "", exitCode: 0))
        let attempted = try await GitAutoTracking.perform(.merge(path: checkout.path, branch: "main"), using: fake)
        #expect(!attempted)
        #expect(!fake.invocations.contains { $0.args.first == "merge" })
    }

    /// Simulate another Git command acting between two steps.
    private struct InterferingExecutor: CLIExecutor {
        let fake: FakeCLIExecutor
        let after: [String]
        let interfere: @Sendable () throws -> Void

        func run(command: String, args: [String], at directory: String) async throws -> CLIOutput {
            try await fake.run(command: command, args: args, at: directory)
        }

        func capture(command: String, args: [String], at directory: String) async throws -> CLIOutput {
            try await capture(command: command, args: args, at: directory, timeout: nil)
        }

        func capture(command: String, args: [String], at directory: String, timeout: Duration?) async throws -> CLIOutput {
            let output = try await fake.capture(command: command, args: args, at: directory, timeout: timeout)
            if gitCommandArguments(args).starts(with: after) { try interfere() }
            return output
        }
    }

    enum LockStage: CaseIterable, Sendable {
        case beforeStash, cleanPull, stashedPull, restore
        var hasStash: Bool { self == .stashedPull || self == .restore }
    }

    @Test("@spec GIT-6.18: If the checkout changes branch or starts a pending Git operation during an index lock wait before a pull and no changes were stashed, then Auto-Track Remote shall skip the checkout without a handoff, notice or recorded attempt and retry the same target when eligible.", arguments: LockStage.allCases, [true, false])
    func eligibilityChangesDuringLockWait(stage: LockStage, switchBranch: Bool) async throws {
        try await checkLockWait(stage: stage, outcome: switchBranch ? .branchSwitch : .pendingMerge)
    }

    @Test("@spec GIT-6.19: If an index lock prevents stash restoration from starting, then Auto-Track Remote shall report the stash as unapplied and include the lock diagnostic and the command to apply that commit.")
    func persistentLockBeforeRestore() async throws {
        try await checkLockWait(stage: .restore, outcome: .locked)
    }

    private enum LockOutcome: Sendable { case branchSwitch, pendingMerge, locked }

    private func checkLockWait(stage: LockStage, outcome: LockOutcome) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let metadata = root.appendingPathComponent(".git")
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        let lock = metadata.appendingPathComponent("index.lock")
        let fake = FakeCLIExecutor()
        let branch = ["branch", "--show-current"]
        let push = ["stash", "push", "--include-untracked", "-m", "test"]
        let pull = ["pull", "--no-edit", "--no-rebase", "--", "origin", "refs/heads/main"]
        let commit = String(repeating: "a", count: 40)
        stubNoPendingOperation(fake)
        fake.stub(command: "git", args: branch, output: .init(stdout: "main", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: push, output: .init(stdout: "", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "list", "--format=%H %gs"],
                  output: .init(stdout: stage.hasStash ? "\(commit) On main: test" : "", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: pull, output: .init(stdout: "", stderr: "", exitCode: stage == .restore ? 128 : 0))
        if stage == .beforeStash { try Data().write(to: lock) }

        var home = WorktreeEntry(path: root.path, branch: "main")
        home.autoTrackEnabled = true
        let repo = RepoEntry(path: root.path, displayName: "Repo", worktrees: [home], defaultBranchHint: "main")
        var repos = [repo]
        let inbox = TeamInbox(rootDirectory: root.appendingPathComponent("inbox"))
        let dispatcher = TeamEventDispatcher(inbox: inbox, preferencesProvider: { TeamEventRoutingPreferences() },
                                             templateProvider: { "" })
        var handoffs: [GitAutoTracking.Handoff] = []
        var attempts: [String] = []
        var recorded: [String] = []
        var first = true
        let tracker = GitAutoTracking(readSnapshot: { _ in
            .init(branch: "main", localCommit: "local", remoteCommit: "remote")
        }, perform: { operation in
            let executor: CLIExecutor = first && stage != .beforeStash
                ? InterferingExecutor(fake: fake, after: stage == .restore ? ["pull"] : ["stash", "list"]) { try Data().write(to: lock) }
                : fake
            return try await GitAutoTracking.perform(operation, using: executor, stashTag: "test", sleepForIndex: { duration in
                switch outcome {
                case .locked:
                    return try await Task.sleep(for: duration)
                case .branchSwitch:
                    fake.stub(command: "git", args: branch, output: .init(stdout: "feature", stderr: "", exitCode: 0))
                case .pendingMerge:
                    fake.stub(command: "git", args: ["rev-parse", "-q", "--verify", "MERGE_HEAD"],
                              output: .init(stdout: commit, stderr: "", exitCode: 0))
                }
                try FileManager.default.removeItem(at: lock)
            })
        })
        func refresh() async {
            await tracker.refresh(repoPath: root.path, getRepo: { repo }, recordAttempt: { _, target in
                recorded.append(target.commit)
            }, onAttempt: { attempts.append($0) }, onHandoff: { handoff in
                handoffs.append(handoff)
                GitAutoTracking.deliver(handoff, via: dispatcher, in: &repos, at: Date())
            })
        }
        await refresh()
        #expect(FileManager.default.fileExists(atPath: lock.path) == (outcome == .locked))
        #expect(fake.invocations.filter { $0.args == pull }.count == (stage == .restore ? 1 : 0))
        #expect(!fake.invocations.contains { $0.args.starts(with: ["stash", "apply"]) || $0.args.starts(with: ["stash", "drop"]) })
        let messages = try inbox.messages(teamID: TeamLookup.id(forRepoPath: repo.path))
        if stage.hasStash {
            #expect(messages.count == 1)
            #expect(repos[0].worktrees[0].attention != nil)
            if stage == .restore { #expect(handoffs.first?.detail.contains("git pull exited with status 128") == true) }
            if outcome == .locked {
                #expect(handoffs.first?.detail.contains("index.lock") == true)
                #expect(messages.first?.body.contains("git stash apply \(commit)") == true)
            }
            #expect(handoffs.map(\.stash) == [.unapplied(commit: commit)])
            #expect(recorded == ["remote"])
            return
        }
        if stage == .beforeStash { #expect(!fake.invocations.contains { $0.args == push }) }
        #expect(handoffs.isEmpty)
        #expect(messages.isEmpty)
        #expect(repos[0].worktrees[0].attention == nil)
        #expect(attempts.isEmpty)
        #expect(recorded.isEmpty)
        first = false
        stubNoPendingOperation(fake)
        fake.stub(command: "git", args: branch, output: .init(stdout: "main", stderr: "", exitCode: 0))
        await refresh()
        #expect(fake.invocations.filter { $0.args == pull }.count == 1)
        #expect(recorded == ["remote"])
        #expect(handoffs.isEmpty)
    }

    @Test("@spec GIT-6.17: If the checkout index is locked before an Auto-Track Remote mutation, then the application shall wait briefly within the command deadline and leave a persistent lock untouched without replaying the mutation.", arguments: [true, false])
    func lockedDirtyCheckout(transient: Bool) async throws {
        let (root, clone) = try await #require(GitFixtureScope.template).checkout()
        defer { try? FileManager.default.removeItem(at: root) }
        try #require(try await shellInRepoOffMain("""
            git -C ../seed commit --allow-empty -qm remote && git -C ../seed push -q && git fetch -q origin && \
            echo staged >> file.txt && git add file.txt && echo mine > notes.txt
            """, at: clone) == 0)
        let lock = clone.appendingPathComponent(".git/index.lock")
        try Data("owner".utf8).write(to: lock)
        let run = try await runRealTracker(at: clone, sleepForIndex: { duration in
            if transient {
                try FileManager.default.removeItem(at: lock)
            } else {
                try await Task.sleep(for: duration)
            }
        })
        if transient {
            #expect(run.handoffs.isEmpty)
            #expect(run.after.localCommit == run.before.remoteCommit)
        } else {
            #expect(run.handoffs.count == 1)
            let detail = try #require(run.handoffs.first?.detail)
            #expect(detail.contains("git stash push"))
            #expect(detail.contains("index.lock"))
            #expect(try String(contentsOf: lock, encoding: .utf8) == "owner")
            #expect(run.after.localCommit == run.before.localCommit)
        }
        #expect(try await stashCommits(at: clone).isEmpty)
        #expect(try await GitRunner.run(args: ["diff", "--cached", "--name-only"], at: clone.path) == "file.txt\n")
        #expect(try String(contentsOf: clone.appendingPathComponent("notes.txt"), encoding: .utf8) == "mine\n")
    }

    @Test func failedStashPushHandsOffTheEntryItStored() async throws {
        let commit = String(repeating: "c", count: 40)
        let fake = FakeCLIExecutor()
        stubNoPendingOperation(fake)
        let tag = "graftty-auto-track-test"
        fake.stub(command: "git", args: ["branch", "--show-current"], output: .init(stdout: "main\n", stderr: "", exitCode: 0))
        // Git stores the entry before cleaning the tree, so a late failure
        // can leave changes only in the stash.
        fake.stub(command: "git", args: ["stash", "push", "--include-untracked", "-m", tag],
                  output: .init(stdout: "", stderr: "warning: failed to remove build/: Permission denied", exitCode: 1))
        fake.stub(command: "git", args: ["stash", "list", "--format=%H %gs"], output: .init(stdout: "\(commit) On main: \(tag)\n", stderr: "", exitCode: 0))
        do {
            try await GitAutoTracking.perform(.pull(path: "/repo", branch: "main"), using: fake, stashTag: tag)
            Issue.record("A failed stash push must hand off its error")
        } catch let error as GitAutoTracking.PullHandoffError {
            #expect(error.stash == .conflicted(commit: commit))
            #expect(error.detail.contains("Permission denied"))
        }
        #expect(!fake.invocations.contains { $0.args.first == "pull" })
    }

    @Test("@spec GIT-6.21: If Git reports a failure after storing the Auto-Track Remote stash, then the application shall reapply that stash without pulling, drop it only once it reapplies cleanly, and hand off the original error.")
    func failedStashPushRestoresTheEntryItStored() async throws {
        let commit = String(repeating: "c", count: 40)
        let fake = FakeCLIExecutor()
        stubNoPendingOperation(fake)
        let tag = "graftty-auto-track-test"
        fake.stub(command: "git", args: ["branch", "--show-current"], output: .init(stdout: "main\n", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "push", "--include-untracked", "-m", tag],
                  output: .init(stdout: "", stderr: "fatal: failed to read object: Operation not permitted", exitCode: 1))
        fake.stub(command: "git", args: ["stash", "list", "--format=%H %gs"], output: .init(stdout: "\(commit) On main: \(tag)\n", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "apply", "--index", commit], output: .init(stdout: "", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["diff", "--name-only", "--ignore-submodules", commit], output: .init(stdout: "", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["status", "--porcelain"], output: .init(stdout: " M file.txt\n", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "drop", "stash@{0}"], output: .init(stdout: "Dropped stash@{0} (\(commit))\n", stderr: "", exitCode: 0))
        let failure = await #expect(throws: GitAutoTracking.PullHandoffError.self) {
            try await GitAutoTracking.perform(.pull(path: "/repo", branch: "main"), using: fake, stashTag: tag)
        }
        #expect(failure?.stash == nil)
        #expect(failure?.detail.contains("Operation not permitted") == true)
        #expect(fake.invocations.map(\.args).contains(["stash", "drop", "stash@{0}"]))
        #expect(!fake.invocations.contains { $0.args.first == "pull" })
    }

    /// Git cannot delete a file in a read-only directory, so the push fails
    /// after removing the others, and the apply cannot replace that one file.
    @Test(.enabled(if: geteuid() != 0, "Root bypasses directory write permissions"))
    func partlyCleanedCheckoutGetsItsFilesBack() async throws {
        let (root, clone) = try await #require(GitFixtureScope.template).checkout()
        let locked = clone.appendingPathComponent("locked").path
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked)
            try? FileManager.default.removeItem(at: root)
        }
        try #require(try await shellInRepoOffMain("""
            git -C ../seed commit --allow-empty -qm remote && git -C ../seed push -q && git fetch -q origin && \
            echo dirty >> file.txt && echo mine > notes.txt && mkdir locked && echo kept > locked/kept.txt && chmod 555 locked
            """, at: clone) == 0)
        let run = try await runRealTracker(at: clone)
        let handoff = try #require(run.handoffs.first)
        #expect(handoff.detail.contains("git stash push"))
        #expect(run.after.localCommit == run.before.localCommit)
        #expect(try String(contentsOf: clone.appendingPathComponent("file.txt"), encoding: .utf8).hasSuffix("dirty\n"))
        #expect(try String(contentsOf: clone.appendingPathComponent("notes.txt"), encoding: .utf8) == "mine\n")
        #expect(try String(contentsOf: clone.appendingPathComponent("locked/kept.txt"), encoding: .utf8) == "kept\n")
        // An apply that was not clean keeps its entry.
        let stash = try #require(handoff.stashCommit)
        #expect(try await stashCommits(at: clone) == [stash])
    }

    /// A reset that fails midway leaves the staged entries in the index, so
    /// Git finds nothing to apply and succeeds without restoring the files.
    /// In the second case reset undoes a staged deletion, so the file comes
    /// back untracked.
    @Test(.enabled(if: geteuid() != 0, "Root bypasses directory write permissions"), arguments: ["added.txt", "file.txt"])
    func partlyResetCheckoutKeepsItsStash(affected: String) async throws {
        let edit = affected == "added.txt" ? "echo staged >> file.txt && echo new > added.txt" : "git rm -q file.txt"
        let (root, clone) = try await #require(GitFixtureScope.template).checkout()
        let locked = clone.appendingPathComponent("locked").path
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked)
            try? FileManager.default.removeItem(at: root)
        }
        try #require(try await shellInRepoOffMain("""
            git -C ../seed commit --allow-empty -qm remote && git -C ../seed push -q && git fetch -q origin && \
            mkdir locked && echo base > locked/kept.txt && git add . && git commit -qm local && \
            \(edit) && echo staged >> locked/kept.txt && git add . && chmod 555 locked
            """, at: clone) == 0)
        let run = try await runRealTracker(at: clone)
        let handoff = try #require(run.handoffs.first)
        let stash = try #require(handoff.stashCommit)
        #expect(handoff.stash == .conflicted(commit: stash))
        #expect(handoff.detail.contains(affected))
        #expect(try await stashCommits(at: clone) == [stash])
    }

    @Test(arguments: [false, true])
    func failedStashPushDoesNotRestoreIntoABusyCheckout(merging: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let metadata = root.appendingPathComponent(".git")
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        let commit = String(repeating: "c", count: 40)
        let fake = FakeCLIExecutor()
        stubNoPendingOperation(fake)
        let tag = "graftty-auto-track-test"
        fake.stub(command: "git", args: ["branch", "--show-current"], output: .init(stdout: "main\n", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "push", "--include-untracked", "-m", tag], output: .init(stdout: "", stderr: "fatal: late failure", exitCode: 1))
        fake.stub(command: "git", args: ["stash", "list", "--format=%H %gs"], output: .init(stdout: "\(commit) On main: \(tag)\n", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["status", "--porcelain"], output: .init(stdout: "", stderr: "", exitCode: 0))
        let executor = InterferingExecutor(fake: fake, after: ["stash", "push"]) {
            if merging {
                fake.stub(command: "git", args: ["rev-parse", "-q", "--verify", "MERGE_HEAD"], output: .init(stdout: commit, stderr: "", exitCode: 0))
            } else {
                try Data().write(to: metadata.appendingPathComponent("index.lock"))
            }
        }
        let failure = await #expect(throws: GitAutoTracking.PullHandoffError.self) {
            try await GitAutoTracking.perform(.pull(path: root.path, branch: "main"), using: executor, stashTag: tag)
        }
        #expect(failure?.stash == .unapplied(commit: commit))
        #expect(failure?.detail.contains("late failure") == true)
        #expect(merging || failure?.detail.contains("index.lock") == true)
        #expect(!fake.invocations.contains { $0.args.starts(with: ["stash", "apply"]) || $0.args.starts(with: ["stash", "drop"]) })
    }

    /// Stopping a timed-out push leaves its `git clean` or `git reset` child
    /// running, so a restore would race it.
    @Test func timedOutStashPushKeepsItsEntryWithoutRestoring() async throws {
        let commit = String(repeating: "c", count: 40)
        let fake = FakeCLIExecutor()
        stubNoPendingOperation(fake)
        let tag = "graftty-auto-track-test"
        fake.stub(command: "git", args: ["branch", "--show-current"], output: .init(stdout: "main\n", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "push", "--include-untracked", "-m", tag], error: .timedOut(command: "git", seconds: 20))
        fake.stub(command: "git", args: ["stash", "list", "--format=%H %gs"], output: .init(stdout: "\(commit) On main: \(tag)\n", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "apply", "--index", commit], output: .init(stdout: "", stderr: "", exitCode: 0))
        let failure = await #expect(throws: GitAutoTracking.PullHandoffError.self) {
            try await GitAutoTracking.perform(.pull(path: "/repo", branch: "main"), using: fake, stashTag: tag)
        }
        #expect(failure?.stash == .conflicted(commit: commit))
        #expect(failure?.detail.contains("timed out") == true)
        #expect(!fake.invocations.contains { $0.args.starts(with: ["stash", "apply"]) || $0.args.starts(with: ["stash", "drop"]) })
    }

    @Test(arguments: [false, true])
    func refusedPullRechecksTheCheckoutUnderAFreshBudget(switchBranch: Bool) async throws {
        let fake = FakeCLIExecutor()
        stubNoPendingOperation(fake)
        let tag = "graftty-auto-track-test"
        fake.stub(command: "git", args: ["branch", "--show-current"], output: .init(stdout: "main\n", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["status", "--porcelain", "--untracked-files=no"], output: .init(stdout: "", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["pull", "--no-edit", "--no-rebase", "--", "origin", "refs/heads/main"],
                  output: .init(stdout: "", stderr: "error: The following untracked working tree files would be overwritten by merge:\n\tnotes.txt", exitCode: 1))
        fake.stub(command: "git", args: ["stash", "push", "--include-untracked", "-m", tag], output: .init(stdout: "", stderr: "", exitCode: 1))
        fake.stub(command: "git", args: ["stash", "list", "--format=%H %gs"], output: .init(stdout: "", stderr: "", exitCode: 0))
        let executor = InterferingExecutor(fake: fake, after: ["pull"]) {
            if switchBranch {
                fake.stub(command: "git", args: ["branch", "--show-current"], output: .init(stdout: "feature\n", stderr: "", exitCode: 0))
            }
        }
        var budget = 0
        let attempted = try? await GitAutoTracking.perform(.pull(path: "/repo", branch: "main"), using: executor, stashTag: tag, makeDeadline: {
            budget += 60
            return GitCommandDeadline(timeout: .seconds(budget))
        })
        let push = fake.invocations.first { $0.args.starts(with: ["stash", "push"]) }
        if switchBranch {
            #expect(attempted == false)
            #expect(push == nil)
        } else {
            #expect(try #require(push?.timeout) > .seconds(60))
        }
    }

    @Test("@spec GIT-6.22: While a main checkout's only local changes are untracked files, Auto-Track Remote shall pull without stashing them, and shall stash and reapply them only if Git refuses the pull because it would overwrite one.", arguments: [false, true])
    func untrackedFilesStayInPlace(collides: Bool) async throws {
        let commit = String(repeating: "a", count: 40)
        let fake = FakeCLIExecutor()
        stubNoPendingOperation(fake)
        let tag = "graftty-auto-track-test"
        let pull = ["pull", "--no-edit", "--no-rebase", "--", "origin", "refs/heads/main"]
        fake.stub(command: "git", args: ["branch", "--show-current"], output: .init(stdout: "main\n", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["status", "--porcelain", "--untracked-files=no"], output: .init(stdout: "", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: pull, output: collides
            ? .init(stdout: "", stderr: "error: The following untracked working tree files would be overwritten by merge:\n\tnotes.txt", exitCode: 1)
            : .init(stdout: "", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "push", "--include-untracked", "-m", tag], output: .init(stdout: "Saved\n", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "list", "--format=%H %gs"], output: .init(stdout: "\(commit) On main: \(tag)\n", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "apply", "--index", commit], output: .init(stdout: "", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "drop", "stash@{0}"], output: .init(stdout: "", stderr: "", exitCode: 0))
        _ = try? await GitAutoTracking.perform(.pull(path: "/repo", branch: "main"), using: fake, stashTag: tag)
        let steps = fake.invocations.map(\.args).filter { $0 == pull || $0.starts(with: ["stash", "push"]) }.map { $0[0] }
        #expect(steps == (collides ? ["pull", "stash", "pull"] : ["pull"]))
    }

    /// The last case pulls a file over a directory of untracked files, which
    /// Git refuses with a different message.
    @Test(arguments: ["other.txt", "notes/mine.txt", "notes"])
    func realPullKeepsUntrackedFiles(incoming: String) async throws {
        let (root, clone) = try await #require(GitFixtureScope.template).checkout()
        defer { try? FileManager.default.removeItem(at: root) }
        try #require(try await shellInRepoOffMain("""
            mkdir -p "$(dirname ../seed/\(incoming))" && echo theirs > ../seed/\(incoming) && git -C ../seed add . && git -C ../seed commit -qm remote && \
            git -C ../seed push -q && git fetch -q origin && mkdir notes && echo mine > notes/mine.txt
            """, at: clone) == 0)
        let run = try await runRealTracker(at: clone)
        #expect(run.after.localCommit == run.before.remoteCommit)
        if incoming != "other.txt" {
            // Both versions survive: the pulled file and the stash entry.
            let stash = try #require(run.handoffs.first?.stashCommit)
            #expect(try await stashCommits(at: clone) == [stash])
        } else {
            #expect(run.handoffs.isEmpty)
            #expect(try String(contentsOf: clone.appendingPathComponent("notes/mine.txt"), encoding: .utf8) == "mine\n")
            #expect(try await stashCommits(at: clone).isEmpty)
        }
    }

    @Test func unreadableStashListStopsBeforePulling() async throws {
        let fake = FakeCLIExecutor()
        stubNoPendingOperation(fake)
        let tag = "graftty-auto-track-test"
        fake.stub(command: "git", args: ["branch", "--show-current"], output: .init(stdout: "main\n", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "push", "--include-untracked", "-m", tag], output: .init(stdout: "Saved\n", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "list", "--format=%H %gs"], output: .init(stdout: "", stderr: "fatal: broken", exitCode: 128))
        fake.stub(command: "git", args: ["pull", "--no-edit", "--no-rebase", "--", "origin", "refs/heads/main"], output: .init(stdout: "", stderr: "", exitCode: 0))
        let error = await #expect(throws: GitAutoTracking.PullHandoffError.self) {
            try await GitAutoTracking.perform(.pull(path: "/repo", branch: "main"), using: fake, stashTag: tag)
        }
        #expect(error?.detail.contains(tag) == true)
        #expect(!fake.invocations.map(\.args).contains(["pull", "--no-edit", "--no-rebase", "--", "origin", "refs/heads/main"]))
    }

    @Test func dropRestoresAnotherSessionsEntry() async throws {
        let ours = String(repeating: "a", count: 40)
        let theirs = String(repeating: "b", count: 40)
        let fake = FakeCLIExecutor()
        stubNoPendingOperation(fake)
        let tag = "graftty-auto-track-test"
        fake.stub(command: "git", args: ["branch", "--show-current"], output: .init(stdout: "main\n", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "push", "--include-untracked", "-m", tag], output: .init(stdout: "Saved\n", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "list", "--format=%H %gs"], output: .init(stdout: "\(ours) On main: \(tag)\n", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["pull", "--no-edit", "--no-rebase", "--", "origin", "refs/heads/main"], output: .init(stdout: "", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "apply", "--index", ours], output: .init(stdout: "", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "apply", ours], output: .init(stdout: "", stderr: "", exitCode: 0))
        // Another session pushed an entry between the list and the drop.
        fake.stub(command: "git", args: ["stash", "drop", "stash@{0}"], output: .init(stdout: "Dropped stash@{0} (\(theirs))\n", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["show", "-s", "--format=%s", theirs], output: .init(stdout: "On main: their work\n", stderr: "", exitCode: 0))
        fake.stub(command: "git", args: ["stash", "store", "-m", "On main: their work", theirs], output: .init(stdout: "", stderr: "", exitCode: 0))
        try await GitAutoTracking.perform(.pull(path: "/repo", branch: "main"), using: fake, stashTag: tag)
        #expect(fake.invocations.map(\.args).contains(["stash", "store", "-m", "On main: their work", theirs]))
    }

    @Test("@spec GIT-6.10: If an automatic main-checkout pull fails or its stash does not reapply cleanly, then the application shall keep any unapplied stash, restore the changes itself under a fresh time budget when no merge is in progress, and hand off the stash commit ID and everything Git printed about the failure for the main checkout's agent and the user to resolve.")
    func failedReapplyHandsOffStash() async throws {
        let (root, clone) = try await #require(GitFixtureScope.template).checkout()
        defer { try? FileManager.default.removeItem(at: root) }
        try #require(try await shellInRepoOffMain("printf 'ALPHA\\nbeta\\ngamma\\n' > file.txt && git commit -am remote && git push", at: root.appendingPathComponent("seed")) == 0)
        try #require(try await shellInRepoOffMain("git fetch origin && printf 'Mine\\nbeta\\ngamma\\n' > file.txt", at: clone) == 0)
        let run = try await runRealTracker(at: clone)
        #expect(run.after.localCommit == run.before.remoteCommit)
        let handoff = try #require(run.handoffs.first)
        #expect(run.handoffs.count == 1)
        #expect(handoff.path == clone.path)
        #expect(handoff.branch == "main")
        #expect(handoff.detail.contains("git stash apply"))
        #expect(handoff.detail.contains("CONFLICT (content): Merge conflict in file.txt"))
        let stash = try #require(handoff.stashCommit)
        #expect(handoff.stash == .conflicted(commit: stash))
        #expect(try await stashCommits(at: clone) == [stash])
    }

    @Test func failedPullRestoresChangesAndHandsOffError() async throws {
        let (root, clone) = try await #require(GitFixtureScope.template).checkout()
        defer { try? FileManager.default.removeItem(at: root) }
        try #require(try await shellInRepoOffMain("""
            printf 'ALPHA\\nbeta\\ngamma\\n' > ../seed/file.txt && git -C ../seed commit -qam remote && git -C ../seed push -q && \
            git fetch origin && git remote set-url origin ../missing.git && echo mine > notes.txt && echo dirty >> file.txt
            """, at: clone) == 0)
        let run = try await runRealTracker(at: clone)
        let handoff = try #require(run.handoffs.first)
        #expect(handoff.stashCommit == nil)
        #expect(handoff.detail.contains("git pull"))
        #expect(handoff.detail.contains("status"))
        #expect(handoff.detail.contains("missing.git"))
        #expect(run.after.localCommit == run.before.localCommit)
        #expect(try String(contentsOf: clone.appendingPathComponent("notes.txt"), encoding: .utf8) == "mine\n")
        #expect(try String(contentsOf: clone.appendingPathComponent("file.txt"), encoding: .utf8).hasSuffix("dirty\n"))
        #expect(try await stashCommits(at: clone).isEmpty)
    }

    private struct RealTrackerRun {
        let before: GitAutoTracking.Snapshot
        let after: GitAutoTracking.Snapshot
        let handoffs: [GitAutoTracking.Handoff]
    }

    private func runRealTracker(
        at clone: URL, sleepForIndex: @escaping GitAutoTracking.IndexSleep = { try await Task.sleep(for: $0) }
    ) async throws -> RealTrackerRun {
        let executor = CLIRunner()
        var home = WorktreeEntry(path: clone.path, branch: "main")
        home.autoTrackEnabled = true
        let repo = RepoEntry(path: clone.path, displayName: "Repo", worktrees: [home], defaultBranchHint: "main")
        let before = try #require(await GitAutoTracking.readSnapshot(repo, using: executor))
        var handoffs: [GitAutoTracking.Handoff] = []
        let tracker = GitAutoTracking(readSnapshot: { await GitAutoTracking.readSnapshot($0, using: executor) },
                                      perform: { try await GitAutoTracking.perform($0, using: executor, sleepForIndex: sleepForIndex) })
        await tracker.refresh(repoPath: repo.path, getRepo: { repo }, onAttempt: { _ in },
                              onHandoff: { handoffs.append($0) })
        let after = try #require(await GitAutoTracking.readSnapshot(repo, using: executor))
        return RealTrackerRun(before: before, after: after, handoffs: handoffs)
    }

    private func stashCommits(at clone: URL) async throws -> [String] {
        try await GitRunner.run(args: ["stash", "list", "--format=%H"], at: clone.path, using: CLIRunner())
            .split(separator: "\n").map(String.init)
    }

    @Test("@spec GIT-6.7: While a pinned agent has auto-tracking enabled, the application shall measure its divergence against the local default branch plus its own remote branch when present, so failed merges remain visible before local default commits are pushed.")
    func realConflictRemainsBehindLocalDefault() async throws {
        let (root, clone) = try await #require(GitFixtureScope.template).checkout()
        defer { try? FileManager.default.removeItem(at: root) }
        // GitAutoTracking runs git through CLIRunner with the process
        // environment, so the merge needs a committer identity of its own.
        #expect(try shellInRepo("git config user.name Test && git config user.email test@test.com", at: clone) == 0)
        #expect(try shellInRepo("git switch -c role && printf 'role\\n' > file.txt && git commit -am role && git switch main && printf 'main\\n' > file.txt && git commit -am main && git switch role", at: clone) == 0)
        let executor = CLIRunner()
        let compute = WorktreeStatsStore.makeDefaultCompute(executor: executor, useLocalDefault: true)
        let before = await compute(clone.path, clone.path, "role", "main")
        #expect(before.stats?.behind == 1)
        #expect(before.stats?.mergeInProgress == false)
        #expect(before.stats?.upstreamRefs?.defaultRef == "refs/heads/main")
        let failure = await #expect(throws: GitAutoTracking.GitFailure.self) {
            try await GitAutoTracking.perform(.merge(path: clone.path, branch: "main"), using: executor)
        }
        #expect(failure?.output.contains("CONFLICT (content): Merge conflict in file.txt") == true)
        #expect(FileManager.default.fileExists(atPath: clone.appendingPathComponent(".git/MERGE_HEAD").path))
        let after = await compute(clone.path, clone.path, "role", "main")
        #expect(after.stats?.behind == 1)
        #expect(after.stats?.hasUncommittedChanges == true)
        #expect(after.stats?.mergeInProgress == true)
        // The regular origin comparison cannot see the unpushed main commit.
        let origin = await WorktreeStatsStore.makeDefaultCompute(executor: executor)(clone.path, clone.path, "role", "main")
        #expect(origin.stats?.behind == 0)
    }

    @MainActor
    private final class Fixture {
        var repo: RepoEntry
        var snapshot = GitAutoTracking.Snapshot(branch: "trunk", localCommit: "local", remoteCommit: "remote")
        var afterPull: GitAutoTracking.Snapshot?
        var operations: [GitAutoTracking.Operation] = []
        var refreshed: [String] = []
        var reads = 0
        var fails = false

        init() {
            let main = WorktreeEntry(path: "/repo", branch: "trunk")
            var role = WorktreeEntry(path: "/repo/role", branch: "role")
            role.isPinned = true
            role.autoTrackEnabled = true
            repo = RepoEntry(path: "/repo", displayName: "Repo", worktrees: [main, role], defaultBranchHint: "trunk")
        }

        func tracker(beforeOperation: @escaping @MainActor (GitAutoTracking.Operation) async -> Void = { _ in }) -> GitAutoTracking {
            GitAutoTracking(readSnapshot: { _ in
                self.reads += 1
                return self.snapshot
            }, perform: { operation in
                self.operations.append(operation)
                await beforeOperation(operation)
                if self.fails { throw CLIError.nonZeroExit(command: "git", exitCode: 1, stderr: "conflict") }
                if case .pull = operation, let afterPull = self.afterPull { self.snapshot = afterPull }
                return true
            })
        }

        func refresh(_ tracker: GitAutoTracking) async {
            await tracker.refresh(repoPath: repo.path, getRepo: { self.repo }, recordAttempt: { path, target in
                if let index = self.repo.worktrees.firstIndex(where: { $0.path == path }) {
                    self.repo.worktrees[index].autoTrackLastAttempt = target
                }
            }, onAttempt: { self.refreshed.append($0) })
        }
    }
}
