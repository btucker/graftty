import Foundation
import GrafttyProtocol

/// @spec PROJECT-1.0
/// Each repository entry shall record whether its on-disk path is tracked by git.
public struct RepoEntry: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public var path: String
    public var displayName: String
    public var isCollapsed: Bool
    public var deletedWorktrees: [DeletedWorktree]?
    public var worktrees: [WorktreeEntry]

    /// Remote worktree IDs are opaque. Send occupied labels and checkout names separately.
    public var reservedWorktreeNames: [String] {
        worktrees.flatMap { entry in
            [entry.customName, SidebarWorktreeLabel.managedRelativeName(forPath: entry.path, inRepoAtPath: path)]
                .compactMap { $0 }
        }
    }

    /// macOS URL bookmark for the repo folder, minted at add-time. Enables
    /// transparent recovery when the user renames or moves the folder in
    /// Finder (LAYOUT-4.5 .. LAYOUT-4.9). `nil` for entries decoded from a
    /// pre-LAYOUT-4.5 `state.json`; lazily minted on first successful path
    /// resolution after upgrade (LAYOUT-4.9).
    public var bookmark: Data?
    /// Whether this entry's on-disk path is tracked by git.
    /// Pre-feature `state.json` blobs lack this key — `init(from:)` defaults
    /// it to `true` (PROJECT-1.5) so existing users load unchanged.
    public var isGitTracked: Bool
    /// Default branch observed when the repo was first added to
    /// Graftty. Used as a fallback for the main-checkout row label
    /// when `RemoteBranchSnapshot.defaultBranch` is not yet resolved
    /// (no remote, network failure, fresh launch before first poll).
    public var defaultBranchHint: String?
    public var iconOverride: ProjectIconOverride? = nil
    /// How the sidebar orders this repository's linked worktrees.
    public var worktreeOrderMode: WorktreeOrderMode = .manual
    /// Normalized git origin; equal keys on different hosts are one project.
    public var originKey: String? = nil
    /// Fractional project order shared across devices.
    public var projectRank: String? = nil
    /// When a drag last set `projectRank`. Nil for a rank seeded from host order.
    public var projectRankChangedAt: Double? = nil

    public init(
        path: String,
        displayName: String,
        isCollapsed: Bool = false,
        worktrees: [WorktreeEntry] = [],
        bookmark: Data? = nil,
        isGitTracked: Bool = true,
        defaultBranchHint: String? = nil
    ) {
        self.id = UUID()
        self.path = path
        self.displayName = displayName
        self.isCollapsed = isCollapsed
        self.worktrees = worktrees
        self.bookmark = bookmark
        self.isGitTracked = isGitTracked
        self.defaultBranchHint = defaultBranchHint
    }

    // Custom Decodable so `bookmark` (added in LAYOUT-4.5) is optional on
    // disk. Matches the pattern `WorktreeEntry.init(from:)` uses for
    // `paneAttention` — pre-fix persisted
    // state blobs don't carry the key, `decodeIfPresent` defaults it to
    // nil, and existing users keep their state across the upgrade.
    private enum CodingKeys: String, CodingKey {
        case id, path, displayName, isCollapsed, worktrees, deletedWorktrees, bookmark, isGitTracked, defaultBranchHint, iconOverride,
             worktreeOrderMode, originKey, projectRank, projectRankChangedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.path = try container.decode(String.self, forKey: .path)
        self.displayName = try container.decode(String.self, forKey: .displayName)
        self.isCollapsed = try container.decodeIfPresent(Bool.self, forKey: .isCollapsed) ?? false
        self.deletedWorktrees = try container.decodeIfPresent([DeletedWorktree].self, forKey: .deletedWorktrees)
        self.worktrees = try container.decode([WorktreeEntry].self, forKey: .worktrees)
        self.bookmark = try container.decodeIfPresent(Data.self, forKey: .bookmark)
        self.isGitTracked = try container.decodeIfPresent(Bool.self, forKey: .isGitTracked) ?? true
        self.defaultBranchHint = try container.decodeIfPresent(String.self, forKey: .defaultBranchHint)
        self.iconOverride = try container.decodeIfPresent(ProjectIconOverride.self, forKey: .iconOverride)
        self.worktreeOrderMode = try container.decodeIfPresent(WorktreeOrderMode.self, forKey: .worktreeOrderMode) ?? .manual
        self.originKey = try container.decodeIfPresent(String.self, forKey: .originKey)
        self.projectRank = try container.decodeIfPresent(String.self, forKey: .projectRank)
        self.projectRankChangedAt = try container.decodeIfPresent(Double.self, forKey: .projectRankChangedAt)
    }
}

extension RepoEntry {
    public var unmountedDeletions: [DeletedWorktree]? {
        guard let deletedWorktrees else { return nil }
        let mounted = Set(worktrees.filter { $0.state.hasOnDiskWorktree || $0.state == .creating }.map(\.branch))
        let occupied = Set(worktrees.compactMap {
            SidebarWorktreeLabel.managedRelativeName(forPath: $0.path, inRepoAtPath: path)
        })
        return deletedWorktrees.compactMap { item in
            guard !mounted.contains(item.branch) else { return nil }
            let name = WorktreeNameSanitizer.restoreName(item.name, occupied: occupied)
            if name == item.name { return item }
            return DeletedWorktree(id: item.id, branch: item.branch, name: name, pr: item.pr, deletedAt: item.deletedAt)
        }
    }

    /// Path of the on-disk worktree currently checked out at `branch`,
    /// or nil if no on-disk worktree of this repo uses that branch.
    /// `.creating` placeholders are intentionally excluded — git would
    /// let the user mount the branch even with a placeholder present.
    public func branchMountedPath(_ branch: String) -> String? {
        worktrees.first { $0.branch == branch && $0.state.hasOnDiskWorktree }?.path
    }
}
