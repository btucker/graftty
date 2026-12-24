import Foundation

/// Serializes opt-in tracking per repository. Failed targets remain attempted
/// until their upstream commit changes or the user re-enables tracking.
///
/// The per-repo in-flight guard deliberately has no abandonment threshold,
/// unlike the read-only pollers built on `RepoPollScheduler`. Tracking runs
/// mutating `git pull` and `git merge` commands. Superseding a slow one would
/// start a second command in the same checkout while the first still holds
/// `index.lock`. The second would fail, and because a target is marked
/// attempted before the command runs, that upstream commit would never be
/// retried. Each operation is bounded by its own 20-second deadline instead;
/// retrying a refused pull, and locating and restoring a main checkout's
/// stashed changes, get fresh budgets.
@MainActor
public final class GitAutoTracking {
    public struct Snapshot: Sendable {
        public let branch: String
        public let localCommit: String?
        public let remoteCommit: String?

        public init(branch: String, localCommit: String?, remoteCommit: String?) {
            self.branch = branch
            self.localCommit = localCommit
            self.remoteCommit = remoteCommit
        }
    }

    public enum Operation: Equatable, Sendable {
        case pull(path: String, branch: String)
        case merge(path: String, branch: String)
    }

    public typealias ReadSnapshot = @MainActor (RepoEntry) async -> Snapshot?
    /// False means the checkout was ineligible and there is no work to recover.
    public typealias Perform = @MainActor (Operation) async throws -> Bool

    /// @spec GIT-6.10
    /// Git's report for the checkout that needs attention. Only a pull
    /// in the main checkout can leave stashed changes to recover.
    public struct Handoff: Equatable, Sendable {
        public enum Stash: Equatable, Sendable {
            /// The checkout needs attention before the saved changes can be applied.
            case unapplied(commit: String)
            /// Reapplying failed, possibly after restoring part of the changes;
            /// the entry is kept.
            case conflicted(commit: String)
        }

        public let repoPath: String
        public let path: String
        public let branch: String
        public let stash: Stash?
        public let detail: String

        public var isMerge: Bool { path != repoPath }

        public init(path: String, branch: String, stash: Stash?, detail: String, repoPath: String? = nil) {
            self.repoPath = repoPath ?? path
            self.path = path
            self.branch = branch
            self.stash = stash
            self.detail = detail
        }

        public var stashCommit: String? {
            switch stash {
            case .unapplied(let commit), .conflicted(let commit): commit
            case nil: nil
            }
        }
    }

    public typealias PullHandoff = Handoff

    public struct Target: Codable, Equatable, Sendable {
        public let id: UUID
        public let upstreamBranch: String
        public let commit: String
    }

    private let readSnapshot: ReadSnapshot
    private let perform: Perform
    private let backgroundProcessLimiter: BackgroundProcessLimiter
    private var attempted: [String: Target] = [:]
    private var inFlight: Set<String> = []
    private var pending: Set<String> = []

    public init(
        readSnapshot: @escaping ReadSnapshot = GitAutoTracking.defaultReadSnapshot,
        perform: @escaping Perform = GitAutoTracking.defaultPerform,
        backgroundProcessLimiter: BackgroundProcessLimiter = BackgroundProcessLimiter(capacity: 4)
    ) {
        self.readSnapshot = readSnapshot
        self.perform = perform
        self.backgroundProcessLimiter = backgroundProcessLimiter
    }

    public nonisolated static func menuTitle(worktree: WorktreeEntry, repo: RepoEntry) -> String? {
        guard repo.isGitTracked, worktree.state.hasOnDiskWorktree,
              worktree.path == repo.path || worktree.isPinned else { return nil }
        return worktree.path == repo.path ? "Auto-Track Remote" : "Auto-Track Default Branch"
    }

    @discardableResult
    public nonisolated static func setEnabled(_ enabled: Bool, worktreeID: UUID, in repos: inout [RepoEntry]) -> Bool {
        for repoIndex in repos.indices {
            guard let index = repos[repoIndex].worktrees.firstIndex(where: { $0.id == worktreeID }),
                  menuTitle(worktree: repos[repoIndex].worktrees[index], repo: repos[repoIndex]) != nil else { continue }
            repos[repoIndex].worktrees[index].autoTrackEnabled = enabled
            repos[repoIndex].worktrees[index].autoTrackLastAttempt = nil
            return true
        }
        return false
    }

