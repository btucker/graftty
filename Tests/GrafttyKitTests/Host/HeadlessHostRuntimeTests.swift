#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Testing
@testable import GrafttyKit
import GrafttyProtocol

@MainActor
private final class HostTerminalFake: HostTerminalDriver {
    var live: Set<String> = []
    var starts: [ZmxSpawnConfiguration] = []
    var killed: [String] = []
    var sent: [(session: String, text: String)] = []
    var failStart = false
    var leavesSessionAliveAfterKill = false
    var duringStart: (@MainActor () async throws -> Void)?
    var pids: [String: Int32]?
    func sessions() async throws -> Set<String> { live }
    func sessionInventory() async throws -> ZmxLauncher.SessionInventory? {
        pids.map { ZmxLauncher.SessionInventory(sessions: live, pids: $0) }
    }
    func start(_ configuration: ZmxSpawnConfiguration) async throws {
        if failStart { throw CocoaError(.fileReadUnknown) }
        try await duringStart?()
        starts.append(configuration)
        live.insert(configuration.sessionName)
    }
    func kill(_ session: String) async throws { killed.append(session); if !leavesSessionAliveAfterKill { live.remove(session) } }
    func send(_ text: String, to session: String) async throws { sent.append((session, text)) }
    func show(_ session: String, lines: Int) async throws -> String { "hello" }
    func detachAll() {}
}

private actor HostPluginExecutor: CLIExecutor {
    var commands: [String] = []
    var removedLegacy = false
    let missing: Bool
    let antigravityMissingUnderGNUEnv: Bool
    init(missing: Bool = false, antigravityMissingUnderGNUEnv: Bool = false) {
        self.missing = missing
        self.antigravityMissingUnderGNUEnv = antigravityMissingUnderGNUEnv
    }
    func run(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        commands.append(command)
        if missing { throw CLIError.notFound(command: command) }
        if antigravityMissingUnderGNUEnv, command == "agy" {
            // Model an executor that forwards GNU env's raw exit status.
            throw CLIError.nonZeroExit(command: "/usr/bin/env", exitCode: 127,
                stderr: "/usr/bin/env: 'agy': No such file or directory\n")
        }
        if args.prefix(2) == ["plugin", "remove"] { removedLegacy = true }
        let inventory: String
        if command == "codex" {
            inventory = removedLegacy
                ? #"{"installed":[{"pluginId":"graftty@graftty","installed":true,"enabled":true}]}"#
                : #"{"installed":[{"pluginId":"graftty@graftty","installed":true,"enabled":true},{"pluginId":"graftty-team@graftty","installed":true,"enabled":true}]}"#
        } else if command == "agy" {
            inventory = "[]"
        } else {
            inventory = #"[{"id":"graftty@graftty","scope":"user","enabled":true}]"#
        }
        return CLIOutput(stdout: args.prefix(2) == ["plugin", "list"] ? inventory : "", stderr: "", exitCode: 0)
    }
    func capture(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await run(command: command, args: args, at: directory)
    }
}

private struct HostForgeFetcher: PRFetcher {
    let info: PRInfo

    func fetch(origin: HostingOrigin, branchesOfInterest: Set<String>) async throws -> RepoPRSnapshot {
        #expect(branchesOfInterest.contains("published"))
        return RepoPRSnapshot(prsByBranch: ["published": info])
    }
}

