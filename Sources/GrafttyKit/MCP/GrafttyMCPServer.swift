import Foundation
import GrafttyProtocol
import MCP

/// Thin MCP stdio JSON-RPC server exposing the focused Graftty tool surface
/// directly over `GrafttyKit` control-socket and file-handoff operations.
///
/// Caller identity is captured once from the launch environment and never
/// accepted from model-supplied tool arguments.
public struct GrafttyMCPServer: Sendable {
    public static let serverName = "graftty"
    public static let serverVersion = "1.0.0"

    /// Host-bound caller identity captured once from the process launch
    /// environment. Model-supplied caller identity parameters are rejected.
    public struct CallerIdentity: Equatable, Sendable {
        public let paneSessionName: String?
        public let explicitAgentID: String?
        public let managedAgentID: String?
        public let assignmentID: String?
        public let providerRuntime: TeamHookRuntime?
        public let providerSessionID: String?
        public let unmanagedAgentID: String?
        public let workingDirectory: String
        let identityEnvironment: [String: String]

        public init(
            paneSessionName: String? = nil,
            explicitAgentID: String? = nil,
            managedAgentID: String? = nil,
            assignmentID: String? = nil,
            providerRuntime: TeamHookRuntime? = nil,
            providerSessionID: String? = nil,
            unmanagedAgentID: String? = nil,
            workingDirectory: String
        ) {
            self.paneSessionName = paneSessionName
            self.explicitAgentID = explicitAgentID
            self.managedAgentID = managedAgentID
            self.assignmentID = assignmentID
            self.providerRuntime = providerRuntime
            self.providerSessionID = providerSessionID
            self.unmanagedAgentID = unmanagedAgentID
            self.workingDirectory = workingDirectory
            var env: [String: String] = ["PWD": workingDirectory]
            if let paneSessionName { env["ZMX_SESSION"] = paneSessionName }
            if let explicitAgentID { env["GRAFTTY_AGENT_ID"] = explicitAgentID }
            if let managedAgentID { env["GRAFTTY_MANAGED_AGENT_ID"] = managedAgentID }
            if let assignmentID { env["GRAFTTY_ASSIGNMENT_ID"] = assignmentID }
            if let providerRuntime, let providerSessionID {
                switch providerRuntime {
                case .codex: env["CODEX_THREAD_ID"] = providerSessionID
                case .claude: env["CLAUDE_CODE_SESSION_ID"] = providerSessionID
                case .antigravity: env["ANTIGRAVITY_CONVERSATION_ID"] = providerSessionID
                }
            }
            self.identityEnvironment = env
        }

        public static func capture(
            environment: [String: String] = ProcessInfo.processInfo.environment,
            workingDirectory: String = FileManager.default.currentDirectoryPath
        ) -> CallerIdentity {
            let paneSessionName = TeamRegisterPaneResolver.paneSessionName(env: environment)
            let explicitAgentID = Self.nonEmptyTrimmed(environment["GRAFTTY_AGENT_ID"])
            let managedAgentID = Self.nonEmptyTrimmed(environment["GRAFTTY_MANAGED_AGENT_ID"])
            let assignmentID = Self.nonEmptyTrimmed(environment["GRAFTTY_ASSIGNMENT_ID"])
            let unmanaged = AttentionReportIdentity.unmanagedAgent(environment: environment)
            let pwd = Self.nonEmptyTrimmed(workingDirectory)
                ?? Self.nonEmptyTrimmed(environment["PWD"])
                ?? ""
            return CallerIdentity(
                paneSessionName: paneSessionName,
                explicitAgentID: explicitAgentID,
                managedAgentID: managedAgentID,
                assignmentID: assignmentID,
                providerRuntime: unmanaged?.runtime,
                providerSessionID: unmanaged?.sessionID,
                unmanagedAgentID: unmanaged?.agentID,
                workingDirectory: pwd
            )
        }

        private static func nonEmptyTrimmed(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty else {
                return nil
            }
            return trimmed
        }
    }

    public enum WorktreeRemoveResolution: Equatable, Sendable {
        case resolved(String)
        case unknown
        case ambiguous([String])
    }

    public struct Dependencies: Sendable {
        public var send: @Sendable (NotificationMessage) async throws -> ResponseMessage
        public var resolveCallerWorktree: @Sendable (CallerIdentity) throws -> String
        public var resolveCallerAgentID: @Sendable (CallerIdentity, String) -> String?
        public var resolveCallerProject: @Sendable (String) -> String?
        public var resolveNamedWorktree: @Sendable (String) -> WorktreeNameLookup.Resolution
        public var resolveRemoveTarget: @Sendable (String) -> WorktreeRemoveResolution
        public var resolveProject: @Sendable (String, String) throws -> String
        public var publishContext: @Sendable (AttentionRecap, String, String) async throws -> Void
        public var readLocalContext: @Sendable (String) throws -> WorktreeContextSnapshot
        public var sleep: @Sendable (Duration) async throws -> Void
        public var removalPollTimeout: Duration
        public var remoteLaunchWait: Duration

        public init(
            send: @escaping @Sendable (NotificationMessage) async throws -> ResponseMessage,
            resolveCallerWorktree: (@Sendable (CallerIdentity) throws -> String)? = nil,
            resolveCallerAgentID: (@Sendable (CallerIdentity, String) -> String?)? = nil,
            resolveCallerProject: (@Sendable (String) -> String?)? = nil,
            resolveNamedWorktree: (@Sendable (String) -> WorktreeNameLookup.Resolution)? = nil,
            resolveRemoveTarget: (@Sendable (String) -> WorktreeRemoveResolution)? = nil,
            resolveProject: (@Sendable (String, String) throws -> String)? = nil,
            publishContext: (@Sendable (AttentionRecap, String, String) async throws -> Void)? = nil,
            readLocalContext: (@Sendable (String) throws -> WorktreeContextSnapshot)? = nil,
            sleep: (@Sendable (Duration) async throws -> Void)? = nil,
            removalPollTimeout: Duration = .seconds(300),
            remoteLaunchWait: Duration = .seconds(45)
        ) {
            self.send = send
            self.resolveCallerWorktree = resolveCallerWorktree ?? { try Self.defaultResolveCallerWorktree($0) }
            self.resolveCallerAgentID = resolveCallerAgentID ?? { Self.defaultResolveCallerAgentID($0, $1) }
            self.resolveCallerProject = resolveCallerProject ?? { Self.defaultResolveCallerProject($0) }
            self.resolveNamedWorktree = resolveNamedWorktree ?? { name in
                WorktreeNameLookup.resolvePathResult(name: name, stateDirectory: AppState.defaultDirectory)
            }
            self.resolveRemoveTarget = resolveRemoveTarget ?? { Self.defaultResolveRemoveTarget($0) }
            self.resolveProject = resolveProject ?? { try Self.defaultResolveProject($0, workingDirectory: $1) }
            self.publishContext = publishContext ?? { try await Self.defaultPublishContext($0, $1, $2) }
            self.readLocalContext = readLocalContext ?? { try Self.defaultReadLocalContext($0) }
            self.sleep = sleep ?? { duration in try await Task.sleep(for: duration) }
            self.removalPollTimeout = removalPollTimeout
            self.remoteLaunchWait = remoteLaunchWait
        }

