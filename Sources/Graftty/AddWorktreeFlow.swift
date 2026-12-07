import Foundation
import SwiftUI
import GrafttyKit
import GrafttyProtocol

/// Shared "add a worktree" flow used by the native sidebar sheet (via
/// `MainWindow.addWorktree`) and the web client's `POST /worktrees`
/// endpoint (via `WebServerController`). Both entry points need the
/// same sequence — git invocation, eager discovery, append to
/// `AppState`, arm watchers, spawn the first terminal — and the same
/// error channel (git's stderr surfaced verbatim). Keeping the logic in
/// one place means the web flow can't drift out of parity with the
/// native sheet as the latter evolves.
///
/// The native sidebar splits the flow into `beginCreate` (sync,
/// inserts a `.creating` placeholder) + `finishCreate` (async, runs
/// git + spawn) so the sheet dismisses immediately while git's
/// pre-commit / post-checkout hooks run. The web flow stays blocking
/// via the `add` wrapper because its caller needs the returned
/// `sessionName` (for `zmx attach`) before the HTTP response goes back.
///
/// This lives in the `Graftty` target rather than `GrafttyKit` because
/// `TerminalManager` and the SwiftUI bindings are not portable to a
/// kit-only consumer. `GrafttyKit` stays free of AppKit/SwiftUI/zmx
/// orchestration dependencies.
@MainActor
enum AddWorktreeFlow {
    // beginCreate and finishCreate can run in separate tasks. Keep relocation
    // provenance with the pending operation rather than its later task's start.
    private static var creationRelocationBaselines: [String: (repoID: UUID, revision: Int)] = [:]

    private static func discardFinishedCreationBaselines(in repo: RepoEntry) {
        let pending = Set(repo.worktrees.compactMap { worktree -> String? in
            guard let progress = worktree.creationProgress, progress.isPending else { return nil }
            return progress.operationID
        })
        // Scope cleanup to this repository; other state bindings can be active.
        creationRelocationBaselines = creationRelocationBaselines.filter {
            $0.value.repoID != repo.id || pending.contains($0.key)
        }
    }

    /// Host-managed zmx panes normally wait for their AppKit view's first
    /// settled layout before attaching. Background creation has no guarantee
    /// that a view will ever mount, so each caller must choose deliberately.
    enum TerminalStartTiming: Equatable {
        case afterViewLayout
        case immediately
        case onClientAttach
    }

    enum CreationEntryPoint {
        case nativeSidebar
        case cli
        case web
        case pairedClient
    }

    /// CLI creation has no mounted view and must start the backend as part of
    /// creation. Shell-only native creation waits for the selected view's
    /// first nonzero layout so zmx replay is parsed at the settled grid size.
    /// The web client attaches to the returned zmx session itself, so its
    /// hidden Mac surface stays deferred too. Paired clients need only the
    /// session mapping; their terminal channel creates zmx on attachment.
    static func terminalStartTiming(
        for entryPoint: CreationEntryPoint
    ) -> TerminalStartTiming {
        switch entryPoint {
        case .cli:
            return .immediately
        case .nativeSidebar, .web:
            return .afterViewLayout
        case .pairedClient:
            return .onClientAttach
        }
    }

    /// The worktree name slots into `<repo>/.worktrees/<name>` and must
    /// not collide with an existing sibling. Stale entries count as
    /// collisions too: resurrecting via "just add with this name" would
    /// silently reuse a dismissed entry's split tree. Callers should
    /// surface this check early, before `git worktree add` fails with a
    /// less useful error.
    struct Result {
        let sessionName: String
        let worktreePath: String
    }

    /// Shared with the headless host and every transport (GrafttyKit).
    typealias FlowError = WorktreeCreationError

    /// Phase one: validate the request and insert a `.creating`
    /// placeholder. Returns the resolved worktree path on success — the
    /// caller passes this back to `finishCreate`.
    ///
    /// Synchronous and fast: no subprocess invocations, no awaits. The
    /// sheet's submit handler can call this and dismiss inline so the
    /// user isn't blocked on `git worktree add` (which can take seconds
    /// when pre-commit / post-checkout hooks run).
    static func beginCreate(
        repoPath: String,
        worktreeName: String,
        branch: BranchSelection,
        base: String? = nil,
        creationOrigin: WorktreeHistory.Origin? = nil,
        appState: Binding<AppState>
    ) -> Swift.Result<String, FlowError> {
        let before = appState.wrappedValue
        defer { GrafttyApp.persistAppStateIfChanged(appState, from: before.persistenceRevision) }
        var candidate = before
        let result = candidate.insertCreatingWorktree(
            repoPath: repoPath, worktreeName: worktreeName, branch: branch,
            base: base, creationOrigin: creationOrigin
        )
        guard case .success(let path) = result else { return result }
        guard let repo = before.repos.first(where: { $0.path == repoPath }) else { return .failure(.repoNotFound) }
        if let error = creationDestinationError(worktreePath: path, repo: repo) { return .failure(error) }
        if let operationID = candidate.worktree(forPath: path)?.creationProgress?.operationID {
            recordCreationBaseline(repo: repo, operationID: operationID)
        }
        appState.wrappedValue = candidate
        return result
    }

