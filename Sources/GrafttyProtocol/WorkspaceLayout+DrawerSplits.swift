import Foundation

/// Side-by-side shells in the terminal drawer. `terminals` stays the full list
/// of drawer shells, so a version without splits shows each one as its own tab.
public extension WorkspaceLayout {
    /// One drawer tab: a shell, or shells split from one another.
    indirect enum DrawerTab: Codable, Sendable, Equatable {
        case terminal(Session)
        case split(vertical: Bool, ratio: Double, first: DrawerTab, second: DrawerTab)

        public var sessions: [Session] {
            switch self {
            case .terminal(let session): [session]
            case .split(_, _, let first, let second): first.sessions + second.sessions
            }
        }

        /// Without a replacement the shell leaves, and a split left with one side becomes that side.
        func replacing(_ session: Session, with replacement: DrawerTab?) -> DrawerTab? {
            switch self {
            case .terminal(let current): return current == session ? replacement : self
            case .split(let vertical, let ratio, let first, let second):
                let a = first.replacing(session, with: replacement)
                let b = second.replacing(session, with: replacement)
                if let a, let b { return .split(vertical: vertical, ratio: ratio, first: a, second: b) }
                return a ?? b
            }
        }
    }

    /// The drawer's tabs, each shell in exactly one of them.
    var drawerTabs: [DrawerTab] {
        var tabs: [DrawerTab] = [], placed: Set<Session> = []
        for session in terminals where !placed.contains(session) {
            let tab = drawerTab(containing: session) ?? .terminal(session)
            placed.formUnion(tab.sessions)
            tabs.append(tab)
        }
        return tabs
    }

    /// The tab the drawer shows.
    var selectedDrawerTab: DrawerTab? { selectedTerminal.flatMap(drawerTab(containing:)) }

    func drawerTab(containing session: Session) -> DrawerTab? {
        guard terminals.contains(session) else { return nil }
        return drawerSplits?.first { $0.sessions.contains(session) } ?? .terminal(session)
    }

    /// The shell that names a tab and takes focus when the tab is picked.
    func activeTerminal(in tab: DrawerTab) -> Session {
        let sessions = tab.sessions
        return selectedTerminal.flatMap { sessions.contains($0) ? $0 : nil } ?? sessions[0]
    }

    /// The shell that takes over when one half of a split tab closes. A layout can
    /// still list shells that have ended, so callers that know pass `isLive`.
    func drawerNeighbor(of session: Session, where isLive: (Session) -> Bool = { _ in true }) -> Session? {
        guard let sessions = drawerTab(containing: session)?.sessions, let index = sessions.firstIndex(of: session) else { return nil }
        return sessions[..<index].last(where: isLive) ?? sessions[(index + 1)...].first(where: isLive)
    }
}

public extension WorkspaceLayout.Edge {
    init(_ direction: PaneSplitDirection) {
        switch direction {
        case .left: self = .left
        case .right: self = .right
        case .up: self = .top
        case .down: self = .bottom
        }
    }
}
