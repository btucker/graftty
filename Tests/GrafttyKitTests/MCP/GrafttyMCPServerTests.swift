import Foundation
import GrafttyProtocol
import MCP
import Testing
@testable import GrafttyKit

@Suite("@spec AGENT-6.319: When `graftty mcp` serves tools over MCP stdio JSON-RPC, the application shall expose the 13 focused Graftty tools with accurate readOnlyHint, destructiveHint, idempotentHint, and openWorldHint annotations, reject unknown or model-supplied caller arguments before dispatch, bind caller identity exclusively from its launch environment, enforce guarded `worktree_remove` preflight capabilities, and isolate tool errors as MCP error results without crashing the server.")
struct GrafttyMCPServerTests {
    @Test(.timeLimit(.minutes(1)))
    func initializeAndListToolsExposeExpectedAnnotations() async throws {
        let transport = InMemoryMCPTransport()
        let server = GrafttyMCPServer(
            callerIdentity: Self.sampleCallerIdentity(),
            dependencies: Self.noopDependencies()
        )
        let serverTask = Task { try await server.run(transport: transport) }
        defer { serverTask.cancel() }

        let initReply = try await Self.roundTrip(
            transport: transport,
            request: [
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": [
                    "protocolVersion": "2025-03-26",
                    "capabilities": [String: Any](),
                    "clientInfo": ["name": "test-client", "version": "1.0.0"],
                ],
            ]
        )
        let initResult = try #require(initReply["result"] as? [String: Any])
        let serverInfo = try #require(initResult["serverInfo"] as? [String: Any])
        #expect(serverInfo["name"] as? String == "graftty")
        let capabilities = try #require(initResult["capabilities"] as? [String: Any])
        #expect(capabilities["tools"] != nil)

        try await Self.sendNotification(
            transport: transport,
            notification: ["jsonrpc": "2.0", "method": "notifications/initialized"]
        )

        let listReply = try await Self.roundTrip(
            transport: transport,
            request: [
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/list",
                "params": [String: Any](),
            ]
        )
        let listResult = try #require(listReply["result"] as? [String: Any])
        let tools = try #require(listResult["tools"] as? [[String: Any]])
        #expect(tools.count == 13)

        let byName = Dictionary(uniqueKeysWithValues: try tools.map { tool -> (String, [String: Any]) in
            (try #require(tool["name"] as? String), tool)
        })

        let expectedAnnotations: [String: (readOnly: Bool, destructive: Bool, idempotent: Bool, openWorld: Bool)] = [
            "worktree_list": (true, false, true, false),
            "context_show": (true, false, true, false),
            "attention_list": (true, false, true, false),
            "team_list": (true, false, true, false),
            "agent_list": (true, false, true, false),
            "agent_show": (true, false, true, false),
            "pane_show": (true, false, true, false),
            "context_update": (false, false, false, false),
            "team_send": (false, false, false, false),
            "agent_add": (false, false, false, false),
            "attention_answer": (false, false, false, false),
            "attention_dismiss": (false, false, true, false),
            "worktree_remove": (false, true, false, false),
        ]

        #expect(Set(byName.keys) == Set(expectedAnnotations.keys))
        for (name, expected) in expectedAnnotations {
            let tool = try #require(byName[name])
            let description = try #require(tool["description"] as? String)
            #expect(!description.isEmpty)
            let schema = try #require(tool["inputSchema"] as? [String: Any])
            #expect(schema["type"] as? String == "object")
            #expect(schema["additionalProperties"] as? Bool == false)
            let annotations = try #require(tool["annotations"] as? [String: Any])
            #expect(annotations["readOnlyHint"] as? Bool == expected.readOnly)
            #expect(annotations["destructiveHint"] as? Bool == expected.destructive)
            #expect(annotations["idempotentHint"] as? Bool == expected.idempotent)
            #expect(annotations["openWorldHint"] as? Bool == expected.openWorld)
        }

        let update = try #require(byName["context_update"]?["inputSchema"] as? [String: Any])
        let fields = try #require(update["properties"] as? [String: [String: Any]])
        let attention = try #require(fields["attention"]?["properties"] as? [String: [String: Any]])
        let options = try #require(attention["options"])
        #expect(options["type"] as? String == "array")
        #expect(options["minItems"] as? Int == AttentionRecap.optionCount.lowerBound)
        #expect(options["maxItems"] as? Int == AttentionRecap.optionCount.upperBound)
        let item = try #require(options["items"] as? [String: Any])
        #expect(item["required"] as? [String] == ["label"])
        let choice = try #require(item["properties"] as? [String: [String: Any]])
        #expect(choice["label"]?["type"] as? String == "string")
        #expect(choice["cost"]?["type"] as? String == "string")
        #expect(choice["suggested"]?["type"] as? String == "boolean")

        let removeSchema = try #require(byName["worktree_remove"]?["inputSchema"] as? [String: Any])
        let removeProperties = try #require(removeSchema["properties"] as? [String: Any])
        #expect(Set(removeProperties.keys) == ["target", "dryRun", "ifMerged", "force", "pinned"])

        await transport.finishIncoming()
        try await serverTask.value
    }

