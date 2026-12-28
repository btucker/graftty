import Foundation

/// Device-local presentation. Session references never own or stop processes.
public struct WorkspaceLayout<Session: Hashable & Codable & Sendable>: Codable, Sendable, Equatable {
    public enum Edge: String, Codable, Sendable, CaseIterable { case left, right, top, bottom }
    public struct Group: Codable, Sendable, Equatable, Identifiable {
        public let id: UUID
        public var sessions: [Session]
        public var selected: Session
        public init(id: UUID = UUID(), sessions: [Session], selected: Session) {
            self.id = id; self.sessions = sessions; self.selected = selected
        }
    }
    public indirect enum Node: Codable, Sendable, Equatable {
        case group(UUID)
        case split(vertical: Bool, ratio: Double, first: Node, second: Node)

        public func replacing(_ id: UUID, with replacement: Node?) -> Node? {
            switch self {
            case .group(let current): return current == id ? replacement : self
            case .split(let vertical, let ratio, let first, let second):
                let a = first.replacing(id, with: replacement)
                let b = second.replacing(id, with: replacement)
                if let a, let b { return .split(vertical: vertical, ratio: ratio, first: a, second: b) }
                return a ?? b
            }
        }

        public var groupIDs: [UUID] {
            switch self {
            case .group(let id): [id]
            case .split(_, _, let first, let second): first.groupIDs + second.groupIDs
            }
        }
    }

    public let version: Int
    public var root: Node?
    public private(set) var groups: [Group]
    public private(set) var terminals: [Session]
    public private(set) var selectedTerminal: Session?
    public private(set) var lastAgent: Session?
    /// The active presentation may be retained content with no live terminal.
    public private(set) var focusedSession: Session?
    public var drawerVisible: Bool
    public var drawerHeight: Double
    /// Drawer tabs that hold more than one shell. Absent in layouts saved before drawer
    /// splits; a version without them ignores this and shows each shell as a tab.
    private(set) var drawerSplits: [DrawerTab]?
    /// Agent tabs this viewer shows as Chat. Every other tab shows Terminal.
    /// Optional so a layout saved before Chat existed still loads.
    public private(set) var chatSessions: Set<Session>?
    /// Ended agents this viewer has already been shown, so a dismissed one stays hidden.
    /// Absent in layouts saved before these were tracked, which cannot tell the two apart.
    private var shownEnds: Set<Session>?
    /// The user's tile order. Absent in layouts saved before the gallery.
    private var storedGalleryOrder: [Session]?
    /// The user's choice to show or hide the gallery; nil follows the agent count.
    public var galleryVisible: Bool?
    public var sessions: [Session] { groups.flatMap(\.sessions) + terminals }
    /// Visible canvas groups in spatial order, with each group's tab order.
    public var canvasSessions: [Session] {
        (root?.groupIDs ?? []).flatMap { id in groups.first { $0.id == id }?.sessions ?? [] }
    }

    public init(root: Node? = nil, groups: [Group] = []) {
        version = 1
        self.root = root
        self.groups = groups
        terminals = []
        drawerVisible = false
        drawerHeight = 240
        lastAgent = groups.first?.selected
        shownEnds = []
    }

    public static func clampedDrawerHeight(_ requested: Double, available: Double) -> Double {
        let maximum = available.isFinite ? max(0, available * 0.7) : 0
        return min(max(min(120, maximum), requested.isFinite ? requested : 240), maximum)
    }

    public static func resizedDrawerHeight(_ requested: Double, by delta: Double, available: Double) -> Double {
        clampedDrawerHeight(clampedDrawerHeight(requested, available: available) + delta, available: available)
    }

    /// Where a drop on a stage pane lands: its side thirds split left or right,
    /// the top or bottom of the middle splits above or below, and the center replaces (LAYOUT-2.261).
    public static func dropEdge(x: Double, y: Double, width: Double, height: Double) -> Edge? {
        if x < width * 0.3 { return .left }
        if x > width * 0.7 { return .right }
        if y < height * 0.3 { return .top }
        if y > height * 0.7 { return .bottom }
        return nil
    }

    public func group(containing session: Session) -> Group? { groups.first { $0.sessions.contains(session) } }

    /// Every agent, on stage or off, in tile order: the user's order first,
    /// then any agent not yet placed, in canvas order.
    public var gallerySessions: [Session] {
        let placed = groups.flatMap(\.sessions)
        let inCanvasOrder = (root?.groupIDs ?? []).flatMap { id in groups.first { $0.id == id }?.sessions ?? [] }
            + placed.filter { session in !(root?.groupIDs ?? []).contains { group(containing: session)?.id == $0 } }
        let ordered = (storedGalleryOrder ?? []).filter(placed.contains)
        return ordered + inCanvasOrder.filter { !ordered.contains($0) }
    }

