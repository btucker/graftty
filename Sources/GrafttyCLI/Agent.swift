import ArgumentParser
import Foundation
import GrafttyKit

struct Agent: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Create agents and manage assignment completion",
        subcommands: [AgentAdd.self, AgentList.self, AgentShow.self, AgentLog.self, AgentLead.self, AgentFinish.self, AgentClose.self, AgentResume.self, AgentInstallAntigravity.self, AgentObserveExit.self])
}

struct AgentInstallAntigravity: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "install-antigravity",
        abstract: "Install Graftty's hooks and skills in the local Antigravity CLI profile")

    func run() async throws {
        let cli = Bundle.main.executableURL?.standardizedFileURL
            ?? URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        try await AgentPluginInstaller(grafttyCLIPath: cli.path).installAntigravity()
        print("Installed the Graftty plugin. Start a new Antigravity session to load it.")
    }
}

struct AgentAdd: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "add",
        abstract: "Launch an agent in a new worktree or an existing worktree",
        discussion: """
        Omit --worktree to create a worktree. Use --worktree <name> to share an existing one.
        Use --project <name-or-path> to create a worktree in a tracked Git project from any directory.
        With --project, --base resolves in the project's main checkout.
        --provider overrides the host's Default agent setting. The result includes stable agent,
        assignment, and operation IDs. Creation is accepted asynchronously; use --wait to wait
        for the new worktree's launch. Existing-worktree agents share files with its implementer.
        Agents launch in the background. Use --select-tab to open the new agent on the host.
        Only CLI-added additional agents in existing worktrees have bounded assignments.
        When one finishes, its parent receives a durable cleanup instruction.
        Native provider subagents remain available for work within a session.
        """)
    @Argument(help: "Agent name; also the worktree name when creating a worktree") var name: String
    @Option(name: .long, help: "Existing worktree name or path") var worktree: String?
    @Option(name: .long, help: "Local project name or repository path for a new worktree") var project: String?
    @Option(name: .long, help: "codex, claude, or antigravity; defaults to the host's preference") var provider: String?
    @OptionGroup var launch: AgentLaunchOptions
    @Option(name: .long, help: "Initial task") var prompt: String?
    @Flag(name: .long, help: "Read the initial task from stdin") var promptStdin = false
    @Flag(name: .long, help: "Select the new agent tab on the host after launch") var selectTab = false
    @Option(name: .long, help: "Git revision for a new worktree") var base: String?
    @Flag(name: .long, help: "Wait until a new worktree accepts the launch") var wait = false
    @Option(name: .long, help: "Seconds to wait for launch") var timeout = 300
    @Option(name: .customLong("operation-id"), help: AgentCLI.operationIDHelp) var operationID: String?
    @Flag(name: .long, help: "Print structured agent records") var json = false

    func validate() throws {
        try launch.validateAgentLaunch()
        if let provider, TeamHookRuntime(rawValue: provider) == nil { throw ValidationError("--provider must be one of: codex, claude, antigravity") }
        if prompt != nil && promptStdin { throw ValidationError("Use --prompt or --prompt-stdin, not both") }
        if worktree != nil && base != nil { throw ValidationError("--base applies only to a new worktree") }
        if let project {
            guard worktree == nil else { throw ValidationError("--project applies only to a new worktree") }
            guard !project.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ValidationError("--project must not be empty")
            }
        }
        if operationID != nil, worktree == nil { throw ValidationError("--operation-id requires --worktree") }
        try AgentCLI.validateLaunchOperationID(operationID)
        guard timeout > 0 else { throw ValidationError("--timeout must be positive") }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ValidationError("An agent name is required") }
    }

    func run() throws {
        let projectWorktree = try project.map { try LocalProjectLookup.resolve($0) }
        let target = try worktree.map { address -> String in
            let (path, pane) = try CLIEnv.resolveAddress(address)
            guard pane == nil else { throw ValidationError("--worktree takes a worktree, not a pane") }
            return path
        }
        let initialTask = try promptStdin ? WorktreeAdd.readPromptFromStdin() : prompt
        if let error = WorktreeAgentLaunchCommand.validationError(prompt: initialTask) { throw ValidationError(error) }
        let request = try launchRequest(target: target, initialTask: initialTask, projectWorktree: projectWorktree)
        let deadline = Date().addingTimeInterval(TimeInterval(timeout))
        var records = try AgentCLI.exchange(request, deadline: deadline)
        if wait, target == nil, let operation = records.first?.operationID {
            let waiter = try WorktreeAdd.parse(["agent-launch", "--wait"])
            try waiter.waitForCreation(response: CLIEnv.sendRequest(.worktreeCreateStatus(operationID: operation)),
                                       deadline: deadline, writeLine: { _ in })
            let refresh = AgentControlRequest(action: .list, callerWorktree: request.callerWorktree,
                                              agentID: records.first?.agent.id)
            records = try AgentCLI.exchange(refresh, deadline: deadline)
        }
        try AgentCLI.printRecords(records, json: json, includeDetailsCommand: projectWorktree == nil)
    }

    func launchRequest(target: String?, initialTask: String?, projectWorktree: String? = nil) throws -> AgentControlRequest {
        var request = try AgentCLI.request(.add, targetFallback: target, projectWorktree: projectWorktree,
                                           launchOperationID: operationID)
        request.name = name
        request.worktree = target
        request.selectTab = selectTab
        request.provider = provider.flatMap(TeamHookRuntime.init(rawValue:))
        launch.apply(to: &request)
        request.prompt = initialTask
        request.base = base
        return request
    }
}