        private static func defaultResolveCallerProject(_ worktreePath: String) -> String? {
            let state = try? AppState.loadForLookup(from: AppState.defaultDirectory)
            return state?.repo(forWorktreePath: worktreePath)?.path
        }

        private static func defaultResolveCallerWorktree(_ identity: CallerIdentity) throws -> String {
            let state = try? AppState.loadForLookup(from: AppState.defaultDirectory)
            if let session = identity.paneSessionName,
               let owner = state?.repos.flatMap(\.worktrees).first(where: {
                   $0.paneSlot(forSessionName: session) != nil
               }) {
                return owner.path
            }
            let detected = try GitRepoDetector.detect(path: identity.workingDirectory)
            let candidate: String
            switch detected {
            case .repoRoot(let path):
                candidate = path
            case .worktree(let worktreePath, _):
                candidate = worktreePath
            case .notARepo:
                throw GrafttyMCPError.message("Not inside a tracked worktree")
            }
            guard state?.worktree(forPath: candidate) != nil else {
                throw GrafttyMCPError.message("Not inside a tracked worktree")
            }
            return candidate
        }

        private static func defaultResolveCallerAgentID(_ identity: CallerIdentity, _ worktreePath: String) -> String? {
            let records = (try? TeamPresenceStorage(
                rootDirectory: TeamPresenceStorage.defaultRoot()
            ).listAll()) ?? []
            if let reportID = AttentionReportIdentity.currentAgentID(
                worktreePath: worktreePath,
                environment: identity.identityEnvironment,
                records: records,
                isReachable: AttentionReportIdentity.hasCurrentProcessIdentity
            ) {
                return reportID
            }
            if let teamID = TeamCallerAgentIdentityResolver.resolve(
                explicitAgentID: identity.explicitAgentID,
                worktree: worktreePath,
                paneSessionName: identity.paneSessionName,
                records: records,
                isReachable: TeamAgentReachability.isReachable
            ) {
                return teamID
            }
            return identity.unmanagedAgentID ?? identity.explicitAgentID
        }

        private static func defaultResolveRemoveTarget(_ target: String) -> WorktreeRemoveResolution {
            guard let state = try? AppState.loadForLookup(from: AppState.defaultDirectory) else {
                return .unknown
            }
            if NSString(string: target).isAbsolutePath {
                let standardized = URL(fileURLWithPath: target).standardizedFileURL.path
                return state.worktree(forPath: standardized) == nil ? .unknown : .resolved(standardized)
            }
            let matches = state.repos
                .flatMap(\.worktrees)
                .filter { WorktreeNameSanitizer.sanitize($0.branch) == target }
                .map(\.path)
            switch matches.count {
            case 0: return .unknown
            case 1: return .resolved(matches[0])
            default: return .ambiguous(matches)
            }
        }

        private static func defaultResolveProject(_ project: String, workingDirectory: String) throws -> String {
            let selector: String
            if project.contains("/") || project == "." || project == ".." {
                let candidate = project.hasPrefix("/")
                    ? project
                    : workingDirectory + "/" + project
                guard let resolved = CanonicalPath.canonicalizeExisting(candidate) else {
                    throw GrafttyMCPError.message(
                        "Could not resolve project path '\(project)'. Use an existing repository path or exact project name."
                    )
                }
                selector = resolved
            } else {
                selector = project
            }
            let state = try AppState.loadForLookup(from: AppState.defaultDirectory)
            let repo: RepoEntry
            do {
                repo = try TrackedProjectLookup.resolve(selector, in: state.repos)
            } catch {
                throw GrafttyMCPError.message(String(describing: error))
            }
            let gitMarker = URL(fileURLWithPath: repo.path, isDirectory: true)
                .appendingPathComponent(".git").path
            guard repo.isGitTracked, FileManager.default.fileExists(atPath: gitMarker) else {
                throw GrafttyMCPError.message(
                    "Project '\(repo.displayName)' needs a Git repository before you can create a worktree"
                )
            }
            return repo.path
        }

        private static func defaultReadLocalContext(_ worktreePath: String) throws -> WorktreeContextSnapshot {
            do {
                return try AttentionFileHandoff().context(worktree: worktreePath)
            } catch {
                throw GrafttyMCPError.message(
                    "the owning host has not published context-update support; relaunch the updated Graftty app and start a turn, then retry"
                )
            }
        }

        private static func defaultPublishContext(
            _ recap: AttentionRecap,
            _ worktreePath: String,
            _ agentID: String
        ) async throws {
            let handoff = AttentionFileHandoff()
            let snapshot = try defaultReadLocalContext(worktreePath)
            if snapshot.brief == nil
                && !(recap.contextUpdate?.purpose != nil && recap.contextUpdate?.now != nil)
                && !GrafttyMCPServer.setsOnlyRole(recap.contextUpdate) {
                let queued = try handoff.hasQueuedContextInitialization(worktree: worktreePath, agentID: agentID)
                guard try queued || defaultReadLocalContext(worktreePath).brief != nil else {
                    throw GrafttyMCPError.message(
                        "the first context update needs purpose (title and context) and now (summary and optional next)"
                    )
                }
            }
            try handoff.publish(recap, worktree: worktreePath, agentID: agentID)
        }
    }

    public let callerIdentity: CallerIdentity
    public let dependencies: Dependencies

    public init(
        callerIdentity: CallerIdentity = .capture(),
        dependencies: Dependencies
    ) {
        self.callerIdentity = callerIdentity
        self.dependencies = dependencies
    }

    /// Runs the MCP server over the provided transport until EOF or cancellation.
    public func run(transport: any Transport = MCPStdioTransport()) async throws {
        let server = Server(
            name: Self.serverName,
            version: Self.serverVersion,
            capabilities: .init(tools: .init(listChanged: false))
        )
        await server.withMethodHandler(ListTools.self) { _ in
            ListTools.Result(tools: Self.tools)
        }
        await server.withMethodHandler(CallTool.self) { params in
            try await self.callTool(name: params.name, arguments: params.arguments ?? [:])
        }
        try await server.start(transport: MCPInitializeCompatibilityTransport(transport))
        await withTaskCancellationHandler {
            await server.waitUntilCompleted()
        } onCancel: {
            Task { await server.stop() }
        }
        await server.stop()
    }

    // MARK: - Tool Dispatch

    private static let allowedArgumentKeysByTool: [String: Set<String>] = Dictionary(
        uniqueKeysWithValues: tools.map { tool in
            let keys: Set<String>
            if case .object(let schema) = tool.inputSchema,
               case .object(let properties) = schema["properties"] {
                keys = Set(properties.keys)
            } else {
                keys = []
            }
            return (tool.name, keys)
        }
    )

