import Foundation
@testable import GrafttyKit
import GrafttyProtocol
import GrafttyTestSupport
import Testing

@MainActor
@Suite("The application reads what every Claude in Chat waits for", .timeLimit(.minutes(2)))
struct ClaudeChatPromptMonitorTests {
    private let folder: URL

    init() throws { folder = try makeTempDir(prefix: "chat-prompts").resolvingSymlinksInPath() }

    /// A helper whose answers the test chooses.
    private final class Helper: @unchecked Sendable {
        private let lock = NSLock()
        private var state: HelperCoreState?
        private var opened = 0
        private var closed = 0

        init(_ state: HelperCoreState?) { self.state = state }

        var opens: Int { lock.withLock { opened } }
        var closes: Int { lock.withLock { closed } }
        func answer(_ state: HelperCoreState?) { lock.withLock { self.state = state } }

        func open() -> HelperLink {
            let (lines, continuation) = AsyncStream<Data>.makeStream()
            lock.withLock { opened += 1 }
            return HelperLink(lines: lines, send: { _ in
                guard let state = self.lock.withLock({ self.state }), let line = try? JSONEncoder().encode(state) else { return }
                continuation.yield(line)
            }, close: {
                self.lock.withLock { self.closed += 1 }
                continuation.finish()
            })
        }
    }

    private func monitor(patience: Duration = .seconds(20), _ open: @escaping ClaudeChatPromptMonitor.Open) -> (ClaudeChatPromptMonitor, Sweeps) {
        let monitor = ClaudeChatPromptMonitor(stateDirectory: folder, patience: patience, open: open), sweeps = Sweeps()
        monitor.onSweep = { sweeps.all.append($0) }
        return (monitor, sweeps)
    }

    private final class Sweeps {
        var all: [ClaudeChatPromptSweep] = []
        var latest: ClaudeChatPrompts? { all.last { !$0.panes.isEmpty }?.panes.first }
        var live: Set<String>? { all.last { $0.liveSessions != nil }?.liveSessions }
    }

    private func state(_ session: String, asks: [(id: String, kind: ConversationAsk.Kind)] = [], placement: String = "chat") -> HelperCoreState {
        HelperCoreState(sessionID: session, build: "1", claudeVersion: nil, isIdle: false, background: [], openAsks: asks.map {
            .init(id: $0.id, actor: .agent, body: .ask(ConversationAsk(kind: $0.kind)))
        }, placement: placement)
    }

