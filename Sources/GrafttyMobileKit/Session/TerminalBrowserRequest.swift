import Foundation
import GrafttyProtocol

/// A user gesture retains its original route independently of mutable pane views.
/// @spec CHROME-2.15: When a terminal link is activated, the application shall retain its exact URL and user-request identity, open on the device, or on the host when the user chose it, only from its active originating owned pane, and reject stale host, worktree, session or owner scope.
struct TerminalBrowserRequest: Identifiable, Equatable {
    struct Scope: Hashable {
        let hostID: UUID
        let worktree: String
        let sessionName: String
        let ownerDeviceID: RemoteDeviceID?
    }
    let id = UUID()
    let url: URL
    let scope: Scope
    /// The user chose the host's Chrome instead of this device.
    var onHost = false

    func canPresent(in current: Scope, isActive: Bool, isOwner: Bool) -> Bool {
        isActive && isOwner && scope == current && scope.ownerDeviceID != nil
            && !scope.worktree.hasPrefix("relay-worktree-")
            && ChromeTabAction.launchOffer(id: id, url: url.absoluteString).isValid
    }
}
