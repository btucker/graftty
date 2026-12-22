#if canImport(UIKit)
import SwiftUI
import GrafttyProtocol
import GrafttyPush
import GrafttyRemoteClient
import GrafttyWatchKit

public struct HostPickerView: View {
    private typealias Connections = DownstreamHostConnections<UUID>
    @AppStorage(SidebarLayoutPolicy.projectRailSettingKey) private var showsProjectRail = true
    @AppStorage(WatchCompanionSettings.enabledKey) private var watchEnabled = false
    @Bindable var store: HostStore
    @State private var showingAdd = false
    @State private var pendingRename: MobileRenameRequest?
    @State private var enrollingWatch = false
    @State private var watchStatus: String?
    @State private var forgetError: String?
    @State private var hasPasscode = true
    @Environment(\.biometricGate) private var gate
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var pushService = MobilePushNotifications.service
    @Environment(\.remoteConnectionCoordinator) private var coordinator
    @Environment(\.multiHostFeed) private var feed

    /// When non-nil, tapping a saved-host row fires this callback instead of
    /// using `NavigationLink(value: host)`. Lets the iPad host-switcher
    /// popover reuse this view body without a navigation push.
    public let onSelect: ((Host) -> Void)?

    public init(
        store: HostStore,
        onSelect: ((Host) -> Void)? = nil
    ) {
        self.store = store
        self.onSelect = onSelect
    }

    private func status(of host: Host) -> String {
        let label = feed?.state.availability(of: host.id).connectionLabel ?? "Paired"
        if let notice = coordinator?.classicalKeyExchangeNotice(for: host.id) {
            return "\(label) · \(notice)"
        }
        return label
    }

    private var downstreamHosts: [Connections.Host] {
        guard let feed else { return [] }
        return feed.hosts.map { .init(id: $0.id, label: $0.label, isConnected: feed.state.isLive($0.id)) }
    }