struct AgentList: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "list", abstract: "List lightweight summaries of managed agents")
    @Option(name: .long, help: "Filter by the parent's exact agent ID") var parent: String?
    @Option(name: .long, help: "starting, running, waiting, awaiting-cleanup, interrupted, closing, closed, or failed") var status: String?
    @Option(name: .long, help: "Page offset from the prior response") var offset = 0
    @Option(name: .long, help: "Maximum summaries, from 1 to 200") var limit = 100
    @Flag(name: .long) var json = false
    func validate() throws {
        guard offset >= 0, (1...200).contains(limit) else { throw ValidationError("Invalid page range") }
        if let status, ManagedAgent.Status(rawValue: status) == nil { throw ValidationError("Unknown agent status") }
    }
    func run() throws {
        var request = try AgentCLI.request(.list)
        request.parent = parent
        request.offset = offset; request.limit = limit
        request.status = status.flatMap(ManagedAgent.Status.init(rawValue:))
        try AgentCLI.printRecords(AgentCLI.exchange(request), json: json)
    }
}

struct AgentShow: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show",
        abstract: "Summarize an agent and print commands to inspect its work",
        discussion: "Get the exact managed ID from graftty agent list --json.")
    @Argument(help: "Exact managed agent ID") var id: String
    @Flag(name: .long, help: "Print the full retained results and transcript as text") var retained = false
    @Flag(name: .long, help: "Print the full retained record as JSON") var json = false

    func run() throws {
        if !retained && !json {
            let record = try AgentCLI.findRecord(id: id, request: AgentCLI.request(.list)) { try AgentCLI.exchange($0) }
            print(Self.summary(record))
            return
        }
        var request = try AgentCLI.request(.show)
        request.agentID = id
        let data = try AgentCLI.readDetails(request) { try AgentCLI.exchange($0) }
        if json { print(String(decoding: data, as: UTF8.self)) }
        else {
            let agent = try JSONDecoder().decode(ManagedAgent.self, from: data)
            print("\(agent.id)  \(agent.status.rawValue)  \(agent.name)")
            if let model = agent.launchModel { print("Requested model  \(model)") }
            if let effort = agent.launchEffort { print("Requested effort  \(effort)") }
            for result in agent.results { print("\(result.id): \(result.result)") }
            if let transcript = agent.transcript { print(transcript) }
        }
    }

    static func summary(_ record: AgentControlRecord) -> String {
        let agent = record.agent
        var lines = ["\(agent.id)  \(agent.status.rawValue)  \(agent.name)", "Worktree  \(record.worktree)"]
        if let model = agent.launchModel { lines.append("Requested model  \(model)") }
        if let effort = agent.launchEffort { lines.append("Requested effort  \(effort)") }
        if let result = agent.completion?.result ?? agent.failure {
            lines += ["", result]
        }
        lines.append("")
        if let paneNumber = record.paneNumber {
            let address = FileDropFormatter.format(paths: ["\(record.worktree):\(paneNumber)"])
            lines.append("Terminal output   graftty pane show \(address)")
        }
        if [.codex, .claude].contains(agent.provider),
           let session = agent.providerSessionID, UUID(uuidString: session) != nil {
            lines.append("Session log path  graftty agent log \(agent.id)")
        }
        lines.append("Retained details  graftty agent show \(agent.id) --json")
        return lines.joined(separator: "\n")
    }
}

/// Local durable event transport used by the foreground launch observer.
struct AgentObserveExit: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "observe-exit", shouldDisplay: false)
    @Option(name: .long) var id: String
    @Option(name: .long) var assignment: String
    @Option(name: .long) var session: String
    @Option(name: .long) var exitCode: Int
    @Option(name: .long) var directory: String
    func run() throws {
        guard let assignmentID = UUID(uuidString: assignment), let sessionID = UUID(uuidString: session) else {
            throw ValidationError("Invalid launch observer identity")
        }
        try AgentLifecycleHandoff(directory: URL(fileURLWithPath: directory)).publish(.init(agentID: id, assignmentID: assignmentID,
            sessionID: PaneSessionID(id: sessionID), exitCode: exitCode))
    }
}

