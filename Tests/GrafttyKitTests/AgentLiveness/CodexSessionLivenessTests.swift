import Foundation
import Testing
@testable import GrafttyKit

@Suite("@spec AGENT-2.10: While a registered Codex session has a live app-server and an observed active thread, the application shall include its pane in sidebar working activity even when provider hooks are absent, and shall discard polled activity when the provider no longer confirms it.")
struct CodexSessionLivenessTests {
    actor Client: CodexAppServerClienting {
        var queried: [String] = []
        private var concurrent = 0
        private(set) var peak = 0
        func turnLiveness(binaryPath: String, socketPath: String, expectedCWD: String,
                          target: CodexAppServerTarget) async -> AgentLiveness? {
            queried.append(target.threadID)
            concurrent += 1
            peak = max(peak, concurrent)
            defer { concurrent -= 1 }
            await Task.yield()
            if target.threadID == "missing" { return nil }
            return target.threadID == "busy" ? .busy : .idle
        }
        func deliver(binaryPath: String, socketPath: String, expectedCWD: String,
                     message: String) async throws -> CodexAppServerDeliveryResult {
            Issue.record("Liveness polling must only read provider state")
            throw CancellationError()
        }
    }

    private func record(_ thread: String?, pane: String, start: Int64? = 100) -> CodexAppServerSessionRecord {
        .init(teamID: "/repo", worktree: "/repo/task", paneSessionName: pane,
              socketPath: "/socket", realBinaryPath: "/codex", appServerPID: 1,
              appServerProcessStartTimeMicroseconds: start, registeredAt: Date(), threadID: thread)
    }

    @Test("@spec PERF-1.41: When several pane records describe the same live provider thread, the application shall query its activity once per sweep.")
    func sharesLookup() async {
        let client = Client()
        let states = await CodexSessionLiveness.poll(records: [record("busy", pane: "a"), record("busy", pane: "b")],
                                                     client: client, processStartTime: { _ in 100 })
        #expect(states.count == 2)
        #expect(await client.queried.count == 1)
    }

    @Test("@spec PERF-1.51: When Codex cannot confirm a registered thread, the Mac shall back off probes for that thread while continuing to check other live threads.")
    func backsOffOnlyFailedThreads() async {
        let client = Client()
        let monitor = CodexSessionLiveness()
        let records = [record("missing", pane: "missing"), record("busy", pane: "live")]
        let start = ContinuousClock.now
        for delta in [0, 2, 5] {
            let now = start.advanced(by: .seconds(delta))
            let states = await monitor.sample(records: records, client: client, processStartTime: { _ in 100 }, now: { now })
            #expect(states == ["live": ["codex:busy": .busy]])
        }
        #expect(await client.queried.filter { $0 == "busy" }.count == 3)
        #expect(await client.queried.filter { $0 == "missing" }.count == 2)
    }

    @Test func boundsConcurrentActivityChecks() async {
        let client = Client()
        let records = (0..<20).map { record("t\($0)", pane: "p\($0)") }
        let result = await CodexSessionLiveness.poll(records: records, client: client, processStartTime: { _ in 100 })
        #expect(result.count == 20)
        #expect(await client.peak <= 4)
    }

    @Test func queriesOnlyLiveBoundSessions() async {
        let client = Client()
        let records = [record("busy", pane: "active"), record("idle", pane: "idle"),
                       record("busy", pane: "reused-pid", start: 99),
                       record("busy", pane: "unverified", start: nil),
                       record(nil, pane: "unbound")]
        let result = await CodexSessionLiveness.poll(records: records, client: client,
                                                    processStartTime: { _ in 100 })
        #expect(result == ["active": ["codex:busy": .busy], "idle": ["codex:idle": .idle]])
        #expect(Set(await client.queried) == ["busy", "idle"])
        #expect(await CodexSessionLiveness.poll(records: records, client: client,
                                              processStartTime: { _ in nil }).isEmpty)
    }
}
