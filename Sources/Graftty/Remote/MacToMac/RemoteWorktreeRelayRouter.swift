import CryptoKit
import Foundation
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient
import os

struct RelayedPaneTarget: Sendable, Equatable {
    let identity: RemoteMacIdentity
    let worktreePath: String
    let sessionName: String
    var downstreamOwnerID: RemoteDeviceID? = nil
}

struct RelayedWorktreeTarget: Sendable, Equatable {
    let identity: RemoteMacIdentity
    let path: String
    var downstreamOwnerID: RemoteDeviceID? = nil
}

struct RelayedRepositoryTarget: Sendable, Equatable {
    let identity: RemoteMacIdentity
    let repositoryID: String
    var downstreamOwnerID: RemoteDeviceID? = nil
}

/// Builds one-hop snapshots and owns the exact alias lookup tables used by
/// incoming Mobile terminal/control/management requests.
@MainActor
final class RemoteWorktreeRelayRouter {
    private static let aliasKey = SymmetricKey(size: .bits256)
    private let directRoutesOnly: Bool

    private struct PendingRoute<T> {
        let target: T
        let expiresAt: Date
    }

    private struct AliasKey: Hashable {
        let kind: String
        let downstreamOwner: RemoteDeviceID?
        let values: [String]
    }

    private struct CachedPromotedRow {
        let original: WorktreePanes
        let promoted: WorktreePanes
        let depth: Int
        let ownerID: RemoteDeviceID
        let worktreeAlias: String
        let worktreeTarget: RelayedWorktreeTarget
        let paneTargets: [(alias: String, target: RelayedPaneTarget)]
    }

    private struct CachedHostPromotion {
        let label: String
        let sourceRows: [WorktreePanes]
        let items: [CachedPromotedRow]
    }

    private static let maxAliasesPerIdentity = 16_384

    private var downstreamPaths: [RemoteMacIdentity: Set<String>] = [:]
    private var panesByAlias: [String: RelayedPaneTarget] = [:]
    private var worktreesByAlias: [String: RelayedWorktreeTarget] = [:]
    private var repositoriesByAlias: [String: RelayedRepositoryTarget] = [:]
    private var mountedWorktreesByAlias:
        [String: RelayedWorktreeTarget] = [:]
    private var pendingPanesByAlias:
        [String: PendingRoute<RelayedPaneTarget>] = [:]
    private var pendingWorktreesByAlias:
        [String: PendingRoute<RelayedWorktreeTarget>] = [:]
    private var aliasCacheByIdentity: [RemoteMacIdentity: [AliasKey: String]] = [:]
    private var promotedCacheByIdentity: [RemoteMacIdentity: CachedHostPromotion] = [:]
    /// Diagnostic counters for tests verifying alias memoization and promoted-row caching.
    var aliasComputeCount: Int = 0
    var promotedHostComputeCount: Int = 0
    private let now: @Sendable () -> Date
    private let pendingRouteLifetime: TimeInterval

    init(
        now: @escaping @Sendable () -> Date = { Date() },
        directRoutesOnly: Bool = false,
        pendingRouteLifetime: TimeInterval = 60
    ) {
        self.directRoutesOnly = directRoutesOnly
        self.now = now
        self.pendingRouteLifetime = pendingRouteLifetime
    }

    /// Assign presentation identity before replacing routes. Older peers do not
    /// publish sidebar metadata, and their paths may match paths on another Mac.
    static func normalizingSidebarIdentity(_ worktree: WorktreePanes, ownerID: RemoteDeviceID, ownerLabel: String) -> WorktreePanes {
        guard worktree.sidebar == nil, (worktree.origin?.relayDepth ?? 0) == 0 else { return worktree }
        let projectID = "\(ownerID.value):\(worktree.repositoryID ?? worktree.repoDisplayName)"
        return worktree.with(
            origin: worktree.origin ?? WorktreeOrigin(deviceID: ownerID, deviceLabel: ownerLabel, relayDepth: 0),
            sidebar: .init(id: "\(projectID):\(worktree.path)", projectID: projectID))
    }