    static func creationDestinationError(worktreePath: String, repo: RepoEntry) -> FlowError? {
        // During relocation the model can still hold an occupied checkout's
        // old path. Reject before publishing a placeholder at its destination.
        if GrafttyApp.isRelocatingRepo(repo.id),
           FileManager.default.fileExists(atPath: worktreePath + "/.git") { return .pathCollision }
        return nil
    }

    static func recordCreationBaseline(repo: RepoEntry, operationID: String) {
        discardFinishedCreationBaselines(in: repo)
        creationRelocationBaselines[operationID] = (repo.id, GrafttyApp.repoRelocationRevision(repo.id))
    }

    /// Phase two: run `git worktree add`, discover the result, arm
    /// watchers, and spawn the first terminal. On success the
    /// placeholder transitions from `.creating` to `.running`; on
    /// failure the diagnostic row is retained and the error is returned for
    /// the caller to surface.
    ///
    /// `worktreePath` must equal what `beginCreate` returned so the
    /// transition / removal lands on the right row.
    static func finishCreate(
        repoPath: String,
        worktreePath: String,
        branch: BranchSelection,
        base: String? = nil,
        baseResolutionPath: String? = nil,
        appState: Binding<AppState>,
        worktreeMonitor: WorktreeMonitor,
        statsStore: WorktreeStatsStore,
        terminalManager: TerminalManager,
        teamEventDispatcher: TeamEventDispatcher,
        initialCommand: String? = nil,
        terminalStartTiming: TerminalStartTiming,
        sourcePaneID: PaneSlotID? = nil,
        discover: @MainActor (String) async throws -> [DiscoveredWorktree] = { try await GitWorktreeDiscovery.discover(repoPath: $0) }
    ) async -> Swift.Result<Result, FlowError> {
        let before = appState.wrappedValue
        let startupSourcePane = sourcePaneID ?? terminalManager.focusedTerminalID
        let operationID = before.worktree(forPath: worktreePath)?.creationProgress?.operationID
        let baseline = operationID.flatMap { creationRelocationBaselines.removeValue(forKey: $0) }
        guard let repo = before.repos.first(where: { $0.path == repoPath }) else {
            return .failure(.discoveryFailed("repository vanished before creation"))
        }
        let repoID = repo.id
        if let baseline, baseline.repoID != repoID {
            return .failure(.discoveryFailed("repository was replaced before creation"))
        }
        discardFinishedCreationBaselines(in: repo)
        let creationRevision = baseline?.revision ?? GrafttyApp.repoRelocationRevision(repoID)
        func creationIsCurrent() -> Bool {
            guard let (repo, worktree) = appState.wrappedValue.indices(forWorktreePath: worktreePath) else { return false }
            return appState.wrappedValue.repos[repo].id == repoID
                && appState.wrappedValue.repos[repo].path == repoPath
                && appState.wrappedValue.repos[repo].worktrees[worktree].creationProgress?.operationID == operationID
        }
        var succeeded = false
        var launchedSession: PaneSessionID?
        var failureMessage = "Creation did not finish. See Git and hook output for details."
        defer {
            if creationIsCurrent() {
                if !succeeded, let launchedSession, let index = appState.wrappedValue.indices(forWorktreePath: worktreePath) {
                    appState.wrappedValue.repos[index.repo].worktrees[index.worktree].endExpectedLaunch(in: launchedSession)
                }
                appState.wrappedValue.transitionCreation(at: worktreePath,
                    to: succeeded ? .ready : .failed, error: succeeded ? nil : failureMessage, operationID: operationID)
            }
            GrafttyApp.persistAppStateIfChanged(appState, from: before.persistenceRevision)
        }
        // For .useExisting, the start point is the existing branch itself;
        // git takes it from argv. For .createNew, an explicit CLI base wins;
        // otherwise default to origin's main.
        if case .useExisting = branch {
            precondition(
                base == nil,
                "AddWorktreeFlow: base must be nil when reusing an existing branch"
            )
        }
        do {
            try Task.checkCancellation()
            try GrafttyApp.checkRepoRelocationFailures(repoID, since: creationRevision)
        } catch {
            failureMessage = error.localizedDescription
            return .failure(.discoveryFailed(failureMessage))
        }
        let startPoint = await GitWorktreeAdd.startPoint(for: branch, base: base, repoPath: repoPath)

        guard creationIsCurrent() else {
            return .failure(.discoveryFailed("creation row was replaced while resolving its start point"))
        }
        GrafttyApp.persistingChanges(to: appState) {
            appState.wrappedValue.transitionCreation(at: worktreePath, to: .git, operationID: operationID)
        }
        do {
            try await GitWorktreeAdd.add(
                repoPath: repoPath,
                worktreePath: worktreePath,
                branch: branch,
                startPoint: startPoint,
                // Explicit pseudo-refs such as HEAD and @ are worktree-local.
                // Resolve them to an immutable commit in the CLI caller's
                // worktree before running the mutation from the repo root.
                startPointResolutionPath: base == nil ? nil : baseResolutionPath,
                onOutput: { output in
                    guard creationIsCurrent() else { return }
                    GrafttyApp.persistingChanges(to: appState) {
                        appState.wrappedValue.recordCreationOutput(output, at: worktreePath, operationID: operationID)
                    }
                }
            )
        } catch {
            failureMessage = WorktreeCreationError(gitAddFailure: error).userMessage ?? "git worktree add failed"
            return .failure(WorktreeCreationError(gitAddFailure: error))
        }

        guard creationIsCurrent() else {
            return .failure(.discoveryFailed("creation row was replaced while Git ran"))
        }
        GrafttyApp.persistingChanges(to: appState) {
            appState.wrappedValue.transitionCreation(at: worktreePath, to: .startingPane, operationID: operationID)
        }
        failureMessage = "Git finished, but pane startup did not complete."

        // Eager discovery so the new entry is in appState before we
        // attempt to spawn its terminal. FSEvents on `.git/worktrees/`
        // will also fire `worktreeMonitorDidDetectChange` asynchronously
        // — that path is idempotent, so duplicate discovery is a no-op.
        var discovered: [DiscoveredWorktree]
        do {
            while true {
                try GrafttyApp.checkRepoRelocationFailures(repoID, since: creationRevision)
                let revision = GrafttyApp.repoRelocationRevision(repoID)
                discovered = try await discover(repoPath)
                try Task.checkCancellation()
                try GrafttyApp.checkRepoRelocationFailures(repoID, since: creationRevision)
                // Relocation still has old worktree paths until its final merge.
                // Wait and rediscover instead of adopting moved rows as new IDs.
                // Check again after every discovery, in the same actor turn as adoption.
                if GrafttyApp.repoRelocationRevision(repoID) == revision,
                   !GrafttyApp.isRelocatingRepo(repoID) { break }
                try await GrafttyApp.waitForRepoRelocations(repoID)
            }
        } catch {
            failureMessage = "Could not discover the created worktree: \(error)"
            return .failure(.discoveryFailed("\(error)"))
        }

        guard let (repoIdx, wtIdx) = appState.wrappedValue
            .indices(forWorktreePath: worktreePath),
              appState.wrappedValue.repos[repoIdx].id == repoID,
              appState.wrappedValue.repos[repoIdx].path == repoPath,
              appState.wrappedValue.repos[repoIdx].worktrees[wtIdx].creationProgress?.operationID == operationID else {
            return .failure(.discoveryFailed(
                "placeholder vanished from app state during create"
            ))
        }

        if let discoveredEntry = discovered.first(where: { $0.path == worktreePath }) {
            appState.wrappedValue.repos[repoIdx].worktrees[wtIdx].branch =
                discoveredEntry.branch
        }

        // Adopt any sibling-created worktrees that showed up in the
        // porcelain output (rare: another `git worktree add` from a
        // different process between this flow's start and discovery).
        let knownPaths = Set(appState.wrappedValue.repos[repoIdx].worktrees.map(\.path))
        var pathsToWire: [(path: String, branch: String)] = [(
            worktreePath,
            appState.wrappedValue.repos[repoIdx].worktrees[wtIdx].branch
        )]
        for d in discovered where !knownPaths.contains(d.path) {
            appState.wrappedValue.repos[repoIdx].worktrees
                .append(WorktreeEntry(path: d.path, branch: d.branch, createdAt: Date()))
            pathsToWire.append((d.path, d.branch))
        }

        for (path, branch) in pathsToWire {
            worktreeMonitor.watchWorktreePath(path)
            worktreeMonitor.watchHeadRef(worktreePath: path, repoPath: repoPath)
            statsStore.refresh(worktreePath: path, repoPath: repoPath, branch: branch)
        }

        TeamMembershipEvents.fireJoined(
            repo: appState.wrappedValue.repos[repoIdx],
            joinerWorktreePath: worktreePath,
            dispatcher: teamEventDispatcher
        )

        // Promote the placeholder. Mirrors the `.closed → .running`
        // transition block inside `MainWindow.selectWorktree`, minus
        // the window-focus side effects (first responder, PR refresh)
        // that only make sense when a user clicked the sidebar locally.
        if appState.wrappedValue.repos[repoIdx].worktrees[wtIdx].splitTree.root == nil {
            let managed = appState.wrappedValue.repos[repoIdx].worktrees[wtIdx].agents.first { $0.status == .starting }
            let id = managed?.paneSlotID ?? PaneSlotID()
            appState.wrappedValue.repos[repoIdx].worktrees[wtIdx].splitTree = SplitTree(root: .leaf(id))
            if let session = managed?.paneSessionID {
                appState.wrappedValue.repos[repoIdx].worktrees[wtIdx].recordPaneSession(session, for: id)
            }
        }

        let splitTree = appState.wrappedValue.repos[repoIdx].worktrees[wtIdx].splitTree
        for leafID in splitTree.allLeaves {
            appState.wrappedValue.repos[repoIdx].worktrees[wtIdx].ensurePaneSession(for: leafID)
        }
        let primaryPane = appState.wrappedValue.repos[repoIdx]
            .worktrees[wtIdx].ensurePrimaryPane()
        if let primaryPane {
            terminalManager.markFirstPane(primaryPane)
        }
        guard let firstLeaf = splitTree.allLeaves.first else {
            return .failure(.discoveryFailed("split tree produced no leaves"))
        }
        let firstSessionID = appState.wrappedValue.repos[repoIdx].worktrees[wtIdx]
            .ensurePaneSession(for: firstLeaf)
        launchedSession = firstSessionID
        appState.wrappedValue.repos[repoIdx].worktrees[wtIdx].bindExpectedLaunch(to: firstSessionID)
        if terminalStartTiming == .onClientAttach {
            // The paired client's terminal channel starts zmx. Register
            // the cwd before returning the session so
            // that attach can create the shell without a hidden Mac renderer.
            precondition(initialCommand == nil)
            terminalManager.recordPaneSessions(
                for: splitTree,
                paneSessions: appState.wrappedValue.repos[repoIdx].worktrees[wtIdx].paneSessions,
                worktreePath: worktreePath
            )
            for pane in splitTree.allLeaves {
                terminalManager.registerForPortScan(pane)
            }
        } else {
            terminalManager.createSurfaces(
                for: splitTree,
                paneSessions: appState.wrappedValue.repos[repoIdx].worktrees[wtIdx].paneSessions,
                worktreePath: worktreePath,
                extraInitialInput: initialCommand.map { $0 + "\r" },
                inheritedWindowSize: terminalManager.initialWindowSizeForNewSession(inheritingFrom: startupSourcePane)
            )
            if let restore = terminalManager.pendingSurfaceRestore(for: firstLeaf) {
                _ = await restore.value
            }
            guard let (repoIdx, wtIdx) = appState.wrappedValue.indices(forWorktreePath: worktreePath),
                  creationIsCurrent() else {
                return .failure(.discoveryFailed("creation row was replaced during terminal startup"))
            }
            guard let firstHandle = terminalManager.handle(for: firstLeaf) else {
                detachStartupSurfaces(in: splitTree, terminalManager: terminalManager)
                appState.wrappedValue.repos[repoIdx].worktrees[wtIdx].state = .closed
                return .failure(.discoveryFailed("failed to create terminal surface"))
            }
            // CLI creation must start even if no Mac view ever mounts.
            if terminalStartTiming == .immediately,
               !firstHandle.startForBackgroundLaunch() {
                detachStartupSurfaces(in: splitTree, terminalManager: terminalManager)
                appState.wrappedValue.repos[repoIdx].worktrees[wtIdx].state = .closed
                return .failure(.discoveryFailed("failed to start terminal backend"))
            }
            if terminalStartTiming == .immediately {
                let started = await firstHandle.waitForBackendStartup()
                guard started else {
                    detachStartupSurfaces(in: splitTree, terminalManager: terminalManager)
                    if let (currentRepo, currentWorktree) = appState.wrappedValue.indices(forWorktreePath: worktreePath),
                       appState.wrappedValue.repos[currentRepo].worktrees[currentWorktree].state != .stale {
                        appState.wrappedValue.repos[currentRepo].worktrees[currentWorktree].state = .closed
                    }
                    return .failure(.discoveryFailed("failed to start terminal backend"))
                }
            }
            if initialCommand != nil {
                let accepted = await terminalManager.waitForExplicitInitialInputDelivery(
                    for: firstLeaf
                )
                guard accepted else {
                    detachStartupSurfaces(in: splitTree, terminalManager: terminalManager)
                    if let (currentRepo, currentWorktree) = appState.wrappedValue.indices(forWorktreePath: worktreePath),
                       appState.wrappedValue.repos[currentRepo].worktrees[currentWorktree].state != .stale {
                        appState.wrappedValue.repos[currentRepo].worktrees[currentWorktree].state = .closed
                    }
                    return .failure(.discoveryFailed(
                        "terminal shell did not become ready to accept the launch command"
                    ))
                }
            }
        }
        // Readiness may suspend while another worktree is removed or the
        // reconciler reorders rows. Resolve ownership again before mutation.
        guard let (completedRepo, completedWorktree) = appState.wrappedValue.indices(forWorktreePath: worktreePath) else {
            detachStartupSurfaces(in: splitTree, terminalManager: terminalManager)
            return .failure(.discoveryFailed("worktree vanished while starting terminal"))
        }
        guard appState.wrappedValue.repos[completedRepo].worktrees[completedWorktree].state != .stale else {
            detachStartupSurfaces(in: splitTree, terminalManager: terminalManager)
            return .failure(.discoveryFailed("worktree became stale while starting terminal"))
        }
        // An accepted command can exit while startup is suspended. Preserve
        // the close callback's state and session cleanup in that case.
        let paneStillExists = appState.wrappedValue.repos[completedRepo].worktrees[completedWorktree]
            .splitTree.containsLeaf(firstLeaf)
        if paneStillExists {
            appState.wrappedValue.repos[completedRepo].worktrees[completedWorktree].focusedPaneSlotID =
                appState.wrappedValue.repos[completedRepo].worktrees[completedWorktree]
                .normalizeFocusedPane()
            appState.wrappedValue.repos[completedRepo].worktrees[completedWorktree].state = .running
        }
        if paneStillExists, terminalStartTiming != .onClientAttach {
            terminalManager.surfaceBudget.noteCreated(
                worktreePath: worktreePath,
                splitTreesByPath: appState.wrappedValue.runningSplitTreesByPath()
            )
        }
        let sessionName = ZmxLauncher.sessionName(for: firstSessionID)
        succeeded = true
        return .success(Result(sessionName: sessionName, worktreePath: worktreePath))
    }

