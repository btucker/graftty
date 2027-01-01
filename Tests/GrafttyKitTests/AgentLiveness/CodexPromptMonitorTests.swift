import Foundation
import Testing
@testable import GrafttyKit

@MainActor
@Suite("Codex prompts are read from each pane's app server", .timeLimit(.minutes(1)))
struct CodexPromptMonitorTests {
    private actor Client: CodexAppServerClienting {
        private var readings: [String: CodexPromptReading] = [:]
        private(set) var reads = 0
        private var gate: (socket: String, entered: AsyncStream<Void>.Continuation, release: AsyncStream<Void>)?

        func set(_ reading: CodexPromptReading, socket: String = "/socket") { readings[socket] = reading }
        func prompts(socketPath: String) async -> CodexPromptReading {
            reads += 1
            let reading = readings[socketPath] ?? CodexPromptReading()
            if let gate, gate.socket == socketPath {
                self.gate = nil
                gate.entered.finish()
                for await _ in gate.release { break }
            }
            return reading
        }
        func holdNextRead(of socket: String = "/socket", until release: AsyncStream<Void>,
                          entered: AsyncStream<Void>.Continuation) {
            gate = (socket, entered, release)
        }
        func deliver(socketPath: String, expectedCWD: String, message: String) async throws -> CodexAppServerDeliveryResult {
            Issue.record("Reading prompts must not change a conversation")
            throw CancellationError()
        }
    }

    private final class Processes: @unchecked Sendable {
        private let lock = NSLock()
        private var start: Int64? = 100
        func startTime(of pid: Int32) -> Int64? { lock.withLock { start } }
        func set(_ value: Int64?) { lock.withLock { start = value } }
    }

    @MainActor
    private final class Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-prompts-\(UUID().uuidString)")
        let storage: CodexAppServerSessionStorage
        let client = Client()
        let processes = Processes()
        let monitor: CodexPromptMonitor
        var sweeps: [CodexPromptSweep] = []

        init() {
            storage = CodexAppServerSessionStorage(rootDirectory: root)
            let table = processes
            monitor = CodexPromptMonitor(storage: storage, pollClient: client, sendClient: client,
                                         startTime: { table.startTime(of: $0) })
            monitor.onSweep = { [weak self] in self?.sweeps.append($0) }
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func record(threadID: String? = "main", pane: String = "pane", worktree: String = "/repo", socket: String = "/socket",
                    registeredAt: Date = Date()) -> CodexAppServerSessionRecord {
            .init(teamID: "/repo", worktree: worktree, paneSessionName: pane, socketPath: socket, realBinaryPath: "/codex",
                  appServerPID: 1, appServerProcessStartTimeMicroseconds: 100, registeredAt: registeredAt, agentID: "agent",
                  threadID: threadID)
        }

        /// Starts `read` and returns once it is waiting on `socket`, with a call that lets it finish.
        func hold(_ socket: String, during read: @escaping @MainActor (CodexPromptMonitor) async -> Void) async
            -> @MainActor () async -> Void {
            let (release, releaser) = AsyncStream<Void>.makeStream()
            let (reading, entered) = AsyncStream<Void>.makeStream()
            await client.holdNextRead(of: socket, until: release, entered: entered)
            let task = Task { [monitor] in
                await read(monitor)
                entered.finish()
            }
            for await _ in reading {}
            return {
                releaser.yield()
                await task.value
            }
        }
    }

    private let waiting = CodexPromptReading(waiting: [.init(threadID: "main", reason: .permission)], isComplete: true)

    @Test(arguments: ["main", nil])
    func pollReportsEachLivePane(threadID: String?) async throws {
        let fixture = Fixture()
        try fixture.storage.write(fixture.record(threadID: threadID))
        await fixture.client.set(waiting)
        _ = await fixture.monitor.poll()
        #expect(fixture.sweeps.last?.livePanes == ["pane"])
        let panes = fixture.sweeps.flatMap(\.panes)
        #expect(panes.map(\.reading) == [waiting])
        #expect(panes.map(\.threadID) == [threadID])
    }

