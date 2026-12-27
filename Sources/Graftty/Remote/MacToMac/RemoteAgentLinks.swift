import AppKit
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient

extension RemoteMacsModel {
    func openAgentLink(_ url: URL, from identity: RemoteMacIdentity, worktreePath: String, session: String? = nil) {
        guard let source = worktreePanesByRemote[identity]?.first(where: { $0.path == worktreePath }) else {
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
        guard routes.count == 1, let (origin, row) = routes.first,
              let connection = browserConnection(for: origin) else {
            AgentLinkAlert.show(AgentLink.Failure.unavailable)
            return
        }
        let targetSession = source.directSession(session, in: row)
        guard session == nil || targetSession != nil else {
            AgentLinkAlert.show(AgentLink.Failure.unavailable)
            return
        }
        Task {
            do {
                let link = try await AgentLink.resolve(url, in: row, deviceID: origin.id, session: targetSession) {
                    try await connection.sendWorktreeManagement($0)
                }
                let alert = AgentLinkAlert()
                try await DedicatedChromeBackend.showAgentPage(link.url) { socket in
                    do {
                        try await connection.openBrowserTunnel(socket, host: link.listener.host, port: Int(link.listener.port))
                    } catch {
                        await alert.tunnelFailed()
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
    func tunnelFailed() {
        guard !reported else { return }
        reported = true
        Self.show(AgentLink.Failure("Check the server and port permission on the agent’s host, then reopen the link."))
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
