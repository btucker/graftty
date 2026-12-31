import Foundation
import GrafttyProtocol

/// Host-specific effects behind `graftty worktree remove`.
@MainActor
public protocol CLIWorktreeRemovalPlatform: AnyObject {
    var state: AppState { get set }
    var worktreeRemovals: CLIWorktreeRemovalStore { get }
    /// Resumes a sleeping worktree's processes; false if they cannot resume.
    func wakeWorktree(_ path: String) -> Bool
    /// Removes a linked worktree from Git and the model, invoking
    /// `beforeGitRemove` immediately before Git worktree deletion (including
    /// after stopping any dev container).
    func removeWorktree(
        _ path: String,
        force: Bool,
        endProcesses: [DetachedProcess],
        beforeGitRemove: (@MainActor () async -> WorktreeRemovalError?)?
    ) async -> Result<WorktreeRemovalOutcome, WorktreeRemovalError>
    /// Cached PR/MR info for the worktree, if known.
    func prInfo(for worktreePath: String) -> PRInfo?
    /// Default branch hint for `repo` (e.g. from `RemoteBranchStore` or
    /// `repo.defaultBranchHint`), qualified via `GitOriginDefaultBranch.resolveQualifiedRef`.
    func defaultBranchHint(for repo: RepoEntry) -> String?
    /// Resolves the repository's default branch to an existing qualified Git ref
    /// for `--if-merged` ancestry checks, or `nil` when unknown.
    func defaultBranchRef(for repo: RepoEntry) async -> GitOriginDefaultBranch.QualifiedDefaultBranchRef?
}

public extension CLIWorktreeRemovalPlatform {
    func removeWorktree(_ path: String, force: Bool) async -> Result<WorktreeRemovalOutcome, WorktreeRemovalError> {
        await removeWorktree(path, force: force, endProcesses: [], beforeGitRemove: nil)
    }
    func prInfo(for worktreePath: String) -> PRInfo? { nil }
    func defaultBranchHint(for repo: RepoEntry) -> String? { repo.defaultBranchHint }
    func defaultBranchRef(for repo: RepoEntry) async -> GitOriginDefaultBranch.QualifiedDefaultBranchRef? {
        await GitOriginDefaultBranch.resolveQualifiedRef(
            repoPath: repo.path,
            defaultBranchHint: defaultBranchHint(for: repo),
            timeout: CLIWorktreeRemovalRequestHandler.gitPreflightTimeout
        )
    }
}

/// Validates `graftty worktree remove` against live host state before any
/// removal side effects, then runs the host's removal in the background.
/// Shared by the Mac app and the headless host.
@MainActor
public enum CLIWorktreeRemovalRequestHandler {
    nonisolated static let gitPreflightTimeout: Duration = .seconds(3)

    /// Returns `""` when the path does not exist (vanished worktree) or is
    /// clean, formatted porcelain-v1 short-status lines when dirty (immune to
    /// `status.branch=true` and `status.showUntrackedFiles=no`), or `nil` when
    /// the directory exists on disk and Git fails or times out (fail closed).
    public nonisolated static func defaultShortStatus(at worktreePath: String) async -> String? {
        guard FileManager.default.fileExists(atPath: worktreePath) else { return "" }
        guard let raw = await WorktreeGitStatus.capturePorcelainZ(
            at: worktreePath,
            timeout: gitPreflightTimeout
        ) else {
            return nil
        }
        return WorktreeGitStatus.formatShortStatusFromPorcelainZ(raw)
    }

    /// Returns the worktree's live `HEAD` commit SHA, or `nil` when the path
    /// is missing or Git fails/times out.
    public nonisolated static func defaultHeadSHA(at worktreePath: String) async -> String? {
        guard FileManager.default.fileExists(atPath: worktreePath) else { return nil }
        do {
            let result = try await GitRunner.captureAll(
                args: ["rev-parse", "--verify", "HEAD"],
                at: worktreePath,
                timeout: gitPreflightTimeout
            )
            guard result.exitCode == 0 else { return nil }
            let sha = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return sha.isEmpty ? nil : sha
        } catch {
            return nil
        }
    }

