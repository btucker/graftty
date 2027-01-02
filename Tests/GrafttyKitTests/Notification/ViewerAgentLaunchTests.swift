import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

@MainActor
struct ViewerAgentLaunchTests {
    @Test("@spec AGENT-6.331: When the user chooses Terminate on a running or waiting sidebar agent, the host shall stop only that assignment, retain its card in Finished and let Relaunch resume its saved conversation without resending the task.", arguments: [ManagedAgent.Status.running, .waiting])
    func terminateAndRelaunch(status: ManagedAgent.Status) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.controlCapabilities.insert(.paneAgent)
        let binding = try #require(platform.state.repos[0].worktrees[0].paneSessions.first)
        var agent = ManagedAgent(name: "Worker", provider: .codex, parent: nil, status: status)
        agent.paneSlotID = binding.key
        agent.paneSessionID = binding.value
        agent.providerSessionID = "saved"
        agent.initialPrompt = "Never replay"
        platform.state.repos[0].worktrees[0].agents = [agent]
        platform.state.repos[0].worktrees[0].ensureWorkspaceLayout()
        if status == .waiting {
            let recap = AttentionRecap(title: "Worker", completed: "Ready", next: "Review", need: "Proceed?", emoji: nil)
            platform.state.repos[0].worktrees[0].unseenAgentStop = .init(agentName: "Worker", stoppedAt: Date(),
                recap: recap, paneSlotID: binding.key.id.uuidString, providerSessionKey: "codex:session:saved")
        }
        func row() -> WorktreePanes {
            let repo = platform.state.repos[0]
            return WorktreePanes(entry: repo.worktrees[0], repo: repo, inputs: .init(origin: nil, projectID: "p", displayName: ""))
        }
        func card() throws -> AgentSessionInfo {
            try #require(row().agents?.first)
        }
        var viewer = WorkspaceLayout<String>.initial(for: row())
        let running = try card()
        let stop = try #require(running.sidebarAction)
        let identity = TeamAgentIdentity(runtime: .codex, nativeSessionID: "saved").rawValue
        #expect(stop == .terminate(assignmentID: agent.assignmentID, conversation: identity))
        #expect(platform.state.repos[0].worktrees[0].sidebarAction(for: agent) == stop)
        let decoded = try JSONDecoder().decode(AgentConversationAction.self, from: JSONEncoder().encode(stop))
        let stale = await AgentControl.conversation(path: "/repo", agentID: agent.id,
            action: .terminate(assignmentID: UUID(), conversation: identity), platform: platform)
        guard case .error = stale else { Issue.record("Terminated a different assignment"); return }
        platform.state.repos[0].worktrees[0].agents[0].providerSessionID = "different"
        guard case .error = await AgentControl.conversation(path: "/repo", agentID: agent.id, action: stop, platform: platform)
        else { Issue.record("Terminated a different conversation"); return }
        platform.state.repos[0].worktrees[0].agents = [agent]
        #expect(platform.closedAgentSlots.isEmpty)
        let response = await AgentControl.conversation(path: "/repo", agentID: agent.id, action: decoded, platform: platform)
        guard case .agentConversation = response else { Issue.record("Termination refused"); return }
        platform.state.repos[0].worktrees[0].ensureWorkspaceLayout()
        let finished = try card()
        let session = try #require(running.presentationSessionName)
        viewer.reconcile(with: row(), preservingSelection: true)
        #expect(viewer.gallerySessions == [session])
        #expect(WorkspaceLayout<String>.initial(for: row()).gallerySessions == [session])
        #expect(platform.state.repos[0].worktrees[0].workspaceLayout?.gallerySessions == [binding.key])
        #expect(platform.state.repos[0].worktrees[0].unseenAgentStop == nil)
        #expect(finished.isCompleted)
        #expect(finished.presentationSessionName == running.presentationSessionName)
        #expect(platform.closedAgentSlots == [binding.key])
        let restart = try #require(finished.sidebarAction)
        let tree = platform.state.repos[0].worktrees[0]
        let interrupted = try #require(tree.agents.first)
        #expect(tree.sidebarAction(for: interrupted) == restart)
        _ = await AgentControl.conversation(path: "/repo", agentID: agent.id, action: restart, platform: platform)
        guard case .addPane(let launch) = platform.platformRequests.first else { Issue.record("No relaunch"); return }
        #expect(launch.managedAgent?.resumingSessionID == "saved")
        #expect(launch.agentPrompt == nil)
        let resumed = try card()
        #expect(!resumed.isCompleted)
        #expect(resumed.assignmentID != running.assignmentID)
        #expect(resumed.id == running.id)
    }

    @Test("@spec AGENT-6.332: If Terminate or Relaunch fails before the terminal changes, then the application shall keep the same conversation and allow the user to retry the action.")
    func retrySidebarActions() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.controlCapabilities.insert(.paneAgent)
        let binding = try #require(platform.state.repos[0].worktrees[0].paneSessions.first)
        var agent = ManagedAgent(name: "Worker", provider: .codex, parent: nil, status: .running)
        agent.paneSlotID = binding.key
        agent.paneSessionID = binding.value
        agent.providerSessionID = "saved"
        platform.state.repos[0].worktrees[0].agents = [agent]
        func tree() -> WorktreeEntry { platform.state.repos[0].worktrees[0] }
        func run(_ action: AgentConversationAction) async -> WorktreeManagementResponse {
            await AgentControl.conversation(path: "/repo", agentID: agent.id, action: action, platform: platform)
        }
        let stop = try #require(tree().sidebarAction(for: agent))
        platform.agentCloseFailure = "Still running"
        guard case .error = await run(stop) else { Issue.record("Reported an unsuccessful stop as successful"); return }
        #expect(tree().agents[0].completion == nil)
        #expect(tree().sidebarAction(for: tree().agents[0]) == stop)
        platform.agentCloseFailure = nil
        guard case .agentConversation = await run(stop) else { Issue.record("Could not retry termination"); return }
        let restart = try #require(tree().sidebarAction(for: tree().agents[0]))
        platform.platformResponse = .error("Launch refused")
        guard case .error = await run(restart) else { Issue.record("Reported an unsuccessful relaunch as successful"); return }
        #expect(tree().sidebarAction(for: tree().agents[0]) == restart)
        platform.platformResponse = .ok
        guard case .agentConversation = await run(restart) else { Issue.record("Could not retry relaunch"); return }
        #expect(tree().agents[0].resumingSessionID == "saved")
        guard case .error = await run(stop) else { Issue.record("Accepted an old Terminate action"); return }
        #expect(platform.closedAgentSlots == [binding.key])
    }

    @Test("A replacement assignment during history capture makes Terminate stale")
    func replacementDuringTermination() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let binding = try #require(platform.state.repos[0].worktrees[0].paneSessions.first)
        var agent = ManagedAgent(name: "Old", provider: .codex, parent: nil)
        agent.paneSlotID = binding.key
        agent.paneSessionID = binding.value
        agent.providerSessionID = "old"
        var replacement = ManagedAgent(name: "New", provider: .codex, parent: nil)
        replacement.paneSlotID = binding.key
        replacement.paneSessionID = binding.value
        replacement.providerSessionID = "new"
        platform.state.repos[0].worktrees[0].agents = [agent]
        platform.beforeAgentClose = { [unowned platform] in
            platform.state.repos[0].worktrees[0].agents = [replacement]
        }
        let result = await AgentControl.conversation(path: "/repo", agentID: agent.id,
            action: try #require(platform.state.repos[0].worktrees[0].sidebarAction(for: agent)), platform: platform)
        guard case .error = result else { Issue.record("Accepted a stale assignment"); return }
        #expect(platform.closedAgentSlots.isEmpty)
        #expect(platform.state.repos[0].worktrees[0].agents == [replacement])
    }

    @Test("Terminate rejects an unsaved conversation, a disconnected provider or a reassigned terminal")
    func rejectUnsafeTermination() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let binding = try #require(platform.state.repos[0].worktrees[0].paneSessions.first)
        var agent = ManagedAgent(name: "Worker", provider: .codex, parent: nil, status: .running)
        agent.paneSlotID = binding.key
        agent.paneSessionID = binding.value
        var disconnected = agent
        disconnected.providerSessionID = "saved"
        disconnected.processObservation = .disconnected
        var rebound = agent
        rebound.providerSessionID = "saved"
        rebound.paneSessionID = PaneSessionID()
        var malformed = agent
        malformed.providerSessionID = "-invalid"
        for record in [agent, disconnected, rebound, malformed] {
            platform.state.repos[0].worktrees[0].agents = [record]
            #expect(platform.state.repos[0].worktrees[0].sidebarAction(for: record) == nil)
            let result = await AgentControl.conversation(path: "/repo", agentID: record.id,
                action: .terminate(assignmentID: record.assignmentID, conversation: "stale"), platform: platform)
            guard case .error = result else { Issue.record("Accepted an unsafe termination"); return }
        }
        #expect(platform.closedAgentSlots.isEmpty)
    }

    @Test("@spec AGENT-6.248: When a viewer chooses Restart or Close for an exited agent, the host shall act only on that failed or interrupted completion and reject duplicate or stale requests.", arguments: [true, false])
    func recoverExitedAgent(restart: Bool) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.controlCapabilities.insert(.paneAgent)
        var agent = ManagedAgent(name: "Failed", provider: .codex, parent: nil, status: .starting)
        agent.initialPrompt = "Run once"
        agent.launchFailed(reason: "Missing codex")
        if !restart {
            agent.transcriptArchive = AgentTranscriptArchive(id: String(repeating: "b", count: 64), byteCount: 10)
        }
        platform.state.repos[0].worktrees[0].agents = [agent]
        let unscoped = await AgentControl.conversation(path: "/repo", agentID: agent.id, action: .resume, platform: platform)
        guard case .error = unscoped else { Issue.record("Unscoped Resume replayed the task"); return }
        let completion = try #require(agent.completion)
        let action = AgentConversationAction.recover(completionID: completion.id, operation: restart ? .restart : .close)
        let decoded = try JSONDecoder().decode(AgentConversationAction.self, from: JSONEncoder().encode(action))
        #expect(decoded == action)
        let result = await AgentControl.conversation(path: "/repo", agentID: agent.id, action: decoded, platform: platform)
        guard case .agentConversation = result else { Issue.record("Recovery refused: \(result)"); return }
        let duplicate = await AgentControl.conversation(path: "/repo", agentID: agent.id, action: decoded, platform: platform)
        guard case .error = duplicate else { Issue.record("Accepted an obsolete completion"); return }
        #expect(platform.platformRequests.count == (restart ? 1 : 0))
        let current = try #require(platform.state.repos[0].worktrees[0].agents.first)
        #expect(current.status == (restart ? .starting : .closed))
        #expect(current.results.contains(completion))
        if restart {
            guard case .addPane(let request) = platform.platformRequests.first else { Issue.record("No launch"); return }
            #expect(request.agentPrompt == "Run once")
            #expect(current.assignmentID != agent.assignmentID)
        }
    }

    @Test("@spec AGENT-6.249: While an agent is disconnected or has explicitly finished, the application shall withhold failure recovery actions.")
    func noRecoveryForDisconnectOrCompletion() throws {
        var agent = ManagedAgent(name: "Active", provider: .codex, parent: nil, status: .running,
            launchOrigin: .cliAgentAdd, isPrimary: false)
        agent.processObservation = .disconnected
        #expect(agent.exitRecovery == nil)
        _ = try agent.finish(assignment: agent.assignmentID, result: "Done")
        agent.sessionEnded(reason: "Exited")
        #expect(agent.exitRecovery == nil)
    }

    @Test("A disconnected saved agent cannot be resumed until the original session ends")
    func disconnectedConversation() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.controlCapabilities.insert(.paneAgent)
        var agent = ManagedAgent(name: "Saved", provider: .codex, parent: nil)
        agent.providerSessionID = "saved"
        agent.launchFailed(reason: "Resume failed")
        agent.processObservation = .disconnected
        platform.state.repos[0].worktrees[0].agents = [agent]
        let response = await AgentControl.conversation(path: "/repo", agentID: agent.id, action: .resume, platform: platform)
        guard case .error = response else { Issue.record("Resumed a disconnected session"); return }
        #expect(platform.platformRequests.isEmpty)
    }

    @Test("A saved closed conversation can resume without taking over a reused slot")
    func resumeClosedConversation() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.controlCapabilities.insert(.paneAgent)
        var agent = ManagedAgent(name: "Saved", provider: .codex, parent: nil)
        agent.providerSessionID = "saved"
        let slot = try #require(platform.state.repos[0].worktrees[0].paneSessions.keys.first)
        agent.paneSlotID = slot
        agent.paneSessionID = PaneSessionID()
        agent.sessionEnded(reason: "Exited")
        try agent.beginClose(completion: #require(agent.completion?.id))
        agent.didClose()
        platform.state.repos[0].worktrees[0].agents = [agent]
        let response = await AgentControl.conversation(path: "/repo", agentID: agent.id, action: .resume, platform: platform)
        guard case .agentConversation = response else { Issue.record("Resume refused"); return }
        #expect(platform.closedAgentSlots.isEmpty)
        #expect(platform.state.repos[0].worktrees[0].agents.first?.paneSlotID != slot)
    }

    @Test("Interrupted conversations resume without a synthetic task and reject an obsolete completion")
    func recoverInterruptedAgent() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.controlCapabilities.insert(.paneAgent)
        var agent = ManagedAgent(name: "Interrupted", provider: .codex, parent: nil)
        agent.providerSessionID = "saved"
        agent.initialPrompt = "Do not repeat"
        agent.sessionEnded(reason: "Exited")
        platform.state.repos[0].worktrees[0].agents = [agent]
        #expect(agent.exitRecovery == .resumeConversation)
        let stale = await AgentControl.conversation(path: "/repo", agentID: agent.id,
            action: .recover(completionID: UUID(), operation: .restart), platform: platform)
        guard case .error = stale else { Issue.record("Accepted stale completion"); return }
        #expect(platform.platformRequests.isEmpty)
        let id = try #require(agent.completion?.id)
        _ = await AgentControl.conversation(path: "/repo", agentID: agent.id,
            action: .recover(completionID: id, operation: .restart), platform: platform)
        guard case .addPane(let request) = platform.platformRequests.first else { Issue.record("No restart"); return }
        #expect(request.managedAgent?.resumingSessionID == "saved")
        #expect(request.agentPrompt == nil)
    }

    @Test("Recovery leaves a reused slot intact and restarts in a fresh pane", arguments: [true, false])
    func preserveReboundSlot(restart: Bool) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.controlCapabilities.insert(.paneAgent)
        var agent = ManagedAgent(name: "Failed", provider: .codex, parent: nil)
        let slot = try #require(platform.state.repos[0].worktrees[0].paneSessions.keys.first)
        agent.paneSlotID = slot
        agent.paneSessionID = PaneSessionID()
        agent.launchFailed(reason: "Provider startup failed")
        platform.state.repos[0].worktrees[0].agents = [agent]
        let completion = try #require(agent.completion?.id)
        let binding = platform.state.repos[0].worktrees[0].paneSessions[slot]
        platform.liveAgentSessionNames = [ZmxLauncher.sessionName(for: try #require(agent.paneSessionID))]
        let refused = await AgentControl.conversation(path: "/repo", agentID: agent.id,
            action: .recover(completionID: completion, operation: restart ? .restart : .close), platform: platform)
        guard case .error = refused else { Issue.record("Ignored a live session"); return }
        platform.liveAgentSessionNames = []
        let response = await AgentControl.conversation(path: "/repo", agentID: agent.id,
            action: .recover(completionID: completion, operation: restart ? .restart : .close), platform: platform)
        guard case .agentConversation = response else { Issue.record("Recovery refused: \(response)"); return }
        #expect(platform.closedAgentSlots.isEmpty)
        #expect(platform.platformRequests.count == (restart ? 1 : 0))
        let tree = platform.state.repos[0].worktrees[0]
        #expect(tree.paneSessions[slot] == binding)
        let updated = try #require(tree.agents.first)
        #expect(updated.presentationSlotID != slot)
        #expect(updated.status == (restart ? .starting : .closed))
    }

    @Test("@spec AGENT-6.250: When a new worktree’s Codex process exits with status 1 before binding a conversation, the host shall retain the diagnostic and wait for an explicit restart before retrying the initial task.")
    func newWorktreeProviderExitsOne() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.controlCapabilities.insert(.paneAgent)
        let root = platform.agentPromptDirectory
        let program = root.appendingPathComponent("codex")
        try "#!/bin/sh\necho startup-failed >&2\nexit 1\n".write(to: program, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
        var agent = ManagedAgent(name: "Primary", provider: .codex, parent: nil, status: .starting,
                                 launchOrigin: .cliAgentAdd, isPrimary: true)
        agent.launchTargetWorktree = "/repo"
        agent.initialPrompt = "Initial task"
        let worktree = platform.state.repos[0].worktrees[0]
        let binding = try #require(worktree.paneSessions.first)
        agent.paneSlotID = binding.key
        agent.paneSessionID = binding.value
        platform.state.repos[0].worktrees[0].agents = [agent]
        let launch = try WorktreeAgentLaunchCommand.prepare(agent: .codex, prompt: agent.initialPrompt,
            exactCommand: nil, managedAgent: agent, newWorktreePath: "/repo", promptDirectory: root)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", try #require(launch.command)]
        process.environment = ["PATH": root.path]
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 1)
        await AgentControl.reconcileOutbox(platform: platform)
        let failed = try #require(platform.state.repos[0].worktrees[0].agents.first)
        #expect(failed.exitRecovery == .retryTask)
        #expect(failed.failure?.contains("status 1.") == true)
        #expect(platform.platformRequests.isEmpty)
        let completion = try #require(failed.completion)
        _ = await AgentControl.conversation(path: "/repo", agentID: agent.id,
            action: .recover(completionID: completion.id, operation: .restart), platform: platform)
        #expect(platform.platformRequests.count == 1)
        let slot = try #require(agent.paneSlotID)
        #expect(platform.closedAgentSlots == [slot])
    }

    @Test("@spec AGENT-6.251: While another agent has taken over a failed primary’s worktree, the host shall refuse to retry the failed task and preserve both sessions.")
    func protectReplacement() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.controlCapabilities.insert(.paneAgent)
        var agent = ManagedAgent(name: "Primary", provider: .codex, parent: nil, status: .starting,
                                 launchOrigin: .cliAgentAdd, isPrimary: true)
        agent.initialPrompt = "Do not replay"
        agent.launchFailed(reason: "Codex exited with status 1.")
        let replacement = ManagedAgent(name: "Replacement", provider: .codex, parent: nil,
                                       launchOrigin: .userInterface, isPrimary: false)
        platform.state.repos[0].worktrees[0].agents = [agent, replacement]
        let completion = try #require(agent.completion?.id)
        let result = await AgentControl.conversation(path: "/repo", agentID: agent.id,
            action: .recover(completionID: completion, operation: .restart), platform: platform)
        guard case .error = result else { Issue.record("Started duplicate work"); return }
        #expect(platform.closedAgentSlots.isEmpty)
        #expect(platform.platformRequests.isEmpty)
        #expect(platform.state.repos[0].worktrees[0].agents == [agent, replacement])

        var creator = platform.state.repos[0]
        agent.launchTargetWorktree = "/missing"
        creator.worktrees[0].agents = [agent]
        let orphan = WorktreePanes(entry: creator.worktrees[0], repo: creator,
            inputs: .init(origin: nil, projectID: "fixture", displayName: "fixture"))
        #expect(orphan.agents?.first?.exitRecovery == .closeOnly)

        agent.launchTargetWorktree = nil
        agent.processObservation = .disconnected
        var repo = platform.state.repos[0]
        repo.worktrees[0].agents[0] = agent
        let row = WorktreePanes(entry: repo.worktrees[0], repo: repo,
            inputs: .init(origin: nil, projectID: "fixture", displayName: "fixture"))
        let projected = try #require(row.agents?.first)
        #expect(projected.exitRecovery == nil)
    }

    private static let clipboardPNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"

    @Test(arguments: [true, false])
    func onlyAutomaticNamesRequestAgentLabels(automatic: Bool) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.finishCreation = { _ in nil }
        var agent = WorktreeAgentConfiguration(taskDescription: "Fix the tests.")
        agent.automaticWorktreeName = automatic
        let decoded = try JSONDecoder().decode(WorktreeAgentConfiguration.self, from: JSONEncoder().encode(agent))
        let result = await ViewerAgentLaunch.create(repository: "/repo", name: "test", branch: "test",
            existingSource: nil, agent: decoded, platform: platform, configuredProvider: { .codex })
        guard case .created(let path, _) = result else { Issue.record("Expected creation: \(result)"); return }
        let entry = try #require(platform.state.worktree(forPath: path))
        let restored = try JSONDecoder().decode(WorktreeEntry.self, from: JSONEncoder().encode(entry))
        #expect((restored.awaitingAgentName == true) == automatic)
        #expect(platform.state.repos[0].reservedWorktreeNames.contains("test"))
    }

    @Test(arguments: [true, false])
    func promptFilesReachTheAgentWithDistinctPrivatePaths(includeImage: Bool) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let files = ["first", "second"].map { WorktreePromptFile(name: "my notes.txt", data: Data($0.utf8)) }
        let images = includeImage ? [try #require(Data(base64Encoded: Self.clipboardPNG))] : []
        var plan: CLIWorktreeCreationPlan?
        platform.finishCreation = { plan = $0; return nil }
        let result = await ViewerAgentLaunch.create(repository: "/repo", name: "files", branch: "files", existingSource: nil,
            agent: .init(taskDescription: "Compare", promptImages: images, promptFiles: files),
            platform: platform, configuredProvider: { .codex })
        guard case .created(let path, _) = result else { Issue.record("Expected creation: \(result)"); return }
        let agent = try #require(platform.state.worktree(forPath: path)?.agents.first)
        let promptFile = try #require(WorktreeAgentLaunchCommand.recoveryPromptFiles(in: platform.agentPromptDirectory).first)
        let prompt = try String(contentsOf: promptFile, encoding: .utf8)
        let paths = prompt.components(separatedBy: "\n").filter { $0.hasSuffix("/my notes.txt") }
        try #require(paths.count == files.count)
        for (line, file) in zip(paths, files) {
            let url = URL(fileURLWithPath: String(line.dropFirst(2)))
            #expect(try Data(contentsOf: url) == file.data)
            #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
        }
        #expect(plan?.initialCommand?.contains("--image") == includeImage)
        #expect(agent.summary().promptImageSet == nil)
        let restored = try JSONDecoder().decode(ManagedAgent.self, from: JSONEncoder().encode(agent))
        let retry = try WorktreeAgentLaunchCommand.prepare(agent: .codex, prompt: restored.initialPrompt,
            exactCommand: nil, managedAgent: restored, promptDirectory: platform.agentPromptDirectory)
        #expect(try String(contentsOf: #require(retry.promptFile), encoding: .utf8) == prompt)
    }

    @Test(arguments: ["", ".", "..", "../file", "a/b", "a\nb", "a\u{0}b"])
    func rejectsInvalidPromptFileNames(name: String) {
        #expect(WorktreeAgentConfiguration.attachmentError(images: [], files: [.init(name: name, data: Data())]) != nil)
    }

    @Test("@spec GIT-5.34: When a worktree is created without an explicit shell command, the application shall launch exactly one primary agent using the selected provider or the owning host's default, with the optional description as its initial message.", arguments: [TeamHookRuntime.codex, .claude], [nil, "Fix the tests.\nKeep $(literal syntax).\n"] as [String?])
    func creationStartsOnePrimaryAgent(provider: TeamHookRuntime, prompt: String?) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.hostDefaultAgent = provider
        var plans: [CLIWorktreeCreationPlan] = []
        platform.finishCreation = { plan in plans.append(plan); return nil }
        let request = CreateWorktreeRequest(callerWorktree: "/repo", worktreeName: "feature", branchName: "feature",
            existing: false, base: nil, command: nil, agentRuntime: nil, agentPrompt: prompt, operationID: "create-feature")
        let response = await CLIWorktreeCreationRequestHandler.begin(request, platform: platform)
        guard case .worktreeCreate(let status) = response else { Issue.record("Expected creation: \(response)"); return }
        #expect(platform.creationAdmissions == [status.operationID])
        while platform.worktreeCreations.status(operationID: status.operationID)?.state == .pending { await Task.yield() }
        _ = await CLIWorktreeCreationRequestHandler.begin(request, platform: platform)
        let worktree = try #require(platform.state.worktree(forPath: status.worktreePath))
        let agent = try #require(worktree.agents.first)
        #expect(worktree.agents.count == 1)
        #expect(agent.provider == provider)
        #expect(agent.isPrimary == true)
        #expect(agent.initialPrompt == prompt)
        #expect(plans.count == 1)
        #expect(plans.first?.agentRuntime == provider)
        #expect(plans.first?.initialCommand?.contains(agent.id) == true)
    }

    @Test("A creation request retried while the host is still finding its default agent returns the operation the retry started.",
          arguments: [false, true])
    func retryDuringDefaultAgentSearch(choosesModel: Bool) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let request = CreateWorktreeRequest(callerWorktree: "/repo", worktreeName: "feature", branchName: "feature",
            existing: false, base: nil, command: nil, agentRuntime: nil, agentPrompt: nil, operationID: "create-feature",
            selection: choosesModel ? AgentLaunchSelection(model: "gpt-5", effort: nil, role: nil) : nil)
        var retry: ResponseMessage?
        platform.beforeDefaultAgent = { [unowned platform] in
            platform.beforeDefaultAgent = nil
            retry = await CLIWorktreeCreationRequestHandler.begin(request, platform: platform)
        }
        let first = await CLIWorktreeCreationRequestHandler.begin(request, platform: platform)
        guard case .worktreeCreate(let retried)? = retry else { Issue.record("Expected creation: \(String(describing: retry))"); return }
        guard case .worktreeCreate(let status) = first else { Issue.record("Expected the retained operation: \(first)"); return }
        #expect(status.operationID == retried.operationID && status.worktreePath == retried.worktreePath)
        #expect(platform.creationAdmissions == ["create-feature"])
        #expect(platform.state.worktree(forPath: status.worktreePath)?.agents.count == 1)
    }

    @Test("A launch that names its provider does not look for the host's default agent, which can wait for a login shell.")
    func namedProviderSkipsTheDefaultAgentSearch() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let request = CreateWorktreeRequest(callerWorktree: "/repo", worktreeName: "cli", branchName: "cli",
            existing: false, base: nil, command: nil, agentRuntime: .claude, agentPrompt: nil, operationID: "create-cli",
            selection: AgentLaunchSelection(model: "opus", effort: nil, role: nil))
        guard case .worktreeCreate = await CLIWorktreeCreationRequestHandler.begin(request, platform: platform) else {
            Issue.record("Expected creation"); return
        }
        var agent = WorktreeAgentConfiguration()
        agent.provider = TeamHookRuntime.claude.rawValue
        var searches = 0
        let result = await ViewerAgentLaunch.create(repository: "/repo", name: "viewer", branch: "viewer", existingSource: nil,
            agent: agent, platform: platform, configuredProvider: { searches += 1; return .codex })
        guard case .created(let path, _) = result else { Issue.record("Expected creation: \(result)"); return }
        #expect(platform.state.worktree(forPath: path)?.agents.first?.provider == .claude)
        #expect(searches == 0)
        #expect(platform.defaultAgentReads == 0)
    }

    @Test("Mobile create requests preserve explicit non-default providers and default fallback through wire decode and launch without changing global preferences",
          arguments: [TeamHookRuntime.claude, .antigravity, nil] as [TeamHookRuntime?])
    func mobileCreateRequestPreservesExplicitAndDefaultProviders(selected: TeamHookRuntime?) async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(TeamHookRuntime.codex.rawValue, forKey: AgentPreference.key)

        let platform = try ControlRequestCoreTests.RecordingPlatform()
        var capturedPlan: CLIWorktreeCreationPlan?
        platform.finishCreation = { capturedPlan = $0; return nil }

        let name = selected.map { "explicit-\($0.rawValue)" } ?? "default-path"
        let request = WorktreeManagementRequest.create(
            repositoryID: "/repo",
            worktreeName: name,
            branchName: name,
            existingSource: nil,
            launchDefaultAgent: true,
            agent: WorktreeAgentConfiguration(provider: selected?.rawValue)
        )
        let decoded = try JSONDecoder().decode(
            WorktreeManagementRequest.self,
            from: JSONEncoder().encode(request)
        )
        guard case let .create(repoID, wtName, branch, source, launch, agent) = decoded else {
            Issue.record("Expected create request"); return
        }
        #expect(launch)
        #expect(agent.provider == selected?.rawValue)

        let response = await ViewerAgentLaunch.create(
            repository: repoID,
            name: wtName,
            branch: branch,
            existingSource: source,
            agent: agent,
            platform: platform,
            configuredProvider: { AgentPreference.provider(in: defaults) }
        )
        guard case .created(let path, _) = response else {
            Issue.record("Expected worktree creation: \(response)"); return
        }
        let expected = selected ?? .codex
        #expect(platform.state.worktree(forPath: path)?.agents.first?.provider == expected)
        #expect(capturedPlan?.agentRuntime == expected)
        #expect(capturedPlan?.initialCommand?.contains(expected.executable) == true)
        #expect(AgentPreference.provider(in: defaults) == .codex)
    }

    @Test("@spec AGENT-5.33: When the application creates a worktree and launches Antigravity in it, the application shall grant workspace trust to the exact new checkout for that launch only.")
    func trustsOnlyTheNewAntigravityCheckout() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let repo = platform.root.appendingPathComponent("repo with '\" $ quotes, \\025, and \u{15}\u{7f}7")
        let checkouts = platform.root.appendingPathComponent("linked '\" $ checkouts")
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: repo, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: checkouts, withIntermediateDirectories: true)
        try fileManager.createSymbolicLink(at: repo.appendingPathComponent(".worktrees"), withDestinationURL: checkouts)
        let repoPath = CanonicalPath.canonicalize(repo.path)
        platform.state = AppState(repos: [RepoEntry(path: repoPath, displayName: "repo", worktrees: [
            WorktreeEntry(path: repoPath, branch: "main", state: .running)
        ])])
        var plan: CLIWorktreeCreationPlan?
        platform.finishCreation = { plan = $0; return nil }
        let result = await ViewerAgentLaunch.create(repository: repoPath, name: "feature", branch: "feature",
            existingSource: nil, agent: .init(taskDescription: "Fix the tests."), platform: platform,
            configuredProvider: { .antigravity })
        guard case .created(let path, _) = result else { Issue.record("Expected worktree creation: \(result)"); return }
        #expect(path == repoPath + "/.worktrees/feature")
        let checkout = checkouts.appendingPathComponent("feature")
        try fileManager.createDirectory(at: checkout, withIntermediateDirectories: false)
        let executable = platform.root.appendingPathComponent("agy")
        try "#!/bin/sh\nprintf '%s\\0' \"$PWD\" \"$@\"\n".write(to: executable, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let process = Process()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.currentDirectoryURL = checkout
        let command = try #require(plan?.initialCommand)
        #expect(command.utf8.allSatisfy { $0 >= 0x20 && $0 != 0x7f })
        process.arguments = ["-c", command]
        process.environment = ["PATH": platform.root.path]
        process.standardOutput = stdout
        try process.run()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        #expect(process.terminationStatus == 0)
        let arguments = output.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        #expect(arguments.count == 3)
        #expect(arguments.first == path)
        #expect(arguments.last?.hasPrefix("--prompt-interactive=") == true)
        let settingsFlag = "--settings="
        let settingsArgument = try #require(arguments.first { $0.hasPrefix(settingsFlag) })
        let settings = try JSONDecoder().decode([String: [String]].self,
            from: Data(settingsArgument.dropFirst(settingsFlag.count).utf8))
        #expect(settings == ["trustedWorkspaces": [path]])
    }

    @Test("@spec CHAT-2.62: While the new Chat is on, when Graftty creates a worktree with Claude, its pane shall start Claude in Chat, and other agents shall start as before.",
          arguments: [(TeamHookRuntime.claude, true, true), (.claude, false, false), (.codex, true, false)])
    func aNewWorktreeStartsClaudeInChat(provider: TeamHookRuntime, isOn: Bool, usesChat: Bool) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.chatHelper = isOn ? "/Applications/Graftty.app/Contents/Helpers/graftty" : nil
        var plan: CLIWorktreeCreationPlan?
        platform.finishCreation = { plan = $0; return nil }
        _ = await ViewerAgentLaunch.create(repository: "/repo", name: "chat", branch: "chat", existingSource: nil,
            agent: .init(taskDescription: "Hello"), platform: platform, configuredProvider: { provider })
        #expect(try #require(plan?.initialCommand).contains("internal chat-helper") == usesChat)
    }

    @Test(arguments: [TeamHookRuntime.codex, .claude])
    func pastedImageReachesProviderLaunch(provider: TeamHookRuntime) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let png = try #require(Data(base64Encoded: Self.clipboardPNG))
        var plan: CLIWorktreeCreationPlan?
        platform.finishCreation = { plan = $0; return nil }
        let result = await ViewerAgentLaunch.create(repository: "/repo", name: "images", branch: "images", existingSource: nil,
            agent: .init(promptImages: [png]), platform: platform, configuredProvider: { provider })
        guard case .created(let path, _) = result else { Issue.record("Expected worktree creation: \(result)"); return }
        let agent = try #require(platform.state.worktree(forPath: path)?.agents.first)
        let attachments = try #require(agent.promptImageSet)
        let image = try #require(attachments.files(in: platform.agentPromptDirectory).first)
        #expect(try Data(contentsOf: image) == png)
        #expect(try FileManager.default.attributesOfItem(atPath: image.path)[.posixPermissions] as? Int == 0o600)
        let command = try #require(plan?.initialCommand)
        #expect(command.contains("--image") == (provider == .codex))
        if provider == .codex { #expect(command.contains(image.lastPathComponent)) }
        let promptFile = try #require(WorktreeAgentLaunchCommand.recoveryPromptFiles(in: platform.agentPromptDirectory).first)
        let prompt = try String(contentsOf: promptFile, encoding: .utf8)
        #expect(prompt.contains("Review the attached images."))
        if provider == .claude { #expect(prompt.contains(image.path)) }

        let recovered = try JSONDecoder().decode(ManagedAgent.self, from: JSONEncoder().encode(agent))
        #expect(recovered.promptImageSet == attachments)
        #expect(recovered.summary().promptImageSet == nil)
        var retry = recovered
        retry.launchFailed(reason: "Provider startup failed")
        try retry.retryLaunch()
        #expect(retry.promptImageSet == attachments)

        if provider == .codex {
            let commaDirectory = platform.agentPromptDirectory.appendingPathComponent("prompts,staged")
            let set = try WorktreePromptImageSet.stage([png], in: commaDirectory)
            retry.promptImageSet = set
            let launch = try WorktreeAgentLaunchCommand.prepare(agent: .codex, prompt: retry.initialPrompt,
                exactCommand: nil, managedAgent: retry, promptDirectory: commaDirectory)
            let stagedPrompt = try String(contentsOf: #require(launch.promptFile), encoding: .utf8)
            let imageFile = try #require(set.files(in: commaDirectory).first)
            #expect(launch.command?.contains("--image") == false)
            #expect(stagedPrompt.contains(imageFile.path))
        }
    }

    @Test func failedCreationDiscardsImagesWhenTheTargetWasRemoved() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let png = try #require(Data(base64Encoded: Self.clipboardPNG))
        platform.finishCreation = { [weak platform] plan in
            platform?.state.removeWorktree(atPath: plan.worktreePath)
            return "Git failed before creating the checkout."
        }
        let result = await ViewerAgentLaunch.create(repository: "/repo", name: "failed", branch: "failed",
            existingSource: nil, agent: .init(promptImages: [png]), platform: platform, configuredProvider: { .codex })
        guard case .error(_, let message, _, _) = result else { Issue.record("Expected creation failure"); return }
        #expect(message.contains("Git failed before creating the checkout."))
        let retained = try #require(platform.state.worktree(forPath: "/repo")?.agents.first)
        #expect(retained.promptImageSet == nil)
        let files = try FileManager.default.contentsOfDirectory(atPath: platform.agentPromptDirectory.path)
        #expect(!files.contains(where: { $0.hasSuffix(".images") }))
    }

    @Test("@spec AGENT-6.149: When a paired viewer adds an agent to a worktree with no panes, the application shall launch the requested provider without changing host selection and reuse that launch when the operation is retried.", arguments: [WorktreeState.closed, .running])
    func emptyWorktreeLaunchIsIdempotent(state: WorktreeState) async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.controlCapabilities.insert(.paneAgent)
        platform.state.repos[0].worktrees[0].state = state
        platform.state.repos[0].worktrees[0].splitTree = SplitTree(root: nil)
        platform.state.repos[0].worktrees[0].paneSessions = [:]
        platform.state.selectedWorktreePath = "/different-worktree"
        let id = UUID()
        let first = await ViewerAgentLaunch.add(path: "/repo", provider: "codex", operationID: id, platform: platform)
        let retry = await ViewerAgentLaunch.add(path: "/repo", provider: "codex", operationID: id, platform: platform)
        #expect(first == retry)
        guard case .created(let path, let pane) = first else { Issue.record("Expected launch: \(first)"); return }
        #expect(path == "/repo")
        let agent = try #require(platform.state.worktree(forPath: path)?.agents.first)
        #expect(pane == agent.paneSessionID.map(ZmxLauncher.sessionName(for:)))
        #expect(agent.provider == .codex)
        #expect(platform.platformRequests.count == 1)
        guard case .addPane(let launch) = platform.platformRequests[0] else { Issue.record("Expected pane launch"); return }
        #expect(launch.selectTab == false)
        #expect(platform.state.selectedWorktreePath == "/different-worktree")
    }

    @Test("Viewer launch validates provider and worktree before creating an agent.")
    func invalidLaunchDoesNotMutateState() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.controlCapabilities.insert(.paneAgent)
        for (path, provider) in [("/missing", "codex"), ("/repo", "shell-command")] {
            let response = await ViewerAgentLaunch.add(path: path, provider: provider, operationID: UUID(), platform: platform)
            guard case .error = response else { Issue.record("Expected error: \(response)"); continue }
        }
        #expect(platform.state.repos[0].worktrees[0].agents.isEmpty)
        #expect(platform.platformRequests.isEmpty)
    }

    @Test("Retrying a failed launch reports its failure instead of an attachable session.")
    func retryOfFailedLaunchRemainsFailure() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.controlCapabilities.insert(.paneAgent)
        let operation = UUID()
        var agent = ManagedAgent(name: "Failed", provider: .codex, parent: nil, status: .starting)
        agent.launchOperationID = operation.uuidString
        agent.paneSessionID = PaneSessionID()
        agent.launchFailed(reason: "Provider startup failed")
        platform.state.repos[0].worktrees[0].agents = [agent]

        let response = await ViewerAgentLaunch.add(path: "/repo", provider: "codex", operationID: operation, platform: platform)

        guard case .error = response else { Issue.record("Expected retained launch failure: \(response)"); return }
        #expect(platform.platformRequests.isEmpty)
        #expect(platform.state.repos[0].worktrees[0].agents.count == 1)
    }

    @Test("Viewer creation resolves the host default before creating the worktree.")
    func missingDefaultDoesNotCreateWorktree() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        let response = await ViewerAgentLaunch.create(repository: "/repo", name: "feature", branch: "feature", existingSource: nil,
            platform: platform, configuredProvider: { nil })
        guard case .error(_, let message, _, _) = response else { Issue.record("Expected missing default error"); return }
        #expect(message.contains("default agent"))
        #expect(platform.state.repos[0].worktrees.count == 1)
        #expect(platform.state.repos[0].worktrees[0].agents.isEmpty)
    }
}
