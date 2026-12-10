import Foundation
import Testing
@testable import GrafttyKit

@Suite("CodexAppServerSessionStorage")
struct CodexAppServerSessionStorageTests {
    func makeStorage() throws -> CodexAppServerSessionStorage {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-codex-app-server-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return CodexAppServerSessionStorage(rootDirectory: dir)
    }

    func record(
        teamID: String = "/repo",
        worktree: String = "/repo/.worktrees/alice",
        paneSessionName: String = "graftty-aaaaaaaa",
        socketPath: String = "/tmp/graftty.sock",
        realBinaryPath: String = "/usr/local/bin/codex",
        appServerPID: Int32 = 4242,
        appServerProcessStartTimeMicroseconds: Int64? = 1_700_000_123_456_789,
        ownerPID: Int32? = nil,
        ownerProcessStartTimeMicroseconds: Int64? = nil,
        registeredAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> CodexAppServerSessionRecord {
        CodexAppServerSessionRecord(
            teamID: teamID,
            worktree: worktree,
            paneSessionName: paneSessionName,
            socketPath: socketPath,
            realBinaryPath: realBinaryPath,
            appServerPID: appServerPID,
            appServerProcessStartTimeMicroseconds: appServerProcessStartTimeMicroseconds,
            ownerPID: ownerPID,
            ownerProcessStartTimeMicroseconds: ownerProcessStartTimeMicroseconds,
            registeredAt: registeredAt
        )
    }

    @Test("Record round-trips by team, worktree, and pane session.")
    func roundTripsByTeamWorktreeAndPane() throws {
        let storage = try makeStorage()
        let original = record()

        try storage.write(original)

        let loaded = try #require(try storage.read(
            teamID: original.teamID,
            worktree: original.worktree,
            paneSessionName: original.paneSessionName
        ))
        #expect(loaded == original)
        let expectedURL = storage.rootDirectory
            .appendingPathComponent(TeamInbox.fileComponent(original.teamID), isDirectory: true)
            .appendingPathComponent("codex-app-servers", isDirectory: true)
            .appendingPathComponent(TeamInbox.fileComponent("\(original.worktree).\(original.paneSessionName)") + ".json")
        #expect(FileManager.default.fileExists(atPath: expectedURL.path))
    }

    @Test("listAll returns records across multiple team directories.")
    func listAllReturnsRecordsAcrossTeams() throws {
        let storage = try makeStorage()
        let first = record(teamID: "team-a", paneSessionName: "pane-a", appServerPID: 1)
        let second = record(teamID: "team-b", paneSessionName: "pane-b", appServerPID: 2)

        try storage.write(first)
        try storage.write(second)

        let all = try storage.listAll().sorted { $0.appServerPID < $1.appServerPID }
        #expect(all == [first, second])
    }

    @Test("@spec PERF-1.52: While a Codex registration file is unchanged, the application shall reuse its decoded record and observe replacements and removals on the next scan.")
    func registrationIndexTracksFileReplacement() throws {
        let storage = try makeStorage()
        defer { try? FileManager.default.removeItem(at: storage.rootDirectory) }
        let writer = CodexAppServerSessionStorage(rootDirectory: storage.rootDirectory)
        let first = record(appServerPID: 123)
        let second = record(appServerPID: 456)
        var reads = 0
        func scan() throws -> [CodexAppServerSessionRecord] {
            try storage.listAll { file in
                reads += 1
                return try Data(contentsOf: file)
            }
        }

        try writer.write(first)
        #expect(try scan() == [first])
        #expect(try scan() == [first])
        #expect(reads == 1)
        try writer.write(second)
        #expect(try scan() == [second])
        #expect(reads == 2)
        try writer.delete(teamID: second.teamID, worktree: second.worktree, paneSessionName: second.paneSessionName)
        #expect(try scan().isEmpty)
    }

    @Test("delete is idempotent and removes only the addressed record.")
    func deleteIsIdempotentAndTargeted() throws {
        let storage = try makeStorage()
        let first = record(paneSessionName: "pane-a", appServerPID: 1)
        let second = record(paneSessionName: "pane-b", appServerPID: 2)
        let third = record(teamID: "other-team", paneSessionName: "pane-a", appServerPID: 3)

        try storage.write(first)
        try storage.write(second)
        try storage.write(third)

        try storage.delete(teamID: first.teamID, worktree: first.worktree, paneSessionName: first.paneSessionName)
        try storage.delete(teamID: first.teamID, worktree: first.worktree, paneSessionName: first.paneSessionName)

        #expect(try storage.read(
            teamID: first.teamID,
            worktree: first.worktree,
            paneSessionName: first.paneSessionName
        ) == nil)
        let remaining = try storage.listAll().sorted { $0.appServerPID < $1.appServerPID }
        #expect(remaining == [second, third])
    }

    @Test("cleanup removes records for dead app-server PIDs.")
    func cleanupRemovesDeadPID() throws {
        let storage = try makeStorage()
        let stale = record(appServerPID: 100)
        try storage.write(stale)

        try storage.cleanupStale(isAlive: { _ in false }, processStartTimeMicroseconds: { _ in nil })

        #expect(try storage.listAll().isEmpty)
    }

    @Test("cleanup removes records when process identity differs.")
    func cleanupRemovesProcessIdentityMismatch() throws {
        let storage = try makeStorage()
        let stale = record(appServerPID: 100, appServerProcessStartTimeMicroseconds: 10)
        try storage.write(stale)

        try storage.cleanupStale(isAlive: { _ in true }, processStartTimeMicroseconds: { _ in 20 })

        #expect(try storage.listAll().isEmpty)
    }

    @Test("cleanup keeps live records with matching process identity.")
    func cleanupKeepsLiveMatchingIdentity() throws {
        let storage = try makeStorage()
        let live = record(appServerPID: 100, appServerProcessStartTimeMicroseconds: 10)
        try storage.write(live)

        try storage.cleanupStale(isAlive: { _ in true }, processStartTimeMicroseconds: { _ in 10 })

        #expect(try storage.listAll() == [live])
    }

    @Test("cleanup keeps live records with no stored process identity.")
    func cleanupKeepsLiveNilStoredProcessIdentity() throws {
        let storage = try makeStorage()
        let live = record(appServerPID: 100, appServerProcessStartTimeMicroseconds: nil)
        try storage.write(live)

        try storage.cleanupStale(isAlive: { _ in true }, processStartTimeMicroseconds: { _ in nil })

        #expect(try storage.listAll() == [live])
    }

    @Test("""
    @spec TEAM-10.15: When a wrapped Codex session loses its owning wrapper, the application shall stop its still-running app-server after verifying both process identities and that a Codex process owns the registered socket and retain its record until the server exits.
    """)
    func orphanedServerIsTerminatedOnlyWithMatchingIdentity() throws {
        let storage = try makeStorage()
        defer { try? FileManager.default.removeItem(at: storage.rootDirectory) }
        let orphan = record(appServerPID: 200, appServerProcessStartTimeMicroseconds: 20,
                            ownerPID: 100, ownerProcessStartTimeMicroseconds: 10)
        try storage.write(orphan)
        var terminated: [Int32] = []
        var serverAlive = true
        var socketVerified = false

        func runCleanup() {
            CodexAppServerSessionMonitor.cleanupOrphans(
                storage: storage,
                processStartTimeMicroseconds: { pid in pid == 200 && serverAlive ? 20 : nil },
                isAlive: { _ in false },
                terminate: { pid, _ in terminated.append(pid) },
                verifyServer: { socketVerified && $0.socketPath == orphan.socketPath && $0.appServerPID == 200 }
            )
        }

        runCleanup()
        #expect(terminated.isEmpty)
        #expect(try storage.listAll() == [orphan])

        socketVerified = true
        runCleanup()

        #expect(terminated == [200])
        #expect(try storage.listAll() == [orphan])

        serverAlive = false
        runCleanup()

        #expect(try storage.listAll().isEmpty)
    }

    @Test("Orphan cleanup preserves a live owner and never signals a reused server PID.")
    func orphanCleanupChecksBothIdentities() throws {
        let storage = try makeStorage()
        defer { try? FileManager.default.removeItem(at: storage.rootDirectory) }
        let liveOwner = record(paneSessionName: "live", appServerPID: 200,
                               appServerProcessStartTimeMicroseconds: 20,
                               ownerPID: 100, ownerProcessStartTimeMicroseconds: 10)
        let reusedServer = record(paneSessionName: "reused", appServerPID: 201,
                                  appServerProcessStartTimeMicroseconds: 21,
                                  ownerPID: 101, ownerProcessStartTimeMicroseconds: 11)
        try storage.write(liveOwner)
        try storage.write(reusedServer)
        var terminated: [Int32] = []

        CodexAppServerSessionMonitor.cleanupOrphans(
            storage: storage,
            processStartTimeMicroseconds: { pid in
                switch pid {
                case 100: 10
                case 101: nil
                case 201: 22
                default: nil
                }
            },
            isAlive: { _ in false },
            terminate: { pid, _ in terminated.append(pid) }
        )

        #expect(terminated.isEmpty)
        #expect(try storage.listAll() == [liveOwner])
    }

    @Test("Orphan cleanup preserves a replacement record registered during the sweep.")
    func orphanCleanupDoesNotDeleteReplacement() throws {
        let storage = try makeStorage()
        defer { try? FileManager.default.removeItem(at: storage.rootDirectory) }
        let orphan = record(appServerPID: 200, appServerProcessStartTimeMicroseconds: 20,
                            ownerPID: 100, ownerProcessStartTimeMicroseconds: 10)
        let replacement = record(appServerPID: 201, appServerProcessStartTimeMicroseconds: 21,
                                 ownerPID: 101, ownerProcessStartTimeMicroseconds: 11)
        try storage.write(orphan)

        CodexAppServerSessionMonitor.cleanupOrphans(
            storage: storage,
            processStartTimeMicroseconds: { pid in
                if pid == 200 {
                    try! storage.write(replacement)
                }
                return nil
            },
            isAlive: { _ in false },
            terminate: { _, _ in }
        )

        #expect(try storage.listAll() == [replacement])
    }
}
