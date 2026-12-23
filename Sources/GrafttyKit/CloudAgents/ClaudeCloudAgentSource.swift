#if os(macOS)
import Foundation
import GrafttyProtocol

/// Reads Claude Platform sessions and deployments. It never changes them.
struct ClaudeCloudAgentSource: CloudAgentSource {
    private static let maxPages = 20
    private static let maxConcurrentReads = 6

    private let client: CloudClient
    let capabilities: Set<CloudAgentCapability> = [.schedules, .agentFilter, .interrupt, .files]

    init(client: CloudClient) { self.client = client }

    func snapshot(full: Bool, refreshing ids: Set<String>) async throws -> CloudAgentSnapshot {
        async let deployments = try? deployments()
        async let failedRuns = try? failedRuns()
        var sessions = try await client.rows("sessions", query: ["limit": "100", "order": "desc"],
                                             maxPages: full ? Self.maxPages : 1).compactMap(Self.session)
        sessions += try await refresh(ids.subtracting(sessions.map(\.id)))
        let snapshot = await CloudAgentSnapshot(sessions: sessions, deployments: deployments, failedRuns: failedRuns)
        // A cancelled read must not look like a workspace without schedules.
        try Task.checkCancellation()
        return snapshot
    }

    func phase(of session: CloudAgentSession) async throws -> CloudAgentPhase {
        guard session.status != .terminated else { return .ended }
        let newest = try await client.rows("sessions/\(session.id)/events", query: ["order": "desc", "limit": "100"], maxPages: 1)
        var history = CloudHistory()
        for event in newest.reversed() { _ = history.apply(event) }
        if history.ended { return .ended }
        // The asking event may be older than this page, but the stop reason isn't.
        if !history.pending.isEmpty || history.stopReason == "requires_action" { return .needsApproval }
        guard session.status == .idle else { return .working }
        return history.stopReason == "budget_reached" ? .budgetReached : .finished
    }

    private func refresh(_ ids: Set<String>) async throws -> [CloudAgentSession] {
        var remaining = ids.sorted()[...]
        return try await withThrowingTaskGroup(of: CloudAgentSession?.self) { group in
            func startNext() {
                guard let id = remaining.popFirst() else { return }
                group.addTask { try await client.session(id).flatMap(Self.session) }
            }
            for _ in 0..<Self.maxConcurrentReads { startNext() }
            var found: [CloudAgentSession] = []
            while let session = try await group.next() {
                if let session { found.append(session) }
                startNext()
            }
            return found
        }
    }

    private func deployments() async throws -> [CloudAgentDeployment] {
        try await client.rows("deployments", query: ["limit": "100"], maxPages: Self.maxPages).compactMap(Self.deployment)
    }

    private func failedRuns() async throws -> [CloudAgentFailedRun] {
        try await client.rows("deployment_runs", query: ["has_error": "true", "limit": "100"], maxPages: 1).compactMap(Self.failedRun)
    }

    // MARK: Provider JSON

    private static func session(_ row: [String: Any]) -> CloudAgentSession? {
        guard let id = validID(row["id"]), row["archived_at"] as? String == nil,
              let status = (row["status"] as? String).flatMap(CloudAgentSession.Status.init(rawValue:)),
              let created = date(row["created_at"]) else { return nil }
        let agent = row["agent"] as? [String: Any]
        return CloudAgentSession(id: id, title: row["title"] as? String, status: status, createdAt: created,
                                 updatedAt: date(row["updated_at"]) ?? created,
                                 agentID: agent?["id"] as? String, agentName: agent?["name"] as? String,
                                 repositories: repositories(row), deploymentID: row["deployment_id"] as? String)
    }

    private static func deployment(_ row: [String: Any]) -> CloudAgentDeployment? {
        guard let id = validID(row["id"]), row["archived_at"] as? String == nil,
              let agent = (row["agent"] as? [String: Any])?["id"] as? String else { return nil }
        let schedule = row["schedule"] as? [String: Any]
        let paused = row["paused_reason"] as? [String: Any]
        return CloudAgentDeployment(id: id, name: row["name"] as? String ?? id, agentID: agent,
                                    isPaused: row["status"] as? String == "paused",
                                    pausedByError: paused?["type"] as? String == "error",
                                    isScheduled: schedule != nil,
                                    nextRun: (schedule?["upcoming_runs_at"] as? [Any])?.first.flatMap(date),
                                    repositories: repositories(row))
    }

    private static func failedRun(_ row: [String: Any]) -> CloudAgentFailedRun? {
        guard let deployment = validID(row["deployment_id"]), let created = date(row["created_at"]),
              let error = row["error"] as? [String: Any] else { return nil }
        return CloudAgentFailedRun(deploymentID: deployment, createdAt: created,
                                   message: error["message"] as? String ?? "The scheduled run didn’t start.")
    }

    private static func validID(_ value: Any?) -> String? {
        (value as? String).flatMap { CloudConnection.validID($0) ? $0 : nil }
    }

    private static func date(_ value: Any?) -> Date? { (value as? String).flatMap(CloudHistory.date) }

    private static func repositories(_ row: [String: Any]) -> [String] {
        (row["resources"] as? [[String: Any]] ?? []).compactMap {
            $0["type"] as? String == "github_repository" ? $0["url"] as? String : nil
        }
    }
}
#endif
