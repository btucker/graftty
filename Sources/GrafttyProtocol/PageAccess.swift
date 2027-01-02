import Foundation

/// What a device does when its host refuses a connection from a page that is still open.
public enum PageAccess: Equatable, Sendable {
    case restored
    case ended(Ended)
    /// The server stopped, or the host is too old to answer.
    case unchanged

    /// The user must open the page again.
    public struct Ended: LocalizedError, Equatable, Sendable {
        public let message: String
        public init(message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    private static let serverChangedCode = "port-server-changed"
    private static let endedCode = "port-access-ended"
    private static let needsHostApprovalCode = "port-tunnel-loopback-only"
    private static let disabledCode = "port-tunnel-disabled"
    private static let endingCodes = [serverChangedCode, endedCode, needsHostApprovalCode, disabledCode]

    public static func request(host: String, port: UInt16) -> WorktreeManagementRequest {
        // The host finds the worktree from the access that it gave to this device.
        .openResource(worktreeID: "", request: .keepPort(port, host: host))
    }

    public init(_ response: WorktreeManagementResponse) {
        switch response {
        case .ok: self = .restored
        case .error(let code, let message, _, _) where Self.endingCodes.contains(code): self = .ended(.init(message: OfferFailure.hostText(message)))
        default: self = .unchanged
        }
    }

    public static func serverChanged(_ port: UInt16) -> WorktreeManagementResponse {
        refusal(serverChangedCode, "A different server now uses port \(port). Open the page again to use it.")
    }
    public static func accessEnded(_ port: UInt16) -> WorktreeManagementResponse {
        refusal(endedCode, "This device’s access to port \(port) ended. Open the page again to continue.")
    }
    public static func serverStopped(_ port: UInt16) -> WorktreeManagementResponse {
        refusal("port-unavailable", "Nothing in this worktree listens on port \(port) now. Start the server and try again.")
    }
    /// Only a Mac has the setting.
    public static func needsHostApproval(_ port: UInt16, hostHasSettings: Bool) -> WorktreeManagementResponse {
        let approve = hostHasSettings ? ", or approve the port for this device on the host in Settings → Devices" : ""
        return refusal(needsHostApprovalCode,
                       "The server on port \(port) also accepts connections from the network. Restart it on localhost only\(approve), then try again.")
    }

    public static let disabled = refusal(disabledCode, "Port forwarding is off for this device. Turn it on for this device on the host, then try again.")

    private static func refusal(_ code: String, _ message: String) -> WorktreeManagementResponse {
        .error(code: code, message: message, forceAllowed: false, shortStatus: nil)
    }
}

extension BrowserDestination {
    /// The host's server that a page needs. A page can also try ports that its device never opened.
    public static func server(ofPage url: URL, callbackHost: String? = nil) -> Self? {
        guard let callbackHost else { return Self(url: url) }
        return WorktreeAuthenticationURL(url: url).flatMap { Self(host: callbackHost, port: Int($0.callbackPort)) }
    }

    public func isSameServer(as other: Self?) -> Bool {
        port == other?.port && canonicalHost == other?.canonicalHost
    }
}
