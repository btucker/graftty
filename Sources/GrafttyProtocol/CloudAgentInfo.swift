import Foundation

/// What a cloud agent is doing, whichever provider runs it.
public enum CloudAgentPhase: String, Codable, Sendable, Hashable {
    case working, needsApproval, budgetReached, finished, ended
}

/// Present on a row that runs at a cloud provider instead of on a host.
public struct CloudAgentInfo: Codable, Sendable, Hashable {
    /// The agent's provider, such as `claude`, which picks its icon.
    public var provider: String
    public var phase: CloudAgentPhase
    public var nextRun: Date?
    public var isPaused: Bool
    public var problem: String?
    /// True when its connection failed the last read. Only browsers read this; the Mac tracks it per project.
    public var isUnavailable: Bool?

    public init(provider: String, phase: CloudAgentPhase, nextRun: Date?, isPaused: Bool, problem: String?) {
        self.provider = provider
        self.phase = phase
        self.nextRun = nextRun
        self.isPaused = isPaused
        self.problem = problem
    }
}
