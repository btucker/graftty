import ArgumentParser
import Foundation
import GrafttyKit
import GrafttyProtocol

struct Worktree: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Manage worktrees, pins and blockers",
        subcommands: [WorktreeList.self, WorktreeAdd.self, WorktreeRename.self, WorktreeStatus.self, WorktreeRemove.self, WorktreePin.self, WorktreeUnpin.self, WorktreeBlocked.self, WorktreeUnblocked.self, WorktreeKeepAwake.self]
    )
}

struct WorktreeList: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List worktrees across local and paired remote hosts",
        discussion: """
        Examples:
          graftty worktree list
          graftty worktree list --json
          graftty worktree list --json --git
          graftty worktree list --project graftty --local-only
          graftty worktree list --remote "Studio Mac" --json
        """
    )

    @Flag(name: .long, help: "Print the structured multi-host worktree inventory as JSON")
    var json: Bool = false

    @Option(name: .long, help: "Project name or path (defaults to the caller's project, or all tracked projects outside a worktree)")
    var project: String?

    @Option(name: .long, help: "Restrict to one paired remote host by name or device ID")
    var remote: String?

    @Flag(name: .long, help: "Query only local worktrees without paired remote hosts")
    var localOnly: Bool = false

    @Flag(name: .long, help: "Include bounded Git dirty/divergence/changed-file summaries for local on-disk worktrees")
    var git: Bool = false

    func validate() throws {
        if localOnly, (remote != nil || project?.hasPrefix(WorktreeReference.remotePrefix) == true) {
            throw ValidationError("--local-only cannot be combined with a remote target")
        }
        if let project, project.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--project must not be empty")
        }
        if let remote, remote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--remote must not be empty")
        }
    }

    func run() throws {
        try execute()
    }

    func resolvedProjectSelector(
        workingDirectory: String = FileManager.default.currentDirectoryPath,
        resolveCurrentWorktree: () -> String? = { try? WorktreeResolver.resolve() }
    ) -> String? {
        if let project {
            if remote == nil, (project.contains("/") || project == "." || project == "..") {
                let candidate = project.hasPrefix("/") ? project : workingDirectory + "/" + project
                if let resolved = CanonicalPath.canonicalizeExisting(candidate) {
                    return resolved
                }
            }
            return project
        }
        if remote == nil {
            return resolveCurrentWorktree()
        }
        return nil
    }

    func execute(
        workingDirectory: String = FileManager.default.currentDirectoryPath,
        resolveCurrentWorktree: () -> String? = { try? WorktreeResolver.resolve() },
        send: (NotificationMessage) throws -> ResponseMessage = { try SocketClient.sendExpectingResponse($0) },
        writeLine: (String) -> Void = { print($0) }
    ) throws {
        try CapabilityProbe.require([.worktreeList], send: send)
        let selector = resolvedProjectSelector(
            workingDirectory: workingDirectory,
            resolveCurrentWorktree: resolveCurrentWorktree
        )
        let response = try CLIEnv.sendRequest(
            .listWorktrees(project: selector, remote: remote, localOnly: localOnly, includeGit: git),
            using: send,
            writeError: CLIEnv.printError
        )
        let result = try CLIEnv.expect(response, for: "worktree list") {
            if case .worktreeList(let result) = $0 { result } else { nil }
        }
        if json {
            let encoder = JSONEncoder.iso8601()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            writeLine(String(decoding: try encoder.encode(result), as: UTF8.self))
        } else {
            for line in Self.formatHuman(result) {
                writeLine(line)
            }
        }
    }

    static func formatHuman(_ result: WorktreeListResult) -> [String] {
        var lines: [String] = []
        let byHost = Dictionary(grouping: result.worktrees, by: \.hostID)
        for host in result.hosts {
            let suffix = host.isLocal ? "local" : host.status.rawValue
            lines.append("[\(host.label) (\(suffix))]")
            if let reason = host.gitStatusOmittedReason {
                lines.append("  (git: \(reason))")
            }
            let rows = byHost[host.id] ?? []
            if rows.isEmpty {
                if host.status == .connected {
                    lines.append("  (no matching worktrees)")
                } else {
                    lines.append("  (host \(host.status.rawValue))")
                }
                continue
            }
            let nameWidth = min(32, max(12, rows.map(\.name.count).max() ?? 12))
            let branchWidth = min(28, max(10, rows.map(\.branch.count).max() ?? 10))
            for item in rows {
                let pin = item.isMain ? "*" : (item.isPinned ? "+" : " ")
                let nameCol = item.name.padding(toLength: nameWidth, withPad: " ", startingAt: 0)
                let branchCol = item.branch.padding(toLength: branchWidth, withPad: " ", startingAt: 0)
                var badges: [String] = [item.state.rawValue]
                if let sidebarName = item.sidebarName {
                    badges.append("sidebar:\(sidebarName)")
                }
                if let pr = item.pr {
                    badges.append("#\(pr.number):\(pr.state.rawValue)/\(pr.checks.rawValue)")
                }
                if item.attention.pendingAsk != nil {
                    badges.append("ASK")
                }
                if !item.attention.unreadNotices.isEmpty {
                    badges.append("NOTICE(\(item.attention.unreadNotices.count))")
                }
                if item.blocker != nil {
                    badges.append("BLOCKED")
                } else if item.isArchived {
                    badges.append("ARCHIVED")
                }
                if let git = item.git, git.isDirty {
                    let dirtyCount = git.stagedCount + git.unstagedCount + git.untrackedCount
                    badges.append("dirty:\(dirtyCount)")
                }
                let badgeText = badges.joined(separator: " ")
                let summary = item.brief?.completed ?? ""
                let tail = summary.isEmpty ? "" : "  \(summary)"
                lines.append("  \(pin) \(nameCol)  \(branchCol)  \(badgeText)\(tail)")
            }
        }
        return lines
    }
}

