#if canImport(UIKit)
import Foundation
import GrafttyCommandUI
import GrafttyProtocol
import GrafttyRemoteClient
import GrafttyWatchKit

extension Host: WatchProjectionHost {}

extension WatchAttentionProjection {
    @MainActor
    static func snapshot(from state: MultiHostFeedState, hosts: [Host], previous: WatchAttentionSnapshot,
                         icons: ProjectIconCache? = nil, drawings: WorktreeDrawingCache? = nil) -> WatchAttentionSnapshot {
        let unavailable = hosts.filter { !state.isLive($0.id) }
        let unavailableIDs = Set(unavailable.map(\.id))
        let hostsByID = Dictionary(hosts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let projects = Dictionary(state.projects.map { (ProjectIconCache.Key($0), $0) }, uniquingKeysWith: { first, _ in first })
        var liveWorktrees = Set<String>()
        var cards: [WatchAttentionCard] = []
        var terminals: [WatchTerminalTarget] = []
        for row in state.rows {
            guard let hostID = state.hostID(for: row), let host = hostsByID[hostID] else { continue }
            if state.isLive(hostID) { liveWorktrees.insert(MergedWorktreeList.identity(row)) }
            let panes = terminalTargets(row, host: host)
            terminals += panes
            if var card = card(row, host: host, terminals: panes) {
                let data = MobileWorktreeIdentity.iconData(for: row, in: icons?.icons, drawings: drawings?.images)
                let project = projects[.init(row)] ?? projects[.init(projectID: SidebarProjection.projectID(row), owner: nil)]
                card.artwork = artwork(for: row, project: project, imageData: data)
                cards.append(card)
            }
        }
        // A current row supersedes the entire cached worktree, including a
        // resolved question or a pane that disappeared on another route.
        let visibleCards = Set(cards.map(\.id))
        cards += previous.cards.filter {
            unavailableIDs.contains($0.hostID) && !liveWorktrees.contains($0.id) && !visibleCards.contains($0.id)
        }
        let visibleTerminals = Set(terminals.map(\.id))
        terminals += (previous.terminals ?? []).filter { target in
            guard unavailableIDs.contains(target.hostID), !visibleTerminals.contains(target.id) else { return false }
            guard let id = target.resourceID, let separator = id.lastIndex(of: "\u{0}") else { return true }
            return !liveWorktrees.contains(String(id[..<separator]))
        }
        cards.sort { ($0.timestamp ?? .distantPast) > ($1.timestamp ?? .distantPast) }
        var snapshot = WatchAttentionSnapshot(cards: cards, updatedAt: .now, unavailableHosts: unavailable.map(\.label),
                     omittedCount: unavailableIDs.isEmpty ? 0 : previous.omittedCount, terminals: terminals,
                     omittedTerminalCount: unavailableIDs.isEmpty ? 0 : previous.omittedTerminalCount ?? 0)
        snapshot.directGrants = previous.directGrants?.filter { key, _ in
            hosts.contains { $0.id.uuidString == key }
        }
        return snapshot
    }
}
#endif