    func callTool(name: String, arguments: [String: Value]) async throws -> CallTool.Result {
        do {
            guard let allowedKeys = Self.allowedArgumentKeysByTool[name] else {
                return CallTool.Result(content: [Self.textContent("Unknown tool: \(name)")], isError: true)
            }
            let unknownKeys = arguments.keys.filter { !allowedKeys.contains($0) }.sorted()
            if !unknownKeys.isEmpty {
                throw GrafttyMCPError.message(
                    "Unknown argument(s) for \(name): \(unknownKeys.joined(separator: ", "))"
                )
            }
            let text: String
            switch name {
            case "worktree_list":
                text = try await handleWorktreeList(arguments)
            case "context_show":
                text = try await handleContextShow(arguments)
            case "attention_list":
                text = try await handleAttentionList(arguments)
            case "team_list":
                text = try await handleTeamList()
            case "agent_list":
                text = try await handleAgentList(arguments)
            case "agent_show":
                text = try await handleAgentShow(arguments)
            case "pane_show":
                text = try await handlePaneShow(arguments)
            case "context_update":
                text = try await handleContextUpdate(arguments)
            case "team_send":
                text = try await handleTeamSend(arguments)
            case "agent_add":
                text = try await handleAgentAdd(arguments)
            case "attention_answer":
                text = try await handleAttentionAnswer(arguments)
            case "attention_dismiss":
                text = try await handleAttentionDismiss(arguments)
            case "worktree_remove":
                text = try await handleWorktreeRemove(arguments)
            default:
                return CallTool.Result(content: [Self.textContent("Unknown tool: \(name)")], isError: true)
            }
            return CallTool.Result(content: [Self.textContent(text)], isError: false)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return CallTool.Result(content: [Self.textContent(Self.describe(error))], isError: true)
        }
    }

    // MARK: - Read-Only Handlers

    private func handleWorktreeList(_ args: [String: Value]) async throws -> String {
        let project = try optionalNonEmptyString("project", in: args)
        let remote = try optionalNonEmptyString("remote", in: args)
        let localOnly = try optionalBool("localOnly", in: args) ?? false
        let includeGit = try optionalBool("includeGit", in: args) ?? false
        if remote != nil && localOnly {
            throw GrafttyMCPError.message("remote and localOnly are mutually exclusive")
        }
        try await requireCapability(.worktreeList)
        let selector: String?
        if let project {
            if remote == nil, (project.contains("/") || project == "." || project == "..") {
                let candidate = project.hasPrefix("/")
                    ? project
                    : callerIdentity.workingDirectory + "/" + project
                selector = CanonicalPath.canonicalizeExisting(candidate) ?? project
            } else {
                selector = project
            }
        } else if remote == nil {
            selector = try? dependencies.resolveCallerWorktree(callerIdentity)
        } else {
            selector = nil
        }
        let response = try await dependencies.send(
            .listWorktrees(project: selector, remote: remote, localOnly: localOnly, includeGit: includeGit)
        )
        let result: WorktreeListResult = try expect(response, for: "worktree_list") {
            if case .worktreeList(let result) = $0 { result } else { nil }
        }
        return try encodeJSON(result, iso8601: true)
    }

    private func handleContextShow(_ args: [String: Value]) async throws -> String {
        let worktree = try optionalNonEmptyString("worktree", in: args)
        let remote = try optionalNonEmptyString("remote", in: args)
        if remote != nil && worktree == nil {
            throw GrafttyMCPError.message("remote requires worktree")
        }
        guard let worktree else {
            let path = try dependencies.resolveCallerWorktree(callerIdentity)
            let snapshot = try dependencies.readLocalContext(path)
            return try encodeJSON(snapshot)
        }
        try await requireCapability(.worktreeList)
        let resolvedTarget = (worktree == "." && remote == nil)
            ? try dependencies.resolveCallerWorktree(callerIdentity)
            : worktree
        let response = try await dependencies.send(.showWorktreeContext(target: resolvedTarget, remote: remote))
        let result: WorktreeContextShowResult = try expect(response, for: "context_show") {
            if case .worktreeContext(let result) = $0 { result } else { nil }
        }
        return try encodeJSON(result, iso8601: true)
    }

    private func handleAttentionList(_ args: [String: Value]) async throws -> String {
        let worktree = try optionalNonEmptyString("worktree", in: args)
        let project = try optionalNonEmptyString("project", in: args)
        let remote = try optionalNonEmptyString("remote", in: args)
        let localOnly = try optionalBool("localOnly", in: args) ?? false
        if remote != nil && localOnly {
            throw GrafttyMCPError.message("remote and localOnly are mutually exclusive")
        }
        try await requireCapability(.attentionControl)
        let currentWorktree = try? dependencies.resolveCallerWorktree(callerIdentity)
        if worktree == "." && remote == nil && currentWorktree == nil {
            throw GrafttyMCPError.message("Not inside a tracked worktree")
        }
        let resolvedWorktree = (worktree == "." && remote == nil) ? currentWorktree : worktree
        let resolvedProject: String?
        if let project {
            if remote == nil, (project.contains("/") || project == "." || project == "..") {
                let candidate = project.hasPrefix("/")
                    ? project
                    : callerIdentity.workingDirectory + "/" + project
                resolvedProject = CanonicalPath.canonicalizeExisting(candidate) ?? project
            } else {
                resolvedProject = project
            }
        } else if resolvedWorktree == nil && remote == nil {
            resolvedProject = currentWorktree
        } else {
            resolvedProject = nil
        }
        let response = try await dependencies.send(
            .listAttention(worktree: resolvedWorktree, project: resolvedProject, remote: remote, localOnly: localOnly)
        )
        let items: [AttentionListItem] = try expect(response, for: "attention_list") {
            if case .attentionList(let items) = $0 { items } else { nil }
        }
        return try encodeJSON(items, iso8601: true)
    }

    private func handleTeamList() async throws -> String {
        let callerWorktree = try dependencies.resolveCallerWorktree(callerIdentity)
        let response = try await dependencies.send(.teamList(callerWorktree: callerWorktree))
        let (teamName, members): (String, [TeamListMember]) = try expect(response, for: "team_list") {
            if case let .teamList(teamName, members) = $0 { (teamName, members) } else { nil }
        }
        return try encodeJSON(TeamListDocument(team: teamName, members: members))
    }

    private func handleAgentList(_ args: [String: Value]) async throws -> String {
        let parent = try optionalNonEmptyString("parent", in: args)
        let statusRaw = try optionalNonEmptyString("status", in: args)
        let offset = try optionalInt("offset", in: args) ?? 0
        let limit = try optionalInt("limit", in: args) ?? 100
        guard offset >= 0, (1...200).contains(limit) else {
            throw GrafttyMCPError.message("Invalid page range (offset must be >= 0, limit between 1 and 200)")
        }
        let status: ManagedAgent.Status?
        if let statusRaw {
            guard let parsed = ManagedAgent.Status(rawValue: statusRaw) else {
                throw GrafttyMCPError.message("Unknown agent status: \(statusRaw)")
            }
            status = parsed
        } else {
            status = nil
        }
        try await requireCapability(.managedAgents)
        let callerWorktree = try dependencies.resolveCallerWorktree(callerIdentity)
        let callerAgentID = dependencies.resolveCallerAgentID(callerIdentity, callerWorktree)
        var request = AgentControlRequest(
            action: .list,
            callerWorktree: callerWorktree,
            callerAgentID: callerAgentID,
            paneSessionName: callerIdentity.paneSessionName,
            parent: parent,
            status: status
        )
        request.offset = offset
        request.limit = limit
        let response = try await dependencies.send(.agent(request))
        let records: [AgentControlRecord] = try expect(response, for: "agent_list") {
            if case .agents(let records) = $0 { records } else { nil }
        }
        return try encodeJSON(records)
    }

