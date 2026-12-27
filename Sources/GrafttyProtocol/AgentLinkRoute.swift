import Foundation

/// The outer request carries only the two aliases and their expected identity.
/// @spec PORTS-5.61: When only the relay is reachable, the application shall authenticate the paired viewer at the pinned origin and load the page and relative requests there without contacting either conflicting listener.
public struct AgentLinkRoute: Codable, Equatable, Sendable {
    public let worktree: String
    public let pane: String
    public let target: Target

    public init?(source: WorktreePanes, session: String?) {
        guard let session, source.origin?.relayDepth == 1,
              source.path.hasPrefix("relay-worktree-"), source.route?.worktreeID == source.path,
              session.hasPrefix("relay-pane-"),
              let target = Target(row: source, session: session) else { return nil }
        self.worktree = source.path
        self.pane = session
        self.target = target
    }

    public struct Target: Codable, Equatable, Sendable {
        public let device: RemoteDeviceID
        public let sidebar: String
        public let paneID: String
        let agent: String
        let assignment: String

        init?(row: WorktreePanes, session: String) {
            guard row.state == .running, row.cloud == nil, let origin = row.origin,
                  !origin.deviceID.value.isEmpty, let sidebar = row.sidebar, !sidebar.id.isEmpty,
                  !session.isEmpty, let pane = sidebar.paneIDs?[session], !pane.isEmpty,
                  sidebar.paneIDs?.values.filter({ $0 == pane }).count == 1,
                  row.layout?.leaves.filter({ $0.sessionName == session }).count == 1,
                  let agents = row.agents else { return nil }
            let matches = agents.filter { $0.sessionName == session }
            guard matches.count == 1, let live = matches.first, !live.isCompleted,
                  [.running, .waiting].contains(AgentAssignmentStatus(agent: live, needsInput: false)),
                  !live.id.isEmpty, let assignment = live.assignmentID, !assignment.isEmpty,
                  agents.filter({ $0.id == live.id || $0.assignmentID == assignment }).count == 1 else { return nil }
            device = origin.deviceID
            self.sidebar = sidebar.id
            paneID = pane
            agent = live.id
            self.assignment = assignment
        }

        public func resolve(in rows: [WorktreePanes]) -> (path: String, session: String)? {
            let matches = rows.filter { $0.sidebar?.id == sidebar && AgentLink.isDirect($0, deviceID: device) }
            guard matches.count == 1, let row = matches.first,
                  rows.filter({ $0.path == row.path }).count == 1,
                  let session = row.sidebar?.paneIDs?.first(where: { $0.value == paneID })?.key,
                  Target(row: row, session: session) == self else { return nil }
            return (row.path, session)
        }
    }

    public struct Origin: Codable, Sendable {
        public let target: Target
        public let viewer: RemoteIdentityFingerprint
        public init(target: Target, viewer: RemoteIdentityFingerprint) {
            self.target = target
            self.viewer = viewer
        }
    }

    public static let relayPrefix = "agent-link-relay-v1@graftty.dev/"
    public static let originPrefix = "agent-link-origin-v1@graftty.dev/"

    // Bound the subsystem metadata independently of SSH's packet size. The inner
    // port request repeats the target under end-to-end encryption, so a relay
    // cannot replace the viewer's selection with a different valid assignment.
    public static func encode(_ value: some Encodable) throws -> String {
        let encoded = try JSONEncoder().encode(value).base64EncodedString()
        guard encoded.utf8.count <= 8192 else { throw AgentLink.Failure.unavailable }
        return encoded
    }

    public static func decode<T: Decodable>(_ type: T.Type, from value: String, prefix: String = "") -> T? {
        guard value.utf8.count <= 8192 + prefix.utf8.count, value.hasPrefix(prefix),
              let data = Data(base64Encoded: String(value.dropFirst(prefix.count))) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
