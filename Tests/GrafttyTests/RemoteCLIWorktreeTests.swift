import Foundation
import GrafttyProtocol
import Testing
@testable import Graftty
@testable import GrafttyKit

@Suite("Remote CLI worktree creation")
@MainActor
struct RemoteCLIWorktreeTests {
    private func creation(project: String? = nil, defaultAgent: Bool = false) -> RemoteWorktreeCreation {
        RemoteWorktreeCreation(callerWorktree: "/local/.worktrees/task", project: project,
            worktreeName: "fix", branchName: "fix", existing: false, base: "HEAD",
            command: defaultAgent ? nil : "codex", agentRuntime: defaultAgent ? nil : .codex,
            agentPrompt: "fix tests", operationID: "op-1")
    }

    @Test("A paired destination receives the model and effort before staging", arguments: [true, false])
    func remoteSelection(defaultAgent: Bool) async throws {
        let options = creation(project: "app", defaultAgent: defaultAgent)
        let selection = try #require(AgentLaunchSelection(model: "custom", effort: "high", role: nil))
        let request = RemoteWorktreeRequest.createWithSelection(options, selection)
        let peer = RemoteDeviceID(value: "source")
        let result = await RemoteCLIWorktreeService.handle(request, from: peer,
            repos: [RepoEntry(path: "/destination", displayName: "app")], status: { _ in nil },
            create: { request in
                guard case .createWorktree(let local) = request else { return .error("Wrong request") }
                #expect(local.selection == selection)
                #expect(local.agentRuntime == options.agentRuntime)
                return .error("Reached local staging")
            })
        #expect(result == .error("Reached local staging"))
    }