    /// Whether the session is the one a stage pane shows.
    public func isOnStage(_ session: Session) -> Bool {
        guard let group = group(containing: session) else { return false }
        return group.selected == session && root?.groupIDs.contains(group.id) == true
    }

    /// Whether the stage or the open drawer shows the session.
    public func isShown(_ session: Session) -> Bool {
        isOnStage(session) || (drawerVisible && selectedTerminal == session)
    }

    /// The stage pane that a newly staged agent replaces.
    public var focusedGroupID: UUID? {
        focusedSession.flatMap { group(containing: $0)?.id }
            ?? lastAgent.flatMap { group(containing: $0)?.id }
            ?? root?.groupIDs.first ?? groups.first?.id
    }

    public func showsGallery(agentCount: Int) -> Bool { galleryVisible ?? (agentCount >= 2) }
    /// The toolbar's sidebar button: shows a hidden gallery and hides a shown one (IPAD-1.41).
    public mutating func toggleGallery(agentCount: Int) { galleryVisible = !showsGallery(agentCount: agentCount) }

    /// Puts an agent on stage in the focused pane, or focuses the pane that
    /// already shows it, so that no terminal is shown twice.
    public mutating func stage(_ session: Session) {
        guard groups.contains(where: { $0.sessions.contains(session) }) else { return }
        if isOnStage(session) { select(session); return }
        guard let target = focusedGroupID else { return }
        if group(containing: session)?.id == target { select(session) } else { move(session, to: target) }
        focusedSession = session
    }

    /// Takes a pane off a split stage, keeping its agents off stage in a
    /// neighbouring pane. The last pane stays.
    @discardableResult
    public mutating func removePane(_ id: UUID) -> Bool {
        let order = root?.groupIDs ?? []
        guard groups.count > 1, let removed = groups.first(where: { $0.id == id }),
              let position = order.firstIndex(of: id) else { return false }
        let neighbour = position > 0 ? order[position - 1] : order.dropFirst().first
        guard let neighbour, let index = groups.firstIndex(where: { $0.id == neighbour }) else { return false }
        groups[index].sessions.append(contentsOf: removed.sessions)
        let neighbourSelected = groups[index].selected
        groups.removeAll { $0.id == id }
        root = root?.replacing(id, with: nil)
        if let focused = focusedSession, removed.sessions.contains(focused) { focusedSession = neighbourSelected }
        if let last = lastAgent, removed.sessions.contains(last) { lastAgent = neighbourSelected }
        return true
    }

    /// A shell has no tile, so one a stage change leaves hidden in a pane goes
    /// back to the terminal drawer, where it is listed (LAYOUT-2.255).
    public mutating func returnHiddenShellsToDrawer(isAgent: (Session) -> Bool) {
        let hidden = groups.flatMap { group in group.sessions.filter { $0 != group.selected && !isAgent($0) } }
        for shell in hidden { moveToDrawer(shell) }
    }

    @discardableResult
    public mutating func moveTile(_ session: Session, relativeTo target: Session, after: Bool) -> Bool {
        var order = gallerySessions
        guard session != target, order.contains(session), order.contains(target) else { return false }
        order.removeAll { $0 == session }
        guard let index = order.firstIndex(of: target) else { return false }
        order.insert(session, at: index + (after ? 1 : 0))
        storedGalleryOrder = order
        return true
    }

    /// `isAgent` tells agents from shells, which can share the stage: a new
    /// agent joins the last agent's pane, never a shell's, so no shell is hidden.
    public mutating func addAgent(_ session: Session, isAgent: (Session) -> Bool = { _ in true }) {
        guard !sessions.contains(session) else { select(session); return }
        storedGalleryOrder = gallerySessions + [session]
        // A second agent opens the gallery by itself, whatever the user chose
        // while there was only one (LAYOUT-2.252).
        if groups.flatMap(\.sessions).filter(isAgent).count == 1 { galleryVisible = nil }
        let agentPane = lastAgent.flatMap { isAgent($0) ? group(containing: $0)?.id : nil }
            ?? groups.first { isAgent($0.selected) }?.id
        if let index = agentPane.flatMap({ id in groups.firstIndex { $0.id == id } }) ?? groups.indices.first {
            groups[index].sessions.append(session)
            groups[index].selected = session
        } else {
            let group = Group(sessions: [session], selected: session)
            groups.append(group)
            root = .group(group.id)
        }
        lastAgent = session
        // With only shells on stage, the agent takes one's place (LAYOUT-2.255).
        returnHiddenShellsToDrawer(isAgent: isAgent)
    }