    /// The inbox row waits for the affected worktree's agent. The notice
    /// reaches the user even if no agent is running there.
    public nonisolated static func deliver(
        _ handoff: Handoff,
        via dispatcher: TeamEventDispatcher,
        in repos: inout [RepoEntry],
        at now: Date
    ) {
        do {
            try dispatcher.dispatchAutoTrackHandoff(handoff, repos: repos)
        } catch {
            NSLog("[Graftty] auto-track handoff dispatch failed for %@: %@", handoff.path, String(describing: error))
        }
        raiseNotice(for: handoff, in: &repos, at: now)
    }

    /// @spec GIT-6.11
    /// Flags the affected worktree in the sidebar so the user sees the handoff
    /// even when no agent is running there to receive it.
    public nonisolated static func raiseNotice(for handoff: Handoff, in repos: inout [RepoEntry], at now: Date) {
        guard let repoIndex = repos.firstIndex(where: { $0.path == handoff.repoPath }),
              let index = repos[repoIndex].worktrees.firstIndex(where: { $0.path == handoff.path }) else { return }
        // Keep outstanding provider prompts visible. The merge report goes to the inbox.
        if handoff.isMerge, repos[repoIndex].worktrees[index].attention?.source == .agentStop { return }
        let text = if handoff.isMerge {
            "Auto-track merge failed"
        } else {
            handoff.stash == nil ? "Auto-track pull failed" : "Auto-track pull stashed changes"
        }
        repos[repoIndex].worktrees[index].setAttention(Attention(text: text, timestamp: now), pane: nil)
    }

    public func reset(worktreePath: String) {
        attempted.removeValue(forKey: worktreePath)
    }

    public func refresh(
        repoPath: String,
        getRepo: @escaping @MainActor () -> RepoEntry?,
        recordAttempt: @escaping @MainActor (String, Target) -> Void = { _, _ in },
        onAttempt: @escaping @MainActor (String) -> Void,
        onHandoff: @escaping @MainActor (Handoff) -> Void = { _ in }
    ) async {
        guard inFlight.insert(repoPath).inserted else {
            pending.insert(repoPath)
            return
        }
        defer { inFlight.remove(repoPath) }
        repeat {
            await backgroundProcessLimiter.run { @MainActor in
                // This read covers signals received while waiting for a permit.
                self.pending.remove(repoPath)
                await self.refreshOnce(getRepo: getRepo, recordAttempt: recordAttempt, onAttempt: onAttempt, onHandoff: onHandoff)
            }
        } while pending.contains(repoPath)
    }

    private func refreshOnce(
        getRepo: @MainActor () -> RepoEntry?,
        recordAttempt: @MainActor (String, Target) -> Void,
        onAttempt: @MainActor (String) -> Void,
        onHandoff: @MainActor (Handoff) -> Void
    ) async {
        guard let repo = getRepo(), repo.isGitTracked else { return }
        for worktree in repo.worktrees where !isEnabled(worktree, repo: repo) {
            attempted.removeValue(forKey: worktree.path)
        }
        guard repo.worktrees.contains(where: { isEnabled($0, repo: repo) }),
              var snapshot = await readSnapshot(repo) else { return }

        if let current = getRepo(), current.id == repo.id, current.path == repo.path,
           let home = current.worktrees.first(where: { $0.path == current.path }),
           isEnabled(home, repo: current), let commit = snapshot.remoteCommit {
            let pulled = await attempt(repoPath: repo.path, worktree: home,
                                       snapshot: snapshot, commit: commit, recordAttempt: recordAttempt, onAttempt: onAttempt,
                                       onHandoff: onHandoff)
            // Even a failed pull can move the local branch. Read it again
            // if a linked checkout could use the result.
            if pulled {
                guard let latest = getRepo(), latest.id == repo.id, latest.path == repo.path,
                      latest.worktrees.contains(where: { isMergeCandidate($0, repo: latest) }),
                      let updated = await readSnapshot(latest) else { return }
                snapshot = updated
            }
        }

        guard let commit = snapshot.localCommit else { return }
        for id in repo.worktrees.map(\.id) {
            guard let current = getRepo(), current.id == repo.id, current.path == repo.path,
                  let worktree = current.worktrees.first(where: { $0.id == id }),
                  isMergeCandidate(worktree, repo: current), worktree.branch != snapshot.branch else { continue }
            _ = await attempt(repoPath: repo.path, worktree: worktree, snapshot: snapshot, commit: commit,
                              recordAttempt: recordAttempt, onAttempt: onAttempt) { handoff in
                // A different agent may have taken over the same path while Git was running.
                guard let latest = getRepo(), latest.id == repo.id,
                      latest.worktrees.contains(where: { $0.id == id && $0.path == handoff.path }) else { return }
                onHandoff(handoff)
            }
        }
    }

