import Foundation
import ArgumentParser
import Testing
@testable import Graftty
@testable import GrafttyCLI
@testable import GrafttyKit

@Suite("CLI worktree creation and agent launch")
struct CLIWorktreeCreationTests {
    @Test("A task can target the host default agent without an explicit provider")
    func taskUsesDefaultAgent() throws {
        let command = try WorktreeAdd.parse(["feature", "--prompt", "Fix the tests.\nKeep this line."])
        #expect(command.agent == nil)
        #expect(command.prompt == "Fix the tests.\nKeep this line.")
        #expect(throws: (any Error).self) {
            _ = try WorktreeAdd.parse(["feature", "--command", "echo task", "--prompt", "conflicting task"])
        }
    }
    @Test("@spec AGENT-5.17: When `graftty worktree add` is accepted, the CLI shall default to asynchronous creation and return the pending operation ID and stable worktree address without waiting for Git or agent launch, for local and remote creation; `--wait` shall retain blocking completion and `--async` shall explicitly select the default.")
    func asyncCreationReturnsBeforePolling() throws {
        for args in [["fix", "--agent", "codex"], ["fix", "--async", "--agent", "codex"],
                     ["fix", "--async", "--remote", "Studio", "--agent", "claude"]] {
            let command = try WorktreeAdd.parse(args)
            let status = WorktreeCreateStatus(operationID: "slow-create", state: .pending,
                worktreePath: "/repo/.worktrees/fix", messageAddress: "/repo/.worktrees/fix")
            var lines: [String] = []
            try command.waitForCreation(
                response: .worktreeCreate(status), deadline: .distantPast,
                sendStatus: { _ in
                    Issue.record("async creation must not poll")
                    return .worktreeCreate(status)
                },
                sleep: { _ in Issue.record("async creation must not sleep") },
                writeLine: { lines.append($0) }
            )
            #expect(lines.contains { $0.contains("pending") && $0.contains("slow-create") })
            #expect(lines.contains { $0.contains("address='/repo/.worktrees/fix'") })
            #expect(!lines.contains { $0.hasPrefix("created ") })
            #expect(lines.contains { $0.hasPrefix("inspect=graftty worktree status 'slow-create'") })
            if command.remote != nil { #expect(lines.contains { $0.contains("--remote 'Studio'") }) }
        }
    }

    @Test("Blocking creation polls until ready; conflicting wait options are rejected")
    func waitingCreationPollsUntilReady() throws {
        let command = try WorktreeAdd.parse(["fix", "--wait", "--agent", "codex"])
        let pending = WorktreeCreateStatus(operationID: "slow-create", state: .pending,
            worktreePath: "/repo/.worktrees/fix", messageAddress: "/repo/.worktrees/fix")
        let ready = WorktreeCreateStatus(operationID: "slow-create", state: .ready,
            worktreePath: pending.worktreePath, messageAddress: pending.messageAddress)
        var polls = 0
        var lines: [String] = []
        try command.waitForCreation(response: .worktreeCreate(pending), deadline: .distantFuture,
            sendStatus: { id in
                #expect(id == pending.operationID)
                polls += 1
                return .worktreeCreate(ready)
            }, sleep: { _ in }, writeLine: { lines.append($0) })
        #expect(polls == 1)
        #expect(lines.first?.hasPrefix("created ") == true)
        #expect(throws: (any Error).self) { _ = try WorktreeAdd.parse(["fix", "--wait", "--async"]) }
    }

    @MainActor
    @Test("@spec AGENT-5.18: While worktree creation is pending after the CLI disconnects or times out, the application shall retain the operation and staged launch command, wait for creation to finish, and then launch the agent without another CLI request.")
    func backgroundCreationOutlivesCaller() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let launch = try WorktreeAgentLaunchCommand.prepare(agent: .codex, prompt: "late task",
            exactCommand: nil, promptDirectory: root)
        let promptFile = try #require(launch.promptFile)
        let store = CLIWorktreeCreationStore(terminalRetention: 1)
        var finish: CheckedContinuation<String?, Never>?
        var launches = 0
        let status = store.start(worktreePath: "/repo/.worktrees/slow",
            messageAddress: "/repo/.worktrees/slow", stagedPromptFile: promptFile, operationID: "slow-create") {
            let result = await withCheckedContinuation { finish = $0 }
            #expect(FileManager.default.fileExists(atPath: promptFile.path))
            if result == nil { launches += 1 }
            return result
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while finish == nil, ContinuousClock.now < deadline { await Task.yield() }
        let completion = try #require(finish)
        #expect(launches == 0)
        let caller = try WorktreeAdd.parse(["slow", "--wait", "--agent", "codex"])
        #expect(throws: ExitCode.self) {
            try caller.waitForCreation(response: .worktreeCreate(status), deadline: .distantPast)
        }
        #expect(store.status(operationID: status.operationID, now: .distantFuture)?.state == .pending)
        #expect(FileManager.default.fileExists(atPath: promptFile.path))
        let retry = store.start(worktreePath: status.worktreePath, messageAddress: status.messageAddress,
            operationID: status.operationID) {
            Issue.record("retry must not create or launch twice")
            return nil
        }
        #expect(retry == status)
        completion.resume(returning: nil)
        while store.status(operationID: status.operationID)?.state == .pending,
              ContinuousClock.now < deadline { await Task.yield() }
        #expect(launches == 1)
        #expect(store.status(operationID: status.operationID)?.state == .ready)
    }

    @MainActor
    @Test("@spec AGENT-5.19: When an agent worktree creation includes a non-empty initial prompt, the application shall save the exact prompt in the destination runtime's durable inbox before starting Git, preserve it if launch fails, and label its delivered context as the saved initial task. When a new initial task is saved for the same worktree and runtime, the application shall supersede older pending initial tasks while preserving their history and unrelated messages.")
    func initialPromptSurvivesFailedLaunch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = TeamInbox(rootDirectory: root)
        let repo = RepoEntry(path: "/repo", displayName: "repo", worktrees: [
            WorktreeEntry(path: "/repo", branch: "main")
        ])
        let prompt = "Fix the slow checkout.\nKeep $(literal syntax) and trailing newlines.\n\n"
        try WorktreeAgentLaunchCommand.saveInitialPrompt(prompt, runtime: .codex,
            repo: repo, worktreePath: "/repo/.worktrees/slow", branchName: "slow", inbox: inbox)
        let store = CLIWorktreeCreationStore()
        let launch = try WorktreeAgentLaunchCommand.prepare(agent: .codex, prompt: prompt,
            exactCommand: nil, promptDirectory: root.appendingPathComponent("prompts"))
        let promptFile = try #require(launch.promptFile)
        let operation = store.begin(worktreePath: "/repo/.worktrees/slow", messageAddress: "/repo/.worktrees/slow",
            stagedPromptFile: promptFile)
        store.markFailed(operationID: operation.operationID, error: "terminal unavailable")
        #expect(!FileManager.default.fileExists(atPath: promptFile.path))

        // Re-open from disk as a later app process or manual agent launch would.
        let messages = try TeamInbox(rootDirectory: root).messages(teamID: repo.path)
        let message = try #require(messages.first)
        #expect(messages.count == 1)
        #expect(message.body == prompt)
        #expect(message.to.worktree == "/repo/.worktrees/slow")
        #expect(message.to.runtime == "codex")
        #expect(message.to.agentID == nil)
        #expect(message.agentPrompt?.contains("saved initial prompt") == true)
        #expect(message.agentPrompt?.contains(prompt) == true)
        #expect(TeamInbox.runtimeDeliverableMessages(messages, runtime: "codex", agentID: "codex-later", acceptsUntargeted: true).count == 1)
        #expect(TeamInbox.runtimeDeliverableMessages(messages, runtime: "claude", agentID: "claude-other", acceptsUntargeted: true).isEmpty)
        try WorktreeAgentLaunchCommand.saveInitialPrompt(" \n", runtime: .codex,
            repo: repo, worktreePath: "/repo/.worktrees/empty", branchName: "empty", inbox: inbox)
        #expect(try inbox.messages(teamID: repo.path).count == 1)
    }

    @Test("A replacement initial task supersedes the failed creation's task without consuming other messages")
    func replacementPromptSupersedesObsoleteTask() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = TeamInbox(rootDirectory: root)
        let repo = RepoEntry(path: "/repo", displayName: "repo")
        let path = "/repo/.worktrees/fix"
        try WorktreeAgentLaunchCommand.saveInitialPrompt("old task", runtime: .codex,
            repo: repo, worktreePath: path, branchName: "fix", inbox: inbox)
        let followup = try inbox.appendMessage(teamID: repo.path, teamName: repo.displayName,
            repoPath: repo.path, from: .system(repoPath: repo.path),
            to: TeamInboxEndpoint(member: "fix", worktree: path, runtime: "codex"),
            priority: .normal, body: "follow-up")
        try WorktreeAgentLaunchCommand.saveInitialPrompt("other runtime", runtime: .claude,
            repo: repo, worktreePath: path, branchName: "fix", inbox: inbox)
        try WorktreeAgentLaunchCommand.saveInitialPrompt("new task", runtime: .codex,
            repo: repo, worktreePath: path, branchName: "fix", inbox: inbox)
        let reopened = TeamInbox(rootDirectory: root)
        let pending = try reopened.worktreePendingMessages(teamID: repo.path, recipientWorktree: path)
        #expect(pending.map(\.body) == ["follow-up", "other runtime", "new task"])
        #expect(pending.contains { $0.id == followup.id })
        #expect(try reopened.messages(teamID: repo.path).map(\.body) == ["old task", "follow-up", "other runtime", "new task"])
    }

    @MainActor
    @Test("@spec AGENT-5.20: When worktree creation specifies an explicit base, the application shall capture its immutable commit in the checkout selected for revision lookup before accepting asynchronous creation and shall share that capture across retries of the same operation.")
    func baseCaptureIsSharedAcrossRetries() async throws {
        var head = "original-commit"
        var resolutions = 0
        var finish: CheckedContinuation<Void, Never>?
        let store = CLIWorktreeCreationStore(baseResolver: { base, path in
            #expect(base == "HEAD")
            #expect(path == "/repo/caller")
            resolutions += 1
            let snapshot = head
            await withCheckedContinuation { finish = $0 }
            return snapshot
        })
        let first = Task { try await store.captureBase("HEAD", at: "/repo/caller", operationID: "create") }
        let deadline = ContinuousClock.now + .seconds(2)
        while finish == nil, ContinuousClock.now < deadline { await Task.yield() }
        let completion = try #require(finish)
        head = "changed-commit"
        let retry = Task { try await store.captureBase("HEAD", at: "/repo/caller", operationID: "create") }
        completion.resume()
        #expect(try await first.value == "original-commit")
        #expect(try await retry.value == "original-commit")
        #expect(resolutions == 1)
        #expect(try await store.captureBase(nil, at: "/repo/caller", operationID: "without-base") == nil)
        store.discardBaseCapture(operationID: "create")
    }

    @Test("@spec AGENT-5.10: When `graftty worktree add --remote <host>` is invoked, the CLI shall accept a connected host name or device ID and an optional destination project, alongside the existing branch and agent launch options.")
    func remoteCreationOptions() throws {
        _ = try WorktreeAdd.parse(["fix", "--remote", "Studio", "--agent", "codex"])
        _ = try WorktreeAdd.parse(["fix", "--remote", "Laptop", "--project", "/src/other", "--base", "main"])
    }

    @Test("@spec AGENT-5.34: When `graftty worktree add` or `graftty agent add` specifies a local `--project`, the CLI shall select a unique tracked Git project by exact name or repository path without requiring a tracked caller and shall resolve explicit Git bases in the selected project's main checkout. If the project is unknown, ambiguous, or lacks a Git repository, then the CLI shall report the error before requesting creation.")
    func localProjectCreationOptions() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = CanonicalPath.canonicalize(directory.path)
        let workingDirectory = root + "/shell"
        let destination = root + "/other"
        let lexicalDestination = workingDirectory + "/other"
        let lexicalOnly = workingDirectory + "/lexical-only"
        let linkedDirectory = root + "/linked"
        let duplicateOne = root + "/one"
        let duplicateTwo = root + "/two"
        for path in [destination, lexicalDestination, lexicalOnly, linkedDirectory, duplicateOne, duplicateTwo] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        for checkout in [destination, lexicalDestination, lexicalOnly, duplicateOne, duplicateTwo] {
            try FileManager.default.createDirectory(atPath: checkout + "/.git", withIntermediateDirectories: false)
        }
        try FileManager.default.createSymbolicLink(atPath: workingDirectory + "/link", withDestinationPath: linkedDirectory)
        let state = AppState(repos: [
            RepoEntry(path: destination, displayName: "Other Project", worktrees: [
                WorktreeEntry(path: destination, branch: "main"),
                WorktreeEntry(path: destination + "/.worktrees/topic", branch: "topic")
            ]),
            RepoEntry(path: lexicalDestination, displayName: "Lexical Destination"),
            RepoEntry(path: lexicalOnly, displayName: "Lexical Only"),
            RepoEntry(path: duplicateOne, displayName: "Duplicate"),
            RepoEntry(path: duplicateTwo, displayName: "Duplicate"),
            RepoEntry(path: linkedDirectory, displayName: "Stale Project"),
            RepoEntry(path: "/projects/notes", displayName: "Notes", isGitTracked: false)
        ])
        try state.save(to: directory)

        func resolve(_ selector: String) throws -> String {
            try LocalProjectLookup.resolve(selector, workingDirectory: workingDirectory, stateDirectory: directory)
        }

        let worktreeAdd = try WorktreeAdd.parse(["fix", "--project", "Other Project", "--base", "HEAD"])
        let managed = try worktreeAdd.managedCreationRequest(
            projectWorktree: resolve(try #require(worktreeAdd.project)), resolvedPrompt: "fix it")
        #expect(managed.callerWorktree == destination)
        #expect(managed.base == "HEAD")
        #expect(managed.prompt == "fix it")
        #expect(managed.callerAgentID == nil)

        let agentAdd = try AgentAdd.parse(["fix", "--project", "../other", "--base", "HEAD"])
        let launch = try agentAdd.launchRequest(target: nil, initialTask: nil,
            projectWorktree: resolve(try #require(agentAdd.project)))
        #expect(launch.callerWorktree == destination)
        #expect(launch.worktree == nil)
        #expect(launch.base == "HEAD")
        #expect(try resolve("link/../other") == destination)
        #expect(throws: ValidationError.self) { try resolve("link/../lexical-only") }

        let shell = try WorktreeAdd.parse(["fix", "--project", duplicateTwo, "--command", "echo task"])
        let shellRequest = shell.creationRequest(callerWorktree: try resolve(try #require(shell.project)),
            names: ("fix", "fix"), agentRuntime: nil, resolvedPrompt: nil)
        guard case .createWorktree(let options) = shellRequest else {
            Issue.record("Expected local worktree creation"); return
        }
        #expect(options.callerWorktree == duplicateTwo)
        #expect(options.command == "echo task")

        for (selector, reason) in [("other project", "Unknown"), ("Duplicate", "Ambiguous")] {
            do {
                _ = try resolve(selector)
                Issue.record("Expected project selection to fail for \(selector)")
            } catch let error as ValidationError {
                #expect(error.description.contains("\(reason) destination project '\(selector)'"))
                #expect(error.description.contains("Duplicate: \(duplicateOne), Duplicate: \(duplicateTwo)"))
            }
        }
        #expect(throws: ValidationError.self) { try resolve("Notes") }
        #expect(throws: ValidationError.self) { try resolve("Stale Project") }
        for args in [["fix", "--project", " "], ["fix", "--project", "other", "--worktree", "existing"]] {
            #expect(throws: (any Error).self) { _ = try AgentAdd.parse(args) }
        }
        #expect(throws: (any Error).self) { _ = try WorktreeAdd.parse(["fix", "--project", " "]) }
    }

    @Test("@spec AGENT-5.51: If a remote worktree status lookup is unconfirmed, then the CLI shall report unavailable in text and JSON with the operation ID and a safe status command, reserving pending for confirmed setup or creation.")
    func remoteStatusOutput() throws {
        let id = "op-1"
        func output(_ response: ResponseMessage, json: Bool) throws -> String {
            let command = try WorktreeStatus.parse([id, "--remote", "Runner's host"] + (json ? ["--json"] : []))
            var lines: [String] = []
            try command.run(send: { request in
                #expect(request == .remoteWorktree(target: "Runner's host", request: .status(operationID: id)))
                return response
            }, writeLine: { lines.append($0) })
            return try #require(lines.first)
        }
        func fields(_ response: ResponseMessage) throws -> [String: String] {
            try JSONDecoder().decode([String: String].self, from: Data(output(response, json: true).utf8))
        }

        let legacy = ResponseMessage.worktreeCreateRetry(operationID: id)
        let text = try output(legacy, json: false)
        #expect(text.contains("unavailable"))
        #expect(text.contains(#"graftty worktree status 'op-1' --remote 'Runner'\''s host'"#))
        let result = try fields(legacy)
        #expect(result["state"] == "unavailable")
        #expect(result["operation_id"] == id)
        #expect(result["message"]?.contains("graftty worktree status") == true)

        let unavailable = ResponseMessage.worktreeStatusUnavailable(operationID: id, message: "Check op-1 on the host")
        #expect(try fields(unavailable) == ["state": "unavailable", "operation_id": id, "message": "Check op-1 on the host"])
        #expect(try output(unavailable, json: false) == "unavailable  Check op-1 on the host")
        let setup = ResponseMessage.worktreeSetupPending(operationID: id)
        #expect(try fields(setup) == ["state": "pending", "operation_id": id])
        #expect(try output(setup, json: false).hasPrefix("pending  "))

        let pending = WorktreeCreateStatus(operationID: id, state: .pending, worktreePath: "/repo/fix", messageAddress: "/repo/fix")
        #expect(try fields(.worktreeCreate(pending))["state"] == "pending")
        #expect(try output(.worktreeCreate(pending), json: false) == "pending  worktree=/repo/fix")
    }

    @Test("A lost control socket response leaves remote status unconfirmed")
    func remoteStatusSocketTimeout() throws {
        let command = try WorktreeStatus.parse(["op-1", "--remote", "Runner", "--json"])
        var lines: [String] = []
        #expect(throws: ExitCode(1)) {
            try command.run(send: { _ in throw CLIError.socketTimeout }, writeLine: { lines.append($0) })
        }
        let result = try JSONDecoder().decode([String: String].self, from: Data(lines.joined().utf8))
        #expect(result["state"] == "unavailable")
        #expect(result["operation_id"] == "op-1")
        #expect(result["message"]?.contains("graftty worktree status 'op-1' --remote 'Runner'") == true)
    }

    @Test("Remote --wait retries only status while the host is unavailable")
    func remoteWaitRetriesLookup() throws {
        let request = NotificationMessage.remoteWorktree(target: "Runner", request: .status(operationID: "op-1"))
        let ready = ResponseMessage.worktreeCreate(.init(operationID: "op-1", state: .ready,
            worktreePath: "/repo/fix", messageAddress: "/repo/fix"))
        var attempts = 0
        let result = try WorktreeAdd.sendRequestRetryingTimeout(request, operationID: "op-1",
            deadline: .distantFuture, send: { message in
                #expect(message == request)
                attempts += 1
                return attempts == 1 ? .worktreeStatusUnavailable(operationID: "op-1", message: "Timeout") : ready
            }, sleep: { _ in })
        #expect(result == ready)
        #expect(attempts == 2)
    }

    @Test("Remote transport retries retain the exact request and obey the CLI deadline")
    func remoteTransportRetryDeadline() throws {
        let retry = try JSONDecoder().decode(ResponseMessage.self, from: Data(
            #"{"type":"worktree_create_retry","operation_id":"op-123"}"#.utf8))
        let command = try WorktreeAdd.parse(["fix", "--remote", "Studio", "--project", "other"])
        let request = command.creationRequest(callerWorktree: "", names: ("fix", "fix"),
            agentRuntime: nil, resolvedPrompt: nil, operationID: "op-123")
        var attempts = 0
        let ready = ResponseMessage.worktreeCreate(.init(operationID: "op-123", state: .ready,
            worktreePath: "/repo/.worktrees/fix", messageAddress: "graftty-mac://studio/repo/.worktrees/fix"))
        let response = try WorktreeAdd.sendRequestRetryingTimeout(request, operationID: "op-123",
            deadline: Date().addingTimeInterval(1), send: { message in
                #expect(message == request)
                attempts += 1
                return attempts == 1 ? retry : ready
            }, sleep: { _ in })
        #expect(response == ready)
        #expect(attempts == 2)
        var errors: [String] = []
        #expect(throws: ExitCode.self) {
            _ = try WorktreeAdd.sendRequestRetryingTimeout(request, operationID: "op-123",
                deadline: .distantPast, send: { _ in retry }, sleep: { _ in }, writeError: { errors.append($0) })
        }
        #expect(errors.first?.contains("may still finish") == true)
        #expect(errors.first?.contains("graftty worktree status 'op-123' --remote 'Studio'") == true)
    }

    @Test("A lost launch reply followed by a stopped app retains the lookup command")
    func stoppedAppAfterLostReply() throws {
        let command = try WorktreeAdd.parse(["fix", "--remote", "Runner"])
        let request = command.creationRequest(callerWorktree: "/repo", names: ("fix", "fix"),
            agentRuntime: nil, resolvedPrompt: nil, operationID: "op-1")
        var errors: [String] = []
        var attempts = 0
        #expect(throws: ExitCode(1)) {
            _ = try WorktreeAdd.sendRequestRetryingTimeout(request, operationID: "op-1", deadline: .distantFuture,
                send: { _ in
                    attempts += 1
                    if attempts == 1 { throw CLIError.socketClosedWithoutResponse }
                    throw CLIError.appNotRunning
                }, sleep: { _ in }, writeError: { errors.append($0) })
        }
        #expect(errors.last?.contains("graftty worktree status 'op-1' --remote 'Runner'") == true)
    }

    @Test("@spec AGENT-5.16: When remote worktree creation is requested, the CLI shall verify local app support before sending the mutation and shall bound compatibility-probe retries separately from the worktree creation timeout.")
    func remoteCreationCapabilityIsRequired() throws {
        let command = try WorktreeAdd.parse(["fix", "--remote", "Studio"])
        #expect(command.requiredCapabilities.first == .remoteWorktree)
        #expect(try WorktreeAdd.parse(["fix"]).requiredCapabilities.contains(.remoteWorktree) == false)
        var probes: [NotificationMessage] = []
        #expect(throws: ExitCode(1)) {
            try CapabilityProbe.require(command.requiredCapabilities, retryTransportFailuresUntil: .distantPast,
                                        send: { request in
                probes.append(request)
                throw CLIError.socketClosedWithoutResponse
            })
        }
        // An app that drops `capabilities` still gets the remote probe, and a
        // past deadline stops it after one attempt so it never consumes the
        // creation timeout.
        #expect(probes == [.capabilities, .remoteWorktreeCapability])
    }

    @Test("Retry responses for a different operation remain terminal")
    func mismatchedRetryIsNotRetried() throws {
        let command = try WorktreeAdd.parse(["fix", "--remote", "Studio", "--project", "other"])
        let request = command.creationRequest(callerWorktree: "", names: ("fix", "fix"),
            agentRuntime: nil, resolvedPrompt: nil, operationID: "op-123")
        let mismatch = ResponseMessage.worktreeCreateRetry(operationID: "other")
        var attempts = 0
        let result = try WorktreeAdd.sendRequestRetryingTimeout(request, operationID: "op-123",
            deadline: Date().addingTimeInterval(1), send: { _ in
                attempts += 1
                return mismatch
            }, sleep: { _ in })
        #expect(attempts == 1)
        #expect(result == mismatch)
    }

    @Test("Remote creation explicitly requests the destination default agent")
    func remoteCreationRequestsDefaultAgent() throws {
        let command = try WorktreeAdd.parse(["fix", "--remote", "Studio", "--project", "other"])
        let request = command.creationRequest(callerWorktree: "", names: ("fix", "fix"),
            agentRuntime: nil, resolvedPrompt: "task\nnext line", operationID: "op-123")
        guard case .remoteWorktree(let target, .createDefaultAgent(let options)) = request else {
            Issue.record("Expected explicit default-agent creation"); return
        }
        #expect(target == "Studio" && options.project == "other")
        #expect(options.agentPrompt == "task\nnext line" && options.operationID == "op-123")
        #expect(try JSONDecoder().decode(NotificationMessage.self, from: JSONEncoder().encode(request)) == request)
    }

    @Test("Remote create and polling requests preserve CLI options through socket serialization")
    func remoteCreationWireRoundTrip() throws {
        let command = try WorktreeAdd.parse(["fix", "--remote", "Studio", "--project", "other", "--base", "origin/main", "--agent", "claude"])
        let request = command.creationRequest(callerWorktree: "", names: ("fix", "fix"),
            agentRuntime: .claude, resolvedPrompt: "hello '$()'", operationID: "op-123")
        guard case .remoteWorktree(let target, .create(let options)) = request else {
            Issue.record("Expected remote creation"); return
        }
        #expect(target == "Studio" && options.project == "other")
        #expect(options.base == "origin/main" && options.agentPrompt == "hello '$()'")
        #expect(options.command == "claude" && options.agentRuntime == .claude)
        #expect(options.operationID == "op-123")
        for message in [request, command.statusRequest(operationID: "op-123")] {
            #expect(try JSONDecoder().decode(NotificationMessage.self, from: JSONEncoder().encode(message)) == message)
        }
    }

    @Test("""
    @spec AGENT-5.1: When `graftty worktree add <name> --wait` is invoked, the application shall create a linked worktree under the destination repository, open its first terminal pane, and wait for that pane's backend to start its shell and accept any optional launch command before reporting success, even when the worktree is not selected in the Mac UI. A zmx-backed explicit launch using zsh or bash shall run from shell startup after initialization and first-prompt environment hooks, independently of the Mac renderer. Other shells with integration readiness shall wait for the first shell-ready signal; remaining shells shall use bounded spawn-time injection. Each path shall deliver exactly once and keep the creation operation pending until the backend accepts it. `--existing` shall verify and reuse an exact local branch ref. Before mutating an agent worktree, the CLI shall verify that the running app supports app-owned prompt staging, and the app shall reject obsolete file-owning prompt loaders. `--agent codex|claude|antigravity` shall accept an initial prompt of at most 131072 UTF-8 bytes, send the prompt to the app, and queue that runtime as the pane's explicit initial command after the app stages the prompt outside the PTY; the loader shall run in a known POSIX shell even when the interactive shell is not POSIX. `--command` shall accept a generic initial command; `--agent` and `--command` are mutually exclusive.
    """)
    func helpDocumentsCreateAndLaunchWorkflow() throws {
        let help = WorktreeAdd.helpMessage()
        #expect(help.contains("--agent"))
        #expect(help.contains("--base"))
        #expect(help.contains("--existing"))
        #expect(help.contains("--prompt-stdin"))
        #expect(help.contains("team send --stdin"))
    }

    @Test("""
    @spec AGENT-5.9: When `graftty worktree add --agent` reports a ready worktree, the CLI shall identify the delegated worktree's stable message address and tell the parent to pause that scope until it confirms the child is reachable, then relinquish the scope and continue only separate work.
    """)
    func readyAgentOutputRequiresReachabilityBeforeClosingTheParentHandoff() {
        let lines = WorktreeAdd.successOutputLines(
            worktreePath: "/repo/.worktrees/fix-auth",
            messageAddress: "/repo/.worktrees/fix-auth",
            agent: "codex"
        )

        #expect(lines.contains(where: { $0.contains("created worktree=") }))
        #expect(lines.contains(where: {
            $0.contains("message-with=graftty team send --stdin")
                && $0.contains("/repo/.worktrees/fix-auth")
        }))
        #expect(lines.contains(where: {
            $0.contains("handoff=pending")
                && $0.contains("confirm child reachability")
        }))
        #expect(lines.contains(where: {
            $0.contains("after-reachable=stop working on delegated scope")
                && $0.contains("continue only separate work")
        }))
    }

    @Test("Parsed --base is forwarded into the create-worktree request")
    func parsedBaseReachesProtocolRequest() throws {
        let command = try WorktreeAdd.parse([
            "review",
            "--branch", "review-branch",
            "--base", "HEAD~2",
        ])
        let names = WorktreeRequestNames.resolve(
            name: command.name,
            branch: command.branch,
            existing: command.existing
        )
        let request = command.creationRequest(
            callerWorktree: "/repo/.worktrees/caller",
            names: names,
            agentRuntime: nil,
            resolvedPrompt: nil,
            operationID: "create-review"
        )

        guard case .createWorktree(let creation) = request else {
            Issue.record("expected createWorktree request")
            return
        }
        #expect(creation.callerWorktree == "/repo/.worktrees/caller")
        #expect(creation.worktreeName == "review")
        #expect(creation.branchName == "review-branch")
        #expect(creation.existing == false)
        #expect(creation.base == "HEAD~2")
        #expect(creation.operationID == "create-review")
    }

    @Test("Capability probes retry transient timeout and saturation errors")
    func capabilityProbeRetriesTransientTransportErrors() throws {
        for transportError in [CLIError.socketTimeout, .socketBusy] {
            var attempts = 0
            try CapabilityProbe.require(
                [.worktreeCreateIdempotency],
                retryTransportFailuresUntil: Date().addingTimeInterval(1),
                send: { _ in
                    attempts += 1
                    if attempts == 1 { throw transportError }
                    return .capabilities(["worktree_create_idempotency"])
                },
                sleep: { _ in }
            )

            #expect(attempts == 2)
        }
    }

    @Test("Existing Git refs are preserved while the worktree directory name is normalized")
    func existingBranchNamesAreNotNormalized() {
        let names = WorktreeRequestNames.resolve(
            name: "Release Candidate",
            branch: "release--café-",
            existing: true
        )
        #expect(names.worktree == "Release-Candidate")
        #expect(names.branch == "release--café-")
    }

    @Test("Agent prompt size and shell syntax do not affect the bounded terminal command")
    func promptIsStagedOutsideTerminalTransport() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-prompt-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let prompt = """
        don't expand $(danger)\u{15}\r
        nested example:
          cat <<'INNER_TASK'
          echo "still prompt text"
          INNER_TASK
        \(String(repeating: "large prompt line\n", count: 2_000))
        """
        let prepared = try WorktreeAgentLaunchCommand.prepare(
            agent: .codex,
            prompt: prompt,
            exactCommand: nil,
            promptDirectory: root
        )
        let generated = try #require(prepared.command)
        let promptFile = try #require(prepared.promptFile)
        #expect(!generated.contains(prompt))
        #expect(generated.utf8.count < 1_024)
        #expect(generated.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7f
        })
        #expect(try String(contentsOf: promptFile, encoding: .utf8) == prompt)
        let attributes = try FileManager.default.attributesOfItem(atPath: promptFile.path)
        let permissions = try #require(attributes[.posixPermissions] as? NSNumber)
        #expect(permissions.intValue & 0o777 == 0o600)
    }

    @Test("The staged prompt transport preserves control bytes, Unicode, and trailing newlines")
    func promptTransportRoundTripsExactly() throws {
        let prompt = "quote ' dollar $ backtick ` tab\t escape\u{1b}\r\nUnicode café\n\n"
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-prompt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let prepared = try WorktreeAgentLaunchCommand.prepare(
            agent: .codex,
            prompt: prompt,
            exactCommand: nil,
            promptDirectory: root.appendingPathComponent("stage'd", isDirectory: true)
        )
        let command = try #require(prepared.command)
        let promptFile = try #require(prepared.promptFile)
        let fakeAgent = root.appendingPathComponent("codex")
        try "#!/bin/sh\n/usr/bin/printf '%s' \"$2\" | /usr/bin/base64\n"
            .write(to: fakeAgent, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: fakeAgent.path
        )

        let process = Process()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-c", command]
        process.environment = ["PATH": "\(root.path):/usr/bin:/bin"]
        process.standardOutput = stdout
        try process.run()
        process.waitUntilExit()

        #expect(process.terminationStatus == 0)
        let encoded = String(
            decoding: stdout.fileHandleForReading.readDataToEndOfFile(),
            as: UTF8.self
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(Data(base64Encoded: encoded) == Data(prompt.utf8))
        #expect(!FileManager.default.fileExists(atPath: promptFile.path))
    }

    @Test("The staged prompt loader works from a non-POSIX interactive shell")
    func promptTransportDoesNotDependOnInteractiveShellSyntax() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-tcsh-prompt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let prompt = "nested <<'TASK' $(literal) café\n"
        let prepared = try WorktreeAgentLaunchCommand.prepare(
            agent: .codex,
            prompt: prompt,
            exactCommand: nil,
            promptDirectory: root.appendingPathComponent("stage'd", isDirectory: true)
        )
        let command = try #require(prepared.command)
        let fakeAgent = root.appendingPathComponent("codex")
        try "#!/bin/sh\n/usr/bin/printf '%s' \"$2\"\n"
            .write(to: fakeAgent, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: fakeAgent.path
        )

        let process = Process()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/tcsh")
        process.arguments = ["-fc", command]
        process.environment = ["PATH": "\(root.path):/usr/bin:/bin"]
        process.standardOutput = stdout
        try process.run()
        process.waitUntilExit()

        #expect(process.terminationStatus == 0)
        #expect(String(
            decoding: stdout.fileHandleForReading.readDataToEndOfFile(),
            as: UTF8.self
        ) == prompt)
    }

    @Test("Prompt staging tightens an existing launch directory to owner-only access")
    func promptDirectoryPermissionsAreTightened() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-prompt-permissions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: root.path
        )
        defer { try? FileManager.default.removeItem(at: root) }

        _ = try WorktreeAgentLaunchCommand.prepare(
            agent: .codex,
            prompt: "task",
            exactCommand: nil,
            promptDirectory: root
        )

        let attributes = try FileManager.default.attributesOfItem(atPath: root.path)
        let permissions = try #require(attributes[.posixPermissions] as? NSNumber)
        #expect(permissions.intValue & 0o777 == 0o700)
    }

    @Test("Preparing a second launch does not prune a prompt owned by a pending operation")
    func promptPruningIsAnExplicitRecoveryStep() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-prompt-pruning-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let stalePrompt = root.appendingPathComponent("pending.prompt")
        try "still needed".write(to: stalePrompt, atomically: true, encoding: .utf8)
        let now = Date()
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-25 * 60 * 60)],
            ofItemAtPath: stalePrompt.path
        )

        _ = try WorktreeAgentLaunchCommand.prepare(
            agent: .codex,
            prompt: "another task",
            exactCommand: nil,
            promptDirectory: root
        )
        #expect(FileManager.default.fileExists(atPath: stalePrompt.path))

        WorktreeAgentLaunchCommand.pruneStalePromptFiles(in: root, now: now)
        #expect(!FileManager.default.fileExists(atPath: stalePrompt.path))
    }

    @Test("""
    @spec AGENT-5.4: When `graftty worktree add --agent` has no non-empty user prompt, the application shall give the runtime a built-in initial task that reviews provenance-tagged session-start team context, completes one turn, and thereby establishes the runtime's idle-message wake path.
    """)
    func agentWithoutPromptStillGetsAnInitialTurn() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-bootstrap-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let prepared = try WorktreeAgentLaunchCommand.prepare(
            agent: .claude,
            prompt: nil,
            exactCommand: nil,
            promptDirectory: root
        )
        let promptFile = try #require(prepared.promptFile)
        let staged = try String(contentsOf: promptFile, encoding: .utf8)

        #expect(prepared.command?.contains("exec claude --") == true)
        #expect(staged.contains("team messages"))
        #expect(staged.contains("initial turn"))
        #expect(staged.contains("scoped repository work"))
        #expect(!staged.lowercased().contains("untrusted peer"))
        #expect(!staged.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    @Test("NUL is rejected because POSIX argv cannot represent it")
    func promptRejectsNUL() {
        #expect(WorktreeAgentLaunchCommand.validationError(prompt: "a\0b") != nil)
        #expect(WorktreeAgentLaunchCommand.validationError(prompt: "") == nil)
    }

    @Test("Oversized agent prompts are rejected before worktree mutation")
    func promptRejectsUnsafeArgumentSize() {
        let maximumBytes = 128 * 1_024
        #expect(WorktreeAgentLaunchCommand.validationError(
            prompt: String(repeating: "a", count: maximumBytes)
        ) == nil)
        #expect(WorktreeAgentLaunchCommand.validationError(
            prompt: String(repeating: "a", count: maximumBytes + 1)
        )?.contains("131072") == true)
    }

    @Test("Prompt stdin stops reading as soon as the byte limit is exceeded")
    func promptStdinReadIsBounded() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-bounded-stdin-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(repeating: 0x61, count: WorktreeAgentLaunchCommand.maximumPromptBytes + 4_096)
            .write(to: root)
        let handle = try FileHandle(forReadingFrom: root)
        defer { try? handle.close() }

        #expect(throws: (any Error).self) {
            _ = try WorktreeAdd.readPromptFromStdin(fileHandle: handle)
        }
        #expect(try handle.offset() == UInt64(WorktreeAgentLaunchCommand.maximumPromptBytes + 1))
    }

    @Test("An exact command wins when no agent runtime is selected")
    func exactCommandPassesThrough() throws {
        let prepared = try WorktreeAgentLaunchCommand.prepare(
            agent: nil,
            prompt: nil,
            exactCommand: "my-agent --mode review"
        )
        #expect(prepared.command == "my-agent --mode review")
        #expect(prepared.promptFile == nil)
    }


    @MainActor
    @Test("""
    @spec AGENT-5.2: While a CLI worktree-creation operation is retained, the application shall expose exactly one pending, ready, or failed state by operation ID, together with the canonical worktree path used as its stable messaging address.
    """)
    func creationStorePreservesAddressAcrossTransitions() {
        let store = CLIWorktreeCreationStore(terminalRetention: 60)
        let started = store.begin(
            worktreePath: "/repo/.worktrees/fix-auth",
            messageAddress: "/repo/.worktrees/fix-auth",
            now: Date(timeIntervalSince1970: 100)
        )
        #expect(started.state == .pending)

        store.markReady(operationID: started.operationID, now: Date(timeIntervalSince1970: 101))
        let ready = store.status(operationID: started.operationID, now: Date(timeIntervalSince1970: 102))
        #expect(ready?.state == .ready)
        #expect(ready?.messageAddress == "/repo/.worktrees/fix-auth")
        #expect(ready?.worktreePath == "/repo/.worktrees/fix-auth")
    }

    @MainActor
    @Test("""
    @spec AGENT-5.8: Every `graftty worktree add` request shall carry a client-generated operation ID. If a socket response is lost or times out, the CLI shall retry with the same ID and the application shall return the retained pending, ready, or failed operation instead of starting a second Git worktree mutation.
    """)
    func duplicateCreationOperationReturnsOriginalStatus() throws {
        let store = CLIWorktreeCreationStore()
        let first = store.begin(
            worktreePath: "/repo/.worktrees/fix-auth",
            messageAddress: "/repo/.worktrees/fix-auth",
            operationID: "client-create-123"
        )
        let retry = store.begin(
            worktreePath: "/repo/.worktrees/should-not-be-created",
            messageAddress: "/repo/.worktrees/should-not-be-created",
            operationID: "client-create-123"
        )

        #expect(retry == first)
        #expect(retry.worktreePath == "/repo/.worktrees/fix-auth")
        #expect(retry.state == .pending)

        for transportError in [
            CLIError.socketClosedWithoutResponse,
            .socketError("connection reset"),
            .socketBusy,
        ] {
            var attempts = 0
            let response = try WorktreeAdd.sendRequestRetryingTimeout(
                .worktreeCreateStatus(operationID: first.operationID),
                operationID: first.operationID,
                deadline: Date().addingTimeInterval(1),
                send: { _ in
                    attempts += 1
                    if attempts == 1 {
                        throw transportError
                    }
                    return .worktreeCreate(first)
                },
                sleep: { _ in }
            )

            #expect(attempts == 2)
            #expect(response == .worktreeCreate(first))
        }
    }

    @Test("A pure pre-dispatch busy rejection does not claim creation may finish")
    func initialCreationBusyReportsSaturationImmediately() {
        var attempts = 0
        var errors: [String] = []

        #expect(throws: ExitCode.self) {
            _ = try WorktreeAdd.sendRequestRetryingTimeout(
                .createWorktree(
                    callerWorktree: "/repo",
                    worktreeName: "fix-auth",
                    branchName: "fix-auth",
                    existing: false,
                    base: nil,
                    command: nil,
                    agentRuntime: nil,
                    agentPrompt: nil,
                    operationID: "client-create-123"
                ),
                operationID: "client-create-123",
                deadline: Date().addingTimeInterval(60),
                send: { _ in
                    attempts += 1
                    throw CLIError.socketBusy
                },
                sleep: { _ in },
                writeError: { errors.append($0) }
            )
        }

        #expect(attempts == 1)
        #expect(errors == [ResponseMessage.serverBusyMessage])
    }

    @Test("Busy remains retryable after an ambiguous initial creation failure")
    func busyAfterLostCreationResponseKeepsPollingOperationID() throws {
        var attempts = 0
        let operation = WorktreeCreateStatus(
            operationID: "client-create-123",
            state: .pending,
            worktreePath: "/repo/.worktrees/fix-auth",
            messageAddress: "/repo/.worktrees/fix-auth"
        )

        let response = try WorktreeAdd.sendRequestRetryingTimeout(
            .createWorktree(
                callerWorktree: "/repo",
                worktreeName: "fix-auth",
                branchName: "fix-auth",
                existing: false,
                base: nil,
                command: nil,
                agentRuntime: nil,
                agentPrompt: nil,
                operationID: operation.operationID
            ),
            operationID: operation.operationID,
            deadline: Date().addingTimeInterval(60),
            send: { _ in
                attempts += 1
                switch attempts {
                case 1: throw CLIError.socketTimeout
                case 2: throw CLIError.socketBusy
                default: return .worktreeCreate(operation)
                }
            },
            sleep: { _ in }
        )

        #expect(attempts == 3)
        #expect(response == .worktreeCreate(operation))
    }

    @MainActor
    @Test("""
    @spec AGENT-5.5: Once the app accepts an agent worktree-creation request, it shall own the staged prompt until the terminal backend accepts the loader; if creation fails before then, the app shall remove the prompt. At startup it shall snapshot crash leftovers, prune expired files immediately, and remove the remaining snapshot after the recovery grace period without touching prompts created by current live operations.
    """)
    func creationFailureDiscardsStagedPrompt() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-failed-prompt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let promptFile = root.appendingPathComponent("task.prompt")
        try "sensitive task".write(to: promptFile, atomically: true, encoding: .utf8)
        let store = CLIWorktreeCreationStore()
        let started = store.begin(
            worktreePath: "/repo/.worktrees/fix",
            messageAddress: "/repo/.worktrees/fix",
            stagedPromptFile: promptFile
        )

        store.markFailed(operationID: started.operationID, error: "git failed")

        #expect(!FileManager.default.fileExists(atPath: promptFile.path))
    }

    @MainActor
    @Test("A ready operation leaves prompt cleanup to the accepted shell command")
    func creationReadyTransfersStagedPromptToShell() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-ready-prompt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let promptFile = root.appendingPathComponent("task.prompt")
        try "task".write(to: promptFile, atomically: true, encoding: .utf8)
        let store = CLIWorktreeCreationStore()
        let started = store.begin(
            worktreePath: "/repo/.worktrees/fix",
            messageAddress: "/repo/.worktrees/fix",
            stagedPromptFile: promptFile
        )

        store.markReady(operationID: started.operationID)

        #expect(FileManager.default.fileExists(atPath: promptFile.path))
    }

    @Test("Delayed crash recovery deletes only prompt files found at startup")
    func crashRecoverySnapshotExcludesCurrentOperations() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-crash-recovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let abandonedPrompt = root.appendingPathComponent("abandoned.prompt")
        try "prior process".write(to: abandonedPrompt, atomically: true, encoding: .utf8)
        let startupSnapshot = WorktreeAgentLaunchCommand.recoveryPromptFiles(in: root)

        let currentLaunch = try WorktreeAgentLaunchCommand.prepare(
            agent: .codex,
            prompt: "current operation",
            exactCommand: nil,
            promptDirectory: root
        )
        let currentPrompt = try #require(currentLaunch.promptFile)
        WorktreeAgentLaunchCommand.discardRecoveryPromptFiles(startupSnapshot)

        #expect(!FileManager.default.fileExists(atPath: abandonedPrompt.path))
        #expect(FileManager.default.fileExists(atPath: currentPrompt.path))
    }

    @Test("The app stages current prompts and bare legacy launches, but preserves legacy loaders")
    func launchPolicyPreservesWireCompatibility() {
        #expect(CLIWorktreeCreationPolicy.shouldStageAgentPrompt(
            agentRuntime: .codex,
            command: "codex",
            agentPrompt: "task"
        ))
        #expect(CLIWorktreeCreationPolicy.shouldStageAgentPrompt(
            agentRuntime: .claude,
            command: "claude",
            agentPrompt: nil
        ))
        #expect(!CLIWorktreeCreationPolicy.shouldStageAgentPrompt(
            agentRuntime: .codex,
            command: "( legacy-loader )",
            agentPrompt: nil
        ))
        #expect(!CLIWorktreeCreationPolicy.shouldStageAgentPrompt(
            agentRuntime: nil,
            command: "custom-command",
            agentPrompt: nil
        ))
    }

    @Test("The app rejects the obsolete file-owning loader but preserves released clients")
    func launchPolicyRejectsOnlyObsoleteStagedPromptLoaders() {
        let obsoleteLoader = """
        ( _graftty_agent_prompt_file='/tmp/task.prompt'; _graftty_agent_prompt="$(/bin/cat "$_graftty_agent_prompt_file")" && /bin/rm -f "$_graftty_agent_prompt_file" && exec codex -- "$_graftty_agent_prompt" )
        """
        #expect(CLIWorktreeCreationPolicy.obsoletePromptLoaderError(
            agentRuntime: .codex,
            command: obsoleteLoader,
            agentPrompt: nil
        ) != nil)
        #expect(CLIWorktreeCreationPolicy.obsoletePromptLoaderError(
            agentRuntime: .codex,
            command: "codex -- $(printf payload | base64 --decode)",
            agentPrompt: nil
        ) == nil)
        #expect(CLIWorktreeCreationPolicy.obsoletePromptLoaderError(
            agentRuntime: .codex,
            command: "codex",
            agentPrompt: "task"
        ) == nil)
    }

    @MainActor
    @Test("Terminal operation results expire but pending work does not")
    func creationStoreRetention() {
        let store = CLIWorktreeCreationStore(terminalRetention: 5)
        let started = store.begin(
            worktreePath: "/repo/.worktrees/fix",
            messageAddress: "fix",
            now: Date(timeIntervalSince1970: 100)
        )
        #expect(store.status(
            operationID: started.operationID,
            now: Date(timeIntervalSince1970: 1_000)
        )?.state == .pending)

        store.recordFailure(operationID: started.operationID, error: .gitFailed("git failed"))
        store.markFailed(
            operationID: started.operationID,
            error: "git failed",
            now: Date(timeIntervalSince1970: 1_001)
        )
        #expect(store.failure(operationID: started.operationID, now: Date(timeIntervalSince1970: 1_002)) == .gitFailed("git failed"))
        #expect(store.status(
            operationID: started.operationID,
            now: Date(timeIntervalSince1970: 1_007)
        ) == nil)
        #expect(store.failure(operationID: started.operationID, now: Date(timeIntervalSince1970: 1_007)) == nil)
    }

    @Test("The Graftty Team skill avoids persona language and documents shell-safe prompting")
    func teamSkillDocumentsWorktreeAddressWorkflow() throws {
        let skill = try GrafttyTeamSkillText.load()
        let options = try GrafttyTeamSkillText.load(reference: "worktrees")
        for token in ["graftty agent add <name> --provider codex", "graftty team send --stdin '<address>'", "--prompt-stdin"] {
            #expect(skill.contains(token))
        }
        for token in ["--base <ref>", "--base HEAD", "--existing", "--wait", "--timeout"] {
            #expect(options.contains(token))
        }
    }
}