    public nonisolated static func defaultIsAncestor(at worktreePath: String, defaultRef: String) async -> Bool {
        guard !defaultRef.isEmpty, defaultRef.utf8.first != 0x2D,
              FileManager.default.fileExists(atPath: worktreePath) else {
            return false
        }
        do {
            let result = try await GitRunner.capture(
                args: ["merge-base", "--is-ancestor", "--", "HEAD", defaultRef],
                at: worktreePath,
                timeout: gitPreflightTimeout
            )
            return result.exitCode == 0
        } catch {
            return false
        }
    }

    /// Evaluates removal guards without waking processes or deleting files.
    /// Returns `nil` when `worktreePath` is not tracked in `state`.
    public static func preflight(
        worktreePath: String,
        force: Bool,
        pinned: Bool,
        ifMerged: Bool,
        state: AppState,
        hasPendingRemoval: Bool,
        prInfo: (String) -> PRInfo?,
        defaultBranchRef: (RepoEntry) async -> GitOriginDefaultBranch.QualifiedDefaultBranchRef?,
        shortStatus: @escaping @Sendable (String) async -> String? = { await defaultShortStatus(at: $0) },
        headSHA: @escaping @Sendable (String) async -> String? = { await defaultHeadSHA(at: $0) },
        isAncestor: @escaping @Sendable (String, String) async -> Bool = { await defaultIsAncestor(at: $0, defaultRef: $1) }
    ) async -> WorktreeRemoveDryRunResult? {
        guard let (repoIndex, worktreeIndex) = state.indices(forWorktreePath: worktreePath) else {
            return nil
        }
        let repo = state.repos[repoIndex]
        let worktree = repo.worktrees[worktreeIndex]
        let isMain = worktree.path == repo.path
        let isPinned = worktree.isPinned
        let activeAgentCount = worktree.agents.filter {
            switch $0.status {
            case .starting, .running, .waiting: true
            case .awaitingCleanup, .closing, .closed, .failed, .interrupted: false
            }
        }.count

        var blockers: [String] = []
        if isMain {
            blockers.append("cannot remove the main checkout")
        }
        if !pinned && isPinned {
            blockers.append("worktree is pinned; rerun with --pinned to authorize removal; --force does not bypass pin protection")
        }
        if worktree.state.isInFlight {
            blockers.append(WorktreeRemovalError.operationInProgressMessage)
        } else if hasPendingRemoval {
            blockers.append("worktree removal is already in progress")
        }

        async let rawStatus = shortStatus(worktreePath)
        // The main checkout's directory holds every linked worktree's.
        async let detached = isMain ? [] : WorktreeProcesses.detached(
            worktreePath: worktreePath, sessionNames: Set(worktree.paneSessions.values.map(ZmxLauncher.sessionName(for:))))

        let isMerged: Bool?
        if ifMerged {
            let mergeCheck = await evaluateMerged(
                worktreePath: worktreePath,
                repo: repo,
                prInfo: prInfo,
                defaultBranchRef: defaultBranchRef,
                headSHA: headSHA,
                isAncestor: isAncestor
            )
            isMerged = mergeCheck.isMerged
            if let blocker = mergeCheck.blocker {
                blockers.append(blocker)
            }
        } else {
            isMerged = nil
        }

        let rawStatusResult = await rawStatus
        let trimmedStatus = rawStatusResult?.trimmingCharacters(in: .newlines)
        let isDirty = trimmedStatus.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
        let statusFailed = rawStatusResult == nil
        let hasNonForceableBlocker = !blockers.isEmpty || (statusFailed && !force)
        if statusFailed && !force {
            blockers.append("could not verify working tree status")
        } else if isDirty && !force {
            blockers.append("contains modified or untracked files")
        }

        return WorktreeRemoveDryRunResult(
            worktreePath: worktreePath,
            wouldRemove: blockers.isEmpty,
            blockers: blockers,
            isDirty: isDirty,
            shortStatus: isDirty ? trimmedStatus : nil,
            isPinned: isPinned,
            isMerged: isMerged,
            activeAgentCount: activeAgentCount,
            forceAllowed: isDirty && !force && !hasNonForceableBlocker,
            detachedProcesses: await detached
        )
    }