    private func isEnabled(_ worktree: WorktreeEntry, repo: RepoEntry) -> Bool {
        worktree.autoTrackEnabled && Self.menuTitle(worktree: worktree, repo: repo) != nil
    }

    private func isMergeCandidate(_ worktree: WorktreeEntry, repo: RepoEntry) -> Bool {
        worktree.path != repo.path && !worktree.branch.isEmpty && isEnabled(worktree, repo: repo)
    }

    private func attempt(
        repoPath: String,
        worktree: WorktreeEntry,
        snapshot: Snapshot,
        commit: String,
        recordAttempt: @MainActor (String, Target) -> Void,
        onAttempt: @MainActor (String) -> Void,
        onHandoff: @MainActor (Handoff) -> Void
    ) async -> Bool {
        let operation: Operation = worktree.path == repoPath
            ? .pull(path: worktree.path, branch: snapshot.branch)
            : .merge(path: worktree.path, branch: snapshot.branch)
        let target = Target(id: worktree.id, upstreamBranch: snapshot.branch, commit: commit)
        guard attempted[worktree.path] != target, worktree.autoTrackLastAttempt != target else { return false }
        // Mark before awaiting so failure events cannot trigger a retry loop.
        attempted[worktree.path] = target
        do {
            guard try await perform(operation) else {
                if attempted[worktree.path] == target { attempted.removeValue(forKey: worktree.path) }
                return false
            }
        } catch {
            NSLog("[Graftty] auto-tracking failed for %@: %@", worktree.path, String(describing: error))
            let unfinished = error as? PullHandoffError
            onHandoff(Handoff(path: worktree.path, branch: snapshot.branch, stash: unfinished?.stash,
                              detail: unfinished?.detail ?? Self.describe(error), repoPath: repoPath))
        }
        // A toggle reset during the await belongs to the new opt-in and must
        // not be overwritten by this older operation's completion.
        if attempted[worktree.path] == target { recordAttempt(worktree.path, target) }
        onAttempt(worktree.path)
        return true
    }

    public nonisolated static let defaultReadSnapshot: ReadSnapshot = { repo in
        await readSnapshot(repo, using: nil)
    }

    static func readSnapshot(_ repo: RepoEntry, using executor: CLIExecutor?) async -> Snapshot? {
        let deadline = GitCommandDeadline(timeout: .seconds(20))
        let resolved = await GitOriginDefaultBranch.resolve(repoPath: repo.path, deadline: deadline, using: executor)
        guard let branch = resolved ?? repo.defaultBranchHint, !branch.isEmpty else { return nil }
        return await readTips(branch: branch, repoPath: repo.path, deadline: deadline, using: executor)
    }

    static func readTips(
        branch: String,
        repoPath: String,
        deadline: GitCommandDeadline,
        using executor: CLIExecutor?
    ) async -> Snapshot {
        func commits(_ refs: [String]) async -> [String] {
            // A later corrupt object can fail the command after Git prints a valid tip.
            guard let result = try? await GitRunner.capture(
                args: ["rev-parse", "--revs-only", "--end-of-options"] + refs, at: repoPath,
                timeout: deadline.remaining(), using: executor
            ) else { return [] }
            let ids = result.stdout.split(separator: "\n")
            guard ids.count <= refs.count, ids.allSatisfy(GitWorktreeStats.isObjectID) else { return [] }
            return ids.map(String.init)
        }
        let remoteRef = "refs/remotes/origin/\(branch)^{commit}"
        let tips = await commits(["refs/heads/\(branch)^{commit}", remoteRef])
        // --revs-only stops at the first missing ref. If the local branch
        // is absent, the remote may still be a valid pull target.
        let remote = tips.isEmpty ? await commits([remoteRef]).first : tips.dropFirst().first
        return Snapshot(branch: branch, localCommit: tips.first, remoteCommit: remote)
    }