    func promotedWorktrees(
        snapshots: [RemoteMacIdentity: [WorktreePanes]],
        remoteMacs: [RemoteMac],
        includeRelayed: Bool = false,
        excludingDeviceIDs: Set<RemoteDeviceID> = [],
        updateRoutes: Bool = true,
        recordSource: ((WorktreePanes, WorktreePanes) -> Void)? = nil
    ) -> [WorktreePanes] {
        if updateRoutes {
            pruneExpiredPendingRoutes()
            let activeIdentities = Set(snapshots.keys)
            pendingPanesByAlias = pendingPanesByAlias.filter {
                activeIdentities.contains($0.value.target.identity)
            }
            pendingWorktreesByAlias = pendingWorktreesByAlias.filter {
                activeIdentities.contains($0.value.target.identity)
            }
            repositoriesByAlias = repositoriesByAlias.filter {
                activeIdentities.contains($0.value.identity)
            }
            mountedWorktreesByAlias = mountedWorktreesByAlias.filter {
                activeIdentities.contains($0.value.identity)
            }
            // Preserve alias & promoted-row caches for hosts intentionally omitted
            // by an excludingDeviceIDs projection so peer-scoped relays do not thrash
            // caches used by local sidebar projections.
            var retainedCacheIdentities = activeIdentities
            if !includeRelayed && !excludingDeviceIDs.isEmpty {
                for mac in remoteMacs where excludingDeviceIDs.contains(mac.id) {
                    retainedCacheIdentities.insert(RemoteMacIdentity(mac))
                }
            }
            aliasCacheByIdentity = aliasCacheByIdentity.filter {
                retainedCacheIdentities.contains($0.key)
            }
            promotedCacheByIdentity = promotedCacheByIdentity.filter {
                retainedCacheIdentities.contains($0.key)
            }
        }
        if directRoutesOnly && updateRoutes {
            // Repository discovery and create replies can arrive after a pane
            // snapshot. Consult the latest depth at lookup time for those routes too.
            downstreamPaths = snapshots.mapValues(Self.downstreamOnlyPaths)
            discardDownstreamRoutes()
        }
        var nextPanes = updateRoutes ? pendingPanesByAlias.mapValues(\.target) : [:]
        var nextWorktrees = updateRoutes ? mountedWorktreesByAlias : [:]
        if updateRoutes {
            nextWorktrees.merge(
                pendingWorktreesByAlias.mapValues(\.target),
                uniquingKeysWith: { _, pending in pending }
            )
            // When excluding directly-connected peers from this projection, preserve
            // existing alias routes for skipped identities so other viewers/local lookups
            // stay valid while still registering fresh aliases for non-excluded peers.
            if !includeRelayed && !excludingDeviceIDs.isEmpty {
                let activeIdentities = Set(snapshots.keys)
                let skippedIdentities = Set(
                    remoteMacs
                        .filter { excludingDeviceIDs.contains($0.id) }
                        .map(RemoteMacIdentity.init)
                ).intersection(activeIdentities)
                if !skippedIdentities.isEmpty {
                    for (alias, target) in panesByAlias where skippedIdentities.contains(target.identity) {
                        nextPanes[alias] = target
                    }
                    for (alias, target) in worktreesByAlias where skippedIdentities.contains(target.identity) {
                        nextWorktrees[alias] = target
                    }
                }
            }
        }
        var promoted: [WorktreePanes] = []

        for remoteMac in remoteMacs {
            // Skip alias work for remote Macs already directly connected to the viewer.
            if !includeRelayed, excludingDeviceIDs.contains(remoteMac.id) {
                continue
            }
            let identity = RemoteMacIdentity(remoteMac)
            let sourceRows = snapshots[identity] ?? []
            guard !sourceRows.isEmpty else {
                if updateRoutes { promotedCacheByIdentity[identity] = nil }
                continue
            }
            let items = cachedPromotedRows(for: remoteMac, rows: sourceRows)
            for item in items {
                if excludingDeviceIDs.contains(item.ownerID) {
                    continue
                }
                // Keep local viewer aliases valid even when building an outward
                // snapshot, which must omit these rows to avoid relay loops.
                if updateRoutes {
                    nextWorktrees[item.worktreeAlias] = item.worktreeTarget
                    pendingWorktreesByAlias[item.worktreeAlias] = nil
                    for (paneAlias, paneTarget) in item.paneTargets {
                        nextPanes[paneAlias] = paneTarget
                        pendingPanesByAlias[paneAlias] = nil
                    }
                }
                guard item.depth == 0 || includeRelayed else { continue }
                recordSource?(item.original, item.promoted)
                promoted.append(item.promoted)
            }
        }

        if updateRoutes {
            panesByAlias = nextPanes
            worktreesByAlias = nextWorktrees
        }
        return promoted
    }

    private static func downstreamOnlyPaths(_ rows: [WorktreePanes]) -> Set<String> {
        let direct = Set(rows.filter { ($0.origin?.relayDepth ?? 0) == 0 }.map(\.path))
        return Set(rows.map(\.path)).subtracting(direct)
    }

    private func discardDownstreamRoutes() {
        mountedWorktreesByAlias = mountedWorktreesByAlias.filter { permitsPath($0.value.path, on: $0.value.identity) }
        pendingWorktreesByAlias = pendingWorktreesByAlias.filter { permitsPath($0.value.target.path, on: $0.value.target.identity) }
        pendingPanesByAlias = pendingPanesByAlias.filter { permitsPath($0.value.target.worktreePath, on: $0.value.target.identity) }
    }

    /// Updates alias routes for a single remote host on snapshot arrival without
    /// re-promoting or scanning any other connected host.
    func updateRoutes(for remoteMac: RemoteMac, snapshot rows: [WorktreePanes]) {
        pruneExpiredPendingRoutes()
        let identity = RemoteMacIdentity(remoteMac)
        if directRoutesOnly {
            downstreamPaths[identity] = Self.downstreamOnlyPaths(rows)
            discardDownstreamRoutes()
        }
        worktreesByAlias = worktreesByAlias.filter { alias, target in
            target.identity != identity
                || mountedWorktreesByAlias[alias] != nil
                || pendingWorktreesByAlias[alias] != nil
        }
        panesByAlias = panesByAlias.filter { alias, target in
            target.identity != identity || pendingPanesByAlias[alias] != nil
        }
        guard !rows.isEmpty else {
            promotedCacheByIdentity[identity] = nil
            return
        }
        let items = cachedPromotedRows(for: remoteMac, rows: rows)
        for item in items {
            worktreesByAlias[item.worktreeAlias] = item.worktreeTarget
            pendingWorktreesByAlias[item.worktreeAlias] = nil
            for (paneAlias, paneTarget) in item.paneTargets {
                panesByAlias[paneAlias] = paneTarget
                pendingPanesByAlias[paneAlias] = nil
            }
        }
    }

