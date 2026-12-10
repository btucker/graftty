#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Persisted or in-memory v3 client state used to resume a `panes-state-v3`
/// channel from `revision` with 0 worktree bytes when unchanged or an
/// incremental delta when only a few worktrees changed.
public struct PanesStateResumeSeed: Codable, Sendable, Equatable {
    public var revision: String
    public var rows: [WorktreePanes]
    public var sidebar: SidebarSnapshot?

    public init(revision: String, rows: [WorktreePanes], sidebar: SidebarSnapshot? = nil) {
        self.revision = revision
        self.rows = rows
        self.sidebar = sidebar
    }
}

/// Structural hot snapshot state with a deterministic revision hash that
/// excludes volatile `hostResources` telemetry (sent via `.resources` frames).
public struct PanesStateV3Snapshot: Sendable, Equatable {
    public let worktrees: [WorktreePanes]
    public let sidebar: SidebarSnapshot?
    /// Structural revision hash (stable across identical hot snapshots even if
    /// `hostResources` changes or the host restarts with unchanged state).
    public let revision: String

    private struct StructuralEnvelope: Encodable {
        let worktrees: [WorktreePanes]
        let sidebar: SidebarSnapshot?
    }

    public init(worktrees: [WorktreePanes], sidebar: SidebarSnapshot?, revision: String) {
        self.worktrees = worktrees
        self.sidebar = sidebar
        self.revision = revision
    }

    public static func make(worktrees: [WorktreePanes], sidebar: SidebarSnapshot?) -> PanesStateV3Snapshot {
        let structuralSidebar = strippingResources(from: sidebar)
        let data = (try? JSONEncoder.canonical.encode(
            StructuralEnvelope(worktrees: worktrees, sidebar: structuralSidebar)
        )) ?? Data()
        let digest = SHA256.hash(data: data)
        let revision = "v3-" + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return PanesStateV3Snapshot(worktrees: worktrees, sidebar: sidebar, revision: revision)
    }

    /// Creates a hot-projected snapshot from raw host worktrees and sidebar.
    public static func makeHot(from worktrees: [WorktreePanes], sidebar: SidebarSnapshot?) -> PanesStateV3Snapshot {
        make(worktrees: worktrees.map { $0.hotColdSplit().hot }, sidebar: sidebar)
    }

    public var structuralSidebar: SidebarSnapshot? {
        Self.strippingResources(from: sidebar)
    }

    public static func strippingResources(from sidebar: SidebarSnapshot?) -> SidebarSnapshot? {
        guard var copy = sidebar else { return nil }
        copy.hostResources = nil
        return copy
    }
}

/// Pure diff/apply engine for `panes-state-v3` incremental delta frames.
public enum PanesStateDelta {
    /// Computes an incremental `.delta` message transforming `base` into `target`.
    /// Returns `nil` if a clean delta cannot represent the transition (for example,
    /// duplicate paths or `sidebar` transitioning from non-nil to nil), in which
    /// case the caller should emit a full `.snapshot`.
    public static func diff(
        from base: PanesStateV3Snapshot,
        to target: PanesStateV3Snapshot
    ) -> PanesStateMessage? {
        if base.revision == target.revision {
            return .delta(baseRevision: base.revision, revision: target.revision)
        }
        // `delta` encodes `sidebar: nil` to mean "unchanged", so transitioning
        // from non-nil sidebar to nil requires a full snapshot.
        if base.sidebar != nil, target.sidebar == nil {
            return nil
        }

        let targetPaths = target.worktrees.map(\.path)
        let targetPathSet = Set(targetPaths)
        // Paths must be unique within a single host snapshot to address upserts unambiguously.
        guard targetPathSet.count == targetPaths.count else { return nil }
        let basePaths = base.worktrees.map(\.path)
        guard Set(basePaths).count == basePaths.count else { return nil }

        let baseByPath = Dictionary(uniqueKeysWithValues: base.worktrees.map { ($0.path, $0) })

        var removedPaths: [String] = []
        for wt in base.worktrees where !targetPathSet.contains(wt.path) {
            removedPaths.append(wt.path)
        }

        var upserted: [WorktreePanes] = []
        for wt in target.worktrees where baseByPath[wt.path] != wt {
            upserted.append(wt)
        }

        // Compute the order the client gets from in-place remove + in-place update + append.
        let removedSet = Set(removedPaths)
        var projectedOrder = basePaths.filter { !removedSet.contains($0) }
        let survivingSet = Set(projectedOrder)
        for wt in upserted where !survivingSet.contains(wt.path) {
            projectedOrder.append(wt.path)
        }
        let worktreeOrder: [String]? = projectedOrder == targetPaths ? nil : targetPaths

        let sidebarDelta: SidebarSnapshot? =
            base.structuralSidebar == target.structuralSidebar ? nil : target.sidebar

        return .delta(
            baseRevision: base.revision,
            revision: target.revision,
            upsertedWorktrees: upserted,
            removedWorktreePaths: removedPaths,
            sidebar: sidebarDelta,
            worktreeOrder: worktreeOrder
        )
    }