struct AgentFinish: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "finish", abstract: "Finish this assignment and notify its parent to clean up")
    @Argument(help: "Managed agent ID; defaults to this launched session") var id: String?
    @Option(name: .long, help: "Assignment ID; defaults to this session's launch assignment") var assignment: String?
    @Flag(name: .long, help: "Read the completed result from stdin") var resultStdin = false
    @Option(name: .long, help: "Completed result") var result: String?
    @Flag(name: .long) var json = false
    func validate() throws {
        guard resultStdin != (result != nil) else { throw ValidationError("Supply --result or --result-stdin") }
        if let assignment, UUID(uuidString: assignment) == nil { throw ValidationError("Invalid assignment ID") }
    }
    func run() throws {
        let env = ProcessInfo.processInfo.environment
        var request = try AgentCLI.request(.finish)
        request.agentID = id ?? env["GRAFTTY_MANAGED_AGENT_ID"]
        request.assignmentID = (assignment ?? env["GRAFTTY_ASSIGNMENT_ID"]).flatMap(UUID.init(uuidString:))
        guard request.agentID != nil, request.assignmentID != nil else {
            throw ValidationError("Supply the managed agent ID and --assignment from graftty agent list --json")
        }
        request.result = try resultStdin ? WorktreeAdd.readPromptFromStdin() : result
        let records = try Self.finish(request, handoff: AttentionFileHandoff()) { try AgentCLI.exchange($0) }
        try AgentCLI.printRecords(records, json: json)
    }

    static func finish(_ request: AgentControlRequest, handoff: AttentionFileHandoff,
                       exchange: (AgentControlRequest) throws -> [AgentControlRecord]) throws -> [AgentControlRecord] {
        let records = try exchange(request)
        // Only a successful explicit finish counts. Never hold up parent cleanup.
        if let id = records.first?.agent.nativeAgentID ?? request.callerAgentID {
            try? handoff.requireContext(worktree: request.callerWorktree, agentID: id)
        }
        return records
    }
}

struct AgentClose: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "close", abstract: "Close a completed agent's terminal while retaining its result and worktree")
    @Argument var id: String
    @Option(name: .long, help: "Expected completion ID from the completion message") var completion: String
    @Flag(name: .long) var json = false
    func validate() throws {
        guard UUID(uuidString: completion) != nil else { throw ValidationError("Invalid completion ID") }
    }
    func run() throws {
        var request = try AgentCLI.request(.close)
        request.agentID = id
        request.completionID = UUID(uuidString: completion)
        try AgentCLI.printRecords(AgentCLI.exchange(request), json: json)
    }
}

struct AgentLead: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "lead",
        abstract: "Make an active agent the lead of its worktree",
        discussion: "The lead owns worktree context. Both agents stay open. Worktree message routing stays the same.")
    @Argument(help: "Exact managed agent ID from graftty agent list --json") var id: String
    @Flag(name: .long) var json = false

    func run() throws {
        var request = try AgentCLI.request(.lead)
        request.agentID = id
        try AgentCLI.printRecords(AgentCLI.exchange(request), json: json)
    }
}

struct AgentResume: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "resume", abstract: "Restart a saved provider conversation with a new assignment")
    @Argument var id: String
    @Flag(name: .long) var json = false
    func run() throws {
        var request = try AgentCLI.request(.resume)
        request.agentID = id
        try AgentCLI.printRecords(AgentCLI.exchange(request), json: json)
    }
}

enum AgentCLI {
    static func findRecord(id: String, request: AgentControlRequest,
                           exchange: (AgentControlRequest) throws -> [AgentControlRecord]) throws -> AgentControlRecord {
        var request = request
        request.agentID = id
        let records = try exchange(request)
        guard records.count == 1, let record = records.first, record.agent.id == id else {
            throw AgentControlError.unknownAgent
        }
        return record
    }

    static let operationIDHelp: ArgumentHelp = "Launch UUID. Reuse it when retrying the same launch in an existing worktree."

    static func validateLaunchOperationID(_ id: String?) throws {
        if let id, UUID(uuidString: id) == nil { throw ValidationError("--operation-id must be a UUID") }
    }

