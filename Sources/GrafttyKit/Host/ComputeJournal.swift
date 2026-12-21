import Foundation
import GrafttyProtocol

/// @spec REMOTE-13.97
/// When the agent Mac restarts with pending work, the application shall recover the original host, job, snapshot and assignment without replaying source or arguments.
public struct ComputeReceipt: Codable, Sendable, Equatable {
    public let peer: RemoteMacConnectionSummary.ID
    public let worktree: UUID
    public let snapshot: String
    public let agentID: String?
    public let assignment: UUID?
    public let created: Date

    public init(peer: RemoteMacConnectionSummary.ID, worktree: UUID, snapshot: String,
                agentID: String?, assignment: UUID?, created: Date = Date()) {
        self.peer = peer
        self.worktree = worktree
        self.snapshot = snapshot
        self.agentID = agentID
        self.assignment = assignment
        self.created = created
    }
}

public actor ComputeJournal {
    private let file: JSONFileStore<[UUID: ComputeReceipt]>
    public init(directory: URL) {
        file = .init(fileURL: directory.appendingPathComponent("pending-compute.json"), posixPermissions: 0o600)
    }

    public func pending() throws -> [UUID: ComputeReceipt] { try file.load() ?? [:] }

    public func record(_ id: UUID, receipt: ComputeReceipt) throws {
        var saved = try pending()
        guard saved[id] == nil else { throw CocoaError(.fileWriteFileExists) }
        saved[id] = receipt
        try file.save(saved)
    }

    public func finish(_ id: UUID) throws {
        var saved = try pending()
        saved[id] = nil
        try file.save(saved)
    }
}
