import Foundation
import Testing
@testable import GrafttyKit

@MainActor
@Suite("Codex prompts are read from each pane's app server", .timeLimit(.minutes(1)))
struct CodexPromptMonitorTests {
    private actor Client: CodexAppServerClienting {
        private var readings: [String: CodexPromptReading] = [:]
        private(set) var reads = 0
        private var gate: (entered: AsyncStream<Void>.Continuation, release: AsyncStream<Void>)?

        func set(_ reading: CodexPromptReading, socket: String = "/socket") { readings[socket] = reading }
        func prompts(socketPath: String) async -> CodexPromptReading {
            reads += 1
            let reading = readings[socketPath] ?? CodexPromptReading()
            if let gate {
                self.gate = nil
                gate.entered.finish()
                for await _ in gate.release { break }
            }
            return reading
        }
        func holdNextRead(until release: AsyncStream<Void>, entered: AsyncStream<Void>.Continuation) {
            gate = (entered, release)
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

        func record(threadID: String? = "main") -> CodexAppServerSessionRecord {
            .init(teamID: "/repo", worktree: "/repo", paneSessionName: "pane", socketPath: "/socket", realBinaryPath: "/codex",
                  appServerPID: 1, appServerProcessStartTimeMicroseconds: 100, registeredAt: Date(), agentID: "agent",
                  threadID: threadID)
        }
    }

    private let waiting = CodexPromptReading(waiting: [.init(threadID: "main", reason: .permission)], isComplete: true)

    @Test(arguments: ["main", nil])
    func pollReportsEachLivePane(threadID: String?) async throws {
        let fixture = Fixture()
        try fixture.storage.write(fixture.record(threadID: threadID))
        await fixture.client.set(waiting)
        _ = await fixture.monitor.poll()
        let sweep = try #require(fixture.sweeps.last)
        #expect(sweep.livePanes == ["pane"])
        #expect(sweep.panes.map(\.reading) == [waiting])
        #expect(sweep.panes.map(\.threadID) == [threadID])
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
        let (release, releaser) = AsyncStream<Void>.makeStream()
        let (reading, entered) = AsyncStream<Void>.makeStream()
        await fixture.client.holdNextRead(until: release, entered: entered)
        let monitor = fixture.monitor
        let slow = Task {
            _ = await monitor.poll()
            entered.finish()
        }
        for await _ in reading {}
        let answered = CodexPromptReading(isComplete: true)
        await fixture.client.set(answered)
        #expect(await monitor.refresh("pane"))
        releaser.yield()
        await slow.value
        #expect(fixture.sweeps.flatMap(\.panes).map(\.reading) == [answered])
    }
}
