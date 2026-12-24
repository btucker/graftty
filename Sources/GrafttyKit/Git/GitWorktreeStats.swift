import Foundation

/// The set of refs a worktree's divergence is measured against.
/// Always at least `defaultRef`; also includes `branchRef` when the
/// worktree's own branch has an `origin/<branch>` tracking ref.
public struct UpstreamRefs: Equatable, Sendable {
    public let defaultRef: String
    public let branchRef: String?

    public init(defaultRef: String, branchRef: String? = nil) {
        self.defaultRef = defaultRef
        self.branchRef = branchRef
    }

    /// Every ref to include on the reachable side of `rev-list`.
    public var all: [String] {
        branchRef.map { [defaultRef, $0] } ?? [defaultRef]
    }

    /// Sidebar tooltip label: either the single ref or both joined with `" + "`.
    public var displayLabel: String {
        branchRef.map { "\(defaultRef) + \($0)" } ?? defaultRef
    }
}

/// Ephemeral per-worktree divergence information. Not persisted — lives
/// in `WorktreeStatsStore` for the session only.
public struct WorktreeStats: Equatable, Sendable {
    public let ahead: Int
    public let behind: Int
    public let insertions: Int
    public let deletions: Int
    /// True when the worktree has modified, staged, deleted, or untracked
    /// files. Surfaced inline as a `+` suffix on the ahead count so the
    /// user can distinguish "clean branch, 2 commits ahead" from
    /// "2 commits ahead plus work in progress" at a glance.
    public let hasUncommittedChanges: Bool
    /// Uncommitted diff against HEAD, populated when `hasUncommittedChanges` is true.
    public let uncommittedInsertions: Int
    public let uncommittedDeletions: Int
    /// Full branch diff against `defaultRef`, surviving pushes to `branchRef`.
    public let branchInsertions: Int?
    public let branchDeletions: Int?
    /// The upstream refs these counts were measured against. Nil only
    /// for test fixtures that pre-build stats without going through
    /// compute; production always populates it.
    public let upstreamRefs: UpstreamRefs?
    /// @spec DIVERGE-3.7
    /// While MERGE_HEAD exists in a worktree's own Git directory, including a linked worktree's, the application shall report an unfinished merge, ignore the file for one minute after HEAD moves to the commit that completes the merge, spawn Git for this only within a minute of HEAD moving, and carry it to paired clients.
    public let mergeInProgress: Bool

    public init(
        ahead: Int,
        behind: Int,
        insertions: Int,
        deletions: Int,
        hasUncommittedChanges: Bool = false,
        uncommittedInsertions: Int = 0,
        uncommittedDeletions: Int = 0,
        branchInsertions: Int? = nil,
        branchDeletions: Int? = nil,
        upstreamRefs: UpstreamRefs? = nil,
        mergeInProgress: Bool = false
    ) {
        self.ahead = ahead
        self.behind = behind
        self.insertions = insertions
        self.deletions = deletions
        self.hasUncommittedChanges = hasUncommittedChanges
        self.uncommittedInsertions = uncommittedInsertions
        self.uncommittedDeletions = uncommittedDeletions
        self.branchInsertions = branchInsertions
        self.branchDeletions = branchDeletions
        self.upstreamRefs = upstreamRefs
        self.mergeInProgress = mergeInProgress
    }

    public var isEmpty: Bool {
        ahead == 0 && behind == 0 && insertions == 0 && deletions == 0 && !hasUncommittedChanges && !mergeInProgress
    }
}

/// Stores only the commit-derived part of the last comparison for each worktree.
/// NSCache serializes access by concurrent polls and releases entries under pressure.
final class GitCommitStatsCache: @unchecked Sendable {
    struct Comparison: Equatable, Sendable {
        let head: String
        let refs: UpstreamRefs
    }