    @Test func callerIdentityCapturesLaunchEnvironmentWithProviderPrecedence() {
        let codex = GrafttyMCPServer.CallerIdentity.capture(
            environment: [
                "ZMX_SESSION": "zmx-pane-1",
                "GRAFTTY_AGENT_ID": "codex-a1b2c3d4e5f6",
                "GRAFTTY_MANAGED_AGENT_ID": "managed-42",
                "GRAFTTY_ASSIGNMENT_ID": "11111111-1111-1111-1111-111111111111",
                "CODEX_THREAD_ID": "thread-child",
                "CODEX_SESSION_ID": "session-parent",
                "PWD": "/stale-inherited-pwd",
            ],
            workingDirectory: "/repo/.worktrees/feature-a"
        )
        #expect(codex.paneSessionName == "zmx-pane-1")
        #expect(codex.explicitAgentID == "codex-a1b2c3d4e5f6")
        #expect(codex.managedAgentID == "managed-42")
        #expect(codex.assignmentID == "11111111-1111-1111-1111-111111111111")
        #expect(codex.providerRuntime == .codex)
        #expect(codex.providerSessionID == "thread-child")
        #expect(codex.unmanagedAgentID == TeamAgentIdentity(runtime: .codex, nativeSessionID: "thread-child").rawValue)
        // Process cwd wins over stale inherited PWD (hosts spawn MCP via chdir).
        #expect(codex.workingDirectory == "/repo/.worktrees/feature-a")

        let claude = GrafttyMCPServer.CallerIdentity.capture(
            environment: [
                "CLAUDE_CODE_SESSION_ID": "claude-active",
                "CLAUDE_SESSION_ID": "claude-wrapper",
                "PWD": "/repo/.worktrees/from-pwd",
            ],
            workingDirectory: "   "
        )
        #expect(claude.providerRuntime == .claude)
        #expect(claude.providerSessionID == "claude-active")
        // Falls back to env PWD when workingDirectory is empty.
        #expect(claude.workingDirectory == "/repo/.worktrees/from-pwd")

        let antigravity = GrafttyMCPServer.CallerIdentity.capture(
            environment: [
                "ANTIGRAVITY_CONVERSATION_ID": "conv-99",
            ],
            workingDirectory: "/repo"
        )
        #expect(antigravity.providerRuntime == .antigravity)
        #expect(antigravity.providerSessionID == "conv-99")
        #expect(antigravity.paneSessionName == nil)
        #expect(antigravity.explicitAgentID == nil)
        #expect(antigravity.workingDirectory == "/repo")
    }

