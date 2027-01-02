import GrafttyKit
import GrafttyProtocol
import SwiftUI

extension WorktreeListeners {
    static func mac(appState: Binding<AppState>, scanner: PortScanner?) -> Self {
        let running: @MainActor @Sendable (String) -> (id: UUID, panes: [PaneSlotID])? = { path in
            guard let worktree = appState.wrappedValue.worktree(forPath: path), worktree.state == .running else { return nil }
            return (worktree.id, worktree.splitTree.allLeaves)
        }
        return Self(find: { path in
            guard let scanner, let before = await running(path) else { return nil }
            let bindings = await scanner.freshBindings(for: before.panes)
            guard let after = await running(path), after == before else { return nil }
            return Running(worktreeID: before.id, bindings: bindings)
        }, confirmNetworkServer: { peer, path in
            await confirm(device: peer.displayName, worktree: path, appState: appState)
        })
    }

    /// Only this Mac can answer. A paired device can answer other approvals, and must not approve its own request.
    @MainActor
    private static func confirm(device: String, worktree path: String, appState: Binding<AppState>) async -> Bool? {
        guard let window = await SheetAlert.awaitReadyHostWindow(),
              let worktree = appState.wrappedValue.worktree(forPath: path) else { return nil }
        let siblings = appState.wrappedValue.repo(forWorktreePath: path)?.worktrees.map(\.path) ?? []
        let question = networkServerQuestion(device: device, worktree: worktree.displayName(amongSiblingPaths: siblings))
        switch await answer(to: question, on: window) {
        case .primary: return true
        case .secondary: return false
        case .tertiary, .cancelled: return nil
        }
    }

    /// Takes the question away if the page ends first.
    @MainActor
    static func answer(to question: SheetAlert.Configuration, on window: NSWindow) async -> SheetAlert.Response {
        let (answers, answer) = AsyncStream<SheetAlert.Response>.makeStream()
        let sheet = SheetAlert.present(question, on: window) { answer.yield($0) }
        if let response = await answers.first(where: { _ in true }) { return response }
        if sheet.sheetParent === window { window.endSheet(sheet, returnCode: .cancel) }
        return .cancelled
    }

    static func networkServerQuestion(device: String, worktree: String) -> SheetAlert.Configuration {
        SheetAlert.Configuration(
            messageText: "Let \(device.prefix(80)) open pages of \(worktree.prefix(80))?",
            informativeText: "A server there also accepts connections from your network.",
            style: .informational, primaryButton: "Allow", secondaryButton: "Don’t Allow",
            escapeButton: .secondary, returnAccepts: false)
    }
}