struct WorktreeAdd: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add",
        abstract: "Create a worktree and launch the selected or default agent",
        discussion: """
        Examples:
          graftty worktree add fix-auth
          graftty worktree add fix-auth --project "Other Project"
          graftty worktree add fix-auth --remote "Studio Mac" --agent codex
          graftty worktree add fix-auth --remote "Laptop" --project /Users/me/other
          graftty worktree add fix-auth --agent codex
          graftty worktree add fix-auth --agent claude --prompt "Fix the auth tests"
          graftty worktree add fix-auth --agent codex --prompt-stdin <<'GRAFTTY_PROMPT'
          Review the failing tests without expanding $(shell syntax).
          GRAFTTY_PROMPT
          graftty worktree add review-pr --base origin/main --agent codex
          graftty worktree add review-pr --branch existing-branch --existing --agent codex

        Select a local Git project by exact name or repository path with --project.
        If multiple projects share a name, use an absolute path. Start a
        relative path with ./ or ../, or include a directory separator.
        With --project, Git revisions such as --base HEAD resolve in the
        destination project's main checkout.

        --remote uses a connected Mac or Linux host.
        The default matches the caller's Git origin; --project overrides it with
        a destination name or absolute path. Equivalent GitHub/GitLab SSH and
        HTTPS origins match even when project names differ. Missing origins or multiple
        matching checkouts require --project; names are never a fallback.
        If the host has no checkout of that origin, Graftty first sets up the
        project there: it copies committed branches and tags, including unpushed
        commits, with your Git author, agent skills and plugins, and installs the
        agent named by --agent if it is missing. With --agent claude it can also
        copy your Claude preferences and global CLAUDE.md. This needs a connection opened
        from this Mac. The command waits for setup, up to --timeout; the app
        finishes setup and creation after a timeout.
        Git revisions, including --base HEAD, resolve on the destination's
        main checkout. Setup does not copy remote-tracking branches, so on a first
        launch name a local branch, such as --base main, not origin/main. Later launches transfer no local commits, and
        uncommitted edits are never transferred.
        Graftty must support remote worktree creation here and on the host.

        By default, the command returns once the app accepts creation and
        prints the pending operation ID and stable message address. The app
        waits for Git to finish, then launches the agent even
        after this CLI exits. Use --wait to block until launch is accepted.
        Inspect progress and recent Git output with `graftty worktree status <operation-id>`.
        After a host restart, Git may still be running. Pane launch stays interrupted.
        Initial agent prompts are also saved in the worktree's durable inbox
        so an agent launched later can recover the task.
        Send guidance with `graftty team send --stdin <address>`; messages
        queued before the agent process finishes starting are delivered at
        session start.
        """
    )

    @Argument(help: "Worktree directory name under <repo>/.worktrees")
    var name: String

    @Option(name: .long, help: "Connected host name or device ID on which to create the worktree")
    var remote: String?

    @Option(name: .long, help: "Tracked destination project name or path (absolute path for --remote)")
    var project: String?

    @Option(name: .long, help: "Branch name (default: normalized worktree name)")
    var branch: String?

    @Option(name: .long, help: "Git revision from which to create the new branch (default: repository default branch or HEAD)")
    var base: String?

    @Flag(name: .long, help: "Check out an existing local branch instead of creating a new branch")
    var existing: Bool = false

    @Option(name: .long, help: "Agent runtime to launch: codex, claude, or antigravity (default: the destination host's default agent)")
    var agent: String?

    @OptionGroup var launch: AgentLaunchOptions

    @Option(name: .long, help: "Initial task for the selected or default agent")
    var prompt: String?

    @Flag(name: .long, help: "Read the initial agent prompt from standard input")
    var promptStdin: Bool = false

    @Option(name: .long, help: "Exact shell command to launch instead of --agent")
    var command: String?

    @Flag(name: .long, help: "Wait until Git finishes and the pane accepts the launch command")
    var wait: Bool = false

    @Flag(name: .long, help: "Return once creation is accepted, then create and launch in the app (default)")
    var async: Bool = false

    @Option(name: .long, help: "Maximum seconds to wait for acceptance, or completion with --wait; the app continues after timeout")
    var timeout: Int = 300

    func validate() throws {
        if wait && async {
            throw ValidationError("--wait and --async are mutually exclusive")
        }
        for (flag, value) in [("--remote", remote), ("--project", project)] {
            if let value, value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ValidationError("\(flag) must not be empty")
            }
        }
        try launch.validateAgentLaunch(enabled: command == nil)
        try AgentLaunchFlags.validate(agent: agent, prompt: prompt, promptStdin: promptStdin, command: command,
                                      usesDefaultAgent: command == nil)
        if base != nil && existing {
            throw ValidationError("--base cannot be used with --existing")
        }
        if let command, command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--command must not be empty")
        }
        guard timeout > 0 else {
            throw ValidationError("--timeout must be greater than 0")
        }
    }

    func run() throws {
        let names = WorktreeRequestNames.resolve(name: name, branch: branch, existing: existing)
        if let error = WorktreeCreationInput.validationError(
            worktreeName: names.worktree,
            branchName: names.branch,
            existing: existing,
            base: base
        ) {
            throw ValidationError(error)
        }

        let projectWorktree = remote == nil ? try project.map { try LocalProjectLookup.resolve($0) } : nil
        let resolvedPrompt = try promptStdin ? Self.readPromptFromStdin() : prompt
        if let error = WorktreeAgentLaunchCommand.validationError(prompt: resolvedPrompt) {
            throw ValidationError(error)
        }
        let deadline = Date().addingTimeInterval(TimeInterval(timeout))
        if remote == nil, command == nil {
            let operation = try managedCreationRequest(projectWorktree: projectWorktree, resolvedPrompt: resolvedPrompt)
            let records = try AgentCLI.exchange(operation, deadline: deadline, providerOption: "--agent")
            try AgentCLI.printRecords(records, json: false, includeDetailsCommand: projectWorktree == nil)
            if wait, let id = records.first?.operationID {
                try waitForCreation(response: CLIEnv.sendRequest(.worktreeCreateStatus(operationID: id)), deadline: deadline)
            }
            return
        }
        // Capability probes use the same two-second request transport as the
        // mutation. Give transient app stalls a short bounded retry window,
        // while preserving most of the caller's timeout for the real work.
        let capabilityDeadline = min(
            deadline,
            Date().addingTimeInterval(5)
        )
        try CapabilityProbe.require(requiredCapabilities, retryTransportFailuresUntil: capabilityDeadline)
        let agentRuntime = agent.flatMap { TeamHookRuntime(rawValue: $0) }
        let callerWorktree = try projectWorktree ?? (project == nil ? CLIEnv.resolveWorktree() : "")
        let operationID = UUID().uuidString.lowercased()
        let response = try Self.sendRequestRetryingTimeout(
            creationRequest(
                callerWorktree: callerWorktree,
                names: names,
                agentRuntime: agentRuntime,
                resolvedPrompt: resolvedPrompt,
                operationID: operationID
            ),
            operationID: operationID,
            deadline: deadline
        )

        try waitForCreation(response: response, deadline: deadline)
    }

    func managedCreationRequest(projectWorktree: String?, resolvedPrompt: String?) throws -> AgentControlRequest {
        var operation = try AgentCLI.request(.add, projectWorktree: projectWorktree)
        operation.name = name
        operation.provider = agent.flatMap(TeamHookRuntime.init(rawValue:))
        launch.apply(to: &operation)
        operation.prompt = resolvedPrompt
        operation.base = base
        operation.branch = branch
        operation.existing = existing
        return operation
    }

    func waitForCreation(
        response initialResponse: ResponseMessage,
        deadline: Date,
        sendStatus: ((String) throws -> ResponseMessage)? = nil,
        sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
        writeLine: (String) -> Void = { print($0) }
    ) throws {
        var response = initialResponse
        while true {
            let operation = try CLIEnv.expect(response, for: "worktree add",
                                                 writeError: { CLIEnv.printError(AgentPreference.explain($0, option: "--agent")) }) {
                if case .worktreeCreate(let operation) = $0 { operation } else { nil }
            }
            switch operation.state {
            case .pending:
                if !wait {
                    let path = WorktreeAgentLaunchCommand.shellLiteral(operation.worktreePath)
                    let address = WorktreeAgentLaunchCommand.shellLiteral(operation.messageAddress)
                    writeLine("pending operation=\(operation.operationID)  worktree=\(path)  address=\(address)")
                    writeLine("inspect=" + RemoteWorktreeRequest.statusCommand(operationID: operation.operationID, target: remote))
                    if let agent {
                        writeLine("agent=\(agent)  launch=after-worktree-ready  message-with=graftty team send --stdin \(address)")
                        writeLine("handoff=pending  parent-action=pause delegated scope and confirm child reachability with graftty team list --json")
                    }
                    return
                }
                guard Date() < deadline else {
                    let hint = remote.map { ". " + RemoteWorktreeRequest.recoveryAdvice(operationID: operation.operationID, target: $0) } ?? ""
                    CLIEnv.printError("timed out waiting for worktree creation; operation \(operation.operationID) may still finish\(hint)")
                    throw ExitCode(1)
                }
                sleep(0.1)
                if let sendStatus {
                    response = try sendStatus(operation.operationID)
                } else {
                    response = try Self.sendRequestRetryingTimeout(
                        statusRequest(operationID: operation.operationID),
                        operationID: operation.operationID,
                        deadline: deadline
                    )
                }
            case .ready:
                for line in Self.successOutputLines(
                    worktreePath: operation.worktreePath,
                    messageAddress: operation.messageAddress,
                    agent: agent
                ) {
                    writeLine(line)
                }
                return
            case .failed:
                CLIEnv.printError(operation.error ?? "worktree creation failed")
                throw ExitCode(1)
            }
        }
    }

    /// What this invocation needs from the running app, in the order their
    /// errors are reported.
    var requiredCapabilities: [ControlCapability] {
        var needed: [ControlCapability] = remote == nil ? [] : [.remoteWorktree]
        needed.append(.worktreeCreateIdempotency)
        if agent != nil || command == nil { needed.append(.agentPromptStaging) }
        if launch.selection != nil { needed.append(.agentModel) }
        if base != nil { needed.append(.worktreeBase) }
        return needed
    }

    static func successOutputLines(
        worktreePath: String,
        messageAddress: String,
        agent: String?
    ) -> [String] {
        let path = WorktreeAgentLaunchCommand.shellLiteral(worktreePath)
        let address = WorktreeAgentLaunchCommand.shellLiteral(messageAddress)
        var lines = ["created worktree=\(path)  address=\(address)"]
        if let agent {
            lines.append("agent=\(agent)  message-with=graftty team send --stdin \(address)")
            lines.append(
                "handoff=pending  parent-action=pause delegated scope and confirm child reachability with graftty team list --json"
            )
            lines.append(
                "after-reachable=stop working on delegated scope; continue only separate work"
            )
        }
        return lines
    }

    static func readPromptFromStdin(
        fileHandle: FileHandle = .standardInput
    ) throws -> String {
        let maximumBytes = WorktreeAgentLaunchCommand.maximumPromptBytes
        var data = Data()
        while data.count <= maximumBytes {
            let remaining = maximumBytes + 1 - data.count
            guard let chunk = try fileHandle.read(upToCount: min(64 * 1_024, remaining)),
                  !chunk.isEmpty else { break }
            data.append(chunk)
        }
        if data.count > maximumBytes {
            throw ValidationError(WorktreeAgentLaunchCommand.oversizedPromptError)
        }
        guard let prompt = String(data: data, encoding: .utf8), !prompt.isEmpty else {
            throw ValidationError("--prompt-stdin requires a non-empty UTF-8 prompt")
        }
        return prompt
    }

    func creationRequest(
        callerWorktree: String,
        names: (worktree: String, branch: String),
        agentRuntime: TeamHookRuntime?,
        resolvedPrompt: String?,
        operationID: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> NotificationMessage {
        if let remote {
            let creation = RemoteWorktreeCreation(
                callerWorktree: callerWorktree, project: project,
                worktreeName: names.worktree, branchName: names.branch, existing: existing,
                base: base, command: command ?? agentRuntime?.rawValue,
                agentRuntime: agentRuntime, agentPrompt: resolvedPrompt,
                operationID: operationID ?? UUID().uuidString.lowercased()
            )
            if let selection = launch.selection {
                return .remoteWorktree(target: remote, request: .createWithSelection(creation, selection))
            }
            return .remoteWorktree(target: remote, request: command == nil && agentRuntime == nil
                ? .createDefaultAgent(creation) : .create(creation))
        }
        return .createWorktree(
            callerWorktree: callerWorktree,
            worktreeName: names.worktree,
            branchName: names.branch,
            existing: existing,
            base: base,
            // The capability check in `run()` guarantees the app will replace
            // this bare fallback with its staged loader before starting Git.
            command: command ?? agentRuntime?.rawValue,
            agentRuntime: agentRuntime,
            agentPrompt: resolvedPrompt,
            operationID: operationID, selection: launch.selection,
            sourcePaneSessionName: TeamRegisterPaneResolver.paneSessionName(env: environment)
        )
    }

    func statusRequest(operationID: String) -> NotificationMessage {
        if let remote {
            return .remoteWorktree(target: remote, request: .status(operationID: operationID))
        }
        return .worktreeCreateStatus(operationID: operationID)
    }

    static func sendRequestRetryingTimeout(
        _ message: NotificationMessage,
        operationID: String,
        deadline: Date,
        send: (NotificationMessage) throws -> ResponseMessage = {
            try SocketClient.sendExpectingResponse($0)
        },
        now: () -> Date = Date.init,
        sleep: (TimeInterval) -> Void = {
            Thread.sleep(forTimeInterval: $0)
        },
        writeError: (String) -> Void = CLIEnv.printError
    ) throws -> ResponseMessage {
        let activity: String
        switch message {
        case .worktreeRemoveStatus: activity = "worktree removal"
        case .agent: activity = "agent launch"
        default: activity = "worktree creation"
        }
        let retryHint: String
        if case .remoteWorktree(let target, _) = message {
            retryHint = ". " + RemoteWorktreeRequest.recoveryAdvice(operationID: operationID, target: target)
        } else if case .agent(let request) = message, request.worktree != nil {
            retryHint = ". Rerun the same command with --operation-id \(operationID)"
        } else {
            retryHint = ""
        }
        func reportUnconfirmedLaunch() {
            switch message {
            case .agent, .remoteWorktree:
                writeError("\(activity) operation \(operationID) may still finish\(retryHint)")
            default: break
            }
        }
        var operationMayExist: Bool
        switch message {
        case .worktreeCreateStatus, .worktreeRemoveStatus, .remoteWorktree(_, .status):
            operationMayExist = true
        default:
            operationMayExist = false
        }
        while true {
            do {
                let response = try send(message)
                switch (message, response) {
                case (.remoteWorktree, .worktreeCreateRetry(operationID)),
                     (.remoteWorktree(_, .status), .worktreeSetupPending(operationID)),
                     (.remoteWorktree(_, .status), .worktreeStatusUnavailable(operationID, _)):
                    throw CLIError.socketTimeout
                default: break
                }
                return response
            } catch let error as CLIError {
                switch error {
                case .socketBusy:
                    // Busy is a pre-dispatch rejection. With no earlier
                    // ambiguous failure, the server cannot have created the
                    // operation, so do not wait the full worktree deadline or
                    // claim that it may finish. Once a request might have been
                    // admitted, keep polling the stable operation ID.
                    guard operationMayExist else {
                        writeError(error.description)
                        throw ExitCode(1)
                    }
                    if now() < deadline {
                        sleep(0.1)
                        continue
                    }
                    writeError(
                        "timed out waiting for \(activity); operation \(operationID) may still finish\(retryHint)"
                    )
                    throw ExitCode(1)
                case .socketTimeout, .socketClosedWithoutResponse,
                     .socketError:
                    operationMayExist = true
                    if now() < deadline {
                        sleep(0.1)
                        continue
                    }
                    writeError(
                        "timed out waiting for \(activity); operation \(operationID) may still finish\(retryHint)"
                    )
                    throw ExitCode(1)
                case .socketPermissionDenied:
                    writeError(error.description)
                    if operationMayExist {
                        writeError("\(activity) operation \(operationID) may still finish\(retryHint)")
                    }
                    throw ExitCode(1)
                case .notInsideWorktree, .appNotRunning, .staleControlSocket,
                     .socketPathTooLong, .responseTooLarge:
                    writeError(error.description)
                    if case .responseTooLarge = error { operationMayExist = true }
                    if operationMayExist { reportUnconfirmedLaunch() }
                    throw ExitCode(1)
                }
            } catch {
                writeError("Decode error: \(error)")
                reportUnconfirmedLaunch()
                throw ExitCode(1)
            }
        }
    }

}