    /// Evicts routes, memoized aliases, and promoted-row cache entries for one
    /// remote host when it disconnects or its pane feed becomes unhealthy.
    func evictHost(_ identity: RemoteMacIdentity) {
        downstreamPaths[identity] = nil
        panesByAlias = panesByAlias.filter { $0.value.identity != identity }
        worktreesByAlias = worktreesByAlias.filter { $0.value.identity != identity }
        repositoriesByAlias = repositoriesByAlias.filter { $0.value.identity != identity }
        mountedWorktreesByAlias = mountedWorktreesByAlias.filter { $0.value.identity != identity }
        pendingPanesByAlias = pendingPanesByAlias.filter { $0.value.target.identity != identity }
        pendingWorktreesByAlias = pendingWorktreesByAlias.filter { $0.value.target.identity != identity }
        aliasCacheByIdentity[identity] = nil
        promotedCacheByIdentity[identity] = nil
    }

    func promoteProjects(
        _ projects: [SidebarProject],
        from remoteMac: RemoteMac,
        includeRelayed: Bool = false,
        excludingDeviceIDs: Set<RemoteDeviceID> = [],
        updateRoutes: Bool = true
    ) -> [SidebarProject] {
        if !includeRelayed, excludingDeviceIDs.contains(remoteMac.id) {
            return []
        }
        let identity = RemoteMacIdentity(remoteMac)
        if directRoutesOnly && updateRoutes {
            let directIDs = Set(projects.filter { ($0.owner?.relayDepth ?? 0) == 0 }.map(\.repositoryID))
            for project in projects where !directIDs.contains(project.repositoryID) {
                repositoriesByAlias[alias(kind: "repository", identity: identity, value: project.repositoryID)] = nil
            }
        }
        return projects.compactMap { project in
            let depth = project.owner?.relayDepth ?? 0
            guard depth == 0 || (!directRoutesOnly && depth == 1) else { return nil }
            let ownerID = depth == 0 ? remoteMac.id : project.owner!.deviceID
            if excludingDeviceIDs.contains(ownerID) { return nil }
            var result = project
            let alias = alias(kind: "repository", identity: identity, downstreamOwner: depth == 0 ? nil : ownerID, value: project.repositoryID)
            if updateRoutes {
                let target = RelayedRepositoryTarget(identity: identity, repositoryID: project.repositoryID,
                    downstreamOwnerID: depth == 0 ? nil : project.owner?.deviceID)
                repositoriesByAlias[alias] = target
                if !directRoutesOnly && depth == 0 {
                    repositoriesByAlias[Self.sleepingProjectAlias(project.id, identity: identity)] = target
                }
            }
            result.repositoryID = alias
            result.owner = WorktreeOrigin(deviceID: ownerID,
                deviceLabel: depth == 0 ? remoteMac.label : project.owner!.deviceLabel, relayDepth: depth + 1)
            return depth == 0 || includeRelayed ? result : nil
        }
    }

    /// Cached sidebar rows can outlive the process key. Rebind their stable project ID
    /// to the live repository only when the directly paired host reports that project.
    static func sleepingProjectAlias(_ projectID: String, identity: RemoteMacIdentity) -> String {
        computeAlias(.init(kind: "sleeping-project", downstreamOwner: nil, values: [projectID]), identity: identity)
    }

    func removeAllRoutes() {
        downstreamPaths.removeAll()
        panesByAlias.removeAll()
        worktreesByAlias.removeAll()
        repositoriesByAlias.removeAll()
        mountedWorktreesByAlias.removeAll()
        pendingPanesByAlias.removeAll()
        pendingWorktreesByAlias.removeAll()
        aliasCacheByIdentity.removeAll()
        promotedCacheByIdentity.removeAll()
    }

    func resolvePane(_ alias: String) -> RelayedPaneTarget? {
        guard let target = panesByAlias[alias], permitsPath(target.worktreePath, on: target.identity) else { return nil }
        return target
    }

    /// Use the same name as the pane inventory without creating a new terminal route.
    func promotedOffer(_ offer: RemoteOpenOffer, in route: RelayedWorktreeTarget) -> RemoteOpenOffer {
        guard offer.isNativePreview, let session = offer.paneSessionName else { return offer }
        var result = offer
        result.paneSessionName = paneAlias(identity: route.identity, downstreamOwner: route.downstreamOwnerID,
                                           worktreePath: route.path, sessionName: session)
        return result
    }

    private func permitsPath(_ path: String, on identity: RemoteMacIdentity) -> Bool {
        downstreamPaths[identity]?.contains(path) != true
    }

    func resolveWorktree(_ alias: String) -> RelayedWorktreeTarget? {
        guard let target = worktreesByAlias[alias], (!directRoutesOnly || target.downstreamOwnerID == nil),
              permitsPath(target.path, on: target.identity) else { return nil }
        return target
    }

