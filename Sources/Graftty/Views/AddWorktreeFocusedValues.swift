import SwiftUI
import GrafttyProtocol
import GrafttyKit

/// A pending Add Worktree sheet presentation, on this Mac or a remote one,
/// bundling the target with the name to pre-fill into the sheet's fields.
/// Identified by its target, so a repeated ⌘T while the sheet is already
/// open is idempotent, and choosing another host swaps in that host's sheet.
struct AddWorktreeRequest: Identifiable {
    enum Target {
        case chooseHost(String)
        case local(RepoEntry)
        case remote(RemoteMac, RemoteRepositoryInfo)
    }
    let target: Target
    var prefill = ""
    var projectID: String?
    var draft: AddWorktreeFormController?

    var id: String {
        switch target {
        case .chooseHost(let id): "choose:" + id
        case .local(let repo): "local:\(repo.id)"
        case .remote(let mac, let repository): "remote:\(mac.id.value):\(repository.id)"
        }
    }
}

extension Optional where Wrapped == AddWorktreeRequest {
    /// A sheet that finishes or cancels closes only itself, not a sheet
    /// that replaced it in the meantime.
    mutating func dismiss(_ id: String) {
        if self?.id == id { self = nil }
    }

    /// A host that finishes loading presents its sheet only in place of the
    /// sheet that asked for it (`id`, or nil when none was open), so it never
    /// reopens a sheet that closed meanwhile or replaces a newer one.
    mutating func replace(_ id: String?, with next: AddWorktreeRequest) {
        if self?.id == id { self = next }
    }
}

/// The Host row, for a project on several hosts. Changing host reopens the
/// sheet for that host, because each host has its own branch list.
struct AddWorktreeHostContext {
    let projectName: String
    let choices: [AddWorktreeHostChoice]
    let selectedID: String
    let onSelect: (_ id: String, _ draft: AddWorktreeFormController) -> Void
    let originKey: String?
    let setup: (RemoteDeviceID, RemoteProjectSetup) async throws -> WorktreeManagementResponse
    let onSetup: (RemoteDeviceID, RemoteRepositoryInfo, AddWorktreeFormController) -> Void
    /// The chosen host becomes the project's default once a worktree exists on it.
    let onCreated: () -> Void
}

/// Scene-scoped command exposed by `MainWindow` so the `.commands` block
/// in `GrafttyApp` (which can't reach view-local state) can trigger the
/// Add Worktree sheet. A `nil` value means no worktree is currently
/// selected, so the menu item is disabled.
struct AddWorktreeActionKey: FocusedValueKey {
    typealias Value = () -> Void
}

extension FocusedValues {
    var addWorktreeAction: (() -> Void)? {
        get { self[AddWorktreeActionKey.self] }
        set { self[AddWorktreeActionKey.self] = newValue }
    }
}

struct AddWorktreeCommandButton: View {
    @FocusedValue(\.addWorktreeAction) private var action: (() -> Void)?

    var body: some View {
        Button("Add Worktree...") { action?() }
            .keyboardShortcut("t", modifiers: .command)
            .disabled(action == nil)
    }
}