struct WorktreeStatus: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status",
        abstract: "Inspect worktree creation progress and recent Git output")

    @Argument(help: "Operation ID printed by worktree add")
    var operationID: String

    @Option(name: .long, help: "Host that owns this creation")
    var remote: String?

    @Flag(name: .long, help: "Print the status as JSON")
    var json = false

    func run() throws {
        try run(send: { try SocketClient.sendExpectingResponse($0) }, writeLine: { print($0) })
    }

    func run(send: (NotificationMessage) throws -> ResponseMessage, writeLine: (String) -> Void) throws {
        let request: NotificationMessage = remote.map {
            .remoteWorktree(target: $0, request: .status(operationID: operationID))
        } ?? .worktreeCreateStatus(operationID: operationID)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        func writeStatus(_ state: String, message: String? = nil) throws {
            if json {
                var fields = ["operation_id": operationID, "state": state]
                fields["message"] = message
                writeLine(String(decoding: try encoder.encode(fields), as: UTF8.self))
            } else {
                writeLine("\(state)  " + (message ?? "Setting up the project. Check again shortly."))
            }
        }
        let response: ResponseMessage
        do {
            response = try send(request)
        } catch let error as CLIError {
            guard let remote else { throw CLIEnv.fail(error.description) }
            switch error {
            case .socketTimeout, .socketClosedWithoutResponse, .socketBusy, .socketError:
                let advice = RemoteWorktreeRequest.recoveryAdvice(operationID: operationID, target: remote)
                try writeStatus("unavailable", message: error.description + " " + advice)
                throw ExitCode(1)
            default: throw CLIEnv.fail(error.description)
            }
        } catch {
            throw CLIEnv.fail("Decode error: \(error)")
        }
        if let remote {
            switch response {
            case .worktreeSetupPending(operationID):
                return try writeStatus("pending")
            case .worktreeStatusUnavailable(operationID, let message):
                return try writeStatus("unavailable", message: message)
            case .worktreeCreateRetry(operationID):
                return try writeStatus("unavailable", message: RemoteWorktreeRequest.recoveryAdvice(operationID: operationID, target: remote))
            default: break
            }
        }
        let status = try CLIEnv.expect(response, for: "worktree status") {
            if case .worktreeCreate(let status) = $0 { status } else { nil }
        }
        if json {
            writeLine(String(decoding: try encoder.encode(status), as: UTF8.self))
        } else {
            writeLine("\(status.progress?.label ?? status.state.rawValue)  worktree=\(status.worktreePath)")
            if let progress = status.progress {
                writeLine("Elapsed: \(Int(progress.elapsed()))s")
                if progress.outputTruncated { writeLine("[Earlier output omitted; showing recent output]") }
                if !progress.output.isEmpty { writeLine(progress.output) }
            }
            if let error = status.error ?? status.progress?.error { writeLine(WorktreeCreationProgress.plainText(error)) }
        }
    }
}