    struct Counts: Sendable {
        let ahead: Int
        let behind: Int
        let diff: (insertions: Int, deletions: Int)
        let branchDiff: (insertions: Int, deletions: Int)?
    }
    final class Entry {
        let created: ContinuousClock.Instant
        let comparison: Comparison
        let counts: Counts
        init(created: ContinuousClock.Instant, comparison: Comparison, counts: Counts) {
            self.created = created
            self.comparison = comparison
            self.counts = counts
        }
    }
    private let entries = NSCache<NSString, Entry>()
    private let maxAge: Duration
    private let monotonicNow: @Sendable () -> ContinuousClock.Instant

    init(
        maxAge: Duration = .seconds(600),
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.maxAge = maxAge
        self.monotonicNow = monotonicNow
        entries.countLimit = 256
    }

    func counts(at path: String, for comparison: Comparison) -> Counts? {
        // Local diff attributes and replacement refs can change independently of
        // the compared tips. Periodically revalidate those exceptional inputs.
        guard let entry = entries.object(forKey: path as NSString), entry.comparison == comparison,
              entry.created.duration(to: monotonicNow()) < maxAge else { return nil }
        return entry.counts
    }

    func store(_ counts: Counts, at path: String, for comparison: Comparison) {
        entries.setObject(Entry(created: monotonicNow(), comparison: comparison, counts: counts), forKey: path as NSString)
    }

    func remove(at path: String) {
        entries.removeObject(forKey: path as NSString)
    }
}