    public nonisolated static let defaultPerform: Perform = { operation in
        try await perform(operation, using: nil)
    }

    /// Thrown by a main-checkout pull that could not finish on its own.
    struct PullHandoffError: Error {
        let stash: Handoff.Stash?
        let detail: String
    }

    /// A failed Git command with everything it printed. Merges and stash
    /// applies report their conflicts on stdout, not stderr.
    struct GitFailure: Error {
        let output: String
        var exitCode: Int32?
        // Only a dispatched apply can leave partial changes in the checkout.
        var mayHaveAppliedStash = false
    }

    private nonisolated static let pendingHeads = ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD"]

    /// Quiet rev-parse uses status 1 for an absent ref. A timeout or
    /// repository error gives us no assurance that it is safe to proceed.
    private static func hasPendingOperation(_ git: GitCommand) async throws -> Bool {
        for head in pendingHeads {
            do {
                _ = try await git(["rev-parse", "-q", "--verify", head])
                return true
            } catch let failure as GitFailure where failure.exitCode == 1 {
                continue
            }
        }
        return false
    }

    /// Only a preflight check may signal this. Once Git starts, a failure
    /// can mean partial changes and must still be handed off.
    private struct IneligibleCheckout: Error {
        let detail: String
    }

    typealias IndexSleep = @Sendable (Duration) async throws -> Void

    /// A lock can outlive a partially completed mutation. Poll the file
    /// before starting Git and never replay a command to resolve contention.
    private nonisolated static func waitForIndex(
        at path: String, step: String, deadline: GitCommandDeadline, sleep: IndexSleep
    ) async throws -> Bool {
        guard let directory = GitdirResolver.resolveGitDirectory(repoPath: path) else { return false }
        return try await waitForIndexLock(in: directory, step: step, deadline: deadline, sleep: sleep)
    }

    private nonisolated static func waitForIndexLock(
        in directory: String, step: String, deadline: GitCommandDeadline, sleep: IndexSleep
    ) async throws -> Bool {
        let lock = directory + "/index.lock"
        guard FileManager.default.fileExists(atPath: lock) else { return false }
        let limit = ContinuousClock.now.advanced(by: min(.seconds(1), (try? deadline.remaining()) ?? .zero))
        while FileManager.default.fileExists(atPath: lock) {
            let remaining = ContinuousClock.now.duration(to: limit)
            guard remaining > .zero else {
                throw GitFailure(output: "\(step) did not start because index.lock is still present.")
            }
            try await sleep(min(.milliseconds(50), remaining))
        }
        return true
    }

    private enum MergeReadiness { case ready, recheckBranch, verifyWithGit, pending }

    private nonisolated static func mergeReadiness(
        at path: String, deadline: GitCommandDeadline, sleep: IndexSleep
    ) async throws -> MergeReadiness {
        guard let directory = GitdirResolver.resolveGitDirectory(repoPath: path) else { return .ready }
        let waited = try await waitForIndexLock(in: directory, step: "git merge", deadline: deadline, sleep: sleep)
        // These per-worktree files can outlive the lock across several refreshes.
        // Check them on every attempt without spawning three more Git processes.
        if pendingHeads.contains(where: { FileManager.default.fileExists(atPath: directory + "/" + $0) }) {
            return .pending
        }
        // Reftable can store CHERRY_PICK_HEAD and REVERT_HEAD without loose files.
        guard let common = GitdirResolver.resolveCommonGitDirectory(repoPath: path),
              !FileManager.default.fileExists(atPath: common + "/reftable") else { return .verifyWithGit }
        return waited ? .recheckBranch : .ready
    }

    /// One auto-track Git command, bounded by a shared budget.
    typealias GitCommand = (_ args: [String]) async throws -> String