    public var body: some View {
        List {
            if !store.hasLoaded, store.contents == .unreadable {
                Section {
                    Text("Graftty couldn’t read your saved hosts.")
                    Button("Try Again") { Task { await store.loadIfNeeded() } }
                }
            } else if store.hasLoaded, store.hosts.isEmpty {
                pairingStep
            }
            if !store.hosts.isEmpty { Section("Paired Hosts") {
                ForEach(store.hosts) { host in
                    savedHostRow(host)
                        .contextMenu {
                            Button("Rename Host…", systemImage: "pencil") {
                                pendingRename = .init(title: "Rename Host", name: host.label) {
                                    try store.rename(host.id, name: $0)
                                }
                            }
                        }
                        .swipeActions {
                            Button(role: .destructive) { forget(host) } label: {
                                Label("Forget", systemImage: "trash")
                            }
                            .accessibilityLabel("Forget \(host.label)")
                        }
                    if let feed {
                        DownstreamHostRows(feed: feed, hostID: host.id, onReconnect: { route in
                            Task {
                                await feed.downstreamConnections.connect(route, send: sendDownstream)
                                await refreshDownstreamHosts()
                            }
                        }, onRename: renameDownstreamHost)
                    }
                }
            } }
            // Nothing here works before pairing. Settings already in use stay
            // reachable so they can be turned off.
            if !store.hosts.isEmpty || pushService.isSignedIn {
                PushSettingsView(service: pushService,
                    requestPermission: MobilePushNotifications.requestPermission, signOut: MobilePushNotifications.signOut)
            }
            if MobileWatchCompanion.isSupported, !store.hosts.isEmpty || watchEnabled {
                Section {
                    Toggle("Enable Apple Watch", isOn: Binding(
                        get: { watchEnabled },
                        set: { enabled in
                            watchEnabled = enabled
                            MobileWatchCompanion.shared.setEnabled(enabled)
                            if enabled, let feed { MobileWatchCompanion.shared.update(from: feed) }
                        }))
                    if watchEnabled {
                        ForEach(store.hosts.filter { coordinator?.pairedKind(for: $0) == .mac }) { host in
                            Button("Set up direct access to \(host.label)") {
                                enrollingWatch = true
                                Task {
                                    watchStatus = await MobileWatchCompanion.shared.enroll(host)
                                    enrollingWatch = false
                                }
                            }
                            .disabled(enrollingWatch)
                        }
                        if let watchStatus { Text(watchStatus).font(.footnote) }
                    }
                } header: { Text("Apple Watch") } footer: {
                    if watchEnabled {
                        Text("For Wi-Fi or cellular access away from iPhone, sign in to a Watch-enabled relay on your Mac or configure a private HTTPS endpoint. Open Graftty on your Watch during setup. If a device is offline when you disable access, revoke the iPhone on the Mac or restart Graftty there.")
                    }
                    Text("View worktree requests and send replies from your paired watch, including while Graftty is in the background.")
                }
            }
        }
        .navigationTitle("Hosts")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Menu {
                    Toggle("Show project rail", isOn: $showsProjectRail)
                } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityLabel("Display options")
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showingAdd = true } label: {
                    Image(systemName: "plus")
                }
                .disabled(!store.hasLoaded)
                .accessibilityLabel("Pair a Host")
            }
        }
        .sheet(item: $pendingRename) { MobileRenameSheet(request: $0) }
        .sheet(isPresented: $showingAdd) {
            AddHostView(savedDeviceIDs: Set(store.hosts.compactMap { $0.remoteDeviceID?.value })) { host in
                try store.add(host)
                Task { await MobilePushNotifications.refresh() }
            }
        }
        .alert(
            "Couldn't forget host",
            isPresented: Binding(
                get: { forgetError != nil },
                set: { if !$0 { forgetError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(forgetError ?? "")
        }
        .alert("Couldn't connect host", isPresented: Binding(
            get: { feed?.downstreamConnections.error != nil },
            set: { if !$0 { feed?.downstreamConnections.error = nil } }
        )) {
            Button("OK", role: .cancel) { feed?.downstreamConnections.error = nil }
        } message: { Text(feed?.downstreamConnections.error ?? "") }
        .task { await store.loadIfNeeded() }
        .task(id: downstreamHosts) {
            guard feed != nil else { return }
            while !Task.isCancelled {
                await refreshDownstreamHosts()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private var pairingStep: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                Image(systemName: "laptopcomputer.and.iphone")
                    .font(.largeTitle).foregroundStyle(.tint).accessibilityHidden(true)
                Text("Pair your Mac").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text("See your worktrees and terminals here.").foregroundStyle(.secondary)
                Text("1. On your Mac, open Graftty, then Settings → Devices.")
                Text("2. Connect both devices to the same network.")
                Text("3. Tap Pair a Host, choose your Mac, then accept on the Mac.")
                if !hasPasscode {
                    Label("Set a passcode on this device first. Graftty needs it to unlock once a host is paired.",
                          systemImage: "exclamationmark.triangle")
                        .font(.callout)
                }
                Button { showingAdd = true } label: {
                    Text("Pair a Host").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            .padding(.vertical, 8)
            .task(id: scenePhase) { hasPasscode = gate?.deviceHasPasscode ?? true }
        } footer: {
            Text("On another network, or pairing a Linux runner? Tap Pair a Host and paste a one-time invite.")
        }
    }

    @ViewBuilder
    private func savedHostRow(_ host: Host) -> some View {
        let kind = coordinator?.pairedKind(for: host)
        let paired = coordinator == nil ? host.remoteDeviceID != nil : kind != nil
        let row = HostPickerRowLabel(host: host, kind: kind, status: paired ? status(of: host) : "Pair again to connect")
        if !paired {
            Button { showingAdd = true } label: {
                row
            }
            .buttonStyle(.plain)
        } else if let onSelect {
            Button { onSelect(host) } label: {
                row
            }
            .buttonStyle(.plain)
        } else {
            // Managing hosts doesn't change what the app shows.
            row
        }
    }

    private func renameDownstreamHost(_ route: Connections.Route) {
        pendingRename = .init(title: "Rename Remote Host", name: route.target.label) { name in
            let response = try await sendDownstream(route.host.id, .renameRemoteMac(
                deviceID: route.target.deviceID, fingerprint: route.target.fingerprint, name: name))
            try response.checkRenameResult()
            await refreshDownstreamHosts()
        }
    }

    private func refreshDownstreamHosts() async {
        await feed?.downstreamConnections.refresh(hosts: downstreamHosts, send: sendDownstream)
    }

    private func sendDownstream(_ hostID: UUID, _ request: WorktreeManagementRequest) async throws -> WorktreeManagementResponse {
        guard let feed, let host = feed.host(id: hostID) else {
            throw RelayedWorktreeManagementClient.ClientError.pairedConnectionUnavailable
        }
        let isConnect: Bool
        if case .connectRemoteMac = request { isConnect = true } else { isConnect = false }
        return try await RelayedWorktreeManagementClient.send(request, using: feed.provider(for: host, wake: isConnect ? .now : .never))
    }

    private func forget(_ host: Host) {
        Task {
            do {
                if MobileWatchCompanion.shared.removeDirectAccess(host.id) {
                    await coordinator?.revokeWatchAccess(hostID: host.id)
                }
                if let coordinator { try await coordinator.forget(host) }
                try store.delete(host.id)
                await MobilePushNotifications.refresh()
            } catch {
                forgetError = "Couldn't forget \(host.label): " + error.localizedDescription
            }
        }
    }
}

private struct HostPickerRowLabel: View {
    let host: Host
    let kind: RemoteDeviceKind?
    let status: String

    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                Text(host.label).font(.body)
                Text([kind?.displayLabel, status].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: RemoteDeviceKind.hostSymbol(kind)).foregroundStyle(.secondary).accessibilityHidden(true)
        }
    }
}
#endif