    @Test("@spec AGENT-5.11: When remote worktree creation omits a project, the application shall match the caller's Git origin on the destination regardless of project names or checkout paths, treating equivalent GitHub and GitLab SSH and HTTPS origins as the same repository; an explicit project shall match an exact destination name or absolute repository path, and unknown explicit projects or ambiguous matches shall fail before mutation.")
    func resolvesDestinationProject() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func repo(_ name: String, label: String, origin: String) async throws -> RepoEntry {
            let path = root.appendingPathComponent(name).path
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            _ = try await GitRunner.run(args: ["init", "--quiet"], at: path)
            _ = try await GitRunner.run(args: ["remote", "add", "origin", origin], at: path)
            return RepoEntry(path: path, displayName: label, worktrees: [
                WorktreeEntry(path: path, branch: "main", state: .closed)
            ])
        }
        let local = try await repo("local", label: "local-label", origin: "git@github.com:team/app.git")
        let remote = try await repo("remote", label: "different-label", origin: "https://github.com/team/app")
        let wrong = try await repo("wrong", label: "local-label", origin: "https://github.com/someone-else/app.git")
        var options = creation()
        options.callerWorktree = local.path
        let resolved = try await options.resolvingSourceProject(in: [local])
        #expect(try JSONDecoder().decode(RemoteWorktreeCreation.self, from: JSONEncoder().encode(resolved)) == resolved)
        #expect(try await resolved.destinationRepository(in: [wrong, remote]).path == remote.path)
        let duplicate = try await repo("duplicate", label: "third-label", origin: "ssh://git@github.com/team/app.git")
        await #expect(throws: (any Error).self) { try await resolved.destinationRepository(in: [remote, duplicate]) }
        await #expect(throws: (any Error).self) { try await resolved.destinationRepository(in: [wrong]) }
        await #expect(throws: (any Error).self) { try await options.resolvingSourceProject(in: []) }
        _ = try await GitRunner.run(args: ["remote", "remove", "origin"], at: local.path)
        await #expect(throws: (any Error).self) { try await options.resolvingSourceProject(in: [local]) }
        let explicit = try await creation(project: duplicate.path).resolvingSourceProject(in: [])
        #expect(try await explicit.destinationRepository(in: [remote, duplicate]).path == duplicate.path)
        #expect(try await creation(project: remote.displayName).destinationRepository(in: [remote]).path == remote.path)
    }

    @Test("Caller worktree origin overrides the main checkout origin")
    func callerWorktreeOriginWins() async throws {
        let repo = RepoEntry(path: "/local", displayName: "app", worktrees: [
            WorktreeEntry(path: "/local/.worktrees/task", branch: "task", state: .closed)
        ])
        let resolved = try await creation().resolvingSourceProject(in: [repo], readOrigin: { path in
            GitRepositoryOrigin.parse(path == "/local/.worktrees/task"
                ? "https://github.com/fork/app.git" : "https://github.com/upstream/app.git")
        })
        #expect(resolved.origin == GitRepositoryOrigin.parse("https://github.com/fork/app.git"))
    }

    @Test("@spec AGENT-5.12: When a CLI requests a worktree on a connected Mac, the application shall route creation and status over either an outgoing or incoming authenticated connection, preserve the operation ID across retries, and return a device-qualified message address.", arguments: [false, true], [false, true])
    func routesBothDirections(viewer: Bool, defaultAgent: Bool) async throws {
        let router = RemoteTeamRouter()
        let device = RemoteDeviceID(value: "destination")
        let request = creation(project: "app", defaultAgent: defaultAgent)
        var progress = WorktreeCreationProgress(operationID: request.operationID)
        progress.output = "hook waiting"
        progress.transition(to: .ready)
        let expectedProgress = progress
        router.register(deviceID: device, connectionID: UUID(), label: "Other Mac",
            closeForReconnect: viewer ? { @Sendable in } : nil) { data in
            guard case .worktree(let request) = try JSONDecoder().decode(RemoteTeamRequest.self, from: data) else {
                Issue.record("Expected worktree request")
                return try JSONEncoder().encode(RemoteTeamResponse.error("wrong request"))
            }
            switch request {
            case .create(let options), .createDefaultAgent(let options), .createWithSelection(let options, _):
                #expect(options.project == "app")
                #expect(options.agentPrompt == "fix tests")
                #expect(options.base == "HEAD")
                #expect(options.agentRuntime == (defaultAgent ? nil : .codex))
                #expect(request == (defaultAgent ? .createDefaultAgent(options) : .create(options)))
            case .status: break
            }
            return try JSONEncoder().encode(RemoteTeamResponse.worktreeCreate(.init(
                operationID: request.operationID, state: .ready,
                worktreePath: "/remote/.worktrees/fix", messageAddress: "/remote/.worktrees/fix", progress: expectedProgress)))
        }
        let create = defaultAgent ? RemoteWorktreeRequest.createDefaultAgent(request) : .create(request)
        for operation in [create, .status(operationID: request.operationID)] {
            let response = await router.worktree(target: viewer ? device.value : "Other Mac", request: operation, repos: [])
            guard case .worktreeCreate(let status) = response else { Issue.record("Expected creation status"); return }
            #expect(status.operationID == "op-1")
            #expect(status.progress == expectedProgress)
            #expect(RemoteTeamAddress(rawValue: status.messageAddress)?.deviceID == device)
            #expect(RemoteTeamAddress(rawValue: status.messageAddress)?.worktreePath == status.worktreePath)
        }
    }

    @Test("@spec AGENT-5.14: When an authenticated peer creates or polls a worktree, the destination shall scope its operation ID to that peer, stage launch inputs through local creation, and return retained pending, ready, or failed results without repeating the mutation.", arguments: [false, true])
    func destinationDeduplicatesAndScopesOperations(defaultAgent: Bool) async throws {
        let store = CLIWorktreeCreationStore()
        let options = creation(project: "app", defaultAgent: defaultAgent)
        let peer = RemoteDeviceID(value: "source")
        let repos = [RepoEntry(path: "/destination", displayName: "app")]
        var creations = 0
        var scopedID = ""
        let create: (NotificationMessage) -> ResponseMessage = { request in
            creations += 1
            guard case .createWorktree(let creation) = request, let id = creation.operationID else {
                return .error("Wrong request")
            }
            scopedID = id
            #expect(creation == CreateWorktreeRequest(
                callerWorktree: "/destination", worktreeName: "fix", branchName: "fix", existing: false, base: "HEAD",
                command: options.command, agentRuntime: options.agentRuntime, agentPrompt: "fix tests", operationID: id))
            return .worktreeCreate(store.begin(worktreePath: "/destination/.worktrees/fix",
                messageAddress: "/destination/.worktrees/fix", operationID: id))
        }
        let lookup: (String) -> WorktreeCreateStatus? = { store.status(operationID: $0) }
        let request = defaultAgent ? RemoteWorktreeRequest.createDefaultAgent(options) : .create(options)
        for _ in 0..<2 {
            let result = await RemoteCLIWorktreeService.handle(request, from: peer, repos: repos, status: lookup, create: create)
            guard case .worktreeCreate(let status) = result else { Issue.record("Expected pending result"); return }
            #expect(status.operationID == options.operationID && status.state == .pending)
        }
        #expect(creations == 1)
        store.markReady(operationID: scopedID)
        let result = await RemoteCLIWorktreeService.handle(.status(operationID: options.operationID),
            from: peer, repos: [], status: lookup, create: create)
        guard case .worktreeCreate(let ready) = result else { Issue.record("Expected ready result"); return }
        #expect(ready.state == .ready)
        let stranger = await RemoteCLIWorktreeService.handle(.status(operationID: options.operationID),
            from: RemoteDeviceID(value: "other"), repos: repos, status: lookup, create: create)
        guard case .error = stranger else { Issue.record("Another peer accessed operation"); return }
        store.markFailed(operationID: scopedID, error: "shell failed")
        let failed = await RemoteCLIWorktreeService.handle(request, from: peer, repos: [], status: lookup, create: create)
        guard case .worktreeCreate(let status) = failed else { Issue.record("Expected retained failure"); return }
        #expect(status.state == .failed && status.error == "shell failed")
        #expect(creations == 1)
    }

    @Test("Overlapping retries during origin lookup create only one worktree")
    func concurrentOriginResolutionIsIdempotent() async throws {
        let gate = OriginReadGate()
        let store = CLIWorktreeCreationStore()
        var options = creation()
        options.origin = GitRepositoryOrigin.parse("https://example.com/team/repo.git")
        let peer = RemoteDeviceID(value: "source")
        let repos = [RepoEntry(path: "/destination", displayName: "unrelated label")]
        var creations = 0
        let create: (NotificationMessage) -> ResponseMessage = { message in
            creations += 1
            guard case .createWorktree(let creation) = message else { return .error("Wrong request") }
            let id = creation.operationID
            return .worktreeCreate(store.begin(worktreePath: "/destination/.worktrees/fix",
                messageAddress: "/destination/.worktrees/fix", operationID: id))
        }
        let operation = RemoteWorktreeRequest.create(options)
        let first = Task { @MainActor in
            await RemoteCLIWorktreeService.handle(operation, from: peer, repos: repos,
                status: { store.status(operationID: $0) }, create: create, readOrigin: { _ in await gate.read() })
        }
        let second = Task { @MainActor in
            await RemoteCLIWorktreeService.handle(operation, from: peer, repos: repos,
                status: { store.status(operationID: $0) }, create: create, readOrigin: { _ in await gate.read() })
        }
        let firstResult = await first.value
        let secondResult = await second.value
        #expect(firstResult == secondResult)
        #expect(creations == 1)
    }

    @Test("Unreadable origins fail closed instead of hiding a possible duplicate")
    func unreadableOriginDoesNotMutate() async throws {
        var options = creation()
        options.origin = GitRepositoryOrigin.parse("https://example.com/team/repo.git")
        let response = await RemoteCLIWorktreeService.handle(.create(options),
            from: RemoteDeviceID(value: "source"),
            repos: [RepoEntry(path: "/broken", displayName: "other")],
            status: { _ in nil }, create: { _ in
                Issue.record("Creation invoked after origin read failure")
                return .ok
            }, readOrigin: { _ in throw RemoteWorktreeError("Origin unreadable") })
        #expect(response == .error("Origin unreadable"))
    }

    @Test("Missing destination projects fail before invoking local creation")
    func missingProjectDoesNotMutate() async {
        let response = await RemoteCLIWorktreeService.handle(.create(creation(project: "missing")),
            from: RemoteDeviceID(value: "source"), repos: [], status: { _ in nil }, create: { _ in
                Issue.record("Creation invoked for unknown project")
                return .ok
            })
        guard case .error = response else { Issue.record("Missing project succeeded"); return }
    }

    @Test("@spec AGENT-5.15: If a remote worktree creation RPC exceeds its transport deadline, then the application shall tell the CLI to retry the same operation within its requested timeout rather than report a terminal creation failure.")
    func transportTimeoutIsRetryable() async throws {
        let router = RemoteTeamRouter()
        router.register(deviceID: .init(value: "remote"), connectionID: UUID(), label: "Remote") { _ in
            throw TeamRPCSession.SessionError.timedOut
        }
        let response = await router.worktree(target: "remote", request: .create(creation(project: "app")), repos: [])
        if case .error = response { Issue.record("RPC timeout became a terminal failure"); return }
        let expected = try JSONDecoder().decode(ResponseMessage.self, from: Data(
            #"{"type":"worktree_create_retry","operation_id":"op-1"}"#.utf8))
        #expect(response == expected)
        #expect(try JSONDecoder().decode(ResponseMessage.self, from: JSONEncoder().encode(response)) == response)
    }

    @Test("A timed-out status RPC cannot confirm pending work")
    func statusTimeoutIsUnavailable() async throws {
        let router = RemoteTeamRouter()
        router.register(deviceID: .init(value: "runner"), connectionID: UUID(), label: "Runner") { _ in
            throw TeamRPCSession.SessionError.timedOut
        }
        let response = await router.worktree(target: "Runner", request: .status(operationID: "op-1"), repos: [])
        guard case .worktreeStatusUnavailable("op-1", let message) = response else {
            Issue.record("Expected unavailable status"); return
        }
        #expect(message.contains("graftty worktree status 'op-1' --remote 'runner'"))
        #expect(message.contains("Do not launch again"))
    }

    @Test("Source origin lookup can reconnect without dispatching to the stale connection")
    func usesReplacementConnectionAfterOriginLookup() async throws {
        let router = RemoteTeamRouter()
        let device = RemoteDeviceID(value: "remote")
        let staleConnection = UUID()
        router.register(deviceID: device, connectionID: staleConnection, label: "Remote") { _ in
            Issue.record("Used stale connection")
            throw TeamRPCSession.SessionError.channelClosed
        }
        let repo = RepoEntry(path: "/local", displayName: "app", worktrees: [
            WorktreeEntry(path: "/local/.worktrees/task", branch: "task", state: .closed)
        ])
        let result = await router.worktree(target: "remote", request: .create(creation()), repos: [repo], readOrigin: { _ in
            await MainActor.run {
                router.unregister(deviceID: device, connectionID: staleConnection)
                router.register(deviceID: device, connectionID: UUID(), label: "Renamed") { _ in
                    try JSONEncoder().encode(RemoteTeamResponse.worktreeCreate(.init(
                        operationID: "op-1", state: .ready, worktreePath: "/remote/fix", messageAddress: "/remote/fix")))
                }
            }
            return GitRepositoryOrigin.parse("https://github.com/team/app.git")
        })
        guard case .worktreeCreate(let status) = result else { Issue.record("Expected successful creation"); return }
        #expect(status.state == .ready)
    }

    @Test("@spec AGENT-5.13: If a remote worktree request has an unknown or ambiguous host target, then the application shall reject it; once dispatched, retries shall remain pinned to that device even if its label is reused.")
    func targetSelectionAndRetryPinning() async throws {
        let router = RemoteTeamRouter()
        let request = RemoteWorktreeRequest.create(creation(project: "app"))
        guard case .error = await router.worktree(target: "missing", request: request, repos: []) else {
            Issue.record("Missing target accepted"); return
        }
        let first = RemoteDeviceID(value: "first")
        let connection = UUID()
        router.register(deviceID: first, connectionID: connection, label: "Mac") { _ in throw URLError(.networkConnectionLost) }
        guard case .error(let message) = await router.worktree(target: "Mac", request: request, repos: []) else {
            Issue.record("Lost acknowledgement accepted"); return
        }
        #expect(message.contains("may still finish"))
        router.unregister(deviceID: first, connectionID: connection)
        router.register(deviceID: RemoteDeviceID(value: "second"), connectionID: UUID(), label: "Mac") { _ in
            Issue.record("Retried on a different Mac")
            return try JSONEncoder().encode(RemoteTeamResponse.ok)
        }
        guard case .error = await router.worktree(target: "Mac", request: request, repos: []) else {
            Issue.record("Disconnected pinned target accepted"); return
        }
        router.register(deviceID: first, connectionID: connection, label: "Mac") { _ in
            Issue.record("Ambiguous target dispatched")
            return try JSONEncoder().encode(RemoteTeamResponse.ok)
        }
        guard case .error(let ambiguous) = await router.worktree(target: "Mac", request: .status(operationID: "new"), repos: []) else {
            Issue.record("Ambiguous target accepted"); return
        }
        #expect(ambiguous.contains("Ambiguous"))
    }
}

private actor OriginReadGate {
    private var first: CheckedContinuation<Void, Never>?
    private var reads = 0

    func read() async -> GitRepositoryOrigin? {
        reads += 1
        if reads == 1 {
            await withCheckedContinuation { first = $0 }
        } else {
            first?.resume()
            first = nil
        }
        return GitRepositoryOrigin.parse("https://example.com/team/repo.git")
    }
}