    @Test("@spec AGENT-3.80: When text is about to be typed for the user into a pane with a running Codex app server, the application shall first read that server's prompts again, and shall not type while the reading is incomplete.")
    func refreshNeedsACompleteReading() async throws {
        let fixture = Fixture()
        #expect(await fixture.monitor.refresh("pane"))
        #expect(await fixture.client.reads == 0)

        try fixture.storage.write(fixture.record())
        #expect(await !fixture.monitor.refresh("pane"))
        #expect(await fixture.monitor.refresh("other"))

        await fixture.client.set(waiting)
        #expect(await fixture.monitor.refresh("pane"))
        #expect(fixture.sweeps.last?.panes.map(\.reading) == [waiting])
        #expect(fixture.sweeps.last?.livePanes == nil)

        fixture.processes.set(nil)
        #expect(await fixture.monitor.refresh("pane"))
    }

    @Test func serverStaysLiveWhileItsRecordCannotBeRead() async throws {
        let fixture = Fixture()
        try fixture.storage.write(fixture.record())
        await fixture.client.set(waiting)
        _ = await fixture.monitor.poll()
        try FileManager.default.removeItem(at: fixture.root)
        _ = await fixture.monitor.poll()
        #expect(fixture.sweeps.last?.livePanes == ["pane"])
        #expect(await !fixture.monitor.refresh("pane"))
        fixture.processes.set(nil)
        _ = await fixture.monitor.poll()
        #expect(fixture.sweeps.last?.livePanes == [])
        #expect(await fixture.monitor.refresh("pane"))
    }

    @Test func slowerOlderReadingIsDropped() async throws {
        let fixture = Fixture()
        try fixture.storage.write(fixture.record())
        await fixture.client.set(waiting)
        let finish = await fixture.hold("/socket") { _ = await $0.poll() }
        let answered = CodexPromptReading(isComplete: true)
        await fixture.client.set(answered)
        #expect(await fixture.monitor.refresh("pane"))
        await finish()
        #expect(fixture.sweeps.flatMap(\.panes).map(\.reading) == [answered])
    }

    /// Only a complete reading shows whether a conversation waits.
    @Test func failedNewerReadingKeepsAnOlderCompleteOne() async throws {
        let fixture = Fixture()
        try fixture.storage.write(fixture.record())
        await fixture.client.set(waiting)
        let finish = await fixture.hold("/socket") { #expect(await $0.refresh("pane")) }
        await fixture.client.set(CodexPromptReading())
        _ = await fixture.monitor.poll()
        await finish()
        #expect(fixture.sweeps.flatMap(\.panes).map(\.reading) == [CodexPromptReading(), waiting])
    }

    @Test func serverThatStartsDuringAPollStaysLive() async throws {
        let fixture = Fixture()
        try fixture.storage.write(fixture.record())
        let finish = await fixture.hold("/socket") { _ = await $0.poll() }
        try fixture.storage.write(fixture.record(pane: "new", socket: "/new"))
        await fixture.client.set(waiting, socket: "/new")
        #expect(await fixture.monitor.refresh("new"))
        await finish()
        #expect(fixture.sweeps.compactMap(\.livePanes).last == ["pane", "new"])
    }

    /// A late reading would raise a question that the user has answered since.
    @Test func slowServerDoesNotDelayAnotherPane() async throws {
        let fixture = Fixture()
        try fixture.storage.write(fixture.record(pane: "slow", socket: "/slow"))
        try fixture.storage.write(fixture.record())
        await fixture.client.set(waiting)
        let (reported, report) = AsyncStream<CodexPromptSweep>.makeStream()
        fixture.monitor.onSweep = { report.yield($0) }
        let finish = await fixture.hold("/slow") {
            _ = await $0.poll()
            report.finish()
        }
        let deadline = Task {
            try await Task.sleep(for: .seconds(5))
            report.finish()
        }
        let first = await reported.first { _ in true }
        #expect(first?.panes.map(\.paneSessionName) == ["pane"])
        deadline.cancel()
        await finish()
    }

    /// Codex can start in a pane where another one is suspended, in a different worktree.
    @Test func onlyTheNewestServerOfAPaneSpeaksForIt() async throws {
        let fixture = Fixture()
        let now = Date()
        try fixture.storage.write(fixture.record(threadID: "old", worktree: "/repo/old", socket: "/old",
                                                 registeredAt: now.addingTimeInterval(-60)))
        try fixture.storage.write(fixture.record(registeredAt: now))
        await fixture.client.set(CodexPromptReading(isComplete: true), socket: "/old")
        await fixture.client.set(waiting)
        _ = await fixture.monitor.poll()
        #expect(fixture.sweeps.flatMap(\.panes).map(\.threadID) == ["main"])
    }
}