    @Test(.timeLimit(.minutes(1)))
    func toolsCallDispatchesAllThirteenTools() async throws {
        let recorder = DispatchRecorder()
        let occurrence = SidebarAttentionOccurrence(
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            text: "Ready for review",
            source: .agentStop
        )
        let occurrenceID = AttentionOccurrenceToken.id(for: occurrence)
        let detailToken = UUID()
        let managedAgent = ManagedAgent(
            name: "Reviewer",
            provider: .codex,
            parent: nil,
            status: .running
        )
        let encodedAgent = try JSONEncoder().encode(managedAgent)
        let splitPoint = encodedAgent.count / 2
        let firstChunk = Data(encodedAgent[..<splitPoint])
        let secondChunk = Data(encodedAgent[splitPoint...])

        let deps = GrafttyMCPServer.Dependencies(
            send: { message in
                await recorder.recordMessage(message)
                switch message {
                case .capabilities:
                    return .capabilities([
                        ControlCapability.worktreeList.rawValue,
                        ControlCapability.attentionControl.rawValue,
                        ControlCapability.managedAgents.rawValue,
                        ControlCapability.worktreePinnedRemoval.rawValue,
                    ])
                case .listWorktrees:
                    return .worktreeList(WorktreeListResult(
                        hosts: [.init(id: "local", label: "My Mac", isLocal: true, status: .connected)],
                        worktrees: []
                    ))
                case .showWorktreeContext(let target, _):
                    return .worktreeContext(WorktreeContextShowResult(
                        worktreePath: target,
                        worktreeName: "feature-b",
                        projectName: "graftty",
                        hostID: "local",
                        hostLabel: "My Mac",
                        isLocal: true,
                        branch: "feature-b",
                        brief: nil,
                        attention: WorktreeAttentionSummary()
                    ))
                case .listAttention:
                    return .attentionList([
                        AttentionListItem(
                            kind: .ask,
                            worktreePath: "/repo/.worktrees/feature-b",
                            worktreeName: "feature-b",
                            projectName: "graftty",
                            hostID: "local",
                            hostLabel: "My Mac",
                            isLocal: true,
                            occurrenceID: occurrenceID,
                            occurrence: occurrence,
                            text: "Ship now?",
                            options: [.init(label: "Ship"), .init(label: "Hold")]
                        ),
                    ])
                case .teamList:
                    return .teamList(teamName: "graftty", members: [])
                case .agent(let req) where req.action == .list:
                    return .agents([AgentControlRecord(worktree: "/repo/.worktrees/feature-a", agent: managedAgent)])
                case .agent(let req) where req.action == .show:
                    if (req.offset ?? 0) == 0 {
                        return .agents([AgentControlRecord(
                            worktree: "/repo/.worktrees/feature-a",
                            agent: managedAgent,
                            detail: firstChunk,
                            nextOffset: firstChunk.count,
                            detailToken: detailToken
                        )])
                    }
                    return .agents([AgentControlRecord(
                        worktree: "/repo/.worktrees/feature-a",
                        agent: managedAgent,
                        detail: secondChunk,
                        nextOffset: nil,
                        detailToken: detailToken
                    )])
                case .agent(let req) where req.action == .add:
                    return .agents([AgentControlRecord(
                        worktree: "/repo/.worktrees/new-agent",
                        agent: managedAgent,
                        operationID: req.operationID
                    )])
                case .listPanes:
                    return .paneList([PaneInfo(id: 1, title: "shell", focused: true)])
                case .showPane:
                    return .paneShow("line-1\nline-2\n")
                case .teamSend, .answerAttention, .dismissAttention:
                    return .ok
                case .removeWorktree(let path, _, _):
                    return .worktreeRemove(WorktreeRemoveStatus(
                        operationID: "op-remove-1",
                        state: .pending,
                        worktreePath: path
                    ))
                case .worktreeRemoveStatus(let operationID):
                    return .worktreeRemove(WorktreeRemoveStatus(
                        operationID: operationID,
                        state: .removed,
                        worktreePath: "/repo/.worktrees/old-wt"
                    ))
                default:
                    return .error("unexpected message: \(message)")
                }
            },
            resolveCallerWorktree: { _ in "/repo/.worktrees/feature-a" },
            resolveCallerAgentID: { _, _ in "codex-a1b2c3d4e5f6" },
            resolveNamedWorktree: { name in
                name == "feature-b" ? .found("/repo/.worktrees/feature-b") : .notFound
            },
            resolveRemoveTarget: { target in
                target == "old-wt" ? .resolved("/repo/.worktrees/old-wt") : .unknown
            },
            resolveProject: { project, _ in "/projects/\(project)" },
            publishContext: { recap, worktree, agentID in
                await recorder.recordContextPublish(worktree: worktree, agentID: agentID, recap: recap)
            },
            readLocalContext: { _ in
                WorktreeContextSnapshot(
                    version: 1,
                    worktree: "/repo/.worktrees/feature-a",
                    brief: WorktreeBrief(
                        recap: AttentionRecap(title: "Local Brief", completed: "Initialized", next: "Test"),
                        at: Date(timeIntervalSince1970: 1_700_000_000)
                    ),
                    emoji: nil,
                    iconDescription: nil,
                    hostPID: 1,
                    hostStart: 1
                )
            },
            sleep: { _ in }
        )

        let transport = InMemoryMCPTransport()
        let server = GrafttyMCPServer(callerIdentity: Self.sampleCallerIdentity(), dependencies: deps)
        let serverTask = Task { try await server.run(transport: transport) }
        defer { serverTask.cancel() }

        try await Self.initialize(transport: transport)

        // 1. worktree_list
        let wl = try await Self.callTool(transport: transport, id: 10, name: "worktree_list", arguments: ["localOnly": true, "includeGit": true])
        #expect(Self.isError(wl) == false)
        #expect(try Self.firstText(wl).contains("My Mac"))

        // 2a. context_show (local fast path)
        let csLocal = try await Self.callTool(transport: transport, id: 11, name: "context_show", arguments: [:])
        #expect(Self.isError(csLocal) == false)
        #expect(try Self.firstText(csLocal).contains("Local Brief"))

        // 2b. context_show (cross-worktree)
        let csRemote = try await Self.callTool(transport: transport, id: 12, name: "context_show", arguments: ["worktree": "feature-b"])
        #expect(Self.isError(csRemote) == false)
        #expect(try Self.firstText(csRemote).contains("feature-b"))

        // 3. attention_list
        let al = try await Self.callTool(transport: transport, id: 13, name: "attention_list", arguments: ["localOnly": true])
        #expect(Self.isError(al) == false)
        #expect(try Self.firstText(al).contains("Ship now?"))

        // 4. team_list
        let tl = try await Self.callTool(transport: transport, id: 14, name: "team_list", arguments: [:])
        #expect(Self.isError(tl) == false)
        #expect(try Self.firstText(tl).contains("\"team\" : \"graftty\"") || Self.firstText(tl).contains("\"team\":\"graftty\""))

        // 5. agent_list
        let agl = try await Self.callTool(transport: transport, id: 15, name: "agent_list", arguments: ["status": "running", "limit": 10])
        #expect(Self.isError(agl) == false)
        #expect(try Self.firstText(agl).contains(managedAgent.id))

        // 6. agent_show (multi-chunk assembly)
        let ags = try await Self.callTool(transport: transport, id: 16, name: "agent_show", arguments: ["id": managedAgent.id])
        #expect(Self.isError(ags) == false)
        #expect(try Self.firstText(ags).contains("Reviewer"))

        // 7. pane_show
        let ps = try await Self.callTool(transport: transport, id: 17, name: "pane_show", arguments: ["address": "feature-b", "lines": 50])
        #expect(Self.isError(ps) == false)
        #expect(try Self.firstText(ps) == "line-1\nline-2\n")

        // 8. context_update
        var update: [String: Any] = [
            "purpose": ["title": "Housing explorer", "context": "Compare housing across districts."],
            "now": ["summary": "Reviewed the atlas.", "next": "Compare two layouts."],
            "role": "Design partner for housing explorer mockups",
            "emoji": "📐", "emojiAlternatives": ["📊", "🧭", "\u{1F3DB}"],
        ]
        let rejected = try await Self.callTool(transport: transport, id: 180, name: "context_update", arguments: update)
        #expect(Self.isError(rejected))
        #expect(try Self.firstText(rejected).contains("emojiAlternatives[2]"))
        #expect(try Self.firstText(rejected).contains("U+FE0F"))
        #expect(await recorder.publishedContexts().isEmpty)
        update["emojiAlternatives"] = ["📊", "🧭", "🏛️"]
        let corrected = try await Self.callTool(transport: transport, id: 181, name: "context_update", arguments: update)
        #expect(!Self.isError(corrected))
        let cu = try await Self.callTool(transport: transport, id: 18, name: "context_update", arguments: [
            "now": ["summary": "Wired MCP server", "next": "Verify tests"],
            "attention": ["kind": "ask", "question": "Run the suite?",
                          "options": [["label": "Run", "cost": "5 minutes", "suggested": true], ["label": "Skip"]]],
        ])
        #expect(Self.isError(cu) == false)
        let published = await recorder.publishedContexts()
        #expect(published.count == 2)
        #expect(published.first?.recap.emojiAlternatives == ["📊", "🧭", "🏛️"])
        #expect(published.last?.recap.contextUpdate?.now?.summary == "Wired MCP server")
        #expect(published.last?.recap.options == [.init(label: "Run", cost: "5 minutes", suggested: true), .init(label: "Skip")])
        for record in published {
            #expect(record.worktree == "/repo/.worktrees/feature-a")
            #expect(record.agentID == "codex-a1b2c3d4e5f6")
        }

        // 9. team_send
        let ts = try await Self.callTool(transport: transport, id: 19, name: "team_send", arguments: [
            "address": "feature-b",
            "text": "Tests are green",
            "urgent": true,
        ])
        #expect(Self.isError(ts) == false)

        // 10. agent_add
        let aa = try await Self.callTool(transport: transport, id: 20, name: "agent_add", arguments: [
            "name": "reviewer",
            "provider": "claude",
            "prompt": "Review Slice 5",
        ])
        #expect(Self.isError(aa) == false)

        // 11. attention_answer
        let ans = try await Self.callTool(transport: transport, id: 21, name: "attention_answer", arguments: [
            "target": "feature-b",
            "occurrence": occurrenceID,
            "option": "Ship",
        ])
        #expect(Self.isError(ans) == false)

        // 12. attention_dismiss
        let dis = try await Self.callTool(transport: transport, id: 22, name: "attention_dismiss", arguments: [
            "target": "feature-b",
            "allNotices": true,
        ])
        #expect(Self.isError(dis) == false)

        // 13. worktree_remove (polls pending -> removed)
        let wr = try await Self.callTool(transport: transport, id: 23, name: "worktree_remove", arguments: [
            "target": "old-wt",
            "force": true,
            "pinned": false,
        ])
        #expect(Self.isError(wr) == false)
        #expect(try Self.firstText(wr).contains("/repo/.worktrees/old-wt"))

        let messages = await recorder.messages()
        #expect(messages.contains(.removeWorktree(worktreePath: "/repo/.worktrees/old-wt", force: true, pinned: false)))
        #expect(messages.contains(.worktreeRemoveStatus(operationID: "op-remove-1")))
        #expect(messages.contains(.showPane(path: "/repo/.worktrees/feature-b", index: 1, lines: 50)))

        await transport.finishIncoming()
        try await serverTask.value
    }

