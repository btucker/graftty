import Foundation

/// Lets a device reach every port that one worktree's own programs listen on, for as long as a page is open.
public struct WorktreePageAccess: Codable, Sendable, Equatable {
    public let id: UUID

    public init(id: UUID) { self.id = id }

    private static let prefix = "page:"

    /// The `direct-tcpip` target host for a connection that a page makes. `BrowserDestination` rejects this form.
    public func target(host: String) -> String { "\(Self.prefix)\(id.uuidString):\(host)" }

    public static func parse(target: String) -> (access: UUID, host: String)? {
        guard target.hasPrefix(prefix) else { return nil }
        let parts = target.dropFirst(prefix.count).split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, let access = UUID(uuidString: String(parts[0])),
              WorktreeAuthenticationURL.isLoopbackHost(String(parts[1])) else { return nil }
        return (access, String(parts[1]))
    }
}

/// Why a host doesn't connect a page to a port.
public enum PageRefusal: String, Error, Sendable, CaseIterable {
    case stopped, differentServer, outsideWorktree, disabled, ended
    /// The host is asking about a server that also accepts network connections.
    case needsHostApproval
    /// Someone at the host chose not to allow it.
    case declined

    private static let codePrefix = "page-"

    public init?(_ response: WorktreeManagementResponse) {
        guard case .error(let code, _, _, _) = response, code.hasPrefix(Self.codePrefix) else { return nil }
        self.init(rawValue: String(code.dropFirst(Self.codePrefix.count)))
    }

    public func response(port: UInt16) -> WorktreeManagementResponse {
        .error(code: Self.codePrefix + rawValue, message: message(port: port), forceAllowed: false, shortStatus: nil)
    }

    public func message(port: UInt16) -> String {
        switch self {
        case .stopped: "Nothing in this worktree listens on port \(port) now. Start the server and try again."
        case .differentServer: "A different server now uses port \(port). Open the page again to use it."
        case .outsideWorktree: "No program in this worktree listens on port \(port)."
        case .needsHostApproval: "The server on port \(port) also accepts connections from the network. Allow it in Graftty on the host, then try again."
        case .declined: "The host didn’t allow pages of this worktree. Open the page again to ask once more."
        case .disabled: "Port forwarding is off for this device. Turn it on for this device on the host, then try again."
        case .ended: "This page’s access to its worktree ended. Open the page again to continue."
        }
    }
}