    public static func handle(
        worktreePath: String,
        force: Bool,
        pinned: Bool,
        dryRun: Bool,
        ifMerged: Bool,
        platform: any CLIWorktreeRemovalPlatform,
        shortStatus: @escaping @Sendable (String) async -> String? = { await defaultShortStatus(at: $0) },
        headSHA: @escaping @Sendable (String) async -> String? = { await defaultHeadSHA(at: $0) },
        isAncestor: @escaping @Sendable (String, String) async -> Bool = { await defaultIsAncestor(at: $0, defaultRef: $1) }
    ) async -> ResponseMessage {
        await handle(
            worktreePath: worktreePath,
            force: force,
            pinned: pinned,
            dryRun: dryRun,
            ifMerged: ifMerged,
            state: { platform.state },
            worktreeRemovals: platform.worktreeRemovals,
            prInfo: { platform.prInfo(for: $0) },
            defaultBranchRef: { await platform.defaultBranchRef(for: $0) },
            wakeWorktree: { platform.wakeWorktree($0) },
            deleteWorktree: { path, force, beforeGitRemove in
                await platform.removeWorktree(path, force: force, endProcesses: [], beforeGitRemove: beforeGitRemove)
            },
            shortStatus: shortStatus,
            headSHA: headSHA,
            isAncestor: isAncestor
        )
    }

    public static func handle(
        worktreePath: String,
        force: Bool,
        pinned: Bool,
        dryRun: Bool,
        ifMerged: Bool,
        state: @escaping @MainActor () -> AppState,
        worktreeRemovals: CLIWorktreeRemovalStore,
        prInfo: @escaping @MainActor (String) -> PRInfo?,
        defaultBranchRef: @escaping @MainActor (RepoEntry) async -> GitOriginDefaultBranch.QualifiedDefaultBranchRef?,
        wakeWorktree: (String) -> Bool,
        deleteWorktree: @escaping @MainActor (String, Bool, (@MainActor () async -> WorktreeRemovalError?)?) async -> Result<WorktreeRemovalOutcome, WorktreeRemovalError>,
        shortStatus: @escaping @Sendable (String) async -> String? = { await defaultShortStatus(at: $0) },
        headSHA: @escaping @Sendable (String) async -> String? = { await defaultHeadSHA(at: $0) },
        isAncestor: @escaping @Sendable (String, String) async -> Bool = { await defaultIsAncestor(at: $0, defaultRef: $1) }
    ) async -> ResponseMessage {
        if dryRun {
            guard let result = await preflight(
                worktreePath: worktreePath,
                force: force,
                pinned: pinned,
                ifMerged: ifMerged,
                state: state(),
                hasPendingRemoval: worktreeRemovals.hasPendingRemoval(worktreePath: worktreePath),
                prInfo: prInfo,
                defaultBranchRef: defaultBranchRef,
                shortStatus: shortStatus,
                headSHA: headSHA,
                isAncestor: isAncestor
            ) else {
                return .error("unknown worktree")
            }
            return .worktreeRemoveDryRun(result)
        }

        if let error = validationError(worktreePath: worktreePath, pinned: pinned, state: state()) {
            return .error(error)
        }
        guard !worktreeRemovals.hasPendingRemoval(worktreePath: worktreePath) else {
            return .error("worktree removal is already in progress")
        }

        if ifMerged {
            guard let (repoIndex, _) = state().indices(forWorktreePath: worktreePath) else {
                return .error("unknown worktree")
            }
            let mergeCheck = await evaluateMerged(
                worktreePath: worktreePath,
                repo: state().repos[repoIndex],
                prInfo: prInfo,
                defaultBranchRef: defaultBranchRef,
                headSHA: headSHA,
                isAncestor: isAncestor
            )
            if let blocker = mergeCheck.blocker {
                return .error(blocker)
            }
            // Recheck admission invariants after awaiting Git so concurrent
            // removals or newly applied pins cannot slip past admission.
            if let error = validationError(worktreePath: worktreePath, pinned: pinned, state: state()) {
                return .error(error)
            }
            guard !worktreeRemovals.hasPendingRemoval(worktreePath: worktreePath) else {
                return .error("worktree removal is already in progress")
            }
        }

        return beginAuthorized(
            worktreePath: worktreePath,
            force: force,
            pinned: pinned,
            ifMerged: ifMerged,
            state: state,
            worktreeRemovals: worktreeRemovals,
            prInfo: prInfo,
            defaultBranchRef: defaultBranchRef,
            wakeWorktree: wakeWorktree,
            deleteWorktree: deleteWorktree,
            headSHA: headSHA,
            isAncestor: isAncestor
        )
    }