    /// Startup failure must not kill a shell that another attachment owns.
    /// Retain the pane mappings for a supported reopen or launch recovery.
    private static func detachStartupSurfaces(in splitTree: SplitTree, terminalManager: TerminalManager) {
        for pane in splitTree.allLeaves {
            terminalManager.discardInitialInput(for: pane)
            terminalManager.evictSurface(terminalID: pane, forRetry: true)
        }
    }

    /// Blocking convenience: run both phases inline. Used by the web
    /// endpoint and paired worktree-management channel, whose responses
    /// include the session name the client needs for `zmx attach`. The native
    /// sidebar uses `beginCreate` + `finishCreate` separately so the
    /// sheet can dismiss optimistically.
    static func add(
        repoPath: String,
        worktreeName: String,
        branch: BranchSelection,
        appState: Binding<AppState>,
        worktreeMonitor: WorktreeMonitor,
        statsStore: WorktreeStatsStore,
        terminalManager: TerminalManager,
        teamEventDispatcher: TeamEventDispatcher,
        entryPoint: CreationEntryPoint
    ) async -> Swift.Result<Result, FlowError> {
        // Both phases save their own changes (#604).
        let worktreePath: String
        switch beginCreate(
            repoPath: repoPath,
            worktreeName: worktreeName,
            branch: branch,
            appState: appState
        ) {
        case .success(let p): worktreePath = p
        case .failure(let err): return .failure(err)
        }
        return await finishCreate(
            repoPath: repoPath,
            worktreePath: worktreePath,
            branch: branch,
            appState: appState,
            worktreeMonitor: worktreeMonitor,
            statsStore: statsStore,
            terminalManager: terminalManager,
            teamEventDispatcher: teamEventDispatcher,
            terminalStartTiming: terminalStartTiming(for: entryPoint)
        )
    }

}
