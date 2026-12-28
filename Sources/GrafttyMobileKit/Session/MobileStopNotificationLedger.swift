import Foundation
import GrafttyCommandUI
import GrafttyProtocol

struct MobileStopNotificationRoute: Codable, Equatable, Sendable {
    let hostID: UUID
    let worktreePath: String
    let worktreeID: String?
    let originDeviceID: RemoteDeviceID?
    let paneID: String?
    var paneSlotID: String? = nil
    var originFingerprint: RemoteIdentityFingerprint? = nil

    func matches(_ row: WorktreePanes) -> Bool {
        if let worktreeID, let originDeviceID {
            return row.sidebar?.id == worktreeID && row.origin?.deviceID == originDeviceID
        }
        return row.path == worktreePath
            && (worktreeID == nil || row.sidebar?.id == worktreeID)
            && (originDeviceID == nil || row.origin?.deviceID == originDeviceID)
    }

    func pane(in row: WorktreePanes) -> PaneLayoutNode.Leaf? {
        let leaves = row.layout?.leaves ?? []
        if let paneSlotID { return leaves.first { row.sidebar?.paneIDs?[$0.sessionName] == paneSlotID } }
        if let paneID { return leaves.first { $0.sessionName == paneID } }
        return leaves.count == 1 ? leaves.first : nil
    }
}

/// Resolves fresh authenticated snapshots before committing any navigation.
enum MobileNotificationActivation {
    enum Failure: Error { case worktreeUnavailable, paneUnavailable, notReady }
    struct Target {
        let rows: [WorktreePanes]
        let worktree: WorktreePanes
        let pane: PaneLayoutNode.Leaf
    }

    @MainActor static func resolve(_ route: MobileStopNotificationRoute,
        fetch: () async throws -> [WorktreePanes], reopen: (String) async throws -> Void,
        isCurrent: () -> Bool,
        retryFetchFailure: (Error) -> Bool = { _ in false },
        waitBeforeRetry: () async throws -> Void = { try await Task.sleep(for: .seconds(1)) },
        pause: () async throws -> Void = WorktreeLayoutAwait.pauseBetweenSnapshots
    ) async throws -> Target {
        func checkCurrent() throws {
            try Task.checkCancellation()
            guard isCurrent() else { throw CancellationError() }
        }
        var mayRetry = true
        func fetchSnapshot() async throws -> [WorktreePanes] {
            do {
                return try await fetch()
            } catch {
                guard mayRetry, retryFetchFailure(error) else { throw error }
                mayRetry = false
                try checkCurrent()
                try await waitBeforeRetry()
                try checkCurrent()
                return try await fetch()
            }
        }
        try checkCurrent()
        var rows = try await fetchSnapshot()
        try checkCurrent()
        guard let original = rows.first(where: route.matches), original.state.hasOnDiskWorktree
        else { throw Failure.worktreeUnavailable }
        if original.state == .closed {
            try await reopen(original.path)
            try checkCurrent()
            rows = try await fetchSnapshot()
        }
        let target = try await WorktreeLayoutAwait.poll(rows: rows, fetch: fetchSnapshot, checkCurrent: checkCurrent,
                                                        pause: pause) { rows -> Target? in
            guard let row = rows.first(where: route.matches), row.state.hasOnDiskWorktree
            else { throw Failure.worktreeUnavailable }
            guard row.state == .running, row.layout?.leaves.isEmpty == false else { return nil }
            guard let pane = route.pane(in: row) else { throw Failure.paneUnavailable }
            return .init(rows: rows, worktree: row, pane: pane)
        }
        guard let target else { throw Failure.notReady }
        return target
    }
}

struct MobileStopNotification: Sendable {
    let identifier: String
    let pushDelivery: PushDeliveryScope?
    let timestamp: Date
    let title: String
    let subtitle: String
    let body: String
    let route: MobileStopNotificationRoute

    func selectsPush(for scope: PushDeliveryScope?, pinnedHosts: Set<RemoteDeviceID>) -> Bool {
        guard let origin = route.originDeviceID, pinnedHosts.contains(origin) else { return false }
        return pushDelivery?.selectsPush(for: scope, occurredAt: timestamp) == true
    }
}

/// Durable high-water marks prevent polling, transport reconnects, and view recreation from replaying stops.
struct MobileStopNotificationLedger: Codable, Equatable {
    private var timestamps: [String: Double] = [:]
    // Optional for ledgers written before cross-connection receipts existed.
    // Connection-local watermarks still reject old snapshots; these bounded
    // receipts recognize the same occurrence arriving through another route.
    private var receipts: [String]?

    private mutating func rememberStop(_ stop: SidebarAgentStop, row: WorktreePanes) -> Bool {
        rememberOccurrence(["stop", stop.agentName, stop.providerSessionKey ?? "",
                            stop.paneSlotID ?? "", String(stop.timestamp.bitPattern)], row: row)
    }

