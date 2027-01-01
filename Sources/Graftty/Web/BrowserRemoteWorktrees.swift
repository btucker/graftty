import Foundation
import GrafttyKit
import GrafttyProtocol

/// What the web client can list, open and command beyond this Mac's own
/// worktrees, through the same connections as the Mac sidebar.
@MainActor
struct BrowserRemoteWorktrees {
    let model: RemoteMacsModel
    let localDeviceID: RemoteDeviceID
    var cloudAgents = CloudAgentStore.shared
    var cloudInputs: @MainActor () -> CloudAgentSidebarInputs = { SidebarHostController.shared.cloudAgents }
    var savedProjects: @MainActor () -> [SidebarProject] = { SidebarHostController.shared.projects }
    var cloudChat: @MainActor (_ rowID: String) -> AgentChatConnection = { CloudLibrary.shared.chat(rowID: $0, agents: .shared) }
    var onTerminalActivity: (@Sendable (RemoteTerminalSessionActivity) -> Void)? = nil

    func rows() -> [WorktreePanes] {
        var chats: [String: [String: Bool]] = [:]
        let remote = model.promotedWorktreesForRelay(includeRelayed: true) { source, promoted in
            // Chat runs over this Mac's own connection to the host, so it reaches one hop.
            guard (source.origin?.relayDepth ?? 0) == 0 else { return }
            chats[promoted.path] = Dictionary((source.agents ?? []).compactMap { agent in agent.chatAvailable.map { (agent.id, $0) } },
                                              uniquingKeysWith: { first, _ in first })
        }
        return remote.filter { $0.origin?.deviceID != localDeviceID }.map { row in
            row.with(agents: row.agents?.map { agent in
                var agent = agent
                agent.chatAvailable = chats[row.path]?[agent.id]
                return agent
            })
        } + cloudRows()
    }

    /// The Mac project column's projects: merged across hosts, in the shared order (WEB-14.1).
    func projects() -> [WebProject] {
        let cloud = cloudInputs()
        let sleeping = model.sleepingSnapshot()
        let saved = savedProjects() + cloud.projects
        let known = Set(saved.map(\.id))
        return SidebarMergedRows.make(
            projects: saved + sleeping.projects.filter { !known.contains($0.id) },
            localRows: [], remoteRows: rows(), localDeviceID: localDeviceID,
            availability: { project in
                if cloud.unavailableProjects.contains(project.id) { return .wakeable }
                if project.owner?.deviceID == localDeviceID || project.isAvailable { return .reachable }
                return project.owner.map { sleeping.hostIDs.contains($0.deviceID) } == true ? .wakeable : .offline
            }
        ).projects.map(WebProject.init)
    }

    private func cloudRows() -> [WorktreePanes] {
        let inputs = cloudInputs()
        return inputs.rows.map { row in
            guard let project = row.sidebar?.projectID, inputs.unavailableProjects.contains(project) else { return row }
            var row = row
            row.cloud?.isUnavailable = true
            return row
        }
    }

    /// Nil when the request is for this Mac.
    func manage(_ request: WorktreeManagementRequest) async -> WorktreeManagementResponse? {
        if let path = request.cloudAgentPath { return manageCloudAgent(path, request) }
        guard request.targetsRelayedResource else { return nil }
        return await model.sendRelayedWorktreeManagement(request)
            ?? Self.error("not-found", "This worktree’s Mac is not connected.")
    }

    private func manageCloudAgent(_ path: String, _ request: WorktreeManagementRequest) -> WorktreeManagementResponse {
        guard let row = cloudRow(path), let id = cloudAgents.details(forRow: MergedWorktreeList.identity(row))?.id else {
            return Self.error("not-found", "This cloud agent is no longer listed.")
        }
        switch request {
        case .rename(_, let name): cloudAgents.rename(name, id: id)
        case .setWorktreePinned(_, _, let isPinned, _): cloudAgents.setPinned(isPinned, id: id)
        // As on the Mac, this takes the agent off the lists and leaves it running.
        case .delete: cloudAgents.setHidden(true, id: id)
        default: return Self.error("unsupported", "Cloud agents don’t support this.")
        }
        return .ok
    }

    private func cloudRow(_ path: String) -> WorktreePanes? { cloudInputs().rows.first { $0.path == path } }

    func control(_ request: PaneControlRequest) async -> PaneControlResponse? {
        guard request.primaryTarget?.hasPrefix("relay-pane-") == true else { return nil }
        return await model.sendRelayedPaneControl(request, includeRelayed: true)
            ?? .error(code: "not-found", message: "This pane’s Mac is not connected.")
    }

    func chat(worktreePath: String, agentID: String, features: AgentChatFeatures) -> AgentChatConnection? {
        if worktreePath.hasPrefix(Self.cloudPrefix) {
            guard let row = cloudRow(worktreePath) else { return .unavailable("This cloud agent is no longer listed.") }
            return cloudChat(MergedWorktreeList.identity(row))
        }
        guard worktreePath.hasPrefix("relay-worktree-") else { return nil }
        guard let route = model.relayRouter.resolveWorktree(worktreePath), route.downstreamOwnerID == nil else {
            return .unavailable("Chat is unavailable for this worktree. Use its terminal.")
        }
        return model.agentChatConnection(identity: route.identity, worktreePath: route.path, agentID: agentID, features: features)
    }

    var webServer: WebRemoteWorktrees {
        WebRemoteWorktrees(
            rows: { await self.rows() },
            hasTerminal: { await self.model.relayRouter.resolvePane($0) != nil },
            openTerminal: { try await self.model.openRelayedTerminal(alias: $0, initialGrid: $1, includeRelayed: true) },
            onTerminalActivity: onTerminalActivity)
    }

    fileprivate nonisolated static let cloudPrefix = "graftty-cloud://"

    private static func error(_ code: String, _ message: String) -> WorktreeManagementResponse {
        .error(code: code, message: message, forceAllowed: false, shortStatus: nil)
    }
}

private extension WorktreeManagementRequest {
    var cloudAgentPath: String? {
        let path: String
        switch self {
        case .open(let id), .rename(let id, _), .delete(let id, _, _), .setWorktreePinned(_, let id, _, _),
             .worktreeDetail(let id, _), .acknowledge(let id, _), .addAgent(let id, _, _, _): path = id
        default: return nil
        }
        return path.hasPrefix(BrowserRemoteWorktrees.cloudPrefix) ? path : nil
    }
}
