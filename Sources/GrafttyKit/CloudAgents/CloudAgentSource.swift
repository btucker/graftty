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
    /// When the schedule last started a session, even if that session has since been archived.
    let lastRun: Date?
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
    /// Sessions the provider confirmed are deleted or archived. One that is only missing from a list isn't here.
    var gone: Set<String> = []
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

/// The one place that maps a connection to its provider.
enum CloudAgentSources {
    /// Nil when the provider can't list agents yet, as with Codex Cloud.
    @Sendable static func source(for connection: CloudConnection) -> (any CloudAgentSource)? {
        connection.isCodex ? nil : ClaudeCloudAgentSource(client: CloudClient(connection))
    }
}

extension Collection where Element: Sendable {
    /// Transforms elements at most `limit` at a time. Results arrive in completion order.
    func concurrentCompactMap<Result: Sendable>(
        limit: Int, _ transform: @escaping @Sendable (Element) async throws -> Result?
    ) async throws -> [Result] {
        try await withThrowingTaskGroup(of: Result?.self) { group in
            var remaining = makeIterator()
            for _ in 0..<limit {
                guard let element = remaining.next() else { break }
                group.addTask { try await transform(element) }
            }
            var results: [Result] = []
            while let result = try await group.next() {
                if let result { results.append(result) }
                if let element = remaining.next() { group.addTask { try await transform(element) } }
            }
            return results
        }
    }
}
#endif
