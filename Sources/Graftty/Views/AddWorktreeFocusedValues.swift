import SwiftUI
import GrafttyCommandUI
import GrafttyProtocol
import GrafttyKit

/// A pending Add Worktree sheet presentation, on this Mac or a remote one,
/// bundling the target with the name to pre-fill into the sheet's fields.
/// Identified by its target, so choosing another host swaps in that host's
/// sheet.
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
    /// A host chosen in the Host row whose branches are still loading.
    var loadingHostID: String? = nil
    var hostLoadError: String? = nil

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

    /// The menu command opens a sheet only when none is open, so it never
    /// discards what the person typed into another one.
    mutating func open(_ request: AddWorktreeRequest) {
        if self == nil { self = request }
    }

    /// The open sheet waits, with Create disabled, while `host` loads.
    mutating func beginLoading(host: String) {
        self?.loadingHostID = host
        self?.hostLoadError = nil
    }

    /// A host that finished loading presents its sheet (`next`) only in place
    /// of the sheet still waiting for it, or when none was open and none has
    /// opened since.
    mutating func finishLoading(_ id: String?, host: String, with next: AddWorktreeRequest) {
        guard let id else {
            if self == nil { self = next }
            return
        }
        if isLoading(host, in: id) { self = next }
    }

    /// A failed load leaves the sheet and its input in place, with the
    /// failure shown in the sheet, which covers the sidebar.
    mutating func failLoading(_ id: String, host: String, message: String) {
        guard isLoading(host, in: id) else { return }
        self?.loadingHostID = nil
        self?.hostLoadError = message
    }

    private func isLoading(_ host: String, in id: String) -> Bool {
        self?.id == id && self?.loadingHostID == host
    }
}

/// The Host row, for a project on several hosts. Changing host reopens the
/// sheet for that host, because each host has its own branch list.
struct AddWorktreeHostContext {
    struct Checkout: Identifiable {
        let id: String
        let host: RemoteDeviceID
        let label: String
        let repository: String
    }
    let projectName: String
    let choices: [AddWorktreeHostChoice]
    let selectedID: String
    let onSelect: (_ id: String, _ draft: AddWorktreeFormController) -> Void
    let originKey: String?
    let copySource: RemoteProjectSetupSheet.CopySource?
    let migrationTargets: [Checkout]
    let openSetup: (RemoteDeviceID) async throws -> ProjectSetupSend
    let onSetup: (RemoteDeviceID, RemoteRepositoryInfo, AddWorktreeFormController) -> Void
    let onMigrated: (RemoteDeviceID, String) -> Void
    var runnerConfigurationSource: (name: String, supportsPlugins: Bool, defaultProvider: TeamHookRuntime?, copy: @MainActor (TeamHookRuntime?, Bool) async throws -> [ClaudeProfileSkippedSkill])?
    /// The host whose branches are loading; the sheet waits for it.
    var loadingID: String? = nil
    /// Why the last host chosen couldn't load.
    var loadError: String? = nil
    /// The chosen host becomes the project's default once a worktree exists on it.
    let onCreated: () -> Void

    func presenting(_ request: AddWorktreeRequest) -> Self {
        var context = self
        context.loadingID = request.loadingHostID
        context.loadError = request.hostLoadError
        return context
    }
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

private struct LocalSetupChannelKey: EnvironmentKey {
    static let defaultValue: OpenProjectSetupChannel? = nil
}

extension EnvironmentValues {
    var localSetupChannel: OpenProjectSetupChannel? {
        get { self[LocalSetupChannelKey.self] }
        set { self[LocalSetupChannelKey.self] = newValue }
    }
}