    public static func begin(
        worktreePath: String,
        force: Bool,
        pinned: Bool,
        state: @escaping @MainActor () -> AppState,
        worktreeRemovals: CLIWorktreeRemovalStore,
        wakeWorktree: (String) -> Bool,
        deleteWorktree: @escaping @MainActor (String, Bool) async -> Result<WorktreeRemovalOutcome, WorktreeRemovalError>
    ) -> ResponseMessage {
        if let error = validationError(worktreePath: worktreePath, pinned: pinned, state: state()) {
            return .error(error)
        }
        guard !worktreeRemovals.hasPendingRemoval(worktreePath: worktreePath) else {
            return .error("worktree removal is already in progress")
        }
        return beginAuthorized(
            worktreePath: worktreePath,
            force: force,
            pinned: pinned,
            ifMerged: false,
            state: state,
            worktreeRemovals: worktreeRemovals,
            prInfo: { _ in nil },
            defaultBranchRef: { await GitOriginDefaultBranch.resolveQualifiedRef(repoPath: $0.path, defaultBranchHint: $0.defaultBranchHint, timeout: gitPreflightTimeout) },
            wakeWorktree: wakeWorktree,
            deleteWorktree: { path, force, beforeGitRemove in
                if let rejection = await beforeGitRemove?() {
                    return .failure(rejection)
                }
                return await deleteWorktree(path, force)
            },
            headSHA: { await defaultHeadSHA(at: $0) },
            isAncestor: { await defaultIsAncestor(at: $0, defaultRef: $1) }
        )
    }

    private static func beginAuthorized(
        worktreePath: String,
        force: Bool,
        pinned: Bool,
        ifMerged: Bool,
        state: @escaping @MainActor () -> AppState,
        worktreeRemovals: CLIWorktreeRemovalStore,
        prInfo: @escaping @MainActor (String) -> PRInfo?,
        defaultBranchRef: @escaping @MainActor (RepoEntry) async -> GitOriginDefaultBranch.QualifiedDefaultBranchRef?,
        wakeWorktree: (String) -> Bool,
        deleteWorktree: @escaping @MainActor (String, Bool, (@MainActor () async -> WorktreeRemovalError?)?) async -> Result<WorktreeRemovalOutcome, WorktreeRemovalError>,
        headSHA: @escaping @Sendable (String) async -> String?,
        isAncestor: @escaping @Sendable (String, String) async -> Bool
    ) -> ResponseMessage {
        guard wakeWorktree(worktreePath) else {
            return .error("Could not resume worktree processes. Retry before interacting with this worktree.")
        }

        let status = worktreeRemovals.begin(worktreePath: worktreePath)
        Task { @MainActor in
            let revalidateGuards: @MainActor () async -> WorktreeRemovalError? = {
                if let error = validationRemovalError(worktreePath: worktreePath, pinned: pinned, state: state()) {
                    return error
                }
                if ifMerged {
                    guard let (repoIndex, _) = state().indices(forWorktreePath: worktreePath) else {
                        return .notFound
                    }
                    let mergeCheck = await evaluateMerged(
                        worktreePath: worktreePath,
                        repo: state().repos[repoIndex],
                        prInfo: prInfo,
                        defaultBranchRef: defaultBranchRef,
                        headSHA: headSHA,
                        isAncestor: isAncestor
                    )
                    if let blocker = mergeCheck.blocker {
                        return .gitFailedFinal(blocker)
                    }
                    if let error = validationRemovalError(worktreePath: worktreePath, pinned: pinned, state: state()) {
                        return error
                    }
                }
                return nil
            }

            // Admission and task execution are separate actor turns. A row
            // may become pinned or unmerged before this task starts. Recheck
            // before invoking deleteWorktree (so rejected removals do not stop
            // containers), and pass `revalidateGuards` into `deleteWorktree` so
            // hosts recheck again immediately before Git worktree deletion
            // (after stopping any dev container).
            if let rejection = await revalidateGuards() {
                markRemovalFailure(rejection, operationID: status.operationID, in: worktreeRemovals)
                return
            }
            let result = await deleteWorktree(worktreePath, force, revalidateGuards)
            switch result {
            case .success(let outcome):
                worktreeRemovals.markRemoved(operationID: status.operationID, remainingProcesses: outcome.remainingProcesses)
            case .failure(let error):
                markRemovalFailure(error, operationID: status.operationID, in: worktreeRemovals)
            }
        }
        return .worktreeRemove(status)
    }

