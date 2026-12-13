import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

@MainActor
struct ViewerAgentLaunchTests {
    private static let clipboardPNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"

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
        platform.defaultAgentProvider = provider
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
