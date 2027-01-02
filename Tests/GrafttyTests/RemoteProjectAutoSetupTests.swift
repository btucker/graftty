import Foundation
import GrafttyProtocol
import Testing
@testable import Graftty
@testable import GrafttyKit

@Suite("Remote project auto-setup")
@MainActor
struct RemoteProjectAutoSetupTests {
    private let device = RemoteDeviceID(value: "studio")
    private let repo = RepoEntry(path: "/local", displayName: "app", worktrees: [
        WorktreeEntry(path: "/local/.worktrees/task", branch: "task", state: .closed)
    ])

    private func creation(_ id: String, project: String? = nil, agent: TeamHookRuntime? = .codex) -> RemoteWorktreeCreation {
        RemoteWorktreeCreation(callerWorktree: "/local/.worktrees/task", project: project,
            worktreeName: id, branchName: id, existing: false, base: nil,
            command: agent?.rawValue, agentRuntime: agent, agentPrompt: "fix tests", operationID: id)
    }

    private func registerHost(_ router: RemoteTeamRouter, _ host: Host) {
        router.register(deviceID: device, connectionID: UUID(), label: "Studio") { try await host.answer($0) }
    }

    private func create(_ router: RemoteTeamRouter, _ creation: RemoteWorktreeCreation) async -> ResponseMessage {
        await router.worktree(target: "Studio", request: .create(creation), repos: [repo],
            readOrigin: { _ in Host.projectOrigin })
    }

