import AppKit
import GrafttyCommandUI
import GrafttyKit
import GrafttyProtocol
import SwiftUI

/// A cloud agent's right-click menu. It has no folder or terminal, so only
/// these actions apply.
enum CloudAgentMenu {
    enum Item: CaseIterable {
        case pin, unpin, rename, copySessionID, hide

        var title: String {
            switch self {
            case .pin: "Pin Agent"
            case .unpin: "Unpin Agent"
            case .rename: "Rename…"
            case .copySessionID: "Copy Session ID"
            case .hide: "Hide"
            }
        }
    }

    static func items(for agent: CloudAgentRowDetails) -> [Item] {
        [agent.isPinned ? .unpin : .pin, .rename] + (agent.sessionID == nil ? [] : [.copySessionID]) + [.hide]
    }

    @MainActor
    static func make(for worktree: WorktreePanes) -> NSMenu {
        let menu = NSMenu(), store = CloudAgentStore.shared
        guard let agent = store.details(forRow: MergedWorktreeList.identity(worktree)) else { return menu }
        for item in items(for: agent) {
            menu.addItem(ClosureMenuItem(title: item.title) { perform(item, on: agent, store: store) })
        }
        return menu
    }

    @MainActor
    private static func perform(_ item: Item, on agent: CloudAgentRowDetails, store: CloudAgentStore) {
        switch item {
        case .pin: store.setPinned(true, id: agent.id)
        case .unpin: store.setPinned(false, id: agent.id)
        case .rename:
            DisplayNamePrompt.present(title: "Rename Agent", name: agent.name, in: NSApp.keyWindow) { store.rename($0, id: agent.id) }
        case .copySessionID:
            guard let session = agent.sessionID else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(session, forType: .string)
        case .hide: store.setHidden(true, id: agent.id)
        }
    }
}

struct CloudAgentSidebarRow: View {
    let hosted: HostedWorktree
    var canBecomeCard = true
    let onOpen: () -> Void

    var body: some View {
        HostedWorktreeRow(
            hosted: hosted,
            actions: .init(open: onOpen, menu: { CloudAgentMenu.make(for: hosted.worktree) }),
            canBecomeCard: canBecomeCard,
            agentPreview: { _ in AnyView(EmptyView()) }
        ) { controls in
            // Without a payload the overlay only opens the row, as it does for a paired host.
            RemoteWorktreeDragSourceOverlay(payload: nil, excludedRects: controls, onClick: onOpen)
        }
    }
}

struct CloudAgentSidebarTile: View {
    let hosted: HostedWorktree
    let word: String
    let host: String
    let onOpen: () -> Void

    var body: some View {
        HostedWorktreeTile(
            hosted: hosted, word: word, host: host.isEmpty ? nil : host,
            actions: .init(open: onOpen, menu: { CloudAgentMenu.make(for: hosted.worktree) }),
            dropTarget: PinnedTileDropTarget(isEnabled: false, onDrop: { _, _ in false })
        ) {
            RemoteWorktreeDragSourceOverlay(payload: nil, onClick: onOpen)
        }
    }
}
