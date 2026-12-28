import Foundation

/// Asks a host to approve this device's use of one of its ports.
public enum WorktreePortClient {
    public struct AuthenticationPreview: Identifiable {
        public let id = UUID()
        public let url: URL
        public let callbackHost: String
        public init(url: URL, callbackHost: String) {
            self.url = url
            self.callbackHost = callbackHost
        }
    }
    public struct Failure: LocalizedError {
        public let message: String
        public init(message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    public static func authenticate(_ url: URL, in worktreeID: String,
                                    send: (WorktreeManagementRequest) async throws -> WorktreeManagementResponse) async throws -> AuthenticationPreview {
        guard !worktreeID.hasPrefix("relay-worktree-") else {
            throw Failure(message: "Connect directly to this worktree's host to complete sign-in.")
        }
        guard let authentication = WorktreeAuthenticationURL(url: url),
              !WorktreeAuthenticationURL.isLoopbackHost(url.host ?? "") else {
            throw Failure(message: "This link has no supported local sign-in callback.")
        }
        let response = try await send(.openResource(worktreeID: worktreeID, request: .authenticate(url)))
        switch response {
        case .openResource(.authentication(let approvedURL, let callbackHost))
            where approvedURL == url && authentication.resolveCallbackHost(in: [
                WorktreePort(port: authentication.callbackPort, scope: .loopback, processName: "", host: callbackHost)
            ]) == callbackHost:
            return AuthenticationPreview(url: url, callbackHost: callbackHost)
        case .error(_, let message, _, _): throw Failure(message: message)
        default: throw Failure(message: "The host could not prepare sign-in. Update Graftty on the host and try again.")
        }
    }

    /// Asks the host to check a localhost page's server again, which renews this device's use of its port.
    /// `nil` if the host doesn't find that server in the worktree. A page with its own return address
    /// needs more than the one listener that the host checks.
    public static func checkAgain(_ page: URL, in worktreeID: String,
                                  send: (WorktreeManagementRequest) async throws -> WorktreeManagementResponse) async -> BrowserDestination? {
        guard WorktreeAuthenticationURL(url: page) == nil, let server = try? AgentLink.server(of: page),
              case .openResource(.agentPort(let endpoint))? = try? await send(.openResource(
                  worktreeID: worktreeID, request: .port(server.port, host: server.canonicalHost))),
              let listener = BrowserDestination(url: endpoint), listener.port == server.port,
              AgentLink.accepts(listener, for: server.host) else { return nil }
        return listener
    }

    public static func open(_ port: WorktreePort, in worktree: WorktreePanes,
                            send: (WorktreeManagementRequest) async throws -> WorktreeManagementResponse) async throws -> URL {
        guard worktree.route == nil, (worktree.origin?.relayDepth ?? 0) == 0 else {
            throw Failure(message: "Connect directly to this worktree's host to open its ports.")
        }
        guard port.port > 0, worktree.ports.contains(port), let expectedURL = port.url else {
            throw Failure(message: "This port is no longer listening in this worktree.")
        }
        let response = try await send(.openResource(worktreeID: worktree.path, request: .port(port.port)))
        switch response {
        case .openResource(.url(let url)) where url == expectedURL: return url
        case .error(_, let message, _, _): throw Failure(message: message)
        default: throw Failure(message: "The host could not open this worktree port. Update Graftty on the host and try again.")
        }
    }
}