    @Test(.timeLimit(.minutes(1)))
    func unknownAndSpoofedArgumentsAreRejectedBeforeDispatch() async throws {
        let recorder = DispatchRecorder()
        let realWorktree = "/repo/.worktrees/real-caller"
        let realAgentID = "codex-111122223333"
        let realPaneSession = "zmx-real-pane"

        let callerIdentity = GrafttyMCPServer.CallerIdentity.capture(
            environment: [
                "ZMX_SESSION": realPaneSession,
                "GRAFTTY_AGENT_ID": realAgentID,
                "GRAFTTY_MANAGED_AGENT_ID": "real-managed",
                "GRAFTTY_ASSIGNMENT_ID": "22222222-2222-2222-2222-222222222222",
                "PWD": realWorktree,
            ],
            workingDirectory: realWorktree
        )

        let deps = GrafttyMCPServer.Dependencies(
            send: { message in
                await recorder.recordMessage(message)
                switch message {
                case .capabilities:
                    return .capabilities([
                        ControlCapability.attentionControl.rawValue,
                        ControlCapability.managedAgents.rawValue,
                        ControlCapability.worktreePinnedRemoval.rawValue,
                        ControlCapability.worktreeRemovePreflight.rawValue,
                    ])
                case .teamList:
                    return .teamList(teamName: "graftty", members: [])
                case .teamSend, .answerAttention:
                    return .ok
                case .agent:
                    return .agents([])
                default:
                    return .ok
                }
            },
            resolveCallerWorktree: { _ in realWorktree },
            resolveCallerAgentID: { _, _ in realAgentID },
            resolveRemoveTarget: { _ in .resolved("/repo/.worktrees/old-wt") },
            publishContext: { recap, worktree, agentID in
                await recorder.recordContextPublish(worktree: worktree, agentID: agentID, recap: recap)
            },
            readLocalContext: { _ in
                WorktreeContextSnapshot(
                    version: 1,
                    worktree: realWorktree,
                    brief: WorktreeBrief(
                        recap: AttentionRecap(title: "Real", completed: "Done", next: ""),
                        at: Date(timeIntervalSince1970: 1_700_000_000)
                    ),
                    emoji: nil,
                    iconDescription: nil,
                    hostPID: 1,
                    hostStart: 1
                )
            }
        )

        let transport = InMemoryMCPTransport()
        let server = GrafttyMCPServer(callerIdentity: callerIdentity, dependencies: deps)
        let serverTask = Task { try await server.run(transport: transport) }
        defer { serverTask.cancel() }
        try await Self.initialize(transport: transport)

        let spoofedKeys: [String: Any] = [
            "callerWorktree": "/repo/.worktrees/victim",
            "caller_worktree": "/repo/.worktrees/victim",
            "callerAgentID": "claude-deadbeefcafe",
            "caller_agent_id": "claude-deadbeefcafe",
            "paneSessionName": "zmx-victim-pane",
            "pane_session_name": "zmx-victim-pane",
            "from": "victim",
            "sender": "victim",
        ]

        // Unknown / spoofed keys on every tool are rejected BEFORE dispatch.
        let r1 = try await Self.callTool(transport: transport, id: 30, name: "team_list", arguments: spoofedKeys)
        #expect(Self.isError(r1) == true)
        #expect(try Self.firstText(r1).contains("Unknown argument"))

        var teamSendArgs = spoofedKeys
        teamSendArgs["address"] = "peer"
        teamSendArgs["text"] = "hello"
        let r2 = try await Self.callTool(transport: transport, id: 31, name: "team_send", arguments: teamSendArgs)
        #expect(Self.isError(r2) == true)

        let r3 = try await Self.callTool(transport: transport, id: 32, name: "agent_list", arguments: spoofedKeys)
        #expect(Self.isError(r3) == true)

        var answerArgs = spoofedKeys
        answerArgs["target"] = "peer"
        answerArgs["occurrence"] = "occ-1"
        answerArgs["text"] = "proceed"
        let r4 = try await Self.callTool(transport: transport, id: 33, name: "attention_answer", arguments: answerArgs)
        #expect(Self.isError(r4) == true)

        var contextArgs = spoofedKeys
        contextArgs["worktree"] = "/repo/.worktrees/victim"
        contextArgs["agentID"] = "claude-deadbeefcafe"
        contextArgs["unchanged"] = true
        let r5 = try await Self.callTool(transport: transport, id: 34, name: "context_update", arguments: contextArgs)
        #expect(Self.isError(r5) == true)

        // Typo/unknown safety flag on worktree_remove must fail before dispatch (never delete!).
        let r6 = try await Self.callTool(transport: transport, id: 35, name: "worktree_remove", arguments: [
            "target": "old-wt",
            "dry_run": true,
        ])
        #expect(Self.isError(r6) == true)
        #expect(try Self.firstText(r6).contains("dry_run"))

        let r7 = try await Self.callTool(transport: transport, id: 36, name: "worktree_list", arguments: [
            "extraFlag": true,
        ])
        #expect(Self.isError(r7) == true)
        #expect(try Self.firstText(r7).contains("extraFlag"))

        // Zero backend messages or context publications occurred for rejected calls.
        #expect(await recorder.messages().isEmpty)
        #expect(await recorder.publishedContexts().isEmpty)

        // Valid calls bind caller identity exclusively from launch environment.
        #expect(Self.isError(try await Self.callTool(transport: transport, id: 37, name: "team_list", arguments: [:])) == false)
        #expect(Self.isError(try await Self.callTool(transport: transport, id: 38, name: "team_send", arguments: [
            "address": "peer",
            "text": "hello",
        ])) == false)
        #expect(Self.isError(try await Self.callTool(transport: transport, id: 39, name: "agent_list", arguments: [:])) == false)
        #expect(Self.isError(try await Self.callTool(transport: transport, id: 40, name: "attention_answer", arguments: [
            "target": "peer",
            "occurrence": "occ-1",
            "text": "proceed",
        ])) == false)
        #expect(Self.isError(try await Self.callTool(transport: transport, id: 41, name: "context_update", arguments: [
            "unchanged": true,
        ])) == false)

        let messages = await recorder.messages()
        #expect(messages.contains(.teamList(callerWorktree: realWorktree)))
        #expect(messages.contains(.teamSend(
            callerWorktree: realWorktree,
            callerAgentID: realAgentID,
            recipient: "peer",
            text: "hello",
            priority: .normal
        )))
        #expect(messages.contains(.answerAttention(
            target: "peer",
            remote: nil,
            paneID: nil,
            occurrence: "occ-1",
            text: "proceed",
            option: nil,
            callerWorktree: realWorktree,
            callerAgentID: realAgentID
        )))
        let agentListRequest = messages.compactMap { msg -> AgentControlRequest? in
            if case .agent(let req) = msg, req.action == .list { return req }
            return nil
        }.first
        #expect(agentListRequest?.callerWorktree == realWorktree)
        #expect(agentListRequest?.callerAgentID == realAgentID)
        #expect(agentListRequest?.paneSessionName == realPaneSession)

        let published = await recorder.publishedContexts()
        #expect(published.count == 1)
        #expect(published.first?.worktree == realWorktree)
        #expect(published.first?.agentID == realAgentID)

        await transport.finishIncoming()
        try await serverTask.value
    }

    @Test(.timeLimit(.minutes(1)))
    func worktreeRemoveGuardedDryRunAndIfMergedDispatchAndFailClosedOnLegacyHosts() async throws {
        // 1. Guarded dryRun + ifMerged sends .removeWorktreeGuarded and returns WorktreeRemoveDryRunResult without deleting.
        let guardedRecorder = DispatchRecorder()
        let dryRunResult = WorktreeRemoveDryRunResult(
            worktreePath: "/repo/.worktrees/merged-wt",
            wouldRemove: false,
            blockers: ["branch is not merged into origin/main"],
            isDirty: false,
            shortStatus: nil,
            isPinned: false,
            isMerged: false,
            activeAgentCount: 1,
            forceAllowed: false
        )
        let guardedDeps = GrafttyMCPServer.Dependencies(
            send: { message in
                await guardedRecorder.recordMessage(message)
                switch message {
                case .capabilities:
                    return .capabilities([
                        ControlCapability.worktreePinnedRemoval.rawValue,
                        ControlCapability.worktreeRemovePreflight.rawValue,
                    ])
                case .removeWorktreeGuarded(let path, _, _, let dryRun, _):
                    if dryRun {
                        return .worktreeRemoveDryRun(dryRunResult)
                    }
                    return .worktreeRemove(WorktreeRemoveStatus(
                        operationID: "op-guarded-1",
                        state: .removed,
                        worktreePath: path
                    ))
                default:
                    return .error("unexpected message: \(message)")
                }
            },
            resolveCallerWorktree: { _ in "/repo/.worktrees/feature-a" },
            resolveCallerAgentID: { _, _ in "codex-a1b2c3d4e5f6" },
            resolveRemoveTarget: { target in
                target == "merged-wt" ? .resolved("/repo/.worktrees/merged-wt") : .unknown
            },
            sleep: { _ in }
        )

        let guardedTransport = InMemoryMCPTransport()
        let guardedServer = GrafttyMCPServer(callerIdentity: Self.sampleCallerIdentity(), dependencies: guardedDeps)
        let guardedTask = Task { try await guardedServer.run(transport: guardedTransport) }
        defer { guardedTask.cancel() }
        try await Self.initialize(transport: guardedTransport)

        let dryRunReply = try await Self.callTool(transport: guardedTransport, id: 50, name: "worktree_remove", arguments: [
            "target": "merged-wt",
            "dryRun": true,
            "ifMerged": true,
        ])
        #expect(Self.isError(dryRunReply) == false)
        let dryRunJSON = try Self.firstText(dryRunReply)
        let decodedVerdict = try JSONDecoder().decode(WorktreeRemoveDryRunResult.self, from: Data(dryRunJSON.utf8))
        #expect(decodedVerdict == dryRunResult)

        let guardedMessages = await guardedRecorder.messages()
        #expect(guardedMessages.contains(.removeWorktreeGuarded(
            worktreePath: "/repo/.worktrees/merged-wt",
            force: false,
            pinned: false,
            dryRun: true,
            ifMerged: true
        )))
        #expect(!guardedMessages.contains { msg in
            if case .removeWorktree = msg { return true }
            if case .worktreeRemoveStatus = msg { return true }
            return false
        })

        // 2. ifMerged without dryRun dispatches .removeWorktreeGuarded(dryRun: false, ifMerged: true).
        let ifMergedReply = try await Self.callTool(transport: guardedTransport, id: 51, name: "worktree_remove", arguments: [
            "target": "merged-wt",
            "ifMerged": true,
        ])
        #expect(Self.isError(ifMergedReply) == false)
        let afterIfMergedMessages = await guardedRecorder.messages()
        #expect(afterIfMergedMessages.contains(.removeWorktreeGuarded(
            worktreePath: "/repo/.worktrees/merged-wt",
            force: false,
            pinned: false,
            dryRun: false,
            ifMerged: true
        )))

        await guardedTransport.finishIncoming()
        try await guardedTask.value

        // 3. Legacy host missing worktree_remove_preflight fails closed for dryRun and ifMerged.
        let legacyRecorder = DispatchRecorder()
        let legacyDeps = GrafttyMCPServer.Dependencies(
            send: { message in
                await legacyRecorder.recordMessage(message)
                if case .capabilities = message {
                    return .capabilities([ControlCapability.worktreePinnedRemoval.rawValue])
                }
                return .error("must not reach removal on legacy host")
            },
            resolveCallerWorktree: { _ in "/repo/.worktrees/feature-a" },
            resolveCallerAgentID: { _, _ in "codex-a1b2c3d4e5f6" },
            resolveRemoveTarget: { _ in .resolved("/repo/.worktrees/merged-wt") }
        )
        let legacyTransport = InMemoryMCPTransport()
        let legacyServer = GrafttyMCPServer(callerIdentity: Self.sampleCallerIdentity(), dependencies: legacyDeps)
        let legacyTask = Task { try await legacyServer.run(transport: legacyTransport) }
        defer { legacyTask.cancel() }
        try await Self.initialize(transport: legacyTransport)

        let legacyDryRun = try await Self.callTool(transport: legacyTransport, id: 52, name: "worktree_remove", arguments: [
            "target": "merged-wt",
            "dryRun": true,
        ])
        #expect(Self.isError(legacyDryRun) == true)
        #expect(try Self.firstText(legacyDryRun).contains(ControlCapability.worktreeRemovePreflight.rawValue))

        let legacyIfMerged = try await Self.callTool(transport: legacyTransport, id: 53, name: "worktree_remove", arguments: [
            "target": "merged-wt",
            "ifMerged": true,
        ])
        #expect(Self.isError(legacyIfMerged) == true)
        #expect(try Self.firstText(legacyIfMerged).contains(ControlCapability.worktreeRemovePreflight.rawValue))

        let legacyMessages = await legacyRecorder.messages()
        #expect(legacyMessages.allSatisfy { $0 == .capabilities })

        await legacyTransport.finishIncoming()
        try await legacyTask.value
    }

    @Test(.timeLimit(.minutes(1)))
    func agentAddPreservesVerifiedCallerIdentityAndRejectsUnverifiedOrCrossProjectLaunches() async throws {
        let realWorktree = "/projects/graftty/.worktrees/feature-a"
        let realAgentID = "codex-a1b2c3d4e5f6"
        let recorder = DispatchRecorder()
        let launched = ManagedAgent(name: "child", provider: .claude, parent: nil, status: .starting)

        let deps = GrafttyMCPServer.Dependencies(
            send: { message in
                await recorder.recordMessage(message)
                switch message {
                case .capabilities:
                    return .capabilities([ControlCapability.managedAgents.rawValue, ControlCapability.agentModel.rawValue])
                case .agent(let req) where req.action == .add:
                    return .agents([AgentControlRecord(
                        worktree: req.worktree ?? "/projects/graftty/.worktrees/child",
                        agent: launched,
                        operationID: req.operationID
                    )])
                default:
                    return .ok
                }
            },
            resolveCallerWorktree: { _ in realWorktree },
            resolveCallerAgentID: { _, _ in realAgentID },
            resolveCallerProject: { path in
                path.hasPrefix("/projects/graftty") ? "/projects/graftty" : nil
            },
            resolveNamedWorktree: { name in
                name == "peer-wt" ? .found("/projects/graftty/.worktrees/peer-wt") : .notFound
            },
            resolveProject: { project, _ in
                "/projects/\(project)"
            }
        )

        let transport = InMemoryMCPTransport()
        let server = GrafttyMCPServer(callerIdentity: Self.sampleCallerIdentity(), dependencies: deps)
        let serverTask = Task { try await server.run(transport: transport) }
        defer { serverTask.cancel() }
        try await Self.initialize(transport: transport)

        // Same-project `project` argument keeps callerWorktree and callerAgentID bound to verified caller.
        let sameProjectReply = try await Self.callTool(transport: transport, id: 60, name: "agent_add", arguments: [
            "name": "child-1",
            "model": "chosen", "role": "review", "effort": "low",
            "project": "graftty",
            "provider": "claude",
        ])
        #expect(Self.isError(sameProjectReply) == false)

        // Existing target `worktree` keeps callerWorktree and callerAgentID bound to verified caller.
        let existingWtReply = try await Self.callTool(transport: transport, id: 61, name: "agent_add", arguments: [
            "name": "child-2",
            "worktree": "peer-wt",
        ])
        #expect(Self.isError(existingWtReply) == false)

        // Cross-project `project` is rejected instead of substituting callerWorktree or clearing callerAgentID.
        let crossProjectReply = try await Self.callTool(transport: transport, id: 62, name: "agent_add", arguments: [
            "name": "child-3",
            "project": "other-repo",
        ])
        #expect(Self.isError(crossProjectReply) == true)
        #expect(try Self.firstText(crossProjectReply).contains("cross-project"))

        let sentAdds = (await recorder.messages()).compactMap { msg -> AgentControlRequest? in
            if case .agent(let req) = msg, req.action == .add { return req }
            return nil
        }
        #expect(sentAdds.count == 2)
        for req in sentAdds {
            #expect(req.callerWorktree == realWorktree)
            #expect(req.callerAgentID == realAgentID)
        }
        #expect(sentAdds[0].selection == AgentLaunchSelection(model: "chosen", effort: "low", role: "review"))
        #expect(sentAdds[1].selection == nil)
        #expect(sentAdds[0].worktree == nil)
        #expect(sentAdds[1].worktree == "/projects/graftty/.worktrees/peer-wt")

        await transport.finishIncoming()
        try await serverTask.value

        // Unverified caller worktree cannot be bypassed by supplying `worktree` or `project`.
        struct UntrackedError: Error, LocalizedError {
            var errorDescription: String? { "Not inside a tracked worktree" }
        }
        let unverifiedWorktreeRecorder = DispatchRecorder()
        let unverifiedWorktreeServer = GrafttyMCPServer(
            callerIdentity: Self.sampleCallerIdentity(),
            dependencies: GrafttyMCPServer.Dependencies(
                send: { msg in
                    await unverifiedWorktreeRecorder.recordMessage(msg)
                    return .ok
                },
                resolveCallerWorktree: { _ in throw UntrackedError() },
                resolveCallerAgentID: { _, _ in realAgentID },
                resolveNamedWorktree: { _ in .found("/projects/graftty/.worktrees/peer-wt") },
                resolveProject: { project, _ in "/projects/\(project)" }
            )
        )
        let wtTransport = InMemoryMCPTransport()
        let wtTask = Task { try await unverifiedWorktreeServer.run(transport: wtTransport) }
        defer { wtTask.cancel() }
        try await Self.initialize(transport: wtTransport)

        let badWt1 = try await Self.callTool(transport: wtTransport, id: 63, name: "agent_add", arguments: [
            "name": "child",
            "worktree": "peer-wt",
        ])
        #expect(Self.isError(badWt1) == true)
        let badWt2 = try await Self.callTool(transport: wtTransport, id: 64, name: "agent_add", arguments: [
            "name": "child",
            "project": "graftty",
        ])
        #expect(Self.isError(badWt2) == true)
        #expect(await unverifiedWorktreeRecorder.messages().isEmpty)

        await wtTransport.finishIncoming()
        try await wtTask.value

        // Missing verified caller agent ID must fail closed instead of sending callerAgentID: nil.
        let unverifiedAgentRecorder = DispatchRecorder()
        let unverifiedAgentServer = GrafttyMCPServer(
            callerIdentity: Self.sampleCallerIdentity(),
            dependencies: GrafttyMCPServer.Dependencies(
                send: { msg in
                    await unverifiedAgentRecorder.recordMessage(msg)
                    return .ok
                },
                resolveCallerWorktree: { _ in realWorktree },
                resolveCallerAgentID: { _, _ in nil },
                resolveCallerProject: { _ in "/projects/graftty" },
                resolveProject: { project, _ in "/projects/\(project)" }
            )
        )
        let agentTransport = InMemoryMCPTransport()
        let agentTask = Task { try await unverifiedAgentServer.run(transport: agentTransport) }
        defer { agentTask.cancel() }
        try await Self.initialize(transport: agentTransport)

        let badAgent = try await Self.callTool(transport: agentTransport, id: 65, name: "agent_add", arguments: [
            "name": "child",
        ])
        #expect(Self.isError(badAgent) == true)
        #expect(try Self.firstText(badAgent).contains("verified active agent session"))
        #expect(await unverifiedAgentRecorder.messages().isEmpty)

        await agentTransport.finishIncoming()
        try await agentTask.value
    }

    @Test("@spec AGENT-5.47: When agent_add names a remote host over MCP, the application shall request a worktree and agent on that host for the caller's project, resend the same operation while the host prepares, and return the operation as pending if preparation outlasts the call.", .timeLimit(.minutes(1)))
    func agentAddTargetsRemoteHost() async throws {
        func isRemote(_ message: NotificationMessage) -> Bool {
            if case .remoteWorktree = message { true } else { false }
        }
        func makeServer(_ recorder: DispatchRecorder, retries: Int, wait: Duration) -> GrafttyMCPServer {
            GrafttyMCPServer(callerIdentity: Self.sampleCallerIdentity(), dependencies: .init(send: { message in
                await recorder.recordMessage(message)
                guard case .remoteWorktree(_, let request) = message else {
                    return .capabilities(ControlCapability.allCases.map(\.rawValue))
                }
                let sent = await recorder.messages().filter { if case .remoteWorktree = $0 { true } else { false } }.count
                if sent <= retries { return .worktreeCreateRetry(operationID: request.operationID) }
                return .worktreeCreate(.init(operationID: request.operationID, state: .pending,
                    worktreePath: "/host/app/.worktrees/fix", messageAddress: "graftty-mac://studio/fix"))
            }, resolveCallerWorktree: { _ in "/repo/.worktrees/task" }, resolveCallerAgentID: { _, _ in "codex-a1b2c3d4e5f6" },
            sleep: { _ in }, remoteLaunchWait: wait))
        }
        let recorder = DispatchRecorder()
        let server = makeServer(recorder, retries: 2, wait: .seconds(30))
        let reply = try await server.callTool(name: "agent_add", arguments: [
            "name": "fix", "remote": "Studio", "provider": "claude", "prompt": "Fix it"])
        #expect(reply.isError != true)
        #expect(String(describing: reply.content).contains("graftty-mac://studio/fix"))
        let requests = await recorder.messages().filter(isRemote)
        #expect(requests.count == 3 && requests.allSatisfy { $0 == requests[0] })
        guard case .remoteWorktree(let target, .create(let creation)) = try #require(requests.first) else {
            Issue.record("Expected remote creation"); return
        }
        #expect(target == "Studio" && creation.callerWorktree == "/repo/.worktrees/task" && creation.project == nil)
        #expect(creation.agentRuntime == .claude && creation.agentPrompt == "Fix it")

        let slow = makeServer(DispatchRecorder(), retries: .max, wait: .zero)
        let id = UUID().uuidString.lowercased()
        let pending = try await slow.callTool(name: "agent_add", arguments: [
            "name": "fix", "remote": "Studio", "operationID": .string(id)])
        #expect(pending.isError != true)
        #expect(String(describing: pending.content).contains(id))
        let conflict = try await slow.callTool(name: "agent_add", arguments: [
            "name": "fix", "remote": "Studio", "worktree": "peer"])
        #expect(conflict.isError == true)
    }

    @Test(.timeLimit(.minutes(1)))
    func toolErrorsAreIsolatedWithoutCrashingServer() async throws {
        struct BoomError: Error, LocalizedError {
            var errorDescription: String? { "socket boom" }
        }
        let failOnce = FailureSwitch()
        let deps = GrafttyMCPServer.Dependencies(
            send: { message in
                if case .teamSend = message {
                    return .error("recipient not found")
                }
                if case .listWorktrees = message, await failOnce.shouldFail() {
                    throw BoomError()
                }
                if case .teamList = message {
                    return .teamList(teamName: "graftty", members: [])
                }
                if case .capabilities = message {
                    return .capabilities([ControlCapability.worktreeList.rawValue])
                }
                return .ok
            },
            resolveCallerWorktree: { _ in "/repo/.worktrees/feature-a" },
            resolveCallerAgentID: { _, _ in "codex-a1b2c3d4e5f6" }
        )

        let transport = InMemoryMCPTransport()
        let server = GrafttyMCPServer(callerIdentity: Self.sampleCallerIdentity(), dependencies: deps)
        let serverTask = Task { try await server.run(transport: transport) }
        defer { serverTask.cancel() }
        try await Self.initialize(transport: transport)

        // Unknown tool
        let unknown = try await Self.callTool(transport: transport, id: 40, name: "does_not_exist", arguments: [:])
        #expect(Self.isError(unknown) == true)
        #expect(try Self.firstText(unknown).contains("does_not_exist"))

        // Validation error
        let invalid = try await Self.callTool(transport: transport, id: 41, name: "attention_list", arguments: [
            "remote": "Studio",
            "localOnly": true,
        ])
        #expect(Self.isError(invalid) == true)

        // App-returned .error
        let appErr = try await Self.callTool(transport: transport, id: 42, name: "team_send", arguments: [
            "address": "missing",
            "text": "hi",
        ])
        #expect(Self.isError(appErr) == true)
        #expect(try Self.firstText(appErr).contains("recipient not found"))

        // Thrown transport error
        let thrown = try await Self.callTool(transport: transport, id: 43, name: "worktree_list", arguments: [:])
        #expect(Self.isError(thrown) == true)
        #expect(try Self.firstText(thrown).contains("socket boom"))

        // Server remains healthy and handles subsequent calls
        let healthy = try await Self.callTool(transport: transport, id: 44, name: "team_list", arguments: [:])
        #expect(Self.isError(healthy) == false)
        #expect(try Self.firstText(healthy).contains("graftty"))

        await transport.finishIncoming()
        try await serverTask.value
    }

    // MARK: - Helpers

    private static func sampleCallerIdentity() -> GrafttyMCPServer.CallerIdentity {
        GrafttyMCPServer.CallerIdentity.capture(
            environment: [
                "ZMX_SESSION": "zmx-pane-1",
                "GRAFTTY_AGENT_ID": "codex-a1b2c3d4e5f6",
                "PWD": "/repo/.worktrees/feature-a",
            ],
            workingDirectory: "/repo/.worktrees/feature-a"
        )
    }

    private static func noopDependencies() -> GrafttyMCPServer.Dependencies {
        GrafttyMCPServer.Dependencies(
            send: { _ in .ok },
            resolveCallerWorktree: { _ in "/repo/.worktrees/feature-a" },
            resolveCallerAgentID: { _, _ in "codex-a1b2c3d4e5f6" }
        )
    }

    private static func initialize(transport: InMemoryMCPTransport) async throws {
        _ = try await roundTrip(
            transport: transport,
            request: [
                "jsonrpc": "2.0",
                "id": 1,
                "method": "initialize",
                "params": [
                    "protocolVersion": "2025-03-26",
                    "capabilities": [String: Any](),
                    "clientInfo": ["name": "test-client", "version": "1.0.0"],
                ],
            ]
        )
        try await sendNotification(
            transport: transport,
            notification: ["jsonrpc": "2.0", "method": "notifications/initialized"]
        )
    }

    private static func callTool(
        transport: InMemoryMCPTransport,
        id: Int,
        name: String,
        arguments: [String: Any]
    ) async throws -> [String: Any] {
        try await roundTrip(
            transport: transport,
            request: [
                "jsonrpc": "2.0",
                "id": id,
                "method": "tools/call",
                "params": [
                    "name": name,
                    "arguments": arguments,
                ],
            ]
        )
    }

    private static func roundTrip(
        transport: InMemoryMCPTransport,
        request: [String: Any]
    ) async throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: request)
        await transport.enqueueIncoming(data)
        let replyData = try await transport.nextOutgoing()
        return try #require(JSONSerialization.jsonObject(with: replyData) as? [String: Any])
    }

    private static func sendNotification(
        transport: InMemoryMCPTransport,
        notification: [String: Any]
    ) async throws {
        let data = try JSONSerialization.data(withJSONObject: notification)
        await transport.enqueueIncoming(data)
    }

    private static func isError(_ reply: [String: Any]) -> Bool {
        let result = reply["result"] as? [String: Any]
        return (result?["isError"] as? Bool) ?? false
    }

    private static func firstText(_ reply: [String: Any]) throws -> String {
        let result = try #require(reply["result"] as? [String: Any])
        let content = try #require(result["content"] as? [[String: Any]])
        let first = try #require(content.first)
        return try #require(first["text"] as? String)
    }
}

