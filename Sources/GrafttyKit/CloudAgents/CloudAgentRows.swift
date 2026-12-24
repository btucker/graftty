#if os(macOS)
import CryptoKit
import Foundation
import GrafttyProtocol

/// What the sidebar needs to list cloud agents beside other hosts' worktrees.
public struct CloudAgentSidebarInputs: Sendable, Equatable {
    public var rows: [WorktreePanes] = []
    public var projects: [SidebarProject] = []
    /// Projects whose connection failed its last read.
    public var unavailableProjects: Set<String> = []

    public init() {}
}

/// What a row's menu needs to know about its cloud agent.
public struct CloudAgentRowDetails: Sendable, Equatable {
    public let id: String
    public let name: String
    public let isPinned: Bool
    /// The newest run's session. Nil for a schedule that hasn't run.
    public let sessionID: String?

    public init(id: String, name: String, isPinned: Bool, sessionID: String?) {
        self.id = id
        self.name = name
        self.isPinned = isPinned
        self.sessionID = sessionID
    }
}

/// Describes cloud agents as worktree rows, with each workspace as their host.
enum CloudAgentRows {
    static func inputs(records: [CloudAgentRecord], connections: [CloudConnection], failedConnections: Set<UUID>,
                       knownOrigins: Set<String>) -> CloudAgentSidebarInputs {
        var result = CloudAgentSidebarInputs()
        var projects: [String: Int] = [:]
        var rows = Set<String>()
        // A working connection describes a shared agent better than a failed one.
        let ordered = connections.filter { !failedConnections.contains($0.id) } + connections.filter { failedConnections.contains($0.id) }
        for connection in ordered {
            let failed = failedConnections.contains(connection.id)
            let host = WorktreeOrigin(deviceID: .init(value: hostID(connection)), deviceLabel: label(connection), relayDepth: 0)
            for record in records where record.connectionID == connection.id {
                guard rows.insert(rowID(record, host)).inserted else { continue }
                let project = project(for: record, connection: connection, host: host, isAvailable: !failed, knownOrigins: knownOrigins)
                if projects[project.id] == nil {
                    projects[project.id] = result.projects.count
                    result.projects.append(project)
                    if failed { result.unavailableProjects.insert(project.id) }
                }
                result.rows.append(row(record, project: project, host: host, provider: connection.isCodex ? "codex" : "claude"))
            }
        }
        return result
    }

    /// The record behind a row's `MergedWorktreeList.identity`.
    static func recordID(forRow identity: String) -> String? {
        identity.split(separator: "\u{0}").last?.split(separator: ":").last.map(String.init)
    }

    /// Stable for one workspace, whichever connection reaches it, without revealing its ID.
    private static func hostID(_ connection: CloudConnection) -> String {
        let destination = connection.isAWS ? [connection.platform, connection.region, connection.workspace] : [connection.platform]
        let digest = SHA256.hash(data: Data(destination.joined(separator: "\n").utf8))
        return "cloud-" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func label(_ connection: CloudConnection) -> String {
        connection.name.isEmpty ? connection.platform : connection.name
    }

    private static func rowID(_ record: CloudAgentRecord, _ host: WorktreeOrigin) -> String { host.deviceID.value + ":" + record.id }

    private static func project(for record: CloudAgentRecord, connection: CloudConnection, host: WorktreeOrigin,
                                isAvailable: Bool, knownOrigins: Set<String>) -> SidebarProject {
        let origin = record.repositories.lazy.compactMap(GitRepositoryOrigin.parse).first { knownOrigins.contains($0.identityKey) }
        // Two connections can share a host, but each one can fail alone. The sidebar joins projects with the same origin.
        let id = [host.deviceID.value, connection.id.uuidString, origin?.identityKey].compactMap { $0 }.joined(separator: ":")
        let name = origin.map { ($0.path as NSString).lastPathComponent } ?? label(connection)
        var project = SidebarProject(id: id, repositoryID: id, name: name, owner: host, isAvailable: isAvailable, originKey: origin?.identityKey)
        if !isAvailable { project.statusLabel = "Not connected" }
        return project
    }

    private static func row(_ record: CloudAgentRecord, project: SidebarProject, host: WorktreeOrigin, provider: String) -> WorktreePanes {
        // The path only identifies the row. There is no folder behind it.
        var row = WorktreePanes(
            path: "graftty-cloud://\(host.deviceID.value)/\(record.id)", displayName: record.displayName, repoDisplayName: project.name,
            repositoryID: project.repositoryID, displayBranch: "", state: .running, isMainCheckout: false, prBadge: nil, stats: nil,
            attentionText: nil, layout: nil, origin: host,
            sidebar: .init(id: rowID(record, host), projectID: project.id, emoji: "☁️", isPinned: record.isPinned,
                           activityTime: record.lastActivity.timeIntervalSinceReferenceDate))
        row.cloud = CloudAgentInfo(provider: provider, phase: record.phase, nextRun: record.nextRun,
                                   isPaused: record.isPaused, problem: record.problem)
        return row
    }
}

extension CloudAgentStore {
    public func sidebarInputs(knownOrigins: Set<String>) -> CloudAgentSidebarInputs {
        CloudAgentRows.inputs(records: connections.flatMap { visibleRecords($0.id) }, connections: connections,
                              failedConnections: Set(failures.keys), knownOrigins: knownOrigins)
    }

    public func details(forRow identity: String) -> CloudAgentRowDetails? {
        record(forRow: identity).map { .init(id: $0.id, name: $0.displayName, isPinned: $0.isPinned, sessionID: $0.runs.first?.id) }
    }

    public func connectionID(forRow identity: String) -> UUID? { record(forRow: identity)?.connectionID }

    /// Two connections can reach the same agent. Prefers one that works, then the one in use.
    func record(forRow identity: String, using connectionID: UUID? = nil) -> CloudAgentRecord? {
        guard let id = CloudAgentRows.recordID(forRow: identity) else { return nil }
        let found = records.filter { $0.id == id }, working = found.filter { failures[$0.connectionID] == nil }
        let candidates = working.isEmpty ? found : working
        return candidates.first { $0.connectionID == connectionID } ?? candidates.first
    }
}
#endif
