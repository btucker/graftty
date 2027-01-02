import Foundation
import GrafttyProtocol

/// What phase two of a `graftty worktree add` needs once the request is
/// admitted and its `.creating` row inserted.
public struct CLIWorktreeCreationPlan: Sendable {
    public let repoPath: String
    public let worktreePath: String
    public let branch: BranchSelection
    /// The immutable commit an explicit `--base` resolved to, or nil.
    public let base: String?
    public let initialCommand: String?
    public let agentRuntime: TeamHookRuntime?
    public var selectTab: Bool? = nil
    public var sourceWorktreePath: String? = nil
    public var sourcePaneSessionName: String? = nil
}

/// Host-specific effects behind `CLIWorktreeCreationRequestHandler`. The
/// Mac app runs phase two through `AddWorktreeFlow`; the headless host runs
/// Git and zmx itself.
@MainActor
public protocol CLIWorktreeCreationPlatform: AnyObject {
    var state: AppState { get set }
    var teamInbox: TeamInbox { get }
    var worktreeCreations: CLIWorktreeCreationStore { get }
    /// Where staged agent prompts wait for their launch command.
    var agentPromptDirectory: URL { get }
    /// The `graftty` tool that starts a new Claude in Chat. Nil starts Claude in its terminal.
    var chatHelper: String? { get }
    var defaultAgentProvider: TeamHookRuntime? { get async }
    /// Records a change; no window may be observing state.
    func stateDidChange() throws
    /// Writes state now. Agent hooks read the launch expectation from disk.
    func saveStateNow() throws
    /// A host-specific reason the destination cannot be used, checked
    /// before the placeholder is inserted.
    func creationDestinationError(worktreePath: String, repo: RepoEntry) -> String?
    /// Captures host lifecycle provenance before phase two can start.
    func creationDidBegin(repoPath: String, worktreePath: String, operationID: String)
    /// Runs Git and starts the first pane. Returns the failure message, or
    /// nil once the pane accepted its launch command. A Git failure removes
    /// the placeholder.
    func finishWorktreeCreation(_ plan: CLIWorktreeCreationPlan) async -> String?
}

public extension CLIWorktreeCreationPlatform {
    var chatHelper: String? { nil }

    var defaultAgentProvider: TeamHookRuntime? {
        get async { await AgentPreference.hostDefault() }
    }
    func creationDestinationError(worktreePath: String, repo: RepoEntry) -> String? { nil }
    func creationDidBegin(repoPath: String, worktreePath: String, operationID: String) {}

    /// Live launch status and persisted diagnostics share the same lookup for
    /// local and paired CLI callers. A restart never resumes the launch task.
    func worktreeCreationStatus(operationID: String) -> WorktreeCreateStatus? {
        if var status = worktreeCreations.status(operationID: operationID) {
            if let progress = state.worktree(forPath: status.worktreePath)?.creationProgress,
               progress.operationID == operationID { status.progress = progress }
            return status
        }
        guard let entry = state.repos.flatMap(\.worktrees).first(where: {
            $0.creationProgress?.operationID == operationID
        }), let progress = entry.creationProgress, !progress.isPending else { return nil }
        return WorktreeCreateStatus(operationID: operationID,
            state: progress.phase == .ready ? .ready : .failed,
            worktreePath: entry.path, messageAddress: entry.path,
            error: progress.error, progress: progress)
    }
}