    func promotedRepositories(
        _ repositories: [RemoteRepositoryInfo],
        from remoteMac: RemoteMac
    ) -> [RemoteRepositoryInfo] {
        let identity = RemoteMacIdentity(remoteMac)
        let staleMountedAliases = mountedWorktreesByAlias.compactMap {
            alias, target in
            target.identity == identity ? alias : nil
        }
        for alias in staleMountedAliases {
            worktreesByAlias[alias] = nil
        }
        repositoriesByAlias = repositoriesByAlias.filter {
            $0.value.identity != identity || $0.value.downstreamOwnerID != nil
        }
        mountedWorktreesByAlias = mountedWorktreesByAlias.filter {
            $0.value.identity != identity
        }
        return repositories.compactMap { repository in
            guard repository.origin?.relayDepth ?? 0 == 0 else { return nil }
            let alias = alias(
                kind: "repository",
                identity: identity,
                value: repository.id
            )
            repositoriesByAlias[alias] = RelayedRepositoryTarget(
                identity: identity,
                repositoryID: repository.id
            )
            let branches = repository.branches.map { branch in
                let mountedAlias = branch.mountedWorktreeID.map { path in
                    let worktreeAlias = self.alias(
                        kind: "worktree",
                        identity: identity,
                        value: path
                    )
                    let target = RelayedWorktreeTarget(
                        identity: identity,
                        path: path
                    )
                    mountedWorktreesByAlias[worktreeAlias] = target
                    worktreesByAlias[worktreeAlias] = target
                    return worktreeAlias
                }
                return RemoteRepositoryInfo.Branch(
                    name: branch.name,
                    source: branch.source,
                    lastCommitDate: branch.lastCommitDate,
                    mountedWorktreeID: mountedAlias,
                    pullRequest: branch.pullRequest
                )
            }
            var info = RemoteRepositoryInfo(
                id: alias,
                displayName: repository.displayName,
                origin: WorktreeOrigin(
                    deviceID: remoteMac.id,
                    deviceLabel: remoteMac.label,
                    relayDepth: 1
                ),
                defaultBranchStatus: repository.defaultBranchStatus,
                branches: branches,
                originKey: repository.originKey
            )
            info.reservedWorktreeNames = repository.reservedWorktreeNames
            info.defaultAgentProvider = repository.defaultAgentProvider
            info.installedAgents = repository.installedAgents
            return info
        }
    }

    func resolveRepository(_ alias: String) -> RelayedRepositoryTarget? {
        guard let target = repositoriesByAlias[alias], !directRoutesOnly || target.downstreamOwnerID == nil else { return nil }
        return target
    }

    func registerCreatedWorktree(
        identity: RemoteMacIdentity,
        path: String,
        paneSessionName: String,
        downstreamOwner: RemoteDeviceID? = nil
    ) -> (worktreeID: String, paneID: String) {
        let worktreeAlias = alias(
            kind: "worktree",
            identity: identity,
            downstreamOwner: downstreamOwner, value: path
        )
        let paneAlias = paneAlias(identity: identity, downstreamOwner: downstreamOwner, worktreePath: path, sessionName: paneSessionName)
        worktreesByAlias[worktreeAlias] = RelayedWorktreeTarget(
            identity: identity,
            path: path, downstreamOwnerID: downstreamOwner
        )
        panesByAlias[paneAlias] = RelayedPaneTarget(
            identity: identity,
            worktreePath: path,
            sessionName: paneSessionName, downstreamOwnerID: downstreamOwner
        )
        let expiresAt = now().addingTimeInterval(pendingRouteLifetime)
        pendingWorktreesByAlias[worktreeAlias] = PendingRoute(
            target: worktreesByAlias[worktreeAlias]!,
            expiresAt: expiresAt
        )
        pendingPanesByAlias[paneAlias] = PendingRoute(
            target: panesByAlias[paneAlias]!,
            expiresAt: expiresAt
        )
        return (worktreeAlias, paneAlias)
    }

    func registerCreatedPane(
        identity: RemoteMacIdentity,
        worktreePath: String,
        sessionName: String,
        downstreamOwner: RemoteDeviceID? = nil
    ) -> String {
        let alias = paneAlias(identity: identity, downstreamOwner: downstreamOwner, worktreePath: worktreePath, sessionName: sessionName)
        let target = RelayedPaneTarget(
            identity: identity,
            worktreePath: worktreePath,
            sessionName: sessionName, downstreamOwnerID: downstreamOwner
        )
        panesByAlias[alias] = target
        pendingPanesByAlias[alias] = PendingRoute(
            target: target,
            expiresAt: now().addingTimeInterval(pendingRouteLifetime)
        )
        return alias
    }