struct WorktreeRemove: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "remove",
        abstract: "Remove a linked worktree while preserving its branch",
        discussion: """
        The target may be an absolute worktree path, "." for the current
        worktree, or a worktree name printed by `graftty team list`.
        If that name exists in more than one repository, use an absolute path.

        Removal fails when Git finds modified, staged, or untracked files.
        Pass --force to mirror Graftty's “Force Delete” action.
        Pinned linked worktrees also require --pinned. --force does not
        authorize removing a pinned worktree. The main checkout cannot be removed.

        Pass --dry-run to evaluate guards (main checkout, pin, in-flight,
        uncommitted/untracked files, optional --if-merged, and active agent
        count) and print the verdict without waking or deleting anything.
        Pass --if-merged to refuse removal unless the worktree has a merged PR
        or HEAD is an ancestor of the repository's default branch.
        Pass --json for machine-readable output.

        Removal ends everything running under the worktree's terminals. It leaves
        processes that detached from them, such as background servers, and prints
        their PIDs. One can be a service that other worktrees use, so check it
        before ending it with `kill`.

        Examples:
          graftty worktree remove feature-auth
          graftty worktree remove /repo/.worktrees/feature-auth
          graftty worktree remove feature-auth --force
          graftty worktree remove release-agent --pinned
          graftty worktree remove feature-auth --dry-run --if-merged --json
          graftty worktree remove feature-auth --if-merged
        """
    )

    @Argument(help: "Worktree name, absolute path, or . for the current worktree")
    var target: String

    @Flag(name: .long, help: "Remove even when the worktree contains uncommitted or untracked files")
    var force: Bool = false

    @Flag(name: .long, help: "Authorize removing a pinned linked worktree; required independently of --force")
    var pinned: Bool = false

    @Flag(name: .long, help: "Evaluate guards and print the removal verdict without waking or deleting the worktree")
    var dryRun: Bool = false

    @Flag(name: .long, help: "Refuse removal unless the branch has a merged PR or HEAD is an ancestor of the default branch")
    var ifMerged: Bool = false

    @Flag(name: .long, help: "Print the result as JSON")
    var json: Bool = false

    @Option(name: .long, help: "Maximum seconds to wait for worktree removal")
    var timeout: Int = 300

    func validate() throws {
        guard timeout > 0 else {
            throw ValidationError("--timeout must be greater than 0")
        }
    }

    func run() throws {
        let worktreePath: String
        if target == "." {
            worktreePath = try CLIEnv.resolveWorktree()
        } else {
            switch Self.resolveTarget(target) {
            case .resolved(let path):
                worktreePath = path
            case .unknown:
                throw ValidationError(
                    "unknown worktree '\(target)'; use an absolute tracked path or a name from `graftty team list`"
                )
            case .ambiguous(let paths):
                let candidates = paths.map { "  \($0)" }.joined(separator: "\n")
                throw ValidationError(
                    "worktree name '\(target)' is ambiguous; use an absolute path:\n\(candidates)"
                )
            }
        }

        try requirePinnedRemovalSupport()

        let response = try CLIEnv.sendRequest(removalRequest(worktreePath: worktreePath))
        if dryRun {
            try handleDryRunResponse(response)
            return
        }
        let deadline = Date().addingTimeInterval(TimeInterval(timeout))
        try waitForRemoval(response: response, deadline: deadline)
    }

    func handleDryRunResponse(
        _ response: ResponseMessage,
        writeLine: (String) -> Void = { print($0) },
        writeError: (String) -> Void = CLIEnv.printError
    ) throws {
        let result = try CLIEnv.expect(response, for: "worktree remove --dry-run", writeError: writeError) {
            if case .worktreeRemoveDryRun(let result) = $0 { result } else { nil }
        }
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            writeLine(String(decoding: try encoder.encode(result), as: UTF8.self))
            return
        }
        for line in Self.dryRunLines(result) {
            writeLine(line)
        }
    }

    static func dryRunLines(_ result: WorktreeRemoveDryRunResult) -> [String] {
        let path = WorktreeAgentLaunchCommand.shellLiteral(result.worktreePath)
        var summary = "dry-run would-remove=\(result.wouldRemove)  worktree=\(path)"
        summary += "  dirty=\(result.isDirty)  pinned=\(result.isPinned)"
        if let isMerged = result.isMerged {
            summary += "  merged=\(isMerged)"
        }
        summary += "  active-agents=\(result.activeAgentCount)"
        var lines = [summary]
        for blocker in result.blockers {
            lines.append("blocker: \(blocker)")
        }
        if let shortStatus = result.shortStatus, !shortStatus.isEmpty {
            lines.append(shortStatus)
        }
        if result.forceAllowed {
            lines.append("Rerun with --force to remove it anyway.")
        }
        return lines + detachedLines(result.detachedProcesses, heading: "Detached processes that removal would leave running:")
    }

    static func detachedLines(_ processes: [DetachedProcess]?, heading: String) -> [String] {
        guard let processes, !processes.isEmpty else { return [] }
        return [heading] + processes.map { process in
            let ports = process.ports.isEmpty ? "" : "  port=" + process.ports.map(String.init).joined(separator: ",")
            return "  pid=\(process.pid)  \(process.name)\(ports)"
        }
    }

    func waitForRemoval(
        response initialResponse: ResponseMessage,
        deadline: Date,
        send: (NotificationMessage) throws -> ResponseMessage = {
            try SocketClient.sendExpectingResponse($0)
        },
        now: () -> Date = Date.init,
        sleep: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:),
        writeLine: (String) -> Void = { print($0) },
        writeError: (String) -> Void = CLIEnv.printError
    ) throws {
        var response = initialResponse
        while true {
            let operation = try CLIEnv.expect(response, for: "worktree remove", writeError: writeError) {
                if case .worktreeRemove(let operation) = $0 { operation } else { nil }
            }
            switch operation.state {
            case .pending:
                guard now() < deadline else {
                    writeError(
                        "timed out waiting for worktree removal; operation \(operation.operationID) may still finish"
                    )
                    throw ExitCode(1)
                }
                sleep(0.1)
                response = try WorktreeAdd.sendRequestRetryingTimeout(
                    .worktreeRemoveStatus(operationID: operation.operationID),
                    operationID: operation.operationID,
                    deadline: deadline,
                    send: send, now: now, sleep: sleep, writeError: writeError
                )
            case .removed:
                if json {
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    writeLine(String(decoding: try encoder.encode(operation), as: UTF8.self))
                } else {
                    let path = WorktreeAgentLaunchCommand.shellLiteral(
                        operation.worktreePath
                    )
                    writeLine("removed worktree=\(path)  branch-preserved=true")
                    Self.detachedLines(operation.remainingProcesses, heading: "Detached processes still running:").forEach(writeLine)
                }
                return
            case .failed:
                writeError(Self.failureMessage(operation))
                throw ExitCode(1)
            }
        }
    }

    func removalRequest(worktreePath: String) -> NotificationMessage {
        if dryRun || ifMerged {
            return .removeWorktreeGuarded(
                worktreePath: worktreePath,
                force: force,
                pinned: pinned,
                dryRun: dryRun,
                ifMerged: ifMerged
            )
        }
        return .removeWorktree(
            worktreePath: worktreePath,
            force: force,
            pinned: pinned
        )
    }

    var requiredCapabilities: [ControlCapability] {
        if dryRun || ifMerged {
            return [.worktreePinnedRemoval, .worktreeRemovePreflight]
        }
        return [.worktreePinnedRemoval]
    }

    func requirePinnedRemovalSupport(
        send: (NotificationMessage) throws -> ResponseMessage = { try SocketClient.sendExpectingResponse($0) }
    ) throws {
        // Probe for the guard even without --pinned: an older app could
        // otherwise remove a pinned row using the legacy removal request.
        // When --dry-run or --if-merged is set, also require preflight support
        // so an older app cannot silently ignore safety flags and delete.
        try CapabilityProbe.require(requiredCapabilities, send: send)
    }

    static func resolveTarget(
        _ target: String,
        stateDirectory: URL = AppState.defaultDirectory
    ) -> WorktreeRemoveTargetResolution {
        guard let state = try? AppState.loadForLookup(from: stateDirectory) else {
            return .unknown
        }
        if NSString(string: target).isAbsolutePath {
            let standardized = URL(fileURLWithPath: target)
                .standardizedFileURL.path
            return state.worktree(forPath: standardized) == nil
                ? .unknown
                : .resolved(standardized)
        }
        let matches = state.repos
            .flatMap(\.worktrees)
            .filter {
                WorktreeNameSanitizer.sanitize($0.branch) == target
            }
            .map(\.path)
        switch matches.count {
        case 0:
            return .unknown
        case 1:
            return .resolved(matches[0])
        default:
            return .ambiguous(matches)
        }
    }

    static func failureMessage(_ operation: WorktreeRemoveStatus) -> String {
        var sections = [operation.error ?? "worktree removal failed"]
        if let shortStatus = operation.shortStatus, !shortStatus.isEmpty {
            sections.append(shortStatus)
        }
        if operation.forceAllowed {
            sections.append("Rerun with --force to remove it anyway.")
        }
        return sections.joined(separator: "\n\n")
    }
}

