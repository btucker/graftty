#if os(macOS)
import Combine
import Foundation
import GrafttyKitTestSupport
import GrafttyProtocol
import Testing
import os
@testable import GrafttyKit

private let start = Date(timeIntervalSince1970: 1_760_000_000)

/// A provider whose answers the test sets, recording what it is asked.
private final class StubSource: CloudAgentSource {
    struct State {
        var sessions: [CloudAgentSession] = []
        var deployments: [CloudAgentDeployment] = []
        var phases: [String: CloudAgentPhase] = [:]
        var failure: String?
        var isRateLimited = false
        var isGated = false
        var gate: CheckedContinuation<Void, Never>?
        var snapshots: [(full: Bool, ids: Set<String>)] = []
        var phaseReads: [String] = []
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    let capabilities: Set<CloudAgentCapability> = []

    init(_ sessions: [CloudAgentSession] = []) { set { $0.sessions = sessions } }

    func set(_ change: (inout State) -> Void) { state.withLockUnchecked { change(&$0) } }
    var snapshots: [(full: Bool, ids: Set<String>)] { state.withLockUnchecked { $0.snapshots } }
    var phaseReads: [String] { state.withLockUnchecked { $0.phaseReads } }

    func snapshot(full: Bool, refreshing ids: Set<String>) async throws -> CloudAgentSnapshot {
        set { $0.snapshots.append((full, ids)) }
        if state.withLockUnchecked({ $0.isGated }) {
            await withCheckedContinuation { gate in set { $0.gate = gate } }
        }
        return try state.withLockUnchecked {
            if let failure = $0.failure { throw ProviderError(failure) }
            return CloudAgentSnapshot(sessions: $0.sessions, deployments: $0.deployments, failedRuns: [])
        }
    }

    func phase(of session: CloudAgentSession) async throws -> CloudAgentPhase {
        try state.withLockUnchecked {
            $0.phaseReads.append(session.id)
            if $0.isRateLimited { throw ProviderError("Try again later", isRateLimit: true) }
            guard let phase = $0.phases[session.id] else { throw ProviderError("No events") }
            return phase
        }
    }

    func waitUntilAsked() async { while state.withLockUnchecked({ $0.gate == nil }) { await Task.yield() } }