/// One repository's immutable ref snapshot, shared by worktrees refreshing together.
actor GitStatsRefBatch {
    struct SharedRefSource: Sendable {
        let freshSnapshot: @MainActor @Sendable (_ repoPath: String) -> RemoteBranchSnapshot?
        let scanAndPublish: @Sendable (_ repoPath: String, _ timeout: Duration) async throws -> RemoteBranchSnapshot
    }

    struct Snapshot: Sendable {
        let isShallow: Bool
        let tips: [String: String]
        let remoteSnapshot: RemoteBranchSnapshot?

        init(isShallow: Bool, tips: [String: String], remoteSnapshot: RemoteBranchSnapshot? = nil) {
            self.isShallow = isShallow
            self.tips = tips
            self.remoteSnapshot = remoteSnapshot
        }

        var isEmpty: Bool {
            if let remoteSnapshot {
                return remoteSnapshot.localTips.isEmpty && remoteSnapshot.remoteTips.isEmpty
            }
            return tips.isEmpty
        }

        func tip(for fullRef: String) -> String? {
            if let remoteSnapshot {
                if fullRef.hasPrefix("refs/remotes/origin/") {
                    let name = String(fullRef.dropFirst("refs/remotes/origin/".count))
                    return remoteSnapshot.remoteTips[name]
                }
                if fullRef.hasPrefix("refs/heads/") {
                    let name = String(fullRef.dropFirst("refs/heads/".count))
                    return remoteSnapshot.localTips[name]
                }
                return nil
            }
            return tips[fullRef]
        }
    }

    private enum Query: Hashable {
        case pair(String, String?)
        case branches(defaultName: String)
        case shared
    }

    nonisolated let created: ContinuousClock.Instant
    private let deadline: GitCommandDeadline
    private let branches: Set<String>
    private let sharedRefSource: SharedRefSource?
    private var reads: [Query: Task<Snapshot, Error>] = [:]

    init(
        branches: Set<String>,
        timeout: Duration = WorktreeStatsStore.localCommandTimeout(),
        created: ContinuousClock.Instant = .now,
        sharedRefSource: SharedRefSource? = nil
    ) {
        self.branches = branches.filter { !$0.isEmpty && $0.utf8.allSatisfy { $0 < 128 } }
        self.created = created
        self.sharedRefSource = sharedRefSource
        deadline = GitCommandDeadline(timeout: timeout)
    }

    func snapshot(at repo: String, defaultName: String, defaultRef: String, branch: String, branchRef: String?,
                  using executor: CLIExecutor?) async throws -> Snapshot {
        // Git compares ref names byte-for-byte. Swift dictionary keys and
        // Git's macOS pattern arguments can normalize Unicode spellings.
        if !defaultName.utf8.allSatisfy({ $0 < 128 }) || !branch.utf8.allSatisfy({ $0 < 128 }) {
            return try await read(.pair(defaultRef, branchRef), at: repo, using: executor)
        }
        // When wired to RemoteBranchStore, check its fresh snapshot directly
        // on every call so we never pin an aging snapshot for a second 15s
        // window inside `reads[.shared]`. Only a cache miss runs `scanAndPublish`
        // (coalesced across concurrent worktrees via `reads[.shared]`).
        var value: Snapshot
        let query: Query
        if let sharedRefSource {
            query = .shared
            if let existing = await sharedRefSource.freshSnapshot(repo),
               !(existing.localTips.isEmpty && existing.remoteTips.isEmpty) {
                let isShallow = try await resolveIsShallow(at: repo) { args in
                    try await GitRunner.run(args: args, at: repo, timeout: try self.deadline.remaining(), using: executor)
                }
                return Snapshot(isShallow: isShallow, tips: [:], remoteSnapshot: existing)
            }
            value = try await snapshot(for: .shared, at: repo, using: executor)
        } else {
            // One active branch needs just one probe on a cold cache.
            query = branches.count > 1 && branches.contains(branch)
                ? .branches(defaultName: defaultName) : .pair(defaultRef, branchRef)
            value = try await snapshot(for: query, at: repo, using: executor)
        }
        if (query == .branches(defaultName: defaultName) || query == .shared), value.isEmpty {
            // CLIRunner returns an empty string for invalid UTF-8. A nested
            // ref under a requested prefix can have a non-UTF-8 name.
            value = try await snapshot(for: .pair(defaultRef, branchRef), at: repo, using: executor)
        }
        // Re-stat `<commonDir>/shallow` (~2us, zero subprocesses) so shallow
        // <-> unshallow transitions take effect immediately even while this
        // 15-second ref batch is reused across worktrees.
        if let freshShallow = OriginMetadataInspector.isShallowRepository(repoPath: repo),
           freshShallow != value.isShallow {
            return Snapshot(isShallow: freshShallow, tips: value.tips, remoteSnapshot: value.remoteSnapshot)
        }
        return value
    }

    private func snapshot(for query: Query, at repo: String, using executor: CLIExecutor?) async throws -> Snapshot {
        if let read = reads[query] { return try await read.value }
        let task = Task { try await read(query, at: repo, using: executor) }
        reads[query] = task
        do {
            return try await task.value
        } catch {
            reads.removeValue(forKey: query)
            throw error
        }
    }

    private func resolveIsShallow(at repo: String, git: ([String]) async throws -> String) async throws -> Bool {
        if let shallow = OriginMetadataInspector.isShallowRepository(repoPath: repo) {
            return shallow
        }
        let output = try await git(["rev-parse", "--is-shallow-repository"])
        return output.trimmingCharacters(in: .whitespacesAndNewlines) != "false"
    }

    private func read(_ query: Query, at repo: String, using executor: CLIExecutor?) async throws -> Snapshot {
        func git(_ args: [String]) async throws -> String {
            try await GitRunner.run(args: args, at: repo, timeout: try deadline.remaining(), using: executor)
        }
        switch query {
        case let .pair(base, pushed):
            let refs = [base] + (pushed.map { [$0] } ?? [])
            let output = try await git(["rev-parse", "--is-shallow-repository", "--revs-only", "--end-of-options"] + refs)
            let lines = output.split(whereSeparator: \.isNewline)
            return Snapshot(isShallow: lines.first != "false",
                            tips: Dictionary(uniqueKeysWithValues: zip(refs, lines.dropFirst().map(String.init))))
        case let .branches(name):
            let isShallow = try await resolveIsShallow(at: repo, git: git)
            let remoteRefs = branches.union([name]).sorted().map { "refs/remotes/origin/\($0)" }
            let output = try await git(["for-each-ref", "--format=%(refname)%09%(objectname)", "refs/heads/\(name)"] + remoteRefs)
            var tips = [String: String]()
            for line in output.split(separator: "\n") {
                let fields = line.split(separator: "\t", maxSplits: 1)
                if fields.count == 2, fields[0].utf8.allSatisfy({ $0 < 128 }) {
                    tips[String(fields[0])] = String(fields[1])
                }
            }
            return Snapshot(isShallow: isShallow, tips: tips)
        case .shared:
            guard let sharedRefSource else {
                return Snapshot(isShallow: false, tips: [:])
            }
            let isShallow = try await resolveIsShallow(at: repo, git: git)
            if let existing = await sharedRefSource.freshSnapshot(repo) {
                return Snapshot(isShallow: isShallow, tips: [:], remoteSnapshot: existing)
            }
            let scanned = try await sharedRefSource.scanAndPublish(repo, try deadline.remaining())
            return Snapshot(isShallow: isShallow, tips: [:], remoteSnapshot: scanned)
        }
    }
}

