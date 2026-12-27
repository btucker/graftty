import Foundation

/// The browser keeps the URL verbatim. Only the transport uses the listener address.
/// @spec PORTS-5.52: When a user activates a link, the application shall treat HTTP(S) links to localhost, a name that ends in .localhost, ::1 or any 127.0.0.0/8 address, in any form that browsers read as one of these, as links to the agent's host, match localhost and those names to that host's loopback listeners and a numeric address only to a listener at that exact address, and preserve the original URL separately from its authorized listener.
public struct AgentLink: Sendable {
    public let url: URL
    public let listener: BrowserDestination
    public let supportsPinnedChrome: Bool
    public let isRelayed: Bool

    public struct Failure: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
        public init(_ message: String) { self.message = message }
        public static let unavailable = Failure("Connect directly to the agent’s host and reopen the worktree to use this link.")
    }

    /// Whether a link from another host must not open in this device's browser. `server(of:)` says why
    /// one can't open at all. Malformed ports and credentials don't make an address safe.
    public static func handles(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        // Browsers find a host in http:127.0.0.1 and http:///127.0.0.1, but Foundation doesn't.
        guard let host = url.host, !host.isEmpty else { return true }
        if let destination = BrowserDestination(host: host, port: 1) { return destination.isMachineLocal }
        // A browser may still find an address in an encoded host that can't be read here.
        return url.host(percentEncoded: true)?.utf8.contains { $0 == UInt8(ascii: "%") || $0 >= 0x80 } ?? true
    }

    /// The localhost server that a link leads to on its host.
    public static func server(of url: URL) throws -> BrowserDestination {
        guard let destination = BrowserDestination(url: url), destination.isLoopback else {
            throw Failure(DeviceBrowserLink(url: url) == .unopenable ? BrowserPlace.cannotOpen(url, on: "This device")
                : "Use an HTTP or HTTPS link with a valid port and no embedded credentials.")
        }
        return destination
    }

    public static func isDirect(_ row: WorktreePanes, deviceID: RemoteDeviceID?) -> Bool {
        row.cloud == nil && row.route == nil && !row.path.hasPrefix("relay-worktree-")
            && (row.origin?.relayDepth ?? 0) == 0
            && (row.origin == nil || row.origin?.deviceID == deviceID)
    }

    /// Relays replace paths and sessions with opaque aliases, but preserve the sidebar ID.
    public static func directRow(for source: WorktreePanes, deviceID: RemoteDeviceID?,
                                 rows: [WorktreePanes]) -> WorktreePanes? {
        guard source.cloud == nil, (source.origin?.relayDepth ?? 0) > 0,
              let deviceID, source.origin?.deviceID == deviceID,
              let id = source.sidebar?.id, !id.isEmpty else { return nil }
        let matches = rows.filter {
            isDirect($0, deviceID: deviceID) && $0.sidebar?.id == id && $0.origin?.deviceID == deviceID
        }
        return matches.count == 1 ? matches[0] : nil
    }

    public static func accepts(_ listener: BrowserDestination, for host: String) -> Bool {
        guard let host = WorktreeAuthenticationURL.canonicalLoopbackHost(host) else { return false }
        return host == "localhost" ? ["localhost", "127.0.0.1", "::1"].contains(listener.host) : listener.host == host
    }

    public static func resolve(_ url: URL, in row: WorktreePanes, deviceID: RemoteDeviceID?, session: String? = nil,
                               send: (WorktreeManagementRequest) async throws -> WorktreeManagementResponse) async throws -> Self {
        let destination = try server(of: url)
        guard isDirect(row, deviceID: deviceID), row.state == .running else { throw Failure.unavailable }
        // A server may have just started. Request live discovery on the owning
        // host instead of relying on a possibly stale sidebar port snapshot.
        let response = try await send(.openResource(worktreeID: row.path,
            request: .port(destination.port, host: destination.canonicalHost, session: session)))
        if case .error(_, let message, _, _) = response {
            throw Failure(message + " Check the server and this device’s port permission on the agent’s host.")
        }
        let endpoint: URL
        let supportsPinnedChrome: Bool
        switch response {
        case .openResource(.agentPort(let resolved)): endpoint = resolved; supportsPinnedChrome = true
        case .openResource(.url(let resolved)): endpoint = resolved; supportsPinnedChrome = false
        default: throw Failure.unavailable
        }
        guard let listener = BrowserDestination(url: endpoint), listener.port == destination.port,
              accepts(listener, for: destination.host) else {
            throw Failure("The host did not return a matching listener. Check the server address and update Graftty on the host.")
        }
        if !supportsPinnedChrome, let session {
            guard row.portBindings?[session]?.contains(where: {
                $0.port == listener.port && $0.targetHost == listener.numericHost
            }) == true else {
                throw Failure("Update Graftty on the agent’s host to verify this pane’s listener.")
            }
        }
        return Self(url: url, listener: listener, supportsPinnedChrome: supportsPinnedChrome, isRelayed: false)
    }

    public static func relayed(_ url: URL, response: WorktreeManagementResponse) throws -> Self {
        let destination = try server(of: url)
        guard case .openResource(.agentPort(let endpoint)) = response,
              let listener = BrowserDestination(url: endpoint), listener.port == destination.port,
              accepts(listener, for: destination.host) else { throw Failure.unavailable }
        // Relaying a terminal does not transfer display ownership to the viewer.
        return Self(url: url, listener: listener, supportsPinnedChrome: false, isRelayed: true)
    }
}

extension WorktreePanes {
    /// A relayed pane alias cannot be sent to the direct host.
    public func directSession(_ session: String?, in row: WorktreePanes) -> String? {
        guard let session else { return nil }
        if path == row.path, route == nil, (origin?.relayDepth ?? 0) == 0 { return session }
        if agents?.contains(where: { $0.sessionName == session }) == true {
            return AgentLinkRoute.Target(row: self, session: session)?.resolve(in: [row])?.session
        }
        if let id = sidebar?.paneIDs?[session], !id.isEmpty, let panes = row.sidebar?.paneIDs {
            let matches = panes.filter { $0.value == id }
            return matches.count == 1 ? matches.first?.key : nil
        }
        return nil
    }
}