    static func request(_ action: AgentControlRequest.Action, targetFallback: String? = nil, projectWorktree: String? = nil,
                        launchOperationID: String? = nil) throws -> AgentControlRequest {
        let caller = try projectWorktree ?? callerWorktree(targetFallback: targetFallback)
        let operation = action == .add ? (launchOperationID ?? UUID().uuidString).lowercased() : nil
        return .init(action: action, callerWorktree: caller,
            callerAgentID: projectWorktree == nil ? TeamMessageInput.currentAgentID(worktreePath: caller) : nil,
            paneSessionName: TeamRegisterPaneResolver.paneSessionName(env: ProcessInfo.processInfo.environment),
            operationID: operation, launchOrigin: action == .add ? .cliAgentAdd : nil)
    }
    static func callerWorktree(targetFallback: String? = nil, state: AppState? = nil,
                               paneSessionName: String? = TeamRegisterPaneResolver.paneSessionName(env: ProcessInfo.processInfo.environment),
                               cwdWorktree: () throws -> String = { try WorktreeResolver.resolve() }) throws -> String {
        let state = state ?? (try? AppState.loadForLookup(from: AppState.defaultDirectory))
        if let session = paneSessionName, let owner = state?.repos.flatMap(\.worktrees).first(where: {
            $0.paneSlot(forSessionName: session) != nil
        }) {
            if let targetFallback, state?.repo(forWorktreePath: owner.path)?.path != state?.repo(forWorktreePath: targetFallback)?.path {
                return targetFallback
            }
            return owner.path
        }
        let cwd = try? cwdWorktree()
        if let targetFallback {
            if let cwd, state?.repo(forWorktreePath: cwd)?.path == state?.repo(forWorktreePath: targetFallback)?.path { return cwd }
            return targetFallback
        }
        guard let cwd else { throw CLIError.notInsideWorktree }
        return cwd
    }

    static func exchange(_ request: AgentControlRequest, deadline: Date = Date().addingTimeInterval(10),
                         providerOption: String = "--provider") throws -> [AgentControlRecord] {
        try CapabilityProbe.require(request.selection == nil ? [.managedAgents] : [.managedAgents, .agentModel], retryTransportFailuresUntil: min(deadline, Date().addingTimeInterval(5)))
        let response: ResponseMessage
        if request.action == .add, let operation = request.operationID {
            response = try WorktreeAdd.sendRequestRetryingTimeout(.agent(request), operationID: operation,
                deadline: deadline)
        } else { response = try CLIEnv.sendRequest(.agent(request)) }
        return try CLIEnv.expect(response, for: "agent \(request.action.rawValue)",
                                 writeError: { CLIEnv.printError(AgentPreference.explain($0, option: providerOption)) }) {
            if case .agents(let records) = $0 { records } else { nil }
        }
    }
    /// Every chunk belongs to one exact agent and immutable server snapshot.
    static func readDetails(_ initialRequest: AgentControlRequest,
                            exchange: (AgentControlRequest) throws -> [AgentControlRecord]) throws -> Data {
        guard initialRequest.action == .show, let id = initialRequest.agentID else {
            throw ValidationError("Agent details require an exact managed ID")
        }
        var request = initialRequest
        request.offset = 0
        request.detailToken = nil
        var data = Data()
        var worktree: String?
        repeat {
            let rows = try exchange(request)
            guard rows.count == 1, let row = rows.first, row.agent.id == id,
                  let chunk = row.detail, chunk.count <= 64 * 1024,
                  let token = row.detailToken else { throw ValidationError("Invalid agent detail chunk") }
            if let expected = request.detailToken, token != expected {
                throw ValidationError("Agent detail snapshot changed. Rerun the same command.")
            }
            if let worktree, row.worktree != worktree { throw ValidationError("Agent detail worktree changed") }
            worktree = row.worktree
            if let next = row.nextOffset {
                guard !chunk.isEmpty, next == data.count + chunk.count else {
                    throw ValidationError("Agent detail chunks are not contiguous")
                }
            }
            data.append(chunk)
            guard let offset = row.nextOffset else { break }
            request.offset = offset
            request.detailToken = token
        } while true
        let decoded = try JSONDecoder().decode(ManagedAgent.self, from: data)
        guard decoded.id == id else { throw ValidationError("Agent detail identity changed") }
        return data
    }

    static func printRecords(_ records: [AgentControlRecord], json: Bool, includeDetailsCommand: Bool = true) throws {
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(decoding: try encoder.encode(records), as: UTF8.self))
        } else {
            for record in records {
                let agent = record.agent
                print("\(agent.id)  \(agent.status.rawValue)  \(agent.name)  worktree=\(record.worktree)")
                print("assignment=\(agent.assignmentID.uuidString)" + (record.operationID.map { " operation=\($0)" } ?? ""))
                if let next = record.nextOffset { print("next-offset=\(next)") }
                if includeDetailsCommand, agent.detailsOmitted == true { print("details=graftty agent show \(agent.id) --json") }
                if let failure = agent.failure { print("failure=\(failure)") }
                if let completion = agent.completion {
                    print(completion.result)
                    if agent.requiresAcknowledgment { print("cleanup=graftty agent close \(agent.id) --completion \(completion.id.uuidString)") }
                }
            }
        }
    }
}
