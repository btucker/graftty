import Dispatch
import Foundation
import Testing
@testable import GrafttyKit

@Suite("CodexAppServerActivity")
struct CodexAppServerActivityTests {
    @Test("@spec PERF-1.81: When CodexAppServerClient queries sleep activity for an active thread, the application shall query thread/read with includeTurns set to false first and return busy without downloading full turns, falling back to includeTurns set to true only when lightweight checks do not establish activity.")
    func sleepActivityFastPathSkipsTurnsWhenActiveAndFallsBackOnlyWhenNeeded() async throws {
        // 1. Active thread: single thread/read with includeTurns == false, returns .busy immediately.
        let activeRPC = RecordingRPC { method, _ in
            switch method {
            case "initialize":
                return #"{"result":{}}"#
            case "thread/read":
                return #"{"result":{"thread":{"id":"exact","cwd":"/same","status":{"type":"active","activeFlags":[]}}}}"#
            default:
                Issue.record("Unexpected RPC \(method) after active fast-path")
                return #"{"result":{}}"#
            }
        }
        var activeClient = CodexAppServerClient(timeout: 1)
        activeClient.sleepRPC = .init(
            request: { try activeRPC.request($0, $1) },
            notify: { activeRPC.notify($0) }
        )
        #expect(await activeClient.sleepActivity(
            socketPath: "/unused-active",
            expectedCWD: "/same",
            target: .init(threadID: "exact", activeTurnID: nil)
        ) == .busy)
        let activeCalls = activeRPC.snapshot()
        #expect(activeCalls.map(\.method) == ["initialize", "initialized", "thread/read"])
        #expect(activeCalls[2].includeTurns == false)

        // 2. Idle thread with busy background terminal: returns .busy without requesting includeTurns == true.
        let terminalRPC = RecordingRPC { method, includeTurns in
            switch method {
            case "initialize":
                return #"{"result":{}}"#
            case "thread/read":
                if includeTurns == true {
                    Issue.record("Should not request includeTurns: true when background terminal already proves busy")
                }
                return #"{"result":{"thread":{"id":"exact","cwd":"/same","status":{"type":"idle"},"turns":[]}}}"#
            case "thread/backgroundTerminals/list":
                return #"{"result":{"data":[{"id":"term-1"}]}}"#
            default:
                return #"{"result":{}}"#
            }
        }
        var terminalClient = CodexAppServerClient(timeout: 1)
        terminalClient.sleepRPC = .init(
            request: { try terminalRPC.request($0, $1) },
            notify: { terminalRPC.notify($0) }
        )
        #expect(await terminalClient.sleepActivity(
            socketPath: "/unused-terminal",
            expectedCWD: "/same",
            target: .init(threadID: "exact", activeTurnID: nil)
        ) == .busy)
        let terminalCalls = terminalRPC.snapshot()
        #expect(terminalCalls.map(\.method) == ["initialize", "initialized", "thread/read", "thread/backgroundTerminals/list"])
        #expect(terminalCalls[2].includeTurns == false)

        // 3. Idle thread with empty lightweight endpoints and a pendingInit child agent:
        //    falls back to includeTurns == true and detects child-agent work while skipping large unused fields.
        let bigBlob = String(repeating: "a", count: 4096)
        let bigText = String(repeating: "x", count: 8192)
        let childRPC = RecordingRPC { method, includeTurns in
            switch method {
            case "initialize":
                return #"{"result":{}}"#
            case "thread/read":
                if includeTurns == false {
                    return """
                    {"result":{"thread":{"id":"exact","cwd":"/same","status":{"type":"idle"},"turns":[],"unusedMetadata":{"nested":[1,2,3],"blob":"\(bigBlob)"}}}}
                    """
                }
                return """
                {"result":{"thread":{"id":"exact","cwd":"/same","status":{"type":"idle"},"turns":[{"id":"turn-1","status":"completed","items":[{"type":"agentMessage","text":"\(bigText)"},{"type":"collabAgentToolCall","agentsStates":{"child-done":{"status":"completed"},"child-malformed":"ignored","child-init":{"status":"pendingInit"}}}]}]}}}
                """
            case "thread/backgroundTerminals/list", "thread/queue/list":
                return #"{"result":{"data":[]}}"#
            case "thread/goal/get":
                return #"{"result":{"goal":null}}"#
            default:
                return #"{"result":{}}"#
            }
        }
        var childClient = CodexAppServerClient(timeout: 1)
        childClient.sleepRPC = .init(
            request: { try childRPC.request($0, $1) },
            notify: { childRPC.notify($0) }
        )
        #expect(await childClient.sleepActivity(
            socketPath: "/unused-child",
            expectedCWD: "/same",
            target: .init(threadID: "exact", activeTurnID: nil)
        ) == .busy)
        let childCalls = childRPC.snapshot()
        let threadReads = childCalls.filter { $0.method == "thread/read" }
        try #require(threadReads.count == 2)
        #expect(threadReads[0].includeTurns == false)
        #expect(threadReads[1].includeTurns == true)
    }

    @Test("@spec PERF-1.82: When concurrent Codex activity queries target the same socket path, expected cwd, thread ID, and turn scope, the application shall coalesce them into a single in-flight RPC exchange while keeping distinct targets and scopes isolated.")
    func coalescesConcurrentQueriesPerKeyAndIsolatesDistinctScopes() async throws {
        let (enteredStream, enteredContinuation) = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let counter = CallCounter()
        let rpc = RecordingRPC { method, _ in
            if method == "initialize" {
                return #"{"result":{}}"#
            }
            if method == "thread/read" {
                let n = counter.increment()
                if n == 1 {
                    enteredContinuation.yield()
                    _ = release.wait(timeout: .now() + 2)
                }
                return #"{"result":{"thread":{"id":"exact","cwd":"/same","status":{"type":"active","activeFlags":["waitingOnApproval"]}}}}"#
            }
            return #"{"result":{}}"#
        }
        var mutableClient = CodexAppServerClient(timeout: 2)
        mutableClient.sleepRPC = .init(
            request: { try rpc.request($0, $1) },
            notify: { rpc.notify($0) }
        )
        let client = mutableClient

        // Launch 6 concurrent turnLiveness queries for the exact same key.
        let target = CodexAppServerTarget(threadID: "exact", activeTurnID: nil)
        async let results: [AgentLiveness?] = withTaskGroup(of: AgentLiveness?.self) { group in
            for _ in 0..<6 {
                group.addTask {
                    await client.turnLiveness(socketPath: "/sock-a", expectedCWD: "/same", target: target)
                }
            }
            var collected: [AgentLiveness?] = []
            for await value in group { collected.append(value) }
            return collected
        }

        // Wait until the single in-flight request is inside thread/read, then let
        // sibling tasks join before releasing the gate.
        var iterator = enteredStream.makeAsyncIterator()
        #expect(await iterator.next() != nil)
        try await Task.sleep(for: .milliseconds(50))
        release.signal()

        let resolved = await results
        #expect(resolved == Array(repeating: .idle, count: 6))
        #expect(counter.value == 1)

        // Distinct scope (sleepActivity vs turnLiveness) and distinct expectedCWD
        // must remain isolated: activeFlags waitingOnApproval is .idle for turnLiveness
        // but .busy for sleepActivity, and mismatched CWD is .unknown.
        let sleepResult = await client.sleepActivity(socketPath: "/sock-a", expectedCWD: "/same", target: target)
        let wrongCWDResult = await client.turnLiveness(socketPath: "/sock-a", expectedCWD: "/other", target: target)
        #expect(sleepResult == .busy)
        #expect(wrongCWDResult == nil)
        #expect(counter.value == 3)
    }

    private func prompts(loaded: [String], statuses: [String: String], listError: Bool = false) async -> CodexPromptReading {
        let rpc = RecordingRPC { _, _ in #"{"result":{}}"# }
        var client = CodexAppServerClient(timeout: 1)
        client.sleepRPC = .init(request: { method, params in
            switch method {
            case "thread/loaded/list" where listError:
                throw CodexAppServerClientError.jsonRPCError(method: method, message: "unsupported")
            case "thread/loaded/list":
                let data = try JSONEncoder().encode(loaded)
                return Data(#"{"result":{"data":\#(String(decoding: data, as: UTF8.self)),"nextCursor":null}}"#.utf8)
            case "thread/read":
                let id = try #require((JSONSerialization.jsonObject(with: params) as? [String: Any])?["threadId"] as? String)
                guard let status = statuses[id] else {
                    throw CodexAppServerClientError.jsonRPCError(method: method, message: "thread not loaded")
                }
                return Data(#"{"result":{"thread":{"id":"\#(id)","cwd":"/any","status":\#(status)}}}"#.utf8)
            default:
                return try rpc.request(method, params)
            }
        }, notify: { rpc.notify($0) })
        return await client.prompts(socketPath: "/unused")
    }

    @Test func promptsNameEveryLoadedConversationThatWaits() async {
        let reading = await prompts(loaded: ["main", "child", "asks", "busy", "title"], statuses: [
            "main": #"{"type":"idle"}"#,
            "child": #"{"type":"active","activeFlags":["waitingOnApproval"]}"#,
            "asks": #"{"type":"active","activeFlags":["waitingOnUserInput"]}"#,
            "busy": #"{"type":"active","activeFlags":[]}"#,
            "title": #"{"type":"notLoaded"}"#,
        ])
        #expect(reading == CodexPromptReading(waiting: [
            .init(threadID: "child", reason: .permission), .init(threadID: "asks", reason: .question),
        ], isComplete: true))
    }

    @Test(arguments: [
        #"{"type":"active"}"#, #"{"type":"active","activeFlags":["waitingOnSomethingNew"]}"#, #"{"type":"paused"}"#, "{}", nil,
    ])
    func unknownStateMakesTheReadingIncomplete(status: String?) async {
        let reading = await prompts(loaded: ["odd", "main"], statuses: [
            "odd": status, "main": #"{"type":"active","activeFlags":["waitingOnApproval"]}"#,
        ].compactMapValues { $0 })
        #expect(reading == CodexPromptReading(waiting: [.init(threadID: "main", reason: .permission)], isComplete: false))
    }

    @Test func unsupportedListingIsIncomplete() async {
        #expect(await prompts(loaded: [], statuses: [:], listError: true) == CodexPromptReading())
        #expect(await prompts(loaded: [], statuses: [:]) == CodexPromptReading(isComplete: true))
    }

    private struct RecordedCall: Sendable {
        let method: String
        let includeTurns: Bool?
    }

    private struct ThreadReadParamsProbe: Decodable {
        let includeTurns: Bool?
    }

    private final class CallCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        @discardableResult
        func increment() -> Int {
            lock.withLock {
                count += 1
                return count
            }
        }

        var value: Int {
            lock.withLock { count }
        }
    }

    private final class RecordingRPC: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [RecordedCall] = []
        private let handler: @Sendable (String, Bool?) throws -> String

        init(handler: @escaping @Sendable (String, Bool?) throws -> String) {
            self.handler = handler
        }

        func request(_ method: String, _ paramsData: Data) throws -> Data {
            let includeTurns = (try? JSONDecoder().decode(ThreadReadParamsProbe.self, from: paramsData))?.includeTurns
            lock.withLock { calls.append(RecordedCall(method: method, includeTurns: includeTurns)) }
            let json = try handler(method, includeTurns)
            return Data(json.utf8)
        }

        func notify(_ method: String) {
            lock.withLock { calls.append(RecordedCall(method: method, includeTurns: nil)) }
        }

        func snapshot() -> [RecordedCall] {
            lock.withLock { calls }
        }
    }
}
