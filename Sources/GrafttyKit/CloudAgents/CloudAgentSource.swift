#if os(macOS)
import Foundation
import GrafttyProtocol

struct CloudAgentSession: Codable, Sendable, Equatable {
    enum Status: String, Codable, Sendable { case rescheduling, running, idle, terminated }

    let id: String
    let title: String?
    let status: Status
    let createdAt: Date
    let updatedAt: Date
    let agentID: String?
    let agentName: String?
    /// Repository URLs in the order the provider lists them.
    let repositories: [String]
    let deploymentID: String?
}

/// A saved agent setup that can start sessions on a schedule.
struct CloudAgentDeployment: Codable, Sendable, Equatable {
    let id: String
    let name: String
    let agentID: String
    let isPaused: Bool
    let pausedByError: Bool
    let isScheduled: Bool
    let nextRun: Date?
    let repositories: [String]
}

/// A scheduled run that never produced a session.
struct CloudAgentFailedRun: Codable, Sendable, Equatable {
    let deploymentID: String
    let createdAt: Date
    let message: String
}

struct CloudAgentSnapshot: Sendable, Equatable {
    var sessions: [CloudAgentSession]
    /// Nil when this part couldn't be read. Empty means there are none.
    var deployments: [CloudAgentDeployment]?
    var failedRuns: [CloudAgentFailedRun]?
}

/// Optional features. Menus and settings read these instead of testing the provider.
enum CloudAgentCapability: Sendable, Hashable { case schedules, agentFilter, interrupt, files }

/// One provider's cloud agents. Everything above this is provider-neutral.
protocol CloudAgentSource: Sendable {
    var capabilities: Set<CloudAgentCapability> { get }
    /// A full read scans every page. Otherwise it reads the newest page and
    /// refreshes the given sessions individually when that page lacks them.
    func snapshot(full: Bool, refreshing ids: Set<String>) async throws -> CloudAgentSnapshot
    func phase(of session: CloudAgentSession) async throws -> CloudAgentPhase
}
#endif