private actor InMemoryMCPTransport: Transport {
    nonisolated let logger = StdioTransport().logger
    private let incoming = AsyncThrowingStream<Data, Error>.makeStream()
    private let outgoing = AsyncThrowingStream<Data, Error>.makeStream()

    func connect() async throws {}

    func disconnect() async {
        incoming.continuation.finish()
        outgoing.continuation.finish()
    }

    func send(_ data: Data) async throws {
        outgoing.continuation.yield(data)
    }

    func receive() -> AsyncThrowingStream<Data, Error> {
        incoming.stream
    }

    func enqueueIncoming(_ data: Data) {
        incoming.continuation.yield(data)
    }

    func finishIncoming() {
        incoming.continuation.finish()
    }

    func nextOutgoing() async throws -> Data {
        for try await data in outgoing.stream {
            return data
        }
        throw CancellationError()
    }
}

private actor DispatchRecorder {
    struct ContextPublish: Sendable {
        let worktree: String
        let agentID: String
        let recap: AttentionRecap
    }

    private var recordedMessages: [NotificationMessage] = []
    private var recordedContexts: [ContextPublish] = []

    func recordMessage(_ message: NotificationMessage) {
        recordedMessages.append(message)
    }

    func recordContextPublish(worktree: String, agentID: String, recap: AttentionRecap) {
        recordedContexts.append(ContextPublish(worktree: worktree, agentID: agentID, recap: recap))
    }

    func messages() -> [NotificationMessage] { recordedMessages }
    func publishedContexts() -> [ContextPublish] { recordedContexts }
}

private actor FailureSwitch {
    private var failed = false
    func shouldFail() -> Bool {
        if !failed {
            failed = true
            return true
        }
        return false
    }
}
