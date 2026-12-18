import Foundation
import GrafttyProtocol

/// Discovers directly connected team peers and builds addresses from their
/// authenticated identities and local worktree paths.
package enum RemoteTeamRoster {
    package struct Peer: Sendable {
        package let deviceID: RemoteDeviceID
        package let connectionID: UUID
        let label: String
        let send: @Sendable (Data) async throws -> Data

        package init(deviceID: RemoteDeviceID, connectionID: UUID, label: String,
                     send: @escaping @Sendable (Data) async throws -> Data) {
            self.deviceID = deviceID
            self.connectionID = connectionID
            self.label = label
            self.send = send
        }
    }

    @MainActor
    package static func members(from peers: [Peer], isConnected: (Peer) -> Bool) async -> [TeamListMember] {
        guard !peers.isEmpty, let request = try? JSONEncoder().encode(RemoteTeamRequest.list) else { return [] }
        let responses = await withTaskGroup(of: (Peer, [TeamListMember])?.self) { group in
            for peer in peers {
                group.addTask {
                    guard let data = try? await peer.send(request),
                          case .members(let members) = try? JSONDecoder().decode(RemoteTeamResponse.self, from: data) else {
                        return nil
                    }
                    return (peer, members)
                }
            }
            var results: [(Peer, [TeamListMember])] = []
            for await response in group {
                if let response { results.append(response) }
            }
            return results
        }
        return responses.sorted { $0.0.deviceID.value < $1.0.deviceID.value }.flatMap { peer, members in
            guard isConnected(peer) else { return [TeamListMember]() }
            return members.compactMap { qualify($0, from: peer) }
        }
    }

    private static func qualify(_ member: TeamListMember, from peer: Peer) -> TeamListMember? {
        guard let address = try? RemoteTeamAddress(deviceID: peer.deviceID, worktreePath: member.worktreePath) else { return nil }
        let agents = member.agents.compactMap { agent -> TeamListAgent? in
            guard let identity = TeamAgentIdentity(rawValue: agent.id),
                  identity.runtime == agent.runtime,
                  let address = try? RemoteTeamAddress(deviceID: peer.deviceID, worktreePath: member.worktreePath, suffix: agent.id) else { return nil }
            return TeamListAgent(id: agent.id, address: address.rawValue, runtime: agent.runtime,
                displayName: agent.displayName, isReachable: agent.isReachable, paneSessionName: agent.paneSessionName)
        }
        return TeamListMember(name: "\(peer.label)/\(member.name)", branch: member.branch,
            worktreePath: address.rawValue, isMainWorktree: member.isMainWorktree, isRunning: member.isRunning,
            agents: agents, projectPath: member.projectPath.flatMap {
                try? RemoteTeamAddress(deviceID: peer.deviceID, worktreePath: $0).rawValue
            }, projectName: member.projectName, worktreeName: member.worktreeName, reviewReference: member.reviewReference)
    }
}