    private func cachedPromotedRows(for remoteMac: RemoteMac, rows: [WorktreePanes]) -> [CachedPromotedRow] {
        let identity = RemoteMacIdentity(remoteMac)
        if let cached = promotedCacheByIdentity[identity],
           cached.label == remoteMac.label,
           Self.rowsEqual(cached.sourceRows, rows) {
            return cached.items
        }
        promotedHostComputeCount &+= 1
        var items: [CachedPromotedRow] = []
        items.reserveCapacity(rows.count)
        for original in rows {
            let worktree = Self.normalizingSidebarIdentity(original, ownerID: remoteMac.id, ownerLabel: remoteMac.label)
            let depth = worktree.origin?.relayDepth ?? 0
            guard depth == 0 || (!directRoutesOnly && depth == 1) else { continue }
            let ownerID = depth == 0 ? remoteMac.id : worktree.origin!.deviceID
            let downstreamOwner = depth == 0 ? nil : ownerID
            let worktreeAlias = alias(
                kind: "worktree",
                identity: identity,
                downstreamOwner: downstreamOwner,
                value: worktree.path
            )
            let worktreeTarget = RelayedWorktreeTarget(
                identity: identity,
                path: worktree.path, downstreamOwnerID: downstreamOwner
            )
            var paneTargets: [(alias: String, target: RelayedPaneTarget)] = []
            let layout = worktree.layout.map {
                promoteLayout(
                    $0,
                    identity: identity,
                    worktreePath: worktree.path,
                    downstreamOwner: downstreamOwner,
                    paneTargets: &paneTargets
                )
            }
            let repositoryAlias = alias(
                kind: "repository",
                identity: identity,
                downstreamOwner: downstreamOwner,
                value: worktree.repositoryID ?? worktree.repoDisplayName
            )
            var sidebar = worktree.sidebar
            sidebar?.paneIDs = worktree.sidebar?.paneIDs.map {
                Dictionary($0.map { (paneAlias(identity: identity, downstreamOwner: downstreamOwner, worktreePath: worktree.path, sessionName: $0.key), $0.value) },
                           uniquingKeysWith: { first, _ in first })
            }
            let agents = worktree.agents?.map { originalAgent in
                var agent = originalAgent
                agent.sessionName = originalAgent.sessionName.map {
                    paneAlias(identity: identity, downstreamOwner: downstreamOwner, worktreePath: worktree.path, sessionName: $0)
                }
                agent.retainedSessionName = originalAgent.retainedSessionName.map {
                    paneAlias(identity: identity, downstreamOwner: downstreamOwner, worktreePath: worktree.path, sessionName: $0)
                }
                // The relay serves terminal and saved-conversation requests,
                // but its live Chat opener resolves only local worktrees.
                agent.chatAvailable = nil
                return agent
            }
            let row = worktree.with(
                path: worktreeAlias,
                repositoryID: repositoryAlias,
                layout: layout,
                origin: WorktreeOrigin(
                    deviceID: ownerID,
                    deviceLabel: depth == 0 ? remoteMac.label : worktree.origin!.deviceLabel,
                    relayDepth: depth + 1,
                    pushDelivery: worktree.origin?.pushDelivery
                ),
                route: WorktreeRoute(
                    repositoryID: repositoryAlias,
                    worktreeID: worktreeAlias
                ),
                sidebar: sidebar,
                agents: agents
            )
            items.append(CachedPromotedRow(
                original: original,
                promoted: row,
                depth: depth,
                ownerID: ownerID,
                worktreeAlias: worktreeAlias,
                worktreeTarget: worktreeTarget,
                paneTargets: paneTargets
            ))
        }
        promotedCacheByIdentity[identity] = CachedHostPromotion(
            label: remoteMac.label,
            sourceRows: rows,
            items: items
        )
        return items
    }

    private static func rowsEqual(_ lhs: [WorktreePanes], _ rhs: [WorktreePanes]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        let sameBuffer = lhs.withUnsafeBufferPointer { l in
            rhs.withUnsafeBufferPointer { r in l.baseAddress == r.baseAddress }
        }
        if sameBuffer { return true }
        return lhs == rhs
    }

    private func promoteLayout(
        _ layout: PaneLayoutNode,
        identity: RemoteMacIdentity,
        worktreePath: String,
        downstreamOwner: RemoteDeviceID?,
        paneTargets: inout [(alias: String, target: RelayedPaneTarget)]
    ) -> PaneLayoutNode {
        switch layout {
        case let .leaf(
            sessionName,
            title,
            attentionText,
            isBusy,
            attentionSource,
            attentionTimestamp
        ):
            let alias = paneAlias(identity: identity, downstreamOwner: downstreamOwner, worktreePath: worktreePath, sessionName: sessionName)
            paneTargets.append((
                alias: alias,
                target: RelayedPaneTarget(
                    identity: identity,
                    worktreePath: worktreePath,
                    sessionName: sessionName, downstreamOwnerID: downstreamOwner
                )
            ))
            return .leaf(
                sessionName: alias,
                title: title,
                attentionText: attentionText,
                isBusy: isBusy,
                attentionSource: attentionSource,
                attentionTimestamp: attentionTimestamp
            )
        case let .split(direction, ratio, left, right):
            return .split(
                direction: direction,
                ratio: ratio,
                left: promoteLayout(
                    left,
                    identity: identity,
                    worktreePath: worktreePath,
                    downstreamOwner: downstreamOwner,
                    paneTargets: &paneTargets
                ),
                right: promoteLayout(
                    right,
                    identity: identity,
                    worktreePath: worktreePath,
                    downstreamOwner: downstreamOwner,
                    paneTargets: &paneTargets
                )
            )
        }
    }

    private func pruneExpiredPendingRoutes() {
        let cutoff = now()
        pendingPanesByAlias = pendingPanesByAlias.filter {
            $0.value.expiresAt > cutoff
        }
        pendingWorktreesByAlias = pendingWorktreesByAlias.filter {
            $0.value.expiresAt > cutoff
        }
    }

    func worktreeAlias(for target: RelayedPaneTarget) -> String {
        alias(kind: "worktree", identity: target.identity, downstreamOwner: target.downstreamOwnerID, value: target.worktreePath)
    }

    private func paneAlias(identity: RemoteMacIdentity, downstreamOwner: RemoteDeviceID? = nil, worktreePath: String, sessionName: String) -> String {
        alias(kind: "pane", identity: identity, downstreamOwner: downstreamOwner, value: worktreePath, sessionName)
    }

    private func alias(kind: String, identity: RemoteMacIdentity, downstreamOwner: RemoteDeviceID? = nil, value: String...) -> String {
        let key = AliasKey(kind: kind, downstreamOwner: downstreamOwner, values: value)
        if let cached = aliasCacheByIdentity[identity]?[key] {
            return cached
        }
        aliasComputeCount &+= 1
        let computed = Self.computeAlias(key, identity: identity)
        if (aliasCacheByIdentity[identity]?.count ?? 0) >= Self.maxAliasesPerIdentity {
            aliasCacheByIdentity[identity]?.removeAll(keepingCapacity: true)
        }
        aliasCacheByIdentity[identity, default: [:]][key] = computed
        return computed
    }

