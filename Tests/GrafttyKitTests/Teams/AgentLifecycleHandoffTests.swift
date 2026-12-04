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
        let writer = AgentLifecycleHandoff(directory: directory)
        var index = AgentLifecycleHandoff.PendingIndex()
        var listings = 0, reads = 0
        func drain() throws -> [(URL, AgentLifecycleEvent)] {
            try index.pending(in: directory, list: {
                listings += 1
                return try fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: [])
            }, read: {
                reads += 1
                return try Data(contentsOf: $0)
            })
        }

        try writer.publish(event("retained"))
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: directory.path)
        let retained = try #require(try drain().first?.0)
        #expect(try drain().map { $0.1.agentID } == ["retained"])
        #expect(listings == 1)
        #expect(reads == 1)

        // Changing file contents in place leaves the directory listing unchanged.
        try JSONEncoder().encode(event("edited in place")).write(to: retained)
        #expect(try drain().map { $0.1.agentID } == ["edited in place"])
        #expect(listings == 1)
        #expect(reads == 2)

        try writer.publish(event("new"))
        #expect(try Set(drain().map { $0.1.agentID }) == ["edited in place", "new"])
        #expect(reads == 3)
        try fm.removeItem(at: retained)
        #expect(try drain().map { $0.1.agentID } == ["new"])
        #expect(reads == 3)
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