    private func settled(_ poll: () async -> ResponseMessage) async throws -> ResponseMessage {
        for _ in 0..<500 {
            let response = await poll()
            switch response {
            case .worktreeCreateRetry, .worktreeSetupPending: break
            default: return response
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw URLError(.timedOut)
    }

    @Test("@spec AGENT-5.44: When a remote worktree request matches the caller's Git origin and the connected host has no checkout of it, the application shall set up the project on that host, then create the worktree in the prepared checkout, answering polls of the operation as pending meanwhile.")
    func setsUpMissingProject() async throws {
        let router = RemoteTeamRouter()
        let host = Host()
        registerHost(router, host)
        let gate = Gate()
        var setups: [(RemoteDeviceID, String, Set<TeamHookRuntime>)] = []
        router.setUpProject = { device, source, agents in
            setups.append((device, source, agents))
            await gate.wait()
            return "/host/projects/app"
        }
        let request = creation("op-1")
        for _ in 0..<3 {
            let response = await create(router, request)
            #expect(response == .worktreeCreateRetry(operationID: "op-1"))
        }
        let polled = await router.worktree(target: "Studio", request: .status(operationID: "op-1"), repos: [repo])
        #expect(polled == .worktreeSetupPending(operationID: "op-1"))
        await gate.open()
        let response = try await settled { await create(router, request) }
        guard case .worktreeCreate(let status) = response else { Issue.record("Unexpected \(response)"); return }
        #expect(status.worktreePath == "/host/projects/app/.worktrees/op-1")
        #expect(RemoteTeamAddress(rawValue: status.messageAddress)?.deviceID == device)
        #expect(setups.count == 1)
        #expect(setups.first?.0 == device && setups.first?.1 == "/local" && setups.first?.2 == [.codex])
        let creations = host.requests.compactMap(\.creation)
        #expect(creations.count == 2)
        #expect(creations.last?.project == "/host/projects/app" && creations.last?.agentPrompt == "fix tests")

        // MCP polls by resending the launch, so it must see the host's progress too.
        host.finishWorktrees()
        for request in [RemoteWorktreeRequest.create(request), .status(operationID: "op-1")] {
            guard case .worktreeCreate(let latest) = await router.worktree(target: "Studio", request: request, repos: [repo]) else {
                Issue.record("Expected host progress"); continue
            }
            #expect(latest.state == .ready)
        }
    }

    @Test("@spec AGENT-5.50: If the host does not acknowledge a launch after project setup, then the sender shall query the same operation on that host after reconnect without launching again.")
    func recoversLostLaunchAfterSetup() async throws {
        let router = RemoteTeamRouter()
        let host = Host()
        let connection = UUID()
        router.register(deviceID: device, connectionID: connection, label: "Studio") { data in
            let reply = try await host.answer(data)
            if case .worktreeCreate = try JSONDecoder().decode(RemoteTeamResponse.self, from: reply) {
                throw TeamRPCSession.SessionError.channelClosed
            }
            return reply
        }
        router.setUpProject = { _, _, _ in
            host.origin = Host.projectOrigin
            return "/host/projects/app"
        }
        let launch = creation("op-1")
        let response = try await settled { await create(router, launch) }
        guard case .error(let message) = response else { Issue.record("Expected lost acknowledgement"); return }
        #expect(message.contains("graftty worktree status 'op-1' --remote 'studio'"))
        #expect(!message.localizedCaseInsensitiveContains("both Macs"))

        router.unregister(deviceID: device, connectionID: connection)
        let lookup = RemoteWorktreeRequest.status(operationID: "op-1")
        router.register(deviceID: device, connectionID: UUID(), label: "Renamed") { data in
            #expect(try JSONDecoder().decode(RemoteTeamRequest.self, from: data) == .worktree(lookup))
            throw TeamRPCSession.SessionError.timedOut
        }
        let unavailable = await router.worktree(target: "Studio", request: lookup, repos: [])
        guard case .worktreeStatusUnavailable("op-1", let reason) = unavailable else {
            Issue.record("Expected an unavailable status"); return
        }
        #expect(reason.contains("timed out"))
        registerHost(router, host)
        let recovered = await router.worktree(target: "Studio", request: lookup, repos: [])
        guard case .worktreeCreate(let status) = recovered else { Issue.record("Expected host status"); return }
        #expect(status.state == .pending)
        host.finishWorktrees()
        guard case .worktreeCreate(let latest) = await create(router, launch) else {
            Issue.record("Expected host status for the same launch"); return
        }
        #expect(latest.state == .ready)
        #expect(host.requests.compactMap(\.creation).count == 2)
        #expect(host.requests.suffix(2) == [lookup, lookup])
    }

    @Test("A status-first lookup after setup recovers a timed-out launch without resending it")
    func statusFirstAfterTimeout() async throws {
        let router = RemoteTeamRouter()
        let host = Host()
        router.register(deviceID: device, connectionID: UUID(), label: "Studio") { data in
            let reply = try await host.answer(data)
            if case .worktree(let request) = try JSONDecoder().decode(RemoteTeamRequest.self, from: data),
               request.creation?.project != nil {
                throw TeamRPCSession.SessionError.timedOut
            }
            return reply
        }
        router.setUpProject = { _, _, _ in
            host.origin = Host.projectOrigin
            return "/host/projects/app"
        }
        let launch = creation("op-1")
        _ = await create(router, launch)
        let lookup = RemoteWorktreeRequest.status(operationID: launch.operationID)
        let recovered = try await settled { await router.worktree(target: "Studio", request: lookup, repos: []) }
        guard case .worktreeCreate = recovered else { Issue.record("Expected host status"); return }
        #expect(await create(router, launch) == recovered)
        #expect(host.requests.suffix(2) == [lookup, lookup])
        #expect(host.requests.compactMap(\.creation).count == 2)
    }

    @Test("Disconnection before the first post-setup dispatch leaves the launch retryable")
    func disconnectBeforeLaunch() async throws {
        let router = RemoteTeamRouter()
        let host = Host()
        let connection = UUID()
        router.register(deviceID: device, connectionID: connection, label: "Studio") { try await host.answer($0) }
        router.setUpProject = { [weak router] device, _, _ in
            host.origin = Host.projectOrigin
            router?.unregister(deviceID: device, connectionID: connection)
            return "/host/projects/app"
        }
        let launch = creation("op-1")
        guard case .error = try await settled({ await create(router, launch) }) else {
            Issue.record("Expected a disconnected host"); return
        }
        registerHost(router, host)
        guard case .worktreeCreate = await create(router, launch) else {
            Issue.record("Expected a first launch after reconnect"); return
        }
        #expect(host.statuses.count == 1)
    }

    @Test("@spec AGENT-5.45: If automatic remote project setup fails, then the application shall report the reason to the CLI and create no worktree, and a launch sent again with that operation ID shall start over.")
    func reportsSetupFailure() async throws {
        let router = RemoteTeamRouter()
        let host = Host()
        registerHost(router, host)
        var setups = 0
        router.setUpProject = { _, _, _ in
            setups += 1
            if setups == 1 { throw RemoteWorktreeError("The host needs more free space") }
            return "/host/projects/app"
        }
        let request = creation("op-1")
        let response = try await settled { await create(router, request) }
        guard case .error(let message) = response else { Issue.record("Unexpected \(response)"); return }
        #expect(message.contains("The host needs more free space"))
        #expect(host.statuses.isEmpty)

        #expect(await router.worktree(target: "Studio", request: .status(operationID: "op-1"), repos: [repo]) == response)
        #expect(setups == 1)
        let retried = try await settled { await create(router, request) }
        guard case .worktreeCreate = retried else { Issue.record("Unexpected \(retried)"); return }
        #expect(setups == 2)
    }

    @Test("@spec AGENT-5.46: While one automatic project setup runs on a host, the application shall hold later setups for that host and later launches of that project until it ends, so parallel launches of a new project share one configured checkout.")
    func serializesSetupsPerHost() async throws {
        let router = RemoteTeamRouter()
        registerHost(router, Host())
        var running = 0
        var peak = 0
        var agents: [Set<TeamHookRuntime>] = []
        router.setUpProject = { _, _, selected in
            running += 1
            peak = max(peak, running)
            agents.append(selected)
            try await Task.sleep(for: .milliseconds(20))
            running -= 1
            return "/host/projects/app"
        }
        let first = creation("op-1"), second = creation("op-2", agent: .claude)
        _ = await create(router, first)
        _ = await create(router, second)
        for request in [first, second] {
            guard case .worktreeCreate = try await settled({ await create(router, request) }) else {
                Issue.record("Expected creation for \(request.operationID)"); continue
            }
        }
        #expect(peak == 1)
        #expect(agents == [[.codex], [.claude]])
    }

    @Test("A launch waits for configuration after the host registers the new checkout")
    func holdsLaunchesUntilConfigured() async throws {
        let router = RemoteTeamRouter()
        let host = Host()
        registerHost(router, host)
        let gate = Gate()
        router.setUpProject = { _, _, _ in
            host.origin = Host.projectOrigin
            await gate.wait()
            return "/host/projects/app"
        }
        let first = creation("op-1"), second = creation("op-2", agent: .claude)
        _ = await create(router, first)
        while host.origin == nil { await Task.yield() }
        #expect(await create(router, second) == .worktreeCreateRetry(operationID: "op-2"))
        #expect(host.statuses.isEmpty)
        await gate.open()
        for request in [first, second] {
            guard case .worktreeCreate = try await settled({ await create(router, request) }) else {
                Issue.record("Expected creation for \(request.operationID)"); continue
            }
        }
    }

    @Test("@spec AGENT-5.48: If configuring a new remote checkout fails after the host registers it, then the application shall repeat setup on the project's next launch instead of starting an agent in the unconfigured checkout.")
    func retriesFailedConfiguration() async throws {
        let router = RemoteTeamRouter()
        let host = Host()
        registerHost(router, host)
        var setups = 0
        router.setUpProject = { _, _, _ in
            setups += 1
            host.origin = Host.projectOrigin
            if setups == 1 { throw RemoteProjectAutoSetup.IncompleteSetupError("Could not install Codex") }
            return "/host/projects/app"
        }
        let failed = creation("op-1"), retry = creation("op-2"), later = creation("op-3")
        guard case .error(let message) = try await settled({ await create(router, failed) }) else {
            Issue.record("Expected the configuration failure"); return
        }
        #expect(message.contains("Could not install Codex"))
        #expect(host.statuses.isEmpty)
        for request in [retry, later] {
            guard case .worktreeCreate = try await settled({ await create(router, request) }) else {
                Issue.record("Expected creation for \(request.operationID)"); continue
            }
        }
        #expect(setups == 2)
    }

    @Test("@spec AGENT-5.49: If the host has no default agent for the launch that set up its project, then the application shall repeat setup on the project's next launch, so that an agent named there is installed before it starts.")
    func installsAgentNamedAfterMissingDefault() async throws {
        let router = RemoteTeamRouter()
        let host = Host()
        registerHost(router, host)
        var agents: [Set<TeamHookRuntime>] = []
        router.setUpProject = { _, _, selected in
            agents.append(selected)
            host.origin = Host.projectOrigin
            return "/host/projects/app"
        }
        let unnamed = creation("op-1", agent: nil), named = creation("op-2")
        let response = try await settled {
            await router.worktree(target: "Studio", request: .createDefaultAgent(unnamed), repos: [repo],
                readOrigin: { _ in Host.projectOrigin })
        }
        #expect(response == .error(AgentPreference.Error.noDefault.localizedDescription))
        guard case .worktreeCreate = try await settled({ await create(router, named) }) else {
            Issue.record("Expected creation"); return
        }
        #expect(agents == [[], [.codex]])
    }

    @Test("An explicit project or an ambiguous origin never starts setup")
    func setupNeedsAnOriginMatch() async throws {
        let router = RemoteTeamRouter()
        registerHost(router, Host())
        router.setUpProject = { _, _, _ in Issue.record("Started setup"); return "/host" }
        guard case .error = await create(router, creation("op-1", project: "missing")) else {
            Issue.record("Accepted an unknown project"); return
        }
        router.register(deviceID: device, connectionID: UUID(), label: "Studio") { _ in
            try JSONEncoder().encode(RemoteTeamResponse.error("Ambiguous destination Git origin. Use --project"))
        }
        guard case .error = await create(router, creation("op-3")) else { Issue.record("Accepted an ambiguous origin"); return }
    }

    @Test("@spec AGENT-5.52: If automatic configuration fails after checkout, then the Mac shall identify the failed step, explain how to retry safely and reuse the checkout on the next attempt without transferring history again.")
    func copiesProject() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        func git(_ args: [String], at url: URL) async throws -> String {
            try await GitRunner.run(args: ["-c", "user.name=T", "-c", "user.email=t@example.org"] + args, at: url.path)
        }
        _ = try await git(["init", "-b", "main"], at: source)
        _ = try await git(["remote", "add", "origin", "git@git.example.invalid:team/app.git"], at: source)
        _ = try await git(["commit", "--allow-empty", "-m", "unpushed"], at: source)
        let head = try await git(["rev-parse", "HEAD"], at: source)

        let sourceSessions = ProjectSetupSessions(), hostSessions = ProjectSetupSessions()
        let host = PairedProjectSetup(root: root.appendingPathComponent("projects"))
        let entry = RepoEntry(path: source.path, displayName: "app", worktrees: [])
        var exports = 0
        var registered: RepoEntry?
        func channel(_ sessions: ProjectSetupSessions, source: Bool) -> ProjectSetupSend {
            { request in
                guard case .projectSetup(let action) = request else { throw URLError(.unsupportedURL) }
                if case .export = action { exports += 1 }
                let repositories = source ? [entry] : [registered].compactMap { $0 }
                return await sessions.handle(action, setup: host, repositories: repositories,
                                             pluginDirectory: root.appendingPathComponent("plugins")) { path in
                    if registered == nil { registered = RepoEntry(path: path, displayName: "app", worktrees: []) }
                    var info = RemoteRepositoryInfo(id: path, displayName: "app", origin: nil, defaultBranchStatus: nil, branches: [])
                    info.supportsRunnerEnvironment = true
                    return info
                }
            }
        }
        func attempt() async throws -> String {
            try await RemoteProjectAutoSetup.run(sourcePath: source.path, agents: [],
                openSource: { channel(sourceSessions, source: true) }, destination: channel(hostSessions, source: false))
        }
        _ = try await git(["config", "author.name", "-invalid"], at: source)
        do {
            _ = try await attempt()
            Issue.record("Accepted an invalid Git author")
        } catch let error as RemoteProjectAutoSetup.IncompleteSetupError {
            let message = error.localizedDescription
            #expect(message.contains("Git author"))
            #expect(message.contains("checkout is ready"))
            #expect(message.contains("retry") && message.contains("worktree add"))
            #expect(!message.contains("-invalid") && !message.contains(root.path))
        }
        let checkout = try #require(registered)
        _ = try await git(["config", "author.name", "Fixture"], at: source)
        let path = try await attempt()
        #expect(path == checkout.path)
        #expect(exports == 1)
        #expect(try await GitRunner.run(args: ["config", "--local", "user.name"], at: path) == "Fixture\n")
        let copied = URL(fileURLWithPath: path)
        #expect(try await git(["rev-parse", "HEAD"], at: copied) == head)
        #expect(try await git(["remote", "get-url", "origin"], at: copied)
            .trimmingCharacters(in: .whitespacesAndNewlines) == "git@git.example.invalid:team/app.git")
    }
}

