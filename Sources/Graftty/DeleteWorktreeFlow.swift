import Foundation
import SwiftUI
import GrafttyKit
import GrafttyProtocol

/// The Mac sidebar, CLI, web endpoint, and paired clients share this flow.
/// They need the same sequence: `git worktree remove` (with
/// GIT-4.13 prune-on-vanished recovery), `git status --short` capture on
/// failure to drive the Force Delete UX (GIT-4.4), surface teardown,
/// per-path cache clears, model removal, and the TEAM-5.3 `left` event.
///
/// Each entry point owns its confirmation UI. The flow checks the
/// current worktree and the caller's pin policy before removal.
///
/// Mirrors `AddWorktreeFlow`'s placement (in the `Graftty` target, not
/// `GrafttyKit`) because `TerminalManager` and the SwiftUI bindings
/// are AppKit-bound.
@MainActor
enum DeleteWorktreeFlow {

    /// Shared with the headless host.
    typealias Outcome = WorktreeRemovalOutcome
    typealias FlowError = WorktreeRemovalError

    /// The caller must obtain any required confirmation before invoking this flow.
    static func delete(
        worktreePath: String,
        force: Bool,
        allowPinned: Bool = true,
        endProcesses: [DetachedProcess] = [],
        beforeGitRemove: (@MainActor () async -> FlowError?)? = nil,
        appState: Binding<AppState>,
        terminalManager: TerminalManager,
        statsStore: WorktreeStatsStore,
        prStatusStore: PRStatusStore,
        teamEventDispatcher: TeamEventDispatcher
    ) async -> Swift.Result<Outcome, FlowError> {
        if let rejection = await beforeGitRemove?() {
            return .failure(rejection)
        }
        var before = appState.wrappedValue.persistenceRevision
        defer { GrafttyApp.persistAppStateIfChanged(appState, from: before) }
        guard let (repoIdx, wtIdx) = appState.wrappedValue.indices(forWorktreePath: worktreePath) else {
            return .failure(.notFound)
        }
        let wt = appState.wrappedValue.repos[repoIdx].worktrees[wtIdx]
        let repoPath = appState.wrappedValue.repos[repoIdx].path

        if wt.path == repoPath {
            return .failure(.mainCheckoutRejected)
        }
        // WEB-7.16 / GIT-4.21: a web or paired-device client, or a sidebar
        // sheet confirmed after another removal began, can reach a row whose
        // creation or removal is still running. A `.creating` row may have no
        // directory yet (GIT-4.13 would prune it as vanished), or a checkout
        // whose creation has not finished; either way it is not ours to remove.
        guard !wt.state.isInFlight else {
            return .failure(.gitFailedFinal(WorktreeRemovalError.operationInProgressMessage))
        }
        guard appState.wrappedValue.repos[repoIdx].isGitTracked else {
            return .failure(.gitFailedFinal("not a git repository"))
        }
        guard allowPinned || !wt.isPinned else {
            return .failure(.gitFailedFinal(WorktreeRemovalError.unpinBeforeDeletionMessage))
        }

        let priorState = wt.state
        appState.wrappedValue.repos[repoIdx].worktrees[wtIdx].state = .deleting
        // Mark `.deleting` before awaiting git, as the window's `.onChange`
        // would, so a windowless removal is saved and published now
        // (PERF-1.22). The new baseline makes the defer mark a restore too.
        GrafttyApp.persistAppState(appState.wrappedValue)
        before = appState.wrappedValue.persistenceRevision

        let detached = await WorktreeProcesses.DetachedCleanup(
            worktreePath: worktreePath, sessionNames: Set(wt.paneSessions.values.map(ZmxLauncher.sessionName(for:))),
            ending: endProcesses)
        do {
            try await GitWorktreeRemove.remove(
                repoPath: repoPath,
                worktreePath: worktreePath,
                force: force
            )
        } catch GitWorktreeRemove.Error.gitFailed(_, let stderr) {
            // GIT-4.13: directory vanished but admin entry survives.
            // `--force` can't bypass git's path validation, so we
            // never offer Force Delete for this branch — we silently
            // prune and treat it as a dismiss.
            if !FileManager.default.fileExists(atPath: worktreePath) {
                try? await GitWorktreePrune.run(repoPath: repoPath)
                await finishRemoval(
                    worktree: wt,
                    repoPath: repoPath,
                    appState: appState,
                    terminalManager: terminalManager,
                    statsStore: statsStore,
                    prStatusStore: prStatusStore,
                    teamEventDispatcher: teamEventDispatcher
                )
                return .success(Outcome(dismissed: true, remainingProcesses: await detached.finish()))
            }
            restoreState(priorState, worktreePath: worktreePath, appState: appState)
            if force {
                return .failure(.gitFailedFinal(stderr.isEmpty ? "git worktree remove --force failed" : stderr))
            }
            let status = await GitStatusCapture.shortStatus(at: worktreePath)
            return .failure(.gitFailedForceable(
                stderr: stderr.isEmpty ? "git worktree remove failed" : stderr,
                shortStatus: status
            ))
        } catch {
            restoreState(priorState, worktreePath: worktreePath, appState: appState)
            return .failure(.gitFailedFinal("\(error)"))
        }

        await finishRemoval(
            worktree: wt,
            repoPath: repoPath,
            appState: appState,
            terminalManager: terminalManager,
            statsStore: statsStore,
            prStatusStore: prStatusStore,
            teamEventDispatcher: teamEventDispatcher
        )
        return .success(Outcome(dismissed: false, remainingProcesses: await detached.finish()))
    }