    private func handleAgentShow(_ args: [String: Value]) async throws -> String {
        let id = try requiredNonEmptyString("id", in: args)
        try await requireCapability(.managedAgents)
        let callerWorktree = try dependencies.resolveCallerWorktree(callerIdentity)
        let callerAgentID = dependencies.resolveCallerAgentID(callerIdentity, callerWorktree)
        var request = AgentControlRequest(
            action: .show,
            callerWorktree: callerWorktree,
            callerAgentID: callerAgentID,
            paneSessionName: callerIdentity.paneSessionName,
            agentID: id
        )
        request.offset = 0
        request.detailToken = nil
        var data = Data()
        var worktree: String?
        repeat {
            try Task.checkCancellation()
            let response = try await dependencies.send(.agent(request))
            let rows: [AgentControlRecord] = try expect(response, for: "agent_show") {
                if case .agents(let records) = $0 { records } else { nil }
            }
            guard rows.count == 1, let row = rows.first, row.agent.id == id,
                  let chunk = row.detail, chunk.count <= 64 * 1024,
                  let token = row.detailToken else {
                throw GrafttyMCPError.message("Invalid agent detail chunk")
            }
            if let expected = request.detailToken, token != expected {
                throw GrafttyMCPError.message("Agent detail snapshot changed; retry agent_show")
            }
            if let worktree, row.worktree != worktree {
                throw GrafttyMCPError.message("Agent detail worktree changed")
            }
            worktree = row.worktree
            if let next = row.nextOffset {
                guard !chunk.isEmpty, next == data.count + chunk.count else {
                    throw GrafttyMCPError.message("Agent detail chunks are not contiguous")
                }
            }
            data.append(chunk)
            guard let nextOffset = row.nextOffset else { break }
            request.offset = nextOffset
            request.detailToken = token
        } while true
        let decoded = try JSONDecoder().decode(ManagedAgent.self, from: data)
        guard decoded.id == id else {
            throw GrafttyMCPError.message("Agent detail identity changed")
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func handlePaneShow(_ args: [String: Value]) async throws -> String {
        let address = try optionalNonEmptyString("address", in: args)
        let lines = try optionalInt("lines", in: args) ?? 100
        guard (1...2000).contains(lines) else {
            throw GrafttyMCPError.message("lines must be between 1 and 2000")
        }
        let path: String
        let paneID: Int?
        switch PaneAddress.parse(address) {
        case .currentWorktreeAnyPane:
            path = try dependencies.resolveCallerWorktree(callerIdentity)
            paneID = nil
        case .currentWorktreeID(let id):
            path = try dependencies.resolveCallerWorktree(callerIdentity)
            paneID = id
        case .namedWorktreeAnyPane(let name):
            path = try resolveNamedWorktree(name)
            paneID = nil
        case .namedWorktreeID(let name, let id):
            path = try resolveNamedWorktree(name)
            paneID = id
        case .invalid(let value):
            throw GrafttyMCPError.message("invalid pane address '\(value)'. Examples: '2', 'drag-files', 'drag-files:1'.")
        }
        let resolvedPaneID: Int
        if let paneID {
            resolvedPaneID = paneID
        } else {
            let listResponse = try await dependencies.send(.listPanes(path: path))
            let panes: [PaneInfo] = try expect(listResponse, for: "pane_show") {
                if case .paneList(let panes) = $0 { panes } else { nil }
            }
            guard panes.count == 1 else {
                let listing = panes.map { "  \($0.formattedLine())" }.joined(separator: "\n")
                throw GrafttyMCPError.message("worktree has \(panes.count) panes; specify '<worktree>:<id>' or '<id>':\n\(listing)")
            }
            resolvedPaneID = panes[0].id
        }
        let response = try await dependencies.send(.showPane(path: path, index: resolvedPaneID, lines: lines))
        return try expect(response, for: "pane_show") {
            if case .paneShow(let body) = $0 { body } else { nil }
        }
    }

    // MARK: - Mutating Handlers

    private func handleContextUpdate(_ args: [String: Value]) async throws -> String {
        let data = try JSONEncoder().encode(args)
        var update = try JSONDecoder().decode(WorktreeContextUpdate.self, from: data)
        update.receiptID = UUID()
        if let icon = update.icon {
            if let name = update.worktreeName, name.utf8.count > WorktreeContextUpdate.maximumNameBytes {
                update.worktreeName = nil
            }
            do {
                update.icon = try WorktreeDrawingSVG.validate(icon)
            } catch {
                throw GrafttyMCPError.message("the worktree drawing in \"icon\" was rejected: \(error)")
            }
        }
        if let error = update.validationError { throw GrafttyMCPError.message(error) }
        let callerWorktree = try dependencies.resolveCallerWorktree(callerIdentity)
        guard let agentID = dependencies.resolveCallerAgentID(callerIdentity, callerWorktree) else {
            throw GrafttyMCPError.message("an active agent session is required")
        }
        try await dependencies.publishContext(AttentionRecap(update: update), callerWorktree, agentID)
        return try encodeJSON(["ok": Value.bool(true), "worktree": Value.string(callerWorktree)])
    }

    private func handleTeamSend(_ args: [String: Value]) async throws -> String {
        let address = try requiredNonEmptyString("address", in: args)
        let text = try requiredNonEmptyString("text", in: args)
        let urgent = try optionalBool("urgent", in: args) ?? false
        let callerWorktree = try dependencies.resolveCallerWorktree(callerIdentity)
        let callerAgentID = dependencies.resolveCallerAgentID(callerIdentity, callerWorktree)
        let response = try await dependencies.send(
            .teamSend(
                callerWorktree: callerWorktree,
                callerAgentID: callerAgentID,
                recipient: address,
                text: text,
                priority: urgent ? .urgent : .normal
            )
        )
        try expectOk(response, for: "team_send")
        return try encodeJSON(["ok": Value.bool(true), "recipient": Value.string(address)])
    }

    private func handleAgentAdd(_ args: [String: Value]) async throws -> String {
        let name = try requiredNonEmptyString("name", in: args)
        let worktree = try optionalNonEmptyString("worktree", in: args)
        let project = try optionalNonEmptyString("project", in: args)
        let providerRaw = try optionalNonEmptyString("provider", in: args)
        let model = try optionalString("model", in: args)
        let effort = try optionalString("effort", in: args)
        let role = try optionalString("role", in: args)
        let selection = AgentLaunchSelection(model: model, effort: effort, role: role)
        if let error = WorktreeAgentLaunchCommand.modelError(model) { throw GrafttyMCPError.message(error) }
        let prompt = try optionalString("prompt", in: args)
        let selectTab = try optionalBool("selectTab", in: args) ?? false
        let base = try optionalNonEmptyString("base", in: args)
        let operationID = try optionalNonEmptyString("operationID", in: args)
        let remote = try optionalNonEmptyString("remote", in: args)

        let provider: TeamHookRuntime?
        if let providerRaw {
            guard let parsed = TeamHookRuntime(rawValue: providerRaw) else {
                throw GrafttyMCPError.message("provider must be one of: codex, claude, antigravity")
            }
            provider = parsed
        } else {
            provider = nil
        }
        if worktree != nil && base != nil {
            throw GrafttyMCPError.message("base applies only to a new worktree")
        }
        if worktree != nil && project != nil {
            throw GrafttyMCPError.message("project applies only to a new worktree")
        }
        if remote != nil, worktree != nil || selectTab {
            throw GrafttyMCPError.message("remote creates a new worktree and cannot be used with worktree or selectTab")
        }
        if let operationID {
            guard worktree != nil || remote != nil else {
                throw GrafttyMCPError.message("operationID requires worktree or remote")
            }
            guard UUID(uuidString: operationID) != nil else {
                throw GrafttyMCPError.message("operationID must be a UUID")
            }
        }
        if let promptError = WorktreeAgentLaunchCommand.validationError(prompt: prompt) {
            throw GrafttyMCPError.message(promptError)
        }

        let callerWorktree = try dependencies.resolveCallerWorktree(callerIdentity)
        guard let callerAgentID = dependencies.resolveCallerAgentID(callerIdentity, callerWorktree) else {
            throw GrafttyMCPError.message(
                "agent_add requires a verified active agent session in the caller's worktree"
            )
        }

        if let remote {
            return try await addRemoteAgent(name: name, remote: remote, project: project, provider: provider,
                selection: selection, prompt: prompt, base: base, callerWorktree: callerWorktree,
                operationID: (operationID ?? UUID().uuidString).lowercased())
        }
        if let project {
            let projectRoot = try dependencies.resolveProject(project, callerIdentity.workingDirectory)
            let callerProjectRoot = dependencies.resolveCallerProject(callerWorktree)
            guard let callerProjectRoot, callerProjectRoot == projectRoot else {
                throw GrafttyMCPError.message(
                    "cross-project agent_add is not supported over MCP because caller verification and parent tracking require the caller's own project; run `graftty agent add --project` from the CLI instead"
                )
            }
        }
        let target: String?
        if let worktree {
            if worktree == "." {
                target = callerWorktree
            } else {
                switch PaneAddress.parse(worktree) {
                case .namedWorktreeAnyPane(let targetName):
                    target = try resolveNamedWorktree(targetName)
                case .currentWorktreeAnyPane:
                    target = callerWorktree
                case .currentWorktreeID, .namedWorktreeID:
                    throw GrafttyMCPError.message("worktree takes a worktree, not a pane")
                case .invalid(let value):
                    throw GrafttyMCPError.message("invalid worktree address '\(value)'")
                }
            }
        } else {
            target = nil
        }

        try await requireCapabilities(selection == nil ? [.managedAgents] : [.managedAgents, .agentModel])
        let request = AgentControlRequest(
            action: .add,
            callerWorktree: callerWorktree,
            callerAgentID: callerAgentID,
            paneSessionName: callerIdentity.paneSessionName,
            name: name,
            worktree: target,
            provider: provider,
            model: model, effort: effort, role: role,
            prompt: prompt,
            operationID: (operationID ?? UUID().uuidString).lowercased(),
            base: base,
            selectTab: selectTab,
            launchOrigin: .cliAgentAdd
        )
        let response = try await dependencies.send(.agent(request))
        let records: [AgentControlRecord] = try expect(response, for: "agent_add") {
            if case .agents(let records) = $0 { records } else { nil }
        }
        return try encodeJSON(records)
    }

    private struct RemoteLaunchPending: Encodable {
        let operationID: String
        let state = WorktreeCreateState.pending
        let message = "Graftty is still working on this launch and may be setting up the project on the host. Call agent_add again with the same arguments and this operationID to check it."
    }

    private func addRemoteAgent(
        name: String, remote: String, project: String?, provider: TeamHookRuntime?, selection: AgentLaunchSelection?,
        prompt: String?, base: String?, callerWorktree: String, operationID: String
    ) async throws -> String {
        let names = WorktreeRequestNames.resolve(name: name, branch: nil, existing: false)
        if let error = WorktreeCreationInput.validationError(
            worktreeName: names.worktree, branchName: names.branch, existing: false, base: base
        ) { throw GrafttyMCPError.message(error) }
        try await requireCapabilities([.remoteWorktree, .worktreeCreateIdempotency, .agentPromptStaging]
            + (selection == nil ? [] : [.agentModel]) + (base == nil ? [] : [.worktreeBase]))
        let creation = RemoteWorktreeCreation(
            callerWorktree: callerWorktree, project: project, worktreeName: names.worktree, branchName: names.branch,
            existing: false, base: base, command: provider?.rawValue, agentRuntime: provider, agentPrompt: prompt,
            operationID: operationID)
        let request: RemoteWorktreeRequest = if let selection {
            .createWithSelection(creation, selection)
        } else {
            provider == nil ? .createDefaultAgent(creation) : .create(creation)
        }
        // First use of a project copies it to the host. Answer before MCP clients
        // give up on the call; the app finishes the launch either way.
        let deadline = ContinuousClock.now.advanced(by: dependencies.remoteLaunchWait)
        while true {
            let response = try await dependencies.send(.remoteWorktree(target: remote, request: request))
            guard case .worktreeCreateRetry(operationID) = response else {
                let status: WorktreeCreateStatus = try expect(response, for: "agent_add") {
                    if case .worktreeCreate(let status) = $0 { status } else { nil }
                }
                if status.state == .failed { throw GrafttyMCPError.message(status.error ?? "worktree creation failed") }
                return try encodeJSON(status)
            }
            guard ContinuousClock.now < deadline else {
                return try encodeJSON(RemoteLaunchPending(operationID: operationID))
            }
            try await dependencies.sleep(.milliseconds(500))
        }
    }

    private func handleAttentionAnswer(_ args: [String: Value]) async throws -> String {
        let target = try requiredNonEmptyString("target", in: args)
        let occurrence = try requiredNonEmptyString("occurrence", in: args)
        let option = try optionalNonEmptyString("option", in: args)
        let text = try optionalNonEmptyString("text", in: args)
        let remote = try optionalNonEmptyString("remote", in: args)
        let pane = try optionalNonEmptyString("pane", in: args)
        guard (option != nil) != (text != nil) else {
            throw GrafttyMCPError.message("specify exactly one of option or text")
        }
        let body = option ?? text!
        try await requireCapability(.attentionControl)
        let callerWorktree = try? dependencies.resolveCallerWorktree(callerIdentity)
        if target == "." && remote == nil && callerWorktree == nil {
            throw GrafttyMCPError.message("Not inside a tracked worktree")
        }
        let resolvedTarget = (target == "." && remote == nil) ? (callerWorktree ?? target) : target
        let callerAgentID = callerWorktree.flatMap { dependencies.resolveCallerAgentID(callerIdentity, $0) }
            ?? callerIdentity.unmanagedAgentID
            ?? callerIdentity.explicitAgentID
        let response = try await dependencies.send(
            .answerAttention(
                target: resolvedTarget,
                remote: remote,
                paneID: pane,
                occurrence: occurrence,
                text: body,
                option: option,
                callerWorktree: callerWorktree,
                callerAgentID: callerAgentID
            )
        )
        try expectOk(response, for: "attention_answer")
        return try encodeJSON([
            "ok": Value.bool(true),
            "worktree": Value.string(resolvedTarget),
            "occurrence": Value.string(occurrence),
        ])
    }

    private func handleAttentionDismiss(_ args: [String: Value]) async throws -> String {
        let target = try requiredNonEmptyString("target", in: args)
        let occurrence = try optionalNonEmptyString("occurrence", in: args)
        let allNotices = try optionalBool("allNotices", in: args) ?? false
        let remote = try optionalNonEmptyString("remote", in: args)
        let pane = try optionalNonEmptyString("pane", in: args)
        guard (occurrence != nil) != allNotices else {
            throw GrafttyMCPError.message("specify exactly one of occurrence or allNotices: true")
        }
        if allNotices && pane != nil {
            throw GrafttyMCPError.message("pane cannot be combined with allNotices")
        }
        try await requireCapability(.attentionControl)
        let callerWorktree = try? dependencies.resolveCallerWorktree(callerIdentity)
        if target == "." && remote == nil && callerWorktree == nil {
            throw GrafttyMCPError.message("Not inside a tracked worktree")
        }
        let resolvedTarget = (target == "." && remote == nil) ? (callerWorktree ?? target) : target
        let response = try await dependencies.send(
            .dismissAttention(
                target: resolvedTarget,
                remote: remote,
                paneID: pane,
                occurrence: occurrence,
                allNotices: allNotices
            )
        )
        try expectOk(response, for: "attention_dismiss")
        return try encodeJSON(["ok": Value.bool(true), "worktree": Value.string(resolvedTarget)])
    }

    // MARK: - Destructive Handler

    private func handleWorktreeRemove(_ args: [String: Value]) async throws -> String {
        let target = try requiredNonEmptyString("target", in: args)
        let force = try optionalBool("force", in: args) ?? false
        let pinned = try optionalBool("pinned", in: args) ?? false
        let dryRun = try optionalBool("dryRun", in: args) ?? false
        let ifMerged = try optionalBool("ifMerged", in: args) ?? false

        let worktreePath: String
        if target == "." {
            worktreePath = try dependencies.resolveCallerWorktree(callerIdentity)
        } else {
            switch dependencies.resolveRemoveTarget(target) {
            case .resolved(let path):
                worktreePath = path
            case .unknown:
                throw GrafttyMCPError.message(
                    "unknown worktree '\(target)'; use an absolute tracked path or a name from team_list"
                )
            case .ambiguous(let paths):
                let candidates = paths.map { "  \($0)" }.joined(separator: "\n")
                throw GrafttyMCPError.message(
                    "worktree name '\(target)' is ambiguous; use an absolute path:\n\(candidates)"
                )
            }
        }

        let request: NotificationMessage
        if dryRun || ifMerged {
            try await requireCapabilities([.worktreePinnedRemoval, .worktreeRemovePreflight])
            request = .removeWorktreeGuarded(
                worktreePath: worktreePath,
                force: force,
                pinned: pinned,
                dryRun: dryRun,
                ifMerged: ifMerged
            )
        } else {
            try await requireCapabilities([.worktreePinnedRemoval])
            request = .removeWorktree(worktreePath: worktreePath, force: force, pinned: pinned)
        }

        var response = try await dependencies.send(request)
        if dryRun {
            let verdict: WorktreeRemoveDryRunResult = try expect(response, for: "worktree_remove") {
                if case .worktreeRemoveDryRun(let result) = $0 { result } else { nil }
            }
            return try encodeJSON(verdict)
        }

        let deadline = ContinuousClock.now.advanced(by: dependencies.removalPollTimeout)
        while true {
            try Task.checkCancellation()
            let operation: WorktreeRemoveStatus = try expect(response, for: "worktree_remove") {
                if case .worktreeRemove(let op) = $0 { op } else { nil }
            }
            switch operation.state {
            case .pending:
                guard ContinuousClock.now < deadline else {
                    throw GrafttyMCPError.message(
                        "timed out waiting for worktree removal; operation \(operation.operationID) may still finish"
                    )
                }
                try await dependencies.sleep(.milliseconds(100))
                response = try await dependencies.send(.worktreeRemoveStatus(operationID: operation.operationID))
            case .removed:
                return try encodeJSON([
                    "ok": Value.bool(true),
                    "worktreePath": Value.string(operation.worktreePath),
                    "branchPreserved": Value.bool(true),
                    "remainingProcesses": try Value(operation.remainingProcesses ?? []),
                ])
            case .failed:
                var sections = [operation.error ?? "worktree removal failed"]
                if let shortStatus = operation.shortStatus, !shortStatus.isEmpty {
                    sections.append(shortStatus)
                }
                if operation.forceAllowed {
                    sections.append("Rerun with force: true to remove it anyway.")
                }
                throw GrafttyMCPError.message(sections.joined(separator: "\n\n"))
            }
        }
    }

    // MARK: - Helpers

    static func setsOnlyRole(_ update: WorktreeContextUpdate?) -> Bool {
        guard var update, update.role != nil else { return false }
        var empty = WorktreeContextUpdate()
        update.role = nil
        update.receiptID = nil
        empty.receiptID = nil
        return update == empty
    }

    private func resolveNamedWorktree(_ name: String) throws -> String {
        switch dependencies.resolveNamedWorktree(name) {
        case .found(let path):
            return path
        case .notFound:
            throw GrafttyMCPError.message("unknown worktree '\(name)'. Run team_list or worktree_list to see registered worktrees.")
        case .ambiguous(let paths):
            throw GrafttyMCPError.message(
                "ambiguous worktree '\(name)'. Use one of these absolute paths:\n"
                    + paths.map { "  \($0)" }.joined(separator: "\n")
            )
        }
    }

    private func requireCapability(_ capability: ControlCapability) async throws {
        try await requireCapabilities([capability])
    }

    private func requireCapabilities(_ required: [ControlCapability]) async throws {
        guard !required.isEmpty else { return }
        let response = try await dependencies.send(.capabilities)
        guard case .capabilities(let names) = response else {
            if case .error(let msg) = response { throw GrafttyMCPError.message(msg) }
            if response == .serverBusy { throw GrafttyMCPError.message(ResponseMessage.serverBusyMessage) }
            throw GrafttyMCPError.message(
                "the running Graftty app does not advertise \(required[0].rawValue); relaunch the updated app and retry"
            )
        }
        for capability in required {
            guard names.contains(capability.rawValue) else {
                throw GrafttyMCPError.message(
                    "the running Graftty app does not support \(capability.rawValue); relaunch the updated app and retry"
                )
            }
        }
    }

    private func expect<T>(
        _ response: ResponseMessage,
        for tool: String,
        _ extract: (ResponseMessage) -> T?
    ) throws -> T {
        if let value = extract(response) { return value }
        switch response {
        case .error(let message):
            throw GrafttyMCPError.message(AgentPreference.explain(message, option: "provider"))
        case .serverBusy:
            throw GrafttyMCPError.message(ResponseMessage.serverBusyMessage)
        default:
            throw GrafttyMCPError.message("Unexpected \(response.wireType) response for \(tool)")
        }
    }

    private func expectOk(_ response: ResponseMessage, for tool: String) throws {
        try expect(response, for: tool) { $0 == .ok ? () : nil }
    }

    private func encodeJSON<T: Encodable>(_ value: T, iso8601: Bool = false) throws -> String {
        let encoder = iso8601 ? JSONEncoder.iso8601() : JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    private func requiredNonEmptyString(_ key: String, in args: [String: Value]) throws -> String {
        guard let raw = args[key] else {
            throw GrafttyMCPError.message("missing required argument '\(key)'")
        }
        guard let value = raw.stringValue else {
            throw GrafttyMCPError.message("argument '\(key)' must be a string")
        }
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GrafttyMCPError.message("argument '\(key)' must not be empty")
        }
        return value
    }

    private func optionalNonEmptyString(_ key: String, in args: [String: Value]) throws -> String? {
        guard let raw = args[key], !raw.isNull else { return nil }
        guard let value = raw.stringValue else {
            throw GrafttyMCPError.message("argument '\(key)' must be a string")
        }
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GrafttyMCPError.message("argument '\(key)' must not be empty")
        }
        return value
    }

    private func optionalString(_ key: String, in args: [String: Value]) throws -> String? {
        guard let raw = args[key], !raw.isNull else { return nil }
        guard let value = raw.stringValue else {
            throw GrafttyMCPError.message("argument '\(key)' must be a string")
        }
        return value
    }

    private func optionalBool(_ key: String, in args: [String: Value]) throws -> Bool? {
        guard let raw = args[key], !raw.isNull else { return nil }
        guard let value = raw.boolValue else {
            throw GrafttyMCPError.message("argument '\(key)' must be a boolean")
        }
        return value
    }

    private func optionalInt(_ key: String, in args: [String: Value]) throws -> Int? {
        guard let raw = args[key], !raw.isNull else { return nil }
        guard let value = raw.intValue else {
            throw GrafttyMCPError.message("argument '\(key)' must be an integer")
        }
        return value
    }

    private static func textContent(_ text: String) -> Tool.Content {
        .text(text: text, annotations: nil, _meta: nil)
    }

    private static func describe(_ error: Error) -> String {
        if let mcpError = error as? GrafttyMCPError {
            return mcpError.description
        }
        if let localized = error as? LocalizedError, let desc = localized.errorDescription, !desc.isEmpty {
            return desc
        }
        return String(describing: error)
    }

    // MARK: - Tool Catalog

    private static let readOnlyAnnotations = Tool.Annotations(
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false
    )

    private static let mutatingAnnotations = Tool.Annotations(
        readOnlyHint: false,
        destructiveHint: false,
        idempotentHint: false,
        openWorldHint: false
    )

    private static let idempotentMutatingAnnotations = Tool.Annotations(
        readOnlyHint: false,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false
    )

    private static let destructiveAnnotations = Tool.Annotations(
        readOnlyHint: false,
        destructiveHint: true,
        idempotentHint: false,
        openWorldHint: false
    )

    private static let attentionSchema = schema(
        properties: [
            "kind": prop("string", "Ask for input or post a notice for review.", enumValues: ["ask", "notice"]),
            "question": prop("string", "Required for an ask. Put choices in options so the user can select them."),
            "background": prop("string", "Context needed to answer the question."),
            "options": .object([
                "type": .string("array"),
                "description": .string("Include for decisions, even yes/no. Leave out for open-ended questions. Users can always type a reply."),
                "minItems": .int(AttentionRecap.optionCount.lowerBound),
                "maxItems": .int(AttentionRecap.optionCount.upperBound),
                "items": schema(properties: [
                    "label": prop("string", "Distinct answer up to \(AttentionRecap.maxOptionLabelLength) characters. Cannot start with ! or /."),
                    "cost": prop("string", "Brief tradeoff up to \(AttentionRecap.maxOptionCostLength) characters."),
                    "suggested": prop("boolean", "Mark at most one recommendation."),
                ], required: ["label"]),
            ]),
            "files": .object(["type": .string("array"), "items": prop("string", "Repository path relevant to the question.")]),
            "illustration": schema(properties: [
                "svg": prop("string", "96x64 Graftty drawing illustrating the decision."),
                "description": prop("string", "Text alternative for the drawing."),
            ], required: ["svg", "description"]),
            "message": prop("string", "For a notice, provide only kind and message."),
        ], required: ["kind"]
    )

    public static let tools: [Tool] = [
        Tool(
            name: "worktree_list",
            description: "List tracked worktrees across the local host and connected paired Macs, with optional bounded Git summaries.",
            inputSchema: schema(
                properties: [
                    "project": prop("string", "Optional project name or path; defaults to the caller's project."),
                    "remote": prop("string", "Restrict to one paired remote host by name or device ID."),
                    "localOnly": prop("boolean", "Query only local worktrees without paired remote hosts."),
                    "includeGit": prop("boolean", "Include bounded Git dirty/divergence/changed-file summaries for local worktrees."),
                ]
            ),
            annotations: readOnlyAnnotations
        ),
        Tool(
            name: "context_show",
            description: "Read retained context (brief, decisions, revisions, and pending Attention items) for the current or another worktree.",
            inputSchema: schema(
                properties: [
                    "worktree": prop("string", "Optional target worktree name, path, or graftty-mac:// address; omit for the caller's worktree."),
                    "remote": prop("string", "Paired remote host name or device ID (requires worktree)."),
                ]
            ),
            annotations: readOnlyAnnotations
        ),
        Tool(
            name: "attention_list",
            description: "List pending Attention asks, unread notices, and user notifications across worktrees.",
            inputSchema: schema(
                properties: [
                    "worktree": prop("string", "Filter to one worktree by name, path, or graftty-mac:// address."),
                    "project": prop("string", "Filter to one project by name or path."),
                    "remote": prop("string", "Filter to one paired remote host by name or device ID."),
                    "localOnly": prop("boolean", "Query only local worktrees without paired remote hosts."),
                ]
            ),
            annotations: readOnlyAnnotations
        ),
        Tool(
            name: "team_list",
            description: "List the members and reachable agents of the caller worktree's team.",
            inputSchema: schema(properties: [:]),
            annotations: readOnlyAnnotations
        ),
        Tool(
            name: "agent_list",
            description: "List lightweight summaries of managed agents in the caller's project.",
            inputSchema: schema(
                properties: [
                    "parent": prop("string", "Filter by the parent's exact agent ID."),
                    "status": prop(
                        "string",
                        "Filter by agent status.",
                        enumValues: ["starting", "running", "waiting", "awaiting-cleanup", "interrupted", "closing", "closed", "failed"]
                    ),
                    "offset": prop("integer", "Page offset (default 0)."),
                    "limit": prop("integer", "Maximum summaries from 1 to 200 (default 100)."),
                ]
            ),
            annotations: readOnlyAnnotations
        ),
        Tool(
            name: "agent_show",
            description: "Fetch the full retained record and transcript for a managed agent by exact ID.",
            inputSchema: schema(
                properties: [
                    "id": prop("string", "Exact managed agent ID from agent_list."),
                ],
                required: ["id"]
            ),
            annotations: readOnlyAnnotations
        ),
        Tool(
            name: "pane_show",
            description: "Read the trailing terminal scrollback lines of a pane in the current or named worktree.",
            inputSchema: schema(
                properties: [
                    "address": prop("string", "Pane address: omit, '<id>', '<worktree>', or '<worktree>:<id>'."),
                    "lines": prop("integer", "Trailing scrollback lines to return (1..2000, default 100)."),
                ]
            ),
            annotations: readOnlyAnnotations
        ),
        Tool(
            name: "context_update",
            description: "Publish changed retained context groups or explicit Attention asks/notices for the caller's worktree.",
            inputSchema: schema(
                properties: [
                    "purpose": prop("object", "Purpose group with required title and context."),
                    "now": prop("object", "Current progress group with summary and optional next."),
                    "decisions": .object(["type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("Durable decisions for this worktree.")]),
                    "historyEntry": prop("object", "Milestone entry with headline and optional detail."),
                    "revisions": .object(["type": .string("array"), "items": .object(["type": .string("object")]), "description": .string("Reported revisions.")]),
                    "attention": attentionSchema,
                    "unchanged": prop("boolean", "Set true by itself when nothing in context changed."),
                    "emoji": prop("string", "Single task emoji. Keep U+FE0F for symbols that default to text."),
                    "emojiAlternatives": .object(["type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("With emoji, up to three distinct alternatives. Keep U+FE0F for symbols that default to text.")]),
                    "icon": prop("string", "Valid 96x64 worktree SVG drawing."),
                    "iconDescription": prop("string", "Short description of the worktree drawing."),
                    "worktreeName": prop("string", "Suggested worktree name."),
                    "role": prop("string", "Reporting agent's role."),
                ]
            ),
            annotations: mutatingAnnotations
        ),
        Tool(
            name: "team_send",
            description: "Send a cooperative inbox message to a worktree, provider, or exact canonical agent address.",
            inputSchema: schema(
                properties: [
                    "address": prop("string", "Local worktree name/path or local/remote agent address from team_list."),
                    "text": prop("string", "Message text to deliver."),
                    "urgent": prop("boolean", "Deliver at the next post-tool hook boundary when possible."),
                ],
                required: ["address", "text"]
            ),
            annotations: mutatingAnnotations
        ),
        Tool(
            name: "agent_add",
            description: "Launch a managed agent in a new worktree or share an existing worktree. Pass remote to create the worktree on a paired host; Graftty first sets up the project there if the host does not have it.",
            inputSchema: schema(
                properties: [
                    "name": prop("string", "Agent name (also the worktree name when creating a new worktree)."),
                    "worktree": prop("string", "Existing worktree name or path to share instead of creating a new worktree."),
                    "remote": prop("string", "Paired remote host name or device ID on which to create a new worktree."),
                    "project": prop("string", "Optional local project name or repository path; must match the caller's project over MCP. With remote, a project already on the host; omit it to match the caller's Git origin and allow setup."),
                    "effort": prop("string", "Reasoning effort for this launch, or default."),
                    "role": prop("string", "Apply delegation preferences for this task.", enumValues: AgentDelegationPreferences.roles),
                    "model": prop("string", "Provider model ID for this launch only."),
                    "provider": prop("string", "Agent provider runtime.", enumValues: ["codex", "claude", "antigravity"]),
                    "prompt": prop("string", "Initial task prompt for the launched agent."),
                    "selectTab": prop("boolean", "Select the new agent tab on the host after launch."),
                    "base": prop("string", "Git revision for a new worktree."),
                    "operationID": prop("string", "Launch UUID reused when retrying a launch in an existing worktree or on a remote host."),
                ],
                required: ["name"]
            ),
            annotations: mutatingAnnotations
        ),
        Tool(
            name: "attention_answer",
            description: "Answer a stopped agent's pending Attention ask by exact occurrenceID string with agent provenance.",
            inputSchema: schema(
                properties: [
                    "target": prop("string", "Target worktree name, path, '.', or graftty-mac:// address."),
                    "occurrence": prop("string", "Exact occurrenceID string from attention_list, worktree_list, or context_show (not the nested occurrence object)."),
                    "option": prop("string", "Exact option label validated against the ask's live options."),
                    "text": prop("string", "Free-form answer text (provide exactly one of option or text)."),
                    "remote": prop("string", "Paired remote host name or device ID."),
                    "pane": prop("string", "Specific pane session name."),
                ],
                required: ["target", "occurrence"]
            ),
            annotations: mutatingAnnotations
        ),
        Tool(
            name: "attention_dismiss",
            description: "Dismiss a specific Attention occurrenceID or all unread notices on a target worktree.",
            inputSchema: schema(
                properties: [
                    "target": prop("string", "Target worktree name, path, '.', or graftty-mac:// address."),
                    "occurrence": prop("string", "Exact occurrenceID string from attention_list, worktree_list, or context_show (not the nested occurrence object)."),
                    "allNotices": prop("boolean", "Dismiss all unread notices on the target worktree."),
                    "remote": prop("string", "Paired remote host name or device ID."),
                    "pane": prop("string", "Specific pane session name (cannot combine with allNotices)."),
                ],
                required: ["target"]
            ),
            annotations: idempotentMutatingAnnotations
        ),
        Tool(
            name: "worktree_remove",
            description: "Remove a linked worktree while preserving its Git branch, with optional dryRun preflight and ifMerged guards. Ends processes under its terminals and returns the detached ones left running, which can be services other worktrees use.",
            inputSchema: schema(
                properties: [
                    "target": prop("string", "Worktree name, absolute tracked path, or '.' for the current worktree."),
                    "dryRun": prop("boolean", "Evaluate removal guards without waking processes or deleting files, returning a structured WorktreeRemoveDryRunResult."),
                    "ifMerged": prop("boolean", "Refuse removal unless the branch has a merged PR matching HEAD or HEAD is an ancestor of the repository's default branch."),
                    "force": prop("boolean", "Remove even when uncommitted or untracked files exist."),
                    "pinned": prop("boolean", "Authorize removing a pinned linked worktree."),
                ],
                required: ["target"]
            ),
            annotations: destructiveAnnotations
        ),
    ]

    private static func schema(
        properties: [String: Value],
        required: [String] = []
    ) -> Value {
        var object: [String: Value] = [
            "type": .string("object"),
            "properties": .object(properties),
            "additionalProperties": .bool(false),
        ]
        if !required.isEmpty {
            object["required"] = .array(required.map(Value.string))
        }
        return .object(object)
    }

    private static func prop(
        _ type: String,
        _ description: String,
        enumValues: [String]? = nil
    ) -> Value {
        var object: [String: Value] = [
            "type": .string(type),
            "description": .string(description),
        ]
        if let enumValues {
            object["enum"] = .array(enumValues.map(Value.string))
        }
        return .object(object)
    }
}

private enum GrafttyMCPError: Error, CustomStringConvertible, Sendable {
    case message(String)

    var description: String {
        switch self {
        case .message(let text): return text
        }
    }
}
