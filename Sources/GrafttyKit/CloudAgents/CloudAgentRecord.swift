#if os(macOS)
import Foundation
import GrafttyProtocol

/// The user's choices for one cloud agent. They stay on this Mac.
struct CloudAgentPreferences: Codable, Sendable, Equatable {
    var name: String?
    var isPinned: Bool?
    var isHidden = false
    var isAdopted = false
}

/// One cloud agent as people see it: a session, or a deployment with all its runs.
struct CloudAgentRecord: Codable, Sendable, Equatable, Identifiable {
    enum Kind: Codable, Sendable, Equatable { case session, deployment(isScheduled: Bool) }

    private static let recentActivity: TimeInterval = 14 * 24 * 60 * 60

    let id: String
    let connectionID: UUID
    let kind: Kind
    var title: String
    /// Newest first.
    var runs: [CloudAgentSession]
    var phase: CloudAgentPhase
    var nextRun: Date?
    /// When a schedule last started a run. `runs` lacks that run once it is archived.
    var lastRun: Date?
    var problem: String?
    var isPaused: Bool
    var repositories: [String]
    var agentID: String?
    var lastActivity: Date
    var preferences: CloudAgentPreferences

    var isPinned: Bool { preferences.isPinned ?? (kind == .deployment(isScheduled: true)) }
    var displayName: String { preferences.name ?? title }

    func isVisible(now: Date, hiddenAgents: Set<String>) -> Bool {
        guard !preferences.isHidden, agentID.map(hiddenAgents.contains) != true else { return false }
        return isPinned || preferences.isAdopted || now.timeIntervalSince(lastActivity) <= Self.recentActivity
    }
}

/// Turns what a provider returned into records, keeping what a partial or
/// failed read could not confirm.
enum CloudAgentFolding {
    static let runFailed = "A run couldn’t start"
    static let pausedByError = "Schedule paused after an error"
    static let keptRuns = 10
    private static let nameLimit = 80

    static func records(from snapshot: CloudAgentSnapshot, isFull: Bool, previous: [CloudAgentRecord],
                        phases: [String: CloudAgentPhase], connectionID: UUID) -> [CloudAgentRecord] {
        let previous = previous.filter { $0.kind != .session || !snapshot.gone.contains($0.id) }.map { record in
            var record = record
            record.runs.removeAll { snapshot.gone.contains($0.id) }
            return record
        }
        let known = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let deployments = Dictionary((snapshot.deployments ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let runs = Dictionary(grouping: snapshot.sessions.filter { $0.deploymentID != nil }, by: { $0.deploymentID ?? "" })

        var records = snapshot.sessions.filter { $0.deploymentID == nil }.map {
            session($0, previous: known[$0.id], phase: phase(of: $0, in: phases), connectionID: connectionID)
        }
        for id in Set(deployments.keys).union(runs.keys) {
            records.append(deployment(id, deployments[id], runs: runs[id] ?? [], snapshot: snapshot, isFull: isFull,
                                      previous: known[id], phases: phases, connectionID: connectionID))
        }
        let found = Set(records.map(\.id))
        records += previous.filter { record in
            guard !found.contains(record.id) else { return false }
            return !isFull || record.isPinned || record.preferences.isAdopted
                || (snapshot.deployments == nil && record.kind != .session)
        }.map { record in
            guard snapshot.deployments != nil, record.kind != .session else { return record }
            var archived = record
            archived.nextRun = nil
            archived.problem = nil
            archived.isPaused = false
            return archived
        }
        return records.sorted { ($1.lastActivity, $0.id) < ($0.lastActivity, $1.id) }
    }

    private static func session(_ session: CloudAgentSession, previous: CloudAgentRecord?, phase: CloudAgentPhase,
                                connectionID: UUID) -> CloudAgentRecord {
        CloudAgentRecord(id: session.id, connectionID: connectionID, kind: .session, title: title(of: session),
                         runs: [session], phase: phase, nextRun: nil, problem: nil, isPaused: false,
                         repositories: session.repositories, agentID: session.agentID, lastActivity: session.updatedAt,
                         preferences: previous?.preferences ?? .init())
    }

    private static func deployment(_ id: String, _ deployment: CloudAgentDeployment?, runs found: [CloudAgentSession],
                                   snapshot: CloudAgentSnapshot, isFull: Bool, previous: CloudAgentRecord?,
                                   phases: [String: CloudAgentPhase], connectionID: UUID) -> CloudAgentRecord {
        let foundIDs = Set(found.map(\.id))
        let earlier = isFull ? [] : (previous?.runs ?? []).filter { !foundIDs.contains($0.id) }
        let all = (found + earlier).sorted { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }
        let runs = all.enumerated().filter { $0.offset < keptRuns || Self.phase(of: $0.element, in: phases) == .needsApproval }.map(\.element)
        // The provider lists every deployment that isn't archived. A list that couldn't be read says nothing.
        let isArchived = deployment == nil && snapshot.deployments != nil
        let nextRun = deployment.map(\.nextRun) ?? (isArchived ? nil : previous?.nextRun)
        let lastRun = deployment.map(\.lastRun) ?? previous?.lastRun

        let phase: CloudAgentPhase = if runs.contains(where: { Self.phase(of: $0, in: phases) == .needsApproval }) { .needsApproval }
            else { runs.first.map { Self.phase(of: $0, in: phases) } ?? .finished }
        return CloudAgentRecord(
            id: id, connectionID: connectionID,
            kind: deployment.map { .deployment(isScheduled: $0.isScheduled) } ?? previous?.kind ?? .deployment(isScheduled: false),
            title: deployment.flatMap { cleaned($0.name) } ?? previous?.title ?? runs.first.map(title) ?? fallbackName,
            runs: runs, phase: phase, nextRun: nextRun, lastRun: lastRun,
            problem: isArchived ? nil : problem(id, deployment, newestRun: [runs.first?.createdAt, lastRun].compactMap { $0 }.max(), failedRuns: snapshot.failedRuns,
                                                previous: previous?.problem),
            isPaused: deployment?.isPaused ?? (isArchived ? false : previous?.isPaused ?? false),
            repositories: deployment?.repositories ?? previous?.repositories ?? runs.first?.repositories ?? [],
            agentID: deployment?.agentID ?? previous?.agentID ?? runs.first?.agentID,
            lastActivity: runs.map(\.updatedAt).max() ?? nextRun ?? .distantPast,
            preferences: previous?.preferences ?? .init())
    }

    private static func problem(_ id: String, _ deployment: CloudAgentDeployment?, newestRun: Date?,
                                failedRuns: [CloudAgentFailedRun]?, previous: String?) -> String? {
        if deployment?.pausedByError ?? (previous == pausedByError) { return pausedByError }
        guard let failedRuns else { return previous == runFailed ? previous : nil }
        let failed = failedRuns.contains { $0.deploymentID == id && $0.createdAt > newestRun ?? .distantPast }
        return failed ? runFailed : nil
    }

    private static func phase(of session: CloudAgentSession, in phases: [String: CloudAgentPhase]) -> CloudAgentPhase {
        switch session.status {
        case .terminated: .ended
        case .running, .rescheduling: phases[session.id] ?? .working
        case .idle: phases[session.id] ?? .finished
        }
    }

    private static let fallbackName = "Cloud agent"

    private static func title(of session: CloudAgentSession) -> String {
        cleaned(session.title) ?? cleaned(session.agentName) ?? fallbackName
    }

    /// One short line, or nil when nothing readable is left.
    private static func cleaned(_ name: String?) -> String? {
        let line = (name ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.isEmpty ? nil : String(line.prefix(nameLimit))
    }
}
#endif