    @discardableResult
    static func perform(
        _ operation: Operation,
        using executor: CLIExecutor?,
        stashTag: String = "graftty-auto-track-\(UUID().uuidString)",
        sleepForIndex: @escaping IndexSleep = { try await Task.sleep(for: $0) },
        makeDeadline: () -> GitCommandDeadline = { GitCommandDeadline(timeout: .seconds(20)) }
    ) async throws -> Bool {
        func budgeted(at path: String, deadline: GitCommandDeadline) -> GitCommand {
            func stepName(_ args: [String]) -> String {
                // Only the verb and stash subcommand are fixed literals.
                // Never include ref names, stash messages or Git configuration.
                return "git " + args.prefix(args.first == "stash" ? 2 : 1).joined(separator: " ")
            }
            func run(_ args: [String]) async throws -> String {
                let step = stepName(args)
                let out: CLIOutput
                var applying = false
                do {
                    let remaining = try deadline.remaining()
                    applying = args.starts(with: ["stash", "apply"])
                    out = try await GitRunner.captureAll(args: args, at: path, timeout: remaining,
                                                         allowSSH: args.first == "pull", using: executor)
                } catch {
                    throw GitFailure(output: "\(step) failed. \(describe(error))", mayHaveAppliedStash: applying)
                }
                guard out.exitCode == 0 else {
                    let output = ["\(step) exited with status \(out.exitCode).", out.stderr, out.stdout]
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: "\n")
                    throw GitFailure(output: output, exitCode: out.exitCode, mayHaveAppliedStash: applying)
                }
                return out.stdout
            }
            return { args in
                let applying = args.starts(with: ["stash", "apply"])
                if case .pull(_, let branch) = operation,
                   applying || args.first == "pull" || args.starts(with: ["stash", "push"]) {
                    let step = stepName(args)
                    let waited = try await waitForIndex(at: path, step: step, deadline: deadline, sleep: sleepForIndex)
                    // The lock owner may have switched branches, including
                    // during a failed pull before we began restoring changes.
                    if waited || applying || args.first == "pull" {
                        let current = try await run(["branch", "--show-current"])
                        guard current.trimmingCharacters(in: .whitespacesAndNewlines) == branch else {
                            throw IneligibleCheckout(detail: "\(step) stopped because the checkout branch changed.")
                        }
                    }
                    if waited, try await hasPendingOperation(run) {
                        throw IneligibleCheckout(detail: "\(step) stopped because a Git operation is in progress.")
                    }
                }
                return try await run(args)
            }
        }

