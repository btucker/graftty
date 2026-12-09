import Foundation

/// @spec REMOTE-6.2
/// Wire shape of a single `payload` frame on a `panes_state` channel.
/// Tagged-union JSON so future message types (deltas, presence pings)
/// can extend without breaking compatibility.
public enum PanesStateMessage: Sendable, Equatable {
    case snapshot([WorktreePanes], sidebar: SidebarSnapshot? = nil)
    /// Lightweight host resource telemetry update on v2z channels so periodic
    /// resource sampling never re-broadcasts the entire worktree list.
    case resources(HostResourceSnapshot)
    /// Lightweight liveness probe/reply on v2z channels (replaces 60s renewal).
    case ping
    case pong
}

extension PanesStateMessage: Codable {
    private enum CodingKeys: String, CodingKey { case type, worktrees, sidebar, hostResources }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .snapshot(let worktrees, let sidebar):
            try c.encode("snapshot", forKey: .type)
            try c.encode(worktrees, forKey: .worktrees)
            try c.encodeIfPresent(sidebar, forKey: .sidebar)
        case .resources(let sample):
            try c.encode("resources", forKey: .type)
            try c.encode(sample, forKey: .hostResources)
        case .ping:
            try c.encode("ping", forKey: .type)
        case .pong:
            try c.encode("pong", forKey: .type)
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "snapshot":
            let worktrees = try c.decode([WorktreePanes].self, forKey: .worktrees)
            self = .snapshot(worktrees, sidebar: try c.decodeIfPresent(SidebarSnapshot.self, forKey: .sidebar))
        case "resources":
            let sample = try c.decode(HostResourceSnapshot.self, forKey: .hostResources)
            self = .resources(sample)
        case "ping":
            self = .ping
        case "pong":
            self = .pong
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: c,
                debugDescription: "unknown PanesStateMessage type: \(type)"
            )
        }
    }
}