/// `graftty worktree add`, local or from a paired Mac: admits the request
/// against live state, inserts the placeholder, saves any initial agent
/// task, and returns a pending operation while phase two runs.
@MainActor
public enum CLIWorktreeCreationRequestHandler {
    public static func begin(
        _ request: CreateWorktreeRequest,
        creationOrigin: WorktreeHistory.Origin? = nil,
        automaticWorktreeName: Bool = false,
        promptImages: [Data] = [],
        promptFiles: [WorktreePromptFile] = [],
        platform: any CLIWorktreeCreationPlatform
    ) async -> ResponseMessage {
        var request = request
        let worktreeCreations = platform.worktreeCreations
        let callerPath = request.callerWorktree
        let operationID = request.operationID ?? UUID().uuidString.lowercased()
        if let existing = platform.worktreeCreationStatus(operationID: operationID) {
            return .worktreeCreate(existing)
        }
        defer { worktreeCreations.discardBaseCapture(operationID: operationID) }
        guard let repo = platform.state.repos.first(where: { repo in
            repo.worktrees.contains(where: { $0.path == callerPath })
        }) else {
            return .error("caller is not inside a tracked worktree")
        }

        if let error = WorktreeCreationInput.validationError(
            worktreeName: request.worktreeName, branchName: request.branchName,
            existing: request.existing, base: request.base
        ) {
            return .error(error)
        }
        let resolvedBase: String?
        do {
            resolvedBase = try await worktreeCreations.captureBase(
                request.base, at: callerPath, operationID: operationID
            )
        } catch {
            return .error("could not resolve worktree base: \(error)")
        }
        let needsDefaultAgent = request.agentRuntime == nil && request.managedAgent == nil && request.command == nil
        let defaultAgent = needsDefaultAgent ? await platform.defaultAgentProvider : nil
        // Resolving the ref and finding the default agent suspend this handler. A retry may
        // have completed the same preparation and started the operation in the meantime.
        if let retained = platform.worktreeCreationStatus(operationID: operationID) {
            return .worktreeCreate(retained)
        }

        if let selection = request.selection {
            guard request.managedAgent == nil, request.command == nil || request.command == request.agentRuntime?.rawValue else {
                return .error("Model, effort and role require an agent launch.")
            }
            do {
                let provider = try AgentPreference.resolve(explicit: request.agentRuntime, configured: defaultAgent)
                request = request.withPrimaryAgent(provider: provider, operationID: operationID)
                try request.managedAgent?.apply(selection, stateDirectory: platform.agentPromptDirectory.deletingLastPathComponent())
            } catch { return .error(error.localizedDescription) }
        } else if request.command == nil, request.agentRuntime == nil, request.managedAgent == nil {
            let provider: TeamHookRuntime
            do { provider = try AgentPreference.resolve(explicit: request.agentRuntime, configured: defaultAgent) }
            catch { return .error(error.localizedDescription) }
            request = request.withPrimaryAgent(provider: provider, operationID: operationID)
        }
        let agentRuntime = request.agentRuntime
        let agentPrompt = request.agentPrompt
        if agentPrompt != nil, agentRuntime == nil {
            return .error("an agent prompt requires an agent runtime")
        }
        if let error = CLIWorktreeCreationPolicy.obsoletePromptLoaderError(
            agentRuntime: agentRuntime, command: request.command, agentPrompt: agentPrompt
        ) {
            return .error(error)
        }
        let promptDirectory = platform.agentPromptDirectory
        var stagedAttachments: WorktreePromptImageSet?
        var committed = false
        defer {
            if !committed { stagedAttachments?.discard(in: promptDirectory) }
        }
        if !promptImages.isEmpty || !promptFiles.isEmpty {
            guard request.managedAgent != nil, agentRuntime != nil, request.command == nil else {
                return .error("Prompt attachments require a managed agent.")
            }
            do {
                stagedAttachments = try WorktreePromptImageSet.stage(promptImages, files: promptFiles, in: promptDirectory)
                request.managedAgent?.promptImageSet = stagedAttachments
            } catch {
                return .error("Could not prepare prompt attachments. \(error.localizedDescription)")
            }
        }
        let destination = AppState.linkedWorktreePath(repoPath: repo.path, worktreeName: request.worktreeName)
        let launch: PreparedWorktreeAgentLaunch
        if let agentRuntime,
           CLIWorktreeCreationPolicy.shouldStageAgentPrompt(
               agentRuntime: agentRuntime, command: request.command, agentPrompt: agentPrompt
           ) {
            do {
                launch = try WorktreeAgentLaunchCommand.prepare(
                    agent: agentRuntime, prompt: agentPrompt, exactCommand: nil, managedAgent: request.managedAgent,
                    newWorktreePath: destination, chatHelper: platform.chatHelper, promptDirectory: promptDirectory
                )
            } catch {
                return .error("could not stage agent prompt: \(error.localizedDescription)")
            }
        } else {
            launch = PreparedWorktreeAgentLaunch(command: request.command, promptFile: nil)
        }

        let branch: BranchSelection = request.existing
            ? .useExisting(name: request.branchName, source: request.existingBranchSource ?? .local)
            : .createNew(name: request.branchName)
        if let error = platform.creationDestinationError(worktreePath: destination, repo: repo) {
            launch.discardPromptFile()
            return .error(error)
        }
        // Base capture suspended this request. Validate the live parent at
        // the reservation boundary, including callers without a prior child reservation.
        if let parentID = request.managedAgent?.parentManagedAgentID {
            let parent = platform.state.repos.first(where: { $0.path == repo.path })?.worktrees
                .flatMap(\.agents).first(where: { $0.id == parentID })
            guard let parent, ![.closing, .closed, .interrupted, .failed].contains(parent.status) else {
                launch.discardPromptFile()
                return .error("The creating managed parent is no longer available for child launches.")
            }
        }
        let worktreePath: String
        switch platform.state.insertCreatingWorktree(
            repoPath: repo.path,
            worktreeName: request.worktreeName,
            branch: branch,
            base: request.base,
            creationOrigin: creationOrigin ?? .init(date: Date(), source: .worktree, worktreePath: callerPath,
                worktreeName: repo.worktrees.first(where: { $0.path == callerPath }).map {
                    SidebarWorktreeLabel.text(for: $0, inRepoAtPath: repo.path,
                        siblingPaths: repo.worktrees.map(\.path), defaultBranch: repo.defaultBranchHint)
                })
        ) {
        case .success(let path):
            worktreePath = path
            try? platform.stateDidChange()
        case .failure(let error):
            launch.discardPromptFile()
            return .error(error.userMessage ?? "could not begin worktree creation")
        }

        if let index = platform.state.indices(forWorktreePath: worktreePath) {
            platform.state.repos[index.repo].worktrees[index.worktree].creationProgress?.operationID = operationID
            if automaticWorktreeName {
                platform.state.repos[index.repo].worktrees[index.worktree].awaitingAgentName = true
            }
            if let agent = request.managedAgent {
                // Move the pre-ref-resolution reservation into its destination.
                for ri in platform.state.repos.indices {
                    for wi in platform.state.repos[ri].worktrees.indices {
                        platform.state.repos[ri].worktrees[wi].agents.removeAll { $0.id == agent.id }
                    }
                }
                platform.state.repos[index.repo].worktrees[index.worktree].agents.append(agent)
            }
            try? platform.stateDidChange()
        }

        if let prompt = launch.historyPrompt, let index = platform.state.indices(forWorktreePath: worktreePath) {
            platform.state.repos[index.repo].worktrees[index.worktree]
                .expectLaunchPrompt(prompt, in: request.managedAgent?.paneSessionID)
        }

        // Persist before starting Git, so both a failed launch and a later
        // manual launch can recover the task. Retries return above before
        // reaching this write, preventing duplicate inbox copies.
        if let agentRuntime {
            do {
                if request.managedAgent == nil {
                    try WorktreeAgentLaunchCommand.saveInitialPrompt(
                        agentPrompt, runtime: agentRuntime, repo: repo,
                        worktreePath: worktreePath, branchName: request.branchName, inbox: platform.teamInbox
                    )
                }
                // A background CLI request may have no window observing state.
                // Save the launch expectation before its first hook can arrive.
                try platform.saveStateNow()
            } catch {
                platform.state.removeWorktree(atPath: worktreePath)
                // The placeholder was already recorded above.
                try? platform.stateDidChange()
                launch.discardPromptFile()
                return .error("could not save initial agent task: \(error.localizedDescription)")
            }
        }
        committed = true
        platform.creationDidBegin(repoPath: repo.path, worktreePath: worktreePath, operationID: operationID)
        let plan = CLIWorktreeCreationPlan(
            repoPath: repo.path,
            worktreePath: worktreePath,
            branch: branch,
            base: resolvedBase,
            initialCommand: launch.command.flatMap { value in
                value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
            },
            agentRuntime: agentRuntime,
            selectTab: request.selectTab,
            sourceWorktreePath: callerPath,
            sourcePaneSessionName: request.sourcePaneSessionName
        )
        var status = worktreeCreations.start(
            worktreePath: worktreePath,
            messageAddress: worktreePath,
            stagedPromptFile: launch.promptFile,
            operationID: operationID
        ) {
            let failure = await platform.finishWorktreeCreation(plan)
            // Git failure removes its placeholder. Keep the accepted identity
            // and diagnostics in the caller's retained worktree instead of
            // losing the child's only durable record with that placeholder.
            if let failure, var agent = request.managedAgent,
               platform.state.worktree(forPath: worktreePath) == nil {
                agent.promptImageSet?.discard(in: promptDirectory)
                if let index = platform.state.indices(forWorktreePath: callerPath) {
                    agent.promptImageSet = nil
                    agent.launchTargetWorktree = worktreePath
                    agent.paneSlotID = nil
                    agent.launchFailed(reason: "\(worktreePath): \(failure)")
                    platform.state.repos[index.repo].worktrees[index.worktree].agents.append(agent)
                    do { try platform.saveStateNow() }
                    catch { return "\(failure); could not persist failed agent: \(error.localizedDescription)" }
                }
            }
            if let agent = request.managedAgent,
               let index = platform.state.indices(forWorktreePath: worktreePath),
               let ai = platform.state.repos[index.repo].worktrees[index.worktree].agents.firstIndex(where: { $0.id == agent.id }) {
                if let failure {
                    let previous = platform.state.repos[index.repo].worktrees[index.worktree].agents[ai]
                    var failed = previous
                    failed.launchFailed(reason: failure)
                    platform.state.repos[index.repo].worktrees[index.worktree].agents[ai] = failed
                    platform.state.repos[index.repo].worktrees[index.worktree].updateEndNotice(previous: previous, current: failed)
                } else {
                    let slot = platform.state.repos[index.repo].worktrees[index.worktree].primaryPaneSlotID
                        ?? platform.state.repos[index.repo].worktrees[index.worktree].splitTree.allLeaves.first
                    platform.state.repos[index.repo].worktrees[index.worktree].agents[ai].paneSlotID = slot
                }
                try? platform.saveStateNow()
            }
            guard let failure else { return nil }
            // A background request may have no view persisting removal of
            // a failed placeholder or cancellation of its launch marker.
            if let index = platform.state.indices(forWorktreePath: worktreePath) {
                if let session = request.managedAgent?.paneSessionID {
                    platform.state.repos[index.repo].worktrees[index.worktree].endExpectedLaunch(in: session)
                } else {
                    platform.state.repos[index.repo].worktrees[index.worktree].cancelExpectedLaunch()
                }
            }
            try? platform.stateDidChange()
            return failure
        }
        status.progress = platform.state.worktree(forPath: worktreePath)?.creationProgress
        return .worktreeCreate(status)
    }
}
