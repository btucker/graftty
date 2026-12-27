#if canImport(UIKit)
import GrafttyProtocol
import GrafttyRemoteClient
import SafariServices
import SwiftUI
import UIKit

/// Opens a page in this device's browser. The host's Chrome starts only when the user chooses it.
/// Each browser keeps its own pages and cookies.
@MainActor
struct DeviceBrowserView: View {
    let target: String
    let hostID: UUID
    let place: BrowserPlace
    let canUseHost: Bool
    let connectionProvider: RemoteConnectionProvider
    let originalURL: URL?
    /// The localhost server the host checked, when an agent's link opened this browser.
    let agentLink: AgentLink?
    let authenticate: (URL) async throws -> WorktreePortClient.AuthenticationPreview
    let isPaneOwner: () -> Bool
    let paneReady: Bool
    /// The page appeared on this device, or the host opened it.
    let onLaunch: () -> Void
    private let makeTunnel: () async -> LocalBrowserTunnel?
    private let driverProvider: (() async throws -> any ChromeTabChannelDriver)?
    private let makeSafari: @MainActor (URL) -> SFSafariViewController
    @State private var model: DeviceBrowserModel
    @State private var local: LocalBrowserController
    /// Kept here so returning to the host finds the tab the user left.
    @State private var hostTabs = ChromeTabViewerModel()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.biometricGate) private var gate

    init(target: String, hostID: UUID, place: BrowserPlace, canUseHost: Bool,
         connectionProvider: @escaping RemoteConnectionProvider, originalURL: URL?,
         agentLink: AgentLink? = nil, authenticate: @escaping (URL) async throws -> WorktreePortClient.AuthenticationPreview,
         isPaneOwner: @escaping () -> Bool, initialLaunch: ChromeTabInitialLaunch? = nil,
         startsOnHost: Bool = false, paneReady: Bool = true, onLaunch: @escaping () -> Void = {},
         local: LocalBrowserController? = nil, makeTunnel: (() async -> LocalBrowserTunnel?)? = nil,
         driverProvider: (() async throws -> any ChromeTabChannelDriver)? = nil,
         makeSafari: @escaping @MainActor (URL) -> SFSafariViewController = { SFSafariViewController(url: $0) }) {
        self.target = target; self.hostID = hostID; self.place = place; self.canUseHost = canUseHost
        self.connectionProvider = connectionProvider; self.originalURL = originalURL; self.agentLink = agentLink
        self.authenticate = authenticate; self.isPaneOwner = isPaneOwner
        self.paneReady = paneReady; self.onLaunch = onLaunch; self.driverProvider = driverProvider; self.makeSafari = makeSafari
        self.makeTunnel = makeTunnel ?? {
            guard let connection = await connectionProvider() else { return nil }
            return LocalBrowserTunnel(isConnected: { await connection.state == .connected },
                                      connect: { socket, host, port, reply in
                try await connection.openBrowserTunnel(socket, host: host, port: port, handshakeReply: reply)
            })
        }
        self._model = State(initialValue: DeviceBrowserModel(url: originalURL, launch: initialLaunch, startsOnHost: startsOnHost))
        self._local = State(initialValue: local ?? LocalBrowserController(place: place))
    }

    private var ready: Bool {
        paneReady && !LiveSessionReadiness.shouldSuspendTransport(scene: scenePhase) && gate.isUnlocked
    }

    private var hostActivity: (title: String, open: () -> Void)? {
        canUseHost ? (title: place.openOn(place.host), open: { openOnHost() }) : nil
    }

    var body: some View {
        content
            .background {
                SafariModalPresenter(url: local.session.url, onPresent: onLaunch,
                                     onFinish: { model.finish(); local.stop() },
                                     onFailure: { local.stop(reason: "Safari couldn’t open. Close any other dialog and try again.") },
                                     onRemove: { local.stop() },
                                     hostActivity: hostActivity, makeSafari: makeSafari)
                    .frame(width: 0, height: 0)
            }
            .onChange(of: ready, initial: true) { _, value in
                local.allowed = value
                if value {
                    openOnDevice()
                } else if local.session.preparing {
                    // A pending authorization cannot publish after suspension.
                    // Nothing has loaded yet, so preparation restarts when ready.
                    local.stop()
                }
                // An open page and its listeners survive the transport gap.
            }
            .onChange(of: model.phase) { _, _ in openOnDevice() }
            .onChange(of: local.session.error) { _, error in
                if let error { model.deviceFailed(error) }
            }
            .onChange(of: gate.isUnlocked) { _, unlocked in
                guard !unlocked else { return }
                // Reopening by itself could load a one-time link twice.
                let lockReason: String? = local.session.url == nil ? nil : "The page closed because Graftty locked."
                local.stop(reason: lockReason)
            }
            .onChange(of: model.isFinished) { _, finished in
                if finished { dismiss() }
            }
    }

    @ViewBuilder
    private var content: some View {
        if model.isFinished {
            Color(uiColor: .systemBackground)
        } else if case .host(let launch) = model.phase {
            ChromeTabViewer(target: target, connectionProvider: connectionProvider, initialLaunch: launch,
                            paneReady: paneReady && canUseHost, onLaunch: onLaunch, place: place,
                            onChooseDevice: moveToDevice, deviceError: local.session.error,
                            model: hostTabs, driverProvider: driverProvider)
        } else {
            NavigationStack {
                Group {
                    if !gate.isUnlocked { LockedBrowserView() }
                    else if case .failed(let reason) = model.phase { failure(reason) }
                    else { progress }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                }
            }
        }
    }

    @ViewBuilder
    private var progress: some View {
        if ready {
            ProgressView(WorktreeAuthenticationURL.isLoopbackHost(model.deviceURL?.host ?? "")
                         ? "Opening \(place.tunneled)…" : "Opening on \(place.device)…")
        } else {
            ContentUnavailableView("Waiting for pane connection", systemImage: "wifi.slash")
        }
    }

    private func failure(_ reason: String) -> some View {
        ContentUnavailableView {
            Label("Couldn’t open on \(place.device)", systemImage: "exclamationmark.triangle")
        } description: {
            Text(reason)
        } actions: {
            if canUseHost {
                Button(place.openOn(place.host), action: openOnHost).buttonStyle(.borderedProminent)
            }
            if let url = model.deviceURL {
                Button(place.openOn(place.device)) { local.stop(); model.openOnDevice(url) }
            }
        }
    }

    private func openOnHost() {
        local.stop()
        model.openOnHost()
    }

    private func moveToDevice(_ page: URL?) {
        do {
            let url = try LocalBrowserSelection.url(originalOffer: originalURL, selectedPage: page,
                                                    checkedServer: agentLink.flatMap { BrowserDestination(url: $0.url) })
            local.stop()
            model.openOnDevice(url)
        } catch {
            local.stop(reason: (error as? LocalBrowserSession.Failure)?.message ?? "This page can’t open on \(place.device).")
        }
    }

    private func openOnDevice() {
        guard ready, !model.isFinished, case .device(let url) = model.phase else { return }
        let listener = WorktreeAuthenticationURL.isLoopbackHost(url.host ?? "") ? agentLink?.listener : nil
        local.open(url: url, hostID: hostID, listener: listener, makeTunnel: makeTunnel, authenticate: authenticate, isPaneOwner: isPaneOwner)
    }
}

/// Hides page details until the user unlocks Graftty.
struct LockedBrowserView: View {
    @Environment(\.biometricGate) private var gate

    var body: some View {
        ContentUnavailableView {
            Label("Graftty is locked", systemImage: "lock.fill")
        } actions: {
            Button("Unlock Graftty") { Task { await gate?.authenticate() } }
        }
    }
}
#endif
