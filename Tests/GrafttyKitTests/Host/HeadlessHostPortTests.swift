import Foundation
import Testing
@testable import GrafttyKit
import GrafttyProtocol

@MainActor
final class PortHostTerminalFake: HostTerminalDriver {
    var live: Set<String> = []
    var inventory: ZmxLauncher.SessionInventory?
    var sessionsCallCount = 0
    var inventoryCallCount = 0
    var duringInventory: (() async throws -> Void)?
    func sessions() async throws -> Set<String> {
        sessionsCallCount += 1
        return live
    }
    func sessionInventory() async throws -> ZmxLauncher.SessionInventory? {
        inventoryCallCount += 1
        if let action = duringInventory {
            duringInventory = nil
            try await action()
        }
        return inventory
    }
    func start(_ configuration: ZmxSpawnConfiguration) async throws { live.insert(configuration.sessionName) }
    func kill(_ session: String) async throws { live.remove(session) }
    func send(_ text: String, to session: String) async throws {}
    func show(_ session: String, lines: Int) async throws -> String { "" }
    func detachAll() {}
}

@MainActor
struct HeadlessHostPortTests {
    @Test("@spec PORTS-5.25: While a headless pane is running, the application shall discover listeners from its current zmx shell subtree, publish them under its session name, retry missing PIDs, and clear bindings when the session closes or its PID disappears.")
    func runtimeTracksSessionPorts() async throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("ports-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = HostConfiguration(stateDirectory: root, runtimeDirectory: root.appendingPathComponent("run"), zmxExecutable: URL(fileURLWithPath: "/bin/true"))
        let state = AppState(repos: [RepoEntry(path: root.path, displayName: "project", worktrees: [WorktreeEntry(path: root.path, branch: "main")])])
        let scanner = PortScanner(runner: StubLsofRunner(output: "node 123 user 3u IPv6 0x0 0t0 TCP [::1]:3000 (LISTEN)"), walker: StubProcessTreeWalker(result: []))
        let terminals = PortHostTerminalFake()
        var runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, initialState: state, portScanner: scanner)
        let session = try await runtime.openWorktree(root.path)
        await runtime.refreshPortBindings()
        #expect(runtime.snapshot().first?.portBindings?[session]?.isEmpty != false)
        let log = runtime.launcher.logFile(forSession: session)
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("pty spawned session=\(session) pid=123\n".utf8).write(to: log)
        await runtime.refreshPortBindings()
        #expect(runtime.snapshot().first?.portBindings?[session]?.first?.port == 3000)
        #expect(runtime.snapshot().first?.portBindings?[session]?.first?.targetHost == "::1")
        let request = WorktreeManagementRequest.openResource(worktreeID: root.path,
            request: .port(3000, host: "localhost", session: session))
        #expect(await runtime.manage(request) == .openResource(.url(URL(string: "http://[::1]:3000/")!)))
        for (host, target) in [("127.0.0.1", session), ("localhost", "other-pane")] {
            let result = await runtime.manage(.openResource(worktreeID: root.path,
                request: .port(3000, host: host, session: target)))
            guard case .error = result else { Issue.record("Opened a different runner listener"); continue }
        }
        // Restart from persisted state while the zmx session survives.
        runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, portScanner: scanner)
        try await runtime.restore()
        #expect(runtime.snapshot().first?.portBindings?[session]?.first?.port == 3000)
        try FileManager.default.removeItem(at: log)
        await runtime.refreshPortBindings()
        #expect(runtime.snapshot().first?.portBindings?[session]?.isEmpty != false)
        try Data("pty spawned session=\(session) pid=123\n".utf8).write(to: log)
        await runtime.refreshPortBindings()
        #expect(runtime.snapshot().first?.portBindings?[session]?.count == 1)
        try await runtime.closePane(target: session)
        #expect(runtime.snapshot().first?.portBindings?[session] == nil)
    }

    @Test func idleRefreshSkipsTerminalQueries() async throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("ports-idle-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = HostConfiguration(stateDirectory: root, runtimeDirectory: root.appendingPathComponent("run"), zmxExecutable: URL(fileURLWithPath: "/bin/true"))
        let state = AppState(repos: [RepoEntry(path: root.path, displayName: "project", worktrees: [WorktreeEntry(path: root.path, branch: "main")])])
        let terminals = PortHostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, initialState: state)
        await runtime.refreshPortBindings()
        await runtime.refreshPortBindings()
        #expect(terminals.sessionsCallCount == 0)
        #expect(terminals.inventoryCallCount == 0)
    }

    @Test func refreshPrefersSessionInventoryOverLogReadsAndHandlesDeadSessionsWithoutExtraCall() async throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("ports-listed-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = HostConfiguration(stateDirectory: root, runtimeDirectory: root.appendingPathComponent("run"), zmxExecutable: URL(fileURLWithPath: "/bin/true"))
        let state = AppState(repos: [RepoEntry(path: root.path, displayName: "project", worktrees: [WorktreeEntry(path: root.path, branch: "main")])])
        let scanner = PortScanner(runner: StubLsofRunner(output: "node 456 user 3u IPv4 0x0 0t0 TCP 127.0.0.1:4000 (LISTEN)"), walker: StubProcessTreeWalker(result: []))
        let terminals = PortHostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, initialState: state, portScanner: scanner)
        let session = try await runtime.openWorktree(root.path)
        terminals.sessionsCallCount = 0
        terminals.inventoryCallCount = 0
        terminals.inventory = ZmxLauncher.SessionInventory(sessions: [session], pids: [session: 456])
        await runtime.refreshPortBindings()
        #expect(terminals.inventoryCallCount == 1)
        #expect(terminals.sessionsCallCount == 0)
        #expect(runtime.snapshot().first?.portBindings?[session]?.first?.port == 4000)
        // Empty inventory (session died) must not trigger a fallback `sessions()` call.
        terminals.inventory = ZmxLauncher.SessionInventory(sessions: [], pids: [:])
        await runtime.refreshPortBindings()
        #expect(terminals.inventoryCallCount == 2)
        #expect(terminals.sessionsCallCount == 0)
        #expect(runtime.snapshot().first?.portBindings?[session]?.isEmpty != false)
    }

    @Test func pageFindsTheServerOfAPaneThatOpenedDuringARefresh() async throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("ports-page-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let second = root.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let config = HostConfiguration(stateDirectory: root, runtimeDirectory: root.appendingPathComponent("run"), zmxExecutable: URL(fileURLWithPath: "/bin/true"))
        let state = AppState(repos: [RepoEntry(path: root.path, displayName: "project", worktrees: [
            WorktreeEntry(path: root.path, branch: "main"), WorktreeEntry(path: second.path, branch: "second"),
        ])])
        let scanner = PortScanner(runner: StubLsofRunner(output: "node 456 user 3u IPv4 0x0 0t0 TCP 127.0.0.1:4000 (LISTEN)"), walker: StubProcessTreeWalker(result: []))
        let terminals = PortHostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, initialState: state, portScanner: scanner)
        let first = try await runtime.openWorktree(root.path)
        terminals.inventory = ZmxLauncher.SessionInventory(sessions: [first], pids: [first: 123])
        terminals.duringInventory = {
            let session = try await runtime.openWorktree(second.path)
            terminals.inventory = ZmxLauncher.SessionInventory(sessions: [first, session], pids: [first: 123, session: 456])
        }
        await runtime.refreshPortBindings()

        #expect(await runtime.worktreeListeners.find(second.path)?.bindings.map(\.port) == [4000])
    }

    @Test(.timeLimit(.minutes(1))) func pageFindsAPaneWhoseShellStartedAfterTheRunningRefresh() async throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("ports-late-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let config = HostConfiguration(stateDirectory: root, runtimeDirectory: root.appendingPathComponent("run"), zmxExecutable: URL(fileURLWithPath: "/bin/true"))
        let state = AppState(repos: [RepoEntry(path: root.path, displayName: "project", worktrees: [WorktreeEntry(path: root.path, branch: "main")])])
        let scanner = PortScanner(runner: StubLsofRunner(output: "node 456 user 3u IPv4 0x0 0t0 TCP 127.0.0.1:4000 (LISTEN)"), walker: StubProcessTreeWalker(result: []))
        let terminals = PortHostTerminalFake()
        let runtime = try HeadlessHostRuntime(configuration: config, terminals: terminals, initialState: state, portScanner: scanner)
        let session = try await runtime.openWorktree(root.path)
        terminals.inventory = ZmxLauncher.SessionInventory(sessions: [session], pids: [:])
        var lookup: Task<[UInt16]?, Never>?
        terminals.duringInventory = {
            lookup = Task { await runtime.worktreeListeners.find(root.path)?.bindings.map(\.port) }
            while runtime.portScanWaiters.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
            terminals.duringInventory = { terminals.inventory = ZmxLauncher.SessionInventory(sessions: [session], pids: [session: 456]) }
        }
        await runtime.refreshPortBindings()
        #expect(await lookup?.value == [4000])
    }

    @Test func logPIDCacheHandlesPartialLineWritesAndRemovals() throws {
        let root = URL(fileURLWithPath: "/tmp").appendingPathComponent("ports-cache-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let log = root.appendingPathComponent("graftty-12345678.log")
        try Data("pty spawned session=graftty-12345678 pid=111\n".utf8).write(to: log)
        let cache = ZmxPIDLookup.LogPIDCache()
        #expect(cache.shellPID(logFile: log, sessionName: "graftty-12345678") == 111)
        #expect(cache.shellPID(logFile: log, sessionName: "graftty-12345678") == 111)
        #expect(cache.fullReadCountForTesting == 1)
        // Write first half of a new pty spawned line without a trailing newline.
        let handle = try FileHandle(forWritingTo: log)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("pty spawned session=graftty-12345678 ".utf8))
        try handle.close()
        #expect(cache.shellPID(logFile: log, sessionName: "graftty-12345678") == 111)
        #expect(cache.fullReadCountForTesting == 1)
        // Finish writing the split line; scannedOffset stayed before the partial line.
        let handle2 = try FileHandle(forWritingTo: log)
        try handle2.seekToEnd()
        try handle2.write(contentsOf: Data("pid=222\n".utf8))
        try handle2.close()
        #expect(cache.shellPID(logFile: log, sessionName: "graftty-12345678") == 222)
        #expect(cache.fullReadCountForTesting == 1)
        try FileManager.default.removeItem(at: log)
        #expect(cache.shellPID(logFile: log, sessionName: "graftty-12345678") == nil)
    }
}
