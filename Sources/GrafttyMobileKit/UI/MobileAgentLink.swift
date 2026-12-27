#if canImport(UIKit)
import GrafttyCommandUI
import GrafttyProtocol
import GrafttyRemoteClient
import SwiftUI

/// Capture the tapped row, including its delivering host, before presenting a sheet.
/// Keep the large worktree snapshot out of inline SwiftUI state and bindings (IOS-4.80).
final class MobileAgentLink: Identifiable {
    let id = UUID()
    let url: URL
    let host: Host?
    let worktree: WorktreePanes?
    let session: String?

    init(url: URL, host: Host?, worktree: WorktreePanes?, session: String? = nil) {
        self.url = url
        self.host = host
        self.worktree = worktree
        self.session = session
    }

    @MainActor
    func relayRoute(feed: MultiHostFeed?) throws -> (Host, Host, AgentLinkRoute)? {
        guard let host, let worktree, !AgentLink.isDirect(worktree, deviceID: host.remoteDeviceID),
              let feed, let device = worktree.origin?.deviceID else { return nil }
        let origins = feed.hosts.filter { $0.remoteDeviceID == device }
        guard origins.count == 1, let origin = origins.first else { throw AgentLink.Failure.unavailable }
        if feed.state.isLive(origin.id) { return nil }
        let sources = feed.state.rawRows(of: host.id).filter { $0.path == worktree.path }
        guard feed.state.isLive(host.id), sources.count == 1, let current = sources.first,
              let route = AgentLinkRoute(source: worktree, session: session),
              AgentLinkRoute(source: current, session: session) == route else { throw AgentLink.Failure.unavailable }
        return (host, origin, route)
    }

    @MainActor
    func route(feed: MultiHostFeed?) throws -> (Host, WorktreePanes, String?) {
        guard let host, let worktree, worktree.cloud == nil else { throw AgentLink.Failure.unavailable }
        if AgentLink.isDirect(worktree, deviceID: host.remoteDeviceID) {
            return (host, worktree, session)
        }
        guard let feed else { throw AgentLink.Failure.unavailable }
        let matches = feed.hosts.compactMap { candidate -> (Host, WorktreePanes)? in
            guard let row = AgentLink.directRow(for: worktree, deviceID: candidate.remoteDeviceID,
                                                 rows: feed.state.rawRows(of: candidate.id)) else { return nil }
            return (candidate, row)
        }
        guard matches.count == 1, let (origin, row) = matches.first else { throw AgentLink.Failure.unavailable }
        // A relayed session name is an alias valid only on the intermediary.
        let target = worktree.directSession(session, in: row)
        guard session == nil || target != nil else { throw AgentLink.Failure.unavailable }
        return (origin, row, target)
    }
}

private struct OpenPreviewAgentLinkKey: EnvironmentKey {
    static let defaultValue: (@MainActor (URL) -> Void)? = nil
}

extension EnvironmentValues {
    var openPreviewAgentLink: (@MainActor (URL) -> Void)? {
        get { self[OpenPreviewAgentLinkKey.self] }
        set { self[OpenPreviewAgentLinkKey.self] = newValue }
    }
}

extension View {
    func mobileAgentLinks(host: Host?, worktree: WorktreePanes?, session: String? = nil) -> some View {
        modifier(MobileAgentLinkPresenter { url in
            MobileAgentLink(url: url, host: host, worktree: worktree, session: session)
        })
    }
}

private struct MobileAgentLinkPresenter: ViewModifier {
    let makeRequest: (URL) -> MobileAgentLink
    @State private var request: MobileAgentLink?

    private func open(_ url: URL) {
        request = makeRequest(url)
    }

    func body(content: Content) -> some View {
        content.agentLinks(open)
        .environment(\.openPreviewAgentLink, open)
        .sheet(item: $request) { MobileAgentBrowser(request: $0) }
    }
}

struct MobileAgentBrowser: View {
    let request: MobileAgentLink
    @Environment(\.multiHostFeed) private var feed
    @Environment(\.remoteConnectionCoordinator) private var coordinator
    @Environment(\.dismiss) private var dismiss
    @State private var prepared: Prepared?
    @State private var failure: String?

    private struct Prepared {
        let link: AgentLink
        let host: Host
        let connection: DirectSSHHostConnection
        let session: String?
    }

    var body: some View {
        ZStack {
            if let prepared {
                HostBrowserView(url: prepared.link.url, host: prepared.host, agentLink: prepared.link,
                                session: prepared.session, connectionProvider: { prepared.connection })
            } else {
                NavigationStack {
                    Group {
                        if let failure {
                            ContentUnavailableView("Could not open agent link", systemImage: "network.slash",
                                                   description: Text(failure))
                        } else { ProgressView("Checking the agent’s server…") }
                    }
                    .toolbar { Button("Done") { dismiss() } }
                }
            }
        }
        .task(id: request.id) {
            guard prepared == nil else { return }
            do {
                if let (relay, origin, route) = try request.relayRoute(feed: feed) {
                    guard let coordinator else { throw AgentLink.Failure.unavailable }
                    let (link, connection) = try await coordinator.relayedAgentPage(request.url, route: route, via: relay, origin: origin)
                    guard !Task.isCancelled else { await connection.close(); return }
                    prepared = Prepared(link: link, host: origin, connection: connection, session: nil)
                    return
                }
                let (host, row, session) = try request.route(feed: feed)
                guard let connection = await coordinator?.connection(for: host) else { throw AgentLink.Failure.unavailable }
                try Task.checkCancellation()
                let link = try await AgentLink.resolve(request.url, in: row, deviceID: host.remoteDeviceID, session: session) {
                    try await connection.sendWorktreeManagement($0)
                }
                try Task.checkCancellation()
                prepared = Prepared(link: link, host: host, connection: connection, session: session)
            } catch {
                failure = (error as? AgentLink.Failure)?.message ?? AgentLink.Failure.unavailable.message
            }
        }
        .onDisappear {
            if let prepared, prepared.link.isRelayed { Task { await prepared.connection.close() } }
        }
    }
}
#endif