/// Answers like a host, which retains each operation it accepted.
@MainActor
private final class Host {
    nonisolated static let projectOrigin = GitRepositoryOrigin.parse("https://github.com/team/app.git")
    /// Set once the host registered a checkout of the project. Until then origin lookups fail.
    var origin: GitRepositoryOrigin?
    private(set) var requests: [RemoteWorktreeRequest] = []
    private(set) var statuses: [String: WorktreeCreateStatus] = [:]

    func answer(_ data: Data) async throws -> Data {
        guard case .worktree(let request) = try JSONDecoder().decode(RemoteTeamRequest.self, from: data) else {
            throw URLError(.badServerResponse)
        }
        requests.append(request)
        let origin = self.origin
        let reply = await RemoteCLIWorktreeService.handle(request, from: .init(value: "source"),
            repos: [RepoEntry(path: "/host/projects/app", displayName: "app")],
            status: { self.statuses[$0] }, create: { message in
                guard case .createWorktree(let local) = message, let id = local.operationID else { return .error("Wrong request") }
                guard local.agentRuntime != nil else { return .error(AgentPreference.Error.noDefault.localizedDescription) }
                let status = WorktreeCreateStatus(operationID: id, state: .pending,
                    worktreePath: local.callerWorktree + "/.worktrees/" + local.worktreeName, messageAddress: "")
                self.statuses[id] = status
                return .worktreeCreate(status)
            }, readOrigin: { _ in origin })
        return try JSONEncoder().encode(reply)
    }

    func finishWorktrees() {
        statuses = statuses.mapValues {
            .init(operationID: $0.operationID, state: .ready, worktreePath: $0.worktreePath, messageAddress: "")
        }
    }
}

private actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