    private func register(_ session: String, startTime: Int64? = nil) throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let start = try #require(startTime ?? ProcessIdentityReader.startTimeMicroseconds(ofPID: pid))
        try ChatHelperRecord(paneSessionName: "pane-\(session)", process: .init(pid: pid, start: start))
            .write(to: folder, sessionID: session)
    }

    @Test("@spec CHAT-2.55: While a helper runs, the application shall know the pane of its Claude and every request that Claude waits for, also while no Chat is open.")
    func aRealHelperReportsItsRequests() async throws {
        let bin = folder.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let claude = try StandInClaude(in: bin), session = UUID().uuidString.lowercased()
        var configuration = ChatHelperConfiguration(
            sessionID: session, claude: claude.executable, directory: folder.path,
            environment: ["PATH": "/usr/bin:/bin", "CLAUDE_CONFIG_DIR": folder.path, "ZMX_SESSION": "graftty-pane"],
            helperBundle: folder, build: "1.2.3", stateDirectory: folder)
        configuration.patience.toEnd = .milliseconds(500)
        let helper = ChatHelper(configuration: configuration)
        try await helper.start()
        let links = Links(helper), app = StandInApp(helper)
        let (monitor, sweeps) = monitor { _ in try links.open() }
        do {
            _ = try await claude.processes()
            try claude.ask("r", "Bash", ["command": "rm a"])
            try claude.ask("q", "AskUserQuestion", ["questions": [["question": "Which?", "header": "Pick", "options": [["label": "A"], ["label": "B"]]]]])
            try await app.follow()
            try await eventually { Set(app.records.filter { if case .ask = $0.body { true } else { false } }.map(\.id)).count == 2 }
            await monitor.poll()
            let seen = try #require(sweeps.latest)
            #expect(seen.paneSessionName == "graftty-pane" && seen.sessionID == session && seen.isInChat)
            #expect(Set(seen.waiting.map(\.reason)) == [.permission, .question])
            #expect(sweeps.live == [session])

            for request in seen.waiting {
                app.send(HelperCoreRequest.answer(askID: request.id, answerID: request.id, decision: .decline))
            }
            try await eventually { app.states.last?.openAsks == [] }
            await monitor.poll()
            #expect(sweeps.latest?.waiting == [])
            #expect(links.count == 1)
        } catch {
            await helper.shutDown()
            throw error
        }
        await helper.shutDown()
        await monitor.poll()
        #expect(sweeps.live == [])
    }

    @Test func everyKindOfRequestHasItsReason() async throws {
        try register("s")
        let helper = Helper(state("s", asks: [("a", .approval), ("b", .question), ("c", .plan), ("d", .unknown("new"))]))
        let (monitor, sweeps) = monitor { _ in helper.open() }
        await monitor.poll()
        #expect(sweeps.latest?.waiting == [
            .init(id: "a", reason: .permission), .init(id: "b", reason: .question), .init(id: "c", reason: .planReview), .init(id: "d", reason: .permission)])
    }

    @Test func aClaudeInItsTerminalIsNotInChat() async throws {
        try register("s")
        let helper = Helper(state("s", placement: "terminal"))
        let (monitor, sweeps) = monitor { _ in helper.open() }
        await monitor.poll()
        #expect(sweeps.latest?.isInChat == false)
    }

    @Test("@spec CHAT-2.56: If a helper runs but does not answer, then the application shall keep the requests that it reported.")
    func aHelperThatDoesNotAnswerKeepsItsRequests() async throws {
        try register("s")
        let helper = Helper(nil)
        let (monitor, sweeps) = monitor(patience: .milliseconds(50)) { _ in helper.open() }
        await monitor.poll()
        #expect(sweeps.latest == nil)
        #expect(sweeps.live == ["s"])
        #expect(helper.closes > 0)

        helper.answer(state("s", asks: [("a", .approval)]))
        await monitor.poll()
        #expect(sweeps.latest?.waiting.map(\.id) == ["a"])
        #expect(helper.opens == 2)
    }

    @Test func aHelperWhoseRecordCannotBeReadStaysLive() async throws {
        try register("s")
        let helper = Helper(state("s", asks: [("a", .approval)]))
        let (monitor, sweeps) = monitor { _ in helper.open() }
        await monitor.poll()
        let record = folder.appendingPathComponent("chat/s/helper.json").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: record)
        await monitor.poll()
        #expect(sweeps.live == ["s"])
        #expect(helper.opens == 1 && helper.closes == 0)

        try FileManager.default.removeItem(atPath: record)
        await monitor.poll()
        #expect(sweeps.live == [])
    }

    @Test func aHelperThatCannotBeReachedStaysLive() async throws {
        try register("s")
        let (monitor, sweeps) = monitor { _ in throw POSIXError(.ECONNREFUSED) }
        await monitor.poll()
        #expect(sweeps.latest == nil)
        #expect(sweeps.live == ["s"])
    }

    @Test func anEndedHelperIsNotAsked() async throws {
        try register("s", startTime: 1)
        let helper = Helper(state("s"))
        let (monitor, sweeps) = monitor { _ in helper.open() }
        await monitor.poll()
        #expect(sweeps.live == [])
        #expect(helper.opens == 0)
    }

    @Test func aSlowHelperDoesNotHideTheOthers() async throws {
        try register("slow")
        try register("quick")
        let slow = Helper(nil), quick = Helper(state("quick", asks: [("a", .approval)]))
        let (monitor, sweeps) = monitor { $0 == "slow" ? slow.open() : quick.open() }
        let poll = Task { await monitor.poll() }
        try await eventuallyOnMain { sweeps.latest?.sessionID == "quick" }
        #expect(slow.closes == 0)
        poll.cancel()
        await poll.value
    }

    @Test func aHelperThatIsSlowToOpenDoesNotDelayTheNextRead() async throws {
        try register("slow")
        try register("quick")
        let (gate, opening) = AsyncStream<Void>.makeStream()
        let slow = Helper(state("slow", asks: [("s", .approval)])), quick = Helper(state("quick", asks: [("a", .approval)]))
        let (monitor, sweeps) = monitor(patience: .milliseconds(200)) { session in
            guard session == "slow" else { return quick.open() }
            for await _ in gate {}
            return slow.open()
        }
        func waiting(_ session: String) -> [String]? {
            sweeps.all.flatMap(\.panes).last { $0.sessionID == session }?.waiting.map(\.id)
        }
        let polls = Task {
            while !Task.isCancelled {
                await monitor.poll()
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        defer {
            opening.finish()
            polls.cancel()
        }
        try await eventuallyOnMain { waiting("quick") == ["a"] }
        quick.answer(state("quick"))
        try await eventuallyOnMain { waiting("quick") == [] }
        #expect(slow.opens == 0)
        opening.finish()
        try await eventuallyOnMain { waiting("slow") == ["s"] }
    }

    @Test func aRequestNamesItsSubagent() async throws {
        try register("s")
        let helper = Helper(HelperCoreState(
            sessionID: "s", build: "1", claudeVersion: nil, isIdle: false, background: [],
            openAsks: [.init(id: "a", actor: .subagent(id: "sub", name: "Helper"), body: .ask(ConversationAsk(kind: .approval)))],
            placement: "chat"))
        let (monitor, sweeps) = monitor { _ in helper.open() }
        await monitor.poll()
        #expect(sweeps.latest?.waiting == [.init(id: "a", reason: .permission, subagentID: "sub")])
    }

    private func eventuallyOnMain(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw NeverHappened() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
