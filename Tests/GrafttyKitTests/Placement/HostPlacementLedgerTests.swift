import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

@Suite @MainActor
struct HostPlacementLedgerTests {
    private let now = Date(timeIntervalSince1970: 1000)
    private var demand: HostPlacementDemand { .init(architecture: "arm64", cpus: 2, memoryBytes: 4 * 1024 * 1024 * 1024, diskBytes: 1024 * 1024 * 1024) }
    private func owner(_ byte: UInt8 = 1) throws -> RemoteMacConnectionSummary.ID {
        .init(deviceID: .init(value: "parent"), fingerprint: try .init(rawBytes: Data(repeating: byte, count: 32)))
    }
    private func intent(_ name: String = "task") -> HostPlacementIntent {
        .init(repositoryID: "/project", worktreeName: name, branchName: name, demand: demand)
    }
    private func sample() -> HostResourceSnapshot {
        .init(sampledAt: 999, architecture: "arm64", operatingSystem: "linux", cpuCount: 4, cpuUtilization: 0.1,
              memoryTotalBytes: 16 << 30, memoryAvailableBytes: 12 << 30, diskPath: "/project", diskAvailableBytes: 100 << 30,
              activeWorktrees: 0, pendingWorktreeOperations: 0, pendingPlacements: 0)
    }
    private func file() -> URL { URL.temporaryDirectory.appendingPathComponent("placement-\(UUID())/ledger.json") }