        switch operation {
        case .pull(let path, let branch):
            let git = budgeted(at: path, deadline: makeDeadline())
            guard !branch.isEmpty, branch.utf8.first != 0x2D,
                  try await canPull(branch, git: git) else { return false }
            return try await pullPreservingChanges(branch: branch, tag: stashTag, git: git, freshBudget: {
                budgeted(at: path, deadline: makeDeadline())
            })
        case .merge(let path, let branch):
            let deadline = makeDeadline()
            let git = budgeted(at: path, deadline: deadline)
            func currentBranch() async throws -> String {
                try await git(["branch", "--show-current"]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            // Never merge into a detached HEAD or the default branch after a
            // checkout raced the monitor.
            let current = try await currentBranch()
            guard !current.isEmpty, current != branch else { return false }
            switch try await mergeReadiness(at: path, deadline: deadline, sleep: sleepForIndex) {
            case .pending: return false
            case .verifyWithGit:
                if try await hasPendingOperation(git) { return false }
                fallthrough
            case .recheckBranch:
                guard try await currentBranch() == current else { return false }
            case .ready: break
            }
            _ = try await git(["merge", "--no-edit", "--", "refs/heads/\(branch)"])
        }
        return true
    }

    /// Never pull a feature branch in the main checkout. Stashing would
    /// discard a merge, cherry-pick, or revert waiting to be committed.
    private static func canPull(_ branch: String, git: GitCommand) async throws -> Bool {
        guard try await git(["branch", "--show-current"])
            .trimmingCharacters(in: .whitespacesAndNewlines) == branch else { return false }
        return try await !hasPendingOperation(git)
    }

    /// Git's refusals to replace an untracked file, or a directory holding one.
    private nonisolated static let untrackedCollisions = [
        "untracked working tree files would be", "would lose untracked files in them",
    ]

    /// Sets uncommitted and untracked work aside so Git cannot refuse the
    /// pull, then puts it back. The stash stack is shared by every worktree,
    /// so the entry is found by its unique message and handled by commit ID.
    /// Locating and restoring the entry each get a fresh budget, so a slow
    /// stash or pull cannot leave the changes stranded in it.
    private static func pullPreservingChanges(
        branch: String,
        tag: String,
        git: @escaping GitCommand,
        freshBudget: () -> GitCommand
    ) async throws -> Bool {
        var git = git
        // An explicit merge keeps unpushed main-checkout commits from
        // stopping the pull when no pull.rebase preference is set.
        let pull = ["pull", "--no-edit", "--no-rebase", "--", "origin", "refs/heads/\(branch)"]
        // Git refuses, before changing anything, a pull that would overwrite
        // an untracked file, so those alone are no reason to stash (GIT-6.22).
        if let tracked = try? await git(["status", "--porcelain", "--untracked-files=no"]), tracked.isEmpty {
            do {
                _ = try await git(pull)
                return true
            } catch is IneligibleCheckout {
                return false
            } catch {
                // CLIRunner forces LC_ALL=C for Git diagnostics.
                guard let output = (error as? GitFailure)?.output,
                      untrackedCollisions.contains(where: { output.contains($0) }) else {
                    throw PullHandoffError(stash: nil, detail: describe(error))
                }
                // The refused pull may have spent most of its budget fetching,
                // long enough for the user to switch branches or start a merge.
                git = freshBudget()
                guard try await canPull(branch, git: git) else { return false }
            }
        }
        // Only a push that fails late needs this, to confirm its restore.
        let before = try? await git(["status", "--porcelain"])
        do {
            _ = try await git(["stash", "push", "--include-untracked", "-m", tag])
        } catch is IneligibleCheckout {
            return false
        } catch {
            // Git stores the entry before resetting and cleaning the tree, so
            // a push that fails or times out late may hold some changes only
            // in the stash. Put them back rather than leave that to the user
            // (GIT-6.21). Apply never overwrites a file the push left behind.
            let pushFailure = describe(error)
            guard let stored = try? await stashEntries(freshBudget()).first(where: { $0.subject.hasSuffix(": \(tag)") })?.commit else {
                throw PullHandoffError(stash: nil, detail: pushFailure)
            }
            // Stopping a timed-out push leaves its `git clean` or `git reset`
            // child running. Restoring now would race it.
            guard (error as? GitFailure)?.exitCode != nil else {
                throw PullHandoffError(stash: .conflicted(commit: stored), detail: pushFailure)
            }
            try await putBack(stored, after: pushFailure, pushFailed: true, statusBefore: before, git: freshBudget())
            throw PullHandoffError(stash: nil, detail: pushFailure)
        }
        let stash: String?
        do {
            stash = try await stashEntries(freshBudget()).first(where: { $0.subject.hasSuffix(": \(tag)") })?.commit
        } catch {
            throw PullHandoffError(stash: nil, detail: """
                Your uncommitted changes may be in the stash entry named \(tag), but the stash list could not be read. \
                Find that entry with `git stash list --format='%H %gs'` and apply it by commit ID before pulling.
                \(describe(error))
                """)
        }
        var pullFailure: String?
        do {
            _ = try await git(pull)
        } catch let change as IneligibleCheckout {
            guard let stash else { return false }
            throw PullHandoffError(stash: .unapplied(commit: stash), detail: change.detail)
        } catch {
            pullFailure = describe(error)
        }
        if let stash { try await putBack(stash, after: pullFailure, git: freshBudget()) }
        if let pullFailure { throw PullHandoffError(stash: nil, detail: pullFailure) }
        return true
    }

    /// Reapplies the entry and drops it, or hands off the entry with `failure`
    /// and whatever kept it from being restored.
    private static func putBack(
        _ stash: String, after failure: String?, pushFailed: Bool = false, statusBefore: String? = nil, git: GitCommand
    ) async throws {
        do {
            if let failure, try await hasPendingOperation(git) {
                throw PullHandoffError(stash: .unapplied(commit: stash), detail: failure)
            }
            try await apply(stash, git: git)
        } catch let handoff as PullHandoffError {
            throw handoff
        } catch {
            let change = error as? IneligibleCheckout
            let detail = [failure, change?.detail ?? describe(error)].compactMap { $0 }.joined(separator: "\n")
            let partial = (error as? GitFailure)?.mayHaveAppliedStash == true
            let saved: Handoff.Stash = partial ? .conflicted(commit: stash) : .unapplied(commit: stash)
            throw PullHandoffError(stash: saved, detail: detail)
        }
        if pushFailed {
            // A reset that failed midway leaves the old index in place. When
            // it already matches the stash, apply succeeds without restoring
            // the files that reset had reverted, so check before dropping.
            // A staged deletion that reset undid comes back as an untracked
            // file, which the diff cannot see but the status can.
            let unrestored = try? await git(["diff", "--name-only", "--ignore-submodules", stash])
            let after = try? await git(["status", "--porcelain"])
            guard let expected = statusBefore, unrestored == "", after == expected else {
                let known = Set((statusBefore ?? "").split(separator: "\n"))
                let changed = (after ?? "").split(separator: "\n").filter { !known.contains($0) }.joined(separator: "\n")
                let detail = [failure, "The working tree does not match the stash entry, or could not be checked against it.",
                              unrestored?.trimmingCharacters(in: .newlines), changed]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
                throw PullHandoffError(stash: .conflicted(commit: stash), detail: detail)
            }
        }
        try? await drop(stash, git: git)
    }

    /// Keeps staged changes staged when the stashed index still applies.
    /// `--index` refuses before touching the tree when it does not, so an
    /// unchanged status after that failure means a plain apply is safe.
    /// Nested linked worktrees keep the status from ever being empty.
    private static func apply(_ stash: String, git: GitCommand) async throws {
        let before = try? await git(["status", "--porcelain"])
        do {
            _ = try await git(["stash", "apply", "--index", stash])
        } catch {
            // No fallback after a timeout, a blocked preflight or a lock
            // error. Plain apply is only for an incompatible staged index.
            // CLIRunner forces LC_ALL=C for Git diagnostics.
            guard let failure = error as? GitFailure, failure.mayHaveAppliedStash, failure.exitCode != nil,
                  failure.output.contains("Try without --index"), !failure.output.contains("index.lock"),
                  let before, (try? await git(["status", "--porcelain"])) == before else { throw error }
            _ = try await git(["stash", "apply", stash])
        }
    }

    private static func drop(_ stash: String, git: GitCommand) async throws {
        // Other sessions may push entries meanwhile; resolve the index last.
        guard let index = try await stashEntries(git).firstIndex(where: { $0.commit == stash }) else { return }
        let output = try await git(["stash", "drop", "stash@{\(index)}"])
        // An entry pushed or dropped in between shifts the index. Put back
        // an entry that was not ours rather than lose it.
        if let dropped = output.split(whereSeparator: { "() \n".contains($0) }).last(where: GitWorktreeStats.isObjectID)
            .map(String.init), dropped != stash {
            // A stash commit's subject is its entry's message.
            let subject = (try? await git(["show", "-s", "--format=%s", dropped]))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let message = subject.flatMap { $0.isEmpty ? nil : $0 } ?? "Restored by Graftty Auto-Track"
            _ = try await git(["stash", "store", "-m", message, dropped])
        }
    }

    private static func stashEntries(_ git: GitCommand) async throws -> [(commit: String, subject: String)] {
        try await git(["stash", "list", "--format=%H %gs"]).split(separator: "\n").map { line in
            let parts = line.split(separator: " ", maxSplits: 1)
            return (String(parts[0]), parts.count > 1 ? String(parts[1]) : "")
        }
    }

    static func describe(_ error: Error) -> String {
        if let failure = error as? GitFailure, !failure.output.isEmpty { return failure.output }
        // The executor's command and launch message can include argv.
        if let error = error as? CLIError {
            switch error {
            case .notFound: return "Git was not found."
            case .launchFailed: return "Git could not start."
            case .timedOut(_, let seconds): return "Git timed out after \(seconds) seconds."
            case .nonZeroExit(_, let code, let stderr): return "Git exited with status \(code). \(stderr)"
            }
        }
        return String(describing: error)
    }
}
