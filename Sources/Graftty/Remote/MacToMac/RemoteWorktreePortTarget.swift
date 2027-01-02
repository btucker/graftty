import Foundation
import Network
import GrafttyProtocol

/// Resolve only the advertised pane on this connection, never an origin behind a relay.
struct RemoteWorktreePortTarget {
    enum Failure: LocalizedError {
        case unavailable, relayed, notLoopback
        var errorDescription: String? {
            switch self {
            case .unavailable: "This port is no longer available on the connected host."
            case .relayed: "Connect directly to the owning host to forward this port."
            case .notLoopback: "This server listens only on a network address. Restart it on localhost, then try again."
            }
        }
    }
    let host: String
    let port: Int
    init(worktree: WorktreePanes, sessionName: String, binding: PortBinding) throws {
        guard (worktree.origin?.relayDepth ?? 0) == 0 else { throw Failure.relayed }
        guard worktree.state == .running, worktree.layout?.leaves.contains(where: { $0.sessionName == sessionName }) == true,
              worktree.portBindings?[sessionName]?.contains(binding) == true, binding.port > 0 else { throw Failure.unavailable }
        guard let host = binding.targetHost,
              host == "::1" || IPv4Address(host)?.rawValue.first == 127 else { throw Failure.notLoopback }
        self.host = host
        self.port = Int(binding.port)
    }

    func destination(approvedBy response: WorktreeManagementResponse) throws -> BrowserDestination {
        switch response {
        case .openResource(.url(let url)):
            guard let endpoint = BrowserDestination(url: url), endpoint.isLoopback,
                  endpoint.numericHost == host, Int(endpoint.port) == port else { throw Failure.unavailable }
            return endpoint
        // Older runners authorize the direct channel without the port request.
        case .error(code: "unsupported", _, _, _):
            guard let advertised = BrowserDestination(host: host, port: port) else { throw Failure.unavailable }
            return advertised
        case .error(_, let message, _, _): throw WorktreePortClient.Failure(message: OfferFailure.hostText(message))
        default: throw Failure.unavailable
        }
    }
}