    @Test("@spec REMOTE-31.8: When concurrent or retried placement requests are accepted, the application shall reserve capacity and reuse operation identities to avoid duplicate allocations.")
    func durableAdmissionAccountsForConcurrentDemandAndRetries() throws {
        let url = file(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let ledger = try HostPlacementLedger(fileURL: url)
        let id = UUID()
        let first = try ledger.admit(operationID: id, owner: owner(), intent: intent(), sample: sample(), at: now)
        #expect(first.state == .preparing)
        #expect(ledger.pendingCount == 1)
        #expect(try ledger.admit(operationID: id, owner: owner(), intent: intent(), sample: nil, at: now) == first)
        #expect(throws: (any Error).self) {
            try ledger.admit(operationID: UUID(), owner: owner(), intent: intent("second"), sample: sample(), at: now)
        }
        let restored = try HostPlacementLedger(fileURL: url)
        #expect(try restored.status(operationID: id, owner: owner())?.state == .outcomeUnknown)
        #expect(restored.pendingCount == 1)
        #expect(throws: (any Error).self) {
            try restored.admit(operationID: UUID(), owner: owner(), intent: intent("third"), sample: sample(), at: now)
        }
    }

    @Test("@spec REMOTE-29.9: When a host begins draining for a provider interruption, it shall durably retain one operation and its managed placements, reject new admission across restarts, preserve existing retries, and never extend the earliest observed deadline.")
    func drainPersistsAdmissionBarrierAndEarliestDeadline() throws {
        let url = file(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let ledger = try HostPlacementLedger(fileURL: url)
        let id = UUID()
        let admitted = try ledger.admit(operationID: id, owner: owner(), intent: intent(), sample: sample(), at: now)
        let notice = HostInterruptionNotice(provider: "test-cloud", eventID: "notice-1", action: .terminate, deadline: now.addingTimeInterval(120))
        let drain = try ledger.beginDrain(notice, at: now)
        #expect(drain.placements == [admitted])
        #expect(try ledger.admit(operationID: id, owner: owner(), intent: intent(), sample: nil, at: now) == admitted)
        #expect(throws: (any Error).self) {
            _ = try ledger.admit(operationID: UUID(), owner: owner(), intent: intent("new"), sample: sample(), at: now)
        }
        let restored = try HostPlacementLedger(fileURL: url)
        #expect(restored.drain == drain)
        let later = HostInterruptionNotice(provider: "test-cloud", eventID: "notice-2", action: .stop, deadline: now.addingTimeInterval(180))
        #expect(try restored.beginDrain(later, at: now).deadline == notice.deadline)
        let earlier = HostInterruptionNotice(provider: "test-cloud", eventID: "notice-3", action: .stop, deadline: now.addingTimeInterval(30))
        let updated = try restored.beginDrain(earlier, at: now)
        #expect(updated.operationID == drain.operationID)
        #expect(updated.deadline == earlier.deadline)
        #expect(throws: (any Error).self) {
            _ = try restored.admit(operationID: UUID(), owner: owner(), intent: intent("after-restart"), sample: sample(), at: now)
        }
    }

    @Test("@spec GIT-2.24: When the application accepts a request to open a project in a Dev Container, the application shall treat the project as used with a Dev Container from then on, including after the host restarts and after the worktree is deleted.",
          arguments: [true, false])
    func remembersProjectsUsedWithADevContainer(container: Bool) throws {
        let url = file(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let project = "/project-" + UUID().uuidString
        let intent = HostPlacementIntent(repositoryID: project, worktreeName: "task", branchName: "task", demand: demand,
                                         devContainer: container ? .init() : nil)
        var sample = sample()
        sample.diskPath = project
        let projects = DevContainerProjects()
        _ = try HostPlacementLedger(fileURL: url, containerProjects: projects)
            .admit(operationID: UUID(), owner: owner(), intent: intent, sample: sample, at: now)
        #expect(projects.contains(project) == container)
        try HostPlacementLedger(fileURL: url).releaseDeletedWorktree(intent.worktreePath)
        let restarted = DevContainerProjects()
        _ = try HostPlacementLedger(fileURL: url, containerProjects: restarted)
        #expect(restarted.contains(project) == container)
    }

    @Test func drainPersistenceFailureStillRejectsAdmissionInMemory() throws {
        let url = file(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let ledger = try HostPlacementLedger(fileURL: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let notice = HostInterruptionNotice(provider: "test-cloud", eventID: "notice", action: .stop, deadline: now)
        #expect(throws: (any Error).self) { try ledger.beginDrain(notice, at: now) }
        #expect(ledger.drain != nil)
        #expect(throws: (any Error).self) {
            _ = try ledger.admit(operationID: UUID(), owner: owner(), intent: intent(), sample: sample(), at: now)
        }
    }

    @Test func identityAndIntentCannotBeReplacedOnRetry() throws {
        let url = file(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let ledger = try HostPlacementLedger(fileURL: url); let id = UUID()
        _ = try ledger.admit(operationID: id, owner: owner(), intent: intent(), sample: sample(), at: now)
        #expect(throws: (any Error).self) { try ledger.status(operationID: id, owner: owner(2)) }
        #expect(throws: (any Error).self) { try ledger.admit(operationID: id, owner: owner(2), intent: intent(), sample: sample(), at: now) }
        #expect(throws: (any Error).self) { try ledger.admit(operationID: id, owner: owner(), intent: intent("changed"), sample: sample(), at: now) }
    }

    @Test func completedResultSurvivesRestartAndDeletionKeepsTombstone() throws {
        let url = file(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let ledger = try HostPlacementLedger(fileURL: url); let id = UUID()
        _ = try ledger.admit(operationID: id, owner: owner(), intent: intent(), sample: sample(), at: now)
        try ledger.complete(operationID: id, worktreeID: "/project/.worktrees/task", paneID: "pane")
        let restored = try HostPlacementLedger(fileURL: url)
        #expect(try restored.status(operationID: id, owner: owner())?.paneID == "pane")
        try restored.releaseDeletedWorktree("/project/.worktrees/task")
        #expect(try restored.admit(operationID: id, owner: owner(), intent: intent(), sample: nil, at: now).state == .released)
        _ = try restored.admit(operationID: UUID(), owner: owner(), intent: intent("next"), sample: sample(), at: now)
    }

    @Test func rejectsUnknownStaleAndWrongFilesystemWithoutWriting() throws {
        let url = file(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let ledger = try HostPlacementLedger(fileURL: url)
        var stale = sample(); stale.sampledAt = 800
        var wrongPath = sample(); wrongPath.diskPath = "/elsewhere"
        for sample in [nil, stale, wrongPath] {
            #expect(throws: (any Error).self) { try ledger.admit(operationID: UUID(), owner: owner(), intent: intent(), sample: sample, at: now) }
        }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func persistenceFailureDoesNotReserveInMemoryAndCorruptionFailsClosed() throws {
        let url = file(); defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let ledger = try HostPlacementLedger(fileURL: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        #expect(throws: (any Error).self) { try ledger.admit(operationID: UUID(), owner: owner(), intent: intent(), sample: sample(), at: now) }
        #expect(ledger.pendingCount == 0)
        try FileManager.default.removeItem(at: url)
        try Data("{bad".utf8).write(to: url)
        #expect(throws: (any Error).self) { try HostPlacementLedger(fileURL: url) }
        #expect(try String(contentsOf: url, encoding: .utf8) == "{bad")
    }
}