    public mutating func addTerminal(_ session: Session) {
        guard !sessions.contains(session) else { select(session); return }
        terminals.append(session)
        selectedTerminal = session
        drawerVisible = true
    }

    /// Shows a shell beside a drawer shell, in the same tab. The selected
    /// terminal stays selected, so a split that arrives late takes no focus.
    public mutating func splitTerminal(_ target: Session, adding session: Session, edge: Edge) {
        guard target != session, let current = drawerTab(containing: target), !current.sessions.contains(session) else { return }
        let selected = selectedTerminal, focused = focusedSession
        detach(session)
        let before = edge == .left || edge == .top
        let split = DrawerTab.split(vertical: edge == .top || edge == .bottom, ratio: 0.5,
                                    first: .terminal(before ? session : target), second: .terminal(before ? target : session))
        guard let index = terminals.firstIndex(of: target), let tab = current.replacing(target, with: split) else { return }
        terminals.insert(session, at: index + (before ? 0 : 1))
        drawerSplits = (drawerSplits ?? []).filter { !$0.sessions.contains(target) } + [tab]
        selectedTerminal = selected
        focusedSession = focused
    }

    /// Applies new split ratios to the tab that holds the same shells.
    public mutating func updateDrawerTab(_ tab: DrawerTab) {
        guard let index = drawerSplits?.firstIndex(where: { $0.sessions == tab.sessions }) else { return }
        drawerSplits?[index] = tab
    }

    public mutating func select(_ session: Session) {
        guard sessions.contains(session) else { return }
        focusedSession = session
        if terminals.contains(session) {
            selectedTerminal = session
            drawerVisible = true
        } else if let index = groups.firstIndex(where: { $0.sessions.contains(session) }) {
            groups[index].selected = session
            lastAgent = session
        }
    }

    /// Returns whether opening the drawer requires its first terminal.
    @discardableResult
    public mutating func openDrawer() -> Bool {
        let needsTerminal = !drawerVisible && terminals.isEmpty
        drawerVisible = true
        return needsTerminal
    }

    @discardableResult
    public mutating func hideDrawer() -> Session? {
        drawerVisible = false
        if let lastAgent { select(lastAgent) }
        return lastAgent
    }

    public func showsChat(_ session: Session) -> Bool { chatSessions?.contains(session) ?? false }

    /// Records this viewer's view of a tab. It changes no selection or focus.
    public mutating func setShowsChat(_ value: Bool, for session: Session) {
        guard sessions.contains(session) else { return }
        var chosen = chatSessions ?? []
        if value { chosen.insert(session) } else { chosen.remove(session) }
        chatSessions = chosen.isEmpty ? nil : chosen
    }

    public mutating func remove(_ session: Session) {
        chatSessions?.remove(session)
        if chatSessions?.isEmpty == true { chatSessions = nil }
        storedGalleryOrder?.removeAll { $0 == session }
        if storedGalleryOrder?.isEmpty == true { storedGalleryOrder = nil }
        detach(session)
    }

    /// Takes a tab out of its group or the drawer. Its view choice and tile
    /// position stay, for a move that puts it back somewhere else.
    private mutating func detach(_ session: Session) {
        let neighbor = drawerNeighbor(of: session)
        let splits = (drawerSplits ?? []).compactMap { $0.replacing(session, with: nil) }.filter { $0.sessions.count > 1 }
        drawerSplits = splits.isEmpty ? nil : splits
        terminals.removeAll { $0 == session }
        if selectedTerminal == session { selectedTerminal = neighbor ?? terminals.first }
        for i in groups.indices {
            groups[i].sessions.removeAll { $0 == session }
            if groups[i].selected == session, let replacement = groups[i].sessions.first { groups[i].selected = replacement }
        }
        for group in groups where group.sessions.isEmpty { root = root?.replacing(group.id, with: nil) }
        groups.removeAll { $0.sessions.isEmpty }
        if lastAgent == session { lastAgent = groups.first?.selected }
        if focusedSession == session { focusedSession = neighbor ?? lastAgent ?? selectedTerminal }
    }

    public mutating func move(_ session: Session, to target: UUID) {
        guard sessions.contains(session), groups.contains(where: { $0.id == target }) else { return }
        if group(containing: session)?.id == target { select(session); return }
        detach(session)
        guard let index = groups.firstIndex(where: { $0.id == target }) else { return }
        groups[index].sessions.append(session)
        groups[index].selected = session
        lastAgent = session
    }