    private static func computeAlias(_ key: AliasKey, identity: RemoteMacIdentity) -> String {
        var bytes = Data([key.downstreamOwner == nil ? 0 : 1])
        var fields = [Data(key.kind.utf8), Data(identity.id.value.utf8), identity.fingerprint.rawBytes]
        if let owner = key.downstreamOwner { fields.append(Data(owner.value.utf8)) }
        fields += key.values.map { Data($0.utf8) }
        for field in fields {
            withUnsafeBytes(of: UInt64(field.count).bigEndian) { bytes.append(contentsOf: $0) }
            bytes.append(field)
        }
        let digest = HMAC<SHA256>.authenticationCode(for: bytes, using: aliasKey)
        return "relay-\(key.kind)-\(Data(digest).base64URLEncodedString())"
    }
}

private extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Adapts a downstream SSH terminal client to the host agent's byte-stream
/// interface so an authenticated one-hop client can attach through this Mac.
final class RelayedTerminalByteStream:
    GrafttyKit.TerminalByteStream,
    GrafttyKit.TerminalSizeReporting,
    GrafttyKit.TerminalStreamControlForwarding,
    @unchecked Sendable {
    let inboundBytes: AsyncStream<Data>
    fileprivate var pagedEvents: AsyncStream<PagedTerminalEvent> {
        let buffer = pagedBuffer
        return AsyncStream(unfolding: { [self] in
            guard let event = await buffer.next() else { return nil }
            // The host requests this event only after forwarding earlier
            // output. Size callbacks must respect that same ordering.
            switch event {
            case .checkpoint(let checkpoint): reportPTYSize(cols: checkpoint.cols, rows: checkpoint.rows)
            case .grid(let cols, let rows): reportPTYSize(cols: cols, rows: rows)
            default: break
            }
            return event
        }, onCancel: { buffer.cancel() })
    }

    fileprivate var pagedRelayItems: AsyncStream<PagedTerminalRelayItem> {
        let buffer = pagedBuffer
        return AsyncStream(unfolding: { [self] in
            guard let item = await buffer.nextItem() else { return nil }
            switch item {
            case .event(.checkpoint(let checkpoint)):
                reportPTYSize(cols: checkpoint.cols, rows: checkpoint.rows)
            case .event(.grid(let cols, let rows)):
                reportPTYSize(cols: cols, rows: rows)
            case .rawBinary(let raw):
                if let grid = raw.metadata.checkpointGrid {
                    reportPTYSize(cols: grid.cols, rows: grid.rows)
                }
            default:
                break
            }
            return item
        }, onCancel: { buffer.cancel() })
    }

    private let client: any WebSocketClient & Sendable
    private let pagedBuffer = RelayedPagedEventBuffer()
    private static let trace = Logger(subsystem: "com.quotably.graftty", category: "terminal-relay")
    private let lock = NSLock()
    private let initialHello: Task<Void, Never>
    private var receiveTask: Task<Void, Never>?
    private var closed = false
    private var claimedControl = false
    /// The home host grants automatic control once per opening, so ask once.
    private var requestedAutomaticControl = false
    /// The outer owner's size, kept until the home host lets this relay apply it.
    private var requestedGrid: (cols: Int, rows: Int)?
    private var ownershipSnapshot: DisplayOwnershipSnapshot?
    private var latestPTYSize: (cols: UInt16, rows: UInt16)?
    private var ptySizeHandler: ((_ cols: UInt16, _ rows: UInt16) -> Void)?
    private var cols: Int
    private var rows: Int
    private let displayClientID: DisplayClientID

    var onPTYSize: ((_ cols: UInt16, _ rows: UInt16) -> Void)? {
        get { lock.withLock { ptySizeHandler } }
        set {
            let currentSize = lock.withLock {
                ptySizeHandler = newValue
                return latestPTYSize
            }
            if let newValue, let currentSize {
                newValue(currentSize.cols, currentSize.rows)
            }
        }
    }

    init(
        client: any WebSocketClient & Sendable,
        paged: Bool = false,
        displayClientID: DisplayClientID = DisplayClientID(UUID().uuidString),
        initialGrid: DisplayGrid = .daemonFallback,
        initialVisibility: TerminalVisibility = .visible
    ) {
        self.client = client
        self.displayClientID = displayClientID
        self.cols = Int(initialGrid.cols)
        self.rows = Int(initialGrid.rows)
        let buffer = pagedBuffer
        self.inboundBytes = AsyncStream(unfolding: {
            while let event = await buffer.next() {
                if case .output(let bytes) = event { return bytes }
            }
            return nil
        }, onCancel: { buffer.cancel() })
        self.initialHello = Task {
            if !client.didBundleHello {
                await client.sendHello(
                    clientID: displayClientID,
                    kind: .mac,
                    role: .preview,
                    visible: false,
                    cols: Int(initialGrid.cols),
                    rows: Int(initialGrid.rows)
                )
                if initialVisibility != .visible {
                    await client.sendVisibility(initialVisibility)
                }
            }
        }
        self.receiveTask = Task { [weak self, initialHello] in
            await initialHello.value
            guard let self else { return }
            while !Task.isCancelled {
                do {
                    switch try await client.receive() {
                    case .binary(let data) where !data.isEmpty:
                        guard await self.enqueuePagedEvent(.output(data)) else { await self.close(); return }
                    case .text(let text):
                        guard await self.handleTextFrame(text, paged: paged) else { await self.close(); return }
                    case .binary:
                        break
                    case .paged(let event):
                        guard paged, await self.enqueuePagedEvent(event) else { await self.close(); return }
                    case .rawPaged(let raw):
                        guard paged, await self.enqueueRelayItem(.rawBinary(raw)) else { await self.close(); return }
                    }
                } catch {
                    if paged, case TerminalSessionClient.ClientError.sessionEnded(let status) = error {
                        self.pagedBuffer.finish(exitStatus: Int32(clamping: status))
                    } else if !Task.isCancelled {
                        Self.trace.error("Downstream terminal receive failed: \(String(describing: error), privacy: .public)")
                    }
                    self.pagedBuffer.finish()
                    return
                }
            }
        }
    }

    func send(_ bytes: Data) async throws {
        guard !bytes.isEmpty else { return }
        await initialHello.value
        let state = lock.withLock {
            (
                isOpen: !closed,
                shouldClaim: claimControlIfNeededLocked(),
                cols: cols,
                rows: rows
            )
        }
        guard state.isOpen else { return }
        if state.shouldClaim {
            // REMOTE-13.19: the relay starts as a passive downstream viewer.
            // Input from the outer owner is an explicit claim.
            await client.sendHello(clientID: displayClientID, kind: .mac, role: .interactive,
                                   visible: true, cols: state.cols, rows: state.rows)
            await client.takeControl(
                clientID: displayClientID,
                kind: .mac,
                cols: state.cols,
                rows: state.rows
            )
        }
        try await client.send(.binary(bytes))
    }

    func resize(cols: Int, rows: Int) async {
        guard client.supportsWebControlTextFrames else {
            let isOpen = lock.withLock {
                self.cols = cols
                self.rows = rows
                return !closed
            }
            if isOpen { await client.resize(cols: cols, rows: rows) }
            return
        }
        let state = lock.withLock {
            self.cols = cols
            self.rows = rows
            requestedGrid = (cols, rows)
            let shouldRequest = !closed && !isOwnerLocked && !claimedControl && !requestedAutomaticControl
            if shouldRequest { requestedAutomaticControl = true }
            return (
                isOpen: !closed,
                isOwner: isOwnerLocked,
                shouldRequest: shouldRequest,
                authoritativeSize: latestPTYSize,
                sizeHandler: ptySizeHandler
            )
        }
        guard state.isOpen else { return }
        if state.isOwner {
            await applyRequestedGrid()
            return
        }
        // The outer session accepted this size before the home host could
        // reject it. Reassert the actual grid even when it has not changed.
        if let size = state.authoritativeSize {
            state.sizeHandler?(size.cols, size.rows)
        }
        if state.shouldRequest {
            // REMOTE-13.19: only the outer owner's sizes reach this stream, so
            // its device just opened the pane. An interactive hello asks for
            // automatic control and, unlike takeControl, leaves another device's explicit
            // takeover on the home host in place.
            await initialHello.value
            guard lock.withLock({ !closed }) else { return }
            await client.sendHello(clientID: displayClientID, kind: .mac, role: .interactive,
                                   visible: true, cols: cols, rows: rows)
        }
    }

    /// Sends the outer owner's latest size while this relay controls the pane.
    /// Resizes and ownership changes arrive on different tasks, so repeat
    /// until the last size sent is the latest one.
    private func applyRequestedGrid() async {
        var sent: (cols: Int, rows: Int)?
        while let next = lock.withLock({ () -> (epoch: UInt64, cols: Int, rows: Int)? in
            guard !closed, isOwnerLocked, let epoch = ownershipSnapshot?.epoch, let grid = requestedGrid,
                  sent?.cols != grid.cols || sent?.rows != grid.rows else { return nil }
            return (epoch, grid.cols, grid.rows)
        }) {
            await client.ownerResize(clientID: displayClientID, epoch: next.epoch, cols: next.cols, rows: next.rows)
            sent = (next.cols, next.rows)
        }
    }

    private var isOwnerLocked: Bool {
        ownershipSnapshot?.ownerClientID == displayClientID
            && ownershipSnapshot?.ownerKind == .mac
    }

    /// The downstream transport can outpace a mobile channel. Waiting here
    /// stops this relay's reads, which paces the upstream host. Overflow stays
    /// fatal because skipping VT bytes would corrupt the replay.
    private func enqueuePagedEvent(_ event: PagedTerminalEvent) async -> Bool {
        await enqueueRelayItem(.event(event))
    }

    private func handleTextFrame(_ text: String, paged: Bool) async -> Bool {
        if paged, let event = try? PagedTerminalEnvelope.parse(text).event {
            return await enqueuePagedEvent(event)
        }
        guard let envelope = try? WebControlEnvelope.parse(Data(text.utf8))
        else { return true }
        switch envelope {
        case .ownership(let snapshot):
            if handleOwnershipSnapshot(snapshot) { await applyRequestedGrid() }
        case .grid(let cols, let rows):
            reportPTYSize(cols: cols, rows: rows)
        case .streamSync(let incarnation, let mutationEpoch, let seq) where paged:
            let cursor = TerminalResumeCursor(
                incarnation: incarnation,
                mutationEpoch: mutationEpoch,
                lastSeq: seq
            )
            return await enqueueRelayItem(.streamSync(cursor))
        case .resize, .hello, .takeControl, .ownerResize, .imagePaste,
             .visibility, .pause, .resume, .streamSync, .resumeAck:
            break
        }
        return true
    }

    /// Returns true when control was just granted. A new epoch is a new grant
    /// even if the loss before it was never seen here. The home host's terminal
    /// keeps its old size until an owner resize, even if the snapshot already
    /// shows ours: a pane that never had an owner records the hello's size.
    private func handleOwnershipSnapshot(
        _ snapshot: DisplayOwnershipSnapshot
    ) -> Bool {
        var gainedControl = false
        let callback: ((_ cols: UInt16, _ rows: UInt16) -> Void)? =
            lock.withLock {
            let previousOwnedEpoch = isOwnerLocked ? ownershipSnapshot?.epoch : nil
            if let previous = ownershipSnapshot,
               (snapshot.epoch < previous.epoch
                    || (snapshot.epoch == previous.epoch
                        && snapshot.revision < previous.revision)) {
                return nil
            }
            ownershipSnapshot = snapshot
            claimedControl = isOwnerLocked
            gainedControl = isOwnerLocked && previousOwnedEpoch != snapshot.epoch
            // An ownerless epoch-zero greeting echoes our hello dimensions;
            // only the source's grid or a claimed display can size followers.
            guard !snapshot.isOwnerless || snapshot.epoch > 0 else { return nil }
            let size = (snapshot.grid.cols, snapshot.grid.rows)
            let changed = latestPTYSize?.cols != size.0
                || latestPTYSize?.rows != size.1
            latestPTYSize = size
            return changed ? ptySizeHandler : nil
        }
        callback?(snapshot.grid.cols, snapshot.grid.rows)
        return gainedControl
    }

    private func reportPTYSize(cols: UInt16, rows: UInt16) {
        let callback: ((_ cols: UInt16, _ rows: UInt16) -> Void)? =
            lock.withLock {
            let changed = latestPTYSize?.cols != cols
                || latestPTYSize?.rows != rows
            latestPTYSize = (cols, rows)
            return changed ? ptySizeHandler : nil
        }
        callback?(cols, rows)
    }

    func close() async {
        let task = lock.withLock { () -> Task<Void, Never>? in
            guard !closed else { return nil }
            closed = true
            ptySizeHandler = nil
            let task = receiveTask
            receiveTask = nil
            return task
        }
        initialHello.cancel()
        task?.cancel()
        client.close()
        pagedBuffer.finish()
    }

    fileprivate func request(_ request: PagedTerminalRequest) async throws {
        guard lock.withLock({ !closed }) else { throw CancellationError() }
        try await client.send(.text(try PagedTerminalEnvelope(request: request).encoded()))
    }

    func forwardVisibility(_ visibility: TerminalVisibility) async {
        await initialHello.value
        guard lock.withLock({ !closed }) else { return }
        await client.sendVisibility(visibility)
    }

    func forwardPause() async {
        guard lock.withLock({ !closed }) else { return }
        await client.sendPause()
    }

    func forwardResume(incarnation: UInt64, mutationEpoch: UInt64, lastSeq: UInt64) async {
        guard lock.withLock({ !closed }) else { return }
        await client.sendResume(incarnation: incarnation, mutationEpoch: mutationEpoch, lastSeq: lastSeq)
    }

    private func enqueueRelayItem(_ item: PagedTerminalRelayItem) async -> Bool {
        await pagedBuffer.waitForCapacity()
        switch pagedBuffer.enqueueItem(item) {
        case .accepted:
            return true
        case .finished:
            return false
        case .overflow:
            Self.trace.error("Downstream terminal relay buffer overflowed")
            return false
        }
    }

    private func claimControlIfNeededLocked() -> Bool {
        guard !closed, !claimedControl else { return false }
        claimedControl = true
        return true
    }
}

