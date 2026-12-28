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
    /// The user chose the host's Chrome instead of this device.
    let onHost: Bool

    init(url: URL, host: Host?, worktree: WorktreePanes?, session: String? = nil, onHost: Bool = false) {
        self.url = url
        self.host = host
        self.worktree = worktree
        self.session = session
        self.onHost = onHost
    }

    /// A link from a pane or a worktree's page. Its row comes from the host's latest report when the
    /// link opens, so no view has to follow the feed for it.
    @MainActor
    convenience init(url: URL, host: Host, worktreePath: String?, session: String? = nil, onHost: Bool = false, feed: MultiHostFeed?) {
        let row = feed?.state.snapshot(of: host.id)?.rows.first { $0.contains(path: worktreePath, session: session) }
        self.init(url: url, host: host, worktree: row.flatMap { feed?.hydrated($0, on: host.id) }, session: session, onHost: onHost)
    }

    /// A link whose server the host has checked, ready to open.
    struct Page {
        let link: AgentLink
        let host: Host
        /// Opens the page in the host's Chrome. `nil` if that host can't open it.
        let hostLaunch: ChromeTabInitialLaunch?
        /// An agent reached through another Mac has its own connection.
        var relayedConnection: DirectSSHHostConnection?
    }

    @MainActor
    func prepare(feed: MultiHostFeed?, coordinator: RemoteConnectionCoordinator?) async throws -> Page {
        _ = try AgentLink.server(of: url)
        if let (relay, origin, route) = try relayRoute(feed: feed) {
            // Chrome on the agent's host needs a pane this device controls there.
            guard !onHost, let coordinator else { throw AgentLink.Failure.unavailable }
            let (link, connection) = try await coordinator.relayedAgentPage(url, route: route, via: relay, origin: origin)
            guard !Task.isCancelled else { await connection.close(); throw CancellationError() }
            return Page(link: link, host: origin, hostLaunch: nil, relayedConnection: connection)
        }
        let (owner, row, session) = try route(feed: feed)
        guard let connection = await coordinator?.connection(for: owner) else { throw AgentLink.Failure.unavailable }
        try Task.checkCancellation()
        let link = try await AgentLink.resolve(url, in: row, deviceID: owner.remoteDeviceID, session: session) {
            try await connection.sendWorktreeManagement($0)
        }
        try Task.checkCancellation()
        return try page(link, on: owner, session: session)
    }

    /// Host Chrome opens only the checked listener, and only for a pane on the host that delivered the link.
    @MainActor
    func page(_ link: AgentLink, on owner: Host, session: String?) throws -> Page {
        let canLaunch = link.supportsPinnedChrome && session != nil && owner.id == host?.id
        if onHost, !canLaunch {
            throw link.supportsPinnedChrome ? AgentLink.Failure.unavailable
                : AgentLink.Failure(BrowserPlace.thisDevice(host: owner.label).hostNeedsUpdate)
        }
        return Page(link: link, host: owner, hostLaunch: canLaunch ? ChromeTabInitialLaunch(
            id: UUID(), url: link.url.absoluteString, agentListener: link.listener.host) : nil)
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

/// Replaces the connections an agent's page uses. The host supplies each one that is nil.
struct AgentPageTransport {
    var load: (@MainActor (MobileAgentLink) async throws -> MobileAgentLink.Page)?
    var makeTunnel: (() async -> LocalBrowserTunnel?)?
    var driverProvider: (() async throws -> any ChromeTabChannelDriver)?
}

private struct AgentPageTransportKey: EnvironmentKey {
    static let defaultValue = AgentPageTransport()
}

private struct OpenPreviewAgentLinkKey: EnvironmentKey {
    static let defaultValue: (@MainActor (URL) -> Void)? = nil
}

extension EnvironmentValues {
    var agentPageTransport: AgentPageTransport {
        get { self[AgentPageTransportKey.self] }
        set { self[AgentPageTransportKey.self] = newValue }
    }
    var openPreviewAgentLink: (@MainActor (URL) -> Void)? {
        get { self[OpenPreviewAgentLinkKey.self] }
        set { self[OpenPreviewAgentLinkKey.self] = newValue }
    }
}

extension View {
    /// `controlsPane` lets the user choose the host's Chrome. Links outside a pane still open on this device.
    func mobileAgentLinks(host: Host, worktreePath: String?, session: String? = nil, controlsPane: Bool = false) -> some View {
        modifier(MobileAgentLinkPresenter(controlsPane: controlsPane) { url, feed in
            MobileAgentLink(url: url, host: host, worktreePath: worktreePath, session: session, feed: feed)
        })
    }

    /// For content that already belongs to one worktree row.
    func mobileAgentLinks(host: Host?, worktree: WorktreePanes?, session: String? = nil) -> some View {
        modifier(MobileAgentLinkPresenter(controlsPane: false) { url, _ in
            MobileAgentLink(url: url, host: host, worktree: worktree, session: session)
        })
    }
}

extension WorktreePanes {
    /// Matches a pane whose worktree path isn't known by its session.
    func contains(path: String?, session: String?) -> Bool {
        if let path { return self.path == path }
        return layout?.leaves.contains { $0.sessionName == session } == true
    }
}

private struct MobileAgentLinkPresenter: ViewModifier {
    let controlsPane: Bool
    let makeRequest: @MainActor (URL, MultiHostFeed?) -> MobileAgentLink
    @Environment(\.multiHostFeed) private var feed
    @State private var request: MobileAgentLink?

    private func open(_ url: URL) {
        request = makeRequest(url, feed)
    }

    func body(content: Content) -> some View {
        content.agentLinks(open)
        .environment(\.openPreviewAgentLink, open)
        .sheet(item: $request) { MobileAgentBrowser(request: $0, controlsPane: controlsPane) }
    }
}

/// Checks a localhost link's server with its host, then opens the page.
struct MobileAgentBrowser: View {
    let request: MobileAgentLink
    let controlsPane: Bool
    /// A terminal link's check, and a page from another Mac, end when its pane is suspended.
    var belongsToPane = false
    @Environment(\.agentPageTransport) private var transport
    @Environment(\.multiHostFeed) private var feed
    @Environment(\.remoteConnectionCoordinator) private var coordinator
    @Environment(\.dismiss) private var dismiss
    @State private var page: MobileAgentLink.Page?
    @State private var failure: String?
    /// The host refused to check the link again, so its Chrome couldn't open the page either.
    @State private var hostRefused = false

    private var opensInDeviceBrowser: Bool { page.map { AgentPageBrowser(link: $0.link) == .device } ?? false }

    var body: some View {
        ZStack {
            if let page {
                switch AgentPageBrowser(link: page.link) {
                case .device: deviceBrowser(page)
                case .isolated:
                    HostBrowserView(url: page.link.url, host: page.host, relayedLink: page.link,
                                    connectionProvider: { page.relayedConnection })
                }
            } else {
                NavigationStack {
                    Group {
                        if let failure {
                            ContentUnavailableView("Couldn’t open link", systemImage: "network.slash",
                                                   description: Text(failure))
                        } else { ProgressView("Checking the agent’s server…") }
                    }
                    .toolbar { Button("Done") { dismiss() } }
                }
            }
        }
        .task(id: request.id) {
            guard page == nil else { return }
            do { page = try await load() } catch { failure = Self.reason(error) }
        }
        .onChange(of: controlsPane) { _, controls in
            if belongsToPane, !controls, !opensInDeviceBrowser { dismiss() }
        }
        .onDisappear {
            if let connection = page?.relayedConnection { Task { await connection.close() } }
        }
    }

    private func load() async throws -> MobileAgentLink.Page {
        if let load = transport.load { return try await load(request) }
        return try await request.prepare(feed: feed, coordinator: coordinator)
    }

    private static func reason(_ error: any Error) -> String {
        (error as? AgentLink.Failure)?.message ?? AgentLink.Failure.unavailable.message
    }

    private func checkAgain(_ original: MobileAgentLink.Page) async throws -> BrowserDestination {
        do {
            let page = try await load()
            guard !page.link.isRelayed, page.host.id == original.host.id else {
                await page.relayedConnection?.close()
                throw AgentLink.Failure.unavailable
            }
            try Task.checkCancellation()
            hostRefused = false
            return page.link.listener
        } catch {
            try Task.checkCancellation()
            hostRefused = true
            throw LocalBrowserSession.Failure(message: Self.reason(error))
        }
    }

    private func deviceBrowser(_ page: MobileAgentLink.Page) -> some View {
        DeviceBrowserView(target: request.session ?? "", hostID: page.host.id, place: .thisDevice(host: page.host.label),
                          canUseHost: controlsPane && page.hostLaunch != nil && !hostRefused,
                          connectionProvider: { await coordinator?.connection(for: page.host) },
                          originalURL: page.link.url, checkedListener: page.link.listener,
                          checkAgain: { _ in try await checkAgain(page) },
                          // Sign-in needs its original link, which this browser never has.
                          authenticate: { _ in throw WorktreePortClient.Failure(message: "Open the original sign-in link instead.") },
                          // The host checked this link, so it opens without controlling a pane.
                          isPaneOwner: { true }, initialLaunch: page.hostLaunch, startsOnHost: request.onHost,
                          // Wait for the host to reconnect after the app was suspended.
                          paneReady: feed?.isLive(page.host.id) ?? true,
                          makeTunnel: transport.makeTunnel, driverProvider: transport.driverProvider)
    }
}
#endif
