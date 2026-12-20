import Foundation

/// Watch snapshots arrive newest first, without the phone's project order or preview files.
public struct WatchHome {
    public enum Filter: Int, CaseIterable {
        case all, quick, reply, terminal
    }

    public struct Project: Identifiable {
        public struct ID: Hashable {
            let hostID: UUID
            let host: String
            let projectID: String
        }

        public let id: ID
        public let name: String
        public var host: String { id.host }
        public fileprivate(set) var visible: [WatchAttentionCard] = []
        public fileprivate(set) var overflow: [WatchAttentionCard] = []
        public fileprivate(set) var older: [WatchAttentionCard] = []
        public fileprivate(set) var notices: [WatchAttentionCard] = []
        public var liveCount: Int { visible.count + overflow.count }
    }

    public let projects: [Project]
    private var counts: [Filter: Int] = [:]

    public func count(for filter: Filter) -> Int { counts[filter, default: 0] }

    public init(cards: [WatchAttentionCard], filter: Filter = .all, now: Date = .now) {
        var order: [Project.ID] = []
        var groups: [Project.ID: Project] = [:]
        for card in cards {
            let id = Project.ID(hostID: card.hostID, host: card.host, projectID: card.projectID ?? card.project)
            if groups[id] == nil {
                order.append(id)
                groups[id] = Project(id: id, name: card.project)
            }
            if card.isNotice == true {
                if filter == .all { groups[id]?.notices.append(card) }
            } else if let date = card.timestamp, now.timeIntervalSince(date) >= 6 * 3600 {
                if filter == .all { groups[id]?.older.append(card) }
            } else {
                counts[.all, default: 0] += 1
                counts[card.replyKind, default: 0] += 1
                if filter == .all || filter == card.replyKind {
                    groups[id]?.visible.append(card)
                }
            }
        }

        var live: [Project] = []
        var folded: [Project] = []
        for id in order {
            guard var group = groups[id] else { continue }
            if group.visible.isEmpty {
                if filter == .all { folded.append(group) }
                continue
            }
            if filter == .all {
                group.visible.sort { $0.replyKind.rawValue < $1.replyKind.rawValue }
                group.overflow = Array(group.visible.dropFirst(3))
                group.visible = Array(group.visible.prefix(3))
            }
            live.append(group)
        }
        projects = live + folded
    }
}

public extension WatchAttentionCard {
    /// A stopped turn without choices still supports dictation on Watch.
    var replyKind: WatchHome.Filter {
        guard target != nil else { return .terminal }
        return options.isEmpty ? .reply : .quick
    }
}