    private mutating func rememberInput(_ item: SidebarActivityItem, time: Double, row: WorktreePanes) -> Bool {
        let slot = item.paneID.flatMap { row.sidebar?.paneIDs?[$0] }
        // A session alias alone cannot identify a pane across relay routes.
        guard item.paneID == nil || slot != nil else { return true }
        // The host can rename an open prompt in place, so its text does not identify it (AGENT-3.7).
        return rememberOccurrence(["input", item.paneID == nil ? "worktree" : "pane",
                                   slot ?? "", String(time.bitPattern)], row: row)
    }

    private mutating func rememberOccurrence(_ occurrence: [String], row: WorktreePanes) -> Bool {
        guard let owner = row.origin?.deviceID.value, !owner.isEmpty,
              let worktree = row.sidebar?.id, !worktree.isEmpty else { return true }
        let receipt = ([owner, worktree] + occurrence)
            .map { "\($0.utf8.count):\($0)" }.joined()
        guard receipts?.contains(receipt) != true else { return false }
        var updated = receipts ?? []
        updated.append(receipt)
        if updated.count > 2048 { updated.removeFirst(updated.count - 2048) }
        receipts = updated
        return true
    }

    mutating func receive(_ rows: [WorktreePanes], hostID: UUID) -> [MobileStopNotification] {
        var notifications: [MobileStopNotification] = []
        for row in rows {
            let identity = [hostID.uuidString, row.origin?.deviceID.value ?? "", row.sidebar?.id ?? row.path]
                .map { "\($0.utf8.count):\($0)" }.joined()
            let activity = SidebarProjection.activity([row])
            let stop = [row.sidebar?.lastAgentStop, row.sidebar?.unseenAgentStop]
                .compactMap { $0 }.max { $0.timestamp < $1.timestamp }
            let stopPane = stop.flatMap { stop in
                let item = SidebarActivityItem(id: identity + ":stop", projectID: SidebarProjection.projectID(row),
                    worktreeID: row.path, paneID: nil, projectName: row.repoDisplayName, worktreeName: row.displayName,
                    title: stop.title, occurrence: stop.occurrence, isBusy: false, agentStop: stop)
                return SidebarProjection.attentionPaneRoute(for: item, in: row)
            }
            func notification(title: String?, body: String, paneID: String?,
                              paneSlotID: String?, timestamp: Date) -> MobileStopNotification {
                .init(identifier: "mobile-agent-stop:" + identity, pushDelivery: row.origin?.pushDelivery, timestamp: timestamp,
                    title: row.sidebar?.brief?.title ?? title ?? row.displayName,
                    subtitle: [row.effectiveEmoji, row.repoDisplayName, row.displayName].compactMap { $0 }.joined(separator: " · "),
                    body: body, route: .init(hostID: hostID, worktreePath: row.path,
                        worktreeID: row.sidebar?.id, originDeviceID: row.origin?.deviceID, paneID: paneID,
                        paneSlotID: paneSlotID ?? paneID.flatMap { row.sidebar?.paneIDs?[$0] }))
            }
            if let stop, stop.timestamp >= (timestamps[identity] ?? -.infinity) {
                let isNew = stop.timestamp != timestamps[identity]
                timestamps[identity] = stop.timestamp
                // Remember acknowledged questions too, so stale snapshots on
                // another route cannot announce them as new.
                if let question = stop.question, rememberStop(stop, row: row),
                   isNew, row.sidebar?.unseenAgentStop?.occurrence == stop.occurrence {
                    notifications.append(notification(title: stop.recap?.title,
                        body: question, paneID: stopPane,
                        paneSlotID: stop.paneSlotID, timestamp: stop.stoppedAt))
                }
            }
            for item in activity where item.agentStop == nil && item.occurrence?.source == .agentStop {
                guard let timestamp = item.occurrence?.timestamp else { continue }
                let time = timestamp.timeIntervalSinceReferenceDate
                let key = identity + ":input:" + item.id
                if time == timestamps[key] { _ = rememberInput(item, time: time, row: row) }
                guard time > (timestamps[key] ?? -.infinity) else { continue }
                timestamps[key] = time
                let paneID = SidebarProjection.attentionPaneRoute(for: item, in: row)
                if let stop, time <= stop.timestamp, paneID == stopPane { continue }
                guard rememberInput(item, time: time, row: row) else { continue }
                notifications.append(notification(title: nil, body: AgentPermissionText.withoutAction(item.title), paneID: paneID,
                    paneSlotID: item.paneID.flatMap { row.sidebar?.paneIDs?[$0] }, timestamp: timestamp))
            }
        }
        return notifications
    }
}
