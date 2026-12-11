import Foundation

/// @spec REMOTE-6.2
/// Wire shape of a single `payload` frame on a `panes_state` channel.
/// Tagged-union JSON so future message types (deltas, presence pings)
/// can extend without breaking compatibility.
public enum PanesStateMessage: Sendable, Equatable {
    case snapshot([WorktreePanes], sidebar: SidebarSnapshot? = nil, revision: String? = nil)
    /// Client → Host handshake on `panes-state-v3`: advertises the client's
    /// cached revision for 0-byte unchanged resume and directly-connected peer
    /// device IDs for intermediary relay exclusion. Re-sent whenever direct
    /// peer connections change.
    case hello(lastRevision: String? = nil, directDeviceIDs: [RemoteDeviceID] = [])
    /// Host → Client incremental delta on `panes-state-v3` relative to
    /// `baseRevision`. An empty delta with `baseRevision == revision` confirms
    /// an unchanged reconnect resume with 0 worktree bytes.
    case delta(
        baseRevision: String,
        revision: String,
        upsertedWorktrees: [WorktreePanes] = [],
        removedWorktreePaths: [String] = [],
        sidebar: SidebarSnapshot? = nil,
        worktreeOrder: [String]? = nil
    )
    /// Host → Client notice that `lastRevision` is unknown or evicted from the
    /// host's ring buffer; immediately followed by a full `.snapshot`.
    case resyncRequired
    /// Lightweight host resource telemetry update on v2z/v3 channels so periodic
    /// resource sampling never re-broadcasts the entire worktree list.
    case resources(HostResourceSnapshot)
    /// Lightweight liveness probe/reply on v2z/v3 channels (replaces 60s renewal).
    case ping
    case pong
}

extension PanesStateMessage: Codable {
    private enum CodingKeys: String, CodingKey {
        case type, worktrees, sidebar, revision, hostResources
        case lastRevision, directDeviceIDs
        case baseRevision, upsertedWorktrees, removedWorktreePaths, worktreeOrder
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .snapshot(worktrees, sidebar, revision):
            try c.encode("snapshot", forKey: .type)
            try c.encode(worktrees, forKey: .worktrees)
            try c.encodeIfPresent(sidebar, forKey: .sidebar)
            try c.encodeIfPresent(revision, forKey: .revision)
        case let .hello(lastRevision, directDeviceIDs):
            try c.encode("hello", forKey: .type)
            try c.encodeIfPresent(lastRevision, forKey: .lastRevision)
            if !directDeviceIDs.isEmpty {
                try c.encode(directDeviceIDs, forKey: .directDeviceIDs)
            }
        case let .delta(baseRevision, revision, upsertedWorktrees, removedWorktreePaths, sidebar, worktreeOrder):
            try c.encode("delta", forKey: .type)
            try c.encode(baseRevision, forKey: .baseRevision)
            try c.encode(revision, forKey: .revision)
            if !upsertedWorktrees.isEmpty {
                try c.encode(upsertedWorktrees, forKey: .upsertedWorktrees)
            }
            if !removedWorktreePaths.isEmpty {
                try c.encode(removedWorktreePaths, forKey: .removedWorktreePaths)
            }
            try c.encodeIfPresent(sidebar, forKey: .sidebar)
            try c.encodeIfPresent(worktreeOrder, forKey: .worktreeOrder)
        case .resyncRequired:
            try c.encode("resyncRequired", forKey: .type)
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
            let sidebar = try c.decodeIfPresent(SidebarSnapshot.self, forKey: .sidebar)
            let revision = try c.decodeIfPresent(String.self, forKey: .revision)
            self = .snapshot(worktrees, sidebar: sidebar, revision: revision)
        case "hello":
            let lastRevision = try c.decodeIfPresent(String.self, forKey: .lastRevision)
            let directDeviceIDs = try c.decodeIfPresent([RemoteDeviceID].self, forKey: .directDeviceIDs) ?? []
            self = .hello(lastRevision: lastRevision, directDeviceIDs: directDeviceIDs)
        case "delta":
            let baseRevision = try c.decode(String.self, forKey: .baseRevision)
            let revision = try c.decode(String.self, forKey: .revision)
            let upserted = try c.decodeIfPresent([WorktreePanes].self, forKey: .upsertedWorktrees) ?? []
            let removed = try c.decodeIfPresent([String].self, forKey: .removedWorktreePaths) ?? []
            let sidebar = try c.decodeIfPresent(SidebarSnapshot.self, forKey: .sidebar)
            let order = try c.decodeIfPresent([String].self, forKey: .worktreeOrder)
            self = .delta(
                baseRevision: baseRevision,
                revision: revision,
                upsertedWorktrees: upserted,
                removedWorktreePaths: removed,
                sidebar: sidebar,
                worktreeOrder: order
            )
        case "resyncRequired":
            self = .resyncRequired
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