enum WorktreeRemoveTargetResolution: Equatable {
    case resolved(String)
    case unknown
    case ambiguous([String])
}

/// `--agent`, `--prompt`, and `--prompt-stdin` rules shared by
/// `worktree add` and `pane add`.
enum AgentLaunchFlags {
    static func validate(agent: String?, prompt: String?, promptStdin: Bool, command: String?, usesDefaultAgent: Bool = false) throws {
        if agent != nil && command != nil {
            throw ValidationError("--agent and --command are mutually exclusive")
        }
        if prompt != nil && promptStdin {
            throw ValidationError("--prompt and --prompt-stdin are mutually exclusive")
        }
        if (prompt != nil || promptStdin) && agent == nil && !usesDefaultAgent {
            throw ValidationError("--prompt and --prompt-stdin require --agent")
        }
        if let agent, TeamHookRuntime(rawValue: agent) == nil {
            throw ValidationError("--agent must be one of: codex, claude, antigravity")
        }
    }
}

/// Checks that the running app supports what a command is about to rely on.
/// ATTN-1.30: one `capabilities` request covers every needed capability; an
/// app that predates it gets the single-capability probes it does answer.
enum CapabilityProbe {
    static func require(
        _ needed: [ControlCapability],
        retryTransportFailuresUntil deadline: Date? = nil,
        send: (NotificationMessage) throws -> ResponseMessage = {
            try SocketClient.sendExpectingResponse($0)
        },
        now: () -> Date = Date.init,
        sleep: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)
    ) throws {
        guard let first = needed.first else { return }
        let response = try exchange(.capabilities, verificationMessage: first.verificationMessage,
                                    retryingCloseWithoutResponse: false,
                                    deadline: deadline, send: send, now: now, sleep: sleep)
        if case .capabilities(let names)? = response {
            let advertised = Set(names)
            if let missing = needed.first(where: { !advertised.contains($0.rawValue) }) {
                CLIEnv.printError(missing.unsupportedMessage)
                throw ExitCode(1)
            }
            return
        }
        // Apps before ATTN-2.27 drop the unknown request without answering.
        for capability in needed {
            guard let legacyProbe = capability.legacyProbe else {
                CLIEnv.printError(capability.unsupportedMessage)
                throw ExitCode(1)
            }
            switch try exchange(legacyProbe, verificationMessage: capability.verificationMessage,
                                retryingCloseWithoutResponse: true,
                                deadline: deadline, send: send, now: now, sleep: sleep) {
            case .ok?:
                continue
            case .error?:
                CLIEnv.printError(capability.unsupportedMessage)
            default:
                CLIEnv.printError(capability.verificationMessage)
            }
            throw ExitCode(1)
        }
    }

    /// Sends `request`, retrying transient transport failures until
    /// `deadline`. Returns nil for a close without a response when
    /// `retryingCloseWithoutResponse` is false, which is how an app that
    /// predates the request answers it.
    private static func exchange(
        _ request: NotificationMessage,
        verificationMessage: String,
        retryingCloseWithoutResponse: Bool,
        deadline: Date?,
        send: (NotificationMessage) throws -> ResponseMessage,
        now: () -> Date,
        sleep: (TimeInterval) -> Void
    ) throws -> ResponseMessage? {
        while true {
            do {
                return try send(request)
            } catch let error as CLIError {
                switch error {
                case .socketClosedWithoutResponse where !retryingCloseWithoutResponse:
                    return nil
                case .socketTimeout, .socketClosedWithoutResponse,
                     .socketError:
                    if let deadline, now() < deadline {
                        sleep(0.1)
                        continue
                    }
                    CLIEnv.printError(verificationMessage)
                case .socketBusy:
                    if let deadline, now() < deadline {
                        sleep(0.1)
                        continue
                    }
                    CLIEnv.printError(error.description)
                case .notInsideWorktree, .appNotRunning, .staleControlSocket,
                     .socketPathTooLong, .responseTooLarge, .socketPermissionDenied:
                    CLIEnv.printError(error.description)
                }
                throw ExitCode(1)
            } catch {
                CLIEnv.printError(verificationMessage)
                throw ExitCode(1)
            }
        }
    }
}