    private static func markRemovalFailure(
        _ error: WorktreeRemovalError,
        operationID: String,
        in worktreeRemovals: CLIWorktreeRemovalStore
    ) {
        switch error {
        case .gitFailedForceable(let stderr, let shortStatus):
            worktreeRemovals.markFailed(
                operationID: operationID,
                error: stderr,
                forceAllowed: true,
                shortStatus: shortStatus.isEmpty ? nil : shortStatus
            )
        case .gitFailedFinal(let message):
            worktreeRemovals.markFailed(operationID: operationID, error: message, forceAllowed: false)
        case .notFound:
            worktreeRemovals.markFailed(operationID: operationID, error: "unknown worktree", forceAllowed: false)
        case .mainCheckoutRejected:
            worktreeRemovals.markFailed(operationID: operationID, error: "cannot remove the main checkout", forceAllowed: false)
        }
    }

    private static let unknownDefaultBranchBlocker =
        "cannot verify merge status: repository default branch is unknown and no merged PR was found"

    private static func unverifiedMergedPRUnknownDefaultBlocker(prNumber: Int) -> String {
        "cannot verify merge status: repository default branch is unknown and worktree HEAD does not match merged PR #\(prNumber)"
    }

    private static func unverifiedMergedPRBlocker(prNumber: Int, defaultRef: String) -> String {
        "worktree HEAD does not match merged PR #\(prNumber) and is not merged into \(defaultRef)"
    }

    private static func unmergedBlocker(defaultRef: String) -> String {
        "worktree branch is not merged into \(defaultRef) and has no merged PR"
    }

    private static func evaluateMerged(
        worktreePath: String,
        repo: RepoEntry,
        prInfo: (String) -> PRInfo?,
        defaultBranchRef: (RepoEntry) async -> GitOriginDefaultBranch.QualifiedDefaultBranchRef?,
        headSHA: @escaping @Sendable (String) async -> String?,
        isAncestor: @escaping @Sendable (String, String) async -> Bool
    ) async -> (isMerged: Bool, blocker: String?) {
        let cachedPR = prInfo(worktreePath)
        if let pr = cachedPR, pr.state == .merged,
           let prHead = pr.headSHA?.trimmingCharacters(in: .whitespacesAndNewlines),
           !prHead.isEmpty,
           let liveHead = await headSHA(worktreePath)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !liveHead.isEmpty,
           liveHead.lowercased() == prHead.lowercased() {
            return (true, nil)
        }
        guard let defaultRef = await defaultBranchRef(repo), !defaultRef.fullRef.isEmpty else {
            if let pr = cachedPR, pr.state == .merged {
                return (false, unverifiedMergedPRUnknownDefaultBlocker(prNumber: pr.number))
            }
            return (false, unknownDefaultBranchBlocker)
        }
        if await isAncestor(worktreePath, defaultRef.fullRef) {
            return (true, nil)
        }
        if let pr = cachedPR, pr.state == .merged {
            return (false, unverifiedMergedPRBlocker(prNumber: pr.number, defaultRef: defaultRef.displayName))
        }
        return (false, unmergedBlocker(defaultRef: defaultRef.displayName))
    }

    private static func validationError(worktreePath: String, pinned: Bool, state: AppState) -> String? {
        guard let error = validationRemovalError(worktreePath: worktreePath, pinned: pinned, state: state) else {
            return nil
        }
        switch error {
        case .notFound: return "unknown worktree"
        case .mainCheckoutRejected: return "cannot remove the main checkout"
        case .gitFailedFinal(let message): return message
        case .gitFailedForceable(let stderr, _): return stderr
        }
    }

    private static func validationRemovalError(worktreePath: String, pinned: Bool, state: AppState) -> WorktreeRemovalError? {
        guard let (repoIndex, worktreeIndex) = state.indices(forWorktreePath: worktreePath) else {
            return .notFound
        }
        let repo = state.repos[repoIndex]
        let worktree = repo.worktrees[worktreeIndex]
        guard worktree.path != repo.path else {
            return .mainCheckoutRejected
        }
        guard pinned || !worktree.isPinned else {
            return .gitFailedFinal("worktree is pinned; rerun with --pinned to authorize removal; --force does not bypass pin protection")
        }
        guard !worktree.state.isInFlight else {
            return .gitFailedFinal(WorktreeRemovalError.operationInProgressMessage)
        }
        return nil
    }
}