public enum GitWorktreeStats {

    /// Picks the upstream refs a worktree's divergence is measured
    /// against: always `origin/<defaultBranch>`, plus `origin/<branch>`
    /// when that tracking ref exists. The union semantics then surface
    /// both PR merges on the default branch and collaborator pushes to
    /// the worktree's own branch as ↓N. See `DIVERGE-3.0`.
    public static func resolveUpstreamRefs(
        worktreePath: String,
        branch: String,
        defaultBranch: String,
        timeout: Duration? = nil
    ) async -> UpstreamRefs {
        let deadline = timeout.map(GitCommandDeadline.init(timeout:))
        return await resolveUpstreamRefs(
            worktreePath: worktreePath,
            branch: branch,
            defaultBranch: defaultBranch,
            deadline: deadline
        )
    }

    static func resolveUpstreamRefs(
        worktreePath: String,
        branch: String,
        defaultBranch: String,
        deadline: GitCommandDeadline?,
        using executor: CLIExecutor? = nil,
        includeDefaultBranchRemote: Bool = false
    ) async -> UpstreamRefs {
        let defaultRef = "origin/\(defaultBranch)"
        let fallback = UpstreamRefs(defaultRef: defaultRef)
        guard !branch.isEmpty, branch != defaultBranch || includeDefaultBranchRemote else { return fallback }
        let branchCandidate = "origin/\(branch)"
        let commandTimeout: Duration?
        do {
            commandTimeout = try deadline?.remaining()
        } catch {
            return fallback
        }
        guard let captured = try? await GitRunner.capture(
            args: ["show-ref", "--verify", "--quiet", "refs/remotes/\(branchCandidate)"],
            at: worktreePath,
            timeout: commandTimeout,
            using: executor
        ), captured.exitCode == 0 else {
            return fallback
        }
        return UpstreamRefs(defaultRef: defaultRef, branchRef: branchCandidate)
    }