/// Keeps snapshot dimensions and history framing intact across the hop.
/// Conforms to `PagedTerminalRawForwardingStream` so compressed `PagedTerminalBinary`
/// checkpoints and pages pass through without decode/re-encode copies.
final class RelayedPagedTerminalStream:
    GrafttyKit.PagedTerminalRawForwardingStream,
    GrafttyKit.TerminalSizeReporting,
    GrafttyKit.TerminalStreamControlForwarding,
    @unchecked Sendable {
    var events: AsyncStream<PagedTerminalEvent> { stream.pagedEvents }
    var relayItems: AsyncStream<PagedTerminalRelayItem> { stream.pagedRelayItems }
    private let stream: RelayedTerminalByteStream
    var onPTYSize: ((UInt16, UInt16) -> Void)? {
        get { stream.onPTYSize }
        set { stream.onPTYSize = newValue }
    }
    init(
        client: any WebSocketClient & Sendable,
        displayClientID: DisplayClientID = DisplayClientID(UUID().uuidString),
        initialGrid: DisplayGrid = .daemonFallback,
        initialVisibility: TerminalVisibility = .visible
    ) throws {
        guard client.supportsPagedHistory else {
            client.close()
            throw PagedZmxAttachEngine.Error.unsupported
        }
        stream = RelayedTerminalByteStream(
            client: client,
            paged: true,
            displayClientID: displayClientID,
            initialGrid: initialGrid,
            initialVisibility: initialVisibility
        )
    }
    func send(_ bytes: Data) async throws { try await stream.send(bytes) }
    func resize(cols: Int, rows: Int) async { await stream.resize(cols: cols, rows: rows) }
    func close() async { await stream.close() }
    func requestHistory(_ request: PagedTerminalHistoryRequest) async throws { try await stream.request(.history(request)) }
    func requestCheckpoint() async throws { try await stream.request(.checkpoint) }
    func forwardVisibility(_ visibility: TerminalVisibility) async { await stream.forwardVisibility(visibility) }
    func forwardPause() async { await stream.forwardPause() }
    func forwardResume(incarnation: UInt64, mutationEpoch: UInt64, lastSeq: UInt64) async {
        await stream.forwardResume(incarnation: incarnation, mutationEpoch: mutationEpoch, lastSeq: lastSeq)
    }
}