    func release() {
        let gate = state.withLockUnchecked { state in
            defer { state.gate = nil; state.isGated = false }
            return state.gate
        }
        gate?.resume()
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct CloudAgentStoreTests {
    private final class Clock { var now = start }

    private let file = FileManager.default.temporaryDirectory.appendingPathComponent("cloud-agents-\(UUID().uuidString).json")
    private let clock = Clock()

    private func connection() -> CloudConnection {
        var config = CloudConnection()
        config.workspace = "wrkspc_fixture"
        config.profile = "fixture-profile"
        return config
    }

    private func store(_ sources: [UUID: any CloudAgentSource]) -> CloudAgentStore {
        CloudAgentStore(file: file, source: { sources[$0.id] }, now: { [clock] in clock.now })
    }

    /// A store that has finished its first read of one connection.
    private func started(_ config: CloudConnection, _ source: any CloudAgentSource) async -> CloudAgentStore {
        let store = store([config.id: source])
        store.update(connections: [config])
        await store.settle()
        return store
    }

    @Test("@spec CLOUD-1.13: If a cloud connection keeps failing, then the Mac shall double its wait after each failure up to 10 minutes.")
    func backoff() async {
        #expect([0, 1, 2, 3, 9, 500].map(CloudAgentStore.retryDelay) == [0, 60, 120, 240, 600, 600])
        let source = StubSource()
        source.set { $0.failure = "Offline" }
        let store = await started(connection(), source)
        #expect(source.snapshots.count == 1)
        clock.now += 59
        store.tick()
        await store.settle()
        #expect(source.snapshots.count == 1)
        clock.now += 1
        store.tick()
        await store.settle()
        #expect(source.snapshots.count == 2)
    }

    @Test("@spec CLOUD-1.28: While an agent is unchecked in connection settings, the sidebar shall omit its cloud agents.")
    func uncheckedAgents() async throws {
        let config = connection()
        let source = StubSource([.fixture("sesn_a", agentID: "agent_1", agentName: "Triage"),
                                 .fixture("sesn_b", agentID: "agent_2", agentName: "Docs")])
        let store = await started(config, source)
        func listed() -> [String?] { store.sidebarInputs(knownOrigins: []).rows.map { $0.sidebar?.id.split(separator: ":").last.map(String.init) } }
        #expect(Set(listed()) == ["sesn_a", "sesn_b"])
        store.setAgent("agent_1", shown: false, connectionID: config.id)
        #expect(listed() == ["sesn_b"])
        // The unchecked agent stays in settings, so it can be checked again.
        #expect(store.agents(connectionID: config.id).map(\.name) == ["Docs", "Triage"])
        store.setAgent("agent_1", shown: true, connectionID: config.id)
        #expect(listed().count == 2)
    }

    @Test("@spec CLOUD-1.50: When the user unchecks an agent that several connections reach, the sidebar shall omit its cloud agents from all of them.")
    func uncheckedOnEveryConnection() async {
        let first = connection(), second = connection()
        let source = StubSource([.fixture("sesn_a", agentID: "agent_1"), .fixture("sesn_b", agentID: "agent_2")])
        let store = store([first.id: source, second.id: source])
        func listed() -> Int { store.sidebarInputs(knownOrigins: []).rows.count }
        store.update(connections: [first, second])
        await store.settle()
        store.setAgent("agent_1", shown: false, connectionID: first.id)
        #expect(listed() == 1)
        #expect(!store.isAgentShown("agent_1"))
        // The choice outlives the connection it was made on.
        store.update(connections: [second])
        await store.settle()
        #expect(listed() == 1)
        #expect(!store.isAgentShown("agent_1"))
        store.update(connections: [first, second])
        await store.settle()
        store.setAgent("agent_1", shown: true, connectionID: first.id)
        #expect(listed() == 2)
    }

    @Test("@spec CLOUD-1.51: The Mac shall read the activity of at most 200 cloud agents per check of a connection.")
    func boundedPhaseReads() async {
        let config = connection()
        let source = StubSource((0..<250).map { .fixture("sesn_\($0)", created: start + Double($0)) })
        source.set { state in for index in 0..<250 { state.phases["sesn_\(index)"] = .needsApproval } }
        let store = await started(config, source)
        #expect(source.phaseReads.count == 200 && source.phaseReads.contains("sesn_249"))
        await store.refresh(config.id)
        #expect(Set(source.phaseReads).count == 250 && source.phaseReads.count == 250)
        #expect(store.records.allSatisfy { $0.phase == .needsApproval })
    }

    @Test("@spec CLOUD-1.52: If the provider limits requests while the Mac reads cloud agents, then the Mac shall stop reading and wait longer before the next check.")
    func rateLimited() async {
        let config = connection()
        let source = StubSource((0..<40).map { .fixture("sesn_\($0)") })
        source.set { state in
            state.isRateLimited = true
            for index in 0..<40 { state.phases["sesn_\(index)"] = .finished }
        }
        let store = await started(config, source)
        #expect(source.phaseReads.count <= 4)
        // The list itself was read, so the connection still works.
        #expect(store.failures.isEmpty && store.records.count == 40)
        clock.now += 59
        store.tick()
        await store.settle()
        #expect(source.snapshots.count == 1)
        source.set { $0.isRateLimited = false; $0.phaseReads = [] }
        clock.now += 1
        store.tick()
        await store.settle()
        #expect(source.snapshots.count == 2 && source.phaseReads.count == 40)
        // Checks return to their normal pace.
        store.tick()
        await store.settle()
        #expect(source.snapshots.count == 3)
    }

    @Test func detailsComeFromTheRow() async throws {
        let config = connection()
        let store = await started(config, StubSource([.fixture("sesn_a")]))
        let row = try #require(store.sidebarInputs(knownOrigins: []).rows.first)
        #expect(row.sidebar?.emoji == "☁️")
        let details = try #require(store.details(forRow: MergedWorktreeList.identity(row)))
        #expect(details == .init(id: "sesn_a", name: "Demo", isPinned: false, sessionID: "sesn_a"))
        #expect(store.details(forRow: "mac\u{0}local") == nil)
    }

    @Test func timerReadsTheCurrentConnections() async {
        let config = connection(), source = StubSource([.fixture("sesn_a")])
        let store = store([config.id: source])
        let connections = CurrentValueSubject<[CloudConnection], Never>([])
        let ticker = ManualTicker()
        store.start(ticker: ticker, connections: connections.eraseToAnyPublisher())
        await ticker.fire()
        await store.settle()
        #expect(source.snapshots.isEmpty)
        connections.send([config])
        await store.settle()
        #expect(source.snapshots.count == 1 && store.records.count == 1)
        await ticker.fire()
        await store.settle()
        #expect(source.snapshots.count == 2)
        connections.send([])
        #expect(store.records.isEmpty)
    }

    @Test("@spec CLOUD-1.14: If a cloud connection cannot be read, then the Mac shall keep its rows and report the reason.")
    func failureKeepsRows() async {
        let config = connection(), source = StubSource([.fixture("sesn_a")])
        let store = await started(config, source)
        let known = store.records
        #expect(known.map(\.id) == ["sesn_a"])
        source.set { $0.failure = "Offline" }
        await store.refresh(config.id)
        #expect(store.records == known)
        #expect(store.failures[config.id] == "Offline")
        source.set { $0.failure = nil }
        await store.refresh(config.id)
        #expect(store.failures.isEmpty)
    }

    @Test("@spec CLOUD-1.15: When the Mac restarts offline, it shall restore cloud agents with their names, pins and hidden choices.")
    func restores() async throws {
        let config = connection()
        let source = StubSource([.fixture("sesn_a"), .fixture("sesn_b", agentID: "agent_2")])
        source.set { $0.phases["sesn_a"] = .needsApproval }
        let first = await started(config, source)
        first.rename("  Fix login ", id: "sesn_a")
        first.setPinned(true, id: "sesn_a")
        first.setHidden(true, id: "sesn_b")
        first.setAgent("agent_3", shown: false, connectionID: config.id)
        await first.settle()

        let offline = StubSource()
        offline.set { $0.failure = "Offline" }
        let second = await started(config, offline)
        let restored = try #require(second.records.first { $0.id == "sesn_a" })
        #expect(restored.displayName == "Fix login" && restored.isPinned && restored.preferences.isAdopted)
        #expect(restored.phase == .needsApproval)
        #expect(second.hiddenRows(connectionID: config.id).map(\.id) == ["sesn_b"])
        #expect(!second.isAgentShown("agent_3"))
        second.rename(" ", id: "sesn_a")
        #expect(second.records.first { $0.id == "sesn_a" }?.displayName == "Demo")

        let saved = try String(contentsOf: file, encoding: .utf8)
        #expect(!saved.contains("wrkspc_fixture") && !saved.contains("fixture-profile"))
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test("@spec CLOUD-1.16: When a cloud connection is removed, the Mac shall drop its rows and ignore answers still in flight.")
    func removal() async {
        let config = connection(), source = StubSource([.fixture("sesn_a")])
        source.set { $0.isGated = true }
        let store = store([config.id: source])
        store.update(connections: [config])
        await source.waitUntilAsked()
        store.update(connections: [])
        source.release()
        await store.settle()
        #expect(store.records.isEmpty && store.failures.isEmpty)
    }

    @Test("@spec CLOUD-1.17: When a cloud session's activity time is unchanged, the Mac shall not read its events again.")
    func readsEventsOnlyAfterActivity() async {
        let config = connection(), source = StubSource([.fixture("sesn_a")])
        source.set { $0.phases["sesn_a"] = .needsApproval }
        let store = await started(config, source)
        await store.refresh(config.id)
        #expect(source.phaseReads == ["sesn_a"])
        #expect(store.records.first?.phase == .needsApproval)
        source.set {
            $0.sessions = [.fixture("sesn_a", updated: start + 60)]
            $0.phases["sesn_a"] = .finished
        }
        await store.refresh(config.id)
        #expect(source.phaseReads.count == 2)
        #expect(store.records.first?.phase == .finished)
    }

    @Test func failedEventReadKeepsThePhaseAndRetries() async {
        let config = connection(), source = StubSource([.fixture("sesn_a")])
        source.set { $0.phases["sesn_a"] = .needsApproval }
        let store = await started(config, source)
        source.set { $0.sessions = [.fixture("sesn_a", updated: start + 60)]; $0.phases = [:] }
        await store.refresh(config.id)
        await store.refresh(config.id)
        #expect(store.records.first?.phase == .needsApproval)
        #expect(source.phaseReads.count == 3)
    }

    @Test func rescansFullyEveryTenMinutesAndRefreshesWhatMatters() async {
        let config = connection()
        let source = StubSource([.fixture("sesn_run", status: .running), .fixture("sesn_idle"), .fixture("sesn_pin")])
        let store = await started(config, source)
        store.setPinned(true, id: "sesn_pin")
        await store.refresh(config.id)
        clock.now += 600
        await store.refresh(config.id)
        #expect(source.snapshots.map(\.full) == [true, false, true])
        #expect(source.snapshots[1].ids == ["sesn_run", "sesn_pin"])
    }

    /// A Claude workspace whose sessions the test can change between reads.
    private func workspace(_ first: [String], then second: [String], lookups: [String: CloudAgentFixtureTransport.Reply])
        -> (source: ClaudeCloudAgentSource, change: () -> Void) {
        let changed = OSAllocatedUnfairLock(initialState: false)
        let transport = CloudAgentFixtureTransport { url in
            switch url.lastPathComponent {
            case "sessions": return CloudAgentFixtureTransport.list(changed.withLock { $0 } ? second : first)
            case "deployments":
                return CloudAgentFixtureTransport.list([#"{"id":"depl_1","name":"Nightly","agent":{"id":"agent_1"},"schedule":{"upcoming_runs_at":[]},"resources":[]}"#])
            case "deployment_runs", "events": return CloudAgentFixtureTransport.list([])
            default: return lookups[url.lastPathComponent] ?? (500, "{}")
            }
        }
        return (ClaudeCloudAgentSource(client: transport.client()), { changed.withLock { $0 = true } })
    }

    @Test("@spec CLOUD-1.39: When a cloud session is deleted or archived, the Mac shall drop it even while it is pinned.")
    func goneSessionsLeave() async throws {
        typealias Fixture = CloudAgentFixtureTransport
        let archived = Fixture.session("sesn_archived").replacingOccurrences(of: #""status""#, with: #""archived_at":"2026-12-23T11:00:00Z","status""#)
        let workspace = workspace([Fixture.session("sesn_deleted"), Fixture.session("sesn_archived"),
                                   Fixture.session("sesn_run", status: "running", deployment: "depl_1")],
                                  then: [], lookups: ["sesn_deleted": (404, "{}"), "sesn_archived": (200, archived), "sesn_run": (404, "{}")])
        let config = connection()
        let store = await started(config, workspace.source)
        #expect(store.records.count == 3)
        // `now` is long before the fixtures' dates, so every row counts as recent.
        store.setPinned(true, id: "sesn_deleted")
        store.adopt("sesn_archived")
        workspace.change()
        await store.refresh(config.id)
        let schedule = try #require(store.records.first)
        #expect(store.records.map(\.id) == ["depl_1"])
        #expect(schedule.runs.isEmpty && schedule.phase == .finished)
    }

    @Test("@spec CLOUD-1.40: If one cloud session cannot be refreshed, then the Mac shall keep its row and keep the connection available.")
    func oneFailedRefreshIsNotAFailedConnection() async {
        typealias Fixture = CloudAgentFixtureTransport
        let workspace = workspace([Fixture.session("sesn_busy", status: "running")], then: [Fixture.session("sesn_new")],
                                  lookups: ["sesn_busy": (429, "{}")])
        let config = connection()
        let store = await started(config, workspace.source)
        workspace.change()
        await store.refresh(config.id)
        #expect(store.failures.isEmpty)
        #expect(Set(store.records.map(\.id)) == ["depl_1", "sesn_busy", "sesn_new"])
    }

    @Test("@spec CLOUD-1.41: When any kept run of a schedule waits for approval, the Mac shall show the schedule as waiting.")
    func olderRunNeedsApproval() async {
        let config = connection()
        let source = StubSource((0..<8).map { .fixture("sesn_\($0)", created: start + Double($0), deployment: "depl_1") })
        source.set { state in
            for index in 0..<8 { state.phases["sesn_\(index)"] = .finished }
            state.phases["sesn_0"] = .needsApproval
        }
        let store = await started(config, source)
        #expect(store.records.first?.phase == .needsApproval)
        await store.refresh(config.id)
        #expect(source.phaseReads.count == 8)
    }

    @Test("@spec CLOUD-1.43: When another connection reaches a known cloud agent, the Mac shall keep the user's name, pin and hidden choice for it.")
    func choicesFollowTheAgent() async {
        let first = connection(), second = connection()
        let sessions = StubSource([.fixture("sesn_a"), .fixture("sesn_b")])
        let store = store([first.id: sessions, second.id: sessions])
        store.update(connections: [first])
        await store.settle()
        store.rename("Fix login", id: "sesn_a")
        store.setPinned(true, id: "sesn_a")
        store.setHidden(true, id: "sesn_b")
        // Changing credentials means adding a connection and removing the old one.
        store.update(connections: [first, second])
        await store.settle()
        #expect(store.sidebarInputs(knownOrigins: []).rows.count == 1)
        store.update(connections: [second])
        await store.settle()
        #expect(store.record("sesn_a")?.displayName == "Fix login" && store.record("sesn_a")?.isPinned == true)
        #expect(store.hiddenRows(connectionID: second.id).map(\.id) == ["sesn_b"])
        // A later read keeps this connection's own choices.
        store.setHidden(false, id: "sesn_b")
        await store.refresh(second.id)
        #expect(store.hiddenRows(connectionID: second.id).isEmpty)
    }

    @Test("@spec CLOUD-1.44: When two connections reach the same cloud agent and one is unavailable, the Mac shall open it through the other.")
    func opensThroughAWorkingConnection() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = CloudLibrary(defaults: defaults)
        let first = connection(), second = connection()
        try library.save(first, key: "", replacing: nil)
        try library.save(second, key: "", replacing: nil)
        let expiring = StubSource(), working = StubSource()
        for source in [expiring, working] { source.set { $0.deployments = [.fixture()] } }
        let store = store([first.id: expiring, second.id: working])
        store.update(connections: [first, second])
        await store.settle()
        let row = MergedWorktreeList.identity(try #require(store.sidebarInputs(knownOrigins: []).rows.first))
        func opened() async -> String? {
            guard case .attached(let snapshot, _) = await library.chat(rowID: row, agents: store).open() else { return nil }
            return snapshot.binding.assignmentID
        }
        var viewer: AgentChatFeed? = await library.chat(rowID: row, agents: store).open()
        guard case .attached = viewer else { throw ProviderError("Not attached") }
        expiring.set { $0.failure = "Signed out" }
        await store.refresh(first.id)
        #expect(store.connectionID(forRow: row) == second.id)
        // One failed read doesn't move a chat that someone is reading.
        #expect(await opened() == first.id.uuidString)
        withExtendedLifetime(viewer) {}
        viewer = nil
        while await opened() == first.id.uuidString { try await Task.sleep(for: .milliseconds(20)) }
        #expect(await opened() == second.id.uuidString)
        // The chat that is open stays on its connection once both work.
        expiring.set { $0.failure = nil }
        await store.refresh(first.id)
        #expect(await opened() == second.id.uuidString)
    }

    @Test func aPausedScheduleDoesNotPromiseAFirstRun() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = CloudLibrary(defaults: defaults), config = connection(), source = StubSource()
        try library.save(config, key: "", replacing: nil)
        // The provider still lists the runs a paused schedule would have had.
        source.set { $0.deployments = [.fixture(isPaused: true, nextRun: start)] }
        let store = await started(config, source)
        let row = MergedWorktreeList.identity(try #require(store.sidebarInputs(knownOrigins: []).rows.first))
        guard case .attached(let snapshot, _) = await library.chat(rowID: row, agents: store).open() else {
            Issue.record("Not attached")
            return
        }
        #expect(snapshot.items.map(\.text) == ["This schedule hasn’t run yet."])
    }

    @Test("@spec CLOUD-1.49: If a schedule has run but none of its runs are listed, then its chat shall point to Claude Console instead of a first run.")
    func aScheduleWithOnlyArchivedRuns() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = CloudLibrary(defaults: defaults), config = connection(), source = StubSource()
        try library.save(config, key: "", replacing: nil)
        source.set { $0.deployments = [.fixture(nextRun: start + 86_400, lastRun: start)] }
        let store = await started(config, source)
        let row = MergedWorktreeList.identity(try #require(store.sidebarInputs(knownOrigins: []).rows.first))
        guard case .attached(let snapshot, _) = await library.chat(rowID: row, agents: store).open() else {
            Issue.record("Not attached")
            return
        }
        #expect(snapshot.items.map(\.text) == ["There are no runs to show. Look for earlier runs in Claude Console."])
    }

    @Test("@spec CLOUD-1.18: While one cloud connection is unresponsive, the Mac shall keep refreshing the others.")
    func slowConnectionDoesNotBlock() async {
        let slow = connection(), fast = connection()
        let stuck = StubSource(), source = StubSource([.fixture("sesn_a")])
        stuck.set { $0.isGated = true }
        let store = store([slow.id: stuck, fast.id: source])
        store.update(connections: [slow, fast])
        await stuck.waitUntilAsked()
        await store.refresh(fast.id)
        #expect(store.records.map(\.id) == ["sesn_a"])
        let before = source.snapshots.count
        store.tick()
        await store.refresh(fast.id)
        #expect(source.snapshots.count == before + 1)
        #expect(stuck.snapshots.count == 1)
        stuck.release()
        await store.settle()
    }

    @Test("@spec CLOUD-1.19: If AWS sign-in has expired during background discovery, then the Mac shall report it without starting a browser sign-in.")
    func expiredSignIn() async {
        let config = connection()
        let cli = FakeCLIExecutor()
        let client = CloudClient(config, unsavedKey: nil, executor: cli) { _ in throw URLError(.notConnectedToInternet) }
        let store = await started(config, ClaudeCloudAgentSource(client: client))
        #expect(store.failures[config.id]?.contains("sign in") == true)
        #expect(!cli.invocations.isEmpty)
        #expect(cli.invocations.allSatisfy { !$0.args.contains("login") })
    }
}
#endif