    /// Parse `git rev-list --count …` output — a single non-negative
    /// integer on its own line. Returns nil on non-numeric input.
    public static func parseSingleCount(_ output: String) -> Int? {
        Int(output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Parse `git rev-list --left-right --count A...B` output: the count
    /// of commits only in `A`, a tab, and the count only in `B`. Returns
    /// nil unless both are present and numeric.
    public static func parseLeftRightCount(_ output: String) -> (left: Int, right: Int)? {
        let fields = output.split(whereSeparator: \.isWhitespace)
        guard fields.count == 2, let left = Int(fields[0]), let right = Int(fields[1]) else {
            return nil
        }
        return (left, right)
    }

    /// Parse output of `git diff --shortstat`. Empty output means no diff —
    /// return (0, 0) rather than failing, since "no changes" is a valid answer.
    public static func parseShortStat(_ output: String) -> (insertions: Int, deletions: Int) {
        var insertions = 0
        var deletions = 0
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (0, 0) }
        for part in trimmed.split(separator: Character(",")) {
            let token = part.trimmingCharacters(in: .whitespaces)
            if token.contains("insertion"), let n = leadingInt(token) {
                insertions = n
            } else if token.contains("deletion"), let n = leadingInt(token) {
                deletions = n
            }
        }
        return (insertions: insertions, deletions: deletions)
    }

    static func isObjectID<S: StringProtocol>(_ id: S) -> Bool {
        (id.utf8.count == 40 || id.utf8.count == 64) && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func leadingInt(_ s: String) -> Int? {
        var digits = ""
        for ch in s {
            if ch.isWholeNumber { digits.append(ch) } else if !digits.isEmpty { break }
        }
        return Int(digits)
    }

    /// Computes divergence stats for a worktree vs. the union of its upstream refs.
    ///
    /// Semantics:
    /// - `behind` = commits reachable from any upstream ref but not
    ///   HEAD. `git rev-list` natively dedupes so overlap (e.g. a push
    ///   to `origin/<branch>` that was already rebased onto `origin/<default>`)
    ///   is counted once.
    /// - `ahead` = commits reachable from HEAD but not from any
    ///   upstream ref — the user's truly unpushed local work.
    /// - Lines and dirty-flag semantics unchanged; the `git diff` uses
    ///   the worktree's own branch upstream when present (so the
    ///   tooltip describes "your work on this branch"), falling back
    ///   to the default ref.
    public static func compute(
        worktreePath: String,
        upstreamRefs: UpstreamRefs,
        timeout: Duration? = nil
    ) async throws -> WorktreeStats {
        let deadline = timeout.map(GitCommandDeadline.init(timeout:))
        return try await compute(
            worktreePath: worktreePath,
            upstreamRefs: upstreamRefs,
            deadline: deadline
        )
    }

    static func compute(
        worktreePath: String,
        upstreamRefs: UpstreamRefs,
        deadline: GitCommandDeadline?,
        using executor: CLIExecutor? = nil,
        resolvedRefs: UpstreamRefs? = nil,
        cache: GitCommitStatsCache? = nil
    ) async throws -> WorktreeStats {
        func git(_ args: [String]) async throws -> String {
            do {
                return try await GitRunner.run(
                    args: args,
                    at: worktreePath,
                    timeout: try deadline?.remaining(),
                    using: executor
                )
            } catch let err as CLIError {
                throw GitWorktreeStatsError.gitFailed(err)
            }
        }

        func shortStat(_ revision: String) async throws -> String {
            // Unlike status, diff HEAD can refresh the index even with
            // --no-optional-locks. Tree-to-tree comparisons never need it.
            let options = revision == "HEAD" ? ["-c", "diff.autoRefreshIndex=false"] : []
            return try await git(options + ["diff", "--shortstat", "--no-ext-diff", "--no-textconv", revision, "--"])
        }

        func committed(head: String, refs: UpstreamRefs) async throws -> GitCommitStatsCache.Counts {
            let ahead: Int
            let behind: Int
            if refs.branchRef == nil {
                // One ref: the symmetric difference splits into exactly the two
                // one-sided counts, so a single child answers both.
                let output = try await git(
                    ["rev-list", "--left-right", "--count", "\(head)...\(refs.defaultRef)"]
                )
                guard let counts = parseLeftRightCount(output) else {
                    throw GitWorktreeStatsError.unparseableRevList(output)
                }
                (ahead, behind) = (counts.left, counts.right)
            } else {
                let allRefs = refs.all
                let behindOutput = try await git(["rev-list", "--count"] + allRefs + ["^\(head)"])
                guard let behindCount = parseSingleCount(behindOutput) else {
                    throw GitWorktreeStatsError.unparseableRevList(behindOutput)
                }
                let aheadOutput = try await git(["rev-list", "--count", head] + allRefs.map { "^\($0)" })
                guard let aheadCount = parseSingleCount(aheadOutput) else {
                    throw GitWorktreeStatsError.unparseableRevList(aheadOutput)
                }
                (ahead, behind) = (aheadCount, behindCount)
            }

            // Lines: use the worktree's own branch upstream when present,
            // else the default. `branch...HEAD` (three-dot) counts work from
            // the merge-base forward — i.e. "your commits on this branch".
            let diffBase = refs.branchRef ?? refs.defaultRef
            let diff = parseShortStat(try await shortStat("\(diffBase)...\(head)"))
            let branchDiff: (insertions: Int, deletions: Int)?
            if refs.branchRef != nil {
                branchDiff = try? parseShortStat(await shortStat("\(refs.defaultRef)...\(head)"))
            } else {
                branchDiff = diff
            }
            return .init(ahead: ahead, behind: behind, diff: diff, branchDiff: branchDiff)
        }

        // A clean merge also logs its new HEAD first, but keeps MERGE_HEAD
        // through its diffstat and post-merge hook. Allow a minute for those: an
        // interrupted hook leaves the file, and Git still calls that unfinished.
        // Look again after Git: the file may be gone by then.
        func mergeInProgress() async -> Bool {
            guard hasMergeInProgress(worktreePath: worktreePath) else { return false }
            if headMovedInLastMinute(worktreePath: worktreePath),
               (try? await git(["merge-base", "--is-ancestor", "MERGE_HEAD", "HEAD"])) != nil { return false }
            return hasMergeInProgress(worktreePath: worktreePath)
        }

        // Porcelain v2 quotes filenames containing newlines. Only non-header
        // records describe changes. Skip Git's upstream graph walk: the
        // sidebar compares a different set of refs and already caches it.
        // A background index refresh can take index.lock during an auto-merge.
        let status = try await git(["-c", "core.quotePath=true", "--no-optional-locks", "status",
                                    "--porcelain=v2", "--branch", "--no-ahead-behind"])
        let lines = status.split(separator: "\n")
        let dirty = lines.contains { !$0.hasPrefix("# ") }
        let counts: GitCommitStatsCache.Counts
        if let resolvedRefs {
            let prefix = "# branch.oid "
            guard let line = lines.first(where: { $0.hasPrefix(prefix) }),
                  isObjectID(line.dropFirst(prefix.count)) else { throw GitWorktreeStatsError.unresolvedHEAD }
            let comparison = GitCommitStatsCache.Comparison(head: String(line.dropFirst(prefix.count)), refs: resolvedRefs)
            if let cached = cache?.counts(at: worktreePath, for: comparison) {
                counts = cached
            } else {
                counts = try await committed(head: comparison.head, refs: comparison.refs)
                if counts.branchDiff != nil {
                    cache?.store(counts, at: worktreePath, for: comparison)
                }
            }
        } else {
            counts = try await committed(head: "HEAD", refs: upstreamRefs)
        }

        let uncommitted: (insertions: Int, deletions: Int)
        if dirty {
            uncommitted = (try? parseShortStat(await shortStat("HEAD"))) ?? (0, 0)
        } else {
            uncommitted = (0, 0)
        }

        return WorktreeStats(
            ahead: counts.ahead,
            behind: counts.behind,
            insertions: counts.diff.insertions,
            deletions: counts.diff.deletions,
            hasUncommittedChanges: dirty,
            uncommittedInsertions: uncommitted.insertions,
            uncommittedDeletions: uncommitted.deletions,
            branchInsertions: counts.branchDiff?.insertions ?? counts.diff.insertions,
            branchDeletions: counts.branchDiff?.deletions ?? counts.diff.deletions,
            upstreamRefs: upstreamRefs,
            // Read last: Git logs a commit or abort, which triggers this
            // refresh, just before it removes MERGE_HEAD.
            mergeInProgress: await mergeInProgress()
        )
    }

    /// Looks for MERGE_HEAD (DIVERGE-3.7) in the worktree's own Git directory.
    static func hasMergeInProgress(worktreePath: String) -> Bool {
        guard let directory = GitdirResolver.resolveGitDirectory(repoPath: worktreePath) else { return false }
        return FileManager.default.fileExists(atPath: directory + "/MERGE_HEAD")
    }

    /// Reads when HEAD's log was last written. The date of HEAD's commit can be much
    /// older: Git sets it before the merge's message editor and hooks run.
    private static func headMovedInLastMinute(worktreePath: String) -> Bool {
        guard let directory = GitdirResolver.resolveGitDirectory(repoPath: worktreePath),
              let attributes = try? FileManager.default.attributesOfItem(atPath: directory + "/logs/HEAD"),
              let movedAt = attributes[.modificationDate] as? Date else { return false }
        return abs(movedAt.timeIntervalSinceNow) < 60
    }
}

public enum GitWorktreeStatsError: Swift.Error, Equatable {
    case gitFailed(CLIError)
    case unparseableRevList(String)
    case unresolvedHEAD
}