    /// Restores the worktree's pre-`.deleting` state after a failed
    /// `git worktree remove`. A no-op if the entry has been removed
    /// from `AppState` in the meantime (e.g. an FSEvents-driven prune
    /// raced ahead).
    private static func restoreState(
        _ prior: WorktreeState,
        worktreePath: String,
        appState: Binding<AppState>
    ) {
        guard let (r, w) = appState.wrappedValue.indices(forWorktreePath: worktreePath) else {
            return
        }
        appState.wrappedValue.repos[r].worktrees[w].state = prior
    }

    /// Post-remove teardown: surface teardown for running and stale
    /// worktrees, per-path cache clears BEFORE the model entry drops
    /// (GIT-4.10), then the `removeWorktree` mutation, then the
    /// TEAM-5.3 `left` event whose repo lookup must use the original
    /// `repoPath` because the worktree is gone from AppState by now.
    private static func finishRemoval(
        worktree wt: WorktreeEntry,
        repoPath: String,
        appState: Binding<AppState>,
        terminalManager: TerminalManager,
        statsStore: WorktreeStatsStore,
        prStatusStore: PRStatusStore,
        teamEventDispatcher: TeamEventDispatcher
    ) async {
        if wt.state == .running || wt.state == .stale {
            terminalManager.destroySurfaces(terminalIDs: wt.splitTree.allLeaves, endingProcesses: true)
        }
        appState.wrappedValue.recordDeletion(wt, repository: repoPath, pr: prStatusStore.infos[wt.path]?.state)
        prStatusStore.clear(worktreePath: wt.path)
        statsStore.clear(worktreePath: wt.path)
        let leaverBranch = wt.branch
        appState.wrappedValue.removeWorktree(atPath: wt.path)
        terminalManager.displayOwnershipStore?.removeWorktree(atPath: wt.path)
        if let repo = appState.wrappedValue.repo(forWorktreePath: repoPath) {
            TeamMembershipEvents.fireLeft(
                repo: repo,
                leaverBranch: leaverBranch,
                leaverPath: wt.path,
                reason: .removed,
                dispatcher: teamEventDispatcher
            )
        }
        await RemoteOpenStore.shared.worktreeRemoved(wt.path)
        WorktreePageAccessStore.shared.removeWorktree(wt.path)
    }
}