extension ControlCapability {
    var unsupportedMessage: String {
        switch self {
        case .agentModel:
            "the running Graftty app does not support --model, --effort or --role. Update and relaunch Graftty before retrying."
        case .managedAgents:
            "the running Graftty app does not support agent lifecycle commands; relaunch the updated app, then retry"
        case .agentPromptStaging:
            "the running Graftty app does not support safe agent prompt staging; quit and relaunch the updated app, then retry"
        case .paneAgent:
            "the running Graftty app does not support pane add --agent; quit and relaunch the updated app, then retry"
        case .worktreeBase:
            "the running Graftty app does not support worktree --base; quit and relaunch the updated app, then retry"
        case .worktreeCreateIdempotency:
            "the running Graftty app does not support safe worktree-create retries; quit and relaunch the updated app, then retry"
        case .remoteWorktree:
            "the running Graftty app does not support remote worktree creation; quit and relaunch the updated app, then retry"
        case .worktreeRemove:
            "the running Graftty app does not support worktree remove; quit and relaunch the updated app, then retry"
        case .worktreePinnedRemoval:
            "the running Graftty app does not support safe pinned-worktree removal; quit and relaunch the updated app, then retry"
        case .projectAdd:
            "the running Graftty app does not support project add; quit and relaunch the updated app, then retry"
        case .worktreePin:
            "the running Graftty app does not support worktree pinning; relaunch the updated app, then retry"
        case .worktreeList:
            "the running Graftty app does not support cross-worktree listing and context reads; relaunch the updated app, then retry"
        case .attentionControl:
            "the running Graftty app does not support cross-worktree attention commands; relaunch the updated app, then retry"
        case .worktreeRemovePreflight:
            "the running Graftty app does not support worktree remove --dry-run or --if-merged; quit and relaunch the updated app, then retry"
        }
    }

