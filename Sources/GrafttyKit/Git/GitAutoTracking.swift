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
/// locating and restoring a main checkout's stashed changes get fresh budgets.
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
    /// False means the checkout was ineligible and no mutation was attempted.
    public typealias Perform = @MainActor (Operation) async throws -> Bool

    /// @spec GIT-6.10
    /// A main-checkout pull that left work unfinished: where the user's
    /// stashed changes stand, if any, and Git's error for whoever resolves it.
    /// A merge into a linked worktree hands off the same way, with its kind.
    public struct PullHandoff: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case pull
            /// The merge stopped on a conflict and was aborted.
            case mergeConflict
            /// The merge completed, but the branch differs from the default
            /// branch in these files although none of its own commits
            /// changed them.
            case mergeDrift(files: [String])
        }

        public enum Stash: Equatable, Sendable {
            /// The pull stopped mid-merge before the changes were reapplied.
            case unapplied(commit: String)
            /// Reapplying failed, possibly after restoring part of the changes;
            /// the entry is kept.
            case conflicted(commit: String)
        }

        public let path: String
        public let branch: String
        public let stash: Stash?
        public let detail: String
        public let kind: Kind

        public init(path: String, branch: String, stash: Stash?, detail: String, kind: Kind = .pull) {
            self.path = path
            self.branch = branch
            self.stash = stash
            self.detail = detail
            self.kind = kind
        }

        public var stashCommit: String? {
            switch stash {
            case .unapplied(let commit), .conflicted(let commit): commit
            case nil: nil
            }
        }
    }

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

    /// Sends the handoff to the agent of the worktree it concerns and flags
    /// that worktree in the sidebar. The inbox row waits for an agent; the notice
    /// reaches the user regardless.
    public nonisolated static func deliver(
        _ handoff: PullHandoff,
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
    /// Flags the handoff's worktree in the sidebar so the user sees it even
    /// when no agent is running there to receive it.
    public nonisolated static func raiseNotice(for handoff: PullHandoff, in repos: inout [RepoEntry], at now: Date) {
        guard let indices = handoffIndices(handoff, in: repos) else { return }
        let text = switch handoff.kind {
        case .pull: handoff.stash == nil ? "Auto-track pull failed" : "Auto-track pull stashed changes"
        case .mergeConflict: "Auto-track merge stopped on a conflict"
        case .mergeDrift(let files):
            "Auto-track merge: \(files.count) \(files.count == 1 ? "file differs" : "files differ") from \(handoff.branch)"
        }
        repos[indices.repo].worktrees[indices.worktree].setAttention(Attention(text: text, timestamp: now), pane: nil)
    }

    /// A pull concerns the main checkout; a merge, the linked worktree it ran in.
    nonisolated static func handoffIndices(_ handoff: PullHandoff, in repos: [RepoEntry]) -> (repo: Int, worktree: Int)? {
        for (repoIndex, repo) in repos.enumerated() where handoff.kind != .pull || repo.path == handoff.path {
            if let index = repo.worktrees.firstIndex(where: { $0.path == handoff.path }) { return (repoIndex, index) }
        }
        return nil
    }

    public func reset(worktreePath: String) {
        attempted.removeValue(forKey: worktreePath)
    }

    public func refresh(
        repoPath: String,
        getRepo: @escaping @MainActor () -> RepoEntry?,
        recordAttempt: @escaping @MainActor (String, Target) -> Void = { _, _ in },
        onAttempt: @escaping @MainActor (String) -> Void,
        onHandoff: @escaping @MainActor (PullHandoff) -> Void = { _ in }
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
        onHandoff: @MainActor (PullHandoff) -> Void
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
            let pulled = await attempt(.pull(path: home.path, branch: snapshot.branch), worktree: home,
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
            _ = await attempt(.merge(path: worktree.path, branch: snapshot.branch), worktree: worktree,
                              snapshot: snapshot, commit: commit, recordAttempt: recordAttempt, onAttempt: onAttempt,
                              onHandoff: onHandoff)
        }
    }

    private func isEnabled(_ worktree: WorktreeEntry, repo: RepoEntry) -> Bool {
        worktree.autoTrackEnabled && Self.menuTitle(worktree: worktree, repo: repo) != nil
    }

    private func isMergeCandidate(_ worktree: WorktreeEntry, repo: RepoEntry) -> Bool {
        worktree.path != repo.path && !worktree.branch.isEmpty && isEnabled(worktree, repo: repo)
    }

    private func attempt(
        _ operation: Operation,
        worktree: WorktreeEntry,
        snapshot: Snapshot,
        commit: String,
        recordAttempt: @MainActor (String, Target) -> Void,
        onAttempt: @MainActor (String) -> Void,
        onHandoff: @MainActor (PullHandoff) -> Void
    ) async -> Bool {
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
            NSLog("[Graftty] auto-tracking stopped for %@: %@", worktree.path, String(describing: error))
            switch operation {
            case .pull(let path, let branch):
                let unfinished = error as? PullHandoffError
                onHandoff(PullHandoff(path: path, branch: branch, stash: unfinished?.stash,
                                      detail: unfinished?.detail ?? Self.describe(error)))
            case .merge(let path, let branch):
                if let stopped = error as? MergeHandoffError {
                    onHandoff(PullHandoff(path: path, branch: branch, stash: nil, detail: stopped.detail, kind: stopped.kind))
                }
            }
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
        let stash: PullHandoff.Stash?
        let detail: String
    }

    /// Thrown by a merge that stopped on a conflict, or that completed but
    /// left the branch differing from the default branch in files it never
    /// changed. Either way someone has to look before the branch is pushed.
    struct MergeHandoffError: Error {
        let kind: PullHandoff.Kind
        let detail: String
    }

    /// A failed Git command with everything it printed. Merges and stash
    /// applies report their conflicts on stdout, not stderr.
    struct GitFailure: Error {
        let output: String
    }

    /// One Git command in the main checkout, bounded by a shared budget.
    typealias GitCommand = (_ args: [String]) async throws -> String

    @discardableResult
    static func perform(
        _ operation: Operation,
        using executor: CLIExecutor?,
        stashTag: String = "graftty-auto-track-\(UUID().uuidString)",
        timeout: Duration = .seconds(20)
    ) async throws -> Bool {
        func budgeted(at path: String) -> GitCommand {
            let deadline = GitCommandDeadline(timeout: timeout)
            return { args in
                let out = try await GitRunner.captureAll(args: args, at: path, timeout: deadline.remaining(),
                                                         allowSSH: args.first == "pull", using: executor)
                guard out.exitCode == 0 else {
                    throw GitFailure(output: [out.stderr, out.stdout]
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: "\n"))
                }
                return out.stdout
            }
        }
        switch operation {
        case .pull(let path, let branch):
            let git = budgeted(at: path)
            // Never pull a feature branch in the main checkout.
            guard !branch.isEmpty, branch.utf8.first != 0x2D, try await git(["branch", "--show-current"])
                .trimmingCharacters(in: .whitespacesAndNewlines) == branch else { return false }
            // Stashing would discard a merge, cherry-pick, or revert that is
            // waiting to be committed.
            for head in ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD"] {
                if (try? await git(["rev-parse", "-q", "--verify", head])) != nil { return false }
            }
            try await pullPreservingChanges(branch: branch, tag: stashTag, git: git, restoring: { budgeted(at: path) })
        case .merge(let path, let branch):
            let git = budgeted(at: path)
            // Never merge into a detached HEAD or the default branch after a
            // checkout raced the monitor.
            let current = try await git(["branch", "--show-current"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !current.isEmpty, current != branch else { return false }
            try await mergeWithoutResolving(branch: branch, git: git, restoring: { budgeted(at: path) })
        }
        return true
    }

    /// @spec GIT-6.15, GIT-6.16
    /// Merges the default branch, but never decides a conflict: a stopped
    /// merge is aborted and handed off. A completed merge is checked for
    /// files the branch differs in without having changed them, the trace
    /// an earlier merge leaves when it kept the branch's old side; pushed,
    /// the branch would revert that work on the default branch.
    private static func mergeWithoutResolving(
        branch: String,
        git: GitCommand,
        restoring: () -> GitCommand
    ) async throws {
        let ref = "refs/heads/\(branch)"
        do {
            _ = try await git(["merge", "--no-edit", "--", ref])
        } catch {
            let restore = restoring()
            // A refused merge changed nothing; only a stopped one needs undoing.
            guard (try? await restore(["rev-parse", "-q", "--verify", "MERGE_HEAD"])) != nil else { throw error }
            var detail = describe(error)
            do {
                _ = try await restore(["merge", "--abort"])
            } catch {
                detail = "Graftty could not abort the merge, so it is still in progress.\n\(describe(error))\n\(detail)"
            }
            throw MergeHandoffError(kind: .mergeConflict, detail: detail)
        }
        let check = restoring()
        func paths(_ args: [String]) async throws -> [String] {
            try await check(args).split(separator: "\n").map(String.init)
        }
        let differing = try await paths(["diff", "--name-only", "--no-renames", ref, "HEAD", "--"])
        guard !differing.isEmpty else { return }
        let own = Set(try await paths(["log", "--no-merges", "--no-renames", "--format=", "--name-only", "\(ref)..HEAD", "--"]))
        let untouched = differing.filter { !own.contains($0) }
        guard !untouched.isEmpty else { return }
        let shown = untouched.prefix(50).joined(separator: "\n")
        let more = untouched.count > 50 ? "\n…and \(untouched.count - 50) more" : ""
        throw MergeHandoffError(kind: .mergeDrift(files: untouched), detail: shown + more)
    }

    /// Sets uncommitted and untracked work aside so Git cannot refuse the
    /// pull, then puts it back. The stash stack is shared by every worktree,
    /// so the entry is found by its unique message and handled by commit ID.
    /// Locating and restoring the entry each get a fresh budget, so a slow
    /// stash or pull cannot leave the changes stranded in it.
    private static func pullPreservingChanges(
        branch: String,
        tag: String,
        git: GitCommand,
        restoring: () -> GitCommand
    ) async throws {
        do {
            _ = try await git(["stash", "push", "--include-untracked", "-m", tag])
        } catch {
            // Git stores the entry before resetting and cleaning the tree, so
            // a push that fails or times out late may hold some changes only
            // in the stash.
            let stored = try? await stashEntries(restoring()).first(where: { $0.subject.hasSuffix(": \(tag)") })?.commit
            throw PullHandoffError(stash: stored.map { .conflicted(commit: $0) }, detail: describe(error))
        }
        let stash: String?
        do {
            stash = try await stashEntries(restoring()).first(where: { $0.subject.hasSuffix(": \(tag)") })?.commit
        } catch {
            throw PullHandoffError(stash: nil, detail: """
                Your uncommitted changes may be in the stash entry named \(tag), but the stash list could not be read. \
                Find that entry with `git stash list --format='%H %gs'` and apply it by commit ID before pulling.
                \(describe(error))
                """)
        }
        do {
            // An explicit merge keeps unpushed main-checkout commits from
            // stopping the pull when no pull.rebase preference is set.
            _ = try await git(["pull", "--no-edit", "--no-rebase", "--", "origin", "refs/heads/\(branch)"])
        } catch {
            let restore = restoring()
            // A conflicted merge needs resolving before the changes return.
            let merging = (try? await restore(["rev-parse", "-q", "--verify", "MERGE_HEAD"])) != nil
            let remaining = merging ? stash.map { .unapplied(commit: $0) } : await reapply(stash, git: restore)
            throw PullHandoffError(stash: remaining, detail: describe(error))
        }
        guard let stash else { return }
        let restore = restoring()
        do {
            try await apply(stash, git: restore)
        } catch {
            throw PullHandoffError(stash: .conflicted(commit: stash), detail: describe(error))
        }
        try? await drop(stash, git: restore)
    }

    /// Returns the stash still holding changes, or nil once restored.
    private static func reapply(_ stash: String?, git: GitCommand) async -> PullHandoff.Stash? {
        guard let stash else { return nil }
        do {
            try await apply(stash, git: git)
        } catch {
            return .conflicted(commit: stash)
        }
        try? await drop(stash, git: git)
        return nil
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
            guard let before, (try? await git(["status", "--porcelain"])) == before else { throw error }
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
        if case .nonZeroExit(_, _, let stderr) = error as? CLIError {
            let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return String(describing: error)
    }
}