    @discardableResult
    public mutating func moveTab(_ session: Session, relativeTo target: Session, after: Bool) -> Bool {
        guard session != target, sessions.contains(session),
              let destination = group(containing: target)?.id else { return false }
        // Reordering inside a group must not select a background tab or
        // disturb focus in another pane or the terminal drawer.
        if group(containing: session)?.id != destination { move(session, to: destination) }
        guard let index = groups.firstIndex(where: { $0.id == destination }) else { return false }
        groups[index].sessions.removeAll { $0 == session }
        guard let targetIndex = groups[index].sessions.firstIndex(of: target) else { return false }
        groups[index].sessions.insert(session, at: targetIndex + (after ? 1 : 0))
        return true
    }

    public mutating func moveToDrawer(_ session: Session) {
        guard sessions.contains(session) else { return }
        remove(session)
        addTerminal(session)
    }

    public mutating func split(_ session: Session, beside target: UUID, edge: Edge) {
        guard sessions.contains(session), let destination = groups.first(where: { $0.id == target }),
              !(destination.sessions == [session]) else { return }
        detach(session)
        let group = Group(sessions: [session], selected: session)
        groups.append(group)
        let before = edge == .left || edge == .top
        root = root?.replacing(target, with: .split(vertical: edge == .top || edge == .bottom,
            ratio: 0.5, first: .group(before ? group.id : target), second: .group(before ? target : group.id)))
        lastAgent = session
    }

    public mutating func merge(_ source: UUID, into target: UUID) {
        guard source != target, let sourceGroup = groups.first(where: { $0.id == source }) else { return }
        for session in sourceGroup.sessions { move(session, to: target) }
    }

    /// `launched` names agents the host started itself. A host can publish a
    /// launched agent's pane before binding the agent to it, so the pane first
    /// lands in the drawer; once it is identified it moves to the agent tabs.
    ///
    /// `ended` names agents whose ended page the user should see. Each is added once, since
    /// it may have ended before this viewer drew it; nil leaves the record alone.
    public mutating func reconcile(live: [Session], agents: Set<Session>, retained: Set<Session> = [], completed: Set<Session> = [],
                                   launched: Set<Session> = [], ended: [Session]? = nil, preservingSelection: Bool = false) {
        let previous = self
        let liveSet = Set(live).union(retained)
        // A retained finished agent is still an agent, never a shell to return to the drawer.
        let isAgent = agents.union(launched).union(retained).contains
        for session in sessions where !liveSet.contains(session) { remove(session) }
        for session in live where !sessions.contains(session) && !completed.contains(session) {
            if agents.contains(session) { addAgent(session, isAgent: isAgent) }
            else { addTerminal(session) }
        }
        if let ended {
            if let shownEnds {
                // An ended page never takes the stage from a running agent.
                let running = lastAgent.flatMap { agents.contains($0) && !completed.contains($0) && !ended.contains($0) ? $0 : nil }
                for session in ended where !shownEnds.contains(session) && liveSet.contains(session) && !sessions.contains(session) {
                    addAgent(session, isAgent: isAgent)
                }
                if let running, let index = groups.firstIndex(where: { $0.sessions.contains(running) }) {
                    groups[index].selected = running
                    lastAgent = running
                }
            }
            // While a replacement runs, the host stops listing a failure that is still
            // unretried. Forget an end only once a retry or resume clears its completion.
            let stillEnded = (shownEnds ?? []).intersection(completed).intersection(liveSet)
            shownEnds = stillEnded.union(ended)
        }
        let misfiled = terminals.filter(launched.contains)
        for session in misfiled {
            remove(session)
            addAgent(session, isAgent: isAgent)
        }
        if preservingSelection {
            for group in previous.groups { select(group.selected) }
            if let lastAgent = previous.lastAgent { select(lastAgent) }
            // A drawer terminal moved into the tabs above must not become its group's visible tab.
            if let terminal = previous.selectedTerminal, terminals.contains(terminal) { select(terminal) }
            focusedSession = previous.focusedSession.flatMap { sessions.contains($0) ? $0 : nil }
            drawerVisible = previous.drawerVisible
        }
        // Focus follows a moved terminal into its tab.
        if let focused = previous.focusedSession, misfiled.contains(focused) { select(focused) }
        if !misfiled.isEmpty && terminals.isEmpty { drawerVisible = false }
    }
}