    var verificationMessage: String {
        switch self {
        case .agentModel:
            "could not verify --model support. Update and relaunch Graftty before retrying."
        case .managedAgents:
            "could not verify agent lifecycle support; relaunch Graftty, then retry"
        case .agentPromptStaging:
            "could not verify agent prompt staging support; quit and relaunch Graftty, then retry"
        case .paneAgent:
            "could not verify pane add --agent support; quit and relaunch Graftty, then retry"
        case .worktreeBase:
            "could not verify worktree --base support; quit and relaunch Graftty, then retry"
        case .worktreeCreateIdempotency:
            "could not verify safe worktree-create retries; quit and relaunch Graftty, then retry"
        case .remoteWorktree:
            "could not verify remote worktree creation support; quit and relaunch the updated Graftty app, then retry"
        case .worktreeRemove:
            "could not verify worktree remove support; quit and relaunch Graftty, then retry"
        case .worktreePinnedRemoval:
            "could not verify pinned-worktree removal protection; quit and relaunch Graftty, then retry"
        case .projectAdd:
            "could not verify project add support; quit and relaunch the updated Graftty app, then retry"
        case .worktreePin:
            "could not verify worktree pinning support; relaunch the updated Graftty app, then retry"
        case .worktreeList:
            "could not verify cross-worktree read support; relaunch the updated Graftty app, then retry"
        case .attentionControl:
            "could not verify cross-worktree attention support; relaunch the updated Graftty app, then retry"
        case .worktreeRemovePreflight:
            "could not verify worktree remove preflight support; quit and relaunch Graftty, then retry"
        }
    }
}
