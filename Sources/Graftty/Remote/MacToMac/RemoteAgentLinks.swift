import AppKit
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient

extension RemoteMacsModel {
    func openAgentLink(_ url: URL, from identity: RemoteMacIdentity, worktreePath: String, session: String? = nil) {
        guard connectionState(for: identity) == .connected, paneFeedFailure(for: identity) == nil,
              let sources = worktreePanesByRemote[identity]?.filter({ $0.path == worktreePath }),
              sources.count == 1, let source = sources.first else {
            AgentLinkAlert.show(AgentLink.Failure.unavailable)
            return
        }
        let routes: [(RemoteMacIdentity, WorktreePanes)]
        if AgentLink.isDirect(source, deviceID: identity.id) {
            routes = [(identity, source)]
        } else {
            routes = worktreePanesByRemote.compactMap { key, rows in
                AgentLink.directRow(for: source, deviceID: key.id, rows: rows).map { (key, $0) }
            }
        }
        Task {
            do {
                _ = try AgentLink.server(of: url)
                let link: AgentLink
                let connection: DirectSSHHostConnection
                if routes.isEmpty, let route = AgentLinkRoute(source: source, session: session) {
                    (link, connection) = try await relayedAgentPage(url, via: identity, route: route)
                } else {
                    guard routes.count == 1, let (origin, row) = routes.first,
                          connectionState(for: origin) == .connected, paneFeedFailure(for: origin) == nil,
                          let direct = browserConnection(for: origin) else { throw AgentLink.Failure.unavailable }
                    let targetSession = source.directSession(session, in: row)
                    guard session == nil || targetSession != nil else { throw AgentLink.Failure.unavailable }
                    connection = direct
                    link = try await AgentLink.resolve(url, in: row, deviceID: origin.id, session: targetSession) {
                        try await direct.sendWorktreeManagement($0)
                    }
                }
                defer { if link.isRelayed { Task { await connection.close() } } }
                let alert = AgentLinkAlert()
                try await DedicatedChromeBackend.showAgentPage(link.url) { socket in
                    do {
                        try await connection.openBrowserTunnel(socket, host: link.listener.host, port: Int(link.listener.port))
                    } catch {
                        await alert.tunnelFailed(error, relayed: link.isRelayed)
                        throw error
                    }
                }
            } catch { AgentLinkAlert.show(error) }
        }
    }
}

@MainActor
final class AgentLinkAlert {
    private var reported = false
    func tunnelFailed(_ error: any Error, relayed: Bool) {
        guard !reported else { return }
        reported = true
        if let ended = error as? PageAccess.Ended { return Self.show(AgentLink.Failure(ended.message)) }
        Self.show(relayed ? AgentLink.Failure.unavailable : AgentLink.Failure("Check the server and port permission on the agent’s host, then reopen the link."))
    }

    static func show(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Could not open agent link"
        if error is DedicatedChromeBackend.Failure {
            alert.informativeText = "Check that Google Chrome is installed in Applications, then reopen the link."
        } else {
            alert.informativeText = (error as? AgentLink.Failure)?.message ?? AgentLink.Failure.unavailable.message
        }
        if let window = NSApp?.keyWindow { alert.beginSheetModal(for: window) }
        else { alert.runModal() }
    }
}
