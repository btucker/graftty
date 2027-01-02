import Foundation
import GrafttyProtocol

/// Finds the program that waits for a sign-in to return to localhost.
public enum SignInCallback {
    public static func resolve(_ url: URL, worktree: String, listeners: WorktreeListeners) async -> WorktreeManagementResponse {
        guard let authentication = WorktreeAuthenticationURL(url: url) else {
            return .error(code: "invalid-authentication", message: "This link has no supported local sign-in callback.",
                          forceAllowed: false, shortStatus: nil)
        }
        let local = await listeners.find(worktree)?.bindings.filter { $0.scope == .loopback }.map {
            WorktreePort(port: $0.port, scope: .loopback, processName: $0.processName, host: $0.host)
        }
        guard let callbackHost = authentication.resolveCallbackHost(in: local ?? []) else {
            return .error(code: "authentication-unavailable",
                          message: "The sign-in callback is no longer listening in this worktree. Start re-auth again.",
                          forceAllowed: false, shortStatus: nil)
        }
        return .openResource(.authentication(url: url, callbackHost: callbackHost))
    }
}
