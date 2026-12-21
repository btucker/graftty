import Foundation

/// The parent only sends source after the destination has reserved a slot.
/// IDs are minted by the receiving host and cannot create a job by replay.
public enum ComputeRequest: Codable, Sendable, Equatable {
    case probe
    case reserve(origin: String, base: String, system: String?, architecture: String?)
    case start(UUID, ComputeSnapshot, directory: String, arguments: [String])
    case status(UUID)
}

public struct ComputeSnapshot: Codable, Sendable, Equatable {
    public let base: String
    public let tree: String
    public let patch: Data
    public init(base: String, tree: String, patch: Data) {
        self.base = base
        self.tree = tree
        self.patch = patch
    }
}

public struct ComputeResult: Codable, Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data
    public init(exitCode: Int32, stdout: Data, stderr: Data) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public enum ComputeReply: Codable, Sendable, Equatable {
    case available(origins: [String], system: String, architecture: String)
    case reserved(UUID)
    case running
    case finished(ComputeResult)
    case unavailable(String)
}
