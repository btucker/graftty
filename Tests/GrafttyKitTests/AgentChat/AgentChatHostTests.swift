import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

@Suite("AgentChatHost")
struct AgentChatHostTests {
    private func endpoint(agent: String = "codex-1", thread: String = "thread-1") -> AgentChatEndpoint {
        AgentChatEndpoint(
            binding: AgentChatBinding(agentID: agent, assignmentID: "A", conversationID: thread),
            socketPath: "/tmp/\(agent).sock"
        )
    }


    private static func pixelPNG() throws -> Data {
        try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aVd8AAAAASUVORK5CYII="))
    }

    private typealias Servers = AgentChatServiceTests.Servers

    private func host(_ servers: Servers) -> AgentChatHost {
        AgentChatHost(connect: { _ in servers.make() })
    }

    private func submission(_ id: String, _ endpoint: AgentChatEndpoint) -> AgentChatSubmission {
        AgentChatSubmission(binding: endpoint.binding, submissionID: id, text: "hello")
    }

    @Test("@spec AGENT-6.283: When a viewer cancels, edits, or promotes a queued Chat message, the host shall update the shared queue for all viewers and, on promotion, immediately submit that message as a mid-turn steer.")
    func hostRoutesQueueActionsToTheCurrentBinding() async throws {
        let servers = Servers()
        let host = host(servers)
        let endpoint = endpoint()
        let (snapshot, updates) = try await host.open(endpoint, features: .midTurnSteering)
        let server = try #require(servers.all.first)
        server.push(#"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"t1"}}}"#)
        var iterator = updates.makeAsyncIterator()
        while let update = await iterator.next() {
            if update.event == .turnState(.active) { break }
        }
        let binding = snapshot.binding
        for id in ["edit", "cancel"] {
            let message = AgentChatSubmission(binding: binding, submissionID: id, text: id, mode: .queue)
            #expect(await host.submit(message, current: binding, features: .midTurnSteering) == .accepted)
        }
        #expect(await host.cancelQueued(binding: binding, submissionID: "cancel", current: nil) == false)
        #expect(await host.cancelQueued(binding: binding, submissionID: "cancel", current: binding))
        #expect(await host.editQueued(binding: binding, submissionID: "edit", text: "Revised", current: binding))
        let (edited, _) = try await host.open(endpoint, features: .midTurnSteering)
        #expect(edited.queuedMessages?.map(\.text) == ["Revised"])
        #expect(await host.promoteQueued(binding: binding, submissionID: "edit", current: binding,
                                         features: .midTurnSteering))
        let params = server.sent("turn/steer").first?["params"] as? [String: Any]
        #expect((params?["input"] as? [[String: Any]])?.first?["text"] as? String == "Revised")
        let (promoted, _) = try await host.open(endpoint, features: .midTurnSteering)
        #expect(promoted.queuedMessages?.isEmpty == true)
    }


    @Test("@spec AGENT-6.299: When a viewer sends pasted images, the chat host shall deliver the images on the agent's machine and reject an unsupported or invalid attachment before starting a turn.")
    func deliversPastedImageToTheProvider() async throws {
        let servers = Servers()
        let host = host(servers)
        let tab = endpoint()
        let (snapshot, _) = try await host.open(tab, features: .images)
        #expect(snapshot.supportsImages == true)
        let png = try Self.pixelPNG()
        func message(_ data: Data) -> AgentChatSubmission {
            .init(binding: tab.binding, submissionID: UUID().uuidString, text: "Look here", images: [data])
        }
        #expect(await host.submit(message(png), current: tab.binding) == .rejected(.unavailable))
        #expect(await host.submit(message(Data([1])), current: tab.binding, features: .images) == .rejected(.unavailable))
        #expect(await host.submit(message(png), current: tab.binding, features: .images) == .accepted)
        let turns = try #require(servers.all.first).sent("turn/start")
        #expect(turns.count == 1)
        let params = try #require(turns.first?["params"] as? [String: Any])
        let input = try #require(params["input"] as? [[String: Any]])
        let text = try #require(input.first?["text"] as? String)
        #expect(text == "Look here")
        let image = try #require(input.last)
        #expect(image["type"] as? String == "localImage")
        let path = try #require(image["path"] as? String)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == png)
    }

    @Test("@spec AGENT-6.276: When a Chat submission includes documents, the host shall require negotiated document support, reject invalid or oversized attachments and stage each file on the agent’s machine.")
    func deliversPastedDocuments() async throws {
        let servers = Servers()
        let host = host(servers)
        let tab = endpoint()
        let (snapshot, _) = try await host.open(tab, features: [.documents, .images])
        #expect(snapshot.supportsDocuments == true)
        func message(_ data: Data) -> AgentChatSubmission {
            .init(binding: tab.binding, submissionID: UUID().uuidString, text: "Review",
                  documents: [.init(name: "notes.txt", data: data)])
        }
        let bytes = Data("sample".utf8)
        #expect(await host.submit(message(bytes), current: tab.binding, features: .images) == .rejected(.unavailable))
        #expect(await host.submit(message(Data()), current: tab.binding, features: .documents) == .rejected(.unavailable))
        let large = Data(repeating: 0, count: AgentChatDocument.maximumBytes + 1)
        #expect(await host.submit(message(large), current: tab.binding, features: .documents) == .rejected(.unavailable))
        #expect(await host.submit(message(bytes), current: tab.binding, features: .documents) == .accepted)
        let turns = try #require(servers.all.first).sent("turn/start")
        #expect(turns.count == 1)
        let params = try #require(turns.first?["params"] as? [String: Any])
        let input = try #require(params["input"] as? [[String: Any]])
        let text = try #require(input.first?["text"] as? String)
        let path = try #require(text.components(separatedBy: "\n").last)
        #expect(path.hasSuffix("/notes.txt"))
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == bytes)
    }

    @Test func queuedImagesReachCodexOnPromotion() async throws {
        let servers = Servers()
        let host = host(servers)
        let tab = endpoint()
        let features: AgentChatFeatures = [.images, .midTurnSteering]
        let (_, updates) = try await host.open(tab, features: features)
        let server = try #require(servers.all.first)
        server.push(#"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"t1"}}}"#)
        var iterator = updates.makeAsyncIterator()
        while let event = await iterator.next(), event.event != .turnState(.active) {}
        let png = try Self.pixelPNG()
        let message = AgentChatSubmission(binding: tab.binding, submissionID: "q", text: "", mode: .queue, images: [png])
        #expect(await host.submit(message, current: tab.binding, features: features) == .accepted)
        #expect(server.sent("turn/steer").isEmpty)
        #expect(await host.promoteQueued(binding: tab.binding, submissionID: "q", current: tab.binding, features: features))
        let params = try #require(server.sent("turn/steer").first?["params"] as? [String: Any])
        let input = try #require(params["input"] as? [[String: Any]])
        #expect(input.count == 1)
        #expect(input.first?["type"] as? String == "localImage")
        let path = try #require(input.first?["path"] as? String)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == png)
    }

    @Test func twoViewersOfOneTabShareOneConnection() async throws {
        let servers = Servers()
        let host = host(servers)
        _ = try await host.open(endpoint())
        _ = try await host.open(endpoint())
        #expect(servers.all.count == 1)

        _ = try await host.open(endpoint(agent: "codex-2", thread: "thread-2"))
        #expect(servers.all.count == 2)
    }

    @Test("@spec AGENT-6.374: When the Codex Chat socket drops while the agent is still running, the host shall let viewers reconnect to that conversation without reporting an agent exit or interrupting other tabs.")
    func droppedCodexSocketAllowsOnlyThatTabToReconnect() async throws {
        let servers = Servers()
        let host = host(servers)
        let tab = endpoint()
        let sibling = endpoint(agent: "codex-2", thread: "thread-2")
        let (initial, updates) = try await host.open(tab)
        let (other, _) = try await host.open(sibling)
        servers.all[0].disconnect()

        // A terminal event stops the viewer's retry loop even if the
        // registered app-server is still serving this conversation.
        for await update in updates {
            if case .ended(let reason) = update.event {
                Issue.record("Socket loss ended the conversation: \(reason)")
            }
        }
        let cursor = AgentChatResumeCursor(binding: tab.binding, sinceSequence: initial.sequence,
                                           sessionToken: initial.sessionToken)
        let reopened = try await host.openFeed(tab, resume: cursor)
        guard case .attached(let fresh, _) = reopened else {
            Issue.record("Expected fresh history from the replacement connection")
            return
        }
        #expect(fresh.binding == tab.binding)
        #expect(fresh.sessionToken != initial.sessionToken)
        #expect(fresh.endedReason == nil)
        let (stillLive, _) = try await host.open(sibling)
        #expect(stillLive.sessionToken == other.sessionToken)
        #expect(servers.all.count == 3)
        #expect(await host.submit(submission("s1", sibling), current: sibling.binding) == .accepted)
        #expect(servers.all[1].sent("turn/start").count == 1)
    }

    @Test func reconnectPreservesAcceptedMessagesWithoutReplayingSentTurns() async throws {
        let servers = Servers()
        let host = host(servers)
        let tab = endpoint()
        let (_, updates) = try await host.open(tab, features: .midTurnSteering)
        let first = submission("first", tab)
        let queued = AgentChatSubmission(binding: tab.binding, submissionID: "queued", text: "Follow up", mode: .queue)
        #expect(await host.submit(first, current: tab.binding) == .accepted)
        #expect(await host.submit(queued, current: tab.binding, features: .midTurnSteering) == .accepted)
        servers.all[0].disconnect()
        for await _ in updates {}
        #expect(await host.submit(submission("late", tab), current: tab.binding) == .rejected(.unavailable))
        #expect(await !host.cancelQueued(binding: tab.binding, submissionID: "queued", current: tab.binding))

        // The thread became idle while offline. Only the unsent follow-up should run.
        _ = try await host.open(tab, features: .midTurnSteering)
        let replacement = try #require(servers.all.last)
        for _ in 0..<200 where replacement.sent("turn/start").isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await host.submit(first, current: tab.binding) == .accepted)
        #expect(await host.submit(queued, current: tab.binding, features: .midTurnSteering) == .accepted)
        let sent = replacement.sent("turn/start").compactMap { ($0["params"] as? [String: Any])?["clientUserMessageId"] as? String }
        #expect(sent == ["queued"])
    }

    @Test(arguments: [false, true])
    func lateReconnectCannotReplaceTheWinner(changedThread: Bool) async throws {
        let servers = Servers()
        let host = AgentChatHost(connect: { _ in
            let server = servers.make()
            if servers.all.count == 2 { server.hold("thread/resume") }
            return server
        })
        let tab = endpoint()
        let (_, updates) = try await host.open(tab)
        servers.all[0].disconnect()
        for await _ in updates {}

        let slow = Task { try await host.open(tab).0 }
        for _ in 0..<200 where servers.all.count < 2 || servers.all[1].sent("thread/resume").isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        let held = try #require(servers.all.dropFirst().first)
        let winner = changedThread ? endpoint(thread: "thread-2") : tab
        let (opened, _) = try await host.open(winner)
        held.release("thread/resume")
        if changedThread {
            await #expect(throws: AgentChatHostError.sessionReplaced) { try await slow.value }
        } else {
            #expect(try await slow.value.sessionToken == opened.sessionToken)
        }
        let (current, _) = try await host.open(winner)
        #expect(current.sessionToken == opened.sessionToken)
        #expect(servers.all.count == 3)
    }

    @Test func aSubmissionForAReplacedConversationIsRejected() async throws {
        let servers = Servers()
        let host = host(servers)
        let old = endpoint()
        _ = try await host.open(old)
        let resumed = endpoint(thread: "thread-2")

        let result = await host.submit(submission("s1", old), current: resumed.binding)
        #expect(result == .rejected(.staleBinding))
        #expect(await host.submit(submission("s2", old), current: nil)
            == .rejected(.staleBinding))
        #expect(servers.all[0].sent("turn/start").isEmpty)
    }

    @Test func reopeningAfterAThreadChangeEndsTheOldSession() async throws {
        let servers = Servers()
        let host = host(servers)
        let (_, oldUpdates) = try await host.open(endpoint())
        _ = try await host.open(endpoint(thread: "thread-2"))
        #expect(servers.all.count == 2)

        var reason: String?
        for await update in oldUpdates {
            if case .ended(let text) = update.event { reason = text }
        }
        // The agent is still running. Only its conversation changed.
        #expect(reason == "The agent moved to another conversation. Reopen Chat to continue.")
    }

    @Test func aServerThatNeverAnswersTheJoinFailsTheOpen() async throws {
        let servers = Servers()
        let host = AgentChatHost(connect: { _ in
            let server = servers.make()
            server.hold("thread/resume")
            return server
        }, startTimeout: .milliseconds(50))

        let failed = Flag()
        let tab = endpoint()
        let opening = Task {
            do { _ = try await host.open(tab) } catch { failed.set() }
        }
        for _ in 0..<400 where !failed.isSet { try await Task.sleep(nanoseconds: 5_000_000) }
        #expect(failed.isSet)

        // Lets a regression finish instead of hanging the run.
        servers.all.first?.release("thread/resume")
        await opening.value
    }

    @Test func connectingOneTabDoesNotHoldUpAnother() async throws {
        let servers = Servers()
        let connecting = Flag()
        let gate = DispatchSemaphore(value: 0)
        let host = AgentChatHost(connect: { endpoint in
            if endpoint.binding.agentID == "slow" {
                connecting.set()
                gate.wait()
            }
            return servers.make()
        })
        let fast = endpoint()
        _ = try await host.open(fast)

        let slow = endpoint(agent: "slow", thread: "thread-9")
        let opening = Task { _ = try? await host.open(slow) }
        for _ in 0..<400 where !connecting.isSet { try await Task.sleep(nanoseconds: 5_000_000) }

        let answered = Flag()
        let request = submission("s1", fast)
        let sending = Task {
            _ = await host.submit(request, current: fast.binding)
            answered.set()
        }
        for _ in 0..<200 where !answered.isSet { try await Task.sleep(nanoseconds: 5_000_000) }
        let answeredWhileConnecting = answered.isSet

        gate.signal()
        await opening.value
        await sending.value
        #expect(answeredWhileConnecting)
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    @Test func resolutionRequiresTheExactLiveConversation() throws {
        var agent = ManagedAgent(name: "Codex", provider: .codex, parent: nil)
        agent.providerSessionID = "thread-1"
        func record(thread: String?) -> CodexAppServerSessionRecord {
            CodexAppServerSessionRecord(
                teamID: "/repo", worktree: "/repo/wt", paneSessionName: "graftty-aaaaaaaa",
                socketPath: "/tmp/a.sock", realBinaryPath: "/usr/bin/codex", appServerPID: 1,
                registeredAt: Date(timeIntervalSince1970: 0), threadID: thread
            )
        }

        let resolved = AgentChatHost.resolve(agent: agent, record: record(thread: "thread-1"), appServerIsRunning: true)
        #expect(resolved == .endpoint(AgentChatEndpoint(
            binding: AgentChatBinding(agentID: agent.id, assignmentID: agent.assignmentID.uuidString,
                                      conversationID: "thread-1"),
            socketPath: "/tmp/a.sock"
        )))

        func unavailable(_ resolution: AgentChatResolution) -> Bool {
            if case .unavailable = resolution { return true }
            return false
        }
        #expect(unavailable(AgentChatHost.resolve(agent: nil, record: record(thread: "thread-1"),
                                                  appServerIsRunning: true)))
        #expect(unavailable(AgentChatHost.resolve(agent: agent, record: record(thread: "thread-2"),
                                                  appServerIsRunning: true)))
        #expect(unavailable(AgentChatHost.resolve(agent: agent, record: record(thread: "thread-1"),
                                                  appServerIsRunning: false)))
        #expect(unavailable(AgentChatHost.resolve(agent: agent, record: nil, appServerIsRunning: true)))
        let claude = ManagedAgent(name: "Claude", provider: .claude, parent: nil)
        #expect(unavailable(AgentChatHost.resolve(agent: claude, record: record(thread: "thread-1"),
                                                  appServerIsRunning: true)))
    }

    @Test func claudeTabsOfferChatAndLocateTheirTranscript() throws {
        var claude = ManagedAgent(name: "Claude", provider: .claude, parent: nil)
        claude.providerSessionID = "session-1"
        #expect(AgentChatHost.offers(claude))

        #expect(ClaudeTranscriptLocator.slug("/private/tmp/a.b_c d") == "-private-tmp-a-b-c-d")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("claude-projects-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let elsewhere = root.appendingPathComponent("-somewhere-else")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try Data().write(to: elsewhere.appendingPathComponent("session-1.jsonl"))
        #expect(ClaudeTranscriptLocator.transcript(sessionID: "session-1", worktreePath: "/repo/wt", projectsDirectory: root)
            == elsewhere.appendingPathComponent("session-1.jsonl"))
        #expect(ClaudeTranscriptLocator.transcript(sessionID: "session-9", worktreePath: "/repo/wt", projectsDirectory: root) == nil)
        #expect(ClaudeTranscriptLocator.transcript(sessionID: "../x", worktreePath: "/repo/wt", projectsDirectory: root) == nil)
    }

    @Test("@spec AGENT-6.216: When a viewer opens Chat on an Antigravity tab, the application shall attach only to a live agent server serving the tab's own conversation and otherwise say why Chat is unavailable.")
    func antigravityResolutionRequiresTheLiveServerForTheConversation() {
        var agent = ManagedAgent(name: "Antigravity", provider: .antigravity, parent: nil)
        agent.providerSessionID = "conv-1"
        #expect(AgentChatHost.offers(agent))
        func record(_ transport: TeamAgentTransport) -> TeamPresenceRecord {
            .init(teamID: "/repo", worktree: "/repo/wt", runtime: .antigravity,
                  paneSessionName: "pane", pid: 1, processStartTimeMicroseconds: 2,
                  registeredAt: Date(), transport: transport)
        }
        let transport = TeamAgentTransport.antigravity(port: 6100, conversationID: "conv-1", tokenPath: "/t/1.token")

        #expect(AgentChatHost.resolveAntigravity(agent: agent, record: record(transport), serverIsRunning: true)
            == .endpoint(AgentChatEndpoint(
                binding: AgentChatBinding(agentID: agent.id, assignmentID: agent.assignmentID.uuidString,
                                          conversationID: "conv-1"),
                target: .antigravity(port: 6100, conversationID: "conv-1", tokenPath: "/t/1.token", pid: 1, processStart: 2)
            )))
        let switched = TeamAgentTransport.antigravity(port: 6100, conversationID: "conv-2", tokenPath: "/t/1.token")
        #expect(AgentChatHost.resolveAntigravity(agent: agent, record: record(switched), serverIsRunning: true)
            == .unavailable("The agent switched conversations. Reopen Chat once it settles."))
        #expect(AgentChatHost.resolveAntigravity(agent: agent, record: nil, serverIsRunning: false)
            == .unavailable("This Antigravity session is not connected to Graftty, so Chat cannot attach to it."))
        #expect(AgentChatHost.resolveAntigravity(agent: agent, record: record(transport), serverIsRunning: false)
            == .unavailable("This Antigravity session is not connected to Graftty, so Chat cannot attach to it."))
    }

    /// Mirrors a terminal draft and refuses sends because the draft changed.
    private actor DraftBackend: AgentChatBackend {
        private var feed: AgentChatBroadcaster
        init(binding: AgentChatBinding) { feed = AgentChatBroadcaster(binding: binding) }
        var snapshot: AgentChatSnapshot { feed.snapshot }
        func start() async throws { feed.emit(.terminalDraft("typed in the terminal")) }
        func subscribe(features: AgentChatFeatures) -> (AgentChatSnapshot, AsyncStream<AgentChatUpdate>) {
            feed.subscribe(features: features)
        }
        func publish(_ draft: String) { feed.emit(.terminalDraft(draft)); feed.emit(.turnState(.active)) }
        func submit(_ submission: AgentChatSubmission, features: AgentChatFeatures) async -> AgentChatSubmissionResult {
            .rejected(.draftChanged)
        }
        func answer(requestID: String, decision: AgentChatDecision) async -> Bool { false }
        func stop(reason: String) async { feed.finish(reason: reason) }
    }

    @Test("@spec AGENT-6.217: While a Chat viewer has not said it understands terminal drafts, the application shall send it no terminal draft and report a changed draft as busy.")
    func legacyViewerNeverReceivesTerminalDraft() async throws {
        let backends = Backends()
        let host = AgentChatHost(makeBackend: { endpoint in backends.make(endpoint.binding) })
        let endpoint = endpoint()
        let (legacySnapshot, legacy) = try await host.open(endpoint, features: [])
        let (currentSnapshot, current) = try await host.open(endpoint, features: .terminalDraft)
        #expect(legacySnapshot.terminalDraft == nil)
        #expect(currentSnapshot.terminalDraft == "typed in the terminal")

        await backends.first?.publish("typed more")
        var legacyEvents: [AgentChatEvent] = []
        for await update in legacy {
            legacyEvents.append(update.event)
            if case .turnState = update.event { break }
        }
        #expect(legacyEvents == [.turnState(.active)])
        var currentEvents: [AgentChatEvent] = []
        for await update in current {
            currentEvents.append(update.event)
            if case .turnState = update.event { break }
        }
        #expect(currentEvents == [.terminalDraft("typed more"), .turnState(.active)])

        let submission = submission("s1", endpoint)
        #expect(await host.submit(submission, current: endpoint.binding, features: []) == .rejected(.busy))
        #expect(await host.submit(submission, current: endpoint.binding, features: .terminalDraft)
            == .rejected(.draftChanged))
    }

    /// Starts once its gate opens, and records whether it was stopped.
    private actor GatedBackend: AgentChatBackend {
        private var feed: AgentChatBroadcaster
        private let gate: Gate?
        private(set) var stopped = false
        init(binding: AgentChatBinding, gate: Gate?) {
            feed = AgentChatBroadcaster(binding: binding)
            self.gate = gate
        }
        var snapshot: AgentChatSnapshot { feed.snapshot }
        func start() async throws { await gate?.wait() }
        func subscribe(features: AgentChatFeatures) -> (AgentChatSnapshot, AsyncStream<AgentChatUpdate>) {
            feed.subscribe(features: features)
        }
        func submit(_ submission: AgentChatSubmission, features: AgentChatFeatures) async -> AgentChatSubmissionResult {
            .rejected(.busy)
        }
        func answer(requestID: String, decision: AgentChatDecision) async -> Bool { false }
        func stop(reason: String) async {
            stopped = true
            feed.finish(reason: reason)
        }
    }

    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        var hasWaiter: Bool { lock.withLock { !waiters.isEmpty } }

        func wait() async {
            await withCheckedContinuation { continuation in
                let now = lock.withLock { () -> Bool in
                    if isOpen { return true }
                    waiters.append(continuation)
                    return false
                }
                if now { continuation.resume() }
            }
        }

        func open() {
            let waiting = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                isOpen = true
                defer { waiters = [] }
                return waiters
            }
            waiting.forEach { $0.resume() }
        }
    }

    private final class GatedBackends: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [String: GatedBackend] = [:]
        func make(_ binding: AgentChatBinding, gate: Gate?) -> GatedBackend {
            let backend = GatedBackend(binding: binding, gate: gate)
            lock.withLock { made[binding.conversationID] = backend }
            return backend
        }
        func backend(for conversation: String) -> GatedBackend? { lock.withLock { made[conversation] } }
    }

    @Test func anOpenThatFinishesLastStopsTheSessionItReplaces() async throws {
        let gate = Gate()
        let backends = GatedBackends()
        let host = AgentChatHost(makeBackend: { endpoint in
            backends.make(endpoint.binding, gate: endpoint.binding.conversationID == "thread-1" ? gate : nil)
        })
        let slow = Task { try await host.open(endpoint()) }
        for _ in 0..<400 where !gate.hasWaiter { try await Task.sleep(nanoseconds: 5_000_000) }
        _ = try await host.open(endpoint(thread: "thread-2"))
        gate.open()
        _ = try await slow.value

        // The slow open replaced the newer session, which must not be left running.
        let replaced = try #require(backends.backend(for: "thread-2"))
        #expect(await replaced.stopped)
    }

    private final class Backends: @unchecked Sendable {
        private let lock = NSLock()
        private var made: [DraftBackend] = []
        var first: DraftBackend? { lock.withLock { made.first } }
        func make(_ binding: AgentChatBinding) -> DraftBackend {
            let backend = DraftBackend(binding: binding)
            lock.withLock { made.append(backend) }
            return backend
        }
    }
}


private extension AgentChatBackend {
    func cancelQueued(submissionID: String) async -> Bool { false }
    func promoteQueued(submissionID: String, features: AgentChatFeatures) async -> Bool { false }
    func editQueued(submissionID: String, text: String) async -> Bool { false }
    func interrupt() async -> Bool { false }
}
