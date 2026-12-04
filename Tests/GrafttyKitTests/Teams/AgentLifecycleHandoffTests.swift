import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@Suite("@spec AGENT-6.203: When checking for provider exits, the host shall leave an absent lifecycle directory absent and reuse unchanged directory listings and decoded events across drains.")
struct AgentLifecycleHandoffTests {
    @Test func missingDirectoryIsEmptyUntilFirstPublication() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let handoff = AgentLifecycleHandoff(directory: directory)

        #expect(try handoff.pending().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        try handoff.publish(event("first"))
        #expect(try handoff.pending().map { $0.1.agentID } == ["first"])
    }

    @Test func repeatedDrainsReuseListingsAndReadOnlyChangedFiles() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: directory) }
        var index = AgentLifecycleHandoff.PendingIndex()
        var listings = 0, reads = 0
        let stableDate: [FileAttributeKey: Any] = [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)]
        func write(_ agentID: String, to file: URL, options: Data.WritingOptions = .atomic) throws {
            try JSONEncoder().encode(event(agentID)).write(to: file, options: options)
            try fm.setAttributes(stableDate, ofItemAtPath: file.path)
        }
        func drain() throws -> [(URL, AgentLifecycleEvent)] {
            try index.pending(in: directory, list: {
                listings += 1
                return try fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: [])
            }, read: {
                reads += 1
                return try Data(contentsOf: $0)
            })
        }

        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let retained = directory.appendingPathComponent("first.json")
        try write("retained", to: retained)
        try fm.setAttributes(stableDate, ofItemAtPath: directory.path)
        for _ in 0..<100 {
            #expect(try drain().map { $0.1.agentID } == ["retained"])
        }
        #expect(listings == 1)
        #expect(reads == 1)

        // Changing file contents in place leaves the directory listing unchanged.
        try write("edited in place", to: retained, options: [])
        #expect(try drain().map { $0.1.agentID } == ["edited in place"])
        #expect(listings == 1)
        #expect(reads == 2)

        try write("new", to: directory.appendingPathComponent("second.json"))
        #expect(try Set(drain().map { $0.1.agentID }) == ["edited in place", "new"])
        #expect(reads == 3)
        try fm.removeItem(at: retained)
        #expect(try drain().map { $0.1.agentID } == ["new"])
        #expect(reads == 3)
    }

    @Test("@spec AGENT-6.204: While team inbox I/O is blocked, the host shall be able to read and retire provider exit files.")
    func recoveryIOCanFinishWhileInboxIOIsBlocked() async throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: directory) }
        let handoff = AgentLifecycleHandoff(directory: directory)
        try handoff.publish(event("exited"))

        let entered = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        async let releasedByRecovery = OffMainIO.run {
            entered.continuation.finish()
            return release.wait(timeout: .now() + 10) == .success
        }
        for await _ in entered.stream {}
        do {
            defer { release.signal() }
            let file = try #require(try await handoff.pendingForRecovery().first?.0)
            await handoff.retire(file)
            #expect(!fm.fileExists(atPath: file.path))
        }
        let finishedBeforeTimeout = await releasedByRecovery
        #expect(finishedBeforeTimeout)
    }

    @Test func unreadablePublicationIsPruned() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: directory) }
        try AgentLifecycleHandoff(directory: directory).publish(event("unreadable"))
        var index = AgentLifecycleHandoff.PendingIndex()
        #expect(try index.pending(in: directory, read: { _ in throw CocoaError(.fileReadNoPermission) }).isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    @Test func validatesCachedDirectoryAndPrunesInvalidPublications() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: directory) }
        let handoff = AgentLifecycleHandoff(directory: directory)
        try handoff.publish(event("valid"))
        let valid = try #require(try handoff.pending().first?.0)
        let link = directory.appendingPathComponent("link.json")
        let malformed = directory.appendingPathComponent("malformed.json")
        let oversized = directory.appendingPathComponent("oversized.json")
        let unpublished = directory.appendingPathComponent("shell.pending")
        try fm.createSymbolicLink(at: link, withDestinationURL: valid)
        try Data("{".utf8).write(to: malformed)
        try Data(repeating: 32, count: 4097).write(to: oversized)
        try Data().write(to: unpublished)

        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        #expect(throws: AttentionFileHandoffError.unsafeDirectory) { try handoff.pending() }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        #expect(try handoff.pending().map { $0.1.agentID } == ["valid"])
        #expect(try Set(fm.contentsOfDirectory(atPath: directory.path)) == [valid.lastPathComponent, unpublished.lastPathComponent])
    }

    private func event(_ agentID: String) -> AgentLifecycleEvent {
        AgentLifecycleEvent(agentID: agentID, assignmentID: UUID(), sessionID: PaneSessionID(), exitCode: 1)
    }
}
