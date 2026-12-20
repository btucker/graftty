import Foundation

/// Both Watch routes deliver cards newest first. Preserve that order within each reply kind.
public struct WatchHome {
    public enum Filter: CaseIterable {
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
        public var liveCount: Int { visible.count }
    }

    public private(set) var projects: [Project] = []
    public private(set) var older: [WatchAttentionCard] = []
    public private(set) var terminal: [WatchAttentionCard] = []
    public private(set) var notices: [WatchAttentionCard] = []
    public fileprivate(set) var nextQuestion: WatchAttentionCard?
    private var counts: [Filter: Int] = [:]

    public func count(for filter: Filter) -> Int { counts[filter, default: 0] }

    public init(cards: [WatchAttentionCard], filter: Filter = .all, now: Date = .now) {
        var indices: [Project.ID: Int] = [:]
        for card in cards {
            if card.isNotice == true {
                if filter == .all { notices.append(card) }
            } else if card.target == nil {
                counts[.terminal, default: 0] += 1
                if filter == .all || filter == .terminal { terminal.append(card) }
            } else if let date = card.timestamp, now.timeIntervalSince(date) >= 6 * 3600 {
                if filter == .all { older.append(card) }
            } else {
                let kind: Filter = card.options.isEmpty ? .reply : .quick
                counts[.all, default: 0] += 1
                counts[kind, default: 0] += 1
                guard filter == .all || filter == kind else { continue }
                let id = Project.ID(hostID: card.hostID, host: card.host, projectID: card.projectID ?? card.project)
                let index = indices[id] ?? projects.count
                if index == projects.count {
                    indices[id] = index
                    projects.append(Project(id: id, name: card.project))
                }
                projects[index].visible.append(card)
            }
        }
        for index in projects.indices {
            projects[index].visible.sort { !$0.options.isEmpty && $1.options.isEmpty }
        }
    }
}

public extension WatchInboxModel {
    func home(filter: WatchHome.Filter = .all, now: Date = .now) -> WatchHome {
        var home = WatchHome(cards: snapshot.cards.filter { replyState(for: $0) != .sent }, filter: filter, now: now)
        home.nextQuestion = home.projects.lazy.flatMap(\.visible).first { canAnswer($0) }
        return home
    }
}
