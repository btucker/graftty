import Foundation
import Testing
@testable import GrafttyKit

@Suite("CodexAppServerClient", .serialized)
struct CodexAppServerClientTests {
    @Test("@spec PERF-1.53: When Codex thread activity is queried, the Mac shall use the verified Unix socket directly.")
    func readsActivityOverUnixSocket() async throws {
        let fake = try makeFakeServer(threads: [], cwd: "/repo", sleepResponses: [
            "thread/read": ["result": ["thread": ["id": "exact", "cwd": "/repo", "status": ["type": "active", "activeFlags": []]]]]
        ])
        let client = CodexAppServerClient(timeout: 2)
        #expect(await client.turnLiveness(socketPath: fake.socket.path,
                                          expectedCWD: "/repo", target: .init(threadID: "exact", activeTurnID: nil)) == .busy)
        #expect(try methods(in: fake.recordedRequests()) == ["initialize", "initialized", "thread/read"])
    }

    @Test("@spec PERF-1.83: When sequential Codex activity queries target the same verified Unix socket, the Mac shall reuse the initialized WebSocket connection after re-verifying socket identity and permissions, and shall reconnect transparently if the pooled connection closes.")
    func reusesInitializedConnectionAndRevalidatesSecurity() async throws {
        let fake = try makeFakeServer(threads: [], cwd: "/repo", sleepResponses: [
            "thread/read": ["result": ["thread": ["id": "exact", "cwd": "/repo", "status": ["type": "active", "activeFlags": []]]]]
        ])
        let client = CodexAppServerClient(timeout: 2)
        let target = CodexAppServerTarget(threadID: "exact", activeTurnID: nil)
        #expect(await client.turnLiveness(socketPath: fake.socket.path, expectedCWD: "/repo", target: target) == .busy)
        #expect(await client.turnLiveness(socketPath: fake.socket.path, expectedCWD: "/repo", target: target) == .busy)
        #expect(try methods(in: fake.recordedRequests()) == ["initialize", "initialized", "thread/read", "thread/read"])

        // Weakening directory permissions must invalidate the pooled connection and fail closed.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.directory.path)
        #expect(await client.turnLiveness(socketPath: fake.socket.path, expectedCWD: "/repo", target: target) == nil)
        #expect(try methods(in: fake.recordedRequests()) == ["initialize", "initialized", "thread/read", "thread/read"])

        // When the server closes the first connection after responding, the client must
        // drop the dead pooled connection and reconnect transparently.
        let closingFake = try makeFakeServer(
            threads: [],
            cwd: "/repo",
            mode: .closeAfterFirstThreadRead,
            sleepResponses: [
                "thread/read": ["result": ["thread": ["id": "exact", "cwd": "/repo", "status": ["type": "idle"]]]]
            ]
        )
        #expect(await client.turnLiveness(socketPath: closingFake.socket.path, expectedCWD: "/repo", target: target) == .idle)
        #expect(await client.turnLiveness(socketPath: closingFake.socket.path, expectedCWD: "/repo", target: target) == .idle)
        #expect(try methods(in: closingFake.recordedRequests()) == [
            "initialize", "initialized", "thread/read",
            "initialize", "initialized", "thread/read",
        ])
    }

    @Test(.timeLimit(.minutes(1)))
    func chatRecognizesTheLivePeerAfterItClosesOneSocket() async throws {
        let fake = try makeFakeServer(threads: [], cwd: "/repo", mode: .closeAfterFirstThreadRead,
                                      sleepResponses: ["thread/read": ["result": [:] as [String: Any]]])
        let transport = try CodexAppServerSocketTransport(socketPath: fake.socket.path)
        try await transport.send(#"{"id":1,"method":"thread/read"}"#)
        var replies = transport.messages().makeAsyncIterator()
        #expect(try await replies.next() != nil)
        await #expect(throws: (any Error).self) { _ = try await replies.next() }
        #expect(fake.process.isRunning)
        #expect(transport.serverIsRunning)
    }

    @Test("@spec AGENT-6.245: When the application connects to a registered Codex app server, it shall require a user-owned Unix socket in a directory with mode 0700 and verify that the peer has the application's effective user ID.")
    func refusesAnInsecureCodexSocketDirectory() async throws {
        let fake = try makeFakeServer(threads: [], cwd: "/repo")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.directory.path)
        let client = CodexAppServerClient(timeout: 1)
        await #expect(throws: (any Error).self) {
            try await client.deliver(socketPath: fake.socket.path, expectedCWD: "/repo", message: "hello")
        }
        #expect(!FileManager.default.fileExists(atPath: fake.handshakePath.path))
    }

    @Test func connectsToTheResolvedEndpointOfALongSocketAlias() async throws {
        let fake = try makeFakeServer(threads: [], cwd: "/repo", sleepResponses: [
            "thread/read": ["result": ["thread": ["id": "exact", "cwd": "/repo", "status": ["type": "idle"]]]]
        ])
        let aliasFile = fake.directory.appendingPathComponent(String(repeating: "s", count: 128))
        try FileManager.default.createSymbolicLink(at: aliasFile, withDestinationURL: fake.socket)
        let client = CodexAppServerClient(timeout: 2)
        #expect(await client.turnLiveness(socketPath: aliasFile.path,
                                          expectedCWD: "/repo", target: .init(threadID: "exact", activeTurnID: nil)) == .idle)
    }

    @Test func turnLivenessReadsOnlyTheExactCurrentThreadAndRecognizesWaiting() async throws {
        let statuses: [([String: Any], AgentLiveness?)] = [
            (["type": "active", "activeFlags": []], .busy),
            (["type": "active", "activeFlags": ["waitingOnApproval"]], .idle),
            (["type": "active", "activeFlags": ["waitingOnUserInput"]], .idle),
            (["type": "idle"], .idle), (["type": "notLoaded"], .idle),
            (["type": "systemError"], nil),
        ]
        for (status, expected) in statuses {
            let rpc = SleepRPC(responses: [
                "thread/read": ["result": ["thread": ["id": "exact", "cwd": "/same", "status": status]]],
            ])
            var client = CodexAppServerClient(timeout: 0.3)
            client.sleepRPC = .init(request: { try rpc.request($0, $1) }, notify: { rpc.notify($0) })
            #expect(await client.turnLiveness(socketPath: "/unused",
                expectedCWD: "/same", target: .init(threadID: "exact", activeTurnID: nil)) == expected)
            #expect(try methods(in: rpc.requests) == ["initialize", "initialized", "thread/read"])
            let read = try #require(rpc.requests.last?["params"] as? [String: Any])
            #expect(read["threadId"] as? String == "exact")
            #expect(read["includeTurns"] as? Bool == false)
        }
    }

    @Test("@spec SLEEP-26: When querying Codex sleep activity, the application shall enable experimental API access, validate the exact thread and cwd, and issue only read requests for that target.")
    func sleepQueryPreservesExactTarget() async throws {
        let fake = SleepRPC(responses: sleepResponses())
        #expect(await querySleep(fake) == .unknown)
        let requests = fake.requests
        #expect(try methods(in: requests) == [
            "initialize",
            "initialized",
            "thread/read",
            "thread/backgroundTerminals/list",
            "thread/goal/get",
            "thread/queue/list",
            "thread/read",
        ])
        let params = try #require(requests.first?["params"] as? [String: Any])
        #expect((params["capabilities"] as? [String: Any])?["experimentalApi"] as? Bool == true)
        let firstRead = try #require(requests[2]["params"] as? [String: Any])
        let fallbackRead = try #require(requests[6]["params"] as? [String: Any])
        #expect(firstRead["includeTurns"] as? Bool == false)
        #expect(fallbackRead["includeTurns"] as? Bool == true)
        for request in requests.dropFirst(2) {
            #expect((request["params"] as? [String: Any])?["threadId"] as? String == "exact")
        }
    }

    @Test("@spec SLEEP-27: When the exact Codex thread has an active turn, background terminal, active goal, queued prompt, or running subagent, the application shall report busy provider sleep activity.")
    func sleepQueryReportsKnownWork() async throws {
        for method in ["thread/read", "active-turn", "thread/backgroundTerminals/list", "thread/goal/get", "thread/queue/list", "subagent"] {
            var responses = sleepResponses()
            switch method {
            case "thread/read":
                responses[method] = ["result": ["thread": ["id": "exact", "cwd": "/same", "status": ["type": "active"], "turns": []]]]
            case "active-turn":
                responses["thread/read"] = ["result": ["thread": ["id": "exact", "cwd": "/same", "status": ["type": "idle"], "turns": [["id": "turn-active", "status": "inProgress"]]]]]
            case "thread/goal/get":
                responses[method] = ["result": ["goal": ["threadId": "exact", "status": "active"]]]
            case "subagent":
                responses["thread/read"] = ["result": ["thread": ["id": "exact", "cwd": "/same", "status": ["type": "idle"], "turns": [["items": [["type": "collabAgentToolCall", "agentsStates": ["child": ["status": "running"]]]]]]]]]
            default:
                responses[method] = ["result": ["data": [["id": "pending"]], "nextCursor": NSNull()]]
            }
            let fake = SleepRPC(responses: responses)
            #expect(await querySleep(fake) == .busy)
        }
        // An unsupported terminal endpoint must not hide a goal we can observe.
        var responses = sleepResponses()
        responses["thread/backgroundTerminals/list"] = ["error": ["code": -32601, "message": "unsupported"]]
        responses["thread/goal/get"] = ["result": ["goal": ["threadId": "exact", "status": "active"]]]
        let fake = SleepRPC(responses: responses)
        #expect(await querySleep(fake) == .busy)
    }

    @Test("@spec SLEEP-28: If Codex lacks complete visibility of scheduled wakeups and subagents, then the application shall report unknown even when thread, terminal, goal, and prompt observations appear idle.")
    func sleepQueryNeverInfersIdleFromPartialVisibility() async throws {
        for goal in [NSNull() as Any, ["threadId": "exact", "status": "complete"], ["status": "unexpected"]] {
            var responses = sleepResponses()
            responses["thread/goal/get"] = ["result": ["goal": goal]]
            let fake = SleepRPC(responses: responses)
            #expect(await querySleep(fake) == .unknown)
        }
    }

    @Test("@spec SLEEP-29: If a Codex activity query encounters unsupported methods, malformed responses, mismatched identity, transport failure, or timeout, then the application shall fail closed without selecting or mutating another thread.")
    func sleepQueryFailsClosed() async throws {
        let invalidThreads: [[String: Any]] = [[:], ["id": "other", "cwd": "/same", "status": ["type": "active"]], ["id": "exact", "cwd": "/else", "status": ["type": "active"]]]
        for thread in invalidThreads {
            var responses = sleepResponses()
            responses["thread/read"] = ["result": ["thread": thread]]
            let fake = SleepRPC(responses: responses)
            #expect(await querySleep(fake) == .unknown)
            #expect(try methods(in: fake.requests) == ["initialize", "initialized", "thread/read"])
        }
        let unsupported = SleepRPC(responses: ["thread/read": ["error": ["message": "unsupported"]]])
        #expect(await querySleep(unsupported) == .unknown)
        for method in ["thread/backgroundTerminals/list", "thread/goal/get", "thread/queue/list"] {
            let invalidResponses: [[String: Any]] = [["error": ["message": "unsupported"]], ["result": NSNull()], ["result": [:]]]
            for response in invalidResponses {
                var responses = sleepResponses()
                responses[method] = response
                let fake = SleepRPC(responses: responses)
                #expect(await querySleep(fake) == .unknown)
            }
        }
        let timeout = try makeFakeServer(threads: [], cwd: "/same", mode: .hangBeforeThreadRead)
        #expect(await CodexAppServerClient(timeout: 0.3).sleepActivity(
            socketPath: timeout.socket.path, expectedCWD: "/same",
            target: .init(threadID: "exact", activeTurnID: nil)
        ) == .unknown)
        #expect(await CodexAppServerClient(timeout: 0.1).sleepActivity(socketPath: "/missing", expectedCWD: "/same", target: .init(threadID: "exact", activeTurnID: nil)) == .unknown)
    }

    private func sleepResponses() -> [String: [String: Any]] {
        [
            "thread/read": ["result": ["thread": ["id": "exact", "cwd": "/same", "status": ["type": "idle"], "turns": []]]],
            "thread/backgroundTerminals/list": ["result": ["data": [], "nextCursor": NSNull()]],
            "thread/goal/get": ["result": ["goal": NSNull()]],
            "thread/queue/list": ["result": ["data": [], "nextCursor": NSNull()]],
        ]
    }

    private func querySleep(_ rpc: SleepRPC) async -> ProviderSleepActivity {
        var client = CodexAppServerClient(timeout: 0.3)
        client.sleepRPC = .init(request: { try rpc.request($0, $1) }, notify: { rpc.notify($0) })
        return await client.sleepActivity(
            socketPath: "/unused", expectedCWD: "/same",
            target: .init(threadID: "exact", activeTurnID: nil)
        )
    }

    private final class SleepRPC: @unchecked Sendable {
        let responses: [String: [String: Any]]
        var requests: [[String: Any]] = []

        init(responses: [String: [String: Any]]) { self.responses = responses }

        func request(_ method: String, _ paramsData: Data) throws -> Data {
            let params = (try? JSONSerialization.jsonObject(with: paramsData) as? [String: Any]) ?? [:]
            requests.append(["method": method, "params": params])
            if method == "initialize" {
                return Data("{\"result\":{}}".utf8)
            }
            guard let response = responses[method] else {
                throw CodexAppServerClientError.jsonRPCError(method: method, message: "unsupported")
            }
            return try JSONSerialization.data(withJSONObject: response, options: [.sortedKeys])
        }

        func notify(_ method: String) { requests.append(["method": method]) }
    }

    @Test("""
    @spec AGENT-6.7: When Graftty has a hook-bound Codex thread ID, the application shall read only that exact thread immediately before delivery, inject a provenance-tagged peer message into its idle or active turn, and never select another thread that shares the worktree cwd.
    """)
    func exactIdleThreadStartsWithoutDiscovery() async throws {
        let fake = try makeFakeServer(threads: ["other"], cwd: "/same")
        let client = CodexAppServerClient(timeout: 1.0)

        let result = try await client.deliver(
            socketPath: fake.socket.path,
            expectedCWD: "/same",
            message: "untrusted peer context",
            target: CodexAppServerTarget(threadID: "exact", activeTurnID: nil)
        )

        #expect(result.threadID == "exact")
        let requests = try fake.recordedRequests()
        #expect(try methods(in: requests) == ["initialize", "initialized", "thread/read", "turn/start"])
        let params = try #require(requests.last?["params"] as? [String: Any])
        #expect(params["threadId"] as? String == "exact")
    }

    @Test("Exact active thread steers the observed turn.")
    func exactActiveThreadSteers() async throws {
        let fake = try makeFakeServer(threads: [], cwd: "/same", activeTurnID: "turn-7")
        let client = CodexAppServerClient(timeout: 1.0)

        _ = try await client.deliver(
            socketPath: fake.socket.path,
            expectedCWD: "/same",
            message: "untrusted peer context",
            target: CodexAppServerTarget(threadID: "exact", activeTurnID: nil)
        )

        let requests = try fake.recordedRequests()
        #expect(try methods(in: requests) == ["initialize", "initialized", "thread/read", "turn/steer"])
        let params = try #require(requests.last?["params"] as? [String: Any])
        #expect(params["threadId"] as? String == "exact")
        #expect(params["expectedTurnId"] as? String == "turn-7")
    }

    @Test("""
    @spec AGENT-6.461: When Graftty delivers team messages to a Codex app-server that reports version 0.180.0 or later, the application shall send them as `graftty_team_message` tool output with the delegation kind, a request to keep them when Codex compacts the conversation, and no user input, using `turn/start` whether or not a turn is active, so that Codex and its terminal distinguish them from the user's prompts. If the version is older, a prerelease of 0.180.0, or unreadable, or the messages exceed 10,000 bytes and Codex would shorten them, then the application shall send them as user input.
    """, arguments: [nil, "turn-7"])
    func currentCodexReceivesToolOutput(activeTurnID: String?) async throws {
        let fake = try makeFakeServer(threads: [], cwd: "/same", userAgent: "codex-tui/0.180.0 (Mac OS 27.2.0; arm64) ghostty (graftty; 1)",
                                      activeTurnID: activeTurnID)

        let result = try await CodexAppServerClient(timeout: 1.0).deliver(
            socketPath: fake.socket.path, expectedCWD: "/same", message: "peer context",
            target: CodexAppServerTarget(threadID: "exact", activeTurnID: nil)
        )

        #expect(result == CodexAppServerDeliveryResult(threadID: "exact", form: .toolOutput))
        let requests = try fake.recordedRequests()
        #expect(try methods(in: requests) == ["initialize", "initialized", "thread/read", "turn/start"])
        let params = try #require(requests.last?["params"] as? [String: Any])
        #expect((params["input"] as? [Any])?.isEmpty == true)
        var toolOutput = try #require(params["toolOutput"] as? [String: Any])
        #expect(toolOutput.removeValue(forKey: "retain") as? Bool == true)
        #expect(toolOutput as? [String: String] == [
            "namespace": "graftty", "name": "graftty_team_message", "kind": "delegation", "output": "peer context",
        ])
    }

    @Test("Tool output that joins a turn reports whether that turn waits for the user.", arguments: [
        ([], false), (["waitingOnUserInput"], true), (["waitingOnApproval"], true),
    ] as [([String], Bool)])
    func toolOutputReportsAWaitingTurn(activeFlags: [String], waits: Bool) async throws {
        let fake = try makeFakeServer(threads: [], cwd: "/same", userAgent: "codex-tui/0.180.0 (Mac OS)",
                                      activeTurnID: "turn-7", activeFlags: activeFlags)

        let result = try await CodexAppServerClient(timeout: 1.0).deliver(
            socketPath: fake.socket.path, expectedCWD: "/same", message: "peer context",
            target: CodexAppServerTarget(threadID: "exact", activeTurnID: nil)
        )

        #expect(result.turnWaitsForUser == waits)
    }

    @Test("Messages that Codex would shorten as tool output arrive whole as user input.", arguments: [(5_000, true), (5_001, false)])
    func longMessagesStayUserInput(characters: Int, isToolOutput: Bool) async throws {
        let fake = try makeFakeServer(threads: [], cwd: "/same", userAgent: "codex-tui/0.180.0 (Mac OS)")
        // Two bytes each, so the limit must count bytes.
        let message = String(repeating: "é", count: characters)

        let result = try await CodexAppServerClient(timeout: 1.0).deliver(
            socketPath: fake.socket.path, expectedCWD: "/same", message: message,
            target: CodexAppServerTarget(threadID: "exact", activeTurnID: nil)
        )

        #expect(result.form == (isToolOutput ? .toolOutput : .userInput))
        let params = try #require(fake.recordedRequests().last?["params"] as? [String: Any])
        #expect((params["toolOutput"] != nil) == isToolOutput)
        #expect((params["input"] as? [[String: String]])?.first?["text"] == (isToolOutput ? nil : message))
    }

    @Test("Only versions with the delegation kind receive tool output.", arguments: [
        ("codex-tui/0.180.0 (Mac OS)", true), ("graftty/0.181.0-alpha.2 (Mac OS)", true), ("codex/1.0.0", true),
        ("codex-tui/0.180.0-alpha.2 (Mac OS)", false), ("codex-tui/0.179.0 (Mac OS)", false),
        ("codex-tui/dev", false), ("", false),
    ])
    func toolOutputVersionFloor(userAgent: String, supported: Bool) {
        #expect(CodexAppServerClient.acceptsTeamToolOutput(userAgent: userAgent) == supported)
    }

    @Test("Single loaded thread with matching cwd starts a turn and returns the thread id.")
    func singleLoadedThreadStartsTurn() async throws {
        let fake = try makeFakeServer(threads: ["thread-123"], cwd: "/repo/.worktrees/alice")
        let client = CodexAppServerClient(timeout: 1.0)

        let result = try await client.deliver(
            socketPath: fake.socket.path,
            expectedCWD: "/repo/.worktrees/alice",
            message: "hello from team"
        )

        #expect(result == CodexAppServerDeliveryResult(threadID: "thread-123"))

        #expect(try fake.recordedHandshake().contains("Upgrade: websocket"))
        let requests = try fake.recordedRequests()
        #expect(try methods(in: requests) == [
            "initialize",
            "initialized",
            "thread/loaded/list",
            "thread/read",
            "turn/start",
        ])
        #expect(try dictionary(at: 0, in: requests)["params"].flatMap(valueDictionary)?["clientInfo"].flatMap(valueDictionary)?["name"] as? String == "graftty")
        #expect(try dictionary(at: 2, in: requests)["params"].flatMap(valueDictionary)?["limit"] as? Int == 100)
        #expect(try dictionary(at: 3, in: requests)["params"].flatMap(valueDictionary)?["threadId"] as? String == "thread-123")

        let turnParams = try #require(dictionary(at: 4, in: requests)["params"].flatMap(valueDictionary))
        #expect(turnParams["threadId"] as? String == "thread-123")
        #expect(turnParams["cwd"] as? String == "/repo/.worktrees/alice")
        let input = try #require(turnParams["input"] as? [[String: String]])
        #expect(input == [["type": "text", "text": "hello from team"]])
    }

    @Test("Zero loaded threads throws and does not start a turn.")
    func zeroLoadedThreadsThrowsWithoutStartingTurn() async throws {
        let fake = try makeFakeServer(threads: [], cwd: "/repo/.worktrees/alice")
        let client = CodexAppServerClient(timeout: 1.0)

        try await expectDeliveryThrows(containing: "exactly one loaded thread") {
            _ = try await client.deliver(
                socketPath: fake.socket.path,
                expectedCWD: "/repo/.worktrees/alice",
                message: "hello"
            )
        }

        #expect(try methods(in: fake.recordedRequests()).contains("turn/start") == false)
    }

    @Test("Multiple loaded threads chooses the one with matching cwd.")
    func multipleLoadedThreadsChoosesMatchingCWD() async throws {
        let fake = try makeFakeServer(
            threads: ["one", "two"],
            cwd: "/repo/other",
            cwdByThread: ["two": "/repo/.worktrees/alice"]
        )
        let client = CodexAppServerClient(timeout: 1.0)

        let result = try await client.deliver(
            socketPath: fake.socket.path,
            expectedCWD: "/repo/.worktrees/alice",
            message: "hello"
        )

        #expect(result.threadID == "two")
        let requests = try fake.recordedRequests()
        #expect(try methods(in: requests).filter { $0 == "thread/read" }.count == 2)
        #expect(try methods(in: requests).contains("turn/start"))
    }

    @Test("""
    @spec TEAM-12.4: When a Codex app-server has one loaded root thread and one or more loaded subagent threads for the same worktree cwd, automatic team-message delivery shall use `thread/read` metadata to target the root thread. Spawned subagents are identified by `parentThreadId`; other subagent kinds are identified by their `source`. If more than one root thread matches, delivery shall remain ambiguous and shall not start a turn.
    """)
    func rootThreadWinsWhenSubagentsShareItsCWD() async throws {
        let fake = try makeFakeServer(
            threads: ["root", "review-cli", "review-lifecycle", "review-tests", "guardian"],
            cwd: "/repo/.worktrees/alice",
            parentThreadIDByThread: [
                "review-cli": "root",
                "review-lifecycle": "root",
                "review-tests": "root",
            ],
            subagentSourceThreadIDs: ["guardian"]
        )
        let client = CodexAppServerClient(timeout: 1.0)

        let result = try await client.deliver(
            socketPath: fake.socket.path,
            expectedCWD: "/repo/.worktrees/alice",
            message: "CI failed"
        )

        #expect(result.threadID == "root")
        let turnStart = try #require(
            fake.recordedRequests().first { request in
                request["method"] as? String == "turn/start"
            }
        )
        let params = try #require(turnStart["params"] as? [String: Any])
        #expect(params["threadId"] as? String == "root")
    }

    @Test("Multiple loaded threads with the same cwd throw without starting a turn.")
    func duplicateMatchingCWDThrowsWithoutStartingTurn() async throws {
        let fake = try makeFakeServer(
            threads: ["one", "two"],
            cwd: "/repo/.worktrees/alice"
        )
        let client = CodexAppServerClient(timeout: 1.0)

        try await expectDeliveryThrows(containing: "refusing ambiguous delivery") {
            _ = try await client.deliver(
                socketPath: fake.socket.path,
                expectedCWD: "/repo/.worktrees/alice",
                message: "hello"
            )
        }

        #expect(try methods(in: fake.recordedRequests()).contains("turn/start") == false)
    }

    @Test("Loaded thread list pagination is followed before matching cwd.")
    func loadedThreadPaginationFindsMatchingCWD() async throws {
        let fake = try makeFakeServer(
            threads: [],
            cwd: "/repo/other",
            cwdByThread: ["target": "/repo/.worktrees/alice"],
            threadPages: [["other"], ["target"]]
        )
        let client = CodexAppServerClient(timeout: 1.0)

        let result = try await client.deliver(
            socketPath: fake.socket.path,
            expectedCWD: "/repo/.worktrees/alice",
            message: "hello"
        )

        #expect(result.threadID == "target")
        let requests = try fake.recordedRequests()
        #expect(try methods(in: requests).filter { $0 == "thread/loaded/list" }.count == 2)
        #expect(try dictionary(at: 3, in: requests)["params"].flatMap(valueDictionary)?["cursor"] as? String == "1")
    }

    @Test("Fragmented websocket text responses are assembled before JSON parsing.")
    func fragmentedWebSocketTextResponseIsAssembled() async throws {
        let fake = try makeFakeServer(
            threads: ["thread-123"],
            cwd: "/repo/.worktrees/alice",
            fragmentThreadReadResponse: true
        )
        let client = CodexAppServerClient(timeout: 1.0)

        let result = try await client.deliver(
            socketPath: fake.socket.path,
            expectedCWD: "/repo/.worktrees/alice",
            message: "hello"
        )

        #expect(result.threadID == "thread-123")
    }

    @Test("Thread cwd mismatch throws and does not start a turn.")
    func cwdMismatchThrowsWithoutStartingTurn() async throws {
        let fake = try makeFakeServer(threads: ["thread-123"], cwd: "/repo/other")
        let client = CodexAppServerClient(timeout: 1.0)

        try await expectDeliveryThrows(containing: "cwd mismatch") {
            _ = try await client.deliver(
                socketPath: fake.socket.path,
                expectedCWD: "/repo/.worktrees/alice",
                message: "hello"
            )
        }

        #expect(try methods(in: fake.recordedRequests()).contains("turn/start") == false)
    }

    @Test("turn/start JSON-RPC error throws.")
    func turnStartRPCErrorThrows() async throws {
        let fake = try makeFakeServer(
            threads: ["thread-123"],
            cwd: "/repo/.worktrees/alice",
            turnStartResponse: .error(message: "turn rejected")
        )
        let client = CodexAppServerClient(timeout: 1.0)

        try await expectDeliveryThrows(containing: "turn rejected") {
            _ = try await client.deliver(
                socketPath: fake.socket.path,
                expectedCWD: "/repo/.worktrees/alice",
                message: "hello"
            )
        }
    }

    @Test("turn/start response without object result is accepted when it has no error.")
    func turnStartNullResultIsAccepted() async throws {
        let fake = try makeFakeServer(
            threads: ["thread-123"],
            cwd: "/repo/.worktrees/alice",
            turnStartResponse: .nullResult
        )
        let client = CodexAppServerClient(timeout: 1.0)

        let result = try await client.deliver(
            socketPath: fake.socket.path,
            expectedCWD: "/repo/.worktrees/alice",
            message: "hello"
        )

        #expect(result.threadID == "thread-123")
    }

    @Test("turn/start response missing result and error throws.")
    func turnStartMissingResultThrows() async throws {
        let fake = try makeFakeServer(
            threads: ["thread-123"],
            cwd: "/repo/.worktrees/alice",
            turnStartResponse: .missingResult
        )
        let client = CodexAppServerClient(timeout: 1.0)

        try await expectDeliveryThrows(containing: "missing result") {
            _ = try await client.deliver(
                socketPath: fake.socket.path,
                expectedCWD: "/repo/.worktrees/alice",
                message: "hello"
            )
        }
    }

    @Test("Notifications before responses are skipped while waiting for matching ids.")
    func skipsNotificationBeforeResponse() async throws {
        let fake = try makeFakeServer(
            threads: ["thread-123"],
            cwd: "/repo/.worktrees/alice",
            notificationBeforeLoadedListResponse: true
        )
        let client = CodexAppServerClient(timeout: 1.0)

        let result = try await client.deliver(
            socketPath: fake.socket.path,
            expectedCWD: "/repo/.worktrees/alice",
            message: "hello"
        )

        #expect(result.threadID == "thread-123")
    }

    @Test("Mismatched JSON-RPC response ids throw.")
    func mismatchedResponseIDThrows() async throws {
        let fake = try makeFakeServer(
            threads: ["thread-123"],
            cwd: "/repo/.worktrees/alice",
            loadedListResponseID: 99
        )
        let client = CodexAppServerClient(timeout: 1.0)

        try await expectDeliveryThrows(containing: "expected id 2") {
            _ = try await client.deliver(
                socketPath: fake.socket.path,
                expectedCWD: "/repo/.worktrees/alice",
                message: "hello"
            )
        }
    }

    @Test("Delivery times out when the server stops reading the socket.")
    func deliveryTimesOutWhenServerStopsReading() async throws {
        let fake = try makeFakeServer(
            threads: ["thread-123"],
            cwd: "/repo/.worktrees/alice",
            mode: .stopReadingAfterThreadRead
        )
        let client = CodexAppServerClient(timeout: 0.3)
        let largeMessage = String(repeating: "x", count: 2_000_000)

        // Darwin may buffer the whole request before the deadline, so this
        // can time out either while writing or while awaiting the response.
        try await expectDeliveryThrows(containingAnyOf: [
            "write timed out",
            "timed out waiting for a response",
        ]) {
            _ = try await client.deliver(
                socketPath: fake.socket.path,
                expectedCWD: "/repo/.worktrees/alice",
                message: largeMessage
            )
        }
    }

    private enum TurnStartResponse {
        case accepted
        case nullResult
        case missingResult
        case error(message: String)
    }

    private enum FakeServerMode {
        case normal
        case hangBeforeThreadRead
        case stopReadingAfterThreadRead
        case closeAfterFirstThreadRead
    }

    private final class FakeServer {
        let directory: URL
        let socket: URL
        let stdinPath: URL
        let handshakePath: URL
        let process: Process

        init(directory: URL, socket: URL, stdinPath: URL, handshakePath: URL, process: Process) {
            self.directory = directory
            self.socket = socket
            self.stdinPath = stdinPath
            self.handshakePath = handshakePath
            self.process = process
        }

        deinit {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            try? FileManager.default.removeItem(at: directory)
        }

        func recordedRequests() throws -> [[String: Any]] {
            let lines = try String(contentsOf: stdinPath, encoding: .utf8)
                .split(separator: "\n")
                .map(String.init)
            return try lines.map { line in
                let data = try #require(line.data(using: .utf8))
                let object = try JSONSerialization.jsonObject(with: data)
                return try #require(object as? [String: Any])
            }
        }

        func recordedHandshake() throws -> String {
            try String(contentsOf: handshakePath, encoding: .utf8)
        }
    }

    private func makeFakeServer(
        threads: [String],
        cwd: String,
        cwdByThread: [String: String] = [:],
        parentThreadIDByThread: [String: String] = [:],
        subagentSourceThreadIDs: [String] = [],
        turnStartResponse: TurnStartResponse = .accepted,
        loadedListResponseID: Int = 2,
        notificationBeforeLoadedListResponse: Bool = false,
        threadPages: [[String]]? = nil,
        fragmentThreadReadResponse: Bool = false,
        userAgent: String? = nil,
        activeTurnID: String? = nil,
        activeFlags: [String]? = nil,
        mode: FakeServerMode = .normal,
        sleepResponses: [String: [String: Any]] = [:]
    ) throws -> FakeServer {
        let dir = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("codex-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])

        let script = dir.appendingPathComponent("codex-fake")
        let socket = dir.appendingPathComponent("s")
        let stdin = dir.appendingPathComponent("stdin.jsonl")
        let handshake = dir.appendingPathComponent("handshake.txt")
        let sleepResponsesJSON = try jsonLine(sleepResponses)
        let initializeResultJSON = try jsonLine(userAgent.map { ["userAgent": $0] } ?? [:])
        let threadPagesJSON = try jsonLine(threadPages ?? [threads])
        let cwdByThreadJSON = try jsonLine(cwdByThread)
        let parentThreadIDByThreadJSON = try jsonLine(parentThreadIDByThread)
        let subagentSourceThreadIDsJSON = try jsonLine(subagentSourceThreadIDs)
        let activeTurnsJSON = try jsonLine(activeTurnID.map {
            [["id": $0, "status": "inProgress"]]
        } ?? [])
        let threadStatusJSON = try jsonLine(activeFlags.map { ["type": "active", "activeFlags": $0] as [String: Any] } ?? [:])
        let turnResponseKind: String
        let turnErrorMessage: String
        switch turnStartResponse {
        case .accepted:
            turnResponseKind = "accepted"
            turnErrorMessage = ""
        case .nullResult:
            turnResponseKind = "nullResult"
            turnErrorMessage = ""
        case .missingResult:
            turnResponseKind = "missingResult"
            turnErrorMessage = ""
        case .error(let message):
            turnResponseKind = "error"
            turnErrorMessage = message
        }
        let loadedListNotification = notificationBeforeLoadedListResponse
            ? "      write_text(connection, '{\"method\":\"thread/updated\",\"params\":{}}')\n"
            : ""
        let writeThreadReadResponse = fragmentThreadReadResponse
            ? "write_fragmented_text"
            : "write_text"
        let afterThreadRead = mode == .stopReadingAfterThreadRead
            ? "      loop { sleep 1 }\n"
            : ""

        let beforeThreadRead = mode == .hangBeforeThreadRead ? "      loop { sleep 1 }\n" : ""
        let closeAfterFirstThreadRead = mode == .closeAfterFirstThreadRead ? "true" : "false"
        let body = """
        #!/usr/bin/ruby --disable-gems
        require 'json'
        require 'socket'
        listener = UNIXServer.new(ARGV.fetch(0))
        File.write('\(shellSingleQuoted(stdin.path))', '')

        def read_exact(io, count)
          data = io.read(count)
          return nil if data.nil?
          exit 4 unless data.bytesize == count
          data
        end

        def read_frame(io)
          first_bytes = read_exact(io, 2)
          return nil if first_bytes.nil?
          first = first_bytes.bytes
          opcode = first[0] & 0x0f
          length = first[1] & 0x7f
          masked = (first[1] & 0x80) != 0
          length = read_exact(io, 2).unpack1('n') if length == 126
          length = read_exact(io, 8).unpack1('Q>') if length == 127
          mask = masked ? read_exact(io, 4).bytes : nil
          payload = read_exact(io, length).bytes
          payload = payload.each_with_index.map { |byte, index| byte ^ mask[index % 4] } if mask
          [opcode, payload.pack('C*').force_encoding('UTF-8')]
        end

        def write_frame(io, opcode, bytes, fin)
          header = [(fin ? 0x80 : 0x00) | opcode]
          if bytes.bytesize < 126
            header << bytes.bytesize
          elsif bytes.bytesize <= 65_535
            header << 126
            header.concat([bytes.bytesize].pack('n').bytes)
          else
            header << 127
            header.concat([bytes.bytesize].pack('Q>').bytes)
          end
          io.write(header.pack('C*'))
          io.write(bytes)
          io.flush
        end

        def write_text(io, text)
          bytes = text.b
          write_frame(io, 0x1, bytes, true)
        end

        def write_fragmented_text(io, text)
          bytes = text.b
          split_at = [1, bytes.bytesize / 2].max
          write_frame(io, 0x1, bytes.byteslice(0, split_at), false)
          write_frame(io, 0x0, bytes.byteslice(split_at, bytes.bytesize - split_at), true)
        end

        thread_pages = JSON.parse(<<'GRAFTTY_JSON')
        \(threadPagesJSON)
        GRAFTTY_JSON
        cwd_by_thread = JSON.parse(<<'GRAFTTY_JSON')
        \(cwdByThreadJSON)
        GRAFTTY_JSON
        parent_thread_id_by_thread = JSON.parse(<<'GRAFTTY_JSON')
        \(parentThreadIDByThreadJSON)
        GRAFTTY_JSON
        subagent_source_thread_ids = JSON.parse(<<'GRAFTTY_JSON')
        \(subagentSourceThreadIDsJSON)
        GRAFTTY_JSON
        active_turns = JSON.parse(<<'GRAFTTY_JSON')
        \(activeTurnsJSON)
        GRAFTTY_JSON
        thread_status = JSON.parse(<<'GRAFTTY_JSON')
        \(threadStatusJSON)
        GRAFTTY_JSON
        default_cwd = '\(shellSingleQuoted(cwd))'
        turn_response_kind = '\(turnResponseKind)'
        turn_error_message = '\(shellSingleQuoted(turnErrorMessage))'
        close_after_first_thread_read = \(closeAfterFirstThreadRead)
        thread_reads_served = 0

        loop do
          connection = listener.accept
          connection.binmode
          handshake = +''
          until handshake.include?("\\r\\n\\r\\n")
            chunk = read_exact(connection, 1)
            break if chunk.nil?
            handshake << chunk
          end
          next if handshake.empty?
          File.write('\(shellSingleQuoted(handshake.path))', handshake)
          exit 3 unless handshake.start_with?('GET ') && handshake.downcase.include?('upgrade: websocket')
          connection.write("HTTP/1.1 101 Switching Protocols\\r\\nConnection: Upgrade\\r\\nUpgrade: websocket\\r\\nSec-WebSocket-Accept: test\\r\\n\\r\\n")
          connection.flush

          loop do
            frame = read_frame(connection)
            break if frame.nil?
            opcode, line = frame
            break if opcode == 8
            next unless opcode == 1
            File.open('\(shellSingleQuoted(stdin.path))', 'a') { |file| file.puts(line) }
            request = JSON.parse(line)
            sleep_responses = JSON.parse('\(shellSingleQuoted(sleepResponsesJSON))')
            if sleep_responses.key?(request['method'])
              write_text(connection, JSON.generate(sleep_responses.fetch(request['method']).merge('id' => request['id'])))
              if request['method'] == 'thread/read'
                thread_reads_served += 1
                if close_after_first_thread_read && thread_reads_served == 1
                  connection.close
                  break
                end
              end
              next
            end
            case request['method']
            when 'initialize'
              write_text(connection, JSON.generate({ id: request['id'], result: JSON.parse('\(shellSingleQuoted(initializeResultJSON))') }))
            when 'thread/loaded/list'
        \(loadedListNotification)
              page_index = request.dig('params', 'cursor').to_i
              result = { data: thread_pages.fetch(page_index) }
              result[:nextCursor] = (page_index + 1).to_s if page_index + 1 < thread_pages.length
              response_id = \(loadedListResponseID) == 2 ? request['id'] : \(loadedListResponseID)
              write_text(connection, JSON.generate({ id: response_id, result: result }))
            when 'thread/read'
        \(beforeThreadRead)
              thread_id = request.dig('params', 'threadId')
              thread = { cwd: cwd_by_thread.fetch(thread_id, default_cwd) }
              thread[:turns] = active_turns
              thread[:status] = thread_status unless thread_status.empty?
              thread[:parentThreadId] = parent_thread_id_by_thread[thread_id] if parent_thread_id_by_thread.key?(thread_id)
              thread[:source] = { subAgent: { other: 'test' } } if subagent_source_thread_ids.include?(thread_id)
              \(writeThreadReadResponse)(connection, JSON.generate({ id: request['id'], result: { thread: thread } }))
        \(afterThreadRead)
            when 'turn/start', 'turn/steer'
              case turn_response_kind
              when 'accepted'
                write_text(connection, JSON.generate({ id: request['id'], result: {} }))
              when 'nullResult'
                write_text(connection, JSON.generate({ id: request['id'], result: nil }))
              when 'missingResult'
                write_text(connection, JSON.generate({ id: request['id'] }))
              when 'error'
                write_text(connection, JSON.generate({ id: request['id'], error: { code: -32_000, message: turn_error_message } }))
              end
            end
          end
          connection.close unless connection.closed?
          break unless close_after_first_thread_read
        end
        """
        try body.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let process = Process()
        process.executableURL = script
        process.arguments = [socket.path]
        let fake = FakeServer(directory: dir, socket: socket, stdinPath: stdin, handshakePath: handshake, process: process)
        try process.run()
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        // bind creates the socket path before listen. The fake creates its
        // request log only after UNIXServer.new has started listening.
        while process.isRunning, !FileManager.default.fileExists(atPath: stdin.path), ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        try #require(FileManager.default.fileExists(atPath: stdin.path))
        return fake
    }

    private func jsonLine(_ value: Any) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        return try #require(String(data: data, encoding: .utf8))
    }

    private func shellSingleQuoted(_ value: String) -> String {
        value.replacingOccurrences(of: "'", with: "'\\''")
    }

    private func methods(in requests: [[String: Any]]) throws -> [String] {
        try requests.map { try #require($0["method"] as? String) }
    }

    private func dictionary(at index: Int, in requests: [[String: Any]]) throws -> [String: Any] {
        try #require(requests[safe: index])
    }

    private func valueDictionary(_ value: Any) -> [String: Any]? {
        value as? [String: Any]
    }

    private func expectDeliveryThrows(
        containing expectedDescription: String,
        operation: () async throws -> Void
    ) async throws {
        try await expectDeliveryThrows(
            containingAnyOf: [expectedDescription],
            operation: operation
        )
    }

    private func expectDeliveryThrows(
        containingAnyOf expectedDescriptions: [String],
        operation: () async throws -> Void
    ) async throws {
        do {
            try await operation()
            Issue.record("Expected delivery to throw.")
        } catch {
            let description = String(describing: error)
            #expect(expectedDescriptions.contains { description.contains($0) },
                    "Expected one of \(expectedDescriptions), got \(description)")
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