private actor HostDevContainerFake: CLIExecutor {
    let failure: String?
    init(failure: String? = nil) { self.failure = failure }
    var calls: [[String]] = []
    var successfulRestarts = 0
    var containerRunning = true
    private var nextStop: (@Sendable () async throws -> Void)?
    func onNextStop(_ callback: @escaping @Sendable () async throws -> Void) { nextStop = callback }
    private var nextHelp: (@Sendable () async -> Void)?
    func onNextHelp(_ callback: @escaping @Sendable () async -> Void) { nextHelp = callback }
    func run(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        calls.append([command] + args)
        if command == "docker", args.first == "stop" {
            containerRunning = false
            if let callback = nextStop { nextStop = nil; try await callback() }
        }
        if command == "docker", args.first == "start" {
            try Task.checkCancellation()
            successfulRestarts += 1
            containerRunning = true
        }
        if args.contains("--help"), let callback = nextHelp { nextHelp = nil; await callback() }
        if (command == "devcontainer" && !args.contains("--help") && args.first == failure) || (command == "docker" && args.first == "rm" && failure == "cleanup") {
            throw CLIError.nonZeroExit(command: command, exitCode: 1, stderr: "simulated failure")
        }
        let text: String
        if command == "docker" { text = args.first == "inspect" ? String(containerRunning) : args.first == "ps" ? String(repeating: "a", count: 64) : "" }
        else if args.contains("--help") { text = failure == "compatibility" ? "old CLI" : "--mount-git-worktree-common-dir" }
        else if args.first == "read-configuration" { text = #"{"configuration":{"image":"example:test"}}"# }
        else if args.first == "up" { text = #"{"outcome":"success","containerId":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","remoteWorkspaceFolder":"/workspace","remoteUser":"dev"}"# }
        else { text = "" }
        return CLIOutput(stdout: text, stderr: "", exitCode: 0)
    }
    func capture(command: String, args: [String], at directory: String) async throws -> CLIOutput { try await run(command: command, args: args, at: directory) }
}

@Suite(GitFixtureScope()) @MainActor
struct HeadlessHostRuntimeTests {
    @Test("@spec CONTEXT-116: When initial prompts overlap in a worktree, the host shall exclude each launch task from human history and preserve later human input, including when the agents use the same provider.", arguments: [TeamHookRuntime.codex, .claude], [true, false])
    func overlappingManagedLaunchPromptsAreNotHuman(secondProvider: TeamHookRuntime, managedSplit: Bool) async throws {
        let (root, configuration, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await #require(GitFixtureScope.template).initializeEmptyCheckout(at: root)
        let installer = AgentPluginInstaller(grafttyCLIPath: "/test/graftty",
            codexConfigurationURL: root.appendingPathComponent("codex-config.toml"),
            claudeSettingsURL: root.appendingPathComponent("claude-settings.json"))
        let terminal = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: configuration, terminals: terminal, initialState: state,
            agentSetup: HostAgentSetup(configuration: configuration, executor: HostPluginExecutor(), installer: installer))

        let firstTask = "Implement the change"
        let creationID = UUID().uuidString
        let create = NotificationMessage.agent(.init(action: .add, callerWorktree: root.path, name: "feature",
            provider: .codex, prompt: firstTask, operationID: creationID, launchOrigin: .cliAgentAdd))
        guard case .agents(let created) = await runtime.handle(create) else {
            Issue.record("Expected the primary launch")
            return
        }
        let path = try #require(created.first?.worktree)
        let deadline = ContinuousClock.now + .seconds(10)
        while runtime.worktreeCreations.status(operationID: creationID)?.state == .pending && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(runtime.worktreeCreations.status(operationID: creationID)?.state == .ready)

        let secondTask = "Review the change"
        if managedSplit {
            // Both CLI commands for adding an agent to an existing worktree submit this request.
            let add = NotificationMessage.agent(.init(action: .add, callerWorktree: path, name: secondProvider.displayName,
                worktree: path, provider: secondProvider, prompt: secondTask, operationID: UUID().uuidString,
                launchOrigin: .cliAgentAdd))
            guard case .agents(let first) = await runtime.handle(add),
                  case .agents(let retried) = await runtime.handle(add) else {
                Issue.record("Expected the accepted launch and its replay")
                return
            }
            #expect(retried.first?.agent.id == first.first?.agent.id)
        } else {
            let add = NotificationMessage.addPane(path: path, direction: .right, command: nil,
                agentRuntime: secondProvider, agentPrompt: secondTask)
            #expect(await runtime.handle(add) == .ok)
        }

        try #require(terminal.starts.count == 2)
        let promptDirectory = root.appendingPathComponent("agent-launch-prompts")
        let files = try FileManager.default.contentsOfDirectory(at: promptDirectory, includingPropertiesForKeys: nil)
        let staged = try files.filter { $0.pathExtension == "prompt" }.map { try String(contentsOf: $0, encoding: .utf8) }
        let firstPrompt = try #require(staged.first { $0.hasPrefix(firstTask) })
        let secondPrompt = try #require(staged.first { $0.hasPrefix(secondTask) })
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("test-handoff"))
        let firstID = TeamAgentIdentity(runtime: .codex, nativeSessionID: "first").rawValue
        let secondID = TeamAgentIdentity(runtime: secondProvider, nativeSessionID: "second").rawValue
        try handoff.progress(worktree: path, agentID: firstID, runtime: .codex, sessionID: "first",
            userPrompt: firstPrompt, paneSessionName: terminal.starts[0].sessionName, hookEvent: .userPromptSubmit)
        try runtime.consumeAttentionActivities(handoff: handoff)
        #expect(runtime.state.worktree(forPath: path)?.activeTurnInput(for: firstID) == nil)

        // Even an exact copy typed in the first pane belongs to the human.
        try handoff.progress(worktree: path, agentID: firstID, runtime: .codex, sessionID: "first",
            userPrompt: secondPrompt, paneSessionName: terminal.starts[0].sessionName, hookEvent: .userPromptSubmit)
        let secondSession = terminal.starts[1].sessionName
        try handoff.progress(worktree: path, agentID: secondID, runtime: secondProvider, sessionID: "second",
            userPrompt: secondPrompt, paneSessionName: managedSplit ? secondSession : nil, hookEvent: .userPromptSubmit,
            inputPaneSessionName: managedSplit ? nil : secondSession)
        try runtime.consumeAttentionActivities(handoff: handoff)

        let row = try #require(runtime.state.worktree(forPath: path))
        #expect(row.history?.inputs.map(\.agentID) == [firstID])
        #expect(row.activeTurnInput(for: firstID)?.text.contains(secondTask) == true)
        #expect(row.activeTurnInput(for: secondID) == nil)
    }

    @Test("Headless SSH pane resolution shares the worktree’s explicit controller")
    func headlessControllerSpansSessions() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let store = SessionDisplayOwnershipStore()
        runtime.displayOwnershipStore = store
        let first = try await runtime.openWorktree(root.path)
        _ = try runtime.sessionConfiguration(first)
        _ = store.attachClient(sessionName: first, clientID: .init("phone"), kind: .ios,
                               role: .interactive, visible: true, grid: .daemonFallback, identity: "phone")
        _ = store.claimOwner(sessionName: first, clientID: .init("phone"), kind: .ios, grid: .daemonFallback)
        let second = try await runtime.splitPane(target: first, direction: .right)
        _ = try runtime.sessionConfiguration(second)
        let tablet = store.attachClient(sessionName: second, clientID: .init("tablet"), kind: .ios,
                                        role: .interactive, visible: true, grid: .daemonFallback, identity: "tablet")
        #expect(tablet.isOwnerless)
    }

    @Test("@spec ZMX-9.13: When the headless host starts a new pane from a session with an attached display owner, the application shall give the new zmx shell that owner's grid before startup.")
    func newHeadlessPaneInheritsControllingGrid() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminal = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminal, initialState: state)
        let store = SessionDisplayOwnershipStore()
        runtime.displayOwnershipStore = store
        let first = try await runtime.openWorktree(root.path)
        _ = store.attachClient(sessionName: first, clientID: .init("ipad"), kind: .ios,
            role: .interactive, visible: true, grid: try DisplayGrid(cols: 117, rows: 43))
        _ = try await runtime.splitPane(target: first, direction: .right)
        #expect(terminal.starts.last?.initialWindowSize?.cols == 117)
        #expect(terminal.starts.last?.initialWindowSize?.rows == 43)
    }
    @Test("Paired creation starts the selected primary provider with its exact initial task", arguments: [TeamHookRuntime.codex, .claude])
    func pairedCreationPreservesSelectedAgentTask(provider: TeamHookRuntime) async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await #require(GitFixtureScope.template).initializeEmptyCheckout(at: root)
        let installer = AgentPluginInstaller(grafttyCLIPath: "/test/graftty",
            codexConfigurationURL: root.appendingPathComponent("codex-config.toml"),
            claudeSettingsURL: root.appendingPathComponent("claude-settings.json"))
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, initialState: state,
            agentSetup: HostAgentSetup(configuration: config, executor: HostPluginExecutor(), installer: installer))
        let prompt = "Fix the tests.\nKeep $(literal syntax).\n"
        let request = WorktreeManagementRequest.create(repositoryID: root.path, worktreeName: "feature",
            branchName: "feature", existingSource: nil, agent: .init(provider: provider.rawValue, taskDescription: prompt))
        let wireRequest = try JSONDecoder().decode(WorktreeManagementRequest.self, from: JSONEncoder().encode(request))
        guard case .created(let path, let session) = await runtime.manage(wireRequest) else {
            Issue.record("Expected managed worktree creation"); return
        }
        let worktree = try #require(runtime.state.worktree(forPath: path))
        let agent = try #require(worktree.agents.first)
        #expect(agent.provider == provider)
        #expect(agent.initialPrompt == prompt)
        #expect(agent.isPrimary == true)
        #expect(worktree.agents.count == 1)
        #expect(terminals.starts.count == 1)
        #expect(terminals.starts.first?.sessionName == session)
    }

    @Test("@spec AGENT-6.155: When a mobile client creates a pane and a provider starts there, the host shall treat the observed additional session as ongoing without bounded finish instructions or parent cleanup eligibility.")
    func mobileCreatedPaneDoesNotBecomeABoundedAssignment() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminal = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminal, initialState: state)
        let first = try await runtime.openWorktree(root.path)
        _ = try await AgentControl.sessionContext(path: root.path, agentID: "codex-123456789abc",
            paneSessionName: first, provider: .codex, platform: runtime.controlPlatform)
        let response = await runtime.control(.split(target: first, direction: .right))
        guard case .splitCreated(let second) = response else { Issue.record("Expected mobile pane creation"); return }
        let context = try await AgentControl.sessionContext(path: root.path, agentID: "codex-abcdef123456",
            paneSessionName: second, provider: .codex, platform: runtime.controlPlatform)
        let agent = try #require(runtime.state.worktree(forPath: root.path)?.agents.last)
        #expect(agent.isPrimary == false)
        #expect(agent.launchOrigin == .observedSession)
        #expect(!agent.isBoundedAssignment)
        #expect(!context.contains("graftty agent finish"))
        #expect(context.contains("Keep this session open"))
        terminal.live.remove(second)
        let starts = terminal.starts.count
        try await runtime.restore()
        let restored = try #require(runtime.state.worktree(forPath: root.path)?.agents.last)
        #expect(restored.paneSlotID == agent.paneSlotID)
        #expect(restored.completion?.outcome == .interrupted)
        #expect(!restored.requiresAcknowledgment)
        #expect(terminal.starts.count == starts)
    }

    @Test("@spec IOS-9.19: When mobile worktree creation selects an existing branch, the application shall preserve its local or remote-only source and resolve an automatic source on the owning host before starting the default agent.", arguments: [TeamHookRuntime.codex, .claude], [RemoteRepositoryInfo.Branch.Source.local, .remoteOnly, .automatic])
    func viewerCreationStartsDefaultAgent(provider: TeamHookRuntime, source: RemoteRepositoryInfo.Branch.Source) async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await #require(GitFixtureScope.template).initializeEmptyCheckout(at: root)
        if source == .local {
            _ = try await GitRunner.run(args: ["branch", "feature"], at: root.path)
        } else {
            _ = try await GitRunner.run(args: ["config", "remote.origin.url", root.path], at: root.path)
            _ = try await GitRunner.run(args: ["config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*"], at: root.path)
            _ = try await GitRunner.run(args: ["update-ref", "refs/remotes/origin/feature", "HEAD"], at: root.path)
        }
        let installer = AgentPluginInstaller(grafttyCLIPath: "/test/graftty",
            codexConfigurationURL: root.appendingPathComponent("codex-config.toml"),
            claudeSettingsURL: root.appendingPathComponent("claude-settings.json"))
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, initialState: state,
            agentSetup: HostAgentSetup(configuration: config, executor: HostPluginExecutor(), installer: installer))

        let response = await ViewerAgentLaunch.create(repository: root.path, name: "feature", branch: "feature", existingSource: source,
            platform: runtime.controlPlatform, configuredProvider: { provider })

        guard case .created(let path, let session) = response else { Issue.record("Expected default agent: \(response)"); return }
        let worktree = try #require(runtime.state.worktree(forPath: path))
        let agent = try #require(worktree.agents.first)
        #expect(worktree.agents.count == 1)
        #expect(agent.provider == provider)
        #expect(agent.isPrimary == true)
        #expect(agent.launchOrigin == .userInterface)
        #expect(!agent.isBoundedAssignment)
        #expect(!agent.launchPrompt(nil).contains("graftty agent finish"))
        #expect(worktree.splitTree.allLeaves == agent.paneSlotID.map { [$0] })
        #expect(agent.paneSlotID.flatMap { worktree.paneSessions[$0] }.map(runtime.launcher.sessionName(for:)) == session)
        #expect(terminals.starts.count == 1)
        #expect(terminals.starts.first?.sessionName == session)
        if source != .local {
            let upstream = try await GitRunner.run(args: ["rev-parse", "--abbrev-ref", "feature@{upstream}"], at: root.path)
            #expect(upstream.trimmingCharacters(in: .whitespacesAndNewlines) == "origin/feature")
        }
    }

    @Test("A paired viewer can terminate and retry the last agent without disturbing another terminal", arguments: [false, true])
    func terminateFromViewer(withSibling: Bool) async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, initialState: state)
        let session = try await runtime.openWorktree(root.path)
        let sibling = withSibling ? try await runtime.splitPane(target: session, direction: .right) : nil
        func tree() -> WorktreeEntry { runtime.state.repos[0].worktrees[0] }
        let slot = try #require(tree().paneSlot(forSessionName: session))
        var agent = ManagedAgent(name: "Worker", provider: .codex, parent: nil, status: .waiting)
        agent.paneSlotID = slot
        agent.paneSessionID = tree().paneSessions[slot]
        agent.providerSessionID = "saved"
        runtime.state.repos[0].worktrees[0].agents = [agent]
        let stop = try #require(tree().sidebarAction(for: agent))
        func send(_ action: AgentConversationAction) async -> WorktreeManagementResponse {
            await runtime.manage(.agentConversation(worktreeID: root.path, agentID: agent.id, action: action))
        }
        let key = "codex:session:saved"
        let question = Attention(text: "Continue?", timestamp: Date(), source: .agentStop, providerSessionKey: key)
        runtime.state.repos[0].worktrees[0].paneAttention[slot] = question
        runtime.state.repos[0].worktrees[0].attention = question
        let other = SidebarAgentStop(agentName: "Other", stoppedAt: Date(),
            recap: .init(title: "Other", completed: "Ready", next: "Review", need: "Approve?"),
            paneSlotID: PaneSlotID().id.uuidString, providerSessionKey: "codex:session:other")
        runtime.state.repos[0].worktrees[0].unseenAgentStop = other
        terminals.leavesSessionAliveAfterKill = true
        guard case .error = await send(stop) else { Issue.record("Teardown should fail"); return }
        #expect(tree().paneAttention[slot] == question)
        #expect(tree().agents.first?.completion == nil)
        terminals.leavesSessionAliveAfterKill = false
        guard case .agentConversation = await send(stop) else { Issue.record("Termination refused"); return }
        #expect(tree().state == (withSibling ? .running : .closed))
        #expect(tree().paneAttention[slot] == nil)
        #expect(tree().attention == nil)
        #expect(tree().unseenAgentStop == other)
        #expect(terminals.live == Set([sibling].compactMap { $0 }))
        #expect(terminals.killed == [session, session])
        let finished = try #require(runtime.snapshot().first?.agents?.first)
        #expect(finished.presentationSessionName == session)
        #expect(finished.isCompleted)
        let restart = try #require(finished.sidebarAction)
        terminals.failStart = true
        guard case .error = await send(restart) else { Issue.record("Launch should fail"); return }
        terminals.failStart = false
        guard case .agentConversation(let detail) = await send(restart) else { Issue.record("Retry refused"); return }
        #expect(detail.restartedSession == session)
        #expect(tree().agents.first?.resumingSessionID == "saved")
        #expect(terminals.live == Set([session, sibling].compactMap { $0 }))
    }

    /// The request returns before its outbox pass runs, and the pass reads the host through an unowned reference.
    @Test func agentRequestKeepsTheHostAliveUntilItsBackgroundPassEnds() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        weak var released: HeadlessHostRuntime?
        func list() async throws {
            let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
            released = runtime
            guard case .agents = await AgentControl.handle(.init(action: .list, callerWorktree: root.path),
                                                          platform: runtime.controlPlatform) else {
                Issue.record("List refused")
                return
            }
        }
        try await list()
        #expect(released != nil)
        for _ in 0..<500 where released != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(released == nil)
    }

    @Test("The remote add-agent request opens an empty worktree and returns its actual live session.")
    func viewerAddsFirstAgentInEmptyWorktree() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, initialState: state)
        let request = WorktreeManagementRequest.addAgent(worktreeID: root.path, provider: "codex", operationID: UUID())
        let response = await runtime.manage(request)
        #expect(await runtime.manage(request) == response)
        guard case .created(let path, let session) = response else { Issue.record("Expected agent: \(response)"); return }
        let worktree = try #require(runtime.state.worktree(forPath: path))
        #expect(worktree.agents.count == 1)
        #expect(worktree.splitTree.allLeaves.count == 1)
        #expect(terminals.live == [session])
        #expect(terminals.starts.count == 1)
    }

    @Test("@spec AGENT-6.129: When a headless host launches a background agent, the application shall start its provider without changing the selected worktree, focused pane, or selected tab; an explicit tab selection shall focus the new agent.", arguments: [false, true], [false, true])
    func managedLaunchPreservesFocusUnlessSelected(select: Bool, fromAgent: Bool) async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, initialState: state)
        _ = try await runtime.openWorktree(root.path)
        let previous = try #require(runtime.state.worktree(forPath: root.path)?.focusedPaneSlotID)
        runtime.state.selectedWorktreePath = "/other-worktree"
        if fromAgent {
            var parent = ManagedAgent(name: "Parent", provider: .codex, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: false)
            parent.paneSlotID = previous
            runtime.state.repos[0].worktrees[0].agents.append(parent)
        }
        runtime.state.repos[0].worktrees[0].ensureWorkspaceLayout()
        runtime.state.repos[0].worktrees[0].workspaceLayout?.select(previous)
        let before = try #require(runtime.state.repos[0].worktrees[0].workspaceLayout)
        let response = await runtime.handle(.agent(.init(action: .add, callerWorktree: root.path,
            name: "Reviewer", worktree: root.path, provider: .codex, selectTab: select)))
        guard case .agents(let records) = response else { Issue.record("Expected launch: \(response)"); return }
        let slot = try #require(records.first?.agent.paneSlotID)
        runtime.state.repos[0].worktrees[0].ensureWorkspaceLayout()
        let worktree = try #require(runtime.state.worktree(forPath: root.path))
        #expect(terminals.starts.count == 2)
        #expect(worktree.focusedPaneSlotID == (select ? slot : previous))
        #expect(runtime.state.selectedWorktreePath == (select ? root.path : "/other-worktree"))
        let after = try #require(worktree.workspaceLayout)
        if select { #expect(after.group(containing: slot)?.selected == slot) }
        else {
            for group in before.groups { #expect(after.group(containing: group.selected)?.selected == group.selected) }
            #expect(after.selectedTerminal == before.selectedTerminal)
            #expect(after.drawerVisible == before.drawerVisible)
        }
    }

    @Test("@spec AGENT-6.112: When an ordinary headless pane close targets a managed agent, the application shall preserve its transcript and interrupted outcome and reject teardown while its children require acknowledgment.")
    func ordinaryManagedCloseUsesSharedTransition() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminal = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminal, initialState: state)
        let name = try await runtime.openWorktree(root.path)
        let slot = try #require(runtime.state.worktree(forPath: root.path)?.splitTree.allLeaves.first)
        var parent = ManagedAgent(name: "Parent", provider: .codex, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: false)
        parent.paneSlotID = slot
        var child = ManagedAgent(name: "Child", provider: .codex,
            parent: TeamInboxEndpoint(member: "Parent", worktree: root.path, runtime: "codex", agentID: "codex-123456789abc"), launchOrigin: .cliAgentAdd, isPrimary: false)
        child.parentManagedAgentID = parent.id
        runtime.state.repos[0].worktrees[0].agents = [parent, child]
        await #expect(throws: (any Error).self) { try await runtime.closePane(target: name) }
        #expect(terminal.killed.isEmpty)
        #expect(runtime.state.repos[0].worktrees[0].agents[0].completion == nil)
        runtime.state.repos[0].worktrees[0].agents.removeLast()
        try await runtime.closePane(target: name)
        let closed = runtime.state.repos[0].worktrees[0].agents[0]
        #expect(closed.status == .interrupted)
        #expect(closed.completion?.outcome == .interrupted)
        #expect(closed.transcript == nil)
        #expect(try runtime.controlPlatform.agentArchives.read(#require(closed.transcriptArchive)) == "hello")
        #expect(!terminal.live.contains(name))
    }
    @Test("@spec AGENT-6.107: While a headless host is shutting down, the application shall reject managed launches in existing worktrees and retain the failed outcome without starting another session.")
    func shutdownRejectsManagedPaneLaunch() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminal = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminal, initialState: state)
        _ = try await runtime.openWorktree(root.path)
        let starts = terminal.starts.count
        runtime.isShuttingDown = true
        let response = await runtime.handle(.agent(.init(action: .add, callerWorktree: root.path,
            name: "Late child", worktree: root.path, provider: .codex)))
        guard case .error = response else { Issue.record("Shutdown accepted a managed launch"); return }
        #expect(terminal.starts.count == starts)
        #expect(runtime.state.repos[0].worktrees[0].agents.first?.status == .failed)
        #expect(runtime.state.repos[0].worktrees[0].agents.first?.paneSlotID == nil)
    }
    @Test("@spec AGENT-6.100: When a reserved managed session is absent after host restart, the application shall retain an interrupted outcome instead of silently relaunching an ordinary shell as that agent.")
    func missingManagedSessionIsInterruptedOnRestore() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminal = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminal, initialState: state)
        let name = try await runtime.openWorktree(root.path)
        let slot = try #require(runtime.state.worktree(forPath: root.path)?.splitTree.allLeaves.first)
        var agent = ManagedAgent(name: "Child", provider: .codex, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: false)
        agent.paneSlotID = slot
        runtime.state.repos[0].worktrees[0].agents = [agent]
        terminal.live.remove(name)
        let starts = terminal.starts.count
        try await runtime.restore()
        #expect(terminal.starts.count == starts)
        #expect(runtime.state.repos[0].worktrees[0].agents[0].status == .interrupted)
        #expect(runtime.state.repos[0].worktrees[0].agents[0].paneSlotID == nil)
    }
    @Test func ongoingConversationRestartsWhenItsSessionIsAbsentOnRestore() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminal = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminal, initialState: state)
        let name = try await runtime.openWorktree(root.path)
        let slot = try #require(runtime.state.worktree(forPath: root.path)?.splitTree.allLeaves.first)
        var agent = ManagedAgent(name: "Primary", provider: .codex, parent: nil, launchOrigin: .userInterface, isPrimary: true)
        agent.paneSlotID = slot
        agent.providerSessionID = "saved-conversation"
        runtime.state.repos[0].worktrees[0].agents = [agent]
        terminal.live.remove(name)
        let starts = terminal.starts.count
        try await runtime.restore()
        #expect(runtime.state.repos[0].worktrees[0].agents.first?.status == .interrupted)
        await runtime.resumeHostStoppedConversations()
        let restarted = try #require(runtime.state.repos[0].worktrees[0].agents.first)
        #expect(restarted.results.map(\.result) == ["Terminal process was absent after restart"])
        #expect(restarted.completion == nil)
        #expect(restarted.assignmentID != agent.assignmentID)
        #expect(terminal.starts.count == starts + 1)
    }
    @Test("@spec AGENT-6.158: If a host is draining when it starts, then the application shall leave conversations ended by a shutdown interrupted rather than restart them.")
    func drainingHostLeavesEndedConversationsInterrupted() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminal = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminal, initialState: state)
        let name = try await runtime.openWorktree(root.path)
        let slot = try #require(runtime.state.worktree(forPath: root.path)?.splitTree.allLeaves.first)
        var agent = ManagedAgent(name: "Primary", provider: .codex, parent: nil, launchOrigin: .userInterface, isPrimary: true)
        agent.paneSlotID = slot
        agent.providerSessionID = "saved-conversation"
        runtime.state.repos[0].worktrees[0].agents = [agent]
        try runtime.beginDrain(.init(provider: "test-cloud", eventID: "notice", action: .terminate, deadline: Date().addingTimeInterval(120)))
        terminal.live.remove(name)
        let starts = terminal.starts.count
        try await runtime.restore()
        await runtime.resumeHostStoppedConversations()
        let retained = try #require(runtime.state.repos[0].worktrees[0].agents.first)
        #expect(retained.status == .interrupted)
        #expect(retained.paneSlotID == slot)
        #expect(retained.assignmentID == agent.assignmentID)
        #expect(terminal.starts.count == starts)
    }
    @Test("@spec AGENT-6.94: When a provider sends its first session hook during headless startup, the application shall already expose its exact reserved session binding.")
    func managedBindingExistsDuringStart() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminal = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminal, initialState: state)
        _ = try await runtime.openWorktree(root.path)
        terminal.duringStart = {
            let tree = try #require(runtime.state.worktree(forPath: root.path))
            let agent = try #require(tree.agents.first)
            let slot = try #require(agent.paneSlotID)
            let session = try #require(tree.paneSessions[slot])
            #expect(session == agent.paneSessionID)
            _ = try await AgentControl.sessionContext(path: root.path, agentID: "codex-123456789abc",
                paneSessionName: runtime.launcher.sessionName(for: session), provider: .codex, platform: runtime.controlPlatform)
        }
        let response = await runtime.handle(.agent(.init(action: .add, callerWorktree: root.path,
            name: "Child", worktree: root.path, provider: .codex)))
        guard case .agents = response else { Issue.record("Launch failed: \(response)"); return }
        #expect(runtime.state.worktree(forPath: root.path)?.agents.first?.nativeAgentID == "codex-123456789abc")
    }

    @Test("@spec AGENT-6.95: If reserved headless startup fails and rollback cannot end the session, then the application shall retain its exact binding and a failed outcome for parent cleanup.")
    func failedRollbackRetainsLiveBinding() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminal = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminal, initialState: state)
        _ = try await runtime.openWorktree(root.path)
        terminal.leavesSessionAliveAfterKill = true
        terminal.duringStart = {
            let tree = try #require(runtime.state.worktree(forPath: root.path))
            let agent = try #require(tree.agents.first)
            let session = try #require(agent.paneSessionID)
            terminal.live.insert(runtime.launcher.sessionName(for: session))
            throw CocoaError(.fileWriteUnknown)
        }
        _ = await runtime.handle(.agent(.init(action: .add, callerWorktree: root.path,
            name: "Child", worktree: root.path, provider: .codex)))
        let tree = try #require(runtime.state.worktree(forPath: root.path))
        let child = try #require(tree.agents.first)
        #expect(child.status == .failed)
        #expect(child.completion?.outcome == .failed)
        #expect(child.paneSlotID != nil)
        #expect(child.paneSlotID.flatMap { tree.paneSessions[$0] } == child.paneSessionID)
    }
    @Test("@spec PREVIEW-1.30: When a tracked pane on a headless runner requests a file preview, the runner shall publish the ordered collection for paired clients to list and read in that worktree and address automatic delivery to its mobile owner.", arguments: [true, false])
    func headlessPreviewRoundTrip(mobileOwner: Bool) async throws {
        let (root, _, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = HostConfiguration(stateDirectory: root.appendingPathComponent("private-state"),
            runtimeDirectory: root.appendingPathComponent("run"), zmxExecutable: URL(fileURLWithPath: "/bin/true"))
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let session = try await runtime.openWorktree(root.path)
        let owners = SessionDisplayOwnershipStore()
        runtime.displayOwnershipStore = owners
        if mobileOwner {
            _ = owners.attachClient(sessionName: session, clientID: .init("ssh-phone-\(UUID().uuidString)"), kind: .ios,
                role: .interactive, visible: true, grid: try DisplayGrid(cols: 80, rows: 24))
        }
        let urls = ["diagram.html", "notes.txt"].map { root.appendingPathComponent($0) }
        for url in urls { try Data(url.lastPathComponent.utf8).write(to: url) }
        let request = NotificationMessage.previewFiles(path: "", targets: urls.map(\.path), paneSessionName: session)
        try #require(await runtime.handle(request) == .ok)
        guard case .openResource(.offers(let offers)) = await runtime.manage(.openResource(worktreeID: root.path, request: .list)) else {
            Issue.record("Paired client could not list the published files")
            return
        }
        #expect(offers.map(\.filename) == urls.map(\.lastPathComponent))
        let firstOffer = try #require(offers.first)
        let other = RemoteMacConnectionSummary.ID(deviceID: .generate(), fingerprint: try .init(rawBytes: Data(repeating: 1, count: 32)))
        await PairedHostRequest.$identity.withValue(other) {
            let listing = await runtime.manage(.openResource(worktreeID: root.path, request: .list))
            #expect(listing == .openResource(.offers(mobileOwner ? [] : offers)))
            let read = await runtime.manage(.openResource(worktreeID: root.path, request: .read(id: firstOffer.id, offset: 0)))
            if mobileOwner {
                guard case .error = read else { Issue.record("A different peer could download the addressed preview"); return }
            } else {
                #expect(read == .openResource(.chunk(Data(firstOffer.filename.utf8))))
            }
        }
        let group = try #require(offers.first?.previewGroupID)
        for offer in offers {
            #expect(offer.previewGroupID == group)
            #expect(offer.paneSessionName == session)
            #expect(offer.previewOwnerDeviceID?.value == (mobileOwner ? "phone" : nil))
            let read = RemoteOpenRequest.read(id: offer.id, offset: 0)
            #expect(await runtime.manage(.openResource(worktreeID: root.path, request: read)) == .openResource(.chunk(Data(offer.filename.utf8))))
            guard case .error = await runtime.manage(.openResource(worktreeID: "/unknown", request: read)) else {
                Issue.record("A different worktree could download the file")
                return
            }
        }
        let privateFile = config.stateDirectory.appendingPathComponent("private.txt")
        try Data("private".utf8).write(to: privateFile)
        guard case .error = await runtime.handle(.previewFiles(path: root.path, targets: [privateFile.path], paneSessionName: session)) else {
            Issue.record("The host published its private state")
            return
        }
        try Data("updated".utf8).write(to: urls[0], options: .atomic)
        let deadline = ContinuousClock.now + .seconds(8)
        var revised: [RemoteOpenOffer] = []
        while ContinuousClock.now < deadline {
            if case .openResource(.offers(let latest)) = await runtime.manage(.openResource(worktreeID: root.path, request: .list)),
               latest.first?.contentRevision == 1 {
                revised = latest
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(revised.map(\.id) == offers.map(\.id))
        let first = try #require(revised.first)
        let restored = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake())
        #expect(await restored.manage(.openResource(worktreeID: root.path, request: .read(id: first.id, offset: 0)))
            == .openResource(.chunk(Data("updated".utf8))))
        guard case .error = await runtime.handle(.previewFiles(path: root.path, targets: urls.map(\.path), paneSessionName: "unknown")) else {
            Issue.record("The host accepted an unknown pane")
            return
        }
    }

    @Test("Removing a runner catalog revokes a queued publication even when the same worktree path is registered.")
    func headlessPreviewCannotRepublishRemovedCatalog() async throws {
        let (root, _, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let config = HostConfiguration(stateDirectory: root.appendingPathComponent("private-state"),
            runtimeDirectory: root.appendingPathComponent("run"), zmxExecutable: URL(fileURLWithPath: "/bin/true"))
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let session = try await runtime.openWorktree(root.path)
        let pane = try #require(runtime.state.worktree(forPath: root.path)?.focusedPaneSlotID)
        let file = root.appendingPathComponent("queued.txt")
        try Data("queued".utf8).write(to: file)

        let (release, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let prior = Task<ResponseMessage, Never> {
            for await _ in release { break }
            return .ok
        }
        runtime.previewPublications[pane] = prior
        let request = Task { await runtime.handle(.previewFiles(path: "", targets: [file.path], paneSessionName: session)) }
        let deadline = ContinuousClock.now + .seconds(5)
        while runtime.previewPublications[pane] == prior && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(runtime.previewPublications[pane] != prior)
        await runtime.previewStore.worktreeRemoved(root.path)
        continuation.finish()
        #expect(await request.value == .error(RemoteOpenStore.Failure.superseded.localizedDescription))
        #expect(await runtime.previewStore.list(worktree: root.path).isEmpty)
    }

    private func fixture() throws -> (URL, HostConfiguration, AppState) {
        let rawRoot = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent("gh-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: rawRoot, withIntermediateDirectories: true)
        let root = URL(fileURLWithPath: CanonicalPath.canonicalize(rawRoot.path), isDirectory: true)
        let configuration = HostConfiguration(stateDirectory: root, runtimeDirectory: root.appendingPathComponent("run"), zmxExecutable: URL(fileURLWithPath: "/bin/true"))
        let state = AppState(repos: [RepoEntry(path: root.path, displayName: "project", worktrees: [WorktreeEntry(path: root.path, branch: "main")])])
        return (root, configuration, state)
    }

    @Test("@spec AGENT-3.67: When a pane send on a headless host targets a pane with a recorded open prompt, the host shall refuse it and type nothing.")
    func sendPaneRefusesAPaneWithAnOpenPrompt() async throws {
        let (root, configuration, initialState) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: configuration, terminals: terminals, initialState: initialState)
        _ = try await runtime.openWorktree(root.path)
        let slot = try #require(runtime.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        func send() async -> ResponseMessage {
            await runtime.handle(.sendPane(path: root.path, index: 1, text: "1", pressEnter: true))
        }

        runtime.state.repos[0].worktrees[0].setAttention(
            Attention(text: "Claude needs permission", timestamp: Date(), source: .agentStop,
                      providerSessionKey: "claude:session"), pane: slot)
        let refusal = ResponseMessage.error("The agent in this pane is waiting for an answer. Answer it in Graftty.")
        #expect(await send() == refusal)
        runtime.state.repos[0].worktrees[0].acknowledgeAttention()
        #expect(await send() == refusal)
        #expect(terminals.sent.isEmpty)

        runtime.state.repos[0].worktrees[0].clearAgentStopAttention(providerSessionKey: "claude:session")
        #expect(await send() == .ok)
        #expect(terminals.sent.map(\.text) == ["1\r"])
    }

    @Test func sendPaneRefusesAPaneWhosePromptIsStillInTheHandoff() async throws {
        let (root, configuration, initialState) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: configuration, terminals: terminals, initialState: initialState)
        let session = try await runtime.openWorktree(root.path)
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        runtime.startMaintenance(handoff: handoff)
        // Its periodic pass would apply the file before the send does.
        runtime.maintenance?.stop()
        try handoff.prompt(TeamHookRequest(
            callerWorktree: root.path, runtime: .claude, event: .permissionRequest, sessionID: "session",
            paneSessionName: session, subagentID: "child", subagentAttentionReason: .permission))

        let response = await runtime.handle(.sendPane(path: root.path, index: 1, text: "1", pressEnter: true))

        #expect(response == .error("The agent in this pane is waiting for an answer. Answer it in Graftty."))
        #expect(terminals.sent.isEmpty)
    }

    @Test("@spec AGENT-3.81: If a waiting agent event file cannot be read when a pane send arrives, then the application shall type nothing and name the file to repair or remove, and shall send again once that file is readable or removed.",
          arguments: [true, false])
    func sendPaneNamesAnUnreadableEventFile(repairs: Bool) async throws {
        let (root, configuration, initialState) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: configuration, terminals: terminals, initialState: initialState)
        _ = try await runtime.openWorktree(root.path)
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        runtime.startMaintenance(handoff: handoff)
        runtime.maintenance?.stop()
        try handoff.ensureDirectory()
        // Opening a socket as a file fails with an error that leaves it in place.
        let file = handoff.rootDirectory.appendingPathComponent("subagent-x.json")
        let socket = try LocalIPC.makeUnixListener(path: file.path, backlog: 1)
        defer { close(socket) }
        func send() async -> ResponseMessage {
            await runtime.handle(.sendPane(path: root.path, index: 1, text: "ls", pressEnter: true))
        }

        #expect(await send() == .error("""
            Could not check whether the agent in this pane is waiting for an answer, because Graftty cannot read \(file.path). \
            Make that file readable or remove it, then try again.
            """))
        #expect(terminals.sent.isEmpty)

        try FileManager.default.removeItem(at: file)
        if repairs {
            let readable = try handoff.prompt(TeamHookRequest(
                callerWorktree: root.path, runtime: .claude, event: .permissionRequest, sessionID: "session",
                paneSessionName: "another-pane", subagentID: "child"))
            try FileManager.default.moveItem(at: readable, to: file)
        }
        #expect(await send() == .ok)
        #expect(terminals.sent.map(\.text) == ["ls\r"])
    }

    @Test func sendPaneNamesAnUnusableEventFolder() async throws {
        let (root, configuration, initialState) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: configuration, terminals: terminals, initialState: initialState)
        _ = try await runtime.openWorktree(root.path)
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        runtime.startMaintenance(handoff: handoff)
        runtime.maintenance?.stop()
        try handoff.ensureDirectory()
        func send(folderMode: Int) async throws -> ResponseMessage {
            try FileManager.default.setAttributes([.posixPermissions: folderMode], ofItemAtPath: handoff.rootDirectory.path)
            return await runtime.handle(.sendPane(path: root.path, index: 1, text: "ls", pressEnter: true))
        }

        #expect(try await send(folderMode: 0o755) == .error("""
            Could not check whether the agent in this pane is waiting for an answer, because Graftty cannot use the folder \
            \(handoff.rootDirectory.path). Make it a folder that only you can open, then try again.
            """))
        #expect(terminals.sent.isEmpty)
        #expect(try await send(folderMode: 0o700) == .ok)
        #expect(terminals.sent.map(\.text) == ["ls\r"])
    }

    @Test("@spec AGENT-3.82: If the application read and applied every waiting agent event but could not save its state, then it shall still check a pane send against the recorded prompts, and shall type the text when none is open.",
          arguments: [false, true])
    func sendPaneContinuesWhenOnlyTheSaveFails(hasPrompt: Bool) async throws {
        let (root, configuration, initialState) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: configuration, terminals: terminals, initialState: initialState)
        let session = try await runtime.openWorktree(root.path)
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        runtime.startMaintenance(handoff: handoff)
        runtime.maintenance?.stop()
        let start = Date()
        try handoff.progress(worktree: root.path, agentID: nil, runtime: .claude, sessionID: "session", progressedAt: start)
        if hasPrompt {
            try handoff.prompt(TeamHookRequest(
                callerWorktree: root.path, runtime: .claude, event: .permissionRequest, sessionID: "session",
                paneSessionName: session, attentionReason: .permission, toolCall: "asked"), at: start.addingTimeInterval(1))
        }
        let file = root.appendingPathComponent("state.json")
        let backup = root.appendingPathComponent("saved-state.json")
        try FileManager.default.moveItem(at: file, to: backup)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        func send() async -> ResponseMessage {
            await runtime.handle(.sendPane(path: root.path, index: 1, text: "ls", pressEnter: true))
        }
        let expected = hasPrompt
            ? ResponseMessage.error("The agent in this pane is waiting for an answer. Answer it in Graftty.") : .ok

        #expect(await send() == expected)
        #expect(await send() == expected)
        #expect(terminals.sent.count == (hasPrompt ? 0 : 2))
        #expect(handoff.hasPendingEventFiles())
        #expect(await runtime.controlPlatform.drainAttentionHandoff() == false)

        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: backup, to: file)
        #expect(await runtime.controlPlatform.drainAttentionHandoff())
        #expect(!handoff.hasPendingEventFiles())
        let slot = try #require(runtime.state.worktree(forPath: root.path)?.paneSlot(forSessionName: session))
        #expect(try AppState.load(from: root).worktree(forPath: root.path)?.promptOwnsInput(in: slot) == hasPrompt)
    }

    /// Its file waits for a retry of the save, and no event says that the prompt ended.
    @Test func sendPaneContinuesOnceAnUnsavedPromptEnds() async throws {
        let (root, configuration, initialState) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: configuration, terminals: terminals, initialState: initialState)
        let session = try await runtime.openWorktree(root.path)
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        runtime.startMaintenance(handoff: handoff)
        runtime.maintenance?.stop()
        try handoff.prompt(TeamHookRequest(
            callerWorktree: root.path, runtime: .claude, event: .permissionRequest, sessionID: "session",
            paneSessionName: session, attentionReason: .permission, toolCall: "asked"))
        let file = root.appendingPathComponent("state.json")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        func send() async -> ResponseMessage {
            await runtime.handle(.sendPane(path: root.path, index: 1, text: "ls", pressEnter: true))
        }

        #expect(await send() == .error("The agent in this pane is waiting for an answer. Answer it in Graftty."))
        let exits = runtime.state.openPromptSessionKeys.map { ($0, AgentPromptObservation.processEnded(at: Date())) }
        let ended = runtime.state.endPrompts(observed: Dictionary(uniqueKeysWithValues: exits))
        #expect(ended)

        #expect(await send() == .ok)
        #expect(terminals.sent.map(\.text) == ["ls\r"])
        try FileManager.default.removeItem(at: file)
        #expect(await runtime.controlPlatform.drainAttentionHandoff())
        #expect(!handoff.hasPendingEventFiles())
    }

    @Test("@spec AGENT-3.83: When a pane send targets a pane with a running Codex app server, the application shall first read that server's prompts, and shall type nothing while the reading is incomplete.")
    func sendPaneNeedsACompleteCodexReading() async throws {
        let (root, configuration, initialState) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: configuration, terminals: terminals, initialState: initialState)
        let session = try await runtime.openWorktree(root.path)
        let servers = CodexAppServerSessionStorage(rootDirectory: runtime.presence.rootDirectory)
        func registerServer(pane: String) throws {
            try servers.write(CodexAppServerSessionRecord(
                teamID: root.path, worktree: root.path, paneSessionName: pane,
                socketPath: root.appendingPathComponent("absent.sock").path, realBinaryPath: "/codex", appServerPID: getpid(),
                appServerProcessStartTimeMicroseconds: ProcessIdentityReader.startTimeMicroseconds(ofPID: getpid()),
                registeredAt: Date(), agentID: "agent", threadID: "main"))
        }
        func send() async -> ResponseMessage {
            await runtime.handle(.sendPane(path: root.path, index: 1, text: "ls", pressEnter: true))
        }

        try registerServer(pane: "another-pane")
        #expect(await send() == .ok)
        #expect(terminals.sent.count == 1)

        try registerServer(pane: session)
        #expect(await send()
            == .error("Codex did not respond, so Graftty could not check whether it is waiting for an answer. Nothing was typed. Try again."))
        #expect(terminals.sent.count == 1)

        // A caller that already read the prompts must not wait for another reading.
        #expect(await PaneSendPromptGuard.$promptsAreRead.withValue(true) { await send() } == .ok)
        #expect(terminals.sent.count == 2)
    }

    private struct WaitingCodexServer: CodexAppServerClienting {
        func prompts(socketPath: String) async -> CodexPromptReading {
            CodexPromptReading(waiting: [.init(threadID: "main", reason: .permission)], isComplete: true)
        }
        func deliver(socketPath: String, expectedCWD: String, message: String) async throws -> CodexAppServerDeliveryResult {
            throw CancellationError()
        }
    }

    @Test func sendPaneReadsTheProviderAfterTheWaitingEvents() async throws {
        let (root, configuration, initialState) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: configuration, terminals: terminals, initialState: initialState)
        let session = try await runtime.openWorktree(root.path)
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        runtime.startMaintenance(handoff: handoff)
        runtime.maintenance?.stop()
        let servers = CodexAppServerSessionStorage(rootDirectory: runtime.presence.rootDirectory)
        try servers.write(CodexAppServerSessionRecord(
            teamID: root.path, worktree: root.path, paneSessionName: session, socketPath: "/socket", realBinaryPath: "/codex",
            appServerPID: 1, appServerProcessStartTimeMicroseconds: 100, registeredAt: Date(), agentID: "agent", threadID: "main"))
        let apply = runtime.codexPrompts.onSweep
        runtime.codexPrompts = CodexPromptMonitor(
            storage: servers, pollClient: WaitingCodexServer(), sendClient: WaitingCodexServer(), startTime: { _ in 100 })
        runtime.codexPrompts.onSweep = apply
        func send() async -> ResponseMessage {
            await runtime.handle(.sendPane(path: root.path, index: 1, text: "1", pressEnter: true))
        }
        let refusal = ResponseMessage.error("The agent in this pane is waiting for an answer. Answer it in Graftty.")

        #expect(await send() == refusal)
        _ = try handoff.stop(worktree: root.path, agentID: "agent", runtime: .codex, sessionID: "main",
                             paneSessionName: session, stopHookActive: true)
        #expect(handoff.hasPendingEventFiles())
        #expect(await send() == refusal)
        #expect(!handoff.hasPendingEventFiles())
        #expect(terminals.sent.isEmpty)
    }

    @Test func sendPaneTypesNothingOnceTheRequestExpired() async throws {
        let (root, configuration, initialState) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: configuration, terminals: terminals, initialState: initialState)
        _ = try await runtime.openWorktree(root.path)

        let response = await SocketServer.$requestIsActive.withValue({ false }) {
            await runtime.handle(.sendPane(path: root.path, index: 1, text: "ls", pressEnter: true))
        }

        #expect(response == .error("The socket request expired."))
        #expect(terminals.sent.isEmpty)
    }

    @Test("Headless host supports local worktree list, context show, and attention control while rejecting --remote clearly")
    func headlessCrossWorktreeReadAndAttention() async throws {
        let (root, configuration, initialState) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: configuration, terminals: terminals, initialState: initialState)
        _ = try await runtime.openWorktree(root.path)
        let slot = try #require(runtime.state.repos[0].worktrees[0].splitTree.allLeaves.first)
        var recap = AttentionRecap(title: "Runner Task", completed: "Built binary", next: "Verify", need: "Deploy?")
        recap.options = [.init(label: "Deploy"), .init(label: "Hold")]
        let stop = SidebarAgentStop(
            agentName: "Codex",
            stoppedAt: Date(timeIntervalSinceReferenceDate: 100),
            recap: recap,
            paneSlotID: slot.id.uuidString,
            providerSessionKey: "codex-1"
        )
        runtime.state.repos[0].worktrees[0].recordAgentRecap(recap, at: Date(timeIntervalSinceReferenceDate: 100))
        runtime.state.repos[0].worktrees[0].unseenAgentStop = stop

        // Capabilities include worktree_list and attention_control.
        guard case .capabilities(let caps) = await runtime.handle(.capabilities) else {
            Issue.record("expected capabilities")
            return
        }
        #expect(caps.contains("worktree_list"))
        #expect(caps.contains("attention_control"))

        // Local listWorktrees succeeds.
        guard case .worktreeList(let list) = await runtime.handle(
            .listWorktrees(project: nil, remote: nil, localOnly: false, includeGit: false)
        ) else {
            Issue.record("expected worktreeList")
            return
        }
        #expect(list.hosts.count == 1 && list.hosts[0].isLocal)
        #expect(list.worktrees.count == 1)
        #expect(list.worktrees[0].attention.pendingAsk?.question == "Deploy?")

        // --remote returns a clear error on headless host.
        guard case .error(let remoteErr) = await runtime.handle(
            .listWorktrees(project: nil, remote: "Studio", localOnly: false, includeGit: false)
        ) else {
            Issue.record("expected remote error")
            return
        }
        #expect(remoteErr.lowercased().contains("remote"))

        // Local context show succeeds.
        guard case .worktreeContext(let ctx) = await runtime.handle(
            .showWorktreeContext(target: root.path, remote: nil)
        ) else {
            Issue.record("expected worktreeContext")
            return
        }
        #expect(ctx.brief?.title == "Runner Task")

        // Local answerAttention wraps with .agent provenance, delivers once, and guards the occurrence against duplicate answers.
        let token = AttentionOccurrenceToken.id(for: stop.occurrence)
        #expect(await runtime.handle(.answerAttention(
            target: root.path, remote: nil, paneID: nil, occurrence: token,
            text: "Deploy", option: "Deploy", callerWorktree: root.path, callerAgentID: "codex-main"
        )) == .ok)
        #expect(terminals.sent.count == 1)
        #expect(terminals.sent.last?.text == "\u{1B}[200~<graftty-peer-message agent=\"\(root.path)#codex-main\" graftty-history-encoding=\"xml-v1\">Deploy</graftty-peer-message>\u{1B}[201~\r")

        // A duplicate answer for the same occurrence is refused by destination-side dedup without typing again.
        #expect(await runtime.handle(.answerAttention(
            target: root.path, remote: nil, paneID: nil, occurrence: token,
            text: "Hold", option: "Hold", callerWorktree: root.path, callerAgentID: "codex-main"
        )) == .error("An answer was already submitted. Refresh the inbox."))
        #expect(terminals.sent.count == 1)

        // Local dismissAttention clears the ask.
        #expect(await runtime.handle(.dismissAttention(
            target: root.path, remote: nil, paneID: nil, occurrence: token, allNotices: false
        )) == .ok)
        #expect(runtime.state.repos[0].worktrees[0].unseenAgentStop == nil)
    }

    @Test("@spec REMOTE-13.73: When a user finishes setting up an empty runner and creates a worktree, the runner shall start its pane in a linked worktree of the newly registered checkout.")
    func firstProjectOnPairedRunner() async throws {
        let (root, configuration, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        _ = try await GitRunner.run(args: ["init", "--initial-branch=main"], at: source.path)
        _ = try await GitRunner.run(args: ["-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                                          "commit", "--allow-empty", "-m", "initial"], at: source.path)
        let runtime = try HeadlessHostRuntime(configuration: configuration, terminals: HostTerminalFake(), initialState: AppState())
        runtime.projectSetup = PairedProjectSetup(root: root.appendingPathComponent("projects"), executor: FixtureClone(source: source))
        let url = "https://example.invalid/team/app.git"
        let request = WorktreeManagementRequest.setupProject(.init(origin: url, agents: []))
        let wire = try JSONDecoder().decode(WorktreeManagementRequest.self, from: JSONEncoder().encode(request))
        let setup = await runtime.manage(wire)
        guard case .repositories(let repos) = setup, let repository = repos.first else {
            Issue.record("Runner did not return its first checkout: \(setup)"); return
        }
        #expect(runtime.state.repos.map(\.path) == [repository.id])
        let response = await runtime.manage(.create(repositoryID: repository.id, worktreeName: "task", branchName: "task",
                                                   existingSource: nil, launchDefaultAgent: false))
        guard case .created(let path, let session) = response else { Issue.record("Creation failed: \(response)"); return }
        #expect(!session.isEmpty)
        #expect(try await GitRunner.run(args: ["branch", "--show-current"], at: path).trimmingCharacters(in: .newlines) == "task")
        #expect(try AppState.load(from: configuration.stateDirectory).worktree(forPath: path) != nil)

        _ = try await GitRunner.run(args: ["config", "url.https://mirror.example/.insteadOf", "https://example.invalid/"], at: repository.id)
        await runtime.refreshProjectIcons()
        let advertised = await runtime.repositoryInfo(path: repository.id)
        #expect(advertised.first?.originKey == GitRepositoryOrigin.parse(url)?.identityKey)

        // A second project's basename can already be occupied. A retry must return its own checkout.
        let other = WorktreeManagementRequest.setupProject(.init(origin: "https://example.invalid/another/app.git", agents: []))
        guard case .repositories(let second) = await runtime.manage(other),
              let otherRepo = second.first else { Issue.record("Second project was not registered"); return }
        #expect(otherRepo.id != repository.id)
        guard case .repositories(let retry) = await runtime.manage(other) else { Issue.record("Retry failed"); return }
        #expect(retry.first?.id == otherRepo.id)
        #expect(runtime.state.repos.count == 2)
    }

    @Test("@spec REMOTE-13.75: If the selected project has a known Git origin, then paired host setup shall accept an equivalent clone URL and reject a different repository before changing the host.")
    func setupChecksSelectedProjectOrigin() async throws {
        let (root, configuration, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await GitRunner.run(args: ["init", "--initial-branch=main"], at: root.path)
        _ = try await GitRunner.run(args: ["-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                                          "commit", "--allow-empty", "-m", "initial"], at: root.path)
        let projects = root.appendingPathComponent("projects")
        let runtime = try HeadlessHostRuntime(configuration: configuration, terminals: HostTerminalFake(), initialState: AppState())
        runtime.projectSetup = PairedProjectSetup(root: projects, executor: FixtureClone(source: root))
        func request(owner: String) throws -> WorktreeManagementRequest {
            let setup = RemoteProjectSetup(origin: "git@github.com:\(owner)/app.git", agents: [], expectedOriginKey: "github.com/acme/app")
            let wire = try JSONEncoder().encode(WorktreeManagementRequest.setupProject(setup))
            return try JSONDecoder().decode(WorktreeManagementRequest.self, from: wire)
        }
        guard case .error = await runtime.manage(try request(owner: "other")) else {
            Issue.record("A different origin was accepted"); return
        }
        #expect(runtime.state.repos.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: projects.path))
        guard case .repositories(let repositories) = await runtime.manage(try request(owner: "acme")) else {
            Issue.record("An equivalent SSH URL was rejected"); return
        }
        #expect(repositories.count == 1)
    }

    private func completedPlacement(_ runtime: HeadlessHostRuntime, id: UUID, owner: RemoteMacConnectionSummary.ID) async throws -> WorktreeManagementResponse {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            let response = await runtime.place(.status(operationID: id), owner: owner)
            if case .placement(let record) = response, record.state == .preparing {
                try await Task.sleep(for: .milliseconds(10))
            } else { return response }
        }
        throw HostRuntimeError.busy("Placement did not finish")
    }

    private struct ContainerDeletionFixture: Sendable {
        let root: URL
        let runtime: HeadlessHostRuntime
        let executor: HostDevContainerFake
        let owner: RemoteMacConnectionSummary.ID
        let operationID: UUID
        var path: String { root.appendingPathComponent(".worktrees/container").path }
    }

    /// Retain an already-prepared environment so deletion tests do not depend
    /// on Docker or on the Git version required for container creation.
    private func containerDeletionFixture(names: [String] = ["container"], failure: String? = nil) async throws -> ContainerDeletionFixture {
        let (root, configuration, _) = try fixture()
        try await #require(GitFixtureScope.template).initializeEmptyCheckout(at: root)
        let executor = HostDevContainerFake(failure: failure)
        let runtime = try HeadlessHostRuntime(configuration: configuration, terminals: HostTerminalFake(), devContainers: .init(executor: executor))
        _ = try await runtime.registerRepository(root.path)
        for name in names {
            _ = try await runtime.createWorktree(repository: root.path, name: name, branch: name)
        }
        let owner = RemoteMacConnectionSummary.ID(deviceID: .init(value: "parent"), fingerprint: try .init(rawBytes: Data(repeating: 1, count: 32)))
        let operationID = UUID()
        let intent = HostPlacementIntent(repositoryID: root.path, worktreeName: "container", branchName: "container",
            demand: .init(architecture: "arm64", cpus: 1, memoryBytes: 1 << 30, diskBytes: 1 << 20), devContainer: .init())
        let sample = HostResourceSnapshot(sampledAt: Date().timeIntervalSince1970, architecture: "arm64", operatingSystem: "linux",
            cpuCount: 8, cpuUtilization: 0.1, memoryTotalBytes: 16 << 30, memoryAvailableBytes: 12 << 30,
            diskPath: root.path, diskAvailableBytes: 100 << 30, pendingWorktreeOperations: 0)
        _ = try runtime.placements.admit(operationID: operationID, owner: owner, intent: intent, sample: sample)
        try runtime.placements.recordEnvironment(operationID: operationID, environment: .init(containerID: String(repeating: "a", count: 64),
            workspace: intent.worktreePath, configurationPath: intent.worktreePath + "/.devcontainer/devcontainer.json",
            configurationDigest: "fixture", remoteWorkspaceFolder: "/workspace", remoteUser: "dev", usesRelativeGitWorktree: false))
        try runtime.placements.complete(operationID: operationID, worktreeID: intent.worktreePath, paneID: "fixture")
        return .init(root: root, runtime: runtime, executor: executor, owner: owner, operationID: operationID)
    }

    @Test("A snapshot notices an agent installed on the host after startup, and says nothing about a worktree whose agents run in a container.")
    func snapshotReportsInstalledAgents() async throws {
        let fixture = try await containerDeletionFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let bin = fixture.root.appendingPathComponent("installed-bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        var now = ContinuousClock.now
        let agents = InstalledAgents(readEnvironment: { ["HOME": bin.path] }, now: { now }, readLoginPath: { _, _ in bin.path })
        fixture.runtime.installedAgents = agents
        await agents.refresh()
        func row(_ path: String) throws -> WorktreePanes {
            try #require(fixture.runtime.snapshot().first { $0.path == path })
        }
        #expect(try row(fixture.root.path).installedAgents == [])
        #expect(try row(fixture.path).installedAgents == nil)

        let claude = bin.appendingPathComponent("claude")
        try Data("#!/bin/sh\n".utf8).write(to: claude)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
        now += .seconds(5)
        let deadline = ContinuousClock.now + .seconds(30)
        while try row(fixture.root.path).installedAgents != ["claude"], .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try row(fixture.root.path).installedAgents == ["claude"])
        #expect(try row(fixture.path).installedAgents == nil)
    }

    @Test("@spec REMOTE-25.8: When worktree deletion suspends for container cleanup, the host shall resolve the worktree by its current path before changing its state so concurrent deletion or reordering cannot affect another worktree.")
    func containerDeletionRechecksIndexAfterConcurrentRemoval() async throws {
        let fixture = try await containerDeletionFixture(names: ["earlier", "container", "following"])
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let earlier = fixture.root.appendingPathComponent(".worktrees/earlier").path
        let following = fixture.root.appendingPathComponent(".worktrees/following").path
        await fixture.executor.onNextStop {
            try await fixture.runtime.deleteWorktree(earlier)
        }
        try await fixture.runtime.deleteWorktree(fixture.path)
        #expect(fixture.runtime.state.worktree(forPath: earlier) == nil)
        #expect(fixture.runtime.state.worktree(forPath: fixture.path) == nil)
        #expect(fixture.runtime.state.worktree(forPath: following)?.state == .running)
        #expect(FileManager.default.fileExists(atPath: following))
        #expect(try fixture.runtime.placements.status(operationID: fixture.operationID, owner: fixture.owner)?.state == .released)
    }

    @Test("Pin or new unmerged commit arriving during dev-container stop blocks CLI removal and restarts container")
    func containerStopRevalidatesPinAndIfMergedGuardsBeforeGitDeletion() async throws {
        // Case 1: Pin arrives during container stop on CLI removal.
        do {
            let fixture = try await containerDeletionFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            await fixture.executor.onNextStop {
                #expect(await fixture.runtime.handle(.setWorktreePinned(worktreePath: fixture.path, isPinned: true)) == .ok)
            }
            guard case .worktreeRemove(var status) = await fixture.runtime.handle(
                .removeWorktree(worktreePath: fixture.path, force: false, pinned: false)
            ) else {
                Issue.record("expected pending removal")
                return
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while status.state == .pending, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
                if case .worktreeRemove(let next) = await fixture.runtime.handle(.worktreeRemoveStatus(operationID: status.operationID)) {
                    status = next
                }
            }
            #expect(status.state == .failed)
            #expect(status.error?.contains("--pinned") == true)
            #expect(!status.forceAllowed)
            #expect(FileManager.default.fileExists(atPath: fixture.path))
            #expect(fixture.runtime.state.worktree(forPath: fixture.path)?.isPinned == true)
            #expect(fixture.runtime.state.worktree(forPath: fixture.path)?.state == .running)
            let calls = await fixture.executor.calls
            #expect(calls.contains { $0.starts(with: ["docker", "stop"]) })
            #expect(calls.contains { $0.starts(with: ["docker", "start"]) })
            #expect(!calls.contains { $0.starts(with: ["docker", "rm"]) })
        }

        // Case 2: New unmerged commit lands during container stop on `--if-merged` CLI removal.
        do {
            let fixture = try await containerDeletionFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            await fixture.executor.onNextStop {
                try "late commit".write(toFile: fixture.path + "/late.txt", atomically: true, encoding: .utf8)
                _ = try await GitRunner.run(args: ["add", "late.txt"], at: fixture.path)
                _ = try await GitRunner.run(
                    args: ["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-m", "late"],
                    at: fixture.path
                )
            }
            guard case .worktreeRemove(var status) = await fixture.runtime.handle(
                .removeWorktreeGuarded(worktreePath: fixture.path, force: false, pinned: false, dryRun: false, ifMerged: true)
            ) else {
                Issue.record("expected pending guarded removal")
                return
            }
            let deadline = ContinuousClock.now.advanced(by: .seconds(10))
            while status.state == .pending, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
                if case .worktreeRemove(let next) = await fixture.runtime.handle(.worktreeRemoveStatus(operationID: status.operationID)) {
                    status = next
                }
            }
            #expect(status.state == .failed)
            #expect(status.error?.contains("not merged") == true)
            #expect(!status.forceAllowed)
            #expect(FileManager.default.fileExists(atPath: fixture.path + "/late.txt"))
            #expect(fixture.runtime.state.worktree(forPath: fixture.path)?.state == .running)
            let calls = await fixture.executor.calls
            #expect(calls.contains { $0.starts(with: ["docker", "start"]) })
            #expect(!calls.contains { $0.starts(with: ["docker", "rm"]) })
        }

        // Case 3: Pin arrives during container stop on paired-client delete (`manage(.delete)`).
        do {
            let fixture = try await containerDeletionFixture()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            await fixture.executor.onNextStop {
                #expect(await fixture.runtime.handle(.setWorktreePinned(worktreePath: fixture.path, isPinned: true)) == .ok)
            }
            let response = await fixture.runtime.manage(.delete(worktreeID: fixture.path, force: false))
            #expect(response == .error(
                code: "git-failed",
                message: WorktreeRemovalError.unpinBeforeDeletionMessage,
                forceAllowed: false,
                shortStatus: nil
            ))
            #expect(FileManager.default.fileExists(atPath: fixture.path))
            #expect(fixture.runtime.state.worktree(forPath: fixture.path)?.isPinned == true)
            let calls = await fixture.executor.calls
            #expect(calls.contains { $0.starts(with: ["docker", "start"]) })
            #expect(!calls.contains { $0.starts(with: ["docker", "rm"]) })
        }
    }

    @Test("Vanished container worktrees retain the GIT-4.13 prune and dismissal behavior")
    func vanishedContainerWorktreeCanBeDismissedWithoutForce() async throws {
        let fixture = try await containerDeletionFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try FileManager.default.removeItem(atPath: fixture.path)
        _ = try await fixture.runtime.removeWorktree(fixture.path, force: false, pruneVanished: true)
        #expect(fixture.runtime.state.worktree(forPath: fixture.path) == nil)
        #expect(try fixture.runtime.placements.status(operationID: fixture.operationID, owner: fixture.owner)?.state == .released)
        let calls = await fixture.executor.calls
        #expect(calls.contains { $0.starts(with: ["docker", "stop"]) })
        #expect(calls.contains { $0.starts(with: ["docker", "rm"]) })
        let discovered = try await GitWorktreeDiscovery.discover(repoPath: fixture.root.path)
        #expect(!discovered.contains { $0.path == fixture.path })
    }

    @Test("If container cleanup fails after Git removed the worktree, the host still ends the detached processes that the user chose", .timeLimit(.minutes(1)))
    func failedContainerCleanupStillEndsChosenProcesses() async throws {
        let fixture = try await containerDeletionFixture(failure: "cleanup")
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/bash")
        shell.arguments = ["-c", "set -m; sleep 300 >/dev/null 2>&1 &"]
        shell.currentDirectoryURL = URL(fileURLWithPath: fixture.path)
        try shell.run()
        // Not `waitUntilExit`: on Linux it also waits for the job that the shell leaves behind.
        var chosen: [DetachedProcess] = []
        for _ in 0..<250 where chosen.map(\.name) != ["sleep"] {
            try await Task.sleep(for: .milliseconds(20))
            chosen = await WorktreeProcesses.detached(worktreePath: fixture.path, sessionNames: [])
        }
        defer { for process in chosen { kill(process.pid, SIGKILL) } }
        try #require(chosen.map(\.name) == ["sleep"])

        await #expect(throws: (any Error).self) {
            _ = try await fixture.runtime.removeWorktree(fixture.path, force: false, endProcesses: chosen)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.path))
        #expect(!chosen.contains { WorktreeProcesses.Identity($0).isRunning })
    }

    @Test("A failed container stop restores its running environment before rejecting deletion", arguments: ["cancel", "timeout", "caller-cancel"])
    func ambiguousContainerStopRestoresRunningEnvironment(failure: String) async throws {
        let fixture = try await containerDeletionFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let stopping = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let finishStop = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
        defer { stopping.continuation.finish(); finishStop.continuation.finish() }
        await fixture.executor.onNextStop {
            if failure == "caller-cancel" {
                stopping.continuation.yield(())
                for await _ in finishStop.stream { break }
                try Task.checkCancellation()
                return
            }
            if failure == "cancel" {
                withUnsafeCurrentTask { $0?.cancel() }
                throw CancellationError()
            }
            throw CLIError.timedOut(command: "docker", seconds: 30)
        }
        let deletion = Task { try await fixture.runtime.deleteWorktree(fixture.path) }
        defer { deletion.cancel() }
        if failure == "caller-cancel" {
            do {
                try await withThrowingTaskGroup(of: Bool.self) { group in
                    group.addTask {
                        var iterator = stopping.stream.makeAsyncIterator()
                        return await iterator.next() != nil
                    }
                    group.addTask {
                        try await Task.sleep(for: .seconds(5))
                        return false
                    }
                    defer { group.cancelAll() }
                    guard try await group.next() == true else {
                        throw CLIError.timedOut(command: "container stop signal", seconds: 5)
                    }
                }
            } catch {
                deletion.cancel()
                stopping.continuation.finish()
                finishStop.continuation.finish()
                _ = await deletion.result
                throw error
            }
            deletion.cancel()
            finishStop.continuation.yield(())
        }
        await #expect(throws: (any Error).self) { try await deletion.value }
        #expect(await fixture.executor.successfulRestarts == 1)
        #expect(await fixture.executor.containerRunning)
        #expect(fixture.runtime.state.worktree(forPath: fixture.path)?.state == .running)
        #expect(FileManager.default.fileExists(atPath: fixture.path))
        #expect(try fixture.runtime.placements.status(operationID: fixture.operationID, owner: fixture.owner)?.state == .created)
        #expect(await !fixture.executor.calls.contains { $0.starts(with: ["docker", "rm"]) })
    }

    @Test func drainRejectsDirectAndAdmittedWorktreeCreation() async throws {
        let (root, config, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await #require(GitFixtureScope.template).initializeEmptyCheckout(at: root)
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals)
        _ = try await runtime.registerRepository(root.path)
        runtime.hostResources = .init(sampledAt: Date().timeIntervalSince1970, diskPath: root.path)
        try runtime.beginDrain(.init(provider: "test-cloud", eventID: "notice", action: .terminate, deadline: Date().addingTimeInterval(120)))
        #expect(runtime.hostResources?.acceptingPlacements == false)
        await #expect(throws: (any Error).self) {
            _ = try await runtime.createWorktree(repository: root.path, name: "direct", branch: "direct")
        }
        guard case .error = await runtime.handle(.createWorktree(callerWorktree: root.path,
            worktreeName: "cli", branchName: "cli", existing: false, base: nil, command: nil,
            agentRuntime: nil, agentPrompt: nil, operationID: UUID().uuidString)) else {
            Issue.record("Shared CLI creation bypassed drain admission"); return
        }
        #expect(runtime.state.worktree(forPath: root.appendingPathComponent(".worktrees/cli").path) == nil)
        let owner = RemoteMacConnectionSummary.ID(deviceID: .init(value: "parent"), fingerprint: try .init(rawBytes: Data(repeating: 1, count: 32)))
        let intent = HostPlacementIntent(repositoryID: root.path, worktreeName: "admitted", branchName: "admitted",
            demand: .init(architecture: "arm64", cpus: 1, memoryBytes: 1 << 30, diskBytes: 1 << 20))
        guard case .error = await runtime.place(.create(operationID: UUID(), intent: intent), owner: owner) else {
            Issue.record("Draining host admitted new work"); return
        }
        #expect(terminals.starts.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(".worktrees/direct").path))
        #expect(!FileManager.default.fileExists(atPath: intent.worktreePath))
        try await runtime.shutdown()
    }

    @Test("@spec REMOTE-29.10: When a host starts draining during environment preparation, the application shall retain the created worktree and refuse to start its new pane or agent after preparation finishes.")
    func drainDuringPreparationPreventsNewAgentLaunch() async throws {
        let (root, config, _) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        try await #require(GitFixtureScope.template).initializeEmptyCheckout(at: root)
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals)
        _ = try await runtime.registerRepository(root.path)
        await #expect(throws: (any Error).self) {
            try await runtime.createWorktree(repository: root.path, name: "interrupted", branch: "interrupted", command: "codex", prepareEnvironment: { _ in
                try runtime.beginDrain(.init(provider: "test-cloud", eventID: "notice", action: .terminate, deadline: Date().addingTimeInterval(120)))
            })
        }
        #expect(terminals.starts.isEmpty)
        let created = root.appendingPathComponent(".worktrees/interrupted").path
        #expect(FileManager.default.fileExists(atPath: created))
        #expect(runtime.state.worktree(forPath: created)?.state == .closed)
    }

    @Test func skillPlacementUsesAuthenticatedOwnerAndContainerProfile() async throws {
        let (root, config, _) = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("container-home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let devConfig = root.appendingPathComponent(".devcontainer/devcontainer.json")
        try FileManager.default.createDirectory(at: devConfig.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"image":"fixture"}"#.utf8).write(to: devConfig)
        _ = try await GitRunner.run(args: ["init", "--initial-branch=main"], at: root.path)
        _ = try await GitRunner.run(args: ["add", ".devcontainer"], at: root.path)
        _ = try await GitRunner.run(args: ["-c", "user.name=Host Test", "-c", "user.email=host@example.invalid", "commit", "-m", "initial"], at: root.path)
        let help = try await GitRunner.captureAll(args: ["worktree", "add", "-h"], at: root.path)
        guard (help.stdout + help.stderr).contains("relative-paths") else { return }
        let destination = root.appendingPathComponent(".worktrees/skills")
        let executor = SkillContainerExecutor(home: home, workspace: destination)
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, devContainers: .init(executor: executor))
        _ = try await runtime.registerRepository(root.path)
        runtime.hostResources = .init(sampledAt: Date().timeIntervalSince1970, architecture: "arm64", operatingSystem: "linux", cpuCount: 8, cpuUtilization: 0,
            memoryTotalBytes: 16 << 30, memoryAvailableBytes: 16 << 30, diskPath: root.path, diskAvailableBytes: 100 << 30,
            activeWorktrees: 0, pendingWorktreeOperations: 0)
        let owner = RemoteMacConnectionSummary.ID(deviceID: .init(value: "parent"), fingerprint: try .init(rawBytes: Data(repeating: 1, count: 32)))
        let other = RemoteMacConnectionSummary.ID(deviceID: owner.deviceID, fingerprint: try .init(rawBytes: Data(repeating: 2, count: 32)))
        let snapshot = RemoteSkillSnapshot(runtime: .codex, files: [.init(scope: .user, path: ".agents/skills/personal/SKILL.md", contents: Data("personal".utf8))])
        _ = try await RemoteSkillTransferSender.transfer(snapshot, repositoryID: root.path, operationID: UUID()) { request in
            guard case .agentSkills(let status) = await runtime.receiveSkills(request, owner: owner) else { throw RemoteSkillError("Transfer rejected") }
            return status
        }
        let intent = HostPlacementIntent(repositoryID: root.path, worktreeName: "skills", branchName: "skills",
            demand: .init(architecture: "arm64", cpus: 1, memoryBytes: 1 << 30, diskBytes: 1 << 20),
            devContainer: .init(skills: [.init(runtime: "codex", revision: try snapshot.revision)], agentRuntime: "codex"))
        let id = UUID()
        guard case .error = await runtime.place(.createWithAgentSkills(operationID: id, intent: intent), owner: other) else {
            Issue.record("Another key selected the parent's skills"); return
        }
        #expect(runtime.placements.pendingCount == 0 && terminals.starts.isEmpty)
        #expect(await executor.commands.isEmpty)
        let admitted = await runtime.place(.createWithAgentSkills(operationID: id, intent: intent), owner: owner)
        guard case .placement = admitted else { Issue.record("Admission failed: \(admitted)"); return }
        guard case .placement(let record) = try await completedPlacement(runtime, id: id, owner: owner) else { Issue.record("No retained placement"); return }
        #expect(record.state == .created)
        let profile = try #require(record.environment?.agentSkillHome)
        #expect(try String(contentsOfFile: profile + "/.agents/skills/personal/SKILL.md", encoding: .utf8) == "personal")
        let launch = try #require(terminals.starts.first)
        let command = launch.env["GRAFTTY_INITIAL_COMMAND"] ?? launch.argv.joined(separator: " ")
        #expect(command.contains("devcontainer") && command.contains("CODEX_HOME=" + profile + "/.codex") && command.contains("codex\nexec /bin/sh"))
    }

    @Test("@spec REMOTE-31.19: When a placement is admitted, the host shall return its preparing status without waiting for setup, continue independently of the request lifetime, and finish canceling owned jobs before shutdown returns.", arguments: [false, true])
    func placementOutlivesRequestButNotShutdown(stop: Bool) async throws {
        let (root, config, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await #require(GitFixtureScope.template).initializeEmptyCheckout(at: root)
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals)
        _ = try await runtime.registerRepository(root.path)
        runtime.hostResources = .init(sampledAt: Date().timeIntervalSince1970, architecture: "arm64", operatingSystem: "linux",
            cpuCount: 8, cpuUtilization: 0.1, memoryTotalBytes: 16 << 30, memoryAvailableBytes: 12 << 30,
            diskPath: root.path, diskAvailableBytes: 100 << 30, activeWorktrees: 0, pendingWorktreeOperations: 0)
        let owner = RemoteMacConnectionSummary.ID(deviceID: .init(value: "parent"), fingerprint: try .init(rawBytes: Data(repeating: 1, count: 32)))
        let id = UUID()
        let intent = HostPlacementIntent(repositoryID: root.path, worktreeName: "background", branchName: "background",
            demand: .init(architecture: "arm64", cpus: 1, memoryBytes: 1 << 30, diskBytes: 1 << 20))
        var entered = false
        var exited = false
        var caller: Task<WorktreeManagementResponse, Never>?
        terminals.duringStart = {
            entered = true
            defer { exited = true }
            caller?.cancel()
            #expect(!Task.isCancelled)
            try await Task.sleep(for: stop ? .seconds(1) : .milliseconds(100))
        }
        caller = Task { await runtime.place(.create(operationID: id, intent: intent), owner: owner) }
        let response = await caller!.value
        guard case .placement(let pending) = response else { Issue.record("No admission"); return }
        #expect(pending.state == .preparing)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !entered && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(entered)
        if stop {
            try await runtime.shutdown()
            #expect(exited && terminals.starts.isEmpty)
        }
        guard case .placement(let result) = try await completedPlacement(runtime, id: id, owner: owner) else { Issue.record("Missing result"); return }
        #expect(result.state == (stop ? .outcomeUnknown : .created))
        #expect(terminals.starts.count == (stop ? 0 : 1))
        if stop {
            guard case .error = await runtime.place(.create(operationID: UUID(), intent: intent), owner: owner) else { Issue.record("Shutdown admitted new work"); return }
        }
    }

    @Test("@spec REMOTE-31.17: When a host admits a placement, the application shall persist the parent-bound operation before creating its worktree, return the retained result on retries, and expose uncertain creation without starting it again.", arguments: [false, true])
    func admittedWorktreeCreationIsIdempotent(failStart: Bool) async throws {
        let (root, config, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await #require(GitFixtureScope.template).initializeEmptyCheckout(at: root)
        let terminals = HostTerminalFake(); terminals.failStart = failStart
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals)
        _ = try await runtime.registerRepository(root.path)
        runtime.hostResources = .init(sampledAt: Date().timeIntervalSince1970, architecture: "arm64", operatingSystem: "linux",
            cpuCount: 8, cpuUtilization: 0.1, memoryTotalBytes: 16 << 30, memoryAvailableBytes: 12 << 30,
            diskPath: root.path, diskAvailableBytes: 100 << 30, activeWorktrees: 0, pendingWorktreeOperations: 0)
        let owner = RemoteMacConnectionSummary.ID(deviceID: .init(value: "parent"), fingerprint: try .init(rawBytes: Data(repeating: 1, count: 32)))
        let id = UUID()
        let intent = HostPlacementIntent(repositoryID: root.path, worktreeName: "placed", branchName: "placed",
            demand: .init(architecture: "arm64", cpus: 2, memoryBytes: 1 << 30, diskBytes: 1 << 20))
        terminals.duringStart = {
            let retry = await runtime.place(.create(operationID: id, intent: intent), owner: owner)
            guard case .placement(let record) = retry else { Issue.record("Missing pending placement"); return }
            #expect(record.state == .preparing)
        }
        let admitted = await runtime.place(.create(operationID: id, intent: intent), owner: owner)
        guard case .placement(let pending) = admitted else { Issue.record("Admission failed"); return }
        #expect(pending.state == .preparing)
        let response = try await completedPlacement(runtime, id: id, owner: owner)
        guard case .placement(let record) = response else { Issue.record("Admission failed: \(response)"); return }
        #expect(record.state == (failStart ? .outcomeUnknown : .created))
        #expect(record.worktreeID == (failStart ? nil : intent.worktreePath))
        #expect(terminals.starts.count == (failStart ? 0 : 1))
        #expect(await runtime.place(.create(operationID: id, intent: intent), owner: owner) == response)
        #expect(await runtime.place(.status(operationID: id), owner: owner) == response)
        let restored = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake())
        #expect(await restored.place(.create(operationID: id, intent: intent), owner: owner) == response)
        #expect(terminals.starts.count == (failStart ? 0 : 1))
        let stranger = RemoteMacConnectionSummary.ID(deviceID: owner.deviceID, fingerprint: try .init(rawBytes: Data(repeating: 2, count: 32)))
        guard case .error = await runtime.place(.status(operationID: id), owner: stranger) else { Issue.record("Foreign peer read operation"); return }
        try await runtime.deleteWorktree(intent.worktreePath)
        guard case .placement(let deleted) = await runtime.place(.create(operationID: id, intent: intent), owner: owner) else {
            Issue.record("Missing tombstone"); return
        }
        #expect(deleted.state == .released)
    }

    @Test("@spec REMOTE-25.7: When a parent requests Dev Container placement, the host shall prepare the selected configuration before pane startup, retain its container identity for later panes, stop and remove that container when deleting the worktree, and restore a previously running container if stopping or Git removal fails even when the caller cancels.", arguments: [Optional<String>.none, "compatibility", "up", "exec", "cleanup", "cancel-delete"])
    func devContainerPlacementRetainsEnvironmentAndCleansUp(failure: String?) async throws {
        let (root, config, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await GitRunner.run(args: ["init", "--initial-branch=main"], at: root.path)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".devcontainer"), withIntermediateDirectories: true)
        try Data(#"{"image":"example:test"}"#.utf8).write(to: root.appendingPathComponent(".devcontainer/devcontainer.json"))
        _ = try await GitRunner.run(args: ["add", ".devcontainer"], at: root.path)
        _ = try await GitRunner.run(args: ["-c", "user.name=Host Test", "-c", "user.email=host@example.invalid", "commit", "-m", "initial"], at: root.path)
        let terminals = HostTerminalFake()
        let executor = HostDevContainerFake(failure: failure)
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, devContainers: .init(executor: executor))
        _ = try await runtime.registerRepository(root.path)
        runtime.hostResources = .init(sampledAt: Date().timeIntervalSince1970, architecture: "arm64", operatingSystem: "linux",
            cpuCount: 8, cpuUtilization: 0.1, memoryTotalBytes: 16 << 30, memoryAvailableBytes: 12 << 30,
            diskPath: root.path, diskAvailableBytes: 100 << 30, activeWorktrees: 0, pendingWorktreeOperations: 0)
        let owner = RemoteMacConnectionSummary.ID(deviceID: .init(value: "parent"), fingerprint: try .init(rawBytes: Data(repeating: 1, count: 32)))
        let id = UUID()
        let intent = HostPlacementIntent(repositoryID: root.path, worktreeName: "container", branchName: "container",
            demand: .init(architecture: "arm64", cpus: 1, memoryBytes: 1 << 30, diskBytes: 1 << 20), devContainer: .init())
        if failure == nil {
            await executor.onNextHelp {
                guard case .placement(let retry) = await runtime.place(.createInDevContainer(operationID: id, intent: intent), owner: owner) else {
                    Issue.record("Concurrent retry did not return an operation"); return
                }
                #expect(retry.state == .preparing)
            }
        }
        let response = await runtime.place(.createInDevContainer(operationID: id, intent: intent), owner: owner)
        if failure == "compatibility" {
            guard case .error = response else { Issue.record("Missing tool support must fail before admission"); return }
            #expect(runtime.placements.pendingCount == 0 && terminals.starts.isEmpty)
            #expect(runtime.state.repos[0].worktrees.count == 1)
            return
        }
        let help = try await GitRunner.captureAll(args: ["worktree", "add", "-h"], at: root.path)
        if !(help.stdout + help.stderr).contains("relative-paths") {
            guard case .error = response else { Issue.record("Unsupported Git must fail before admission"); return }
            #expect(terminals.starts.isEmpty && runtime.placements.pendingCount == 0)
            return
        }
        let completed = try await completedPlacement(runtime, id: id, owner: owner)
        guard case .placement(let record) = completed else { Issue.record("Placement failed: \(response)"); return }
        if failure == "up" || failure == "exec" {
            #expect(record.state == .outcomeUnknown)
            #expect(record.environment == nil && terminals.starts.isEmpty)
            #expect(record.message?.contains(failure == "up" ? "lifecycle" : "git-access") == true)
            try await runtime.deleteWorktree(intent.worktreePath)
            let cleanup = await executor.calls
            #expect(cleanup.contains { $0.contains("label=graftty.placement=" + id.uuidString.lowercased()) })
            #expect(cleanup.contains { $0.starts(with: ["docker", "stop"]) })
            #expect(cleanup.contains { $0.starts(with: ["docker", "rm"]) })
            return
        }
        #expect(record.state == .created)
        let environment = try #require(record.environment)
        #expect(!environment.agentReady)
        #expect(environment.workspace == intent.worktreePath)
        #expect(terminals.starts.count == 1)
        #expect((terminals.starts[0].env["GRAFTTY_INITIAL_COMMAND"] ?? terminals.starts[0].argv.joined(separator: " ")).contains("devcontainer"))
        let restored = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake())
        let spawned = restored.spawn(session: PaneSessionID(), path: intent.worktreePath)
        #expect((spawned.env["GRAFTTY_INITIAL_COMMAND"] ?? spawned.argv.joined(separator: " ")).contains(environment.containerID))
        // IOS-11.33: the container's shell cannot open a path the host writes.
        let engineConfig = ZmxAttachEngine.Config(zmxExecutable: URL(fileURLWithPath: "/usr/bin/false"),
            zmxDir: root, sessionName: spawned.sessionName, spawnConfiguration: spawned)
        #expect(!ZmxAttachEngine(config: engineConfig).sharesHostFileSystem)
        #expect(!PagedZmxAttachEngine(config: engineConfig).sharesHostFileSystem)
        let custom = restored.spawn(session: PaneSessionID(), path: intent.worktreePath, command: "printf 'project command'")
        let customCommand = custom.env["GRAFTTY_INITIAL_COMMAND"] ?? custom.argv.joined(separator: " ")
        #expect(customCommand.contains(environment.containerID) && customCommand.contains("project command"))
        let dirtyFile = URL(fileURLWithPath: intent.worktreePath).appendingPathComponent(".devcontainer/devcontainer.json")
        let original = try Data(contentsOf: dirtyFile)
        try Data(#"{"image":"changed:test"}"#.utf8).write(to: dirtyFile)
        await #expect(throws: (any Error).self) { try await runtime.deleteWorktree(intent.worktreePath) }
        #expect(runtime.state.worktree(forPath: intent.worktreePath) != nil)
        #expect(await !executor.calls.contains { $0.starts(with: ["docker", "stop"]) })
        #expect(await !executor.calls.contains { $0.starts(with: ["docker", "rm"]) })
        try original.write(to: dirtyFile)
        if failure == "cancel-delete" {
            await executor.onNextStop {
                // A writer dirties the worktree after preflight but before Git removal.
                try Data("changed during stop".utf8).write(to: dirtyFile)
                withUnsafeCurrentTask { $0?.cancel() }
            }
            let deletion = Task { try await runtime.deleteWorktree(intent.worktreePath) }
            await #expect(throws: (any Error).self) { try await deletion.value }
            #expect(await executor.successfulRestarts == 1)
            #expect(runtime.state.worktree(forPath: intent.worktreePath) != nil)
            #expect(FileManager.default.fileExists(atPath: intent.worktreePath))
            return
        }
        if failure == "cleanup" {
            await #expect(throws: (any Error).self) { try await runtime.deleteWorktree(intent.worktreePath) }
            #expect(runtime.state.worktree(forPath: intent.worktreePath) == nil)
        } else { try await runtime.deleteWorktree(intent.worktreePath) }
        let calls = await executor.calls
        #expect(calls.contains { $0.starts(with: ["docker", "stop"]) })
        #expect(calls.contains { $0.starts(with: ["docker", "rm"]) })
        guard case .placement(let released) = await runtime.place(.status(operationID: id), owner: owner) else { Issue.record("Missing result"); return }
        #expect(released.state == .released)
        if failure == "cleanup" { #expect(released.message?.contains("cleanup of stopped container") == true) }
    }

    @Test func userPromptHandoffPersistsAndPublishesHistory() throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        try handoff.progress(worktree: root.path, agentID: "agent", runtime: .codex,
            sessionID: "session", userPrompt: "yes, implement it")
        try runtime.consumeAttentionActivities(handoff: handoff)
        #expect(runtime.state.repos[0].worktrees[0].history?.inputs.first?.text == "yes, implement it")
        #expect(try AppState.load(from: root).repos[0].worktrees[0].history?.inputs.count == 1)
        #expect(runtime.snapshot().first?.sidebar?.history?.inputs.count == 1)
        try runtime.consumeAttentionActivities(handoff: handoff)
        #expect(runtime.state.repos[0].worktrees[0].history?.inputs.count == 1)
    }

    @Test("@spec LAYOUT-2.153: When a remote client changes a repository's worktree order mode, the owning host shall persist the mode for older clients while publishing temporary worktrees by recent activity and preserving pinned order and the saved manual order.")
    func remoteOrderPersistsAndPublishesHostOrder() async throws {
        let (root, config, initial) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var state = initial
        var pinned = WorktreeEntry(path: root.path + "/.worktrees/role", branch: "role")
        pinned.isPinned = true
        var older = WorktreeEntry(path: root.path + "/.worktrees/older", branch: "older")
        older.attention = Attention(text: "Older", timestamp: Date(timeIntervalSince1970: 100))
        var newer = WorktreeEntry(path: root.path + "/.worktrees/newer", branch: "newer")
        newer.attention = Attention(text: "Newer", timestamp: Date(timeIntervalSince1970: 200))
        state.repos[0].worktrees += [pinned, older, newer]
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        func request(_ mode: String, repository: String) throws -> WorktreeManagementRequest {
            let json: [String: String] = ["type": "set_worktree_order", "repositoryID": repository, "mode": mode]
            return try JSONDecoder().decode(WorktreeManagementRequest.self, from: JSONSerialization.data(withJSONObject: json))
        }
        #expect(await runtime.manage(try request("recentActivity", repository: root.path)) == .ok)
        #expect(runtime.state.repos[0].worktrees == state.repos[0].worktrees)
        #expect(try AppState.load(from: root).repos[0].worktreeOrderMode == .recentActivity)
        #expect(runtime.snapshot().map(\.path) == [root.path, pinned.path, newer.path, older.path])
        guard case .snapshot(_, let sidebar, _) = runtime.panesMessage() else { Issue.record("Missing snapshot"); return }
        let metadata = try #require(sidebar?.projects.first)
        let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(metadata)) as? [String: Any])
        #expect(json["worktreeOrderMode"] as? String == "recentActivity")
        #expect(await runtime.manage(try request("manual", repository: root.path)) == .ok)
        #expect(runtime.snapshot().map(\.path) == [root.path, pinned.path, newer.path, older.path])
        #expect(try AppState.load(from: root).repos[0].worktreeOrderMode == .manual)
        guard case .error = await runtime.manage(try request("recentActivity", repository: "/missing")) else {
            Issue.record("Unknown repository must fail"); return
        }
        #expect(runtime.state.repos == state.repos)
    }

    @Test("@spec REMOTE-22.66: While a headless host publishes its projects, the application shall give each an id unique to that host, so two hosts with the same checkout path stay separate members of a merged project.")
    func projectIDsDifferBetweenHostsWithTheSamePath() throws {
        let (root, config, state) = try fixture()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        runtime.origin = WorktreeOrigin(deviceID: .init(value: "box"), deviceLabel: "box", relayDepth: 0)
        guard case .snapshot(let rows, let sidebar, _) = runtime.panesMessage() else { Issue.record("Missing snapshot"); return }
        let project = try #require(sidebar?.projects.first)
        #expect(project.id == "box:\(root.path)")
        #expect(project.repositoryID == root.path)
        #expect(rows.first?.sidebar?.projectID == project.id)
    }

    @Test func aNewPinGetsARankWithoutWaitingForTheOriginCheck() async throws {
        let (root, config, state) = try fixture()
        var seeded = state
        seeded.repos[0].worktrees.append(WorktreeEntry(path: root.appendingPathComponent("pin").path, branch: "pin"))
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: seeded)
        await runtime.refreshProjectIcons()
        runtime.state.repos[0].worktrees[1].isPinned = true
        await runtime.refreshProjectIcons()
        #expect(runtime.state.repos[0].worktrees[1].pinnedRank != nil)
    }

    @Test func failedOrderPersistenceLeavesHostSnapshotUnchanged() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        // Block atomic state-file replacement without depending on Unix permissions.
        let blocked = root.appendingPathComponent("state.json")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: blocked.appendingPathComponent("entry"))
        guard case .error = await runtime.manage(.setWorktreeOrder(repositoryID: root.path, mode: .recentActivity)) else {
            Issue.record("Expected persistence failure"); return
        }
        #expect(runtime.state == state)
        guard case .snapshot(_, let sidebar, _) = runtime.panesMessage() else { Issue.record("Missing snapshot"); return }
        #expect(sidebar?.projects.first?.worktreeOrderMode == .manual)
    }

    @Test("@spec REMOTE-22.18: When a headless host has a project image, the application shall advertise its revision and serve its bytes only for the registered repository and matching revision.")
    func servesProjectLogo() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aD1sAAAAASUVORK5CYII=")!
        try Data("version https://git-lfs.github.com/spec/v1".utf8).write(to: root.appendingPathComponent("favicon.ico"))
        try image.write(to: root.appendingPathComponent("favicon.png"))
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        await runtime.refreshProjectIcons()
        let revision = ProjectIconDiscovery.revision(image)
        #expect(await runtime.manage(.projectIcon(repositoryID: root.path, revision: revision)) == .icon(image))
        #expect(await runtime.manage(.projectIcon(repositoryID: root.path, revision: "stale")) == .icon(nil))
        #expect(await runtime.manage(.projectIcon(repositoryID: root.deletingLastPathComponent().path, revision: revision)) == .icon(nil))
        guard case .snapshot(_, let sidebar, _) = runtime.panesMessage() else { Issue.record("Missing snapshot"); return }
        #expect(sidebar?.projects.first?.iconRevision == revision)
        runtime.state.repos[0].iconOverride = .initials("AB")
        guard case .snapshot(_, let initials, _) = runtime.panesMessage() else { Issue.record("Missing snapshot"); return }
        #expect(initials?.projects.first?.initials == "AB")
        #expect(initials?.projects.first?.iconRevision == nil)
        #expect(await runtime.manage(.projectIcon(repositoryID: root.path, revision: revision)) == .icon(nil))
        runtime.state.repos[0].iconOverride = .image(image)
        await runtime.refreshProjectIcons()
        #expect(await runtime.manage(.projectIcon(repositoryID: root.path, revision: revision)) == .icon(image))
        runtime.state.repos.removeAll()
        #expect(await runtime.manage(.projectIcon(repositoryID: root.path, revision: revision)) == .icon(nil))
    }

    @Test("@spec REMOTE-22.1: When a headless host opens a worktree, the application shall start and persist its zmx pane without waiting for a visible client.")
    func opensWithoutViewer() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, initialState: state)
        let session = try await runtime.openWorktree(root.path, command: "echo ready")
        #expect(terminals.starts.count == 1)
        #expect(terminals.starts.first?.env["GRAFTTY_INITIAL_COMMAND"] == "echo ready")
        let saved = try AppState.load(from: root)
        #expect(saved.worktree(forPath: root.path)?.state == .running)
        #expect(saved.worktree(forPath: root.path)?.paneSessions.values.map(ZmxLauncher.sessionName(for:)) == [session])
    }

    @Test("@spec REMOTE-22.2: When a headless host restarts, the application shall retain saved pane session IDs and reuse surviving zmx sessions without rerunning startup commands.")
    func restoresSurvivingSessions() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let first = try HeadlessHostRuntime(configuration: config, terminals: terminals, initialState: state)
        let session = try await first.openWorktree(root.path, command: "echo first")
        let restored = try HeadlessHostRuntime(configuration: config, terminals: terminals)
        try await restored.restore()
        #expect(terminals.starts.count == 1)
        #expect(restored.sessions().map(\.name) == [session])
        #expect(restored.snapshot().first?.layout != nil)
    }

    @Test("@spec REMOTE-24.26: When a viewer asks a headless host to close a pane only if it is idle, the host shall name the running process or agent and keep the pane, and shall close it when the viewer repeats the request without that condition.")
    func closeRefusesWhileAProcessRuns() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, initialState: state)
        let first = try await runtime.openWorktree(root.path)
        let second = try await runtime.splitPane(target: first, direction: .right)
        runtime.sessionForegroundProcess = { _ in .running(name: "node") }
        guard case .error(PaneControlResponse.runningProcessCode, let message) =
                await runtime.control(.close(target: second, confirmIfRunning: true)) else {
            Issue.record("The host closed a busy pane")
            return
        }
        #expect(message.contains("node"))
        #expect(terminals.killed.isEmpty)
        // An unreadable shell closes, but an agent in it is still worth asking about.
        runtime.sessionForegroundProcess = { _ in .unknown }
        #expect(try await runtime.runningWork(in: second) == nil)
        var agent = ManagedAgent(name: "Checkout fixer", provider: .codex, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: false)
        agent.paneSlotID = try runtime.resolve(second).1
        runtime.state.repos[0].worktrees[0].agents.append(agent)
        #expect(try await runtime.runningWork(in: second)?.name == "Checkout fixer")
        runtime.state.repos[0].worktrees[0].agents.removeAll()
        #expect(await runtime.control(.close(target: second)) == .ok)
        runtime.sessionForegroundProcess = { _ in .idle }
        #expect(await runtime.control(.close(target: first, confirmIfRunning: true)) == .ok)
        #expect(terminals.killed == [second, first])
    }

    /// zmx writes the shell's PID to a session's log once, then wipes the log at 2 MB.
    @Test func closeRefusesWhenTheSessionLogLostItsPID() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, initialState: state)
        let session = try await runtime.openWorktree(root.path)
        // The test runner is a live process that is not a shell.
        terminals.pids = [session: ProcessInfo.processInfo.processIdentifier]
        guard case .error(PaneControlResponse.runningProcessCode, _) =
                await runtime.control(.close(target: session, confirmIfRunning: true)) else {
            Issue.record("The host closed a busy pane")
            return
        }
        #expect(terminals.killed.isEmpty)
    }

    @Test("@spec REMOTE-22.3: When a headless host splits, resizes, or closes a pane, the application shall persist the layout and terminate only the explicitly closed zmx session.")
    func paneLifecycle() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, initialState: state)
        let first = try await runtime.openWorktree(root.path)
        let second = try await runtime.splitPane(target: first, direction: .right)
        #expect(runtime.sessions().count == 2)
        #expect(await runtime.control(.resize(target: first, direction: .right, amount: 10, viewportExtent: 100)) == .ok)
        try await runtime.closePane(target: second)
        #expect(terminals.killed == [second])
        #expect(runtime.sessions().map(\.name) == [first])
        let saved = try AppState.load(from: root)
        #expect(saved.worktree(forPath: root.path)?.splitTree.leafCount == 1)
    }

    @Test("@spec REMOTE-22.40: When a headless host publishes a pane that has not reported a title, the application shall send an empty title, as Mac hosts do, so clients apply their own untitled-pane fallback (IOS-4.10) instead of a host-supplied placeholder.")
    func untitledPanePublishesEmptyTitle() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let session = try await runtime.openWorktree(root.path)
        let leaves = runtime.snapshot().first?.layout?.leaves ?? []
        #expect(leaves.map(\.sessionName) == [session])
        #expect(leaves.map(\.title) == [""])
        #expect(leaves.map(\.displayTitle) == ["shell"])
    }

    @Test("@spec REMOTE-22.41: If a headless host worktree has no on-disk checkout, then the application shall omit its cached divergence stats from the published row.")
    func staleWorktreeOmitsCachedStats() throws {
        let (root, config, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let gone = root.appendingPathComponent(".worktrees/gone").path
        let state = AppState(repos: [RepoEntry(path: root.path, displayName: "project", worktrees: [
            WorktreeEntry(path: root.path, branch: "main"),
            WorktreeEntry(path: gone, branch: "gone", state: .stale),
        ])])
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let stats = WorktreeWireStats(ahead: 2, behind: 0, hasUncommittedChanges: true, baseRef: "origin/main")
        runtime.worktreeStats = [root.path: stats, gone: stats]
        let rows = Dictionary(uniqueKeysWithValues: runtime.snapshot().map { ($0.path, $0) })
        #expect(rows[root.path]?.stats == stats)
        #expect(rows[gone]?.state == .stale)
        #expect(rows[gone]?.stats == nil)
    }

    @Test("@spec REMOTE-22.4: If headless pane startup fails, then the application shall preserve the prior persisted layout and return an error.")
    func failedSplitDoesNotPublishPane() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, initialState: state)
        let session = try await runtime.openWorktree(root.path)
        terminals.failStart = true
        await #expect(throws: (any Error).self) { try await runtime.splitPane(target: session, direction: .down) }
        #expect(runtime.sessions().count == 1)
        #expect(try AppState.load(from: root).worktree(forPath: root.path)?.splitTree.leafCount == 1)
    }

    @Test("@spec REMOTE-22.17: When notifications, pin changes, or attention acknowledgements arrive while a headless pane starts, the application shall preserve those updates when publishing the opened or split pane.",
          arguments: [false, true], ["notify", "pin", "acknowledge"])
    func paneStartupPreservesConcurrentUpdates(split: Bool, update: String) async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, initialState: state)
        let first = split ? try await runtime.openWorktree(root.path) : nil
        #expect(await runtime.handle(.notify(path: root.path, text: "original")) == .ok)
        // Deliver requests while the runtime is awaiting terminal startup.
        terminals.duringStart = {
            switch update {
            case "notify":
                #expect(await runtime.handle(.notify(path: root.path, text: "new")) == .ok)
            case "pin":
                #expect(await runtime.handle(.setWorktreePinned(worktreePath: root.path, isPinned: true)) == .ok)
            default:
                #expect(await runtime.manage(.acknowledge(worktreeID: root.path, paneID: nil)) == .ok)
            }
        }
        if let first { _ = try await runtime.splitPane(target: first, direction: .right) }
        else { _ = try await runtime.openWorktree(root.path) }
        terminals.duringStart = nil
        for result in [runtime.state, try AppState.load(from: root)] {
            let worktree = try #require(result.worktree(forPath: root.path))
            #expect(worktree.state == .running)
            #expect(worktree.splitTree.leafCount == (split ? 2 : 1))
            #expect(worktree.isPinned == (update == "pin"))
            #expect(worktree.attention?.text == (update == "acknowledge" ? nil : update == "notify" ? "new" : "original"))
        }
    }
    @Test("@spec REMOTE-22.5: When a headless host receives local team messages and agent hooks, the application shall persist inbox messages, publish a reported brief immediately, and expose its completion attention on the next stopped turn.")
    func teamAndAttention() async throws {
        let (root, config, initial) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let peerPath = root.appendingPathComponent("peer").path
        var state = initial
        state.repos[0].worktrees.append(WorktreeEntry(path: peerPath, branch: "peer"))
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        #expect(await runtime.handle(.teamSend(callerWorktree: root.path, recipient: peerPath, text: "hello peer", priority: .normal)) == .ok)
        let stored = try TeamInbox(rootDirectory: config.stateDirectory.appendingPathComponent("team-inbox")).messages(teamID: root.path)
        #expect(stored.map(\.body) == ["hello peer"])
        let recap = AttentionRecap(title: "Host running", completed: "Started panes", next: "Connect viewer", need: "Review host?", emoji: "🖥️")
        #expect(await runtime.handle(.attentionReport(callerWorktree: root.path, callerAgentID: "codex-test", recap: recap)) == .ok)
        _ = await runtime.handle(.teamHook(callerWorktree: root.path, callerAgentID: "codex-test", runtime: .codex,
            event: .stop, sessionID: "test", paneSessionName: nil, stopHookActive: false, turnID: "turn-1"))
        let firstStop = runtime.state.worktree(forPath: root.path)?.unseenAgentStop
        _ = await runtime.handle(.teamHook(callerWorktree: root.path, callerAgentID: "codex-test", runtime: .codex,
            event: .stop, sessionID: "test", paneSessionName: nil, stopHookActive: false, turnID: "turn-1"))
        #expect(runtime.state.worktree(forPath: root.path)?.unseenAgentStop == firstStop)
        #expect(runtime.state.worktree(forPath: root.path)?.unseenAgentStop?.recap == recap)
        #expect(runtime.snapshot().first?.sidebar?.unseenAgentStop?.recap == recap)
        #expect(try AppState.load(from: root).worktree(forPath: root.path)?.emoji == "🖥️")
    }

    // MARK: - Shared control dispatcher (ControlRequestCore) behavior on Linux

    private func runningRuntime() async throws -> (URL, HeadlessHostRuntime, String) {
        let (root, config, state) = try fixture()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let session = try await runtime.openWorktree(root.path)
        return (root, runtime, session)
    }

    private func hook(_ runtime: HeadlessHostRuntime, _ path: String, _ provider: TeamHookRuntime = .codex,
                      _ event: TeamHookEvent, session: String? = "s1", pane: String? = nil,
                      reason: AgentHookAttentionReason? = nil, agent: String? = "codex-test") async -> ResponseMessage {
        await runtime.handle(.teamHook(callerWorktree: path, callerAgentID: agent, runtime: provider, event: event,
            sessionID: session, paneSessionName: pane, attentionReason: reason, stopHookActive: true))
    }

    @Test("@spec REMOTE-22.42: When a headless host receives an attention-only provider hook, the application shall answer an empty hook output without consulting the team inbox, even for an untracked worktree.")
    func attentionOnlyHookFastPath() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        for event: TeamHookEvent in [.preToolUse, .permissionRequest, .userPromptSubmit, .postToolUseFailure, .postToolUse] {
            #expect(await hook(runtime, "/untracked/worktree", .codex, event) == .teamHookOutput("{}"))
        }
    }

    @Test("@spec REMOTE-22.43: When a headless host receives a provider hook for a pane in the caller's worktree, the application shall publish that pane busy from prompt submission through tool use and idle at a stop, a session start, or a blocking attention reason, and shall ignore panes outside the caller's worktree.")
    func hookLivenessMatchesMac() async throws {
        let (root, runtime, session) = try await runningRuntime()
        defer { try? FileManager.default.removeItem(at: root) }
        func busy() -> Bool? {
            guard case .leaf(_, _, _, let isBusy, _, _)? = runtime.snapshot().first?.layout else { return nil }
            return isBusy
        }
        _ = await hook(runtime, root.path, .claude, .userPromptSubmit, pane: session)
        #expect(busy() == true)
        _ = await hook(runtime, root.path, .claude, .postToolUse, pane: session)
        #expect(busy() == true)
        _ = await hook(runtime, root.path, .claude, .preToolUse, pane: session, reason: .permission)
        #expect(busy() == false)
        _ = await hook(runtime, root.path, .claude, .preToolUse, pane: session)
        _ = await hook(runtime, root.path, .claude, .sessionStart, pane: session)
        #expect(busy() == false)
        // A hook naming another worktree's pane does not mark this pane busy.
        _ = await hook(runtime, "/elsewhere", .claude, .userPromptSubmit, pane: session)
        #expect(busy() == false)
    }

    @Test("@spec REMOTE-22.44: When a headless host renders session-start instructions for the main checkout, the application shall key them by the repository's refreshed default branch, falling back to the saved hint.")
    func sessionStartUsesRefreshedDefaultBranch() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent(".graftty/trunk", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try "Trunk role: keep the release green.".write(to: directory.appendingPathComponent("GRAFTTY.md"), atomically: true, encoding: .utf8)
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        runtime.remoteBranchStore.recordSnapshot(RemoteBranchSnapshot(defaultBranch: "trunk"), for: root.path)
        guard case .teamHookOutput(let output) = await hook(runtime, root.path, .claude, .sessionStart) else {
            Issue.record("expected session-start hook output")
            return
        }
        // Keyed by the stale hint, the file would still render, but as an
        // unclaimed file rather than the main checkout's own role.
        #expect(output.contains("Your instructions:"), "\(output)")
        #expect(output.contains("Trunk role: keep the release green."))
        #expect(!output.contains("Instruction files matching no current worktree"), "\(output)")
    }

    /// Without the link, every client falls back to a document made from the question itself.
    @Test func stoppedQuestionsGainASavedDocument() async throws {
        let (root, config, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        // Files in the host's own state directory are never published, so the worktree lives elsewhere.
        let (project, _, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: project) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let session = try await runtime.openWorktree(project.path)
        try Data("The plan".utf8).write(to: project.appendingPathComponent("plan.md"))
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        func ask(_ files: [String]?, message: String) async throws -> [RemoteOpenOffer] {
            try handoff.progress(worktree: project.path, agentID: "agent", runtime: .codex, sessionID: "session",
                                 userPrompt: "Next", startsTurn: true)
            try runtime.consumeAttentionActivities(handoff: handoff)
            var recap = AttentionRecap(title: "Plan", completed: "Ready", next: "Build", need: "Approve \(message)")
            recap.files = files
            try handoff.stage(recap, worktree: project.path, agentID: "agent")
            _ = try handoff.stop(worktree: project.path, agentID: "agent", runtime: .codex, sessionID: "session",
                paneSessionName: session, stopHookActive: true, finalMessage: .init(text: message, timestamp: Date().timeIntervalSinceReferenceDate))
            try runtime.consumeAttentionActivities(handoff: handoff)
            func link() -> UUID? { runtime.state.worktree(forPath: project.path)?.unseenAgentStop?.questionPreviewID }
            for _ in 0..<500 where link() == nil { try await Task.sleep(for: .milliseconds(10)) }
            let id = try #require(link())
            #expect(try AppState.load(from: root).worktree(forPath: project.path)?.unseenAgentStop?.questionPreviewID == id)
            return await runtime.previewStore.list(worktree: project.path, now: Date()).filter { $0.previewGroupID == id }
        }
        #expect(try await ask(["plan.md"], message: "First").map(\.filename) == ["plan.md"])
        #expect(try await ask(nil, message: "The whole answer").map(\.filename) == ["Last message.md"])
    }

    @Test("@spec REMOTE-22.45: When a headless host records a provider's stopped turn, the application shall label it with the provider's display name and drop a stop older than that session's recorded progress.")
    func stoppedTurnMatchesMac() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        // No stop is recorded yet, so only the session's progress can drop
        // the stale stop (not the newer-recorded-stop rule).
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        try handoff.progress(worktree: root.path, agentID: "codex-late", runtime: .codex, sessionID: "late")
        try runtime.consumeAttentionActivities(handoff: handoff)
        try handoff.stage(AttentionRecap(title: "Stale", completed: "Old", next: "None", emoji: "🧊"),
            worktree: root.path, agentID: "codex-late")
        _ = try handoff.stop(worktree: root.path, agentID: "codex-late", runtime: .codex, sessionID: "late",
            paneSessionName: nil, stopHookActive: false, stoppedAt: Date(timeIntervalSinceNow: -3600))
        try runtime.consumeAttentionActivities(handoff: handoff)
        #expect(runtime.state.worktree(forPath: root.path)?.lastAgentStop == nil)

        _ = await hook(runtime, root.path, .codex, .stop)
        #expect(runtime.state.worktree(forPath: root.path)?.lastAgentStop?.agentName == "Codex")
    }

    @Test("@spec REMOTE-22.46: When a headless host receives provider hooks for a session that raised blocking attention, the application shall keep that attention through PreToolUse and clear it on PostToolUseFailure.")
    func hookAttentionTransitionsMatchMac() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        _ = await hook(runtime, root.path, .codex, .permissionRequest, reason: .permission)
        #expect(runtime.state.worktree(forPath: root.path)?.attention?.source == .agentStop)
        _ = await hook(runtime, root.path, .codex, .preToolUse)
        #expect(runtime.state.worktree(forPath: root.path)?.attention?.source == .agentStop)
        _ = await hook(runtime, root.path, .codex, .postToolUseFailure)
        #expect(runtime.state.worktree(forPath: root.path)?.attention == nil)
        #expect(try AppState.load(from: root).worktree(forPath: root.path)?.attention == nil)
    }

    @Test("@spec REMOTE-22.47: When a headless host receives a notification with an auto-clear duration, the application shall store the normalized duration on the attention it persists.")
    func notifyStoresNormalizedAutoClear() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        #expect(await runtime.handle(.notify(path: root.path, text: "Later", clearAfter: 1_000_000)) == .ok)
        #expect(try AppState.load(from: root).worktree(forPath: root.path)?.attention?.clearAfter == Attention.clearAfterMaxSeconds)
    }

    @Test("@spec AGENT-6.78: If a terminal driver accepts agent teardown but the session remains alive, then the application shall preserve its pane mapping and cleanup obligation.")
    func closeVerifiesProcessExitBeforeRemovingPane() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let driver = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: driver, initialState: state)
        let session = try await runtime.openWorktree(root.path)
        driver.leavesSessionAliveAfterKill = true
        await #expect(throws: (any Error).self) { try await runtime.closePane(target: session) }
        #expect(runtime.state.worktree(forPath: root.path)?.paneSlot(forSessionName: session) != nil)
    }

    @Test("The headless host advertises every control capability except remote worktrees and Mac project registration")
    func headlessCapabilities() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        #expect(await runtime.handle(.capabilities) == .capabilities([
            "agent_model", "managed_agents", "agent_prompt_staging", "pane_agent", "worktree_base", "worktree_create_idempotency", "worktree_remove",
            "worktree_pinned_removal", "worktree_pin", "worktree_list", "attention_control", "worktree_remove_preflight",
        ]))
        #expect(await runtime.handle(.paneAgentCapability) == .ok)
        #expect(await runtime.handle(.remoteWorktreeCapability) == .error("operation is unavailable on this host"))
        #expect(await runtime.handle(.projectAddCapability) == .error("operation is unavailable on this host"))
    }

    @Test("@spec REMOTE-22.48: When a headless host receives a team send or message for a graftty-mac address, the application shall forward it to the paired peer only for a tracked caller.")
    func remoteTeamMessagesForward() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        var forwarded: [TeamSendRequest] = []
        runtime.remoteTeamSender = { request in forwarded.append(request); return .ok }
        let address = "graftty-mac://peer-device/Users/me/project"
        #expect(await runtime.handle(.teamSend(callerWorktree: root.path, recipient: address, text: "hi", priority: .normal)) == .ok)
        #expect(await runtime.handle(.teamSend(callerWorktree: root.path, callerAgentID: "codex-test", recipient: address,
            text: "urgent", priority: .urgent)) == .ok)
        #expect(forwarded == [
            TeamSendRequest(callerWorktree: root.path, callerAgentID: nil, recipient: address, text: "hi", priority: .normal),
            TeamSendRequest(callerWorktree: root.path, callerAgentID: "codex-test", recipient: address, text: "urgent",
                            priority: .urgent),
        ])
        #expect(await runtime.handle(.teamSend(callerWorktree: "/untracked", recipient: address, text: "x", priority: .normal))
            == .error(TeamInboxRequestError.callerNotTracked.description))
        #expect(forwarded.count == 2)
    }

    @Test("@spec REMOTE-22.49: When a headless host receives a provider hook without a caller agent ID, the application shall resolve the agent from the provider session's presence record before delivering its targeted messages.")
    func hookResolvesAgentFromPresence() async throws {
        let (root, config, initial) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let peerPath = root.appendingPathComponent("peer").path
        var state = initial
        state.repos[0].worktrees.append(WorktreeEntry(path: peerPath, branch: "peer"))
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let agentID = "claude-0123456789ab"
        try TeamPresenceStorage(rootDirectory: config.stateDirectory.appendingPathComponent("teams")).write(TeamPresenceRecord(
            teamID: root.path, worktree: root.path, runtime: .claude, paneSessionName: nil, pid: getpid(),
            registeredAt: Date(), runtimeSessionID: "native-session", agentID: agentID))
        #expect(await runtime.handle(.teamSend(callerWorktree: peerPath, recipient: "\(root.path)#\(agentID)",
            text: "for the exact agent", priority: .urgent)) == .ok)
        guard case .teamHookOutput(let output) = await hook(runtime, root.path, .claude, .postToolUse,
            session: "native-session", agent: nil) else {
            Issue.record("expected hook output")
            return
        }
        #expect(output.contains("for the exact agent"), "\(output)")
    }

    @Test("@spec REMOTE-22.6: When a headless host registers a repository, the application shall discover its Git worktrees and persist one canonical registration.")
    func registration() async throws {
        let (root, config, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await GitRunner.run(args: ["init", "--initial-branch=main"], at: root.path)
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake())
        let first = try await runtime.registerRepository(root.path)
        let second = try await runtime.registerRepository(root.path + "/.")
        #expect(first.id == second.id)
        #expect(runtime.state.repos.count == 1)
        let saved = try AppState.load(from: root)
        let expectedPath = CanonicalPath.canonicalize(root.path)
        #expect(saved.repos.first?.worktrees.first?.path == expectedPath)
        await #expect(throws: (any Error).self) {
            try await runtime.createWorktree(repository: root.path, name: "../outside", branch: "bad")
        }
    }

    @Test("@spec REMOTE-22.7: When a headless host shuts down, the application shall detach clients while preserving zmx sessions for restart.")
    func shutdownPreservesSessions() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, initialState: state)
        let session = try await runtime.openWorktree(root.path)
        try await runtime.shutdown()
        #expect(terminals.killed.isEmpty)
        #expect(terminals.live.contains(session))
        #expect(try AppState.load(from: root).worktree(forPath: root.path)?.state == .running)
    }

    @Test("@spec AGENT-2.9: When provider activity arrives through the durable file handoff, the application shall update the tracked pane's busy state using the original hook event and attention reason while leaving legacy progress without hook metadata unchanged.", arguments: [TeamHookRuntime.codex, .claude])
    func fileProgressUpdatesRunningActivity(provider: TeamHookRuntime) async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let pane = try await runtime.openWorktree(root.path)
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))

        // Exercise the sandbox fallback without sending any socket hook.
        func progress(_ event: TeamHookEvent, paneSessionName: String, at date: Date = Date()) throws {
            try handoff.progress(worktree: root.path, agentID: "agent", runtime: provider,
                sessionID: "session", progressedAt: date, paneSessionName: paneSessionName, hookEvent: event)
            try runtime.consumeAttentionActivities(handoff: handoff)
        }

        try progress(.sessionStart, paneSessionName: pane)
        #expect(runtime.agentLiveness.livenessBySession[pane] == .idle)
        try progress(.userPromptSubmit, paneSessionName: pane)
        #expect(runtime.agentLiveness.livenessBySession[pane] == .busy)
        #expect(SidebarActivityFilter.running.apply(to: SidebarProjection.activity(runtime.snapshot())).count == 1)
        try handoff.progress(worktree: root.path, agentID: "agent", runtime: provider, sessionID: "session")
        try runtime.consumeAttentionActivities(handoff: handoff)
        #expect(runtime.agentLiveness.livenessBySession[pane] == .busy)
        _ = try handoff.stop(worktree: root.path, agentID: "agent", runtime: provider,
            sessionID: "session", paneSessionName: pane, stopHookActive: true)
        try runtime.consumeAttentionActivities(handoff: handoff)
        #expect(runtime.agentLiveness.livenessBySession[pane] == .idle)
        #expect(SidebarActivityFilter.running.apply(to: SidebarProjection.activity(runtime.snapshot())).isEmpty)
        try progress(.postToolUse, paneSessionName: pane)
        #expect(runtime.agentLiveness.livenessBySession[pane] == .busy)
        try progress(.postToolUseFailure, paneSessionName: "untracked-pane")
        #expect(runtime.agentLiveness.livenessBySession["untracked-pane"] == nil)
        let older = Date().addingTimeInterval(-60)
        runtime.agentLiveness.recordHook(runtime: provider, event: .stop, sessionID: "session",
            paneSessionName: pane, attentionReason: nil)
        try progress(.postToolUse, paneSessionName: pane, at: older)
        #expect(runtime.agentLiveness.livenessBySession[pane] == .idle)
        runtime.agentLiveness.removePane(pane)
        try progress(.postToolUse, paneSessionName: pane, at: older)
        #expect(runtime.agentLiveness.livenessBySession[pane] == nil)
    }

    /// A sandboxed agent's prompt reaches the host only as a staged progress event (CONTEXT-103).
    @Test func onlyAPromptTheUserWroteDismissesAnAgentsUnreadNotice() async throws {
        let (root, config, initial) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var state = initial
        let key = try #require(AgentHookAttentionIdentity.key(runtime: .claude, sessionID: "session", callerAgentID: "agent"))
        state.repos[0].worktrees[0].recordAgentStop(.init(
            agentName: "Claude", stoppedAt: Date().addingTimeInterval(-60),
            recap: .init(update: .init(attention: .init(kind: .notice, message: "Ready for review."))), providerSessionKey: key))
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        func notices() -> Int? { runtime.state.worktree(forPath: root.path)?.unreadAgentNotices.count }
        #expect(notices() == 1)

        try handoff.progress(worktree: root.path, agentID: "agent", runtime: .claude, sessionID: "session",
            userPrompt: "<graftty-peer-message agent=\"reviewer\">\nLooks good to me.\n</graftty-peer-message>",
            hookEvent: .userPromptSubmit)
        try runtime.consumeAttentionActivities(handoff: handoff)
        #expect(notices() == 1, "A teammate's delivered message is not the user's answer")

        try handoff.progress(worktree: root.path, agentID: "agent", runtime: .claude, sessionID: "session",
            userPrompt: "Ship it.", hookEvent: .userPromptSubmit)
        try runtime.consumeAttentionActivities(handoff: handoff)
        #expect(notices() == 0)
    }

    @Test("@spec AGENT-2.12: When a Claude Stop hook reports a background subagent still in flight, the application shall keep the pane in Running until a later Stop reports no running subagents or a different Claude session starts in that pane.")
    func stopWithRunningSubagentKeepsRunningActivity() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let pane = try await runtime.openWorktree(root.path)
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        func running() -> Int { SidebarActivityFilter.running.apply(to: SidebarProjection.activity(runtime.snapshot())).count }

        try handoff.progress(worktree: root.path, agentID: "agent", runtime: .claude, sessionID: "session",
            paneSessionName: pane, hookEvent: .userPromptSubmit)
        try runtime.consumeAttentionActivities(handoff: handoff)
        _ = try handoff.stop(worktree: root.path, agentID: "agent", runtime: .claude, sessionID: "session",
            paneSessionName: pane, stopHookActive: true, turnID: "turn-1", subagentsRunning: true)
        try runtime.consumeAttentionActivities(handoff: handoff)
        #expect(runtime.agentLiveness.livenessBySession[pane] == .busy)
        #expect(running() == 1)

        // The socket path carries the same evidence; the subagent's report-back
        // resumes the main thread, whose final Stop has nothing left in flight.
        runtime.agentLiveness.recordHook(runtime: .claude, event: .stop, sessionID: "session",
            paneSessionName: pane, attentionReason: nil, subagentsRunning: true)
        #expect(runtime.agentLiveness.livenessBySession[pane] == .busy)
        runtime.agentLiveness.recordHook(runtime: .claude, event: .userPromptSubmit, sessionID: "session",
            paneSessionName: pane, attentionReason: nil)
        runtime.agentLiveness.recordHook(runtime: .claude, event: .stop, sessionID: "session",
            paneSessionName: pane, attentionReason: nil)
        #expect(runtime.agentLiveness.livenessBySession[pane] == .idle)
        #expect(running() == 0)
    }

    @Test("@spec AGENT-3.64: When the host is unavailable during a subagent permission hook, the host shall recover requests and completions in event order without updating parent activity.")
    func subagentFileEventsSurviveDowntime() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let pane = try await runtime.openWorktree(root.path)
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        let request = TeamHookRequest(callerWorktree: root.path, runtime: .claude, event: .permissionRequest,
            sessionID: "s", paneSessionName: pane, subagentID: "child", subagentToolCall: "read",
            subagentAttentionReason: .permission)
        var clear = request
        clear.subagentAttentionReason = nil
        let t = Date()
        try handoff.prompt(request, at: t)
        #expect(handoff.hasPendingEventFiles())
        // A failed write must leave the event retryable, even in the same process.
        let file = root.appendingPathComponent("state.json")
        let backup = root.appendingPathComponent("saved-state.json")
        try FileManager.default.moveItem(at: file, to: backup)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try runtime.consumeAttentionActivities(handoff: handoff) }
        #expect(handoff.hasPendingEventFiles())
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: backup, to: file)
        try runtime.consumeAttentionActivities(handoff: handoff)
        let slot = try #require(runtime.state.worktree(forPath: root.path)?.paneSlot(forSessionName: pane))
        let restored = try AppState.load(from: root)
        #expect(restored.worktree(forPath: root.path)?.paneAttention[slot] != nil)
        #expect(runtime.state.worktree(forPath: root.path)?.paneAttention[slot]?.timestamp == t)
        try handoff.prompt(clear, at: t.addingTimeInterval(2))
        try handoff.prompt(request, at: t)
        try runtime.consumeAttentionActivities(handoff: handoff)
        let tree = try #require(runtime.state.worktree(forPath: root.path))
        #expect(tree.paneAttention.isEmpty)
        #expect(tree.agentProgressTimes.isEmpty)
        #expect(!handoff.hasPendingEventFiles())
    }

    @Test("@spec AGENT-3.71: When a provider's prompt hook cannot reach the host, the host shall recover the agent's prompt from the hook's waiting event, count a prompt that arrives both ways once, and end it only through an event that AGENT-3.68 or AGENT-3.69 names.")
    func ownPromptSurvivesDowntime() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let pane = try await runtime.openWorktree(root.path)
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        let slot = try #require(runtime.state.worktree(forPath: root.path)?.paneSlot(forSessionName: pane))
        func isWaiting() throws -> Bool {
            try runtime.consumeAttentionActivities(handoff: handoff)
            return runtime.state.worktree(forPath: root.path)?.promptOwnsInput(in: slot) == true
        }
        func finish(_ call: String, at date: Date) throws {
            try handoff.progress(worktree: root.path, agentID: nil, runtime: .claude, sessionID: "session",
                                 progressedAt: date, hookEvent: .postToolUse, toolCall: call)
        }
        let request = TeamHookRequest(callerWorktree: root.path, runtime: .claude, event: .permissionRequest,
            sessionID: "session", paneSessionName: pane, attentionReason: .permission, toolCall: "asked", promptID: UUID())
        let start = Date()
        try handoff.prompt(request, at: start)
        #expect(try isWaiting())
        _ = await runtime.handle(.teamHook(request))
        try finish("sibling", at: start.addingTimeInterval(60))
        #expect(try isWaiting())
        try finish("asked", at: start.addingTimeInterval(61))
        #expect(try !isWaiting())

        var again = request
        again.promptID = UUID()
        var batch = TeamHookRequest(callerWorktree: root.path, runtime: .claude, event: .permissionRequest,
            sessionID: "session", paneSessionName: pane)
        #expect(throws: (any Error).self) { try handoff.prompt(batch) }
        batch.endsPrompts = true
        try handoff.prompt(batch, at: start.addingTimeInterval(69))
        try handoff.prompt(again, at: start.addingTimeInterval(70))
        #expect(try isWaiting())
        try handoff.prompt(batch, at: start.addingTimeInterval(71))
        #expect(try !isWaiting())
    }

    @Test func agentThatExitsLeavesNoPrompt() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, initialState: state)
        let pane = try await runtime.openWorktree(root.path)
        let slot = try #require(runtime.state.worktree(forPath: root.path)?.paneSlot(forSessionName: pane))
        func isWaiting() -> Bool { runtime.state.worktree(forPath: root.path)?.promptOwnsInput(in: slot) == true }
        func send() async -> ResponseMessage {
            await runtime.handle(.sendPane(path: root.path, index: 1, text: "ls", pressEnter: true))
        }
        let agent = Process()
        agent.executableURL = URL(fileURLWithPath: "/bin/sleep")
        agent.arguments = ["60"]
        try agent.run()
        defer { agent.terminate() }
        let pid = agent.processIdentifier
        try runtime.presence.write(TeamPresenceRecord(teamID: "team", worktree: root.path, runtime: .codex,
            paneSessionName: pane, pid: pid, processStartTimeMicroseconds: ProcessIdentityReader.startTimeMicroseconds(ofPID: pid),
            registeredAt: Date(), runtimeSessionID: "session"))
        _ = await runtime.handle(.teamHook(TeamHookRequest(callerWorktree: root.path, runtime: .codex, event: .preToolUse,
            sessionID: "session", paneSessionName: pane, attentionReason: .question, toolCall: "asked")))
        await runtime.endFinishedPrompts()
        #expect(isWaiting())
        #expect(await send() != .ok)
        agent.terminate()
        agent.waitUntilExit()
        await runtime.endFinishedPrompts()
        #expect(!isWaiting())
        #expect(await send() == .ok)
        #expect(terminals.sent.map(\.text) == ["ls\r"])
    }

    /// Each change republishes every pane to the connected clients.
    @Test func followingPromptsChangesNothingUntilOneEnds() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        var changes = 0
        runtime.onPanesChanged = { changes += 1 }
        await runtime.endFinishedPrompts()
        #expect(changes == 0)
    }

    @Test func queuedStopThatKeepsThePromptDoesNotReportItsPaneBusy() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let pane = try await runtime.openWorktree(root.path)
        let slot = try #require(runtime.state.worktree(forPath: root.path)?.paneSlot(forSessionName: pane))
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        let start = Date()
        try handoff.prompt(TeamHookRequest(callerWorktree: root.path, runtime: .antigravity, event: .preToolUse,
            sessionID: "session", paneSessionName: pane, attentionReason: .question, toolCall: "asked"), at: start)
        _ = try handoff.stop(worktree: root.path, agentID: nil, runtime: .antigravity, sessionID: "session", paneSessionName: pane,
                             stopHookActive: true, subagentsRunning: true, stoppedAt: start.addingTimeInterval(1))
        try runtime.consumeAttentionActivities(handoff: handoff)
        #expect(runtime.state.worktree(forPath: root.path)?.promptOwnsInput(in: slot) == true)
        #expect(runtime.agentLiveness.livenessBySession[pane] != .busy)
    }

    @Test func queuedSiblingProgressDoesNotReportTheWaitingPaneBusy() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let pane = try await runtime.openWorktree(root.path)
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        let start = Date()
        func isBusy(afterFinishing call: String, at date: Date) throws -> Bool {
            try handoff.progress(worktree: root.path, agentID: nil, runtime: .claude, sessionID: "session",
                                 progressedAt: date, paneSessionName: pane, hookEvent: .postToolUse, toolCall: call)
            try runtime.consumeAttentionActivities(handoff: handoff)
            return runtime.agentLiveness.livenessBySession[pane] == .busy
        }
        try handoff.prompt(TeamHookRequest(callerWorktree: root.path, runtime: .claude, event: .permissionRequest,
            sessionID: "session", paneSessionName: pane, attentionReason: .permission, toolCall: "asked"), at: start)
        #expect(try !isBusy(afterFinishing: "sibling", at: start.addingTimeInterval(1)))
        #expect(try isBusy(afterFinishing: "asked", at: start.addingTimeInterval(2)))
    }

    @Test func queuedPromptFromAnotherDirectoryReportsItsPaneWaiting() async throws {
        let (root, config, initial) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var state = initial
        let entered = root.appendingPathComponent("entered").path
        state.repos[0].worktrees.append(WorktreeEntry(path: entered, branch: "entered", state: .running))
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let pane = try await runtime.openWorktree(root.path)
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        let start = Date()
        func isBusy(after event: TeamHookEvent, in worktree: String, reason: AgentHookAttentionReason? = nil, at date: Date) throws -> Bool {
            try handoff.progress(worktree: worktree, agentID: nil, runtime: .claude, sessionID: "session",
                                 progressedAt: date, paneSessionName: pane, hookEvent: event, attentionReason: reason)
            try runtime.consumeAttentionActivities(handoff: handoff)
            return runtime.agentLiveness.livenessBySession[pane] == .busy
        }
        #expect(try isBusy(after: .userPromptSubmit, in: root.path, at: start))
        #expect(try !isBusy(after: .permissionRequest, in: entered, reason: .permission, at: start.addingTimeInterval(1)))
    }

    @Test func fileStopClearsASubagentPromptOnceNoAgentCanOwnIt() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let pane = try await runtime.openWorktree(root.path)
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        _ = runtime.state.recordAgentAttention(callerPath: root.path, callerAgentID: nil, runtime: .claude,
            reason: .permission, sessionID: "session", paneSessionName: pane, subagentID: "teammate", toolCall: "call")
        func prompts() -> Int? { runtime.state.worktree(forPath: root.path)?.paneAttention.count }
        func stop(turnID: String, agentsInFlight: Bool?) throws {
            _ = try handoff.stop(worktree: root.path, agentID: "agent", runtime: .claude, sessionID: "session",
                paneSessionName: pane, stopHookActive: true, turnID: turnID, agentsInFlight: agentsInFlight)
            try runtime.consumeAttentionActivities(handoff: handoff)
        }
        try stop(turnID: "turn-1", agentsInFlight: true)
        #expect(prompts() == 1)
        try stop(turnID: "turn-2", agentsInFlight: nil)
        #expect(prompts() == 1)
        try stop(turnID: "turn-3", agentsInFlight: false)
        #expect(prompts() == 0)
    }

    /// The socket hook is lost while the host restarts, and the replaced session sends no Stop.
    @Test func fileSessionStartClearsTheReplacedSessionsSubagentPrompt() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let pane = try await runtime.openWorktree(root.path)
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        let raised = Date(timeIntervalSinceReferenceDate: 100)
        _ = runtime.state.recordAgentAttention(callerPath: root.path, callerAgentID: nil, runtime: .claude,
            reason: .permission, sessionID: "session", paneSessionName: pane, subagentID: "sub-a", toolCall: "call", now: raised)
        func prompts() -> Int? { runtime.state.worktree(forPath: root.path)?.paneAttention.count }
        func start(_ sessionID: String, at date: Date = Date()) throws {
            try handoff.progress(worktree: root.path, agentID: "agent", runtime: .claude, sessionID: sessionID,
                progressedAt: date, startsTurn: true, paneSessionName: pane, hookEvent: .sessionStart)
            try runtime.consumeAttentionActivities(handoff: handoff)
        }
        try start("session")
        #expect(prompts() == 1, "Compaction keeps the session and its subagents")
        try start("older", at: raised.addingTimeInterval(-1))
        #expect(prompts() == 1, "A start drained late does not replace the session that asked")
        try start("new")
        #expect(prompts() == 0)
    }

    @Test("Waiting hook files remove agents from Running without clearing existing attention", arguments: [AgentHookAttentionReason.question, .planReview, .permission])
    func fileWaitingUpdatesRunningActivity(reason: AgentHookAttentionReason) async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let pane = try await runtime.openWorktree(root.path)
        let provider: TeamHookRuntime = reason == .permission ? .claude : .codex
        let event: TeamHookEvent = reason == .permission ? .permissionRequest : .preToolUse
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        try handoff.progress(worktree: root.path, agentID: "agent", runtime: provider,
            sessionID: "session", paneSessionName: pane, hookEvent: .userPromptSubmit)
        try runtime.consumeAttentionActivities(handoff: handoff)
        #expect(runtime.agentLiveness.livenessBySession[pane] == .busy)
        _ = runtime.state.recordAgentAttention(callerPath: root.path, callerAgentID: "agent", runtime: provider,
            reason: reason, sessionID: "session", paneSessionName: pane)
        let attention = runtime.state.worktree(forPath: root.path)?.paneAttention
        let waitingAt = Date()
        let payload: [String: Any] = ["worktree": root.path, "agentID": "agent", "runtime": provider.rawValue,
            "sessionID": "session", "progressedAt": waitingAt.timeIntervalSinceReferenceDate,
            "paneSessionName": pane, "hookEvent": event.rawValue, "attentionReason": reason.rawValue]
        func queueWaiting() throws {
            try JSONSerialization.data(withJSONObject: payload).write(
                to: handoff.rootDirectory.appendingPathComponent("progress-\(UUID().uuidString).json"))
        }
        try queueWaiting()
        try runtime.consumeAttentionActivities(handoff: handoff)
        #expect(runtime.agentLiveness.livenessBySession[pane] == .idle)
        #expect(SidebarActivityFilter.running.apply(to: SidebarProjection.activity(runtime.snapshot())).isEmpty)
        #expect(runtime.state.worktree(forPath: root.path)?.paneAttention == attention)
        try handoff.progress(worktree: root.path, agentID: "agent", runtime: provider,
            sessionID: "session", paneSessionName: pane, hookEvent: .postToolUse)
        try runtime.consumeAttentionActivities(handoff: handoff)
        #expect(runtime.agentLiveness.livenessBySession[pane] == .busy)
        try queueWaiting()
        try runtime.consumeAttentionActivities(handoff: handoff)
        #expect(runtime.agentLiveness.livenessBySession[pane] == .busy)
    }

    @Test("@spec CONTEXT-84: When a headless host starts maintenance after restoring its worktrees, the application shall publish their retained context with the current host process identity before accepting further updates.")
    func maintenancePublishesRestoredContext() throws {
        let (root, config, initialState) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var state = initialState
        state.recordAgentRecap(.init(title: "Restored", completed: "Kept across restart.", next: "Review."), callerPath: root.path, reportedAt: Date())
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        runtime.startMaintenance(handoff: handoff)
        defer { runtime.maintenance?.stop() }
        let snapshot = try handoff.context(worktree: root.path)
        #expect(snapshot.brief?.completed == "Kept across restart.")
        #expect(snapshot.hostPID == ProcessInfo.processInfo.processIdentifier)
    }

    @Test("@spec CONTEXT-105: When a running host creates a linked worktree, the application shall publish its initial context snapshot before launching the first pane so the agent can report its drawing.")
    func newWorktreeCanReportItsFirstDrawing() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try await GitRunner.run(args: ["init", "--initial-branch=main"], at: root.path)
        _ = try await GitRunner.run(args: ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-m", "fixture"], at: root.path)
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        runtime.startMaintenance(handoff: handoff)
        defer { runtime.maintenance?.stop() }
        _ = try await runtime.createWorktree(repository: root.path, name: "flowers", branch: "flowers", prepareEnvironment: { path in
            let snapshot = try handoff.context(worktree: path)
            #expect(snapshot.worktree == path)
        })
    }

    @Test func snapshotFailureDoesNotPreventDurableActivityConsumption() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        try handoff.publishContext(nil, worktree: root.path, emoji: nil)
        let file = handoff.contextURL(worktree: root.path)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        try handoff.publish(.init(title: "Fix", completed: "Persisted.", next: "Review."), worktree: root.path, agentID: "one")
        try runtime.consumeAttentionActivities(handoff: handoff)
        #expect(try AppState.load(from: root).worktree(forPath: root.path)?.brief?.completed == "Persisted.")
        #expect(try handoff.takeActivities { _ in }.isEmpty)
    }

    @Test("@spec REMOTE-22.8: When a headless host consumes a file-based stopped-turn recap, the application shall persist the recap and clear it only after matching provider progress.")
    func fileAttentionHandoff() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let handoff = AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention"))
        let recap = AttentionRecap(title: "Host done", completed: "Created host", next: "Review host", emoji: "🖥️")
        try handoff.publish(recap, worktree: root.path, agentID: "codex-test")
        try runtime.consumeAttentionActivities(handoff: handoff)
        #expect(runtime.state.worktree(forPath: root.path)?.brief?.completed == "Created host")
        #expect(try AppState.load(from: root).worktree(forPath: root.path)?.brief?.completed == "Created host")
        #expect(runtime.state.worktree(forPath: root.path)?.unseenAgentStop == nil)
        try handoff.progress(worktree: root.path, agentID: "codex-test", runtime: .codex, sessionID: "test")
        try runtime.consumeAttentionActivities(handoff: handoff)
        #expect(try handoff.stop(worktree: root.path, agentID: "codex-test", runtime: .codex,
            sessionID: "test", paneSessionName: nil, stopHookActive: false) == .queued)
        try runtime.consumeAttentionActivities(handoff: handoff)
        #expect(runtime.state.worktree(forPath: root.path)?.unseenAgentStop?.recap == recap)
        try handoff.progress(worktree: root.path, agentID: "codex-other", runtime: .codex, sessionID: "other")
        try runtime.consumeAttentionActivities(handoff: handoff)
        #expect(runtime.state.worktree(forPath: root.path)?.unseenAgentStop != nil)
        try handoff.progress(worktree: root.path, agentID: "codex-test", runtime: .codex, sessionID: "test")
        try runtime.consumeAttentionActivities(handoff: handoff)
        #expect(runtime.state.worktree(forPath: root.path)?.unseenAgentStop == nil)
        #expect(try AppState.load(from: root).worktree(forPath: root.path)?.unseenAgentStop == nil)
    }

    @Test("@spec REMOTE-22.9: When Git worktree membership or branches change externally, the headless host shall reconcile saved worktrees and publish branch choices for the remote client.")
    func gitMetadataRefresh() async throws {
        let (root, config, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await #require(GitFixtureScope.template).initializeEmptyCheckout(at: root)
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake())
        let repo = try await runtime.registerRepository(root.path)
        _ = try await GitRunner.run(args: ["branch", "feature"], at: repo.path)
        try await runtime.refreshRepository(repo.path)
        let info = await runtime.repositoryInfo()
        #expect(Set(info.first?.branches.map(\.name) ?? []) == ["main", "feature"])
        _ = try await GitRunner.run(args: ["checkout", "feature"], at: repo.path)
        try await runtime.refreshRepository(repo.path)
        #expect(runtime.state.worktree(forPath: repo.path)?.branch == "feature")
        #expect(runtime.snapshot().first?.displayBranch == "feature")
    }

    @Test("@spec PR-8.31: When a runner observes a pull or merge request for a worktree's tracked branch, the application shall publish its status in worktree snapshots and its summary in branch choices.", arguments: [HostingProvider.github, .gitlab])
    func runnerPublishesForgeStatus(provider: HostingProvider) async throws {
        let (root, config, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let host = provider == .github ? "github.com" : "gitlab.com"
        let requestPath = provider == .github ? "pull" : "-/merge_requests"
        let info = PRInfo(number: 42, title: "Fix the runner", url: try #require(URL(string: "https://\(host)/example/project/\(requestPath)/42")),
            state: .open, checks: .failure, mergeable: .conflicting, fetchedAt: Date())
        for arguments in [
            ["init", "--initial-branch=main"],
            ["-c", "user.name=Host Test", "-c", "user.email=host@example.invalid", "commit", "--allow-empty", "--no-gpg-sign", "-m", "initial"],
            ["checkout", "-b", "local-review"],
            ["remote", "add", "origin", "https://\(host)/example/project.git"],
            ["update-ref", "refs/remotes/origin/published", "HEAD"],
            ["branch", "--set-upstream-to=origin/published", "local-review"],
        ] {
            _ = try await GitRunner.run(args: arguments, at: root.path)
        }
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake())
        runtime.prStatusStore = PRStatusStore(fetcherFor: { actualProvider in
            #expect(actualProvider == provider)
            return HostForgeFetcher(info: info)
        }, remoteBranchStore: runtime.remoteBranchStore)
        let repo = try await runtime.registerRepository(root.path)
        try await runtime.refreshRepository(repo.path)
        runtime.startMaintenance(handoff: AttentionFileHandoff(rootDirectory: root.appendingPathComponent("attention")))
        defer { runtime.maintenance?.stop() }

        let deadline = ContinuousClock.now + .seconds(3)
        while runtime.prStatusStore.infos[repo.path] == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .snapshot(let worktrees, _, _) = runtime.panesMessage() else {
            Issue.record("Expected the runner's pane snapshot")
            return
        }
        #expect(worktrees.first?.prBadge == PRBadge(from: info))
        let repositories = await runtime.repositoryInfo(path: repo.path)
        let branches = try #require(repositories.first?.branches)
        for name in ["local-review", "published"] {
            let branch = try #require(branches.first { $0.name == name })
            #expect(branch.pullRequest?.number == info.number)
            #expect(branch.pullRequest?.title == info.title)
        }
    }

    @Test("@spec REMOTE-22.10: When a headless host creates or deletes a linked worktree, the application shall mutate Git, persist registration, and start or terminate its pane sessions.")
    func worktreeCreationAndDeletion() async throws {
        let (root, config, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await #require(GitFixtureScope.template).initializeEmptyCheckout(at: root)
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals)
        let repo = try await runtime.registerRepository(root.path)
        let created = try await runtime.createWorktree(repository: repo.path, name: "feature", branch: "feature", command: "echo task")
        #expect(FileManager.default.fileExists(atPath: created.path))
        #expect(runtime.state.worktree(forPath: created.path)?.state == .running)
        #expect(terminals.starts.first?.env["GRAFTTY_INITIAL_COMMAND"] == "echo task")
        try await runtime.deleteWorktree(created.path)
        #expect(!FileManager.default.fileExists(atPath: created.path))
        #expect(runtime.state.worktree(forPath: created.path) == nil)
        #expect(terminals.killed == [created.session])
        #expect(try AppState.load(from: root).worktree(forPath: created.path) == nil)
    }

    @Test("@spec REMOTE-22.11: When the headless host receives an administration request on its private Unix socket, the application shall return the live runtime state.")
    func administrationSocket() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try config.prepareDirectories()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let server = HostAdministrationServer(configuration: config) { _ in
            await MainActor.run { .status(HostStatus(running: true, configuration: config,
                repositoryCount: runtime.state.repos.count, paneCount: runtime.sessions().count)) }
        }
        try server.start()
        defer { server.stop() }
        // Exercise peer-initiated close racing our post-response cleanup.
        for _ in 0..<100 {
            let response = try await HostAdministrationServer.request(.status, configuration: config)
            if case .status(let status) = response { #expect(status.running); #expect(status.repositoryCount == 1) }
            else { Issue.record("unexpected administration response") }
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: HostAdministrationServer.socketPath(configuration: config))
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func administrationSocketServesLightweightHTTPHealthProbe() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try config.prepareDirectories()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake(), initialState: state)
        let server = HostAdministrationServer(configuration: config) { _ in
            await MainActor.run { .status(HostStatus(running: true, configuration: config,
                repositoryCount: runtime.state.repos.count, paneCount: runtime.sessions().count)) }
        }
        try server.start()
        defer { server.stop() }
        let socketPath = HostAdministrationServer.socketPath(configuration: config)
        let reply = try await Task.detached { () throws -> String in
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(socketPath.utf8) + [0]
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
            let fd = GrafttyPOSIX.socket(AF_UNIX, GrafttyPOSIX.streamSocket, 0)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            defer { _ = GrafttyPOSIX.close(fd) }
            let rc = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    GrafttyPOSIX.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard rc == 0 else { throw POSIXError(.ECONNREFUSED) }
            let req = Data("GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n".utf8)
            try req.withUnsafeBytes { raw in
                try SocketIO.writeAll(fd: fd, bytes: raw.baseAddress!.assumingMemoryBound(to: UInt8.self), count: raw.count)
            }
            var data = Data()
            var buf = [UInt8](repeating: 0, count: 512)
            while true {
                let n = buf.withUnsafeMutableBytes { GrafttyPOSIX.read(fd, $0.baseAddress, $0.count) }
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                data.append(contentsOf: buf[0..<n])
            }
            return String(decoding: data, as: UTF8.self)
        }.value
        #expect(reply.hasPrefix("HTTP/1.0 200 OK\r\n"))
        #expect(reply.hasSuffix("\r\n\r\nok"))
    }

    @Test func unchangedRepositoryRefreshSkipsStateSaveAndReusesHistorySync() async throws {
        let (root, config, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await #require(GitFixtureScope.template).initializeEmptyCheckout(at: root)
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: HostTerminalFake())
        let repo = try await runtime.registerRepository(root.path)
        // First refresh settles defaultBranchHint and worktree metadata.
        try await runtime.refreshRepository(repo.path)
        let stateFile = config.stateDirectory.appendingPathComponent("state.json")
        let before = try FileManager.default.attributesOfItem(atPath: stateFile.path)
        let beforeInode = try #require(before[.systemFileNumber] as? NSNumber)
        let beforeFsyncs = runtime.historySync.directoryFsyncCount
        // A second unchanged refresh must not rewrite state.json or fsync worktree-history.
        try await runtime.refreshRepository(repo.path)
        let after = try FileManager.default.attributesOfItem(atPath: stateFile.path)
        let afterInode = try #require(after[.systemFileNumber] as? NSNumber)
        #expect(beforeInode == afterInode)
        #expect(runtime.historySync.directoryFsyncCount == beforeFsyncs)
    }

    @Test("@spec REMOTE-22.12: When a headless host chooses storage and socket paths, the application shall honor absolute state and XDG overrides and keep fallback CLI socket discovery consistent.")
    func hostPaths() {
        #expect(HostConfiguration.defaultStateDirectory(environment: ["GRAFTTY_STATE_DIR": "/srv/graftty", "XDG_DATA_HOME": "/data"]).path == "/srv/graftty")
        #expect(HostConfiguration.defaultStateDirectory(environment: ["XDG_DATA_HOME": "/data"]).path == "/data/graftty")
        #expect(HostConfiguration.defaultRuntimeDirectory(environment: ["XDG_RUNTIME_DIR": "/run/user/1000"]).path == "/run/user/1000/graftty")
        #expect(HostConfiguration.defaultRuntimeDirectory(environment: ["GRAFTTY_STATE_DIR": "/srv/graftty"]).path == "/srv/graftty")
    }

    @Test("@spec REMOTE-22.13: When headless agent setup is requested for one provider, the application shall install only that provider's Graftty plugin, migrate its legacy plugin after verifying the replacement, and report actionable errors for a missing provider CLI.")
    func providerSetup() async throws {
        let (root, config, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let executor = HostPluginExecutor()
        try await HostAgentSetup.install(configuration: config, provider: .codex, executor: executor, installer: AgentPluginInstaller(codexConfigurationURL: root.appendingPathComponent("codex-config.toml"), claudeSettingsURL: root.appendingPathComponent("claude-settings.json")))
        #expect(await executor.removedLegacy)
        #expect(Set(await executor.commands) == ["codex"])
        let missing = HostPluginExecutor(missing: true)
        do {
            try await HostAgentSetup.install(configuration: config, provider: .claude, executor: missing, installer: AgentPluginInstaller(codexConfigurationURL: root.appendingPathComponent("codex-config.toml"), claudeSettingsURL: root.appendingPathComponent("claude-settings.json")))
            Issue.record("missing provider accepted")
        } catch {
            #expect(String(describing: error).contains("Install and authenticate"))
        }
    }

    @Test("Host plugin setup for every provider succeeds on a Linux host that has no Antigravity CLI.")
    func pluginSetupWithoutAntigravityOnLinux() async throws {
        let (root, config, _) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let executor = HostPluginExecutor(antigravityMissingUnderGNUEnv: true)
        try await HostAgentSetup.install(configuration: config, executor: executor, installer: AgentPluginInstaller(codexConfigurationURL: root.appendingPathComponent("codex-config.toml"), claudeSettingsURL: root.appendingPathComponent("claude-settings.json")))
        #expect(await executor.commands.filter { $0 == "agy" } == ["agy"])
    }

    @Test("@spec REMOTE-22.38: When a headless runtime receives an explicit agent installer, automatic provider setup shall retain its CLI hook path.", arguments: [TeamHookRuntime.claude, .codex])
    func automaticProviderSetupRetainsInstaller(provider: TeamHookRuntime) async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await #require(GitFixtureScope.template).initializeEmptyCheckout(at: root)
        let cli = root.appendingPathComponent("CLI tools/graftty")
        let installer = AgentPluginInstaller(grafttyCLIPath: cli.path,
            codexConfigurationURL: root.appendingPathComponent("codex-config.toml"),
            claudeSettingsURL: root.appendingPathComponent("claude-settings.json"))
        let executor = HostPluginExecutor()
        let setup = HostAgentSetup(configuration: config, executor: executor, installer: installer)
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals,
            initialState: state, agentSetup: setup)
        // Agent launches arrive as `graftty worktree add`; setup runs before Git.
        guard case .worktreeCreate(var status) = await runtime.handle(.createWorktree(callerWorktree: root.path,
            worktreeName: provider.rawValue, branchName: provider.rawValue, existing: false, base: "HEAD",
            command: nil, agentRuntime: provider, agentPrompt: "Setup regression", operationID: nil)) else {
            Issue.record("worktree creation was rejected")
            return
        }
        let deadline = ContinuousClock.now + .seconds(10)
        while status.state == .pending, ContinuousClock.now < deadline,
              case .worktreeCreate(let next) = await runtime.handle(.worktreeCreateStatus(operationID: status.operationID)) {
            status = next
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(status.state == .ready, "\(status.error ?? "creation did not finish")")
        let hooksURL = config.stateDirectory.appendingPathComponent(
            "agent-plugins/\(provider.rawValue)/plugins/graftty/hooks/hooks.json")
        let document = try JSONSerialization.jsonObject(with: Data(contentsOf: hooksURL))
        func commands(in value: Any) -> [String] {
            if let object = value as? [String: Any] {
                if let command = object["command"] as? String { return [command] }
                return object.values.flatMap { commands(in: $0) }
            }
            return (value as? [Any] ?? []).flatMap { commands(in: $0) }
        }
        let hooks = commands(in: document)
        #expect(!hooks.isEmpty)
        #expect(hooks.allSatisfy { $0.contains(AgentPluginInstallStep.shellToken(cli.path) + " team hook") })
        #expect(Set(await executor.commands) == [provider.rawValue])

    }

    @Test("@spec REMOTE-22.39: When a headless host advertises agent prompt staging, the application shall replace bare agent fallback commands with a staged structured or bootstrap prompt, preserve legacy explicit commands without structured prompts, and deliver the selected prompt unchanged to the provider.", arguments: [TeamHookRuntime.claude, .codex])
    func headlessWireStagesStructuredAgentPrompt(provider: TeamHookRuntime) async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await #require(GitFixtureScope.template).initializeEmptyCheckout(at: root)
        let installer = AgentPluginInstaller(grafttyCLIPath: root.appendingPathComponent("graftty").path,
            codexConfigurationURL: root.appendingPathComponent("codex-config.toml"),
            claudeSettingsURL: root.appendingPathComponent("claude-settings.json"))
        let terminals = HostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, initialState: state,
            agentSetup: HostAgentSetup(configuration: config, executor: HostPluginExecutor(), installer: installer))
        #expect(await runtime.handle(.agentPromptStagingCapability) == .ok)

        // Record the argv received by an executable through the actual /bin/sh
        // loader, including quotes and trailing newlines in the staged prompt.
        let binaryDirectory = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: binaryDirectory, withIntermediateDirectories: true)
        let recordedPrompt = root.appendingPathComponent("provider-prompt")
        let recordedArguments = root.appendingPathComponent("provider-arguments")
        let recorder = binaryDirectory.appendingPathComponent(provider.rawValue)
        try ("#!/bin/sh\n/usr/bin/printf '%s\\n' \"$#\" \"$1\" > "
            + WorktreeAgentLaunchCommand.shellLiteral(recordedArguments.path)
            + "\n/usr/bin/printf '%s' \"$2\" > " + WorktreeAgentLaunchCommand.shellLiteral(recordedPrompt.path) + "\n")
            .write(to: recorder, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: recorder.path)
        let prompt = "GRAFTTY_TEST_BEGIN \(provider.rawValue)\nA 'quoted' task with $HOME and $(false)\n"
        let legacyCommand = provider.rawValue + " -- " + WorktreeAgentLaunchCommand.shellLiteral("legacy task")
        let cases: [(name: String, command: String?, agent: TeamHookRuntime?, prompt: String?, expected: String)] = [
            ("structured", provider.rawValue, provider, prompt, prompt),
            ("no-command", nil, provider, prompt, prompt),
            ("bootstrap", provider.rawValue, provider, nil, WorktreeAgentLaunchCommand.bootstrapPrompt),
            ("empty", provider.rawValue, provider, "", WorktreeAgentLaunchCommand.bootstrapPrompt),
            ("legacy", legacyCommand, provider, nil, "legacy task"),
            ("structured-wins", legacyCommand, provider, prompt, prompt),
            ("command-only", legacyCommand, nil, nil, "legacy task"),
        ]
        for item in cases {
            let name = provider.rawValue + "-" + item.name
            let response = await runtime.handle(.createWorktree(callerWorktree: root.path,
                worktreeName: name, branchName: name, existing: false, base: "HEAD", command: item.command,
                agentRuntime: item.agent, agentPrompt: item.prompt, operationID: UUID().uuidString))
            guard case .worktreeCreate(var status) = response else {
                Issue.record("worktree creation was rejected for \(item.name): \(response)")
                return
            }
            let deadline = ContinuousClock.now + .seconds(10)
            while status.state == .pending, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
                guard case .worktreeCreate(let updated) = await runtime.handle(.worktreeCreateStatus(operationID: status.operationID)) else {
                    Issue.record("worktree creation status was lost for \(item.name)")
                    return
                }
                status = updated
            }
            try #require(status.state == .ready, "\(item.name): \(status.error ?? "creation did not finish")")
            let command = try #require(terminals.starts.last?.env["GRAFTTY_INITIAL_COMMAND"])
            if item.name == "legacy" || item.name == "command-only" {
                #expect(command == legacyCommand, "Explicit command compatibility must be preserved")
            }
            _ = try await CLIRunner().run(command: "/bin/sh", args: ["-c",
                "export PATH=" + WorktreeAgentLaunchCommand.shellLiteral(binaryDirectory.path + ":/usr/bin:/bin")
                    + "\n" + command], at: status.worktreePath, timeout: .seconds(5))
            #expect(try String(contentsOf: recordedArguments, encoding: .utf8) == "2\n--\n",
                    "Structured agent prompt must reach the provider argv")
            #expect(try String(contentsOf: recordedPrompt, encoding: .utf8) == item.expected,
                    "Structured agent prompt must reach the provider argv")
        }
    }

    @Test("@spec REMOTE-22.14: While the headless host owns its process lease, explicit agent-plugin setup shall remain available without changing host configuration or identity, and plain setup shall remain exclusive.")
    func pluginSetupWhileHostIsRunning() async throws {
        let (root, config, state) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try config.prepareDirectories()
        try config.save()
        try state.save(to: root)
        let configFile = root.appendingPathComponent("host-config.json")
        let stateFile = root.appendingPathComponent("state.json")
        let savedConfig = try Data(contentsOf: configFile)
        let savedState = try Data(contentsOf: stateFile)
        let holder = Process()
        let ready = Pipe()
        let input = Pipe()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        holder.arguments = ["python3", "-c", """
        import fcntl, os, sys
        fd = os.open(sys.argv[1], os.O_CREAT | os.O_RDWR, 0o600)
        fcntl.lockf(fd, fcntl.LOCK_EX)
        sys.stdout.buffer.write(b"1")
        sys.stdout.flush()
        sys.stdin.buffer.read(1)
        """, root.appendingPathComponent("host.lock").path]
        holder.standardOutput = ready
        holder.standardInput = input
        try holder.run()
        defer {
            try? input.fileHandleForWriting.close()
            holder.waitUntilExit()
        }
        #expect(try ready.fileHandleForReading.read(upToCount: 1) == Data([49]))
        let executor = HostPluginExecutor()
        let identity = try await HostSetup.prepare(configuration: config, installAgentPlugins: true, executor: executor, pluginInstaller: AgentPluginInstaller(codexConfigurationURL: root.appendingPathComponent("codex-config.toml"), claudeSettingsURL: root.appendingPathComponent("claude-settings.json")))
        #expect(identity == nil)
        #expect(Set(await executor.commands) == ["codex", "claude", "agy"])
        #expect(try Data(contentsOf: configFile) == savedConfig)
        #expect(try Data(contentsOf: stateFile) == savedState)
        #expect(!FileManager.default.fileExists(atPath: config.identityDirectory.appendingPathComponent("host-identity.json").path))
        #expect(!FileManager.default.fileExists(atPath: config.hooksDirectory.path))
        await #expect(throws: HostRuntimeError.self) {
            try await HostSetup.prepare(configuration: config, installAgentPlugins: false, executor: executor)
        }
    }

}