    /// Applies a `.delta` frame to `base`, returning the converged snapshot or
    /// `nil` if `baseRevision` does not match `base.revision` or the frame is not a delta.
    public static func apply(
        _ message: PanesStateMessage,
        to base: PanesStateV3Snapshot
    ) -> PanesStateV3Snapshot? {
        guard case let .delta(baseRevision, revision, upserted, removed, sidebarDelta, worktreeOrder) = message else {
            return nil
        }
        guard base.revision == baseRevision else { return nil }

        var rows = base.worktrees
        if !removed.isEmpty {
            let removedSet = Set(removed)
            rows.removeAll { removedSet.contains($0.path) }
        }
        if !upserted.isEmpty {
            var indexByPath: [String: Int] = Dictionary(
                rows.enumerated().map { ($1.path, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            for wt in upserted {
                if let existingIndex = indexByPath[wt.path] {
                    rows[existingIndex] = wt
                } else {
                    indexByPath[wt.path] = rows.count
                    rows.append(wt)
                }
            }
        }
        if let worktreeOrder {
            let byPath = Dictionary(rows.map { ($0.path, $0) }, uniquingKeysWith: { _, latest in latest })
            var reordered: [WorktreePanes] = []
            reordered.reserveCapacity(rows.count)
            var placed: Set<String> = []
            for path in worktreeOrder {
                if let row = byPath[path], placed.insert(path).inserted {
                    reordered.append(row)
                }
            }
            for row in rows where placed.insert(row.path).inserted {
                reordered.append(row)
            }
            rows = reordered
        }

        let nextSidebar: SidebarSnapshot?
        if var updated = sidebarDelta {
            if updated.hostResources == nil {
                updated.hostResources = base.sidebar?.hostResources
            }
            nextSidebar = updated
        } else {
            nextSidebar = base.sidebar
        }

        return PanesStateV3Snapshot(worktrees: rows, sidebar: nextSidebar, revision: revision)
    }
}

/// Filters relayed worktrees and projects whose owning peer is already directly
/// connected to the viewing client (`directDeviceIDs`). Never excludes rows or
/// projects owned locally by `localDeviceID` (`relayDepth == 0`).
public enum RemoteRelayExclusion {
    public static func filter(
        worktrees: [WorktreePanes],
        sidebar: SidebarSnapshot?,
        localDeviceID: RemoteDeviceID?,
        excludingDirectDeviceIDs directDeviceIDs: Set<RemoteDeviceID>
    ) -> (worktrees: [WorktreePanes], sidebar: SidebarSnapshot?) {
        guard !directDeviceIDs.isEmpty else { return (worktrees, sidebar) }
        let filteredRows = worktrees.filter { row in
            guard let origin = row.origin else { return true }
            if origin.relayDepth == 0 { return true }
            if let localDeviceID, origin.deviceID == localDeviceID { return true }
            return !directDeviceIDs.contains(origin.deviceID)
        }
        let filteredSidebar: SidebarSnapshot? = sidebar.map { snapshot in
            var copy = snapshot
            copy.projects = snapshot.projects.filter { project in
                guard let owner = project.owner else { return true }
                if owner.relayDepth == 0 { return true }
                if let localDeviceID, owner.deviceID == localDeviceID { return true }
                return !directDeviceIDs.contains(owner.deviceID)
            }
            return copy
        }
        return (filteredRows, filteredSidebar)
    }
}
